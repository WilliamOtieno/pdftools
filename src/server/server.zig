//! HTTP server for the web editor (`pdftools serve`).
//!
//! std.http.Server over std.Io.net: one concurrent task (a pooled thread with
//! the default `std.Io.Threaded`) per connection, HTTP/1.1 keep-alive, request
//! bodies up to `max_body` bytes. Static assets (the web UI and PDF.js) are
//! embedded in the binary; `/api/...` is the JSON API (api.zig).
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
/// A request head must arrive within this time after the connection opened
/// or the previous response was sent: idle keep-alive connections and
/// clients that send their headers slowly are closed then.
pub const head_timeout: Io.Duration = .fromSeconds(30);
/// The longest a client may stay silent while it sends a request body.
pub const body_timeout: Io.Duration = .fromSeconds(60);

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
    /// Memory the form scripts of all open documents may take at once.
    scripts_total: usize = session.default_scripts_total,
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

    pub fn init(gpa: Allocator, io: Io, opts: Options) Server {
        var store: session.Store = .init(gpa, io);
        store.scripts_total = opts.scripts_total;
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
            _ = s.active.fetchAdd(1, .monotonic);
            group.concurrent(s.io, handleConnection, .{ s, stream }) catch {
                // No thread available: serve inline rather than drop the
                // client (the read timeouts bound how long this takes).
                handleConnection(s, stream);
            };
        }
    }

    /// Turn a connection away when `max_connections` are being served.
    fn refuse(io: Io, stream: Io.net.Stream) void {
        defer stream.close(io);
        var buf: [256]u8 = undefined;
        var sw = stream.writer(io, &buf);
        sw.interface.writeAll("HTTP/1.1 503 Service Unavailable\r\nretry-after: 1\r\nconnection: close\r\ncontent-length: 0\r\n\r\n") catch return;
        sw.interface.flush() catch {};
    }

    fn handleConnection(s: *Server, stream: Io.net.Stream) void {
        const io = s.io;
        defer _ = s.active.fetchSub(1, .monotonic);
        defer stream.close(io);
        var recv_buf: [32 * 1024]u8 = undefined;
        // Request bodies may carry secrets (POST sign): clear what was
        // received once the connection ends.
        defer std.crypto.secureZero(u8, &recv_buf);
        var send_buf: [64 * 1024]u8 = undefined;
        var sr: ConnReader = .init(io, stream, &recv_buf);
        var sw = stream.writer(io, &send_buf);
        var hs: http.Server = .init(&sr.interface, &sw.interface);
        while (hs.reader.state == .ready) {
            // The whole head within `head_timeout`, then the body (if any)
            // without long pauses.
            sr.limit = .{ .deadline = .fromNow(io, .{ .raw = s.opts.head_timeout, .clock = .awake }) };
            var req = hs.receiveHead() catch |err| switch (err) {
                error.HttpConnectionClosing => return,
                error.HttpHeadersOversize => {
                    sw.interface.writeAll("HTTP/1.1 431 Request Header Fields Too Large\r\nconnection: close\r\ncontent-length: 0\r\n\r\n") catch {};
                    sw.interface.flush() catch {};
                    return;
                },
                else => return,
            };
            sr.limit = .{ .idle = s.opts.body_timeout };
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

        if (refusal(requestFacts(req, x.path), s.opts.allow_hosts)) |why| {
            // Skip a small body to keep the connection; close it rather
            // than read a large one.
            x.keep_alive = req.head.transfer_encoding == .none and (req.head.content_length orelse 0) <= 64 * 1024;
            try x.sendError(.forbidden, "Forbidden", why);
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
        var headers: [security_headers.len + 8]http.Header = undefined;
        var n: usize = 0;
        headers[n] = .{ .name = "content-type", .value = content_type };
        n += 1;
        for (security_headers) |h| {
            headers[n] = h;
            n += 1;
        }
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
        return x.readBodyMax(alloc, x.server.opts.max_body);
    }

    /// Read the whole request body, at most `max` bytes (and `max_body`).
    /// The transfer buffer is cleared afterwards: bodies may hold secrets.
    pub fn readBodyMax(x: *Exchange, alloc: Allocator, max_in: usize) BodyError![]u8 {
        const max = @min(max_in, x.server.opts.max_body);
        if (x.req.head.content_length) |len| if (len > max) {
            x.keep_alive = false;
            return error.BodyTooLarge;
        };
        x.body_read = true;
        var transfer: [4096]u8 = undefined;
        defer std.crypto.secureZero(u8, &transfer);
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

/// Socket reader whose reads give up after a while (`limit`), so that idle
/// or slow clients cannot hold a connection thread forever. On Windows the
/// standard library has no socket timeouts yet: reads wait as long as the
/// client keeps the connection open.
const ConnReader = struct {
    io: Io,
    stream: Io.net.Stream,
    interface: Io.Reader,
    limit: Limit = .{ .idle = body_timeout },
    err: ?anyerror = null,

    const Limit = union(enum) {
        /// Reads fail from this time on.
        deadline: Io.Clock.Timestamp,
        /// Each read may wait this long.
        idle: Io.Duration,
    };

    fn init(io: Io, stream: Io.net.Stream, buffer: []u8) ConnReader {
        return .{
            .io = io,
            .stream = stream,
            .interface = .{
                .vtable = &.{ .stream = streamImpl, .readVec = readVec },
                .buffer = buffer,
                .seek = 0,
                .end = 0,
            },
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
        const r: *ConnReader = @alignCast(@fieldParentPtr("interface", io_r));
        var iovecs: [8][]u8 = undefined;
        const dest_n, const data_size = try io_r.writableVector(&iovecs, data);
        const n = r.read(iovecs[0..dest_n]) catch |err| {
            r.err = err;
            return error.ReadFailed;
        };
        if (n == 0) return error.EndOfStream;
        if (n > data_size) {
            io_r.end += n - data_size;
            return data_size;
        }
        return n;
    }

    fn read(r: *ConnReader, dest: [][]u8) !usize {
        if (builtin.os.tag == .windows) return r.stream.read(r.io, dest);
        const deadline = switch (r.limit) {
            .deadline => |d| d,
            .idle => |d| Io.Clock.Timestamp.fromNow(r.io, .{ .raw = d, .clock = .awake }),
        };
        if (builtin.os.tag == .linux) {
            try r.waitReadable(deadline);
            return r.stream.read(r.io, dest);
        }
        var storage: [1]Io.Operation.Storage = undefined;
        var batch: Io.Batch = .init(&storage);
        batch.addAt(0, .{ .net_read = .{ .socket_handle = r.stream.socket.handle, .data = dest } });
        batch.awaitConcurrent(r.io, .{ .deadline = deadline }) catch |err| {
            batch.cancel(r.io);
            return switch (err) {
                error.ConcurrencyUnavailable => r.stream.read(r.io, dest),
                else => |e| e,
            };
        };
        const result = try batch.next().?.result.net_read;
        return result.data_len;
    }

    /// Waits until the socket can be read (data, end of stream or an error,
    /// which the read then reports) or `deadline` passes. On Linux the
    /// standard library's timed wait makes the poll system call on x86_64,
    /// which Android's seccomp filter allows only for 32-bit programs: the
    /// server was killed with SIGSYS on its first request. ppoll is allowed
    /// everywhere.
    fn waitReadable(r: *ConnReader, deadline: Io.Clock.Timestamp) !void {
        const linux = std.os.linux;
        while (true) {
            const left = deadline.durationFromNow(r.io).raw.nanoseconds;
            if (left <= 0) return error.Timeout;
            var ts: linux.timespec = .{
                .sec = @intCast(@divTrunc(left, std.time.ns_per_s)),
                .nsec = @intCast(@rem(left, std.time.ns_per_s)),
            };
            var fds = [1]linux.pollfd{.{ .fd = r.stream.socket.handle, .events = linux.POLL.IN }};
            const rc = linux.ppoll(&fds, fds.len, &ts, null);
            switch (linux.errno(rc)) {
                .SUCCESS => if (rc != 0) return,
                .INTR => try r.io.checkCancel(),
                .NOMEM => return error.SystemResources,
                else => |e| return std.posix.unexpectedErrno(e),
            }
        }
    }
};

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

test "ConnReader gives up on a silent client" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const addr = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try addr.listen(io, .{});
    defer listener.deinit(io);
    const client = try listener.socket.address.connect(io, .{ .mode = .stream });
    defer client.close(io);
    const conn = try listener.accept(io);
    defer conn.close(io);

    var buf: [64]u8 = undefined;
    var r: ConnReader = .init(io, conn, &buf);
    r.limit = .{ .idle = .fromMilliseconds(50) };
    try std.testing.expectError(error.ReadFailed, r.interface.fill(1));
    try std.testing.expectEqual(@as(anyerror, error.Timeout), r.err.?);

    var wbuf: [16]u8 = undefined;
    var w = client.writer(io, &wbuf);
    try w.interface.writeAll("hi");
    try w.interface.flush();
    r.limit = .{ .deadline = .fromNow(io, .{ .raw = .fromSeconds(5), .clock = .awake }) };
    try r.interface.fill(2);
    try std.testing.expectEqualStrings("hi", r.interface.buffered());
}

test {
    _ = session;
    _ = annots;
    _ = api;
    _ = assets;
    _ = @import("images.zig");
    _ = @import("secret.zig");
}
