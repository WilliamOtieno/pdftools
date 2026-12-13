//! Standard security handler (ISO 32000-1 7.6, ISO 32000-2 7.6.4 for R6).
//!
//! Decryption: RC4 40–128 bit (V1/V2, R2/R3), crypt filters (V4: StdCF with
//! CFM V2 or AESV2, Identity, StmF/StrF/EFF, EncryptMetadata false, /Crypt
//! stream filters) and AES-256 (V5: R5 = Adobe extension level 3, R6 = PDF 2.0).
//!
//! Encryption: rc4_40 (V1 R2), rc4_128 (V2 R3), aes_128 (V4 R4 AESV2) and
//! aes_256 (V5 R6 AESV3). File keys, salts and IVs come from `std.Io.random`
//! (a CSPRNG seeded from the OS); pass `EncryptOptions.io`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const obj = @import("object.zig");
const textstr = @import("textstr.zig");

const Md5 = std.crypto.hash.Md5;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Sha384 = std.crypto.hash.sha2.Sha384;
const Sha512 = std.crypto.hash.sha2.Sha512;
const Aes128 = std.crypto.core.aes.Aes128;
const Aes256 = std.crypto.core.aes.Aes256;

pub const Method = enum { rc4_40, rc4_128, aes_128, aes_256 };

/// pdftk-style permission bits (ISO 32000 Table 22).
pub const Permissions = packed struct(u32) {
    _r0: u2 = 0,
    print: bool = true, // bit 3
    modify: bool = true, // bit 4
    copy: bool = true, // bit 5
    annotate: bool = true, // bit 6
    _r6: u2 = 0b11,
    fill_forms: bool = true, // bit 9
    accessibility: bool = true, // bit 10
    assemble: bool = true, // bit 11
    print_high: bool = true, // bit 12
    _r12: u20 = 0xFFFFF,

    pub const all: Permissions = .{};
    pub const none: Permissions = .{
        .print = false,
        .modify = false,
        .copy = false,
        .annotate = false,
        .fill_forms = false,
        .accessibility = false,
        .assemble = false,
        .print_high = false,
    };

    pub fn toInt(p: Permissions) i32 {
        return @bitCast(p);
    }

    pub fn fromInt(v: i64) Permissions {
        return @bitCast(@as(u32, @truncate(@as(u64, @bitCast(v)))));
    }
};

pub const EncryptOptions = struct {
    method: Method = .aes_256,
    user_password: []const u8 = "",
    /// When empty, the user password is used (ISO 32000-1 Algorithm 3).
    owner_password: []const u8 = "",
    permissions: Permissions = .all,
    /// Leave XMP metadata streams in the clear. Needs a crypt-filter handler:
    /// honoured for aes_128, aes_256 and rc4_128 (which then becomes V4 R4
    /// with CFM V2); rc4_40 rejects it with error.UnsupportedEncryption.
    encrypt_metadata: bool = true,
    /// Entropy source for the file key, salts and AES IVs. When null, the
    /// process-wide `std.Io.Threaded.global_single_threaded` is used, which is
    /// also seeded from the OS CSPRNG; applications should pass their `io`.
    io: ?std.Io = null,
};

pub const Error = error{
    IncorrectPassword,
    UnsupportedEncryption,
    /// The system's secure random source failed: no key or IV is made
    /// from anything weaker.
    RandomUnavailable,
} || Allocator.Error;

/// How one class of data (strings, streams, embedded files) is encrypted.
pub const CryptFilter = enum {
    identity,
    /// RC4 with the Algorithm 1 object key (CFM /V2, or V1/V2 handlers).
    rc4,
    /// AES-128-CBC with the Algorithm 1 object key ("sAlT"), CFM /AESV2.
    aes_128,
    /// AES-256-CBC with the file key, CFM /AESV3.
    aes_256,
};

/// ISO 32000-1 7.6.3.3 Algorithm 2 step a.
const password_padding = [32]u8{
    0x28, 0xBF, 0x4E, 0x5E, 0x4E, 0x75, 0x8A, 0x41, 0x64, 0x00, 0x4E, 0x56, 0xFF, 0xFA, 0x01, 0x08,
    0x2E, 0x2E, 0x00, 0xB6, 0xD0, 0x68, 0x3E, 0x80, 0x2F, 0x0C, 0xA9, 0xFE, 0x64, 0x53, 0x69, 0x7A,
};

pub const Security = struct {
    method: Method,
    /// Access permissions from /P (restrictions the file asks for, even when
    /// the owner password was given; check `owner_authenticated`).
    permissions: Permissions,
    /// The password matched the owner password.
    owner_authenticated: bool,

    /// /V and /R of the encryption dictionary.
    version: u8 = 0,
    revision: u8 = 0,
    /// File encryption key; the first `key_len` bytes are valid.
    key: [32]u8 = @splat(0),
    key_len: u8 = 0,
    /// Crypt filters for strings, streams and embedded-file streams.
    str_filter: CryptFilter = .identity,
    stm_filter: CryptFilter = .identity,
    eff_filter: CryptFilter = .identity,
    /// False when /EncryptMetadata is false (V4+): /Type /Metadata streams
    /// are stored in the clear.
    encrypt_metadata: bool = true,
    /// /CF of an opened file, used to resolve /Crypt stream filters by name.
    crypt_filters: ?*const obj.Dict = null,
    p: i32 = -4,
    /// /O, /U (32 bytes for R2–R4, 48 for R5/R6), /OE, /UE, /Perms.
    o: [48]u8 = @splat(0),
    u: [48]u8 = @splat(0),
    oe: [32]u8 = @splat(0),
    ue: [32]u8 = @splat(0),
    perms: [16]u8 = @splat(0),
    /// Entropy for AES IVs when encrypting.
    io: ?std.Io = null,

    /// Authenticate against an existing /Encrypt dictionary. Tries `password`
    /// as the owner password and then as the user password.
    pub fn open(alloc: Allocator, encrypt: *const obj.Dict, id0: []const u8, password: []const u8) Error!*Security {
        var s: Security = .{ .method = .rc4_40, .permissions = .all, .owner_authenticated = false };
        try s.parseEncryptDict(encrypt);
        if (s.revision >= 5) {
            try s.authenticateV5(password);
        } else {
            try s.authenticateLegacy(id0, password);
        }
        const out = try alloc.create(Security);
        out.* = s;
        return out;
    }

    /// Create a fresh handler for writing an encrypted file.
    pub fn create(alloc: Allocator, opts: EncryptOptions, id0: []const u8) Error!*Security {
        var s: Security = .{
            .method = opts.method,
            .permissions = opts.permissions,
            .owner_authenticated = true,
            .p = opts.permissions.toInt(),
            .io = opts.io,
        };
        switch (opts.method) {
            .rc4_40 => {
                if (!opts.encrypt_metadata) return error.UnsupportedEncryption;
                s.version = 1;
                s.revision = 2;
                // R2 defines only bits 3-6; bits 7-32 are reserved and set
                // (as pdftk and Acrobat write them).
                s.p = @bitCast((@as(u32, @bitCast(s.p)) & 0x3C) | 0xFFFF_FFC0);
                s.permissions = Permissions.fromInt(s.p);
                s.key_len = 5;
                s.setFilters(.rc4);
            },
            .rc4_128 => {
                // EncryptMetadata needs crypt filters: V4 R4 with CFM /V2.
                s.version = if (opts.encrypt_metadata) 2 else 4;
                s.revision = if (opts.encrypt_metadata) 3 else 4;
                s.key_len = 16;
                s.encrypt_metadata = opts.encrypt_metadata;
                s.setFilters(.rc4);
            },
            .aes_128 => {
                s.version = 4;
                s.revision = 4;
                s.key_len = 16;
                s.encrypt_metadata = opts.encrypt_metadata;
                s.setFilters(.aes_128);
            },
            .aes_256 => {
                s.version = 5;
                s.revision = 6;
                s.key_len = 32;
                s.encrypt_metadata = opts.encrypt_metadata;
                s.setFilters(.aes_256);
            },
        }
        if (s.revision >= 5) {
            try s.createV5(opts.user_password, opts.owner_password);
        } else {
            s.createLegacy(id0, opts.user_password, opts.owner_password);
        }
        const out = try alloc.create(Security);
        out.* = s;
        return out;
    }

    /// The /Encrypt dictionary describing this handler (for the writer).
    pub fn toDict(s: *const Security, alloc: Allocator) Error!*obj.Dict {
        const d = try obj.Dict.create(alloc);
        try d.put(alloc, "Filter", .{ .name = "Standard" });
        try d.put(alloc, "V", obj.Object.int(s.version));
        try d.put(alloc, "R", obj.Object.int(s.revision));
        try d.put(alloc, "Length", obj.Object.int(@as(u32, s.key_len) * 8));
        if (s.version >= 4) {
            const cf = try obj.Dict.create(alloc);
            const stm_name = try s.putFilter(alloc, cf, "StdCF", s.stm_filter);
            const str_name = if (s.str_filter == s.stm_filter)
                stm_name
            else
                try s.putFilter(alloc, cf, "StdCFStr", s.str_filter);
            try d.put(alloc, "CF", .{ .dict = cf });
            try d.put(alloc, "StmF", .{ .name = stm_name });
            try d.put(alloc, "StrF", .{ .name = str_name });
            if (s.eff_filter != s.stm_filter) {
                const eff_name = if (s.eff_filter == s.str_filter)
                    str_name
                else
                    try s.putFilter(alloc, cf, "StdCFEFF", s.eff_filter);
                try d.put(alloc, "EFF", .{ .name = eff_name });
            }
            if (!s.encrypt_metadata) try d.put(alloc, "EncryptMetadata", .{ .boolean = false });
        }
        const ou_len: usize = if (s.revision >= 5) 48 else 32;
        try d.put(alloc, "O", try hexString(alloc, s.o[0..ou_len]));
        try d.put(alloc, "U", try hexString(alloc, s.u[0..ou_len]));
        try d.put(alloc, "P", obj.Object.int(s.p));
        if (s.revision >= 5) {
            try d.put(alloc, "OE", try hexString(alloc, &s.oe));
            try d.put(alloc, "UE", try hexString(alloc, &s.ue));
            try d.put(alloc, "Perms", try hexString(alloc, &s.perms));
        }
        return d;
    }

    pub fn decryptString(s: *const Security, alloc: Allocator, ref: obj.Ref, data: []const u8) Error![]const u8 {
        return s.decryptWith(alloc, s.str_filter, ref, data);
    }

    /// `dict` is the stream dictionary (consulted for /Filter /Crypt and /Type /XRef).
    pub fn decryptStream(s: *const Security, alloc: Allocator, ref: obj.Ref, dict: *const obj.Dict, data: []const u8) Error![]const u8 {
        return s.decryptWith(alloc, s.streamFilter(dict), ref, data);
    }

    pub fn encryptString(s: *const Security, alloc: Allocator, ref: obj.Ref, data: []const u8) Error![]const u8 {
        return s.encryptWith(alloc, s.str_filter, ref, data);
    }

    pub fn encryptStream(s: *const Security, alloc: Allocator, ref: obj.Ref, dict: *const obj.Dict, data: []const u8) Error![]const u8 {
        return s.encryptWith(alloc, s.streamFilter(dict), ref, data);
    }

    /// The crypt filter that applies to a stream with dictionary `dict`.
    pub fn streamFilter(s: *const Security, dict: *const obj.Dict) CryptFilter {
        if (dict.isType("XRef")) return .identity;
        if (!s.encrypt_metadata and dict.isType("Metadata")) return .identity;
        if (s.version >= 4) {
            if (cryptFilterName(dict)) |name| return s.filterByName(name);
        }
        if (dict.isType("EmbeddedFile")) return s.eff_filter;
        return s.stm_filter;
    }

    // Data encryption

    fn decryptWith(s: *const Security, alloc: Allocator, f: CryptFilter, ref: obj.Ref, data: []const u8) Error![]const u8 {
        switch (f) {
            .identity => return data,
            .rc4 => {
                var kb: [16]u8 = undefined;
                const k = s.objectKey(ref, false, &kb);
                const out = try alloc.alloc(u8, data.len);
                Rc4.init(k).process(data, out);
                return out;
            },
            .aes_128 => {
                var kb: [16]u8 = undefined;
                _ = s.objectKey(ref, true, &kb);
                return aesDecrypt(Aes128, alloc, kb, data);
            },
            .aes_256 => return aesDecrypt(Aes256, alloc, s.key, data),
        }
    }

    fn encryptWith(s: *const Security, alloc: Allocator, f: CryptFilter, ref: obj.Ref, data: []const u8) Error![]const u8 {
        switch (f) {
            .identity, .rc4 => return s.decryptWith(alloc, f, ref, data), // RC4 is symmetric
            .aes_128 => {
                var kb: [16]u8 = undefined;
                _ = s.objectKey(ref, true, &kb);
                var iv: [16]u8 = undefined;
                try secureRandom(s.ioOrGlobal(), &iv);
                return aesEncrypt(Aes128, alloc, kb, iv, data);
            },
            .aes_256 => {
                var iv: [16]u8 = undefined;
                try secureRandom(s.ioOrGlobal(), &iv);
                return aesEncrypt(Aes256, alloc, s.key, iv, data);
            },
        }
    }

    /// ISO 32000-1 Algorithm 1: per-object key (MD5 of file key, object
    /// number and generation, plus "sAlT" for AES).
    fn objectKey(s: *const Security, ref: obj.Ref, aes: bool, out: *[16]u8) []const u8 {
        var h = Md5.init(.{});
        h.update(s.key[0..s.key_len]);
        h.update(&.{
            @truncate(ref.num), @truncate(ref.num >> 8), @truncate(ref.num >> 16),
            @truncate(ref.gen), @truncate(ref.gen >> 8),
        });
        if (aes) h.update("sAlT");
        h.final(out);
        return out[0..@min(@as(usize, s.key_len) + 5, 16)];
    }

    fn ioOrGlobal(s: *const Security) std.Io {
        return s.io orelse std.Io.Threaded.global_single_threaded.io();
    }

    // Crypt filters

    fn setFilters(s: *Security, f: CryptFilter) void {
        s.str_filter = f;
        s.stm_filter = f;
        s.eff_filter = f;
    }

    fn filterByName(s: *const Security, name: []const u8) CryptFilter {
        if (std.mem.eql(u8, name, "Identity")) return .identity;
        if (s.crypt_filters) |cf| {
            if (cf.get(name)) |v| if (v.asDict()) |fd| return filterFromDict(fd);
            return .identity;
        }
        // A handler we created: only our own names exist.
        if (std.mem.eql(u8, name, "StdCF")) return s.stm_filter;
        if (std.mem.eql(u8, name, "StdCFStr")) return s.str_filter;
        if (std.mem.eql(u8, name, "StdCFEFF")) return s.eff_filter;
        return .identity;
    }

    fn putFilter(s: *const Security, alloc: Allocator, cf: *obj.Dict, name: []const u8, f: CryptFilter) Error![]const u8 {
        const cfm: []const u8 = switch (f) {
            .identity => return "Identity",
            .rc4 => "V2",
            .aes_128 => "AESV2",
            .aes_256 => "AESV3",
        };
        const fd = try obj.Dict.create(alloc);
        try fd.put(alloc, "Type", .{ .name = "CryptFilter" });
        try fd.put(alloc, "CFM", .{ .name = cfm });
        try fd.put(alloc, "AuthEvent", .{ .name = "DocOpen" });
        try fd.put(alloc, "Length", obj.Object.int(if (f == .aes_256) 32 else s.key_len));
        try cf.put(alloc, name, .{ .dict = fd });
        return name;
    }

    // Reading the /Encrypt dictionary

    fn parseEncryptDict(s: *Security, d: *const obj.Dict) Error!void {
        const filter = d.getName("Filter") orelse "Standard";
        if (!std.mem.eql(u8, filter, "Standard")) return error.UnsupportedEncryption;
        const v = d.getInt("V") orelse 0;
        const p = d.getInt("P") orelse -4;
        s.p = @bitCast(@as(u32, @truncate(@as(u64, @bitCast(p)))));
        s.permissions = .fromInt(p);
        if (d.get("EncryptMetadata")) |em| s.encrypt_metadata = em.asBool() orelse true;

        const o = stringValue(d, "O") orelse return error.UnsupportedEncryption;
        const u = stringValue(d, "U") orelse return error.UnsupportedEncryption;
        copyPadded(&s.o, o);
        copyPadded(&s.u, u);

        switch (v) {
            0, 1, 2 => {
                const r = d.getInt("R") orelse (if (v == 2) @as(i64, 3) else 2);
                if (r < 2 or r > 4) return error.UnsupportedEncryption;
                s.version = @intCast(@max(v, 1));
                s.revision = @intCast(r);
                const bits = d.getInt("Length") orelse 40;
                s.key_len = if (r == 2) 5 else @intCast(std.math.clamp(@divTrunc(bits, 8), 5, 16));
                s.encrypt_metadata = true;
                s.setFilters(.rc4);
            },
            4, 5 => {
                const r = d.getInt("R") orelse (if (v == 4) @as(i64, 4) else 6);
                if (v == 4 and (r < 2 or r > 4)) return error.UnsupportedEncryption;
                if (v == 5 and r != 5 and r != 6) return error.UnsupportedEncryption;
                s.version = @intCast(v);
                s.revision = @intCast(r);
                const cf: ?*const obj.Dict = if (d.get("CF")) |c| c.asDict() else null;
                s.crypt_filters = cf orelse emptyDict();
                const stmf = d.getName("StmF") orelse "Identity";
                const strf = d.getName("StrF") orelse "Identity";
                s.stm_filter = s.filterByName(stmf);
                s.str_filter = s.filterByName(strf);
                s.eff_filter = if (d.getName("EFF")) |n| s.filterByName(n) else s.stm_filter;
                if (v == 5) {
                    s.key_len = 32;
                    const oe = stringValue(d, "OE") orelse return error.UnsupportedEncryption;
                    const ue = stringValue(d, "UE") orelse return error.UnsupportedEncryption;
                    if (oe.len < 32 or ue.len < 32 or o.len < 48 or u.len < 48) return error.UnsupportedEncryption;
                    s.oe = oe[0..32].*;
                    s.ue = ue[0..32].*;
                    if (stringValue(d, "Perms")) |pm| copyPadded(&s.perms, pm);
                } else {
                    var bits = d.getInt("Length") orelse 0;
                    if (bits == 0) {
                        if (cf) |c| if (c.get(stmf)) |fv| if (fv.asDict()) |fd| {
                            bits = fd.getInt("Length") orelse 0;
                            if (bits > 0 and bits < 40) bits *= 8; // given in bytes
                        };
                    }
                    if (bits == 0) bits = 128;
                    s.key_len = @intCast(std.math.clamp(@divTrunc(bits, 8), 5, 16));
                    if (s.stm_filter == .aes_128 or s.str_filter == .aes_128 or s.eff_filter == .aes_128) s.key_len = 16;
                }
                if (s.stm_filter == .aes_256 or s.str_filter == .aes_256 or s.eff_filter == .aes_256) {
                    if (v != 5) return error.UnsupportedEncryption;
                }
            },
            else => return error.UnsupportedEncryption,
        }
        s.method = s.deriveMethod();
    }

    fn deriveMethod(s: *const Security) Method {
        const f = if (s.stm_filter != .identity) s.stm_filter else s.str_filter;
        return switch (f) {
            .rc4 => if (s.key_len <= 5) .rc4_40 else .rc4_128,
            .aes_128 => .aes_128,
            .aes_256 => .aes_256,
            .identity => if (s.version >= 5) .aes_256 else if (s.version == 4) .aes_128 else .rc4_40,
        };
    }

    // R2–R4 (ISO 32000-1 7.6.3.3, 7.6.3.4)

    fn authenticateLegacy(s: *Security, id0: []const u8, password: []const u8) Error!void {
        var conv_buf: [32]u8 = undefined;
        const conv = legacyPassword(password, &conv_buf);
        const candidates = [_][]const u8{ password, conv };
        const n_cand: usize = if (std.mem.eql(u8, conv, password[0..@min(password.len, 32)])) 1 else 2;
        // Owner password first (Algorithm 7), then user password (Algorithm 6).
        // For keys shorter than 128 bits, Ghostscript, poppler and pdf.js
        // iterate MD5 over only the first n bytes in Algorithm 3 step c
        // (the spec, iText and pypdf use all 16): accept both.
        const variants: usize = if (s.revision >= 3 and s.key_len < 16) 2 else 1;
        for (candidates[0..n_cand]) |pw| {
            for (0..variants) |variant| {
                const user_padded = s.userPaddedFromOwner(pw, variant == 1);
                if (s.checkUserPadded(id0, user_padded)) {
                    s.owner_authenticated = true;
                    return;
                }
            }
        }
        for (candidates[0..n_cand]) |pw| {
            if (s.checkUserPadded(id0, padPassword(pw))) return;
        }
        return error.IncorrectPassword;
    }

    /// Algorithm 2 with an already padded password; sets `s.key`.
    fn computeFileKey(s: *Security, id0: []const u8, padded: [32]u8) void {
        var h = Md5.init(.{});
        h.update(&padded);
        h.update(s.o[0..32]);
        var pb: [4]u8 = undefined;
        std.mem.writeInt(i32, &pb, s.p, .little);
        h.update(&pb);
        h.update(id0);
        if (s.revision >= 4 and !s.encrypt_metadata) h.update(&.{ 0xFF, 0xFF, 0xFF, 0xFF });
        var digest: [16]u8 = undefined;
        h.final(&digest);
        const n: usize = s.key_len;
        if (s.revision >= 3) {
            for (0..50) |_| Md5.hash(digest[0..n], &digest, .{});
        }
        @memset(&s.key, 0);
        @memcpy(s.key[0..n], digest[0..n]);
    }

    /// Algorithms 4 and 5: the /U value for the current file key.
    fn computeU(s: *const Security, id0: []const u8, out: *[32]u8) void {
        const k = s.key[0..s.key_len];
        if (s.revision == 2) {
            Rc4.init(k).process(&password_padding, out);
            return;
        }
        var h = Md5.init(.{});
        h.update(&password_padding);
        h.update(id0);
        var x: [16]u8 = undefined;
        h.final(&x);
        rc4Rounds(k, &x, false);
        @memcpy(out[0..16], &x);
        @memset(out[16..], 0);
    }

    /// Algorithm 6 with an already padded password; sets `s.key` on success.
    fn checkUserPadded(s: *Security, id0: []const u8, padded: [32]u8) bool {
        s.computeFileKey(id0, padded);
        var u: [32]u8 = undefined;
        s.computeU(id0, &u);
        const n: usize = if (s.revision == 2) 32 else 16;
        return std.mem.eql(u8, u[0..n], s.u[0..n]);
    }

    /// Algorithm 3 steps a–d: RC4 key derived from the owner password.
    /// `short_rehash` hashes only the first n bytes in step c.
    fn ownerRc4Key(s: *const Security, owner_pw: []const u8, short_rehash: bool, out: *[16]u8) []const u8 {
        const n: usize = if (s.revision == 2) 5 else s.key_len;
        const padded = padPassword(owner_pw);
        Md5.hash(&padded, out, .{});
        if (s.revision >= 3) {
            for (0..50) |_| Md5.hash(if (short_rehash) out[0..n] else out, out, .{});
        }
        return out[0..n];
    }

    /// Algorithm 7 step b: recover the padded user password from /O.
    fn userPaddedFromOwner(s: *const Security, owner_pw: []const u8, short_rehash: bool) [32]u8 {
        var kb: [16]u8 = undefined;
        const k = s.ownerRc4Key(owner_pw, short_rehash, &kb);
        var data: [32]u8 = s.o[0..32].*;
        if (s.revision == 2) {
            Rc4.init(k).process(&data, &data);
        } else {
            rc4Rounds(k, &data, true);
        }
        return data;
    }

    fn createLegacy(s: *Security, id0: []const u8, user_pw_in: []const u8, owner_pw_in: []const u8) void {
        var ub: [32]u8 = undefined;
        var ob: [32]u8 = undefined;
        const user_pw = legacyPassword(user_pw_in, &ub);
        const owner_pw = if (owner_pw_in.len == 0) user_pw else legacyPassword(owner_pw_in, &ob);
        // Algorithm 3: /O.
        var kb: [16]u8 = undefined;
        const k = s.ownerRc4Key(owner_pw, false, &kb);
        var o: [32]u8 = padPassword(user_pw);
        if (s.revision == 2) {
            Rc4.init(k).process(&o, &o);
        } else {
            rc4Rounds(k, &o, false);
        }
        @memset(&s.o, 0);
        @memcpy(s.o[0..32], &o);
        // Algorithms 2 and 4/5: file key and /U.
        s.computeFileKey(id0, padPassword(user_pw));
        var u: [32]u8 = undefined;
        s.computeU(id0, &u);
        @memset(&s.u, 0);
        @memcpy(s.u[0..32], &u);
    }

    // R5/R6 (ISO 32000-2 7.6.4.3.3, 7.6.4.4)

    fn authenticateV5(s: *Security, password: []const u8) Error!void {
        const pw = password[0..@min(password.len, 127)];
        var hash: [32]u8 = undefined;
        // Owner: hash(pw, O validation salt, U) == O[0..32].
        hashV5(s.revision, pw, s.o[32..40], s.u[0..48], &hash);
        if (std.mem.eql(u8, &hash, s.o[0..32])) {
            hashV5(s.revision, pw, s.o[40..48], s.u[0..48], &hash);
            cbcDecrypt(Aes256, hash, @splat(0), &s.oe, &s.key);
            s.owner_authenticated = true;
            return;
        }
        // User: hash(pw, U validation salt) == U[0..32].
        hashV5(s.revision, pw, s.u[32..40], "", &hash);
        if (std.mem.eql(u8, &hash, s.u[0..32])) {
            hashV5(s.revision, pw, s.u[40..48], "", &hash);
            cbcDecrypt(Aes256, hash, @splat(0), &s.ue, &s.key);
            return;
        }
        return error.IncorrectPassword;
    }

    /// Algorithm 10 check: /Perms decrypts to P, 'T'/'F', "adb". Informational
    /// only (many writers get it wrong); returns whether it verified.
    pub fn permsValid(s: *const Security) bool {
        if (s.revision < 5) return true;
        const ctx = Aes256.initDec(s.key);
        var plain: [16]u8 = undefined;
        ctx.decrypt(&plain, &s.perms);
        if (!std.mem.eql(u8, plain[9..12], "adb")) return false;
        return std.mem.readInt(i32, plain[0..4], .little) == s.p;
    }

    fn createV5(s: *Security, user_pw_in: []const u8, owner_pw_in: []const u8) error{RandomUnavailable}!void {
        const io = s.ioOrGlobal();
        const user_pw = user_pw_in[0..@min(user_pw_in.len, 127)];
        const owner_src = if (owner_pw_in.len == 0) user_pw_in else owner_pw_in;
        const owner_pw = owner_src[0..@min(owner_src.len, 127)];
        // File key and salts (validation salt, key salt) for user and owner.
        try secureRandom(io, &s.key);
        var salts: [32]u8 = undefined;
        try secureRandom(io, &salts);
        var hash: [32]u8 = undefined;
        // Algorithm 8: /U and /UE.
        hashV5(s.revision, user_pw, salts[0..8], "", &hash);
        @memcpy(s.u[0..32], &hash);
        @memcpy(s.u[32..48], salts[0..16]);
        hashV5(s.revision, user_pw, salts[8..16], "", &hash);
        cbcEncryptNoPad(Aes256, hash, @splat(0), &s.key, &s.ue);
        // Algorithm 9: /O and /OE.
        hashV5(s.revision, owner_pw, salts[16..24], s.u[0..48], &hash);
        @memcpy(s.o[0..32], &hash);
        @memcpy(s.o[32..48], salts[16..32]);
        hashV5(s.revision, owner_pw, salts[24..32], s.u[0..48], &hash);
        cbcEncryptNoPad(Aes256, hash, @splat(0), &s.key, &s.oe);
        // Algorithm 10: /Perms.
        var plain: [16]u8 = undefined;
        std.mem.writeInt(i32, plain[0..4], s.p, .little);
        @memset(plain[4..8], 0xFF);
        plain[8] = if (s.encrypt_metadata) 'T' else 'F';
        @memcpy(plain[9..12], "adb");
        try secureRandom(io, plain[12..16]);
        Aes256.initEnc(s.key).encrypt(&s.perms, &plain);
    }
};

fn emptyDict() *const obj.Dict {
    const S = struct {
        const d: obj.Dict = .{};
    };
    return &S.d;
}

/// Name of the /Crypt filter in a stream's filter chain (default Identity),
/// or null when the stream has no /Crypt filter. Only direct values are seen.
fn cryptFilterName(dict: *const obj.Dict) ?[]const u8 {
    const fv = dict.get("Filter") orelse return null;
    const pv = dict.get("DecodeParms") orelse dict.get("DP");
    var index: usize = 0;
    switch (fv) {
        .name => |n| if (!std.mem.eql(u8, n, "Crypt")) return null,
        .array => |arr| {
            index = for (arr.items, 0..) |item, i| {
                if (item.isName("Crypt")) break i;
            } else return null;
        },
        else => return null,
    }
    const parms: ?*const obj.Dict = if (pv) |p| switch (p) {
        .dict => |pd| pd,
        .array => |pa| if (index < pa.items.len) pa.items[index].asDict() else null,
        else => null,
    } else null;
    if (parms) |pd| if (pd.getName("Name")) |n| return n;
    return "Identity";
}

fn filterFromDict(fd: *const obj.Dict) CryptFilter {
    const cfm = fd.getName("CFM") orelse return .identity;
    if (std.mem.eql(u8, cfm, "V2")) return .rc4;
    if (std.mem.eql(u8, cfm, "AESV2")) return .aes_128;
    if (std.mem.eql(u8, cfm, "AESV3")) return .aes_256;
    return .identity; // /None and unknown methods: pass through
}

fn stringValue(d: *const obj.Dict, key: []const u8) ?[]const u8 {
    const v = d.get(key) orelse return null;
    return v.asString();
}

fn copyPadded(dst: []u8, src: []const u8) void {
    @memset(dst, 0);
    const n = @min(dst.len, src.len);
    @memcpy(dst[0..n], src[0..n]);
}

fn hexString(alloc: Allocator, bytes: []const u8) Allocator.Error!obj.Object {
    return .{ .string = .{ .bytes = try alloc.dupe(u8, bytes), .hex = true } };
}

fn padPassword(pw: []const u8) [32]u8 {
    var out: [32]u8 = password_padding;
    const n = @min(pw.len, 32);
    @memcpy(out[0..n], pw[0..n]);
    if (n < 32) @memcpy(out[n..], password_padding[0 .. 32 - n]);
    return out;
}

/// R2–R4 passwords are PDFDocEncoding: convert UTF-8 input when it is
/// representable, otherwise use the raw bytes. At most 32 bytes matter.
fn legacyPassword(pw: []const u8, buf: *[32]u8) []const u8 {
    const raw = pw[0..@min(pw.len, 32)];
    const view = std.unicode.Utf8View.init(pw) catch return raw;
    var it = view.iterator();
    var n: usize = 0;
    while (it.nextCodepoint()) |cp| {
        if (n == 32) break;
        buf[n] = textstr.codepointToPdfDoc(cp) orelse return raw;
        n += 1;
    }
    return buf[0..n];
}

/// RC4 with `key`, then (Algorithm 5 step e / Algorithm 3 step g) 19 more
/// passes with each key byte XORed with 1..19. `reverse` runs 19..0
/// (Algorithm 7 step b, R3+).
fn rc4Rounds(key: []const u8, data: []u8, reverse: bool) void {
    var kx: [16]u8 = undefined;
    const n = @min(key.len, 16);
    for (0..20) |step| {
        const i: u8 = @intCast(if (reverse) 19 - step else step);
        for (kx[0..n], key[0..n]) |*d, b| d.* = b ^ i;
        Rc4.init(kx[0..n]).process(data, data);
    }
}

/// R5: SHA-256(pw ‖ salt ‖ udata). R6: ISO 32000-2 Algorithm 2.B.
fn hashV5(r: u8, pw: []const u8, salt: []const u8, udata: []const u8, out: *[32]u8) void {
    var h = Sha256.init(.{});
    h.update(pw);
    h.update(salt);
    h.update(udata);
    if (r < 6) {
        h.final(out);
        return;
    }
    var k_buf: [64]u8 = undefined;
    h.final(k_buf[0..32]);
    var k_len: usize = 32;
    // K1 = 64 × (pw ‖ K ‖ udata); pw ≤ 127, K ≤ 64, udata ≤ 48 bytes.
    var k1_buf: [64 * (127 + 64 + 48)]u8 = undefined;
    const pwl = @min(pw.len, 127);
    const ul = @min(udata.len, 48);
    var round: usize = 0;
    while (true) {
        const seq = pwl + k_len + ul;
        for (0..64) |j| {
            const base = j * seq;
            @memcpy(k1_buf[base..][0..pwl], pw[0..pwl]);
            @memcpy(k1_buf[base + pwl ..][0..k_len], k_buf[0..k_len]);
            @memcpy(k1_buf[base + pwl + k_len ..][0..ul], udata[0..ul]);
        }
        const e = k1_buf[0 .. 64 * seq];
        cbcEncryptInPlace(Aes128, k_buf[0..16].*, k_buf[16..32].*, e);
        // First 16 bytes of E as a big-endian number mod 3 == byte sum mod 3.
        var sum: u32 = 0;
        for (e[0..16]) |b| sum += b;
        switch (sum % 3) {
            0 => {
                Sha256.hash(e, k_buf[0..32], .{});
                k_len = 32;
            },
            1 => {
                Sha384.hash(e, k_buf[0..48], .{});
                k_len = 48;
            },
            else => {
                Sha512.hash(e, k_buf[0..64], .{});
                k_len = 64;
            },
        }
        round += 1;
        if (round >= 64 and e[e.len - 1] <= round - 32) break;
    }
    out.* = k_buf[0..32].*;
}

/// Keys, salts and IVs: from the system's secure source, or not at all.
fn secureRandom(io: std.Io, buf: []u8) error{RandomUnavailable}!void {
    io.randomSecure(buf) catch return error.RandomUnavailable;
}

// RC4

pub const Rc4 = struct {
    s: [256]u8,
    i: u8 = 0,
    j: u8 = 0,

    pub fn init(key: []const u8) Rc4 {
        var r: Rc4 = .{ .s = undefined };
        for (&r.s, 0..) |*b, i| b.* = @intCast(i);
        if (key.len == 0) return r;
        var j: u8 = 0;
        for (0..256) |i| {
            j +%= r.s[i] +% key[i % key.len];
            std.mem.swap(u8, &r.s[i], &r.s[j]);
        }
        return r;
    }

    /// XOR the keystream into `in`, writing `out` (may alias `in`).
    pub fn process(self_in: Rc4, in: []const u8, out: []u8) void {
        var self = self_in;
        self.update(in, out);
    }

    pub fn update(self: *Rc4, in: []const u8, out: []u8) void {
        std.debug.assert(out.len >= in.len);
        for (in, 0..) |b, k| {
            self.i +%= 1;
            self.j +%= self.s[self.i];
            std.mem.swap(u8, &self.s[self.i], &self.s[self.j]);
            out[k] = b ^ self.s[self.s[self.i] +% self.s[self.j]];
        }
    }
};

// AES-CBC

fn cbcEncryptInPlace(comptime Aes: type, key: [Aes.key_bits / 8]u8, iv: [16]u8, buf: []u8) void {
    const ctx = Aes.initEnc(key);
    var prev = iv;
    var i: usize = 0;
    while (i + 16 <= buf.len) : (i += 16) {
        var blk: [16]u8 = buf[i..][0..16].*;
        for (&blk, prev) |*b, p| b.* ^= p;
        ctx.encrypt(buf[i..][0..16], &blk);
        prev = buf[i..][0..16].*;
    }
}

fn cbcDecrypt(comptime Aes: type, key: [Aes.key_bits / 8]u8, iv: [16]u8, in: []const u8, out: []u8) void {
    const ctx = Aes.initDec(key);
    var prev = iv;
    var i: usize = 0;
    while (i + 16 <= in.len) : (i += 16) {
        const c: [16]u8 = in[i..][0..16].*;
        var blk: [16]u8 = undefined;
        ctx.decrypt(&blk, &c);
        for (&blk, prev) |*b, p| b.* ^= p;
        out[i..][0..16].* = blk;
        prev = c;
    }
}

fn cbcEncryptNoPad(comptime Aes: type, key: [Aes.key_bits / 8]u8, iv: [16]u8, in: []const u8, out: []u8) void {
    @memcpy(out[0..in.len], in);
    cbcEncryptInPlace(Aes, key, iv, out[0..in.len]);
}

/// IV ‖ AES-CBC(data ‖ PKCS#5 padding).
fn aesEncrypt(comptime Aes: type, alloc: Allocator, key: [Aes.key_bits / 8]u8, iv: [16]u8, data: []const u8) Allocator.Error![]u8 {
    const pad: usize = 16 - data.len % 16;
    const out = try alloc.alloc(u8, 16 + data.len + pad);
    @memcpy(out[0..16], &iv);
    @memcpy(out[16..][0..data.len], data);
    @memset(out[16 + data.len ..], @intCast(pad));
    cbcEncryptInPlace(Aes, key, iv, out[16..]);
    return out;
}

/// Inverse of `aesEncrypt`, tolerant of damage: data shorter than an IV is
/// returned unchanged, a trailing partial block is ignored, and invalid
/// padding is left in place.
fn aesDecrypt(comptime Aes: type, alloc: Allocator, key: [Aes.key_bits / 8]u8, data: []const u8) Allocator.Error![]const u8 {
    if (data.len < 16) return data;
    const body = data[16..];
    const n = body.len - body.len % 16;
    if (n == 0) return "";
    const out = try alloc.alloc(u8, n);
    cbcDecrypt(Aes, key, data[0..16].*, body[0..n], out);
    const pad = out[n - 1];
    var len = n;
    if (pad >= 1 and pad <= 16) {
        const ok = for (out[n - pad ..]) |b| {
            if (b != pad) break false;
        } else true;
        if (ok) len = n - pad;
    }
    return out[0..len];
}

const testing = std.testing;

fn hexToBytes(comptime hex: []const u8) [hex.len / 2]u8 {
    @setEvalBranchQuota(10_000);
    var out: [hex.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, hex) catch unreachable;
    return out;
}

test "rc4 known answers" {
    const cases = [_]struct { key: []const u8, plain: []const u8, cipher: []const u8 }{
        .{ .key = "Key", .plain = "Plaintext", .cipher = &hexToBytes("BBF316E8D940AF0AD3") },
        .{ .key = "Wiki", .plain = "pedia", .cipher = &hexToBytes("1021BF0420") },
        .{ .key = "Secret", .plain = "Attack at dawn", .cipher = &hexToBytes("45A01F645FC35B383552544B9BF5") },
    };
    for (cases) |c| {
        var out: [32]u8 = undefined;
        Rc4.init(c.key).process(c.plain, out[0..c.plain.len]);
        try testing.expectEqualSlices(u8, c.cipher, out[0..c.plain.len]);
    }
    // RFC 6229: 40-bit key 0102030405, keystream offset 0.
    var zeros: [16]u8 = @splat(0);
    Rc4.init(&hexToBytes("0102030405")).process(&zeros, &zeros);
    try testing.expectEqualSlices(u8, &hexToBytes("b2396305f03dc027ccc3524a0a1118a8"), &zeros);
}

test "aes-cbc known answers (SP 800-38A F.2.1, F.2.5)" {
    const iv = hexToBytes("000102030405060708090a0b0c0d0e0f");
    var b1 = hexToBytes("6bc1bee22e409f96e93d7e117393172aae2d8a571e03ac9c9eb76fac45af8e51");
    cbcEncryptInPlace(Aes128, hexToBytes("2b7e151628aed2a6abf7158809cf4f3c"), iv, &b1);
    try testing.expectEqualSlices(u8, &hexToBytes("7649abac8119b246cee98e9b12e9197d5086cb9b507219ee95db113a917678b2"), &b1);
    var b2 = hexToBytes("6bc1bee22e409f96e93d7e117393172aae2d8a571e03ac9c9eb76fac45af8e51");
    const k256 = hexToBytes("603deb1015ca71be2b73aef0857d77811f352c073b6108d72d9810a30914dff4");
    cbcEncryptInPlace(Aes256, k256, iv, &b2);
    try testing.expectEqualSlices(u8, &hexToBytes("f58c4c04d6e5f1ba779eabfb5f7bfbd69cfc4e967edb808d679f777bc6702c7d"), &b2);
    var back: [32]u8 = undefined;
    cbcDecrypt(Aes256, k256, iv, &b2, &back);
    try testing.expectEqualSlices(u8, &hexToBytes("6bc1bee22e409f96e93d7e117393172aae2d8a571e03ac9c9eb76fac45af8e51"), &back);
}

test "aes padding round trip and tolerance" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const key: [16]u8 = @splat(7);
    const iv: [16]u8 = @splat(9);
    for ([_]usize{ 0, 1, 15, 16, 17, 100 }) |len| {
        const plain = try gpa.alloc(u8, len);
        for (plain, 0..) |*b, i| b.* = @truncate(i *% 31);
        const enc = try aesEncrypt(Aes128, gpa, key, iv, plain);
        try testing.expectEqual(@as(usize, 16 + (len / 16 + 1) * 16), enc.len);
        const dec = try aesDecrypt(Aes128, gpa, key, enc);
        try testing.expectEqualSlices(u8, plain, dec);
    }
    // Short data passes through; IV only gives the empty string.
    try testing.expectEqualStrings("abc", try aesDecrypt(Aes128, gpa, key, "abc"));
    try testing.expectEqualStrings("", try aesDecrypt(Aes128, gpa, key, &iv));
}

test "algorithm 2.B known answers (pypdf AlgV5.calculate_hash)" {
    // Reference values from pypdf 7.2 `AlgV5.calculate_hash(6, pw, salt, udata)`.
    var out: [32]u8 = undefined;
    hashV5(6, "", &hexToBytes("0001020304050607"), "", &out);
    try testing.expectEqualSlices(u8, &hexToBytes(kat_r6_empty), &out);
    hashV5(6, "user", &hexToBytes("0102030405060708"), "", &out);
    try testing.expectEqualSlices(u8, &hexToBytes(kat_r6_user), &out);
    var udata: [48]u8 = undefined;
    for (&udata, 0..) |*b, i| b.* = @intCast(i);
    hashV5(6, "owner", &hexToBytes("f0e0d0c0b0a09080"), &udata, &out);
    try testing.expectEqualSlices(u8, &hexToBytes(kat_r6_owner), &out);
}

const kat_r6_empty = "1403c04eb647d2e60452dfc4eb0a5e0cf322e8a83a759eabbd17d498a93ba041";
const kat_r6_user = "17424b40ead366f7ddef0ff073608aa68ba701714b5cef3409b94c4ffa763726";
const kat_r6_owner = "a9d3621cedeac3be245fcdf121435aa477157f45ed266903104fa47fa3630473";

test "legacy password conversion" {
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("abc", legacyPassword("abc", &buf));
    try testing.expectEqualSlices(u8, "caf\xE9", legacyPassword("caf\xC3\xA9", &buf));
    // Not representable (CJK): raw bytes.
    try testing.expectEqualSlices(u8, "\xE4\xB8\xAD", legacyPassword("\xE4\xB8\xAD", &buf));
}

// Round trips through the writer and the document loader

const xmp_packet = "<?xpacket begin='' id='W5M0MpCehiHzreSzNTczkc9d'?><x:xmpmeta xmlns:x='adobe:ns:meta/'/><?xpacket end='w'?>";

/// A small document with an /Info string, a page with a string in its
/// dictionary and (optionally) an XMP metadata stream.
fn testDoc(gpa: Allocator, with_meta: bool) !*@import("document.zig").Document {
    const document = @import("document.zig");
    const src = try document.buildTestPdf(gpa, 2);
    defer gpa.free(src);
    const doc = try document.Document.open(gpa, src, .{});
    errdefer doc.deinit();
    const a = doc.allocator();
    const info = try obj.Dict.create(a);
    try info.put(a, "Title", obj.Object.str("Secret title \xE9"));
    try doc.trailer.put(a, "Info", .{ .ref = try doc.add(.{ .dict = info }) });
    const page = try doc.pageDict(0);
    try page.put(a, "PieceInfo", obj.Object.str("page string"));
    if (with_meta) {
        const md = try obj.Dict.create(a);
        try md.put(a, "Type", .{ .name = "Metadata" });
        try md.put(a, "Subtype", .{ .name = "XML" });
        const ref = try doc.addStream(md, xmp_packet);
        try (try doc.catalog()).put(a, "Metadata", .{ .ref = ref });
    }
    return doc;
}

fn expectDecrypted(doc: *@import("document.zig").Document) !void {
    const c1 = try doc.pageContents(try doc.pageDict(0));
    try testing.expect(std.mem.indexOf(u8, c1, "(Page 1)") != null);
    const c2 = try doc.pageContents(try doc.pageDict(1));
    try testing.expect(std.mem.indexOf(u8, c2, "(Page 2)") != null);
    const info = (try doc.info()).?;
    try testing.expectEqualStrings("Secret title \xE9", (try doc.getString(info, "Title")).?);
    try testing.expectEqualStrings("page string", (try doc.getString(try doc.pageDict(0), "PieceInfo")).?);
}

test "round trip: every method, with and without object streams" {
    const document = @import("document.zig");
    const writer = @import("writer.zig");
    const gpa = testing.allocator;
    for (std.enums.values(Method)) |m| {
        for ([_]bool{ false, true }) |objstm| {
            const doc = try testDoc(gpa, false);
            defer doc.deinit();
            var perms: Permissions = .none;
            perms.print = true;
            const out = try writer.saveToBytes(doc, gpa, .{
                .object_streams = objstm,
                .encrypt = .{ .method = m, .user_password = "u", .owner_password = "o", .permissions = perms, .io = testing.io },
            });
            defer gpa.free(out);
            try testing.expect(std.mem.indexOf(u8, out, "(Page 1)") == null);
            try testing.expect(std.mem.indexOf(u8, out, "Secret") == null);
            try testing.expect(std.mem.indexOf(u8, out, "page string") == null);
            {
                const d = try document.Document.open(gpa, out, .{ .password = "u" });
                defer d.deinit();
                const sec = d.security.?;
                try testing.expect(!sec.owner_authenticated);
                try testing.expectEqual(m, sec.method);
                // R2 (rc4_40) only carries bits 3-6; the rest read as set.
                const want: i64 = if (m == .rc4_40)
                    @as(i32, @bitCast((@as(u32, @bitCast(@as(i32, @intCast(perms.toInt())))) & 0x3C) | 0xFFFF_FFC0))
                else
                    perms.toInt();
                try testing.expectEqual(want, sec.permissions.toInt());
                try testing.expect(sec.permsValid());
                try expectDecrypted(d);
            }
            {
                const d = try document.Document.open(gpa, out, .{ .password = "o" });
                defer d.deinit();
                try testing.expect(d.security.?.owner_authenticated);
                try expectDecrypted(d);
            }
            try testing.expectError(error.IncorrectPassword, document.Document.open(gpa, out, .{ .password = "x" }));
            try testing.expectError(error.IncorrectPassword, document.Document.open(gpa, out, .{}));
        }
    }
}

test "round trip: empty user password, owner-only protection" {
    const document = @import("document.zig");
    const writer = @import("writer.zig");
    const gpa = testing.allocator;
    for (std.enums.values(Method)) |m| {
        const doc = try testDoc(gpa, false);
        defer doc.deinit();
        const out = try writer.saveToBytes(doc, gpa, .{ .encrypt = .{ .method = m, .owner_password = "owner pw", .io = testing.io } });
        defer gpa.free(out);
        {
            const d = try document.Document.open(gpa, out, .{});
            defer d.deinit();
            try testing.expect(!d.security.?.owner_authenticated);
            try expectDecrypted(d);
        }
        {
            const d = try document.Document.open(gpa, out, .{ .password = "owner pw" });
            defer d.deinit();
            try testing.expect(d.security.?.owner_authenticated);
            try expectDecrypted(d);
        }
        // A wrong password is rejected.
        try testing.expectError(error.IncorrectPassword, document.Document.open(gpa, out, .{ .password = "nope" }));
    }
}

test "round trip: no owner password means the user password is the owner password" {
    const document = @import("document.zig");
    const writer = @import("writer.zig");
    const gpa = testing.allocator;
    for (std.enums.values(Method)) |m| {
        const doc = try testDoc(gpa, false);
        defer doc.deinit();
        const out = try writer.saveToBytes(doc, gpa, .{ .encrypt = .{ .method = m, .user_password = "caf\xC3\xA9", .io = testing.io } });
        defer gpa.free(out);
        const d = try document.Document.open(gpa, out, .{ .password = "caf\xC3\xA9" });
        defer d.deinit();
        try testing.expect(d.security.?.owner_authenticated);
        try expectDecrypted(d);
    }
}

test "round trip: EncryptMetadata false" {
    const document = @import("document.zig");
    const writer = @import("writer.zig");
    const gpa = testing.allocator;
    for ([_]Method{ .rc4_128, .aes_128, .aes_256 }) |m| {
        const doc = try testDoc(gpa, true);
        defer doc.deinit();
        const out = try writer.saveToBytes(doc, gpa, .{ .encrypt = .{ .method = m, .user_password = "u", .encrypt_metadata = false, .io = testing.io } });
        defer gpa.free(out);
        try testing.expect(std.mem.indexOf(u8, out, xmp_packet) != null);
        try testing.expect(std.mem.indexOf(u8, out, "/EncryptMetadata false") != null);
        const d = try document.Document.open(gpa, out, .{ .password = "u" });
        defer d.deinit();
        try testing.expect(!d.security.?.encrypt_metadata);
        try expectDecrypted(d);
        const ms = (try d.getStream(try d.catalog(), "Metadata")).?;
        try testing.expectEqualStrings(xmp_packet, try d.decodeStream(ms));
    }
    const doc = try testDoc(gpa, true);
    defer doc.deinit();
    try testing.expectError(error.UnsupportedEncryption, writer.saveToBytes(doc, gpa, .{ .encrypt = .{ .method = .rc4_40, .encrypt_metadata = false, .io = testing.io } }));
}

test "fresh keys and IVs for every save" {
    const writer = @import("writer.zig");
    const gpa = testing.allocator;
    const doc = try testDoc(gpa, false);
    defer doc.deinit();
    const a = try writer.saveToBytes(doc, gpa, .{ .encrypt = .{ .method = .aes_256, .user_password = "u", .io = testing.io } });
    defer gpa.free(a);
    const b = try writer.saveToBytes(doc, gpa, .{ .encrypt = .{ .method = .aes_256, .user_password = "u" } });
    defer gpa.free(b);
    try testing.expect(!std.mem.eql(u8, a, b));
}

// Known answers from other producers (file keys as computed by pypdf 7.2)

const Kat = struct {
    v: i64,
    r: i64,
    length: i64,
    p: i64,
    o: []const u8,
    u: []const u8,
    oe: []const u8 = "",
    ue: []const u8 = "",
    perms: []const u8 = "",
    id0: []const u8,
    key: []const u8,
    method: Method,
};

fn katDict(alloc: Allocator, k: Kat) !*obj.Dict {
    const d = try obj.Dict.create(alloc);
    try d.put(alloc, "Filter", .{ .name = "Standard" });
    try d.put(alloc, "V", obj.Object.int(k.v));
    try d.put(alloc, "R", obj.Object.int(k.r));
    try d.put(alloc, "Length", obj.Object.int(k.length));
    try d.put(alloc, "P", obj.Object.int(k.p));
    try d.put(alloc, "O", obj.Object.str(k.o));
    try d.put(alloc, "U", obj.Object.str(k.u));
    if (k.v == 5) {
        try d.put(alloc, "OE", obj.Object.str(k.oe));
        try d.put(alloc, "UE", obj.Object.str(k.ue));
        try d.put(alloc, "Perms", obj.Object.str(k.perms));
        const std_cf = try obj.Dict.create(alloc);
        try std_cf.put(alloc, "CFM", .{ .name = "AESV3" });
        try std_cf.put(alloc, "AuthEvent", .{ .name = "DocOpen" });
        try std_cf.put(alloc, "Length", obj.Object.int(32));
        const cf = try obj.Dict.create(alloc);
        try cf.put(alloc, "StdCF", .{ .dict = std_cf });
        try d.put(alloc, "CF", .{ .dict = cf });
        try d.put(alloc, "StmF", .{ .name = "StdCF" });
        try d.put(alloc, "StrF", .{ .name = "StdCF" });
    }
    return d;
}

const kats = [_]Kat{
    .{ // pdftk-java 3.3.3 encrypt_128bit (iText)
        .v = 2,
        .r = 3,
        .length = 128,
        .p = -3904,
        .method = .rc4_128,
        .o = &hexToBytes("b73d47310712bcc355dd56aeb163b480d3cd7a289109089a6ea6699ab53d09f7"),
        .u = &hexToBytes("461aa0f4aeb3e8031a45745dbf93816800000000000000000000000000000000"),
        .id0 = &hexToBytes("fd5fe60bc96d3db49f8c0017d2102dce"),
        .key = &hexToBytes("c2c0585a1ad418e3db1d62d7582fc9d7"),
    },
    .{ // Ghostscript 10.08 -dEncryptionR=3 -dKeyLength=56 (short owner rehash)
        .v = 2,
        .r = 3,
        .length = 56,
        .p = -4,
        .method = .rc4_128,
        .o = &hexToBytes("277b734d0eb34446efed447081b2ca724bda864a664da3be73090e5219702d92"),
        .u = &hexToBytes("747e3b53a794c9f2a421f80269d455ab28bf4e5e4e758a4164004e56fffa0108"),
        .id0 = &hexToBytes("c4c96361f39bfbe838e75aac9475a339"),
        .key = &hexToBytes("6e587883127b90"),
    },
    .{ // pypdf 7.2 AES-256 (R6)
        .v = 5,
        .r = 6,
        .length = 256,
        .p = 4294967292,
        .method = .aes_256,
        .o = &hexToBytes("186e5dc425169f5add72ec6ee69ebc14b4211abe833ab3a1e77a764f37d4697fc9d305214d71f4de7f995e58857a080b"),
        .u = &hexToBytes("f8d26a52f89e27fa884f65fe2bcb142c76f38e401c313ff5e776b0dfb8d72b411ee8082382e85b852ae82aee20454d01"),
        .oe = &hexToBytes("1742794140659fc1b66e6d5b226837d768230942f42f7b81db005eb7b1d367f1"),
        .ue = &hexToBytes("b080616c5350bcff7d5501a72eda1c7bd20d8df1c208ee268e18304a1e4dfe4a"),
        .perms = &hexToBytes("5a186dea40e3a019435a5b77183419db"),
        .id0 = &hexToBytes("09bd816137c27d47828520a3bf809d19"),
        .key = &hexToBytes("4d4aca9c1634365ce5df94fe622928db741c5025917fe9f4dd13efcb317c6be4"),
    },
    .{ // pypdf 7.2 AES-256-R5 (Adobe extension level 3)
        .v = 5,
        .r = 5,
        .length = 256,
        .p = 4294967292,
        .method = .aes_256,
        .o = &hexToBytes("e5d26fb2d88b3c539aaeb0c64ce3f393b9ae8013740a40fcf89a5e17d452b947b2886268ae18873b2e1a76ac76b36f71"),
        .u = &hexToBytes("5c373b8d8003673489dffcb8fa7757ed75f918118377164778f499df254c7f8480a1098f3561e6d4186bdb7f20021fbe"),
        .oe = &hexToBytes("266c29f4bc0a822b6cc07d8b7a332562b336c2bb2a55435593a9fb75fc852c6a"),
        .ue = &hexToBytes("545085a254add975f8b094f5dcd619a0a6ab410e8a9a97778444deb363a2533f"),
        .perms = &hexToBytes("fb52c0ca2e89468c4a89fa92e28facc9"),
        .id0 = &hexToBytes("8dbc9853e6a481f08acfecaaa44ec2a3"),
        .key = &hexToBytes("c567c2b0af9db22f1144925730699d1f008a7893605f31646a3b1f5d15cf7610"),
    },
};

test "known answers: file keys of pdftk, Ghostscript and pypdf files" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (kats) |k| {
        const d = try katDict(a, k);
        const user = try Security.open(a, d, k.id0, "U");
        try testing.expect(!user.owner_authenticated);
        try testing.expectEqualSlices(u8, k.key, user.key[0..user.key_len]);
        try testing.expectEqual(k.method, user.method);
        try testing.expect(user.permsValid());
        try testing.expectEqual(Permissions.fromInt(k.p).toInt(), user.permissions.toInt());
        const owner = try Security.open(a, d, k.id0, "O");
        try testing.expect(owner.owner_authenticated);
        try testing.expectEqualSlices(u8, k.key, owner.key[0..owner.key_len]);
        try testing.expectError(error.IncorrectPassword, Security.open(a, d, k.id0, "u"));
        try testing.expectError(error.IncorrectPassword, Security.open(a, d, k.id0, ""));
    }
}

test "unsupported handlers" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = try katDict(a, kats[0]);
    try d.put(a, "Filter", .{ .name = "Adobe.PubSec" });
    try testing.expectError(error.UnsupportedEncryption, Security.open(a, d, kats[0].id0, ""));
    try d.put(a, "Filter", .{ .name = "Standard" });
    try d.put(a, "V", obj.Object.int(3));
    try testing.expectError(error.UnsupportedEncryption, Security.open(a, d, kats[0].id0, ""));
    try d.put(a, "V", obj.Object.int(2));
    try d.put(a, "R", obj.Object.int(7));
    try testing.expectError(error.UnsupportedEncryption, Security.open(a, d, kats[0].id0, ""));
}

test "crypt filters: Identity strings, EFF, /Crypt stream filter, metadata" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const id0 = "0123456789abcdef";
    const w = try Security.create(a, .{ .method = .aes_128, .user_password = "u", .encrypt_metadata = false, .io = testing.io }, id0);
    const d = try w.toDict(a);
    try d.put(a, "StrF", .{ .name = "Identity" });
    try d.put(a, "EFF", .{ .name = "Identity" });
    try testing.expect(d.remove("Length")); // CF /Length 16 (bytes) must be used
    const s = try Security.open(a, d, id0, "u");
    try testing.expectEqual(CryptFilter.identity, s.str_filter);
    try testing.expectEqual(CryptFilter.aes_128, s.stm_filter);
    try testing.expectEqual(CryptFilter.identity, s.eff_filter);
    try testing.expectEqual(@as(u8, 16), s.key_len);
    try testing.expectEqualSlices(u8, w.key[0..16], s.key[0..16]);
    const ref: obj.Ref = .{ .num = 12, .gen = 3 };
    try testing.expectEqualStrings("plain", try s.decryptString(a, ref, "plain"));

    const plain_dict = try obj.Dict.create(a);
    const enc = try w.encryptStream(a, ref, plain_dict, "stream data");
    try testing.expectEqualStrings("stream data", try s.decryptStream(a, ref, plain_dict, enc));

    const ef = try obj.Dict.create(a);
    try ef.put(a, "Type", .{ .name = "EmbeddedFile" });
    try testing.expectEqualStrings("raw", try s.decryptStream(a, ref, ef, "raw"));

    const meta = try obj.Dict.create(a);
    try meta.put(a, "Type", .{ .name = "Metadata" });
    try testing.expectEqualStrings("<xmp/>", try s.decryptStream(a, ref, meta, "<xmp/>"));
    try testing.expectEqualStrings("<xmp/>", try w.encryptStream(a, ref, meta, "<xmp/>"));

    const xref = try obj.Dict.create(a);
    try xref.put(a, "Type", .{ .name = "XRef" });
    try testing.expectEqualStrings("xref", try s.decryptStream(a, ref, xref, "xref"));

    // /Filter [/Crypt /FlateDecode] /DecodeParms [<</Name /Identity>> null]
    const crypt_dict = try obj.Dict.create(a);
    try crypt_dict.put(a, "Filter", try obj.Object.newArray(a, &.{ .{ .name = "Crypt" }, .{ .name = "FlateDecode" } }));
    const np = try obj.Dict.create(a);
    try np.put(a, "Name", .{ .name = "Identity" });
    try crypt_dict.put(a, "DecodeParms", try obj.Object.newArray(a, &.{ .{ .dict = np }, .null }));
    try testing.expectEqualStrings("as is", try s.decryptStream(a, ref, crypt_dict, "as is"));
    // ... and naming the standard filter decrypts.
    try np.put(a, "Name", .{ .name = "StdCF" });
    try testing.expectEqualStrings("stream data", try s.decryptStream(a, ref, crypt_dict, enc));
}

test "producer fixtures (tests/fixtures/crypt)" {
    const document = @import("document.zig");
    const gpa = testing.allocator;
    const io = testing.io;
    const Fixture = struct { name: []const u8, method: Method, user: []const u8 = "U", literal_text: bool = true };
    const fixtures = [_]Fixture{
        .{ .name = "pdftk-rc4-40.pdf", .method = .rc4_40 },
        .{ .name = "pdftk-rc4-128.pdf", .method = .rc4_128 },
        .{ .name = "pdftk-aes-128.pdf", .method = .aes_128 },
        .{ .name = "pdftk-rc4-128-owner-only.pdf", .method = .rc4_128, .user = "" },
        .{ .name = "gs-r2-rc4-40.pdf", .method = .rc4_40, .literal_text = false },
        .{ .name = "gs-r3-rc4-56.pdf", .method = .rc4_128, .literal_text = false },
        .{ .name = "pypdf-aes-256-r5.pdf", .method = .aes_256 },
        .{ .name = "pypdf-aes-256-r6.pdf", .method = .aes_256 },
        .{ .name = "pypdf-aes-256-r6-owner-only.pdf", .method = .aes_256, .user = "" },
    };
    var dir = std.Io.Dir.cwd().openDir(io, "tests/fixtures/crypt", .{}) catch return error.SkipZigTest;
    defer dir.close(io);
    for (fixtures) |f| {
        const bytes = try dir.readFileAlloc(io, f.name, gpa, .unlimited);
        defer gpa.free(bytes);
        for ([_][]const u8{ f.user, "O" }) |pw| {
            const doc = document.Document.open(gpa, bytes, .{ .password = pw }) catch |err| {
                std.debug.print("{s} with '{s}': {t}\n", .{ f.name, pw, err });
                return err;
            };
            defer doc.deinit();
            const sec = doc.security.?;
            try testing.expectEqual(f.method, sec.method);
            try testing.expectEqual(std.mem.eql(u8, pw, "O"), sec.owner_authenticated);
            try testing.expectEqual(@as(usize, 2), try doc.pageCount());
            for (0..2) |i| {
                const c = try doc.pageContents(try doc.pageDict(i));
                if (f.literal_text) {
                    var buf: [16]u8 = undefined;
                    const want = try std.fmt.bufPrint(&buf, "(Page {d})", .{i + 1});
                    try testing.expect(std.mem.indexOf(u8, c, want) != null);
                } else {
                    try testing.expect(std.mem.indexOf(u8, c, "Tf") != null);
                }
            }
        }
        try testing.expectError(error.IncorrectPassword, document.Document.open(gpa, bytes, .{ .password = "wrong" }));
    }
}
