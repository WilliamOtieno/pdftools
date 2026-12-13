//! HTTP for the signature code: OCSP requests, CRL and certificate
//! downloads and RFC 3161 time stamps. Nothing here runs unless a caller
//! asks for the network (`signatures --online`, `sign --tsa`).
//!
//! Requests go through `Fetcher`, an interface, so that callers (and
//! tests) can supply their own transport; `Http` is the std.http.Client
//! one, with a time limit on the whole exchange, a size limit on the
//! response, and redirects followed only to http: (or, where allowed,
//! https:) URLs and only for GET requests.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Error = error{
    /// The URL could not be parsed, or names a scheme that is not allowed.
    UnsupportedUrl,
    /// No answer within the time limit.
    Timeout,
    /// The response is larger than the request allows.
    ResponseTooLarge,
    /// A redirect to another scheme, of a POST request, or too many.
    BadRedirect,
    /// Compressed responses are not accepted.
    UnsupportedEncoding,
    /// The connection could not be made, or broke.
    NetworkError,
    Canceled,
} || Allocator.Error;

pub const Method = enum { GET, POST };

pub const Request = struct {
    url: []const u8,
    method: Method = .GET,
    body: ?[]const u8 = null,
    content_type: ?[]const u8 = null,
    accept: ?[]const u8 = null,
    /// Value of the Authorization header.
    authorization: ?[]const u8 = null,
    /// Largest response body accepted.
    max_size: usize = 1 << 20,
    /// Whether https: URLs may be used (http: always may).
    allow_https: bool = false,
};

pub const Response = struct {
    status: u16,
    content_type: ?[]const u8 = null,
    body: []const u8,
};

/// A transport for `Request`s; the response is allocated in `a`.
pub const Fetcher = struct {
    ptr: *anyopaque,
    fetchFn: *const fn (ptr: *anyopaque, a: Allocator, req: Request) Error!Response,

    pub fn fetch(f: Fetcher, a: Allocator, req: Request) Error!Response {
        if (!allowedUrl(req.url, req.allow_https)) return error.UnsupportedUrl;
        return f.fetchFn(f.ptr, a, req);
    }
};

/// Whether `url` is an http: (or allowed https:) URL with a host.
pub fn allowedUrl(url: []const u8, allow_https: bool) bool {
    const uri = std.Uri.parse(url) catch return false;
    const ok_scheme = std.ascii.eqlIgnoreCase(uri.scheme, "http") or (allow_https and std.ascii.eqlIgnoreCase(uri.scheme, "https"));
    return ok_scheme and uri.host != null;
}

/// std.http.Client with limits. `gpa` must be thread-safe: each request
/// runs as a concurrent task so that it can be abandoned at `timeout`.
pub const Http = struct {
    gpa: Allocator,
    io: Io,
    timeout: Io.Duration = .fromSeconds(10),
    user_agent: []const u8 = "pdftools",

    pub fn fetcher(h: *Http) Fetcher {
        return .{ .ptr = h, .fetchFn = fetchErased };
    }

    fn fetchErased(ptr: *anyopaque, a: Allocator, req: Request) Error!Response {
        const h: *Http = @ptrCast(@alignCast(ptr));
        return h.fetch(a, req);
    }

    /// Run the request, giving up after `h.timeout`.
    pub fn fetch(h: *Http, a: Allocator, req: Request) Error!Response {
        const Race = union(enum) {
            done: Error!Response,
            timeout: Io.Cancelable!void,
        };
        var buf: [2]Race = undefined;
        var sel: Io.Select(Race) = .init(h.io, &buf);
        // `a` is only used by the request task while this one waits.
        sel.concurrent(.done, fetchUntimed, .{ h, a, req }) catch return h.fetchUntimed(a, req);
        sel.concurrent(.timeout, Io.sleep, .{ h.io, h.timeout, .awake }) catch {};
        const first = sel.await() catch |err| {
            sel.cancelDiscard();
            return err;
        };
        sel.cancelDiscard();
        return switch (first) {
            .done => |r| r,
            .timeout => error.Timeout,
        };
    }

    fn fetchUntimed(h: *Http, a: Allocator, req: Request) Error!Response {
        var client: std.http.Client = .{ .allocator = h.gpa, .io = h.io };
        defer client.deinit();
        var uri = std.Uri.parse(req.url) catch return error.UnsupportedUrl;
        var redirects: usize = 0;
        while (true) {
            if (!schemeAllowed(uri, req.allow_https)) return error.UnsupportedUrl;
            var r = client.request(if (req.method == .GET) .GET else .POST, uri, .{
                .redirect_behavior = .unhandled,
                .keep_alive = false,
                .headers = .{
                    .user_agent = .{ .override = h.user_agent },
                    .accept_encoding = .omit,
                    .content_type = if (req.content_type) |ct| .{ .override = ct } else .omit,
                    .authorization = if (req.authorization) |v| .{ .override = v } else .omit,
                },
                .extra_headers = if (req.accept) |acc| &.{.{ .name = "accept", .value = acc }} else &.{},
            }) catch |err| return mapError(err);
            defer r.deinit();
            if (req.body) |body| {
                r.transfer_encoding = .{ .content_length = body.len };
                var bw = r.sendBodyUnflushed(&.{}) catch |err| return mapError(err);
                bw.writer.writeAll(body) catch |err| return mapError(err);
                bw.end() catch |err| return mapError(err);
                r.connection.?.flush() catch |err| return mapError(err);
            } else {
                r.sendBodiless() catch |err| return mapError(err);
            }
            var resp = r.receiveHead(&.{}) catch |err| return mapError(err);
            const head = resp.head;
            if (head.status.class() == .redirect and head.status != .not_modified) {
                redirects += 1;
                if (req.method != .GET or redirects > 3) return error.BadRedirect;
                const location = head.location orelse return error.BadRedirect;
                const aux = try a.alloc(u8, location.len + req.url.len + 64);
                @memcpy(aux[0..location.len], location);
                var aux_slice: []u8 = aux;
                uri = uri.resolveInPlace(location.len, &aux_slice) catch return error.BadRedirect;
                if (!schemeAllowed(uri, req.allow_https)) return error.BadRedirect;
                continue;
            }
            if (head.content_encoding != .identity) return error.UnsupportedEncoding;
            if (head.content_length) |n| if (n > req.max_size) return error.ResponseTooLarge;
            const content_type = if (head.content_type) |ct| try a.dupe(u8, ct) else null;
            const status: u16 = @backingInt(head.status);
            var transfer: [4096]u8 = undefined;
            const reader = resp.reader(&transfer);
            const body = reader.allocRemaining(a, .limited(req.max_size + 1)) catch |err| return switch (err) {
                error.StreamTooLong => error.ResponseTooLarge,
                error.OutOfMemory => error.OutOfMemory,
                error.ReadFailed => if (resp.bodyErr()) |e| mapError(e) else error.NetworkError,
            };
            if (body.len > req.max_size) return error.ResponseTooLarge;
            return .{ .status = status, .content_type = content_type, .body = body };
        }
    }
};

fn schemeAllowed(uri: std.Uri, allow_https: bool) bool {
    return std.ascii.eqlIgnoreCase(uri.scheme, "http") or (allow_https and std.ascii.eqlIgnoreCase(uri.scheme, "https"));
}

fn mapError(err: anyerror) Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Canceled => error.Canceled,
        error.UnsupportedUriScheme, error.UriMissingHost, error.InvalidHostName => error.UnsupportedUrl,
        error.HttpContentEncodingUnsupported => error.UnsupportedEncoding,
        else => error.NetworkError,
    };
}

/// "Basic base64(user:password)", for `Request.authorization`.
pub fn basicAuth(a: Allocator, user: []const u8, password: []const u8) Allocator.Error![]const u8 {
    const plain = try std.mem.concat(a, u8, &.{ user, ":", password });
    const enc = std.base64.standard.Encoder;
    const out = try a.alloc(u8, "Basic ".len + enc.calcSize(plain.len));
    @memcpy(out[0.."Basic ".len], "Basic ");
    _ = enc.encode(out["Basic ".len..], plain);
    return out;
}

test allowedUrl {
    const t = std.testing;
    try t.expect(allowedUrl("http://ocsp.example.test/", false));
    try t.expect(allowedUrl("HTTP://crl.example.test/ca.crl", false));
    try t.expect(!allowedUrl("https://tsa.example.test/", false));
    try t.expect(allowedUrl("https://tsa.example.test/", true));
    try t.expect(!allowedUrl("ldap://ldap.example.test/cn=CA?certificateRevocationList", true));
    try t.expect(!allowedUrl("file:///etc/passwd", true));
    try t.expect(!allowedUrl("not a url", true));
}

test basicAuth {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // RFC 7617's example user and password, decoded again rather than
    // compared with their encoding, which secret scanners report.
    const v = try basicAuth(a, "Aladdin", "open sesame");
    try std.testing.expect(std.mem.startsWith(u8, v, "Basic "));
    const dec = std.base64.standard.Decoder;
    const plain = try a.alloc(u8, try dec.calcSizeForSlice(v["Basic ".len..]));
    try dec.decode(plain, v["Basic ".len..]);
    try std.testing.expectEqualStrings("Aladdin:open sesame", plain);
    try std.testing.expectEqual(std.base64.standard.Encoder.calcSize(plain.len), v.len - "Basic ".len);
}
