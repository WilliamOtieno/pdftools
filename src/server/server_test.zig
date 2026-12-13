//! Tests of the editor server over real sockets: a server on a free
//! loopback port, and raw HTTP/1.1 clients.

const std = @import("std");
const builtin = @import("builtin");
const pdf = @import("pdf");
const Io = std.Io;
const server = @import("server.zig");
const session = @import("session.zig");
const api = @import("api.zig");
const images = @import("images.zig");

const gpa = std.testing.allocator;

const RunResult = @typeInfo(@TypeOf(server.Server.run)).@"fn".return_type.?;
const Id = @FieldType(session.Session, "id");

/// A server on 127.0.0.1 with a free port, run by a concurrent task.
const Harness = struct {
    threaded: Io.Threaded,
    srv: server.Server,
    task: Io.Future(RunResult),

    fn start(opts: server.Options) !*Harness {
        const h = try gpa.create(Harness);
        errdefer gpa.destroy(h);
        h.threaded = .init(gpa, .{});
        errdefer h.threaded.deinit();
        var o = opts;
        o.host = "127.0.0.1";
        o.port = 0;
        o.log_requests = false;
        h.srv = .init(gpa, h.io(), o);
        errdefer h.srv.deinit();
        try h.srv.listen();
        h.task = try h.io().concurrent(server.Server.run, .{&h.srv});
        return h;
    }

    fn stop(h: *Harness) void {
        _ = h.task.cancel(h.io()) catch {};
        h.srv.deinit();
        h.threaded.deinit();
        gpa.destroy(h);
    }

    fn io(h: *Harness) Io {
        return h.threaded.io();
    }

    fn connect(h: *Harness) !*Client {
        const c = try gpa.create(Client);
        errdefer gpa.destroy(c);
        c.recv = try gpa.alloc(u8, 1 << 20);
        errdefer gpa.free(c.recv);
        c.stream = try h.srv.address.connect(h.io(), .{ .mode = .stream });
        c.conn = .init(h.io(), c.stream, c.recv, &c.send, .fromSeconds(10));
        return c;
    }

    /// The reply to one request on a new connection.
    fn ask(h: *Harness, request: []const u8) !Reply {
        const c = try h.connect();
        defer c.close();
        try c.write(request);
        return c.reply(!std.mem.startsWith(u8, request, "HEAD "));
    }

    /// Open `bytes` as a document; its id.
    fn open(h: *Harness, bytes: []const u8) !Id {
        const head = try std.fmt.allocPrint(gpa, "POST /api/docs?name=t.pdf HTTP/1.1\r\nHost: localhost\r\nContent-Length: {d}\r\n\r\n", .{bytes.len});
        defer gpa.free(head);
        const c = try h.connect();
        defer c.close();
        try c.write(head);
        try c.write(bytes);
        var r = try c.reply(true);
        defer r.deinit();
        try std.testing.expectEqual(@as(u16, 201), r.status);
        const id = (try r.field("id")).?;
        var out: Id = undefined;
        if (id.len != out.len) return error.BadReply;
        @memcpy(&out, id);
        return out;
    }

    /// Wait (at most `ms`) until `active` connections are left.
    fn settle(h: *Harness, active: u32, ms: u32) !void {
        var waited: u32 = 0;
        while (h.srv.active.load(.monotonic) > active) : (waited += 10) {
            if (waited >= ms) return error.ConnectionsLeftOpen;
            try Io.sleep(h.io(), .fromMilliseconds(10), .awake);
        }
    }
};

const Client = struct {
    stream: Io.net.Stream,
    conn: server.Conn,
    recv: []u8,
    send: [16 * 1024]u8,

    fn close(c: *Client) void {
        c.stream.close(c.conn.io);
        gpa.free(c.recv);
        gpa.destroy(c);
    }

    fn write(c: *Client, bytes: []const u8) !void {
        try c.conn.out.writeAll(bytes);
        try c.conn.out.flush();
    }

    /// Stop sending (the server reads the end of the stream).
    fn halfClose(c: *Client) !void {
        try c.stream.shutdown(c.conn.io, .send);
    }

    /// One reply; its body unless it answers a HEAD request.
    fn reply(c: *Client, with_body: bool) !Reply {
        const in = &c.conn.in;
        const status_line = try in.takeDelimiterInclusive('\n');
        if (!std.mem.startsWith(u8, status_line, "HTTP/1.1 ")) return error.BadReply;
        var r: Reply = .{ .status = try std.fmt.parseInt(u16, status_line[9..12], 10) };
        errdefer r.deinit();
        var len: usize = 0;
        while (true) {
            const line = std.mem.trimEnd(u8, try in.takeDelimiterInclusive('\n'), "\r\n");
            if (line.len == 0) break;
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.BadReply;
            const name = line[0..colon];
            const value = std.mem.trim(u8, line[colon + 1 ..], " ");
            if (std.ascii.eqlIgnoreCase(name, "content-length")) len = try std.fmt.parseInt(usize, value, 10);
            if (std.ascii.eqlIgnoreCase(name, "connection") and std.ascii.eqlIgnoreCase(value, "close")) r.close = true;
            if (std.ascii.eqlIgnoreCase(name, "retry-after")) r.retry_after = true;
            if (std.ascii.eqlIgnoreCase(name, "cache-control") and std.mem.eql(u8, value, "no-store")) r.no_store = true;
            if (std.ascii.eqlIgnoreCase(name, "x-pdf-warnings")) {
                gpa.free(r.warnings);
                r.warnings = try gpa.dupe(u8, value);
            }
        }
        r.length = len;
        if (with_body) r.body = try gpa.dupe(u8, try in.take(len));
        return r;
    }

    /// Whether the server closed the connection (rather than waiting for
    /// another request) within the client's read timeout.
    fn closed(c: *Client) bool {
        c.conn.in.fillMore() catch |err| return err == error.EndOfStream;
        return false;
    }
};

const Reply = struct {
    status: u16,
    close: bool = false,
    retry_after: bool = false,
    no_store: bool = false,
    /// The Content-Length header.
    length: usize = 0,
    /// The x-pdf-warnings header.
    warnings: []u8 = "",
    body: []u8 = "",

    fn deinit(r: *Reply) void {
        gpa.free(r.body);
        gpa.free(r.warnings);
        r.body = "";
        r.warnings = "";
    }

    /// A string field of the JSON object the body holds (owned by the reply).
    fn field(r: *Reply, name: []const u8) !?[]const u8 {
        var it = std.mem.splitSequence(u8, r.body, "\"");
        while (it.next()) |piece| {
            if (!std.mem.eql(u8, piece, name)) continue;
            if (!std.mem.startsWith(u8, it.next() orelse return null, ":")) continue;
            return it.next();
        }
        return null;
    }

    /// The `code` of an error reply.
    fn code(r: *Reply) ![]const u8 {
        return (try r.field("code")) orelse error.NoCode;
    }
};

fn expectAlive(h: *Harness) !void {
    var r = try h.ask("GET /api/version HTTP/1.1\r\nHost: localhost\r\n\r\n");
    defer r.deinit();
    try std.testing.expectEqual(@as(u16, 200), r.status);
}

test "HEAD with a body header closes the connection, and the server lives" {
    const h = try Harness.start(.{});
    defer h.stop();
    for ([_][]const u8{
        "HEAD /api/version HTTP/1.1\r\nHost: localhost\r\nContent-Length: 0\r\n\r\n",
        "HEAD / HTTP/1.1\r\nHost: localhost\r\nContent-Length: 5\r\n\r\nhello",
        "HEAD /api/version HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n",
        // Refused (another host), which took the connection's own path.
        "HEAD / HTTP/1.1\r\nHost: evil.example\r\nContent-Length: 0\r\n\r\n",
        "HEAD /api/version HTTP/1.1\r\nHost: localhost\r\nContent-Length: 0\r\nExpect: 100-continue\r\n\r\n",
    }) |request| {
        const c = try h.connect();
        defer c.close();
        try c.write(request);
        var r = try c.reply(false);
        defer r.deinit();
        try std.testing.expect(r.status == 200 or r.status == 403);
        try std.testing.expect(r.close);
        try std.testing.expect(c.closed());
        try expectAlive(h);
    }
}

test "HEAD is answered wherever GET is, without the body" {
    const h = try Harness.start(.{});
    defer h.stop();
    const doc = try pdf.document.buildTestPdf(gpa, 1);
    defer gpa.free(doc);
    const id = try h.open(doc);
    for ([_][]const u8{ "/", "/docs", "/api/version", "/api/commands", "/api/ops", "/api/docs", "/api/docs/{s}", "/api/docs/{s}/pdf", "/api/docs/{s}/download", "/api/docs/{s}/text", "/api/docs/{s}/content?page=0", "/api/docs/{s}/render?page=0", "/api/docs/{s}/signatures" }) |pattern| {
        const path = try std.mem.replaceOwned(u8, gpa, pattern, "{s}", &id);
        defer gpa.free(path);
        const get = try std.fmt.allocPrint(gpa, "GET {s} HTTP/1.1\r\nHost: localhost\r\n\r\n", .{path});
        defer gpa.free(get);
        var g = try h.ask(get);
        defer g.deinit();
        try std.testing.expectEqual(@as(u16, 200), g.status);
        // The HEAD reply has no body: the next request on the connection
        // is answered right after it.
        const c = try h.connect();
        defer c.close();
        const head = try std.fmt.allocPrint(gpa, "HEAD {s} HTTP/1.1\r\nHost: localhost\r\n\r\n", .{path});
        defer gpa.free(head);
        try c.write(head);
        var r = try c.reply(false);
        defer r.deinit();
        try std.testing.expectEqual(@as(u16, 200), r.status);
        try std.testing.expect(r.length > 0);
        try c.write("GET /api/version HTTP/1.1\r\nHost: localhost\r\n\r\n");
        var next = try c.reply(true);
        defer next.deinit();
        try std.testing.expectEqual(@as(u16, 200), next.status);
        try std.testing.expectEqualStrings("pdftools", (try next.field("name")).?);
    }
    // The endpoints that only describe the server take nothing else.
    for ([_][]const u8{ "/api/version", "/api/commands", "/api/ops" }) |path| {
        const post_req = try std.fmt.allocPrint(gpa, "POST {s} HTTP/1.1\r\nHost: localhost\r\nContent-Length: 0\r\n\r\n", .{path});
        defer gpa.free(post_req);
        var r = try h.ask(post_req);
        defer r.deinit();
        try std.testing.expectEqual(@as(u16, 405), r.status);
        try std.testing.expectEqualStrings("MethodNotAllowed", try r.code());
    }
}

test "a body cut short by the client, which then stops sending, does not kill the server" {
    const h = try Harness.start(.{});
    defer h.stop();
    for ([_][]const u8{
        // A body nothing reads: a static path, another host, an unknown endpoint.
        "POST / HTTP/1.1\r\nHost: localhost\r\nContent-Length: 100\r\n\r\nabc",
        "POST / HTTP/1.1\r\nHost: evil.example\r\nContent-Length: 100\r\n\r\nabc",
        "POST /api/nothing HTTP/1.1\r\nHost: localhost\r\nContent-Length: 100\r\n\r\nabc",
        // A body that is read.
        "POST /api/docs HTTP/1.1\r\nHost: localhost\r\nContent-Length: 100\r\n\r\nabc",
        "POST /api/docs HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n10\r\nabc",
    }) |request| {
        const c = try h.connect();
        defer c.close();
        try c.write(request);
        try c.halfClose();
        // A reply or none, then the end of the connection.
        if (c.reply(true)) |r| {
            var reply = r;
            reply.deinit();
            try std.testing.expect(reply.close);
        } else |_| {}
        try expectAlive(h);
    }
}

test "a small body nothing reads is skipped and the connection kept" {
    const h = try Harness.start(.{});
    defer h.stop();
    const c = try h.connect();
    defer c.close();
    try c.write("POST / HTTP/1.1\r\nHost: localhost\r\nContent-Length: 5\r\n\r\nhelloGET /api/version HTTP/1.1\r\nHost: localhost\r\n\r\n");
    var r1 = try c.reply(true);
    defer r1.deinit();
    try std.testing.expectEqual(@as(u16, 405), r1.status);
    try std.testing.expect(!r1.close);
    var r2 = try c.reply(true);
    defer r2.deinit();
    try std.testing.expectEqual(@as(u16, 200), r2.status);
}

test "ops and events are limited before they are parsed" {
    const h = try Harness.start(.{});
    defer h.stop();
    const doc = try pdf.document.buildTestPdf(gpa, 1);
    defer gpa.free(doc);
    const id = try h.open(doc);

    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    // One op too many.
    try body.appendSlice(gpa, "{\"ops\":[");
    for (0..api.max_ops + 1) |i| try body.appendSlice(gpa, if (i == 0) "{}" else ",{}");
    try body.appendSlice(gpa, "]}");
    {
        var r = try post(h, &id, "ops", body.items);
        defer r.deinit();
        try std.testing.expectEqual(@as(u16, 413), r.status);
        try std.testing.expectEqualStrings("TooManyOps", try r.code());
    }
    // Small, but with too many values for its parsed tree.
    for ([_][]const u8{ "ops", "events" }) |sub| {
        body.clearRetainingCapacity();
        try body.appendSlice(gpa, "{\"x\":[0");
        for (0..api.max_json_values) |_| try body.appendSlice(gpa, ",0");
        try body.appendSlice(gpa, "]}");
        var r = try post(h, &id, sub, body.items);
        defer r.deinit();
        try std.testing.expectEqual(@as(u16, 413), r.status);
        try std.testing.expectEqualStrings("TooManyValues", try r.code());
    }
    // Larger than the endpoint takes: refused before it is read.
    {
        const c = try h.connect();
        defer c.close();
        const head = try std.fmt.allocPrint(gpa, "POST /api/docs/{s}/ops HTTP/1.1\r\nHost: localhost\r\nContent-Length: {d}\r\n\r\n", .{ &id, api.max_ops_body + 1 });
        defer gpa.free(head);
        try c.write(head);
        var r = try c.reply(true);
        defer r.deinit();
        try std.testing.expectEqual(@as(u16, 413), r.status);
        try std.testing.expectEqualStrings("BodyTooLarge", try r.code());
        try std.testing.expect(r.close);
    }
}

fn post(h: *Harness, id: []const u8, sub: []const u8, body: []const u8) !Reply {
    const head = try std.fmt.allocPrint(gpa, "POST /api/docs/{s}/{s} HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n", .{ id, sub, body.len });
    defer gpa.free(head);
    const c = try h.connect();
    defer c.close();
    try c.write(head);
    try c.write(body);
    return c.reply(true);
}

test "a chunked upload over the limit is refused without buffering it" {
    const h = try Harness.start(.{});
    defer h.stop();
    const doc = try pdf.document.buildTestPdf(gpa, 1);
    defer gpa.free(doc);
    const id = try h.open(doc);

    const chunk = try gpa.alloc(u8, 256 * 1024);
    defer gpa.free(chunk);
    @memset(chunk, 'x');
    for ([_]struct { []const u8, usize }{
        .{ "images?name=a.png", images.max_file_bytes },
        .{ "fragments?name=a.xdp", session.max_fragment_bytes },
    }) |case| {
        const c = try h.connect();
        defer c.close();
        const head = try std.fmt.allocPrint(gpa, "POST /api/docs/{s}/{s} HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n", .{ &id, case[0] });
        defer gpa.free(head);
        try c.write(head);
        // Just over the limit, and no last chunk: a server that waits for
        // the whole body before it checks its size would not answer.
        var sent: usize = 0;
        while (sent <= case[1]) : (sent += chunk.len) {
            try c.conn.out.print("{x}\r\n", .{chunk.len});
            try c.conn.out.writeAll(chunk);
            try c.conn.out.writeAll("\r\n");
        }
        try c.conn.out.flush();
        var r = try c.reply(true);
        defer r.deinit();
        try std.testing.expectEqual(@as(u16, 413), r.status);
        try std.testing.expectEqualStrings("BodyTooLarge", try r.code());
        try std.testing.expect(r.close);
    }
    try h.settle(0, 5000);
    try std.testing.expectEqual(@as(usize, 0), h.srv.bodies.load(.monotonic));
}

test "request bodies in memory have a total" {
    const h = try Harness.start(.{ .body_budget = 1024 * 1024 });
    defer h.stop();
    const doc = try pdf.document.buildTestPdf(gpa, 1);
    defer gpa.free(doc);
    const id = try h.open(doc);
    // The first body is always taken, and holds most of the budget while
    // its client is slow to send it.
    const a = try h.connect();
    defer a.close();
    try a.write("POST /api/docs HTTP/1.1\r\nHost: localhost\r\nContent-Length: 800000\r\n\r\n%PDF-");
    // Its own reservation: the document's above is given back only after
    // its reply, which the client may already have.
    while (h.srv.bodies.load(.monotonic) < 800000) try Io.sleep(h.io(), .fromMilliseconds(5), .awake);
    var r = try h.ask("POST /api/docs HTTP/1.1\r\nHost: localhost\r\nContent-Length: 800000\r\n\r\n");
    defer r.deinit();
    try std.testing.expectEqual(@as(u16, 503), r.status);
    try std.testing.expectEqualStrings("ServerBusy", try r.code());
    try std.testing.expect(r.retry_after);
    // A small body, whose JSON makes a large tree: that counts too.
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    try body.appendSlice(gpa, "{\"x\":[0");
    for (0..10_000) |_| try body.appendSlice(gpa, ",0");
    try body.appendSlice(gpa, "]}");
    var r2 = try post(h, &id, "ops", body.items);
    defer r2.deinit();
    try std.testing.expectEqual(@as(u16, 503), r2.status);
    try std.testing.expectEqualStrings("ServerBusy", try r2.code());
}

test "a request body that comes too slowly gets 408" {
    const h = try Harness.start(.{ .body_timeout = .fromMilliseconds(200) });
    defer h.stop();
    const c = try h.connect();
    defer c.close();
    try c.write("POST /api/docs HTTP/1.1\r\nHost: localhost\r\nContent-Length: 1000\r\n\r\n%PDF-");
    var r = try c.reply(true);
    defer r.deinit();
    try std.testing.expectEqual(@as(u16, 408), r.status);
    try std.testing.expect(r.close);
}

test "the list of documents does not wait for a busy document" {
    const h = try Harness.start(.{});
    defer h.stop();
    const doc = try pdf.document.buildTestPdf(gpa, 2);
    defer gpa.free(doc);
    const id = try h.open(doc);
    const sess = h.srv.store.acquire(&id).?;
    defer h.srv.store.release(sess);
    sess.mutex.lockUncancelable(h.io());
    defer sess.mutex.unlock(h.io());
    var r = try h.ask("GET /api/docs HTTP/1.1\r\nHost: localhost\r\n\r\n");
    defer r.deinit();
    try std.testing.expectEqual(@as(u16, 200), r.status);
    try std.testing.expect(std.mem.indexOf(u8, r.body, &id) != null);
    try std.testing.expect(std.mem.indexOf(u8, r.body, "\"pageCount\":2") != null);
}

test "a client that does not read its replies holds no document" {
    // Shrinking the socket's buffers needs setsockopt.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const h = try Harness.start(.{ .write_timeout = .fromSeconds(3) });
    defer h.stop();
    const doc = try pdf.document.buildTestPdf(gpa, 1);
    defer gpa.free(doc);
    const id = try h.open(doc);

    // Many requests for the document's info, none of whose replies are
    // read: the server's writes stall once the buffers are full.
    const a = try h.connect();
    defer a.close();
    const small: c_int = 4096;
    try std.posix.setsockopt(a.stream.socket.handle, std.posix.SOL.SOCKET, std.posix.SO.RCVBUF, std.mem.asBytes(&small));
    const one = try std.fmt.allocPrint(gpa, "GET /api/docs/{s} HTTP/1.1\r\nHost: localhost\r\n\r\n", .{&id});
    defer gpa.free(one);
    a.conn.write_limit = .{ .idle = .fromMilliseconds(100) };
    for (0..20_000) |_| a.conn.out.writeAll(one) catch break;
    a.conn.out.flush() catch {};
    try Io.sleep(h.io(), .fromMilliseconds(200), .awake);

    // While the server waits to write to it, the document answers others.
    const t0 = Io.Clock.Timestamp.now(h.io(), .awake);
    const info = try std.fmt.allocPrint(gpa, "GET /api/docs/{s} HTTP/1.1\r\nHost: localhost\r\n\r\n", .{&id});
    defer gpa.free(info);
    var r = try h.ask(info);
    defer r.deinit();
    try std.testing.expectEqual(@as(u16, 200), r.status);
    try std.testing.expect(t0.untilNow(h.io()).raw.toMilliseconds() < 2000);
    // And the stalled connection is closed after the write timeout.
    try h.settle(0, 10_000);
}

test "the password of an encrypted PDF goes in a header, never in the URL" {
    const h = try Harness.start(.{});
    defer h.stop();
    // Made up at run time.
    var raw: [9]u8 = undefined;
    h.io().random(&raw);
    var pw: [12]u8 = undefined;
    _ = std.base64.url_safe_no_pad.Encoder.encode(&pw, &raw);
    const plain = try pdf.document.buildTestPdf(gpa, 1);
    defer gpa.free(plain);
    const d = try pdf.Document.open(gpa, plain, .{ .borrow = true });
    defer d.deinit();
    const locked = try pdf.writer.saveToBytes(d, gpa, .{ .encrypt = .{ .user_password = &pw, .io = h.io() } });
    defer gpa.free(locked);

    const in_url = try std.fmt.allocPrint(gpa, "&password={s}", .{&pw});
    defer gpa.free(in_url);
    const in_header = try std.fmt.allocPrint(gpa, "X-PDF-Password: {s}\r\n", .{&pw});
    defer gpa.free(in_header);
    const wrong = try std.fmt.allocPrint(gpa, "X-PDF-Password: {s}%41\r\n", .{&pw});
    defer gpa.free(wrong);
    // Query, header, status, code.
    const cases = [_]struct { []const u8, []const u8, u16, ?[]const u8 }{
        .{ "", "", 401, "DocumentPasswordRequired" },
        .{ in_url, "", 400, "PasswordInUrl" },
        .{ "", wrong, 401, "IncorrectPassword" },
        .{ "", in_header, 201, null },
    };
    for (cases) |case| {
        const head = try std.fmt.allocPrint(gpa, "POST /api/docs?name=e.pdf{s} HTTP/1.1\r\nHost: localhost\r\n{s}Content-Length: {d}\r\n\r\n", .{ case[0], case[1], locked.len });
        defer gpa.free(head);
        const c = try h.connect();
        defer c.close();
        try c.write(head);
        try c.write(locked);
        var r = try c.reply(true);
        defer r.deinit();
        try std.testing.expectEqual(case[2], r.status);
        if (case[3]) |code| try std.testing.expectEqualStrings(code, try r.code());
    }
}

test "names that are not UTF-8 come back as strings" {
    const h = try Harness.start(.{});
    defer h.stop();
    const doc = try pdf.document.buildTestPdf(gpa, 1);
    defer gpa.free(doc);
    const head = try std.fmt.allocPrint(gpa, "POST /api/docs?name=a%FF%C3.pdf HTTP/1.1\r\nHost: localhost\r\nContent-Length: {d}\r\n\r\n", .{doc.len});
    defer gpa.free(head);
    const c = try h.connect();
    defer c.close();
    try c.write(head);
    try c.write(doc);
    var r = try c.reply(true);
    defer r.deinit();
    try std.testing.expectEqual(@as(u16, 201), r.status);
    const parsed = try std.json.parseFromSlice(struct { name: []const u8 }, gpa, r.body, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try std.testing.expectEqualStrings("a\u{FFFD}\u{FFFD}.pdf", parsed.value.name);
}

test "the documents' memory budget refuses with 507" {
    const doc = try pdf.document.buildTestPdf(gpa, 1);
    defer gpa.free(doc);
    const h = try Harness.start(.{ .docs_budget = 2 * doc.len + doc.len / 2 });
    defer h.stop();
    _ = try h.open(doc);
    _ = try h.open(doc);
    const head = try std.fmt.allocPrint(gpa, "POST /api/docs?name=t.pdf HTTP/1.1\r\nHost: localhost\r\nContent-Length: {d}\r\n\r\n", .{doc.len});
    defer gpa.free(head);
    const c = try h.connect();
    defer c.close();
    try c.write(head);
    try c.write(doc);
    var r = try c.reply(true);
    defer r.deinit();
    try std.testing.expectEqual(@as(u16, 507), r.status);
    try std.testing.expectEqualStrings("DocumentMemoryFull", try r.code());
}

test "attachments are never cached" {
    const h = try Harness.start(.{});
    defer h.stop();
    const doc = try pdf.document.buildTestPdf(gpa, 1);
    defer gpa.free(doc);
    const id = try h.open(doc);
    {
        var r = try post(h, &id, "ops", "{\"op\":\"attach\",\"name\":\"a.txt\",\"data\":\"aGVsbG8=\"}");
        defer r.deinit();
        try std.testing.expectEqual(@as(u16, 200), r.status);
    }
    const get = try std.fmt.allocPrint(gpa, "GET /api/docs/{s}/attachments/0 HTTP/1.1\r\nHost: localhost\r\n\r\n", .{&id});
    defer gpa.free(get);
    var r = try h.ask(get);
    defer r.deinit();
    try std.testing.expectEqual(@as(u16, 200), r.status);
    try std.testing.expectEqualStrings("hello", r.body);
    try std.testing.expect(r.no_store);
}

test "a render that runs out of time sends the page drawn so far" {
    const doc = try pdf.document.buildTestPdf(gpa, 1);
    defer gpa.free(doc);
    for ([_]bool{ false, true }) |late| {
        const h = try Harness.start(.{ .render_timeout = if (late) .zero else server.render_timeout });
        defer h.stop();
        const id = try h.open(doc);
        const get = try std.fmt.allocPrint(gpa, "GET /api/docs/{s}/render?page=0 HTTP/1.1\r\nHost: localhost\r\n\r\n", .{&id});
        defer gpa.free(get);
        var r = try h.ask(get);
        defer r.deinit();
        try std.testing.expectEqual(@as(u16, 200), r.status);
        try std.testing.expect(std.mem.startsWith(u8, r.body, "\x89PNG"));
        try std.testing.expectEqual(late, std.mem.indexOf(u8, r.warnings, "cancelled") != null);
    }
}

test "a render stops when its client goes away" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try addr.listen(io, .{});
    defer listener.deinit(io);
    const client = try listener.socket.address.connect(io, .{ .mode = .stream });
    const stream = try listener.accept(io);
    defer stream.close(io);
    var buf: [64]u8 = undefined;
    var wbuf: [64]u8 = undefined;
    var c: server.Conn = .init(io, stream, &buf, &wbuf, .fromSeconds(5));
    var flag: std.atomic.Value(bool) = .init(false);
    // At its deadline.
    const soon: std.Io.Clock.Timestamp = .fromNow(io, .{ .raw = .fromMilliseconds(50), .clock = .awake });
    var timer = try io.concurrent(api.watchRender, .{ io, &c, &flag, soon });
    defer timer.cancel(io) catch {};
    try timer.await(io);
    try std.testing.expect(flag.load(.monotonic));

    // And when the client closes its connection.
    flag.store(false, .monotonic);
    const later: std.Io.Clock.Timestamp = .fromNow(io, .{ .raw = .fromSeconds(60), .clock = .awake });
    var watch = try io.concurrent(api.watchRender, .{ io, &c, &flag, later });
    defer watch.cancel(io) catch {};
    try std.Io.sleep(io, .fromMilliseconds(150), .awake);
    try std.testing.expect(!flag.load(.monotonic));
    client.close(io);
    try watch.await(io);
    try std.testing.expect(flag.load(.monotonic));
}

test "TSA credentials go over https only" {
    const h = try Harness.start(.{});
    defer h.stop();
    const doc = try pdf.document.buildTestPdf(gpa, 1);
    defer gpa.free(doc);
    const id = try h.open(doc);
    // Made up at run time.
    var raw: [9]u8 = undefined;
    h.io().random(&raw);
    var pw: [12]u8 = undefined;
    _ = std.base64.url_safe_no_pad.Encoder.encode(&pw, &raw);
    // Refused before the key is read, and before any network request (the
    // .invalid names resolve nowhere anyway).
    for ([_][]const u8{ "http://tsa.invalid/", "HTTP://tsa.invalid/", "tsa.invalid" }) |url| {
        const body = try std.fmt.allocPrint(gpa, "{{\"tsa\":\"{s}\",\"tsa_user\":\"me\",\"tsa_password\":\"{s}\"}}", .{ url, &pw });
        defer gpa.free(body);
        var r = try post(h, &id, "sign", body);
        defer r.deinit();
        try std.testing.expectEqual(@as(u16, 400), r.status);
        try std.testing.expectEqualStrings("TsaNeedsHttps", try r.code());
    }
    // https:, or no credentials: on to the key, which is missing.
    for ([_][]const u8{
        "{\"tsa\":\"https://tsa.invalid/\",\"tsa_user\":\"me\"}",
        "{\"tsa\":\"http://tsa.invalid/\"}",
    }) |body| {
        var r = try post(h, &id, "sign", body);
        defer r.deinit();
        try std.testing.expect(!std.mem.eql(u8, try r.code(), "TsaNeedsHttps"));
        try std.testing.expect(r.status != 200);
    }
}
