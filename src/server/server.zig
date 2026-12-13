//! HTTP server for the web editor (`pdftools serve`).
//!
//! std.http.Server over std.Io.net: one concurrent task (a pooled thread with
//! the default `std.Io.Threaded`) per connection, HTTP/1.1 keep-alive, request
//! bodies up to `max_body` bytes. Static assets (the web UI and PDF.js) are
//! embedded in the binary; `/api/...` is the JSON API (api.zig).
//!
//! Clients cannot hold the server's resources for long: a request head must
//! arrive within `head_timeout`, bodies and replies must keep moving
//! (`body_timeout`, `write_timeout`, `min_rate`), request bodies in memory
//! have a total (`body_budget`), and so do open documents
//! (session.Budget). A handler's reply is written once it has returned
//! (`Exchange.send`), so no reply is written while a document is locked.
//!
//! There is no authentication, so every request is checked before it is
//! served (`refusal`): the Host header must name this machine (DNS
//! rebinding), state-changing requests must come from the editor's own origin
//! (cross-site request forgery), and other sites may not call the API at all.
//! No CORS headers are sent, and every response carries a strict
//! Content-Security-Policy (`security_headers`).

const std = @import("std");
const builtin = @import("builtin");
const pdf = @import("pdf");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const http = std.http;

pub const session = @import("session.zig");
pub const assets = @import("assets.zig");
pub const api = @import("api.zig");
pub const annots = @import("annots.zig");

pub const default_max_body: usize = 200 * 1024 * 1024;
/// Connections served at once; further ones get 503 until some close.
/// Browsers open at most six per server.
pub const max_connections = 512;
/// Connections one client address may have at once when the server listens
/// on a network address (not loopback), so that one machine cannot take
/// them all; clients on this machine are not counted.
pub const max_per_client = 64;
/// A request head must arrive within this time after the connection opened
/// or the previous response was sent: idle keep-alive connections and
/// clients that send their headers slowly are closed then.
pub const head_timeout: Io.Duration = .fromSeconds(30);
/// The longest a client may stay silent while it sends a request body.
pub const body_timeout: Io.Duration = .fromSeconds(60);
/// The longest a client may go without taking any of a reply.
pub const write_timeout: Io.Duration = .fromSeconds(60);
/// Once a request body or a reply has taken `body_timeout` (`write_timeout`),
/// it must have averaged this many bytes a second: a client that trickles
/// bytes cannot hold a connection for days. A 200 MB body may take an hour.
pub const min_rate: u64 = 64 * 1024;
/// Time a page render may take; the page is then sent as drawn so far (the
/// renderer's work budget usually stops a heavy page well before).
pub const render_timeout: Io.Duration = .fromSeconds(10);
/// Request bodies all connections may hold in memory at once. A request
/// whose body does not fit gets 503 (ServerBusy); a body is always taken
/// when no other is being received.
pub const default_body_budget: usize = 512 * 1024 * 1024;
/// A request body that a handler did not read is skipped when it has at
/// most this many bytes, to keep the connection; a larger one closes it.
pub const max_skipped_body = 64 * 1024;

pub const Options = struct {
    host: []const u8 = "127.0.0.1",
    port: u16 = 8080,
    max_body: usize = default_max_body,
    /// Log every request to stderr.
    log_requests: bool = true,
    /// Development: serve the UI files from this directory (src/server/assets)
    /// instead of the copies embedded in the binary.
    assets_dir: ?[]const u8 = null,
    /// Host names accepted in the Host header besides localhost and IP
    /// addresses (`--allow-host`), for a name of this machine on the network.
    allow_hosts: []const []const u8 = &.{},
    /// The system's fonts XFA forms' text may draw characters no font of
    /// the PDF has from (one index and font cache for every document and
    /// thread); null: none.
    system_fonts: ?*pdf.sysfonts.Cache = null,
    head_timeout: Io.Duration = head_timeout,
    body_timeout: Io.Duration = body_timeout,
    write_timeout: Io.Duration = write_timeout,
    /// Bytes a second (0: no minimum).
    min_rate: u64 = min_rate,
    render_timeout: Io.Duration = render_timeout,
    /// Memory the form scripts of all open documents may take at once.
    scripts_total: usize = session.default_scripts_total,
    /// Request bodies in memory at once.
    body_budget: usize = default_body_budget,
    /// Memory the open documents may take together (session.Budget).
    docs_budget: usize = session.default_docs_budget,
    /// Connections a client address may have at once (0: no limit); only
    /// when listening on a network address.
    per_client: u32 = max_per_client,
};

/// Sent with every response. The policy allows the editor's own files only:
/// no inline script and no eval (PDF.js runs with `isEvalSupported: false`);
/// images may also be data: and blob: URLs (signature previews), fonts data:
/// URLs (PDF.js). Pages may not be framed by other sites, and other sites may
/// not embed the responses.
pub const security_headers = [_]http.Header{
    .{ .name = "x-content-type-options", .value = "nosniff" },
    .{ .name = "content-security-policy", .value = "default-src 'self'; script-src 'self'; style-src 'self'; " ++
        "img-src 'self' data: blob:; font-src 'self' data:; connect-src 'self'; worker-src 'self'; " ++
        "object-src 'none'; base-uri 'none'; form-action 'self'; frame-ancestors 'none'" },
    .{ .name = "x-frame-options", .value = "DENY" },
    .{ .name = "referrer-policy", .value = "no-referrer" },
    .{ .name = "cross-origin-opener-policy", .value = "same-origin" },
    .{ .name = "cross-origin-resource-policy", .value = "same-origin" },
};

pub const Server = struct {
    gpa: Allocator,
    io: Io,
    opts: Options,
    store: session.Store,
    listener: ?Io.net.Server = null,
    /// Bound address (with the actual port when 0 was requested).
    address: Io.net.IpAddress = undefined,
    /// Connections being served.
    active: std.atomic.Value(u32) = .init(0),
    /// Request body bytes held (Exchange.reserve).
    bodies: std.atomic.Value(usize) = .init(0),
    /// Connections per client address.
    clients: Clients = .{},

    pub fn init(gpa: Allocator, io: Io, opts: Options) Server {
        var store: session.Store = .init(gpa, io);
        store.scripts_total = opts.scripts_total;
        store.budget.limit = opts.docs_budget;
        return .{ .gpa = gpa, .io = io, .opts = opts, .store = store };
    }

    pub fn deinit(s: *Server) void {
        if (s.listener) |*l| l.deinit(s.io);
        s.store.deinit();
    }

    pub fn listen(s: *Server) !void {
        const host = if (std.mem.eql(u8, s.opts.host, "localhost")) "127.0.0.1" else s.opts.host;
        const addr = try Io.net.IpAddress.parse(host, s.opts.port);
        const l = try addr.listen(s.io, .{ .reuse_address = true });
        s.address = l.socket.address;
        s.listener = l;
    }

    pub fn port(s: *const Server) u16 {
        return s.address.getPort();
    }

    /// "http://host:port/" for printing (caller provides the buffer).
    pub fn url(s: *const Server, buf: []u8) []const u8 {
        const unspecified = std.mem.eql(u8, s.opts.host, "0.0.0.0") or std.mem.eql(u8, s.opts.host, "::");
        const host = if (unspecified or std.mem.eql(u8, s.opts.host, "127.0.0.1")) "localhost" else s.opts.host;
        const bracket = std.mem.indexOfScalar(u8, host, ':') != null;
        return std.fmt.bufPrint(buf, "http://{s}{s}{s}:{d}/", .{
            if (bracket) "[" else "", host, if (bracket) "]" else "", s.port(),
        }) catch "http://localhost/";
    }

    /// Accept connections until the listener fails or the task is canceled.
    pub fn run(s: *Server) !void {
        const l = &(s.listener orelse return error.NotListening);
        var group: Io.Group = .init;
        defer group.cancel(s.io);
        while (true) {
            const stream = l.accept(s.io) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.ConnectionAborted, error.ProtocolFailure, error.BlockedByFirewall => continue,
                error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded, error.SystemResources => {
                    logLine("accept: {s} (retrying)", .{@errorName(err)});
                    Io.sleep(s.io, .fromMilliseconds(50), .awake) catch return error.Canceled;
                    continue;
                },
                else => return err,
            };
            if (s.active.load(.monotonic) >= max_connections) {
                refuse(s.io, stream);
                continue;
            }
            const client = s.clientKey(stream.socket.address);
            if (client) |k| if (!s.clients.enter(s.io, k, s.opts.per_client)) {
                refuse(s.io, stream);
                continue;
            };
            _ = s.active.fetchAdd(1, .monotonic);
            group.concurrent(s.io, handleConnection, .{ s, stream, client }) catch {
                // No thread available: serve inline rather than drop the
                // client (the read timeouts bound how long this takes).
                handleConnection(s, stream, client);
            };
        }
    }

    /// The address `peer` is counted under for `per_client`, or null when
    /// it is not counted: the server listens on loopback only, or the
    /// client is on this machine.
    fn clientKey(s: *const Server, peer: Io.net.IpAddress) ?[16]u8 {
        if (s.opts.per_client == 0 or isLoopback(s.address) or isLoopback(peer)) return null;
        return switch (peer) {
            .ip4 => |a| [12]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff } ++ a.bytes,
            .ip6 => |a| a.bytes,
        };
    }

    /// Turn a connection away when `max_connections` are being served.
    /// An error reply, as Exchange.sendError writes it, for a connection
    /// that has no request to reply to (the connection closes after it).
    fn rawError(comptime status: []const u8, comptime extra: []const u8, comptime code: []const u8, comptime message: []const u8) []const u8 {
        const body = "{\"error\":\"" ++ message ++ "\",\"code\":\"" ++ code ++ "\",\"status\":" ++ status[0..3] ++ "}";
        return std.fmt.comptimePrint("HTTP/1.1 {s}\r\nconnection: close\r\ncontent-type: application/json; charset=utf-8\r\ncache-control: no-store\r\n{s}content-length: {d}\r\n\r\n{s}", .{ status, extra, body.len, body });
    }

    fn refuse(io: Io, stream: Io.net.Stream) void {
        defer stream.close(io);
        var buf: [256]u8 = undefined;
        var sw = stream.writer(io, &buf);
        sw.interface.writeAll(rawError("503 Service Unavailable", "retry-after: 1\r\n", "TooManyConnections", "the server has too many connections: try again shortly")) catch return;
        sw.interface.flush() catch {};
    }

    fn handleConnection(s: *Server, stream: Io.net.Stream, client: ?[16]u8) void {
        const io = s.io;
        defer _ = s.active.fetchSub(1, .monotonic);
        defer if (client) |k| s.clients.leave(io, k);
        defer stream.close(io);
        var recv_buf: [32 * 1024]u8 = undefined;
        // Request bodies may carry secrets (POST sign): clear what was
        // received once the connection ends.
        defer std.crypto.secureZero(u8, &recv_buf);
        var send_buf: [64 * 1024]u8 = undefined;
        var conn: Conn = .init(io, stream, &recv_buf, &send_buf, s.opts.write_timeout);
        defer conn.lingerIfNeeded();
        var hs: http.Server = .init(&conn.in, &conn.out);
        while (hs.reader.state == .ready) {
            // The whole head within `head_timeout`, then the body (if any)
            // without long pauses and at `min_rate`.
            conn.read_limit = .{ .deadline = .fromNow(io, .{ .raw = s.opts.head_timeout, .clock = .awake }), .idle = s.opts.head_timeout };
            var req = hs.receiveHead() catch |err| switch (err) {
                error.HttpConnectionClosing => return,
                error.HttpHeadersOversize => {
                    conn.out.writeAll(rawError("431 Request Header Fields Too Large", "", "HeadersTooLarge", "the request's headers are larger than 32 KiB")) catch {};
                    conn.out.flush() catch {};
                    return;
                },
                else => return,
            };
            conn.read_limit = .paced(io, s.opts.body_timeout, s.opts.min_rate);
            s.handleRequest(&conn, &req) catch |err| {
                if (err != error.WriteFailed and err != error.ReadFailed)
                    logLine("connection error: {s}", .{@errorName(err)});
                return;
            };
        }
    }

    fn handleRequest(s: *Server, conn: *Conn, req: *http.Server.Request) !void {
        const io = s.io;
        const t0 = Io.Timestamp.now(io, .awake);
        var arena_state: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        // Head strings are invalidated once the body is read: copy what we need.
        const target = try arena.dupe(u8, req.head.target);
        const qpos = std.mem.indexOfScalar(u8, target, '?');
        var x: Exchange = .{
            .server = s,
            .conn = conn,
            .req = req,
            .arena = arena,
            .method = req.head.method,
            .path = try session.validUtf8(arena, try percentDecode(arena, target[0 .. qpos orelse target.len], false)),
            .query = if (qpos) |q| target[q + 1 ..] else "",
            .content_type = if (req.head.content_type) |ct| try arena.dupe(u8, ct) else null,
        };
        defer _ = s.bodies.fetchSub(x.reserved, .monotonic);

        if (refusal(requestFacts(req, x.path), s.opts.allow_hosts)) |why| {
            try x.sendError(.forbidden, "Forbidden", why);
        } else if (std.mem.startsWith(u8, x.path, "/api/")) {
            api.handle(&x) catch |err| switch (err) {
                error.WriteFailed => return err,
                error.ReadFailed => {
                    // A body that came too slowly gets a reply; a client
                    // that went away does not.
                    if (x.responded or !timedOut(conn.read_err)) return err;
                    x.keep_alive = false;
                    try x.sendError(.request_timeout, "RequestTimeout", "the request body did not arrive in time");
                },
                else => if (!x.responded) {
                    const status: http.Status, const message: []const u8 = switch (err) {
                        error.BodyTooLarge => .{ .payload_too_large, try std.fmt.allocPrint(arena, "the request body is larger than this endpoint takes ({d} bytes)", .{x.body_limit}) },
                        error.ServerBusy => .{ .service_unavailable, "the server is receiving too many large requests at once: try again shortly" },
                        error.DocumentMemoryFull => .{ .insufficient_storage, document_memory_full },
                        error.HttpExpectationFailed => .{ .expectation_failed, "only Expect: 100-continue is supported" },
                        error.OutOfMemory => .{ .service_unavailable, "" },
                        else => .{ .internal_server_error, "" },
                    };
                    const retry: []const http.Header = if (err == error.ServerBusy) &.{.{ .name = "retry-after", .value = "5" }} else &.{};
                    const code = if (err == error.HttpExpectationFailed) "ExpectationFailed" else @errorName(err);
                    try x.sendErrorWith(status, code, message, retry);
                },
            };
        } else {
            try s.serveStatic(&x);
        }
        if (!x.responded) try x.sendError(.internal_server_error, "NoResponse", "");
        // Every lock the handler took is released: the reply goes out now.
        try x.finish();

        if (s.opts.log_requests) {
            const dt = t0.untilNow(io, .awake);
            const us: u64 = @intCast(@max(0, @divTrunc(dt.toNanoseconds(), 1000)));
            logLine("{s} {s} {d} {d}.{d}ms {d}B", .{
                @tagName(x.method), logSafe(arena, redactQuery(arena, target)), @backingInt(x.status), us / 1000, (us % 1000) / 100, x.sent_bytes,
            });
        }
    }

    fn serveStatic(s: *Server, x: *Exchange) !void {
        if (x.method != .GET and x.method != .HEAD) {
            return x.sendError(.method_not_allowed, "MethodNotAllowed", "");
        }
        const asset = assets.find(x.path) orelse return x.sendError(.not_found, "NotFound", x.path);
        const cache = if (asset.immutable) "public, max-age=86400" else "no-cache";
        var data = asset.data;
        if (s.opts.assets_dir) |dir| if (!asset.immutable) {
            const rel = if (std.mem.eql(u8, asset.path, "/")) "index.html" else asset.path[1..];
            const full = try std.fs.path.join(x.arena, &.{ dir, rel });
            data = Io.Dir.cwd().readFileAlloc(s.io, full, x.arena, .limited(16 << 20)) catch asset.data;
        };
        try x.send(.ok, asset.mime, data, &.{.{ .name = "cache-control", .value = cache }});
    }
};

/// The message of a DocumentMemoryFull error.
pub const document_memory_full = "the open documents fill the memory the server keeps for them: close some, or reopen one to drop its undo history";

/// One request: the parsed head, an arena that lives until the reply is sent,
/// and the reply helpers.
pub const Exchange = struct {
    server: *Server,
    conn: *Conn,
    req: *http.Server.Request,
    arena: Allocator,
    method: http.Method,
    /// Percent-decoded path without the query (valid UTF-8).
    path: []const u8,
    /// Raw query string (without '?').
    query: []const u8,
    content_type: ?[]const u8,
    responded: bool = false,
    status: http.Status = .ok,
    sent_bytes: usize = 0,
    keep_alive: bool = true,
    /// Reading the request body started; `body_done`: it was read to its end.
    body_read: bool = false,
    body_done: bool = false,
    /// The largest body the endpoint takes (for the 413 message).
    body_limit: usize = 0,
    /// Bytes of the server's body budget this request holds.
    reserved: usize = 0,
    /// The reply `send` keeps for `finish`.
    reply_body: []const u8 = "",
    reply_headers: []const http.Header = &.{},

    pub fn gpa(x: *const Exchange) Allocator {
        return x.server.gpa;
    }

    pub fn io(x: *const Exchange) Io {
        return x.server.io;
    }

    /// Keep the reply; it is written once the handler has returned
    /// (`finish`), so never while the handler holds a document's lock: a
    /// client that does not read its reply cannot hold the document.
    /// `body` must live as long as the request: in `arena`, or static.
    /// The headers are copied.
    pub fn send(x: *Exchange, status: http.Status, content_type: []const u8, body: []const u8, extra: []const http.Header) !void {
        const headers = try x.arena.alloc(http.Header, 1 + security_headers.len + extra.len);
        headers[0] = .{ .name = "content-type", .value = try x.arena.dupe(u8, content_type) };
        @memcpy(headers[1..][0..security_headers.len], &security_headers);
        for (extra, headers[1 + security_headers.len ..]) |h, *o| {
            o.* = .{ .name = try x.arena.dupe(u8, h.name), .value = try x.arena.dupe(u8, h.value) };
        }
        x.responded = true;
        x.status = status;
        x.sent_bytes = body.len;
        x.reply_body = body;
        x.reply_headers = headers;
    }

    /// Write the reply `send` kept.
    fn finish(x: *Exchange) !void {
        const head = &x.req.head;
        const framed = head.transfer_encoding != .none or head.content_length != null;
        const has_body = head.transfer_encoding != .none or (head.content_length orelse 0) > 0;
        var keep = x.keep_alive;
        if (!x.body_read) {
            // std.http must never skip a body itself: it asserts that the
            // body was all there (a client that sent less and half-closed
            // the connection killed the server), and a HEAD request's
            // body it never reads (readerExpectNone returns an empty
            // reader for HEAD), which it then asserts on too.
            if (framed) keep = keep and x.method != .HEAD and x.skipBody();
            // No "100 Continue" for a body that is not read.
            head.expect = null;
        }
        if (!keep and has_body and !x.body_done) x.conn.linger = true;
        x.conn.write_limit = .paced(x.io(), x.server.opts.write_timeout, x.server.opts.min_rate);
        try x.req.respond(x.reply_body, .{
            .status = x.status,
            .keep_alive = keep,
            .extra_headers = x.reply_headers,
        });
    }

    /// Read and drop a small request body the handler did not read
    /// (at most `max_skipped_body` bytes, which the client may send
    /// without waiting for "100 Continue"), to keep the connection. False
    /// when the connection must close instead.
    fn skipBody(x: *Exchange) bool {
        const head = &x.req.head;
        if (head.transfer_encoding != .none or head.expect != null) return false;
        if ((head.content_length orelse 0) > max_skipped_body) return false;
        x.body_read = true;
        const r = x.req.readerExpectNone(&.{});
        _ = r.discardRemaining() catch return false;
        if (x.req.server.reader.state != .ready) return false; // the client stopped early
        x.body_done = true;
        return true;
    }

    pub fn sendJson(x: *Exchange, status: http.Status, body: []const u8) !void {
        try x.send(status, "application/json; charset=utf-8", body, &.{.{ .name = "cache-control", .value = "no-store" }});
    }

    /// `{"error": message, "code": code}`.
    pub fn sendError(x: *Exchange, status: http.Status, code: []const u8, message: []const u8) !void {
        return x.sendErrorWith(status, code, message, &.{});
    }

    /// `sendError` with `extra` headers.
    pub fn sendErrorWith(x: *Exchange, status: http.Status, code: []const u8, message: []const u8, extra: []const http.Header) !void {
        var aw: Io.Writer.Allocating = .init(x.arena);
        var jw: std.json.Stringify = .{ .writer = &aw.writer };
        try jw.beginObject();
        try jw.objectField("error");
        try jw.write(try session.validUtf8(x.arena, if (message.len > 0) message else (status.phrase() orelse code)));
        try jw.objectField("code");
        try jw.write(code);
        try jw.objectField("status");
        try jw.write(@backingInt(status));
        try jw.endObject();
        var headers: [4]http.Header = undefined;
        headers[0] = .{ .name = "cache-control", .value = "no-store" };
        const n = @min(extra.len, headers.len - 1);
        @memcpy(headers[1..][0..n], extra[0..n]);
        try x.send(status, "application/json; charset=utf-8", aw.written(), headers[0 .. 1 + n]);
    }

    pub const BodyError = error{ BodyTooLarge, ServerBusy, ReadFailed, OutOfMemory, WriteFailed, HttpExpectationFailed };

    /// Read the whole request body (at most `max_body` bytes).
    pub fn readBody(x: *Exchange, alloc: Allocator) BodyError![]u8 {
        return x.readBodyMax(alloc, x.server.opts.max_body);
    }

    /// Bodies of unknown length (chunked) are taken from the budget in
    /// steps of this size as they arrive.
    const body_step = 1024 * 1024;

    /// Read the whole request body, at most `max` bytes (and `max_body`):
    /// a larger one is refused as soon as it is known, before it is read
    /// when it has a Content-Length, after `max` + 1 bytes when chunked.
    /// The body is counted in the server's budget of bodies in memory
    /// (ServerBusy when it is full) until the request ends. The transfer
    /// buffer is cleared afterwards: bodies may hold secrets.
    pub fn readBodyMax(x: *Exchange, alloc: Allocator, max_in: usize) BodyError![]u8 {
        const max = @min(max_in, x.server.opts.max_body);
        x.body_limit = max;
        const head = &x.req.head;
        // Without Transfer-Encoding a request body has a Content-Length, or
        // none at all.
        const length: ?u64 = if (head.transfer_encoding != .none) null else head.content_length orelse 0;
        if (length) |len| {
            if (len > max) return x.refuseBody(error.BodyTooLarge);
            x.reserve(@intCast(len)) catch |err| return x.refuseBody(err);
        }
        var transfer: [4096]u8 = undefined;
        defer std.crypto.secureZero(u8, &transfer);
        const r = x.req.readerExpectContinue(&transfer) catch |err| switch (err) {
            error.WriteFailed => return error.WriteFailed,
            error.HttpExpectationFailed => return x.refuseBody(error.HttpExpectationFailed),
        };
        x.body_read = true;
        var list: std.ArrayList(u8) = .empty;
        errdefer list.deinit(alloc);
        errdefer x.keep_alive = false;
        if (length) |len| {
            try list.ensureTotalCapacityPrecise(alloc, @intCast(len));
            // To the end of the body, which leaves std.http ready for the
            // next request.
            r.appendRemaining(alloc, &list, .limited64(len + 1)) catch |err| switch (err) {
                error.StreamTooLong => unreachable, // the body reader stops at the length
                error.ReadFailed => return error.ReadFailed,
                error.OutOfMemory => return error.OutOfMemory,
            };
            if (list.items.len != len) return error.ReadFailed; // the client closed early
        } else while (true) {
            const step = @min(body_step, max + 1 - list.items.len);
            try x.reserve(step);
            r.appendRemaining(alloc, &list, .limited(step)) catch |err| switch (err) {
                error.StreamTooLong => {
                    if (list.items.len > max) return x.refuseBody(error.BodyTooLarge);
                    continue;
                },
                error.ReadFailed => return error.ReadFailed,
                error.OutOfMemory => return error.OutOfMemory,
            };
            break;
        }
        x.body_done = true;
        return list.toOwnedSlice(alloc);
    }

    /// A body is refused without being read (all of it): the connection
    /// closes after the reply, which goes without "100 Continue".
    fn refuseBody(x: *Exchange, err: BodyError) BodyError {
        x.keep_alive = false;
        if (!x.body_read) x.req.head.expect = null;
        return err;
    }

    /// Take `n` bytes from the server's budget of bodies in memory (for a
    /// body, or what is made of it). They are given back when the request
    /// ends. A request is always let through when no other holds any of it.
    pub fn reserve(x: *Exchange, n: usize) error{ServerBusy}!void {
        const s = x.server;
        var used = s.bodies.load(.monotonic);
        while (true) {
            if (used > x.reserved and used +| n > s.opts.body_budget) return error.ServerBusy;
            used = s.bodies.cmpxchgWeak(used, used + n, .monotonic, .monotonic) orelse break;
        }
        x.reserved += n;
    }

    /// The first value of request header `name`; only before the body is
    /// read.
    pub fn header(x: *Exchange, name: []const u8) ?[]const u8 {
        var it = x.req.iterateHeaders();
        while (it.next()) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
        return null;
    }

    /// Clear what the connection received of this request (its head, and
    /// what was read of its body), after the body was read: it may hold
    /// secrets. What the client sent of a next request is kept.
    pub fn wipeReceived(x: *Exchange) void {
        const in = &x.conn.in;
        std.crypto.secureZero(u8, in.buffer[0..in.seek]);
        std.crypto.secureZero(u8, in.buffer[in.end..]);
    }

    /// Value of query parameter `name` (percent-decoded, made valid UTF-8),
    /// or null.
    pub fn queryParam(x: *Exchange, name: []const u8) ?[]const u8 {
        var it = std.mem.splitScalar(u8, x.query, '&');
        while (it.next()) |kv| {
            const eq = std.mem.indexOfScalar(u8, kv, '=') orelse kv.len;
            const k = percentDecode(x.arena, kv[0..eq], true) catch continue;
            if (!std.mem.eql(u8, k, name)) continue;
            const v = percentDecode(x.arena, if (eq < kv.len) kv[eq + 1 ..] else "", true) catch return null;
            return session.validUtf8(x.arena, v) catch null;
        }
        return null;
    }

    pub fn queryFlag(x: *Exchange, name: []const u8) bool {
        const v = x.queryParam(name) orelse return false;
        return !(std.mem.eql(u8, v, "0") or std.mem.eql(u8, v, "false") or std.mem.eql(u8, v, "no"));
    }
};

pub fn percentDecode(a: Allocator, s: []const u8, plus_is_space: bool) ![]u8 {
    var out = try a.alloc(u8, s.len);
    var i: usize = 0;
    var n: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c == '%' and i + 2 < s.len) {
            const hi = std.fmt.charToDigit(s[i + 1], 16) catch {
                out[n] = c;
                n += 1;
                continue;
            };
            const lo = std.fmt.charToDigit(s[i + 2], 16) catch {
                out[n] = c;
                n += 1;
                continue;
            };
            out[n] = hi * 16 + lo;
            i += 2;
        } else if (c == '+' and plus_is_space) {
            out[n] = ' ';
        } else {
            out[n] = c;
        }
        n += 1;
    }
    return out[0..n];
}

/// What `refusal` looks at in a request.
pub const RequestFacts = struct {
    method: http.Method,
    path: []const u8,
    host: ?[]const u8 = null,
    origin: ?[]const u8 = null,
    /// Sec-Fetch-Site.
    fetch_site: ?[]const u8 = null,
    /// One of these headers came more than once.
    duplicate: bool = false,
};

fn requestFacts(req: *const http.Server.Request, path: []const u8) RequestFacts {
    var f: RequestFacts = .{ .method = req.head.method, .path = path };
    var it = req.iterateHeaders();
    while (it.next()) |h| {
        const slot = if (std.ascii.eqlIgnoreCase(h.name, "host"))
            &f.host
        else if (std.ascii.eqlIgnoreCase(h.name, "origin"))
            &f.origin
        else if (std.ascii.eqlIgnoreCase(h.name, "sec-fetch-site"))
            &f.fetch_site
        else
            continue;
        if (slot.* != null) f.duplicate = true;
        slot.* = h.value;
    }
    return f;
}

/// Why a request must be refused, or null to serve it.
///
/// - The Host header must name this machine (`hostAllowed`): a web page that
///   rebinds its own domain name to this address sends that name.
/// - Other sites may not use the API, and requests that change state (all
///   but GET and HEAD) must come from the editor's own origin. Browsers send
///   Sec-Fetch-Site and Origin with such requests; a request with neither
///   comes from a program such as curl, not from a web page.
pub fn refusal(f: RequestFacts, allow_hosts: []const []const u8) ?[]const u8 {
    if (f.duplicate) return "duplicate Host, Origin or Sec-Fetch-Site header";
    if (f.host) |h| if (!hostAllowed(h, allow_hosts))
        return "host not allowed (DNS rebinding protection; see serve --allow-host)";
    const safe = f.method == .GET or f.method == .HEAD;
    if (f.fetch_site) |site| {
        const own = std.ascii.eqlIgnoreCase(site, "same-origin") or std.ascii.eqlIgnoreCase(site, "none");
        if (!own and (!safe or std.mem.startsWith(u8, f.path, "/api/"))) return "cross-site request refused";
    }
    if (!safe) if (f.origin) |origin| if (!sameOrigin(origin, f.host)) return "cross-origin request refused";
    return null;
}

/// Whether `origin` ("http://localhost:8080") is the origin the request was
/// sent to, according to its Host header.
fn sameOrigin(origin: []const u8, host: ?[]const u8) bool {
    const h = host orelse return false;
    // "null" (sandboxed frames, file: pages) and other schemes never match.
    const rest = if (std.ascii.startsWithIgnoreCase(origin, "http://"))
        origin["http://".len..]
    else if (std.ascii.startsWithIgnoreCase(origin, "https://"))
        origin["https://".len..]
    else
        return false;
    return std.ascii.eqlIgnoreCase(rest, h);
}

/// Whether a Host header value names this server: an IP address, localhost
/// or a name under .localhost, or one of `allow_hosts`. DNS rebinding needs
/// a host name that the attacker controls, so other names are refused; an IP
/// address cannot be rebound. The port is not compared: it differs behind
/// forwarded ports (ssh -L, containers) and plays no part in rebinding.
pub fn hostAllowed(host: []const u8, allow_hosts: []const []const u8) bool {
    if (host.len == 0) return false;
    if (host[0] == '[') {
        const end = std.mem.indexOfScalar(u8, host, ']') orelse return false;
        if (!validPort(host[end + 1 ..])) return false;
        const ip = host[1..end];
        // Zone ids ("%25eth0") need a system lookup; browsers do not send them.
        if (std.mem.indexOfScalar(u8, ip, '%') != null) return false;
        _ = Io.net.Ip6Address.parse(ip, 0) catch return false;
        return true;
    }
    const colon = std.mem.lastIndexOfScalar(u8, host, ':');
    if (!validPort(if (colon) |c| host[c..] else "")) return false;
    var name = host[0 .. colon orelse host.len];
    if (Io.net.Ip4Address.parse(name, 0)) |_| return true else |_| {}
    if (std.mem.endsWith(u8, name, ".")) name = name[0 .. name.len - 1]; // "localhost."
    if (name.len == 0) return false;
    if (std.ascii.eqlIgnoreCase(name, "localhost") or std.ascii.endsWithIgnoreCase(name, ".localhost")) return true;
    for (allow_hosts) |a| {
        const want = if (std.mem.endsWith(u8, a, ".")) a[0 .. a.len - 1] else a;
        if (std.ascii.eqlIgnoreCase(name, want)) return true;
    }
    return false;
}

/// "", or ":" and at most five digits.
fn validPort(s: []const u8) bool {
    if (s.len == 0) return true;
    if (s[0] != ':' or s.len > 6) return false;
    for (s[1..]) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

/// A connection's socket, read and written with time limits, so that idle
/// or slow clients cannot hold a connection thread, and the memory of its
/// request, for long: each wait for the client is bounded (`Limit.idle`),
/// a request head has a deadline, and request bodies and replies must keep
/// a minimum rate (`Limit.pace`). On POSIX systems the socket is polled
/// before each read and write (a write sends what fits without blocking);
/// on Windows reads and writes are AFD requests cancelled at the deadline.
pub const Conn = struct {
    io: Io,
    stream: Io.net.Stream,
    in: Io.Reader,
    out: Io.Writer,
    read_limit: Limit,
    write_limit: Limit,
    /// Why the last read or write failed.
    read_err: ?anyerror = null,
    write_err: ?anyerror = null,
    /// The connection closes with a request body it did not read: what the
    /// client still sends is read for a moment before it closes (a socket
    /// closed with unread data resets the connection, and the client may
    /// lose the reply).
    linger: bool = false,

    pub const Limit = struct {
        /// Reads (writes) fail from this time on.
        deadline: ?Io.Clock.Timestamp = null,
        /// Each wait for the client may last this long.
        idle: Io.Duration,
        pace: ?Pace = null,

        /// Each wait at most `idle`, and from `idle` after now, `rate`
        /// bytes a second on average (0: no minimum rate).
        pub fn paced(io: Io, idle: Io.Duration, rate: u64) Limit {
            return .{ .idle = idle, .pace = if (rate == 0) null else .{ .start = .now(io, .awake), .grace = idle, .rate = rate } };
        }

        /// When the next read (write) must have happened.
        fn until(l: *const Limit, io: Io) Io.Clock.Timestamp {
            var t: Io.Clock.Timestamp = .fromNow(io, .{ .raw = l.idle, .clock = .awake });
            if (l.deadline) |d| {
                if (d.compare(.lt, t)) t = d;
            }
            if (l.pace) |p| {
                const allowed = p.grace.nanoseconds + @divTrunc(@as(i96, p.done) * std.time.ns_per_s, p.rate);
                const by = p.start.addDuration(.{ .raw = .fromNanoseconds(allowed), .clock = .awake });
                if (by.compare(.lt, t)) t = by;
            }
            return t;
        }

        fn count(l: *Limit, n: usize) void {
            if (l.pace) |*p| p.done += n;
        }
    };

    /// After `grace` from `start`, the bytes `done` must have taken at most
    /// `done / rate` seconds more.
    pub const Pace = struct {
        start: Io.Clock.Timestamp,
        grace: Io.Duration,
        rate: u64,
        done: u64 = 0,
    };

    pub fn init(io: Io, stream: Io.net.Stream, recv_buf: []u8, send_buf: []u8, idle: Io.Duration) Conn {
        return .{
            .io = io,
            .stream = stream,
            .in = .{
                .vtable = &.{ .stream = streamImpl, .readVec = readVec },
                .buffer = recv_buf,
                .seek = 0,
                .end = 0,
            },
            .out = .{
                .vtable = &.{ .drain = drain },
                .buffer = send_buf,
            },
            .read_limit = .{ .idle = idle },
            .write_limit = .{ .idle = idle },
        };
    }

    fn streamImpl(io_r: *Io.Reader, io_w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const dest = limit.slice(try io_w.writableSliceGreedy(1));
        var data: [1][]u8 = .{dest};
        const n = try readVec(io_r, &data);
        io_w.advance(n);
        return n;
    }

    fn readVec(io_r: *Io.Reader, data: [][]u8) Io.Reader.Error!usize {
        const c: *Conn = @alignCast(@fieldParentPtr("in", io_r));
        var iovecs: [8][]u8 = undefined;
        const dest_n, const data_size = try io_r.writableVector(&iovecs, data);
        const n = c.read(iovecs[0..dest_n]) catch |err| {
            if (err == error.EndOfStream) return error.EndOfStream;
            c.read_err = err;
            return error.ReadFailed;
        };
        if (n == 0) return error.EndOfStream;
        if (n > data_size) {
            io_r.end += n - data_size;
            return data_size;
        }
        return n;
    }

    fn drain(io_w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const c: *Conn = @alignCast(@fieldParentPtr("out", io_w));
        // One piece a time: the buffered bytes, else the first of `data`.
        const buffered = io_w.buffered();
        const piece = if (buffered.len > 0) buffered else for (data[0 .. data.len - 1]) |d| {
            if (d.len > 0) break d;
        } else if (splat > 0) data[data.len - 1] else "";
        if (piece.len == 0) return 0;
        const n = c.write(piece) catch |err| {
            c.write_err = err;
            return error.WriteFailed;
        };
        return if (buffered.len > 0) io_w.consume(n) else n;
    }

    fn read(c: *Conn, dest: [][]u8) !usize {
        const deadline = c.read_limit.until(c.io);
        const n = if (builtin.os.tag == .windows) try c.overlapped(.read, dest, "", deadline) else n: {
            try c.wait(.read, deadline);
            break :n try c.stream.read(c.io, dest);
        };
        c.read_limit.count(n);
        return n;
    }

    fn write(c: *Conn, bytes: []const u8) !usize {
        const deadline = c.write_limit.until(c.io);
        const n = if (builtin.os.tag == .windows) try c.overlapped(.write, &.{}, bytes, deadline) else try c.send(bytes, deadline);
        c.write_limit.count(n);
        return n;
    }

    /// Sends what of `bytes` fits in the socket's buffer once it has room,
    /// without blocking (POSIX). Linux takes MSG_DONTWAIT for that; macOS
    /// ignores it in sends, so elsewhere the socket is made nonblocking for
    /// the send (only this connection's task uses it, and the standard
    /// library's reads must not find it nonblocking).
    fn send(c: *Conn, bytes: []const u8, deadline: Io.Clock.Timestamp) !usize {
        const posix = std.posix;
        const fd = c.stream.socket.handle;
        while (true) {
            try c.wait(.write, deadline);
            const rc = if (builtin.os.tag == .linux)
                posix.system.sendto(fd, bytes.ptr, bytes.len, posix.MSG.DONTWAIT | posix.MSG.NOSIGNAL, null, 0)
            else rc: {
                const flags = posix.system.fcntl(fd, posix.F.GETFL);
                if (flags < 0) return posix.unexpectedErrno(posix.errno(flags));
                const nonblock: c_int = @bitCast(@as(u32, @bitCast(posix.O{ .NONBLOCK = true })));
                if (posix.errno(posix.system.fcntl(fd, posix.F.SETFL, flags | nonblock)) != .SUCCESS) return error.SystemResources;
                defer _ = posix.system.fcntl(fd, posix.F.SETFL, flags);
                break :rc posix.system.sendto(fd, bytes.ptr, bytes.len, posix.MSG.NOSIGNAL, null, 0);
            };
            switch (posix.errno(rc)) {
                .SUCCESS => return @intCast(rc),
                .INTR => try c.io.checkCancel(),
                .AGAIN => {},
                .PIPE, .CONNRESET, .NOTCONN => return error.ConnectionResetByPeer,
                .NOBUFS, .NOMEM => return error.SystemResources,
                else => |e| return posix.unexpectedErrno(e),
            }
        }
    }

    /// Waits until the socket can be read (written), or has an error,
    /// which the read (write) then reports, or `deadline` passes. On Linux
    /// this is ppoll: the standard library's timed wait makes the poll
    /// system call on x86_64, which Android's seccomp filter allows only
    /// for 32-bit programs (the server was killed with SIGSYS on its first
    /// request).
    fn wait(c: *Conn, comptime what: enum { read, write }, deadline: Io.Clock.Timestamp) !void {
        const posix = std.posix;
        while (true) {
            const left = deadline.durationFromNow(c.io).raw.nanoseconds;
            if (left <= 0) return error.Timeout;
            if (builtin.os.tag == .linux) {
                const linux = std.os.linux;
                var ts: linux.timespec = .{
                    .sec = @intCast(@divTrunc(left, std.time.ns_per_s)),
                    .nsec = @intCast(@rem(left, std.time.ns_per_s)),
                };
                var fds = [1]linux.pollfd{.{ .fd = c.stream.socket.handle, .events = if (what == .read) linux.POLL.IN else linux.POLL.OUT, .revents = 0 }};
                const rc = linux.ppoll(&fds, fds.len, &ts, null);
                switch (linux.errno(rc)) {
                    .SUCCESS => if (rc != 0) return,
                    .INTR => try c.io.checkCancel(),
                    .NOMEM => return error.SystemResources,
                    else => |e| return posix.unexpectedErrno(e),
                }
            } else {
                const ms: i32 = @intCast(@min(@divTrunc(left + std.time.ns_per_ms - 1, std.time.ns_per_ms), std.math.maxInt(i32)));
                var fds = [1]posix.pollfd{.{ .fd = c.stream.socket.handle, .events = if (what == .read) posix.POLL.IN else posix.POLL.OUT, .revents = 0 }};
                const rc = posix.system.poll(&fds, fds.len, ms);
                switch (posix.errno(rc)) {
                    .SUCCESS => if (rc != 0) return,
                    .INTR => try c.io.checkCancel(),
                    .NOMEM, .AGAIN => return error.SystemResources,
                    else => |e| return posix.unexpectedErrno(e),
                }
            }
        }
    }

    /// A read into `dest` (its first piece that is not empty) or a write of
    /// `bytes` on Windows, cancelled at `deadline`. Sockets there are AFD
    /// handles: the receive or send is the AFD request std.Io makes for a
    /// socket read or write, made through a batch so that it can be awaited
    /// with a deadline (socket timeouts do not apply to AFD requests, and
    /// std.Io's own socket reads and writes cannot be awaited with one).
    /// Without concurrency, a plain read or write.
    ///
    /// A write sends at most `max_send` bytes: Windows takes a send whole
    /// into its buffers whenever they are not full yet (64 MiB in 4 ms to a
    /// client that read nothing), so a larger one would let a client that
    /// does not read make the system hold the whole reply. As on POSIX, the
    /// socket then takes what fits and the next send waits.
    fn overlapped(c: *Conn, comptime what: enum { read, write }, dest: [][]u8, bytes: []const u8, deadline: Io.Clock.Timestamp) !usize {
        const piece: []u8 = for (dest) |d| {
            if (d.len > 0) break d;
        } else &.{};
        if ((what == .read and piece.len == 0) or (what == .write and bytes.len == 0)) return 0;
        const result = c.afdRequest(switch (what) {
            .read => .{ .receive = piece },
            .write => .{ .send = bytes[0..@min(bytes.len, max_send)] },
        }, deadline) catch |err| {
            if (err != error.ConcurrencyUnavailable) return err;
            const pieces = [1][]const u8{bytes};
            var w = c.stream.writer(c.io, &.{});
            return switch (what) {
                .read => c.stream.read(c.io, dest),
                .write => w.interface.vtable.drain(&w.interface, &pieces, 1) catch return w.err orelse error.WriteFailed,
            };
        };
        return result;
    }

    const max_send = 64 * 1024;

    const AfdRequest = union(enum) { receive: []u8, peek: []u8, send: []const u8 };

    /// One AFD receive (or peek) or send on the connection's socket, awaited
    /// until `deadline` and cancelled then (error.Timeout). Windows only.
    fn afdRequest(c: *Conn, req: AfdRequest, deadline: Io.Clock.Timestamp) !usize {
        // Past the deadline, nothing is asked, as on POSIX, where the wait
        // comes first: a request the socket can answer at once would
        // otherwise succeed, so a client sending too slowly kept going.
        if (deadline.durationFromNow(c.io).raw.nanoseconds <= 0) return error.Timeout;
        const windows = std.os.windows;
        const AFD = windows.AFD;
        const cap = std.math.maxInt(u32);
        const flags: AFD = .{ .NO_FAST_IO = true, .OVERLAPPED = true };
        var recv_buf: [1]AFD.WSABUF(.@"var") = undefined;
        var send_buf: [1]AFD.WSABUF(.@"const") = undefined;
        var recv_info: AFD.RECV_INFO = undefined;
        var send_info: AFD.SEND_INFO = undefined;
        const in: []const u8, const code = switch (req) {
            .receive, .peek => |b| in: {
                recv_buf[0] = .{ .len = @intCast(@min(b.len, cap)), .buf = b.ptr };
                recv_info = .{ .BufferArray = &recv_buf, .BufferCount = 1, .AfdFlags = flags, .TdiFlags = .{ .NORMAL = true, .PEEK = req == .peek } };
                break :in .{ std.mem.asBytes(&recv_info), windows.IOCTL.AFD.RECEIVE };
            },
            .send => |b| in: {
                send_buf[0] = .{ .len = @intCast(@min(b.len, cap)), .buf = b.ptr };
                send_info = .{ .BufferArray = &send_buf, .BufferCount = 1, .AfdFlags = flags, .TdiFlags = .{} };
                break :in .{ std.mem.asBytes(&send_info), windows.IOCTL.AFD.SEND };
            },
        };
        var storage: [1]Io.Operation.Storage = undefined;
        var batch: Io.Batch = .init(&storage);
        batch.addAt(0, .{ .device_io_control = .{
            .file = .{ .handle = c.stream.socket.handle, .flags = .{ .nonblocking = true } },
            .code = code,
            .in = in,
        } });
        const awaited = batch.awaitConcurrent(c.io, .{ .deadline = deadline });
        if (batch.pending.head != .none) {
            // The request is cancelled, and done with its buffers, before
            // they go out of scope. Not with Batch.cancel, which on Windows
            // waits for an APC before it cancels anything (Zig 0.17.1), so
            // for as long as the request takes: NtCancelIoFile cancels the
            // requests this thread made on the socket, which is this one.
            var cancel_iosb: windows.IO_STATUS_BLOCK = undefined;
            _ = windows.ntdll.NtCancelIoFile(c.stream.socket.handle, &cancel_iosb);
            while (batch.pending.head != .none) Io.Threaded.waitForApcOrAlert();
        }
        awaited catch |err| switch (err) {
            // A request that finished before it could be cancelled counts,
            // so that what it received or sent is not lost.
            error.Timeout => {},
            else => return err,
        };
        const iosb = (batch.next() orelse return error.Timeout).result.device_io_control;
        return switch (iosb.u.Status) {
            .SUCCESS => iosb.Information,
            .CANCELLED => error.Timeout,
            .INSUFFICIENT_RESOURCES => error.SystemResources,
            .CONNECTION_RESET, .CONNECTION_ABORTED, .REMOTE_DISCONNECT, .LOCAL_DISCONNECT => error.ConnectionResetByPeer,
            .IO_TIMEOUT => error.ConnectionTimedOut,
            else => |status| windows.unexpectedStatus(status),
        };
    }

    /// Whether the peer closed the connection or its sending side, so will
    /// not read a reply (the socket reads as ended; what it sent and was not
    /// read yet is left in place). Never waits (on Windows, a few
    /// milliseconds at most for the peek to come back).
    /// Safe from another thread while nothing reads the connection.
    pub fn peerClosed(c: *Conn) bool {
        if (builtin.os.tag == .windows) {
            // A receive that peeks: 0 bytes when the socket reads as ended;
            // one byte, left in place, when data is waiting; still pending
            // (then cancelled) when neither.
            var byte: [1]u8 = undefined;
            const deadline = Io.Clock.Timestamp.fromNow(c.io, .{ .raw = .fromMilliseconds(5), .clock = .awake });
            const n = c.afdRequest(.{ .peek = &byte }, deadline) catch |err| {
                // A task cancelled during the peek is cancelled at its next
                // cancelation point instead: error.Canceled is given once,
                // and this function cannot return it.
                if (err == error.Canceled) c.io.recancel();
                return err == error.ConnectionResetByPeer;
            };
            return n == 0;
        }
        const posix = std.posix;
        const fd = c.stream.socket.handle;
        if (builtin.os.tag == .linux) {
            const linux = std.os.linux;
            var ts: linux.timespec = .{ .sec = 0, .nsec = 0 };
            var fds = [1]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
            const rc = linux.ppoll(&fds, fds.len, &ts, null);
            if (linux.errno(rc) != .SUCCESS or rc == 0) return false;
        } else {
            var fds = [1]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
            const rc = posix.system.poll(&fds, fds.len, 0);
            if (posix.errno(rc) != .SUCCESS or rc == 0) return false;
        }
        var byte: [1]u8 = undefined;
        const n = posix.system.recvfrom(fd, &byte, 1, posix.MSG.PEEK | posix.MSG.DONTWAIT, null, null);
        return posix.errno(n) == .SUCCESS and n == 0;
    }

    /// After a reply to a request whose body was not read: stop sending,
    /// and read what the client still sends for a moment (at most 1 MiB in
    /// a second), so that the close does not reset the connection before
    /// the client has the reply.
    fn lingerIfNeeded(c: *Conn) void {
        if (!c.linger) return;
        c.stream.shutdown(c.io, .send) catch return;
        c.read_limit = .{ .deadline = .fromNow(c.io, .{ .raw = .fromSeconds(1), .clock = .awake }), .idle = .fromSeconds(1) };
        var scratch: [16 * 1024]u8 = undefined;
        defer std.crypto.secureZero(u8, &scratch);
        var total: usize = 0;
        while (total < 1 << 20) {
            var dest = [1][]u8{&scratch};
            const n = c.read(&dest) catch return;
            if (n == 0) return;
            total += n;
        }
    }
};

/// Connections per client address (Options.per_client).
const Clients = struct {
    mutex: Io.Mutex = .init,
    entries: [max_connections]Entry = undefined,
    len: usize = 0,

    const Entry = struct { key: [16]u8, n: u32 };

    /// Count a connection of `key`; false when it has `max` already.
    fn enter(cs: *Clients, io: Io, key: [16]u8, max: u32) bool {
        cs.mutex.lockUncancelable(io);
        defer cs.mutex.unlock(io);
        for (cs.entries[0..cs.len]) |*e| if (std.mem.eql(u8, &e.key, &key)) {
            if (e.n >= max) return false;
            e.n += 1;
            return true;
        };
        if (cs.len == cs.entries.len) return false;
        cs.entries[cs.len] = .{ .key = key, .n = 1 };
        cs.len += 1;
        return true;
    }

    fn leave(cs: *Clients, io: Io, key: [16]u8) void {
        cs.mutex.lockUncancelable(io);
        defer cs.mutex.unlock(io);
        for (cs.entries[0..cs.len], 0..) |*e, i| if (std.mem.eql(u8, &e.key, &key)) {
            e.n -= 1;
            if (e.n == 0) {
                cs.entries[i] = cs.entries[cs.len - 1];
                cs.len -= 1;
            }
            return;
        };
    }
};

fn timedOut(err: ?anyerror) bool {
    const e = err orelse return false;
    return e == error.Timeout;
}

/// 127.0.0.0/8, ::1, and IPv4-mapped 127.x.x.x.
fn isLoopback(a: Io.net.IpAddress) bool {
    return switch (a) {
        .ip4 => |v| v.bytes[0] == 127,
        .ip6 => |v| std.mem.eql(u8, &v.bytes, &([15]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 } ++ [1]u8{1})) or
            (std.mem.eql(u8, v.bytes[0..12], &[12]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff }) and v.bytes[12] == 127),
    };
}

/// `s` for the log, with control characters escaped (also the C1 controls
/// of UTF-8): names and paths from requests may not send escape sequences
/// to the terminal.
pub fn logSafe(a: Allocator, s: []const u8) []const u8 {
    for (s) |c| {
        if (c < 0x20 or c == 0x7f or c == 0xc2) break;
    } else return s;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        const c1 = c == 0xc2 and i + 1 < s.len and s[i + 1] >= 0x80 and s[i + 1] <= 0x9f;
        if (c < 0x20 or c == 0x7f) {
            out.print(a, "\\x{x:0>2}", .{c}) catch return "(unprintable)";
        } else if (c1) {
            out.print(a, "\\xc2\\x{x:0>2}", .{s[i + 1]}) catch return "(unprintable)";
            i += 1;
        } else {
            out.append(a, c) catch return "(unprintable)";
        }
    }
    return out.items;
}

/// `target` with the value of a `password` query parameter hidden.
fn redactQuery(a: Allocator, target: []const u8) []const u8 {
    const q = std.mem.indexOfScalar(u8, target, '?') orelse return target;
    if (std.mem.indexOf(u8, target[q..], "password") == null and std.mem.indexOf(u8, target[q..], "%") == null) return target;
    var out: std.ArrayList(u8) = .empty;
    out.appendSlice(a, target[0 .. q + 1]) catch return target[0..q];
    var it = std.mem.splitScalar(u8, target[q + 1 ..], '&');
    var first = true;
    while (it.next()) |kv| {
        if (!first) out.append(a, '&') catch return target[0..q];
        first = false;
        const eq = std.mem.indexOfScalar(u8, kv, '=') orelse kv.len;
        const key = percentDecode(a, kv[0..eq], true) catch return target[0..q];
        const shown = if (std.mem.eql(u8, key, "password") and eq < kv.len) "***" else kv[@min(eq + 1, kv.len)..];
        out.appendSlice(a, kv[0..@min(eq + 1, kv.len)]) catch return target[0..q];
        out.appendSlice(a, shown) catch return target[0..q];
    }
    return out.items;
}

pub fn logLine(comptime fmt: []const u8, args: anytype) void {
    if (builtin.is_test) return; // the tests' servers say nothing
    std.debug.print("[serve] " ++ fmt ++ "\n", args);
}

test "percentDecode" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const r = try percentDecode(arena.allocator(), "a%20b+c%2", true);
    try std.testing.expectEqualStrings("a b c%2", r);
}

test hostAllowed {
    const t = std.testing;
    const none: []const []const u8 = &.{};
    for ([_][]const u8{
        "localhost:8080",   "LocalHost",      "localhost.:8080", "app.localhost:8080",
        "127.0.0.1:8080",   "127.0.0.1",      "[::1]:8080",      "[::1]",
        "192.168.1.20:443", "[fe80::1]:8080", "0.0.0.0:8080",    "localhost:",
    }) |h| {
        t.expect(hostAllowed(h, none)) catch |err| {
            std.debug.print("refused: {s}\n", .{h});
            return err;
        };
    }
    for ([_][]const u8{
        "evil.example:8080", "127.0.0.1.nip.io:8080", "localhost.evil.example", "evil-localhost",
        "",                  "[::1",                  "[::1]x",                 "[fe80::1%25en0]:8080",
        "::1",               "localhost:80x",         "localhost:8080:1",       "pdf.lan:8080",
        "127.1:8080",        "localhost:1234567",     ":8080",                  "[evil.example]:8080",
    }) |h| {
        t.expect(!hostAllowed(h, none)) catch |err| {
            std.debug.print("allowed: {s}\n", .{h});
            return err;
        };
    }
    try t.expect(hostAllowed("PDF.lan:8080", &.{"pdf.lan"}));
    try t.expect(hostAllowed("pdf.lan.", &.{"pdf.lan"}));
    try t.expect(!hostAllowed("x.pdf.lan", &.{"pdf.lan"}));
}

test refusal {
    const t = std.testing;
    const none: []const []const u8 = &.{};
    const host = "localhost:8080";
    // What the editor sends.
    try t.expectEqual(null, refusal(.{ .method = .GET, .path = "/", .host = host, .fetch_site = "none" }, none));
    try t.expectEqual(null, refusal(.{ .method = .GET, .path = "/api/docs", .host = host, .fetch_site = "same-origin" }, none));
    try t.expectEqual(null, refusal(.{ .method = .POST, .path = "/api/docs", .host = host, .origin = "http://localhost:8080", .fetch_site = "same-origin" }, none));
    try t.expectEqual(null, refusal(.{ .method = .DELETE, .path = "/api/docs/x", .host = "[::1]:8080", .origin = "http://[::1]:8080" }, none));
    // Behind a TLS proxy (with --allow-host).
    try t.expectEqual(null, refusal(.{ .method = .POST, .path = "/api/docs", .host = "pdf.lan", .origin = "https://pdf.lan" }, &.{"pdf.lan"}));
    // Programs without Origin and Sec-Fetch-Site (curl), HTTP/1.0 without Host.
    try t.expectEqual(null, refusal(.{ .method = .POST, .path = "/api/docs", .host = host }, none));
    try t.expectEqual(null, refusal(.{ .method = .GET, .path = "/api/docs" }, none));
    // A link from another site to the editor.
    try t.expectEqual(null, refusal(.{ .method = .GET, .path = "/", .host = host, .fetch_site = "cross-site" }, none));

    // DNS rebinding.
    try t.expect(refusal(.{ .method = .GET, .path = "/api/docs", .host = "evil.example:8080", .fetch_site = "same-origin" }, none) != null);
    // Cross-site requests: forms, fetch(no-cors), other local servers.
    try t.expect(refusal(.{ .method = .POST, .path = "/api/docs", .host = host, .origin = "http://evil.example", .fetch_site = "cross-site" }, none) != null);
    try t.expect(refusal(.{ .method = .POST, .path = "/api/docs", .host = host, .origin = "http://evil.example" }, none) != null);
    try t.expect(refusal(.{ .method = .POST, .path = "/api/blobs", .host = host, .origin = "null" }, none) != null);
    try t.expect(refusal(.{ .method = .POST, .path = "/api/docs", .host = host, .origin = "http://localhost:3000", .fetch_site = "same-site" }, none) != null);
    try t.expect(refusal(.{ .method = .POST, .path = "/api/docs", .host = host, .fetch_site = "cross-site" }, none) != null);
    try t.expect(refusal(.{ .method = .POST, .path = "/x", .host = host, .fetch_site = "same-site" }, none) != null);
    try t.expect(refusal(.{ .method = .POST, .path = "/api/docs", .origin = "http://localhost:8080" }, none) != null);
    try t.expect(refusal(.{ .method = .GET, .path = "/api/docs/x/pdf", .host = host, .fetch_site = "cross-site" }, none) != null);
    try t.expect(refusal(.{ .method = .GET, .path = "/api/docs", .host = host, .duplicate = true }, none) != null);
}

test logSafe {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("plain é.pdf", logSafe(a, "plain é.pdf"));
    try std.testing.expectEqualStrings("\\x1b[31mred\\x0a\\xc2\\x9b", logSafe(a, "\x1b[31mred\n\xc2\x9b"));
    try std.testing.expectEqualStrings("/api/docs?name=a.pdf&password=***", redactQuery(a, "/api/docs?name=a.pdf&password=secret"));
    try std.testing.expectEqualStrings("/api/docs?pass%77ord=***&x", redactQuery(a, "/api/docs?pass%77ord=secret&x"));
    try std.testing.expectEqualStrings("/api/docs/x/text?page=1", redactQuery(a, "/api/docs/x/text?page=1"));
}

test "Conn gives up on a silent client, and on one that does not take its reply" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const addr = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try addr.listen(io, .{});
    defer listener.deinit(io);
    const client = try listener.socket.address.connect(io, .{ .mode = .stream });
    defer client.close(io);
    const stream = try listener.accept(io);
    defer stream.close(io);

    var buf: [64]u8 = undefined;
    var wbuf: [64 * 1024]u8 = undefined;
    var c: Conn = .init(io, stream, &buf, &wbuf, .fromMilliseconds(50));
    try std.testing.expectError(error.ReadFailed, c.in.fill(1));
    try std.testing.expectEqual(@as(anyerror, error.Timeout), c.read_err.?);

    var cbuf: [16]u8 = undefined;
    var w = client.writer(io, &cbuf);
    try w.interface.writeAll("hi");
    try w.interface.flush();
    c.read_limit = .{ .deadline = .fromNow(io, .{ .raw = .fromSeconds(5), .clock = .awake }), .idle = .fromSeconds(5) };
    try c.in.fill(2);
    try std.testing.expectEqualStrings("hi", c.in.buffered());

    // A reply the client never reads fills the socket's buffers; then the
    // write gives up.
    const big = try std.testing.allocator.alloc(u8, 64 << 20);
    defer std.testing.allocator.free(big);
    @memset(big, 'x');
    c.write_limit = .{ .idle = .fromMilliseconds(200) };
    try std.testing.expectError(error.WriteFailed, c.out.writeAll(big));
    try std.testing.expectEqual(@as(anyerror, error.Timeout), c.write_err.?);
}

test "Conn sees a client that went away" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const addr = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try addr.listen(io, .{});
    defer listener.deinit(io);
    const client = try listener.socket.address.connect(io, .{ .mode = .stream });
    const stream = try listener.accept(io);
    defer stream.close(io);
    var buf: [64]u8 = undefined;
    var wbuf: [64]u8 = undefined;
    var c: Conn = .init(io, stream, &buf, &wbuf, .fromSeconds(5));
    try std.testing.expect(!c.peerClosed());
    // Pipelined bytes are not an end, and stay to be read.
    var cbuf: [16]u8 = undefined;
    var w = client.writer(io, &cbuf);
    try w.interface.writeAll("GET");
    try w.interface.flush();
    try Io.sleep(io, .fromMilliseconds(50), .awake);
    try std.testing.expect(!c.peerClosed());
    client.close(io);
    try Io.sleep(io, .fromMilliseconds(50), .awake);
    // The bytes sent before the close come first.
    try c.in.fill(3);
    try std.testing.expectEqualStrings("GET", c.in.buffered());
    try std.testing.expect(c.peerClosed());
}

test "a slow body must keep the minimum rate" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const addr = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try addr.listen(io, .{});
    defer listener.deinit(io);
    const client = try listener.socket.address.connect(io, .{ .mode = .stream });
    defer client.close(io);
    const stream = try listener.accept(io);
    defer stream.close(io);

    var buf: [64]u8 = undefined;
    var wbuf: [64]u8 = undefined;
    var c: Conn = .init(io, stream, &buf, &wbuf, .fromSeconds(5));
    // 100 ms of grace, then 1000 bytes a second: a byte every 50 ms is too slow.
    c.read_limit = .paced(io, .fromMilliseconds(100), 1000);
    c.read_limit.idle = .fromSeconds(5);
    var cbuf: [1]u8 = undefined;
    var w = client.writer(io, &cbuf);
    const t0 = Io.Clock.Timestamp.now(io, .awake);
    var got: usize = 0;
    const failed = for (0..100) |_| {
        try w.interface.writeAll("x");
        try w.interface.flush();
        c.in.fill(got + 1) catch break true;
        got += 1;
        try Io.sleep(io, .fromMilliseconds(50), .awake);
    } else false;
    try std.testing.expect(failed);
    try std.testing.expectEqual(@as(anyerror, error.Timeout), c.read_err.?);
    // Within the grace time and its first bytes' allowance, long before
    // the 100 bytes were sent.
    try std.testing.expect(t0.untilNow(io).raw.toMilliseconds() < 2000);
    try std.testing.expect(got < 20);
}

test isLoopback {
    try std.testing.expect(isLoopback(try Io.net.IpAddress.parse("127.0.0.1", 0)));
    try std.testing.expect(isLoopback(try Io.net.IpAddress.parse("127.1.2.3", 0)));
    try std.testing.expect(isLoopback(try Io.net.IpAddress.parse("::1", 0)));
    try std.testing.expect(isLoopback(try Io.net.IpAddress.parse("::ffff:127.0.0.1", 0)));
    try std.testing.expect(!isLoopback(try Io.net.IpAddress.parse("0.0.0.0", 0)));
    try std.testing.expect(!isLoopback(try Io.net.IpAddress.parse("192.168.1.2", 0)));
    try std.testing.expect(!isLoopback(try Io.net.IpAddress.parse("::", 0)));
}

test Clients {
    var cs: Clients = .{};
    const io = std.testing.io;
    const a: [16]u8 = @splat(1);
    const b: [16]u8 = @splat(2);
    try std.testing.expect(cs.enter(io, a, 2));
    try std.testing.expect(cs.enter(io, a, 2));
    try std.testing.expect(!cs.enter(io, a, 2));
    try std.testing.expect(cs.enter(io, b, 2));
    cs.leave(io, a);
    try std.testing.expect(cs.enter(io, a, 2));
    cs.leave(io, a);
    cs.leave(io, a);
    cs.leave(io, b);
    try std.testing.expectEqual(@as(usize, 0), cs.len);
}

test {
    _ = session;
    _ = annots;
    _ = api;
    _ = assets;
    _ = @import("images.zig");
    _ = @import("secret.zig");
    _ = @import("server_test.zig");
}
