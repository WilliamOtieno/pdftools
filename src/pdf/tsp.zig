//! RFC 3161 time stamps from a time-stamping authority (TSA): the
//! request (a SHA-256 message imprint, a nonce, certReq), the HTTP
//! exchange (application/timestamp-query) and the checks on the answer
//! before its token goes into a signature.

const std = @import("std");
const Allocator = std.mem.Allocator;
const der = @import("der.zig");
const x509 = @import("x509.zig");
const cms = @import("cms.zig");
const net = @import("net.zig");
const HashAlg = x509.HashAlg;

pub const Error = error{
    /// The TSA could not be reached, refused, or answered something that
    /// failed a check; `Client.problem` says which.
    TimeStampFailed,
} || Allocator.Error;

/// A TimeStampReq for the `alg` digest `imprint`.
pub fn request(a: Allocator, alg: HashAlg, imprint: []const u8, nonce: []const u8, cert_req: bool) Allocator.Error![]u8 {
    const mi = try der.encode(a, der.tag.sequence, &.{
        try der.encode(a, der.tag.sequence, &.{ try der.encodeOid(a, alg.oid()), "\x05\x00" }),
        try der.encode(a, der.tag.octet_string, &.{imprint}),
    });
    return der.encode(a, der.tag.sequence, &.{
        "\x02\x01\x01",
        mi,
        try der.encodeUnsigned(a, nonce),
        if (cert_req) "\x01\x01\xff" else "",
    });
}

pub const Status = struct {
    /// PKIStatus: 0 granted, 1 granted with modifications, 2 rejection,
    /// 3 waiting, 4 revocation warning, 5 revocation notification.
    code: i64,
    text: ?[]const u8 = null,
    /// PKIFailureInfo bits, first octet in the high byte.
    fail_info: u32 = 0,

    pub fn granted(s: Status) bool {
        return s.code == 0 or s.code == 1;
    }
};

pub const Response = struct {
    status: Status,
    /// The TimeStampToken (a ContentInfo), when granted.
    token: ?[]const u8,
};

/// Parse a TimeStampResp.
pub fn parseResponse(a: Allocator, bytes: []const u8) (der.Error || Allocator.Error)!Response {
    const top = try der.parse(bytes);
    if (top.tag != der.tag.sequence) return error.InvalidDer;
    var r = top.reader();
    var sr = (try r.expect(der.tag.sequence)).reader();
    var status: Status = .{ .code = try (try sr.expect(der.tag.integer)).smallInt() };
    if (try sr.optional(der.tag.sequence)) |free| {
        var parts: std.ArrayList([]const u8) = .empty;
        var fr = free.reader();
        while (!fr.atEnd()) {
            const e = try fr.next();
            if (e.tag == der.tag.utf8_string) try parts.append(a, e.body);
        }
        if (parts.items.len > 0) status.text = try std.mem.join(a, "; ", parts.items);
    }
    if (try sr.optional(der.tag.bit_string)) |bits| {
        if (bits.body.len > 1) {
            for (bits.body[1..@min(bits.body.len, 5)], 0..) |b, i| status.fail_info |= @as(u32, b) << @intCast(24 - 8 * i);
        }
    }
    const token = try r.optional(der.tag.sequence);
    return .{ .status = status, .token = if (token) |t| t.raw else null };
}

/// PKIFailureInfo bit names, most significant first.
const fail_names = [_]struct { u5, []const u8 }{
    .{ 0, "unrecognized or unsupported algorithm" },
    .{ 2, "transaction not permitted or supported" },
    .{ 5, "the request is malformed" },
    .{ 14, "the TSA's time is not available" },
    .{ 15, "the requested policy is not supported" },
    .{ 16, "the requested extension is not supported" },
    .{ 17, "additional information is not available" },
    .{ 25, "the TSA failed (system failure)" },
};

/// Talks to one TSA.
pub const Client = struct {
    fetcher: net.Fetcher,
    io: std.Io,
    url: []const u8,
    /// HTTP basic authentication.
    user: ?[]const u8 = null,
    password: ?[]const u8 = null,
    /// The TSA may be at an address that is not public, or on another
    /// port than its scheme's (`--online-private`).
    allow_private: bool = false,
    problem_buf: [320]u8 = undefined,
    problem_len: usize = 0,

    /// Why the last `stamp` failed.
    pub fn problem(c: *const Client) []const u8 {
        return c.problem_buf[0..c.problem_len];
    }

    /// A checked time-stamp token over the SHA-256 digest `digest`.
    pub fn stamp(c: *Client, a: Allocator, digest: []const u8) Error![]const u8 {
        // Eight random bytes, the high bit clear so that the INTEGER is
        // positive and its length fixed.
        var nonce: [8]u8 = undefined;
        c.io.random(&nonce);
        nonce[0] = (nonce[0] & 0x7F) | 0x40;
        const body = try request(a, .sha256, digest, &nonce, true);
        const auth = if (c.user) |u| try net.basicAuth(a, u, c.password orelse "") else null;
        const resp = c.fetcher.fetch(a, .{
            .url = c.url,
            .method = .POST,
            .body = body,
            .content_type = "application/timestamp-query",
            .accept = "application/timestamp-reply",
            .authorization = auth,
            .max_size = 1 << 20,
            .allow_https = true,
            .allow_private = c.allow_private,
        }) catch |err| return c.fail("cannot reach the time-stamping authority: {s}", .{switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Timeout => "no answer in time",
            error.ResponseTooLarge => "the answer is too large",
            error.UnsupportedUrl => "unsupported URL (http: or https: only)",
            error.BadRedirect => "redirected",
            error.UnsupportedEncoding => "compressed answer",
            error.RefusedAddress => "its address is not public, or its port not the default one (allow these with --online-private)",
            error.ConcurrencyUnavailable => "requests cannot be given a time limit here",
            error.NetworkError, error.Canceled => "the connection failed",
        }});
        if (resp.status != 200) return c.fail("the time-stamping authority answered HTTP status {d}", .{resp.status});
        return c.check(a, resp.body, digest, &nonce);
    }

    /// The checks on a TimeStampResp for `digest` and `nonce`.
    pub fn check(c: *Client, a: Allocator, bytes: []const u8, digest: []const u8, nonce: []const u8) Error![]const u8 {
        const resp = parseResponse(a, bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return c.fail("the time-stamping authority's answer is not a time-stamp response", .{}),
        };
        if (!resp.status.granted()) {
            var why: std.ArrayList([]const u8) = .empty;
            if (resp.status.text) |t| try why.append(a, t);
            for (fail_names) |f| if (resp.status.fail_info & (@as(u32, 1) << @intCast(31 - @as(u32, f[0]))) != 0) try why.append(a, f[1]);
            const what = switch (resp.status.code) {
                2 => "rejected the request",
                3 => "asked to wait",
                4, 5 => "reported a revocation of its certificate",
                else => "refused the request",
            };
            if (why.items.len == 0) return c.fail("the time-stamping authority {s} (status {d})", .{ what, resp.status.code });
            return c.fail("the time-stamping authority {s}: {s}", .{ what, try std.mem.join(a, "; ", why.items) });
        }
        const token = resp.token orelse return c.fail("the time-stamping authority granted the request but sent no token", .{});
        const ts = cms.parseTimeStamp(a, token) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return c.fail("the time-stamp token is malformed", .{}),
        };
        if (ts.imprint_alg != .sha256 or !std.mem.eql(u8, ts.imprint, digest))
            return c.fail("the time-stamp token is for other data (its message imprint does not match)", .{});
        const n = ts.nonce orelse return c.fail("the time-stamp token has no nonce", .{});
        if (!sameInteger(n, nonce)) return c.fail("the time-stamp token's nonce does not match the request (a replayed answer?)", .{});
        if (!ts.result.ok()) return c.fail("the time-stamp token's signature does not verify: {s}", .{ts.result.problem orelse "?"});
        const cert = ts.result.cert orelse return c.fail("the time-stamp token does not include the authority's certificate", .{});
        if (!cert.hasKeyPurpose(x509.oids.kp_time_stamping))
            return c.fail("the time-stamp token is signed by '{s}', whose certificate is not for time stamping", .{try nameOf(a, cert.subject)});
        if (!cert.validAt(ts.time))
            return c.fail("the certificate of '{s}' was not valid at the time stamp's time", .{try nameOf(a, cert.subject)});
        return token;
    }

    fn fail(c: *Client, comptime fmt: []const u8, args: anytype) Error {
        var w: std.Io.Writer = .fixed(&c.problem_buf);
        w.print(fmt, args) catch {
            // Cut long messages short.
            @memcpy(c.problem_buf[c.problem_buf.len - 3 ..], "...");
            w.end = c.problem_buf.len;
        };
        c.problem_len = w.end;
        return error.TimeStampFailed;
    }
};

fn nameOf(a: Allocator, name: []const u8) Allocator.Error![]const u8 {
    return x509.displayName(a, name) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => "?",
    };
}

fn sameInteger(x: []const u8, y: []const u8) bool {
    var p = x;
    var q = y;
    while (p.len > 1 and p[0] == 0) p = p[1..];
    while (q.len > 1 and q[0] == 0) q = q[1..];
    return std.mem.eql(u8, p, q);
}

test "time-stamp request encoding" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var digest: [32]u8 = @splat(0xAB);
    const req = try request(a, .sha256, &digest, &.{ 0x41, 0x02 }, true);
    var r = (try der.parse(req)).reader();
    try std.testing.expectEqual(@as(i64, 1), try (try r.expect(der.tag.integer)).smallInt());
    var mi = (try r.expect(der.tag.sequence)).reader();
    try std.testing.expect((try (try mi.expect(der.tag.sequence)).child(der.tag.oid)).isOid(x509.oids.sha256));
    try std.testing.expectEqualSlices(u8, &digest, (try mi.expect(der.tag.octet_string)).body);
    try std.testing.expectEqualSlices(u8, &.{ 0x41, 0x02 }, (try r.expect(der.tag.integer)).body);
    try std.testing.expectEqualSlices(u8, "\xff", (try r.expect(der.tag.boolean)).body);
    try std.testing.expect(r.atEnd());

    // A rejection with a status string and failure bits.
    const rejected = "\x30\x16\x30\x14\x02\x01\x02\x30\x0a\x0c\x08bad hash\x03\x03\x07\x80\x00";
    const resp = try parseResponse(a, rejected);
    try std.testing.expect(!resp.status.granted());
    try std.testing.expectEqualStrings("bad hash", resp.status.text.?);
    try std.testing.expect(resp.status.fail_info & 0x8000_0000 != 0);
    try std.testing.expect(resp.token == null);
}
