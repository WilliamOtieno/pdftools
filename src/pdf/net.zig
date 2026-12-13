//! HTTP for the signature code: OCSP requests, CRL and certificate
//! downloads and RFC 3161 time stamps. Nothing here runs unless a caller
//! asks for the network (`signatures --online`, `sign --tsa`).
//!
//! Requests go through `Fetcher`, an interface, so that callers (and
//! tests) can supply their own transport; `Http` is the std.http.Client
//! one, with a time limit on the whole exchange, a size limit on the
//! response, and redirects followed only to http: (or, where allowed,
//! https:) URLs and only for GET requests, without credentials.
//!
//! URLs come from documents and certificates, that is from anyone, so
//! unless the request allows private addresses (`--online-private`) only
//! public hosts are contacted, on the scheme's default port: a host that
//! is, or resolves to, a loopback, private, link-local, shared (CGNAT),
//! unique-local, unspecified, multicast, broadcast or reserved address is
//! refused, as are IPv4 addresses written as one number or in octal or
//! hexadecimal. The connection goes to the address that was checked, and
//! every redirect is checked again.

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
    /// The host is not a public address, or the URL names a port other
    /// than its scheme's (see `Request.allow_private`).
    RefusedAddress,
    /// The request cannot run with a time limit here.
    ConcurrencyUnavailable,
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
    /// Whether hosts that are not public, and ports other than the
    /// scheme's, may be contacted.
    allow_private: bool = false,
    /// Redirects to follow.
    max_redirects: u8 = 3,
    /// A shorter time limit than the transport's.
    timeout: ?Io.Duration = null,
};

pub const Response = struct {
    status: u16,
    content_type: ?[]const u8 = null,
    body: []const u8,
    /// Redirects followed to get it.
    redirects: u8 = 0,
};

/// A transport for `Request`s; the response is allocated in `a`.
pub const Fetcher = struct {
    ptr: *anyopaque,
    fetchFn: *const fn (ptr: *anyopaque, a: Allocator, req: Request) Error!Response,

    pub fn fetch(f: Fetcher, a: Allocator, req: Request) Error!Response {
        if (!allowedUrl(req.url, req.allow_https)) return error.UnsupportedUrl;
        const uri = std.Uri.parse(req.url) catch return error.UnsupportedUrl;
        if (!req.allow_private) try checkTarget(uri);
        return f.fetchFn(f.ptr, a, req);
    }
};

/// Whether `url` is an http: (or allowed https:) URL with a host.
pub fn allowedUrl(url: []const u8, allow_https: bool) bool {
    const uri = std.Uri.parse(url) catch return false;
    const ok_scheme = std.ascii.eqlIgnoreCase(uri.scheme, "http") or (allow_https and std.ascii.eqlIgnoreCase(uri.scheme, "https"));
    return ok_scheme and uri.host != null;
}

/// The host of `url`, for messages ("?" when there is none).
pub fn hostOf(url: []const u8) []const u8 {
    const uri = std.Uri.parse(url) catch return "?";
    const host = uri.host orelse return "?";
    return switch (host) {
        inline else => |h| h,
    };
}

fn defaultPort(uri: std.Uri) u16 {
    return if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) 443 else 80;
}

/// What can be refused before any lookup: a port other than the
/// scheme's, an address literal that is not public, and IPv4 addresses
/// in other forms than four decimal numbers (2130706433, 0x7f.1, 0177.0.0.1),
/// which resolvers read differently.
fn checkTarget(uri: std.Uri) Error!void {
    if (uri.port) |p| if (p != defaultPort(uri)) return error.RefusedAddress;
    var buf: [HostName.max_len]u8 = undefined;
    const component = uri.host orelse return error.UnsupportedUrl;
    var host = component.toRaw(&buf) catch return error.UnsupportedUrl;
    if (host.len > 0 and host[0] == '[') {
        // An IPv6 literal.
        if (host[host.len - 1] != ']') return error.UnsupportedUrl;
        const addr = Io.net.IpAddress.parseIp6(host[1 .. host.len - 1], 0) catch return error.RefusedAddress;
        if (!publicAddress(addr)) return error.RefusedAddress;
        return;
    }
    if (host.len > 0 and host[host.len - 1] == '.') host = host[0 .. host.len - 1];
    const last = host[if (std.mem.lastIndexOfScalar(u8, host, '.')) |i| i + 1 else 0..];
    // No top-level domain starts with a digit: such a host is an address.
    if (last.len == 0 or !std.ascii.isDigit(last[0])) return;
    if (!dottedQuad(host)) return error.RefusedAddress;
    const addr = Io.net.IpAddress.parseIp4(host, 0) catch return error.RefusedAddress;
    if (!publicAddress(addr)) return error.RefusedAddress;
}

/// Four decimal numbers 0-255 without leading zeros.
fn dottedQuad(host: []const u8) bool {
    var it = std.mem.splitScalar(u8, host, '.');
    var n: usize = 0;
    while (it.next()) |part| : (n += 1) {
        if (part.len == 0 or part.len > 3 or (part.len > 1 and part[0] == '0')) return false;
        for (part) |ch| if (!std.ascii.isDigit(ch)) return false;
        if ((std.fmt.parseInt(u16, part, 10) catch return false) > 255) return false;
    }
    return n == 4;
}

/// Whether `addr` is a public unicast address: not loopback, private,
/// link-local, shared (CGNAT, 100.64/10), unique-local, unspecified,
/// multicast, broadcast, documentation or otherwise reserved, also when
/// an IPv6 address embeds such an IPv4 one (mapped, compatible, NAT64,
/// 6to4).
pub fn publicAddress(addr: Io.net.IpAddress) bool {
    return switch (addr) {
        .ip4 => |v4| publicIp4(v4.bytes),
        .ip6 => |v6| publicIp6(v6.bytes),
    };
}

fn publicIp4(b: [4]u8) bool {
    return !(b[0] == 0 or // "this network"
        b[0] == 10 or
        (b[0] == 100 and b[1] & 0xC0 == 64) or // shared address space
        b[0] == 127 or
        (b[0] == 169 and b[1] == 254) or
        (b[0] == 172 and b[1] & 0xF0 == 16) or
        (b[0] == 192 and b[1] == 0 and (b[2] == 0 or b[2] == 2)) or // IETF, TEST-NET-1
        (b[0] == 192 and b[1] == 88 and b[2] == 99) or // 6to4 relays
        (b[0] == 192 and b[1] == 168) or
        (b[0] == 198 and b[1] & 0xFE == 18) or // benchmarking
        (b[0] == 198 and b[1] == 51 and b[2] == 100) or
        (b[0] == 203 and b[1] == 0 and b[2] == 113) or
        b[0] >= 224); // multicast, reserved, broadcast
}

fn publicIp6(b: [16]u8) bool {
    const zero: [16]u8 = @splat(0);
    if (std.mem.eql(u8, b[0..10], zero[0..10])) {
        // ::/96 (unspecified, loopback, IPv4-compatible) and
        // ::ffff:0:0/96 (IPv4-mapped): judged by the IPv4 address.
        if (b[10] == 0 and b[11] == 0) return !std.mem.eql(u8, b[12..16], zero[0..4]) and !(b[12] == 0 and b[13] == 0 and b[14] == 0) and publicIp4(b[12..16].*);
        if (b[10] == 0xFF and b[11] == 0xFF) return publicIp4(b[12..16].*);
        return false;
    }
    // 64:ff9b::/96 and 64:ff9b:1::/48 (NAT64): the IPv4 address.
    if (b[0] == 0x00 and b[1] == 0x64 and b[2] == 0xFF and b[3] == 0x9B) return publicIp4(b[12..16].*);
    // 2002::/16 (6to4): the IPv4 address after the prefix.
    if (b[0] == 0x20 and b[1] == 0x02) return publicIp4(b[2..6].*);
    if (b[0] == 0x20 and b[1] == 0x01 and b[2] == 0x00 and b[3] == 0x00) return false; // Teredo
    if (b[0] == 0x20 and b[1] == 0x01 and b[2] == 0x0D and b[3] == 0xB8) return false; // documentation
    if (b[0] == 0x01 and b[1] == 0x00 and std.mem.eql(u8, b[2..8], zero[0..6])) return false; // discard
    if (b[0] & 0xFE == 0xFC) return false; // unique local
    if (b[0] == 0xFE and b[1] & 0xC0 == 0x80) return false; // link-local
    if (b[0] == 0xFE and b[1] & 0xC0 == 0xC0) return false; // site-local
    if (b[0] == 0xFF) return false; // multicast
    return b[0] & 0xE0 == 0x20; // global unicast, 2000::/3
}

const HostName = Io.net.HostName;

/// std.http.Client with limits. `gpa` must be thread-safe: each request
/// runs as a concurrent task so that it can be abandoned at `timeout`.
pub const Http = struct {
    gpa: Allocator,
    io: Io,
    timeout: Io.Duration = .fromSeconds(10),
    user_agent: []const u8 = "pdftools",
    /// For tests: connect to this address, whatever the host, as if the
    /// host resolved to a public address there.
    test_route: ?Io.net.IpAddress = null,

    pub fn fetcher(h: *Http) Fetcher {
        return .{ .ptr = h, .fetchFn = fetchErased };
    }

    fn fetchErased(ptr: *anyopaque, a: Allocator, req: Request) Error!Response {
        const h: *Http = @ptrCast(@alignCast(ptr));
        return h.fetch(a, req);
    }

    /// Run the request, giving up after `h.timeout` (or the request's
    /// shorter one). Without concurrent tasks there is no time limit, and
    /// no request.
    pub fn fetch(h: *Http, a: Allocator, req: Request) Error!Response {
        const Race = union(enum) {
            done: Error!Response,
            timeout: Io.Cancelable!void,
        };
        var limit = h.timeout;
        if (req.timeout) |rt| if (rt.toNanoseconds() < limit.toNanoseconds()) {
            limit = rt;
        };
        var buf: [2]Race = undefined;
        var sel: Io.Select(Race) = .init(h.io, &buf);
        // The timer first: the request must not start without one.
        sel.concurrent(.timeout, Io.sleep, .{ h.io, limit, .awake }) catch return error.ConcurrencyUnavailable;
        // `a` is only used by the request task while this one waits.
        sel.concurrent(.done, fetchUntimed, .{ h, a, req }) catch {
            sel.cancelDiscard();
            return error.ConcurrencyUnavailable;
        };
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
        var redirects: u8 = 0;
        // Credentials go to the URL they were given for, never to where
        // it redirects.
        var authorization = req.authorization;
        while (true) {
            if (!schemeAllowed(uri, req.allow_https)) return error.UnsupportedUrl;
            const conn = try h.connect(&client, uri, req.allow_private);
            var r = client.request(if (req.method == .GET) .GET else .POST, uri, .{
                .redirect_behavior = .unhandled,
                .keep_alive = false,
                .connection = conn,
                .headers = .{
                    .user_agent = .{ .override = h.user_agent },
                    .accept_encoding = .omit,
                    .content_type = if (req.content_type) |ct| .{ .override = ct } else .omit,
                    .authorization = if (authorization) |v| .{ .override = v } else .omit,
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
                if (req.method != .GET or redirects >= req.max_redirects) return error.BadRedirect;
                redirects += 1;
                authorization = null;
                const location = head.location orelse return error.BadRedirect;
                const aux = try a.alloc(u8, location.len + req.url.len + 64);
                @memcpy(aux[0..location.len], location);
                var aux_slice: []u8 = aux;
                uri = uri.resolveInPlace(location.len, &aux_slice) catch return error.BadRedirect;
                if (!schemeAllowed(uri, req.allow_https)) return error.BadRedirect;
                if (!req.allow_private) try checkTarget(uri);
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
            return .{ .status = status, .content_type = content_type, .body = body, .redirects = redirects };
        }
    }

    /// A connection to `uri`'s host, made to an address that was looked
    /// up and checked here: a second lookup by the client could give
    /// another one.
    fn connect(h: *Http, client: *std.http.Client, uri: std.Uri, allow_private: bool) Error!*std.http.Client.Connection {
        if (!allow_private) try checkTarget(uri);
        const protocol: std.http.Client.Protocol = if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) .tls else .plain;
        var port = uri.port orelse defaultPort(uri);
        var name_buf: [HostName.max_len]u8 = undefined;
        const host = HostName.fromUri(uri, &name_buf) catch return error.UnsupportedUrl;
        var ip_buf: [64]u8 = undefined;
        if (h.test_route) |route| {
            port = route.getPort();
            return client.connectTcpOptions(.{ .host = .{ .bytes = addressText(route, &ip_buf) }, .port = port, .protocol = protocol, .proxied_host = host, .proxied_port = port }) catch |err| mapError(err);
        }
        var results: [32]HostName.LookupResult = undefined;
        var queue: Io.Queue(HostName.LookupResult) = .init(&results);
        host.lookup(client.io, &queue, .{ .port = port }) catch |err| return switch (err) {
            error.Canceled => error.Canceled,
            else => error.NetworkError,
        };
        var chosen: ?Io.net.IpAddress = null;
        while (queue.getOne(client.io)) |res| switch (res) {
            .address => |addr| {
                // One address that is not public is enough to refuse: the
                // name is not a public host's.
                if (!allow_private and !publicAddress(addr)) return error.RefusedAddress;
                if (chosen == null) chosen = addr;
            },
            .canonical_name => {},
        } else |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.Closed => {},
        }
        const addr = chosen orelse return error.NetworkError;
        const ip = addressText(addr, &ip_buf);
        return client.connectTcpOptions(.{
            .host = .{ .bytes = ip },
            .port = port,
            .protocol = protocol,
            // The name, for TLS and the Host header.
            .proxied_host = host,
            .proxied_port = port,
        }) catch |err| mapError(err);
    }
};

/// `addr` without its port, as the resolver parses it back.
fn addressText(addr: Io.net.IpAddress, buf: *[64]u8) []const u8 {
    return switch (addr) {
        .ip4 => |v| std.fmt.bufPrint(buf, "{d}.{d}.{d}.{d}", .{ v.bytes[0], v.bytes[1], v.bytes[2], v.bytes[3] }) catch unreachable,
        .ip6 => |v| blk: {
            var w: Io.Writer = .fixed(buf);
            for (0..8) |i| {
                if (i > 0) w.writeByte(':') catch unreachable;
                w.print("{x}", .{@as(u16, v.bytes[2 * i]) << 8 | v.bytes[2 * i + 1]}) catch unreachable;
            }
            break :blk w.buffered();
        },
    };
}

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

test checkTarget {
    const t = std.testing;
    const refused = [_][]const u8{
        "http://127.0.0.1/",             "http://10.1.2.3/crl",            "http://192.168.1.1/",
        "http://172.16.0.1/",            "http://172.31.255.255/",         "http://169.254.169.254/latest/meta-data/",
        "http://100.64.0.1/",            "http://0.0.0.0/",                "http://255.255.255.255/",
        "http://224.0.0.1/",             "http://2130706433/",             "http://0x7f.0.0.1/",
        "http://0177.0.0.1/",            "http://127.1/",                  "http://017700000001/",
        "http://[::1]/",                 "http://[::]/",                   "http://[::ffff:127.0.0.1]/",
        "http://[::ffff:a9fe:a9fe]/",    "http://[::127.0.0.1]/",          "http://[fd00::1]/",
        "http://[fe80::1]/",             "http://[ff02::1]/",              "http://[64:ff9b::a00:1]/",
        "http://[2002:7f00:1::]/",       "http://ocsp.example.test:8080/", "https://tsa.example.test:8443/",
        "http://ocsp.example.test:443/", "http://1.2.3.4.5/",              "http://192.0.2.1./",
    };
    for (refused) |url| {
        errdefer std.debug.print("{s}\n", .{url});
        try t.expectError(error.RefusedAddress, checkTarget(try std.Uri.parse(url)));
    }
    const allowed = [_][]const u8{
        "http://ocsp.example.test/", "http://crl.example.test:80/ca.crl", "https://tsa.example.test:443/",
        "http://93.184.215.14/x",    "http://[2606:4700::1111]/",         "http://8.8.8.8./",
        "http://1password.example/", "http://x.2fa.example/",
    };
    for (allowed) |url| {
        errdefer std.debug.print("{s}\n", .{url});
        try checkTarget(try std.Uri.parse(url));
    }
}

test addressText {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("93.184.215.14", addressText(try Io.net.IpAddress.parse("93.184.215.14", 0), &buf));
    const v6 = try Io.net.IpAddress.parse("2606:4700::1111", 0);
    const text = addressText(v6, &buf);
    try std.testing.expectEqualStrings("2606:4700:0:0:0:0:0:1111", text);
    try std.testing.expect((try Io.net.IpAddress.parse(text, 0)).eql(&v6));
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
