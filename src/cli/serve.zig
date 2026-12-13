//! CLI: `pdftools serve` — the web editor.
const std = @import("std");
const pdf = @import("pdf");
const common = @import("common.zig");
const server = @import("../server/server.zig");
const Ctx = common.Ctx;
const eql = common.eql;

pub const usage =
    \\usage: pdftools serve [--host 127.0.0.1] [--port 8080] [--open] [--fragments DIR] [file.pdf...]
    \\
    \\Start the web editor and preload the given files. It binds to
    \\localhost by default; every edit is done by pdftools itself, the
    \\browser only renders pages (PDF.js). The documentation is at /docs.
    \\There is no login: with --host 0.0.0.0, everyone who can reach the
    \\port can open, edit and download the documents.
    \\
    \\  --host ADDR       address to bind (default 127.0.0.1; 0.0.0.0 for all)
    \\  --allow-host NAME also accept requests for this host name (repeatable);
    \\                    localhost and IP addresses are always accepted
    \\  --port N, -p N    port (default 8080; 0 picks a free port)
    \\  --open            open the editor in the default browser
    \\  --password PW     password for the preloaded encrypted files
    \\  --fragments DIR   read the template fragments of XFA forms (usehref="lib.xdp#...")
    \\                    under DIR; by default a preloaded file reads them under its own
    \\                    directory, and an uploaded one only from fragment files
    \\                    uploaded for it (the Form tab lists the missing ones)
    \\  --max-upload MB   request body limit in megabytes (default 200)
    \\  --quiet           do not log requests
    \\  --dev-assets DIR  serve the UI from DIR (src/server/assets) instead of
    \\                    the embedded copy (for UI development)
    \\
;

pub fn run(ctx: *Ctx, args: []const []const u8) anyerror!void {
    var opts: server.Options = .{};
    var allow_hosts: std.ArrayList([]const u8) = .empty;
    var open_browser = false;
    var password: []const u8 = "";
    var a = common.Args.init(args);
    while (try a.nextFlag(ctx.arena)) |flag| {
        if (eql(flag, "--host")) {
            opts.host = try a.value(ctx, flag);
        } else if (eql(flag, "--allow-host")) {
            const name = try a.value(ctx, flag);
            if (name.len == 0 or std.mem.indexOfAny(u8, name, ":/[] ") != null)
                return ctx.fail("serve: --allow-host takes a host name without a port, such as 'mybox.local'", .{});
            try allow_hosts.append(ctx.arena, name);
        } else if (eql(flag, "--port") or eql(flag, "-p")) {
            const v = try a.value(ctx, flag);
            opts.port = std.fmt.parseInt(u16, v, 10) catch return ctx.fail("serve: invalid port '{s}'", .{v});
        } else if (eql(flag, "--open")) {
            open_browser = true;
        } else if (eql(flag, "--password")) {
            password = try a.value(ctx, flag);
        } else if (eql(flag, "--fragments")) {
            try ctx.setFragments(try a.value(ctx, flag));
        } else if (eql(flag, "--max-upload")) {
            const mb = try a.number(ctx, flag);
            if (!(mb >= 1 and mb <= 1 << 20)) return ctx.fail("serve: --max-upload must be between 1 and 1048576 (MB)", .{});
            opts.max_body = @intFromFloat(mb * 1024 * 1024);
        } else if (eql(flag, "--dev-assets")) {
            opts.assets_dir = try a.value(ctx, flag);
        } else if (eql(flag, "--quiet") or eql(flag, "-q")) {
            opts.log_requests = false;
        } else if (eql(flag, "--help") or eql(flag, "-h")) {
            try ctx.stdout.writeAll(usage);
            return;
        } else {
            return ctx.fail("serve: unknown option '{s}'\n{s}", .{ flag, usage });
        }
    }

    opts.allow_hosts = allow_hosts.items;
    var srv: server.Server = .init(ctx.gpa, ctx.io, opts);
    defer srv.deinit();
    srv.store.fragments_root = ctx.fragments;

    for (a.positional.items) |path| {
        const data = std.Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.gpa, .limited(opts.max_body)) catch |err| {
            ctx.warn("cannot read '{s}': {s}", .{ path, @errorName(err) });
            continue;
        };
        const s = srv.store.open(std.fs.path.basename(path), data, password) catch |err| {
            ctx.warn("cannot open '{s}': {s}", .{ path, @errorName(err) });
            continue;
        };
        defer srv.store.release(s);
        // Its XFA form reads fragments under its directory, or --fragments.
        const place = common.fragmentPlace(ctx.io, ctx.arena, ctx.environ, ctx.fragments, path);
        try s.fragments.setPlace(ctx.gpa, ctx.io, place.root, place.base orelse "");
        try ctx.stderr.print("loaded {s} (id {s})\n", .{ path, s.idSlice() });
    }

    srv.listen() catch |err| {
        return ctx.fail("serve: cannot listen on {s}:{d}: {s}", .{ opts.host, opts.port, @errorName(err) });
    };
    var url_buf: [128]u8 = undefined;
    const url = srv.url(&url_buf);
    try ctx.stdout.print("pdftools editor running at {s}\n(press Ctrl+C to stop)\n", .{url});
    try ctx.stdout.flush();
    try ctx.stderr.flush();

    if (open_browser) openBrowser(ctx, url);
    try srv.run();
}

fn openBrowser(ctx: *Ctx, url: []const u8) void {
    const builtin = @import("builtin");
    // Each command is tried in turn while the previous one is not installed.
    const commands: []const []const []const u8 = switch (builtin.os.tag) {
        .macos => &.{&.{ "open", url }},
        // `start` is a cmd built-in whose first quoted argument is the window
        // title; the empty argument is passed on as "".
        .windows => &.{&.{ "cmd", "/c", "start", "", url }},
        // Termux on Android has termux-open-url instead of xdg-open.
        else => &.{ &.{ "xdg-open", url }, &.{ "termux-open-url", url } },
    };
    for (commands, 1..) |argv, n| {
        var child = std.process.spawn(ctx.io, .{
            .argv = argv,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        }) catch |err| {
            if (err == error.FileNotFound and n < commands.len) continue;
            ctx.warn("cannot open a browser: {s}", .{@errorName(err)});
            return;
        };
        _ = child.wait(ctx.io) catch {};
        return;
    }
}

test {
    _ = server;
}
