//! HTTP server for the web editor (`pdftools serve`).
//!
//! std.http.Server over std.Io.net: one concurrent task (a pooled thread with
//! the default `std.Io.Threaded`) per connection, HTTP/1.1 keep-alive, request
//! bodies up to `max_body` bytes. Static assets (the web UI and PDF.js) are
//! embedded in the binary; `/api/...` is the JSON API (api.zig).

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const http = std.http;

pub const session = @import("session.zig");
pub const assets = @import("assets.zig");
pub const api = @import("api.zig");
pub const annots = @import("annots.zig");

pub const default_max_body: usize = 200 * 1024 * 1024;

pub const Options = struct {
    host: []const u8 = "127.0.0.1",
    port: u16 = 8080,
    max_body: usize = default_max_body,
    /// Log every request to stderr.
    log_requests: bool = true,
    /// Development: serve the UI files from this directory (src/server/assets)
    /// instead of the copies embedded in the binary.
    assets_dir: ?[]const u8 = null,
};

pub const Server = struct {
    gpa: Allocator,
    io: Io,
    opts: Options,
    store: session.Store,
    listener: ?Io.net.Server = null,
    /// Bound address (with the actual port when 0 was requested).
    address: Io.net.IpAddress = undefined,
    loopback: bool = true,

    pub fn init(gpa: Allocator, io: Io, opts: Options) Server {
        return .{ .gpa = gpa, .io = io, .opts = opts, .store = .init(gpa, io) };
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
        s.loopback = switch (s.address) {
            .ip4 => |a4| a4.bytes[0] == 127,
            .ip6 => |a6| Io.net.Ip6Address.isLoopBack(a6),
        };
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
            group.concurrent(s.io, handleConnection, .{ s, stream }) catch {
                // No thread available: serve inline rather than drop the client.
                handleConnection(s, stream);
            };
        }
    }

    fn handleConnection(s: *Server, stream: Io.net.Stream) void {
        const io = s.io;
        defer stream.close(io);
        var recv_buf: [32 * 1024]u8 = undefined;
        var send_buf: [64 * 1024]u8 = undefined;
        var sr = stream.reader(io, &recv_buf);
        var sw = stream.writer(io, &send_buf);
        var hs: http.Server = .init(&sr.interface, &sw.interface);
        while (hs.reader.state == .ready) {
            var req = hs.receiveHead() catch |err| switch (err) {
                error.HttpConnectionClosing => return,
                error.HttpHeadersOversize => {
                    sw.interface.writeAll("HTTP/1.1 431 Request Header Fields Too Large\r\nconnection: close\r\ncontent-length: 0\r\n\r\n") catch {};
                    sw.interface.flush() catch {};
                    return;
                },
                else => return,
            };
            s.handleRequest(&req) catch |err| {
                if (err != error.WriteFailed and err != error.ReadFailed)
                    logLine("connection error: {s}", .{@errorName(err)});
                return;
            };
        }
    }

    fn handleRequest(s: *Server, req: *http.Server.Request) !void {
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
            .req = req,
            .arena = arena,
            .method = req.head.method,
            .path = try percentDecode(arena, target[0 .. qpos orelse target.len], false),
            .query = if (qpos) |q| target[q + 1 ..] else "",
            .content_type = if (req.head.content_type) |ct| try arena.dupe(u8, ct) else null,
        };

        if (s.loopback and !s.hostAllowed(req)) {
            try x.sendError(.forbidden, "Forbidden", "host not allowed (DNS rebinding protection)");
        } else if (std.mem.startsWith(u8, x.path, "/api/")) {
            api.handle(&x) catch |err| switch (err) {
                error.WriteFailed, error.ReadFailed => return err,
                else => if (!x.responded) {
                    const status: http.Status = switch (err) {
                        error.BodyTooLarge => .payload_too_large,
                        error.OutOfMemory => .service_unavailable,
                        else => .internal_server_error,
                    };
                    x.keep_alive = err != error.BodyTooLarge;
                    try x.sendError(status, @errorName(err), "");
                },
            };
        } else {
            try s.serveStatic(&x);
        }
        if (!x.responded) try x.sendError(.internal_server_error, "NoResponse", "");

        if (s.opts.log_requests) {
            const dt = t0.untilNow(io, .awake);
            const us: u64 = @intCast(@max(0, @divTrunc(dt.toNanoseconds(), 1000)));
            logLine("{s} {s} {d} {d}.{d}ms {d}B", .{
                @tagName(x.method), target, @backingInt(x.status), us / 1000, (us % 1000) / 100, x.sent_bytes,
            });
        }
    }

    fn hostAllowed(s: *Server, req: *http.Server.Request) bool {
        var it = req.iterateHeaders();
        while (it.next()) |h| {
            if (!std.ascii.eqlIgnoreCase(h.name, "host")) continue;
            const host = h.value;
            const name = if (std.mem.startsWith(u8, host, "[")) blk: {
                const end = std.mem.indexOfScalar(u8, host, ']') orelse return false;
                break :blk host[1..end];
            } else if (std.mem.lastIndexOfScalar(u8, host, ':')) |c| host[0..c] else host;
            _ = s;
            return std.ascii.eqlIgnoreCase(name, "localhost") or std.mem.eql(u8, name, "127.0.0.1") or
                std.mem.eql(u8, name, "::1") or std.ascii.endsWithIgnoreCase(name, ".localhost");
        }
        return true; // HTTP/1.0 clients without Host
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

/// One request: the parsed head, an arena that lives until the reply is sent,
/// and the reply helpers.
pub const Exchange = struct {
    server: *Server,
    req: *http.Server.Request,
    arena: Allocator,
    method: http.Method,
    /// Percent-decoded path without the query.
    path: []const u8,
    /// Raw query string (without '?').
    query: []const u8,
    content_type: ?[]const u8,
    responded: bool = false,
    status: http.Status = .ok,
    sent_bytes: usize = 0,
    keep_alive: bool = true,
    body_read: bool = false,

    pub fn gpa(x: *const Exchange) Allocator {
        return x.server.gpa;
    }

    pub fn io(x: *const Exchange) Io {
        return x.server.io;
    }

    pub fn send(x: *Exchange, status: http.Status, content_type: []const u8, body: []const u8, extra: []const http.Header) !void {
        var headers: [12]http.Header = undefined;
        var n: usize = 0;
        headers[n] = .{ .name = "content-type", .value = content_type };
        n += 1;
        headers[n] = .{ .name = "x-content-type-options", .value = "nosniff" };
        n += 1;
        for (extra) |h| {
            if (n == headers.len) break;
            headers[n] = h;
            n += 1;
        }
        x.responded = true;
        x.status = status;
        x.sent_bytes = body.len;
        try x.req.respond(body, .{
            .status = status,
            .keep_alive = x.keep_alive,
            .extra_headers = headers[0..n],
        });
    }

    pub fn sendJson(x: *Exchange, status: http.Status, body: []const u8) !void {
        try x.send(status, "application/json; charset=utf-8", body, &.{.{ .name = "cache-control", .value = "no-store" }});
    }

    /// `{"error": message, "code": code}`.
    pub fn sendError(x: *Exchange, status: http.Status, code: []const u8, message: []const u8) !void {
        var aw: Io.Writer.Allocating = .init(x.arena);
        var jw: std.json.Stringify = .{ .writer = &aw.writer };
        try jw.beginObject();
        try jw.objectField("error");
        try jw.write(if (message.len > 0) message else (status.phrase() orelse code));
        try jw.objectField("code");
        try jw.write(code);
        try jw.objectField("status");
        try jw.write(@backingInt(status));
        try jw.endObject();
        try x.sendJson(status, aw.written());
    }

    pub const BodyError = error{ BodyTooLarge, ReadFailed, OutOfMemory, WriteFailed, HttpExpectationFailed };

    /// Read the whole request body (at most `max_body` bytes).
    pub fn readBody(x: *Exchange, alloc: Allocator) BodyError![]u8 {
        const max = x.server.opts.max_body;
        if (x.req.head.content_length) |len| if (len > max) {
            x.keep_alive = false;
            return error.BodyTooLarge;
        };
        x.body_read = true;
        var transfer: [4096]u8 = undefined;
        const r = x.req.readerExpectContinue(&transfer) catch |err| switch (err) {
            error.WriteFailed => return error.WriteFailed,
            error.HttpExpectationFailed => return error.HttpExpectationFailed,
        };
        return r.allocRemaining(alloc, .limited(max)) catch |err| switch (err) {
            error.StreamTooLong => {
                x.keep_alive = false;
                return error.BodyTooLarge;
            },
            error.ReadFailed => return error.ReadFailed,
            error.OutOfMemory => return error.OutOfMemory,
        };
    }

    /// Value of query parameter `name` (percent-decoded), or null.
    pub fn queryParam(x: *Exchange, name: []const u8) ?[]const u8 {
        var it = std.mem.splitScalar(u8, x.query, '&');
        while (it.next()) |kv| {
            const eq = std.mem.indexOfScalar(u8, kv, '=') orelse kv.len;
            const k = percentDecode(x.arena, kv[0..eq], true) catch continue;
            if (!std.mem.eql(u8, k, name)) continue;
            return percentDecode(x.arena, if (eq < kv.len) kv[eq + 1 ..] else "", true) catch null;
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

pub fn logLine(comptime fmt: []const u8, args: anytype) void {
    std.debug.print("[serve] " ++ fmt ++ "\n", args);
}

test "percentDecode" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const r = try percentDecode(arena.allocator(), "a%20b+c%2", true);
    try std.testing.expectEqualStrings("a b c%2", r);
}

test {
    _ = session;
    _ = annots;
    _ = api;
    _ = assets;
}
