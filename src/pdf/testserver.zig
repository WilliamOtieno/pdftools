//! Tests of the network paths (`signatures --online`, `sign --tsa`,
//! `timestamp`) against an HTTP server on 127.0.0.1: it serves the
//! fixtures' OCSP responses, CRLs and certificates, and is a
//! time-stamping authority signing with the test TSA key. The fixture
//! certificates name *.pdftools.test URLs; `Redirect` sends those to the
//! server. Nothing here reaches the outside network.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const der = @import("der.zig");
const x509 = @import("x509.zig");
const keys = @import("keys.zig");
const cms = @import("cms.zig");
const net = @import("net.zig");
const tsp = @import("tsp.zig");
const revocation = @import("revocation.zig");
const signature = @import("signature.zig");
const sign = @import("sign.zig");
const Document = @import("document.zig").Document;

const t = std.testing;

const Reply = struct {
    status: std.http.Status = .ok,
    body: []const u8 = "",
    content_type: []const u8 = "application/octet-stream",
    /// Wait this long before answering.
    delay_ms: i64 = 0,
    /// Chunked, without a content length.
    chunked: bool = false,
    location: ?[]const u8 = null,
};

/// The fixtures and how to misbehave.
const World = struct {
    files: std.StringHashMapUnmanaged([]const u8) = .empty,
    ocsp: enum { fixtures, fail, slow, foreign_nonce } = .fixtures,
    crl: enum { fixtures, big, chunked_big } = .fixtures,
    tsa: enum { ok, reject, wrong_nonce, wrong_imprint, slow, big, auth } = .ok,
    tsa_time: i64 = 1796731200 + 600, // 2026-12-07 12:10 UTC
    tsa_key: keys.PrivateKey = undefined,
    tsa_cert: []const u8 = "",
    ca_cert: []const u8 = "",
    serial: std.atomic.Value(u32) = .init(1),
    requests: std.atomic.Value(u32) = .init(0),
    /// Requests that carried an Authorization header.
    with_authorization: std.atomic.Value(u32) = .init(0),

    fn load(w: *World, a: Allocator) !void {
        for ([_][]const u8{
            "revocation/ocsp-good.der",      "revocation/ocsp-revoked.der", "revocation/ocsp-nonce.der",
            "revocation/ocsp-online-ec.der", "revocation/ca.crl",           "revocation/intermediate.crl",
            "intermediate.pem",              "tsa.pem",                     "tsa.key",
            "ca.pem",
        }) |name| try w.files.put(a, name, keys.readFixture(a, name) orelse return error.SkipZigTest);
        w.tsa_key = try keys.parse(a, w.files.get("tsa.key").?);
        w.tsa_cert = (try der.pemBlocks(a, w.files.get("tsa.pem").?))[0].der;
        w.ca_cert = (try der.pemBlocks(a, w.files.get("ca.pem").?))[0].der;
    }

    fn handle(w: *World, a: Allocator, target: []const u8, body: []const u8) !Reply {
        _ = w.requests.fetchAdd(1, .monotonic);
        if (std.mem.startsWith(u8, target, "/ocsp/")) return w.ocspReply(a, body);
        if (std.mem.eql(u8, target, "/crl/ca.crl")) return switch (w.crl) {
            .fixtures => .{ .body = w.files.get("revocation/ca.crl").? },
            .big => .{ .body = try bigBody(a) },
            .chunked_big => .{ .body = try bigBody(a), .chunked = true },
        };
        if (std.mem.eql(u8, target, "/crl/intermediate.crl")) return .{ .body = w.files.get("revocation/intermediate.crl").? };
        if (std.mem.eql(u8, target, "/certs/intermediate.der")) {
            return .{ .body = (try der.pemBlocks(a, w.files.get("intermediate.pem").?))[0].der, .content_type = "application/pkix-cert" };
        }
        if (std.mem.eql(u8, target, "/certs/ca.der")) return .{ .body = w.ca_cert, .content_type = "application/pkix-cert" };
        if (std.mem.eql(u8, target, "/moved")) return .{ .status = .found, .location = "/crl/ca.crl" };
        if (std.mem.eql(u8, target, "/moved-ftp")) return .{ .status = .found, .location = "ftp://crl.pdftools.test/ca.crl" };
        if (std.mem.eql(u8, target, "/moved-loopback")) return .{ .status = .found, .location = "http://127.0.0.1/crl/ca.crl" };
        if (std.mem.eql(u8, target, "/moved-metadata")) return .{ .status = .found, .location = "http://169.254.169.254/latest/meta-data/" };
        if (std.mem.eql(u8, target, "/moved-port")) return .{ .status = .found, .location = "http://crl.example.test:8080/crl/ca.crl" };
        if (std.mem.eql(u8, target, "/moved-elsewhere")) return .{ .status = .found, .location = "http://other.example.test/crl/ca.crl" };
        if (std.mem.eql(u8, target, "/loop")) return .{ .status = .found, .location = "/loop" };
        if (std.mem.startsWith(u8, target, "/tsa/")) return w.tsaReply(a, body);
        return .{ .status = .not_found };
    }

    /// The fixture response for the request's serial number.
    fn ocspReply(w: *World, a: Allocator, req: []const u8) !Reply {
        _ = a;
        switch (w.ocsp) {
            .fail => return .{ .status = .service_unavailable },
            .slow => return .{ .delay_ms = 5000 },
            .foreign_nonce => return .{ .body = w.files.get("revocation/ocsp-nonce.der").?, .content_type = "application/ocsp-response" },
            .fixtures => {},
        }
        // OCSPRequest { TBSRequest { requestList { Request { CertID { ..., serial } } } } }
        var r = (try der.parse(req)).reader();
        var tbs = (try r.expect(der.tag.sequence)).reader();
        var list = (try tbs.expect(der.tag.sequence)).reader();
        var one = (try list.expect(der.tag.sequence)).reader();
        var id = (try one.expect(der.tag.sequence)).reader();
        _ = try id.expect(der.tag.sequence);
        _ = try id.expect(der.tag.octet_string);
        _ = try id.expect(der.tag.octet_string);
        const serial = (try id.expect(der.tag.integer)).body;
        const name: []const u8 = switch (serial[serial.len - 1]) {
            0x1E => "revocation/ocsp-good.der",
            0x1F => "revocation/ocsp-revoked.der",
            0x21 => "revocation/ocsp-online-ec.der",
            else => return .{ .body = "\x30\x03\x0a\x01\x06" }, // unauthorized
        };
        return .{ .body = w.files.get(name).?, .content_type = "application/ocsp-response" };
    }

    fn tsaReply(w: *World, a: Allocator, req: []const u8) !Reply {
        switch (w.tsa) {
            .slow => return .{ .delay_ms = 5000 },
            .big => return .{ .body = try bigBody(a) },
            // rejection, "bad hash", badAlg
            .reject => return .{ .body = "\x30\x16\x30\x14\x02\x01\x02\x30\x0a\x0c\x08bad hash\x03\x03\x07\x80\x00", .content_type = "application/timestamp-reply" },
            else => {},
        }
        // TimeStampReq { version, messageImprint, reqPolicy?, nonce?, certReq? }
        var r = (try der.parse(req)).reader();
        _ = try r.expect(der.tag.integer);
        var imprint = (try r.expect(der.tag.sequence)).raw;
        _ = try r.optional(der.tag.oid);
        var nonce = (try r.expect(der.tag.integer)).raw;
        if (w.tsa == .wrong_nonce) {
            const n = try a.dupe(u8, nonce);
            n[n.len - 1] ^= 1;
            nonce = n;
        }
        if (w.tsa == .wrong_imprint) {
            const m = try a.dupe(u8, imprint);
            m[m.len - 1] ^= 1;
            imprint = m;
        }
        var serial_buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &serial_buf, w.serial.fetchAdd(1, .monotonic), .big);
        const info = try der.encode(a, der.tag.sequence, &.{
            "\x02\x01\x01",
            try der.encodeOid(a, der.oid("1.2.3.4.1")),
            imprint,
            try der.encodeUnsigned(a, &serial_buf),
            try der.encodeTime(a, w.tsa_time),
            "\x30\x03\x02\x01\x01", // accuracy: one second
            nonce,
        });
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(info, &digest, .{});
        const opts: cms.SignOptions = .{
            .cert = w.tsa_cert,
            .chain = &.{w.ca_cert},
            .key = &w.tsa_key,
            .digest = &digest,
            .content_type = cms.oids.tst_info,
            .content = info,
        };
        const token = try cms.assemble(a, opts, try cms.sign(a, t.io, opts), &.{});
        return .{
            .body = try der.encode(a, der.tag.sequence, &.{ "\x30\x03\x02\x01\x00", token }),
            .content_type = "application/timestamp-reply",
        };
    }

    fn bigBody(a: Allocator) ![]u8 {
        const b = try a.alloc(u8, 3 << 20);
        @memset(b, 'x');
        return b;
    }
};

/// The HTTP server, one task per connection.
const Server = struct {
    io: Io,
    world: *World,
    listener: Io.net.Server,
    task: Io.Future(void) = undefined,
    /// Credentials the TSA requires in `World.tsa == .auth` mode.
    const auth = "Basic dGVzdDpzZWNyZXQ="; // test:secret

    fn start(s: *Server, io: Io, world: *World) !void {
        const addr = try Io.net.IpAddress.parse("127.0.0.1", 0);
        s.* = .{ .io = io, .world = world, .listener = try addr.listen(io, .{}) };
        s.task = io.concurrent(run, .{s}) catch return error.SkipZigTest;
    }

    fn stop(s: *Server) void {
        s.task.cancel(s.io);
        s.listener.deinit(s.io);
    }

    fn port(s: *const Server) u16 {
        return s.listener.socket.address.getPort();
    }

    fn run(s: *Server) void {
        var group: Io.Group = .init;
        defer group.cancel(s.io);
        while (true) {
            const stream = s.listener.accept(s.io) catch return;
            group.concurrent(s.io, serve, .{ s, stream }) catch serve(s, stream);
        }
    }

    fn serve(s: *Server, stream: Io.net.Stream) void {
        defer stream.close(s.io);
        var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer arena.deinit();
        s.serveOne(arena.allocator(), stream) catch {};
    }

    fn serveOne(s: *Server, a: Allocator, stream: Io.net.Stream) !void {
        var recv: [8192]u8 = undefined;
        var send: [8192]u8 = undefined;
        var sr = stream.reader(s.io, &recv);
        var sw = stream.writer(s.io, &send);
        var hs: std.http.Server = .init(&sr.interface, &sw.interface);
        var req = try hs.receiveHead();
        const target = try a.dupe(u8, req.head.target);
        {
            var it = req.iterateHeaders();
            while (it.next()) |h| {
                if (std.ascii.eqlIgnoreCase(h.name, "authorization")) _ = s.world.with_authorization.fetchAdd(1, .monotonic);
            }
        }
        var authorized = true;
        if (s.world.tsa == .auth) {
            authorized = false;
            var it = req.iterateHeaders();
            while (it.next()) |h| {
                if (std.ascii.eqlIgnoreCase(h.name, "authorization") and std.mem.eql(u8, h.value, auth)) authorized = true;
            }
        }
        var body_buf: [4096]u8 = undefined;
        const body = if (req.head.method == .POST)
            try (try req.readerExpectContinue(&body_buf)).allocRemaining(a, .limited(1 << 20))
        else
            "";
        const reply: Reply = if (!authorized) .{ .status = .unauthorized } else try s.world.handle(a, target, body);
        if (reply.delay_ms > 0) try Io.sleep(s.io, .fromMilliseconds(reply.delay_ms), .awake);
        var headers: [2]std.http.Header = undefined;
        var n: usize = 0;
        headers[n] = .{ .name = "content-type", .value = reply.content_type };
        n += 1;
        if (reply.location) |l| {
            headers[n] = .{ .name = "location", .value = l };
            n += 1;
        }
        try req.respond(reply.body, .{
            .status = reply.status,
            .keep_alive = false,
            .extra_headers = headers[0..n],
            .transfer_encoding = if (reply.chunked) .chunked else null,
        });
        try sw.interface.flush();
    }
};

/// Sends http://NAME.pdftools.test/PATH to http://127.0.0.1:PORT/NAME/PATH
/// and everything else to the server too, unchanged in path.
const Redirect = struct {
    http: net.Http,
    port: u16,

    fn fetcher(r: *Redirect) net.Fetcher {
        return .{ .ptr = r, .fetchFn = fetch };
    }

    fn fetch(ptr: *anyopaque, a: Allocator, req: net.Request) net.Error!net.Response {
        const r: *Redirect = @ptrCast(@alignCast(ptr));
        const uri = std.Uri.parse(req.url) catch return error.UnsupportedUrl;
        const host = uri.host.?.percent_encoded;
        const suffix = ".pdftools.test";
        var path: []const u8 = uri.path.percent_encoded;
        if (std.mem.endsWith(u8, host, suffix)) path = try std.mem.concat(a, u8, &.{ "/", host[0 .. host.len - suffix.len], path });
        var copy = req;
        copy.url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}{s}", .{ r.port, path });
        // The server stands in for public hosts.
        copy.allow_private = true;
        return r.http.fetch(a, copy);
    }
};

/// A running server and a fetcher pointed at it.
const Rig = struct {
    world: World = .{},
    server: Server = undefined,
    redirect: Redirect = undefined,

    fn start(rig: *Rig, a: Allocator) !void {
        if (builtin.os.tag == .windows) return error.SkipZigTest;
        try rig.world.load(a);
        try rig.server.start(t.io, &rig.world);
        rig.redirect = .{ .http = .{ .gpa = t.allocator, .io = t.io, .timeout = .fromSeconds(5) }, .port = rig.server.port() };
    }

    fn stop(rig: *Rig) void {
        rig.server.stop();
    }

    fn fetcher(rig: *Rig) net.Fetcher {
        return rig.redirect.fetcher();
    }
};

const testing_time: i64 = 1796731200; // 2026-12-07 12:00:00 UTC

fn fixture(a: Allocator, name: []const u8) ![]u8 {
    return keys.readFixture(a, name) orelse error.SkipZigTest;
}

fn certDer(a: Allocator, name: []const u8) ![]const u8 {
    return (try der.pemBlocks(a, try fixture(a, name)))[0].der;
}

/// unsigned.pdf signed by `cert_name` (with `chain`), optionally
/// time-stamped by `tsa`.
fn signFixture(a: Allocator, cert_name: []const u8, key_name: []const u8, chain: []const []const u8, tsa: ?*tsp.Client) ![]u8 {
    const key = try keys.parse(a, try fixture(a, key_name));
    var chain_der: std.ArrayList([]const u8) = .empty;
    for (chain) |c| try chain_der.append(a, try certDer(a, c));
    const doc = try Document.open(t.allocator, try fixture(a, "unsigned.pdf"), .{ .borrow = true });
    defer doc.deinit();
    const signed = try sign.sign(doc, t.allocator, t.io, .{
        .cert = try certDer(a, cert_name),
        .chain = chain_der.items,
        .key = &key,
        .time = testing_time,
        .field = "Approval",
        .tsa = tsa,
    });
    defer t.allocator.free(signed.bytes);
    return a.dupe(u8, signed.bytes);
}

fn verify(a: Allocator, bytes: []const u8, online: ?*revocation.Online) ![]signature.Signature {
    const doc = try Document.open(t.allocator, bytes, .{ .borrow = true });
    defer doc.deinit();
    var failed: []const u8 = "";
    var roots = try signature.Roots.load(t.allocator, t.io, false, &.{"tests/fixtures/sign/ca.pem"}, &failed);
    defer roots.deinit(t.allocator);
    var opts = roots.options();
    opts.online = online;
    return signature.verify(doc, a, bytes, opts);
}

fn expectVerdict(v: revocation.Verdict, state: revocation.State, method: ?revocation.Method, origin: ?revocation.Origin) !void {
    errdefer std.debug.print("{s}: {s} {?s} {?s} note: {?s}\n", .{ v.name, @tagName(v.state), if (v.method) |m| m.text() else null, if (v.origin) |o| o.text() else null, v.note });
    try t.expectEqual(state, v.state);
    try t.expectEqual(method, v.method);
    try t.expectEqual(origin, v.origin);
}

test "online revocation: OCSP good and revoked" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rig: Rig = .{};
    try rig.start(a);
    defer rig.stop();
    var online: revocation.Online = .{ .fetcher = rig.fetcher(), .io = t.io };

    // Offline, nothing is fetched.
    const good = try signFixture(a, "revocation/revocable.pem", "signer-rsa.key", &.{"ca.pem"}, null);
    const offline = try verify(a, good, null);
    try t.expectEqual(signature.Status.unknown, offline[0].revocation.check.status);
    try t.expectEqualStrings("not checked (no revocation data; use --online)", offline[0].revocation.check.message);
    try expectVerdict(offline[0].revocation.certificates[0], .not_checked, null, null);
    try t.expectEqual(@as(u32, 0), rig.world.requests.load(.monotonic));

    const sigs = try verify(a, good, &online);
    const r = sigs[0].revocation;
    try t.expectEqual(signature.Status.ok, r.check.status);
    try t.expect(!r.time_trusted);
    try t.expectEqual(@as(usize, 1), r.certificates.len);
    try expectVerdict(r.certificates[0], .good, .ocsp, .online);
    // The fixture response carries no nonce.
    try t.expectEqualStrings("the responder did not echo the nonce", r.certificates[0].note.?);

    // Revoked on 2026-06-01, before the (claimed) signing time.
    const bad = try signFixture(a, "revocation/revoked.pem", "signer-rsa.key", &.{"ca.pem"}, null);
    const sigs2 = try verify(a, bad, &online);
    try t.expectEqual(signature.Status.failed, sigs2[0].revocation.check.status);
    try t.expect(sigs2[0].revocation.revoked);
    try t.expect(sigs2[0].invalid());
    try t.expect(!sigs2[0].broken());
    try expectVerdict(sigs2[0].revocation.certificates[0], .revoked, .ocsp, .online);
    try t.expectEqual(revocation.Reason.key_compromise, sigs2[0].revocation.certificates[0].reason.?);
}

test "online revocation: CRL when OCSP fails, issuers from caIssuers" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rig: Rig = .{};
    try rig.start(a);
    defer rig.stop();
    rig.world.ocsp = .fail;
    var online: revocation.Online = .{ .fetcher = rig.fetcher(), .io = t.io };

    const bad = try signFixture(a, "revocation/revoked.pem", "signer-rsa.key", &.{}, null);
    const sigs = try verify(a, bad, &online);
    try expectVerdict(sigs[0].revocation.certificates[0], .revoked, .crl, .online);
    try t.expectEqual(signature.Status.failed, sigs[0].revocation.check.status);

    // A wrong nonce is refused; the CRL decides.
    rig.world.ocsp = .foreign_nonce;
    var online2: revocation.Online = .{ .fetcher = rig.fetcher(), .io = t.io };
    const good = try signFixture(a, "revocation/revocable.pem", "signer-rsa.key", &.{}, null);
    const sigs2 = try verify(a, good, &online2);
    try expectVerdict(sigs2[0].revocation.certificates[0], .good, .crl, .online);

    // The intermediate is not in the signature: it comes from the
    // caIssuers URL, and the chain is then trusted.
    rig.world.ocsp = .fixtures;
    var online3: revocation.Online = .{ .fetcher = rig.fetcher(), .io = t.io };
    const ec = try signFixture(a, "revocation/online-ec.pem", "signer-ec.key", &.{}, null);
    const offline = try verify(a, ec, null);
    try t.expect(offline[0].trust.status != .ok);
    const sigs3 = try verify(a, ec, &online3);
    try t.expectEqual(signature.Status.ok, sigs3[0].trust.status);
    try t.expectEqual(@as(usize, 2), sigs3[0].revocation.certificates.len);
    try expectVerdict(sigs3[0].revocation.certificates[0], .good, .ocsp, .online);
    // The intermediate names no OCSP or CRL address.
    try expectVerdict(sigs3[0].revocation.certificates[1], .not_checked, null, null);
    try t.expectEqual(signature.Status.unknown, sigs3[0].revocation.check.status);
}

test "online revocation: timeouts and oversized responses fail cleanly" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rig: Rig = .{};
    try rig.start(a);
    defer rig.stop();
    rig.redirect.http.timeout = .fromMilliseconds(300);
    rig.world.ocsp = .slow;
    rig.world.crl = .big;
    var online: revocation.Online = .{ .fetcher = rig.fetcher(), .io = t.io };
    const good = try signFixture(a, "revocation/revocable.pem", "signer-rsa.key", &.{"ca.pem"}, null);
    online.max_crl_size = 1 << 20;
    const sigs = try verify(a, good, &online);
    const v = sigs[0].revocation.certificates[0];
    try expectVerdict(v, .unknown, null, null);
    // Why is not told (it would map the network): one note per host.
    try t.expectEqualStrings("the online check failed for ocsp.pdftools.test; the online check failed for crl.pdftools.test", v.note.?);

    // Without a content length, the limit holds too.
    rig.world.crl = .chunked_big;
    var h: net.Http = .{ .gpa = t.allocator, .io = t.io };
    _ = &h;
    try t.expectError(error.ResponseTooLarge, rig.fetcher().fetch(a, .{ .url = "http://crl.pdftools.test/ca.crl", .max_size = 1 << 20 }));
    try t.expectError(error.Timeout, rig.fetcher().fetch(a, .{ .url = "http://ocsp.pdftools.test/ca", .method = .POST, .body = "x" }));
    // Redirects: followed to http:, refused to other schemes.
    rig.world.crl = .fixtures;
    const moved = try rig.fetcher().fetch(a, .{ .url = "http://moved.example.test/moved" });
    try t.expectEqual(@as(u16, 200), moved.status);
    try t.expectEqual(@as(u8, 1), moved.redirects);
    try t.expectError(error.BadRedirect, rig.fetcher().fetch(a, .{ .url = "http://moved.example.test/moved-ftp" }));
    try t.expectError(error.UnsupportedUrl, rig.fetcher().fetch(a, .{ .url = "ldap://crl.pdftools.test/ca" }));
}

/// An `Http` that reaches the test server for every host name, as if each
/// were a public host: the address rules apply as they do outside tests.
fn routedHttp(rig: *Rig) net.Http {
    return .{ .gpa = t.allocator, .io = t.io, .timeout = .fromSeconds(5), .test_route = Io.net.IpAddress.parse("127.0.0.1", rig.server.port()) catch unreachable };
}

test "online requests: only public hosts on default ports, unless allowed" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rig: Rig = .{};
    try rig.start(a);
    defer rig.stop();
    const url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/crl/ca.crl", .{rig.server.port()});

    // Refused before any connection.
    var h: net.Http = .{ .gpa = t.allocator, .io = t.io, .timeout = .fromSeconds(5) };
    try t.expectError(error.RefusedAddress, h.fetcher().fetch(a, .{ .url = url }));
    try t.expectError(error.RefusedAddress, h.fetch(a, .{ .url = url }));
    try t.expectError(error.RefusedAddress, h.fetch(a, .{ .url = "http://localhost/crl/ca.crl" }));
    try t.expectError(error.RefusedAddress, h.fetch(a, .{ .url = "http://2130706433/crl/ca.crl" }));
    try t.expectEqual(@as(u32, 0), rig.world.requests.load(.monotonic));
    // With the opt-in, the local server answers.
    const ok = try h.fetch(a, .{ .url = url, .allow_private = true });
    try t.expectEqual(@as(u16, 200), ok.status);
    try t.expectEqual(@as(u32, 1), rig.world.requests.load(.monotonic));

    // Every redirect is checked again: to a loopback, link-local or
    // non-default port address it is refused, and not followed.
    rig.world.requests.store(0, .monotonic);
    var routed = routedHttp(&rig);
    try t.expectEqual(@as(u16, 200), (try routed.fetch(a, .{ .url = "http://crl.example.test/moved" })).status);
    try t.expectEqual(@as(u32, 2), rig.world.requests.load(.monotonic));
    for ([_][]const u8{ "/moved-loopback", "/moved-metadata", "/moved-port" }) |path| {
        rig.world.requests.store(0, .monotonic);
        const u = try std.mem.concat(a, u8, &.{ "http://crl.example.test", path });
        try t.expectError(error.RefusedAddress, routed.fetch(a, .{ .url = u }));
        try t.expectEqual(@as(u32, 1), rig.world.requests.load(.monotonic));
    }
    // Redirects count against the limit.
    rig.world.requests.store(0, .monotonic);
    try t.expectError(error.BadRedirect, routed.fetch(a, .{ .url = "http://crl.example.test/loop", .max_redirects = 2 }));
    try t.expectEqual(@as(u32, 3), rig.world.requests.load(.monotonic));
}

test "online requests: credentials are never sent where a redirect points" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rig: Rig = .{};
    try rig.start(a);
    defer rig.stop();
    var routed = routedHttp(&rig);
    const auth = try net.basicAuth(a, "user", "not-a-secret");
    // A GET: the redirect is followed without the Authorization header,
    // to the same host or another.
    for ([_][]const u8{ "/moved", "/moved-elsewhere" }) |path| {
        rig.world.requests.store(0, .monotonic);
        rig.world.with_authorization.store(0, .monotonic);
        _ = try routed.fetch(a, .{ .url = try std.mem.concat(a, u8, &.{ "http://tsa.example.test", path }), .authorization = auth });
        try t.expectEqual(@as(u32, 1), rig.world.with_authorization.load(.monotonic));
    }
    // A POST (a time-stamp request) is not redirected at all.
    rig.world.requests.store(0, .monotonic);
    rig.world.with_authorization.store(0, .monotonic);
    try t.expectError(error.BadRedirect, routed.fetch(a, .{ .url = "http://tsa.example.test/moved", .method = .POST, .body = "x", .authorization = auth }));
    try t.expectEqual(@as(u32, 1), rig.world.requests.load(.monotonic));
    try t.expectEqual(@as(u32, 1), rig.world.with_authorization.load(.monotonic));
}

test "online revocation: the CAs are asked only about trusted chains" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rig: Rig = .{};
    try rig.start(a);
    defer rig.stop();
    var online: revocation.Online = .{ .fetcher = rig.fetcher(), .io = t.io };
    const good = try signFixture(a, "revocation/revocable.pem", "signer-rsa.key", &.{"ca.pem"}, null);
    // Trusting another root: the chain does not verify.
    const doc = try Document.open(t.allocator, good, .{ .borrow = true });
    defer doc.deinit();
    var failed: []const u8 = "";
    var roots = try signature.Roots.load(t.allocator, t.io, false, &.{"tests/fixtures/sign/tsa.pem"}, &failed);
    defer roots.deinit(t.allocator);
    var opts = roots.options();
    opts.online = &online;
    const sigs = try signature.verify(doc, a, good, opts);
    try t.expectEqual(signature.Status.failed, sigs[0].trust.status);
    try t.expectEqual(signature.Status.unknown, sigs[0].revocation.check.status);
    try t.expect(std.mem.indexOf(u8, sigs[0].revocation.check.message, "only about chains to a trusted root") != null);
    try t.expectEqual(@as(u32, 0), rig.world.requests.load(.monotonic));
}

test "sign --tsa: a signature time stamp, then verify" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rig: Rig = .{};
    try rig.start(a);
    defer rig.stop();
    var client: tsp.Client = .{ .fetcher = rig.fetcher(), .io = t.io, .url = "http://tsa.pdftools.test/" };

    const bytes = try signFixture(a, "signer-rsa.pem", "signer-rsa.key", &.{"ca.pem"}, &client);
    // One request measures, one stamps.
    try t.expectEqual(@as(u32, 2), rig.world.requests.load(.monotonic));
    const sigs = try verify(a, bytes, null);
    const s = sigs[0];
    try t.expectEqual(signature.Status.ok, s.integrity.status);
    const ts = s.timestamp.?;
    try t.expectEqual(signature.Status.ok, ts.check.status);
    try t.expectEqual(rig.world.tsa_time, ts.time);
    try t.expectEqualStrings("pdftools Test TSA", ts.authority.?);
    try t.expectEqualStrings("signature time stamp", s.revocation.time_source.?);
    try t.expect(s.revocation.time_trusted);
    try t.expectEqual(rig.world.tsa_time, s.revocation.time.?);

    // With HTTP basic authentication.
    rig.world.tsa = .auth;
    try t.expectError(error.TimeStampFailed, signFixture(a, "signer-rsa.pem", "signer-rsa.key", &.{}, &client));
    try t.expectEqualStrings("the time-stamping authority answered HTTP status 401", client.problem());
    client.user = "test";
    client.password = "secret";
    _ = try signFixture(a, "signer-rsa.pem", "signer-rsa.key", &.{}, &client);
}

test "timestamp: a document time stamp, then verify" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rig: Rig = .{};
    try rig.start(a);
    defer rig.stop();
    var client: tsp.Client = .{ .fetcher = rig.fetcher(), .io = t.io, .url = "http://tsa.pdftools.test/" };

    // A revoked certificate's signature, claimed before the revocation:
    // a document time stamp after the revocation does not vouch for it.
    const signed = try signFixture(a, "revocation/revoked.pem", "signer-rsa.key", &.{"ca.pem"}, null);
    const doc = try Document.open(t.allocator, signed, .{ .borrow = true });
    defer doc.deinit();
    const stamped = try sign.timestamp(doc, t.allocator, .{ .tsa = &client });
    defer t.allocator.free(stamped.bytes);
    try t.expectEqualStrings("Timestamp1", stamped.field);
    try t.expect(std.mem.startsWith(u8, stamped.bytes, signed));

    const sigs = try verify(a, stamped.bytes, null);
    try t.expectEqual(@as(usize, 2), sigs.len);
    const dts = sigs[1];
    try t.expect(dts.document_timestamp);
    try t.expectEqual(signature.Status.ok, dts.integrity.status);
    try t.expectEqual(signature.Status.ok, dts.coverage.check.status);
    try t.expectEqual(rig.world.tsa_time, dts.signing_time.?);
    // The signature's time is now the time stamp's, trusted.
    const s = sigs[0];
    try t.expectEqual(signature.Status.ok, s.integrity.status);
    try t.expectEqualStrings("document time stamp", s.revocation.time_source.?);
    try t.expect(s.revocation.time_trusted);

    // A DSS with the CRL then shows the revocation (2026-06-01) before
    // that trusted time.
    var online: revocation.Online = .{ .fetcher = rig.fetcher(), .io = t.io };
    const sigs2 = try verify(a, stamped.bytes, &online);
    try t.expectEqual(signature.Status.failed, sigs2[0].revocation.check.status);
    try t.expect(sigs2[0].invalid());
}

test "the TSA's answer is checked" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rig: Rig = .{};
    try rig.start(a);
    defer rig.stop();
    var client: tsp.Client = .{ .fetcher = rig.fetcher(), .io = t.io, .url = "http://tsa.pdftools.test/" };
    const doc = try Document.open(t.allocator, try fixture(a, "unsigned.pdf"), .{ .borrow = true });
    defer doc.deinit();

    const cases = [_]struct { @TypeOf(rig.world.tsa), []const u8 }{
        .{ .reject, "the time-stamping authority rejected the request: bad hash; unrecognized or unsupported algorithm" },
        .{ .wrong_nonce, "the time-stamp token's nonce does not match the request (a replayed answer?)" },
        .{ .wrong_imprint, "the time-stamp token is for other data (its message imprint does not match)" },
        .{ .slow, "cannot reach the time-stamping authority: no answer in time" },
        .{ .big, "cannot reach the time-stamping authority: the answer is too large" },
    };
    for (cases) |c| {
        rig.world.tsa = c[0];
        // A short wait only for the TSA that does not answer: the others
        // sign their answer, slow in a Debug build on a busy machine.
        rig.redirect.http.timeout = if (c[0] == .slow) .fromMilliseconds(300) else .fromSeconds(5);
        try t.expectError(error.TimeStampFailed, sign.timestamp(doc, t.allocator, .{ .tsa = &client }));
        try t.expectEqualStrings(c[1], client.problem());
    }
    // Only http: and https: URLs.
    client.url = "ftp://tsa.pdftools.test/";
    try t.expectError(error.TimeStampFailed, client.stamp(a, &@as([32]u8, @splat(0))));
    try t.expectEqualStrings("cannot reach the time-stamping authority: unsupported URL (http: or https: only)", client.problem());
}

test "sign --ltv: validation data in the DSS, then verify offline" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rig: Rig = .{};
    try rig.start(a);
    defer rig.stop();
    var client: tsp.Client = .{ .fetcher = rig.fetcher(), .io = t.io, .url = "http://tsa.pdftools.test/" };
    const signed = try signFixture(a, "revocation/revocable.pem", "signer-rsa.key", &.{}, &client);

    var online: revocation.Online = .{ .fetcher = rig.fetcher(), .io = t.io };
    const doc = try Document.open(t.allocator, signed, .{ .borrow = true });
    defer doc.deinit();
    const data = try sign.validationData(doc, a, "Approval", &online, testing_time);
    // The signer by OCSP; the root is not checked, and the TSA's
    // certificate names no OCSP or CRL address.
    try t.expectEqual(@as(usize, 2), data.verdicts.items.len);
    try expectVerdict(data.verdicts.items[0], .good, .ocsp, .online);
    try expectVerdict(data.verdicts.items[1], .not_checked, null, null);
    try t.expectEqualStrings("pdftools Test TSA", data.verdicts.items[1].name);
    try t.expectEqual(@as(usize, 1), data.ocsps.items.len);
    try t.expectEqual(@as(usize, 0), data.crls.items.len);
    // Revocable Signer, the CA (from caIssuers) and the TSA.
    try t.expectEqual(@as(usize, 3), data.certs.items.len);

    const with_dss = try sign.addValidationData(doc, t.allocator, "Approval", &data);
    defer t.allocator.free(with_dss.bytes);
    try t.expect(std.mem.startsWith(u8, with_dss.bytes, signed));

    // Offline, the DSS answers; the signature still verifies.
    const sigs = try verify(a, with_dss.bytes, null);
    try t.expectEqual(signature.Status.ok, sigs[0].integrity.status);
    try t.expectEqual(signature.Status.ok, sigs[0].revocation.check.status);
    try t.expect(sigs[0].revocation.time_trusted);
    try expectVerdict(sigs[0].revocation.certificates[0], .good, .ocsp, .document);

    // The VRI entry is keyed by the SHA-1 of the signature's /Contents.
    const again = try Document.open(t.allocator, with_dss.bytes, .{ .borrow = true });
    defer again.deinit();
    const dss = (try again.getDict(try again.catalog(), "DSS")).?;
    const vri = (try again.getDict(dss, "VRI")).?;
    try t.expectEqual(@as(usize, 1), vri.entries.items.len);
    try t.expectEqual(@as(usize, 40), vri.entries.items[0].key.len);
    try t.expectEqual(@as(usize, 1), (try again.getArray(dss, "OCSPs")).?.items.len);

    // A second round adds to the same DSS.
    const data2 = try sign.validationData(again, a, "Approval", &online, testing_time);
    const twice = try sign.addValidationData(again, t.allocator, "Approval", &data2);
    defer t.allocator.free(twice.bytes);
    const third = try Document.open(t.allocator, twice.bytes, .{ .borrow = true });
    defer third.deinit();
    const dss3 = (try third.getDict(try third.catalog(), "DSS")).?;
    try t.expectEqual(@as(usize, 2), (try third.getArray(dss3, "OCSPs")).?.items.len);
}

/// A transport that counts what reaches it and answers nothing.
const Counter = struct {
    calls: usize = 0,

    fn fetcher(c: *Counter) net.Fetcher {
        return .{ .ptr = c, .fetchFn = fetch };
    }

    fn fetch(ptr: *anyopaque, a: Allocator, req: net.Request) net.Error!net.Response {
        _ = a;
        _ = req;
        const c: *Counter = @ptrCast(@alignCast(ptr));
        c.calls += 1;
        return error.NetworkError;
    }
};

test "online revocation: a document's local addresses are not contacted" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Its trusted signer's certificate names 127.0.0.1:18081 and
    // localhost:18081 for OCSP, the CRL and its issuer.
    const bytes = try fixture(a, "attack/attack-ssrf.pdf");
    var counter: Counter = .{};
    var online: revocation.Online = .{ .fetcher = counter.fetcher(), .io = t.io };
    const sigs = try verify(a, bytes, &online);
    try t.expectEqual(signature.Status.ok, sigs[0].trust.status);
    try t.expectEqual(@as(usize, 0), counter.calls);
    const v = sigs[0].revocation.certificates[0];
    try t.expectEqual(revocation.State.unknown, v.state);
    try t.expectEqualStrings("the online check failed for 127.0.0.1; the online check failed for localhost", v.note.?);
    // With the opt-in, they are.
    var allowed: revocation.Online = .{ .fetcher = counter.fetcher(), .io = t.io, .allow_private = true };
    _ = try verify(a, bytes, &allowed);
    try t.expect(counter.calls >= 2);
}
