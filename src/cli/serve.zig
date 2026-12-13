//! CLI: `pdftools serve` — the web editor.
const std = @import("std");
const pdf = @import("pdf");
const common = @import("common.zig");
const server = @import("../server/server.zig");
const linker_exec = @import("../linker_exec.zig");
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
    \\  --trust FILE      also trust these root certificates (PEM or DER) when
    \\                    checking signatures (repeatable), as signatures --trust
    \\  --online-private  let online signature checks and time-stamping
    \\                    authorities use loopback, private and other non-public
    \\                    addresses, and other ports than the default ones
    \\                    (refused otherwise: the URLs come from the documents)
    \\  --max-upload MB   request body limit in megabytes (default 200)
    \\  --script-memory MB
    \\                    memory the form scripts of all open documents may
    \\                    take, with the states undo keeps for them (default
    \\                    256; 32 at most for one document's context): past
    \\                    it, the oldest states undo keeps are dropped, then
    \\                    the scripts of the documents used least recently are
    \\                    unloaded, and loaded again when needed
    \\  --quiet           do not log requests
    \\  --no-system-fonts draw characters of XFA forms that no font of the PDF
    \\                    has as boxes, not from the system's fonts
    \\  --dev-assets DIR  serve the UI from DIR (src/server/assets) instead of
    \\                    the embedded copy (for UI development)
    \\
;

pub fn run(ctx: *Ctx, args: []const []const u8) anyerror!void {
    var opts: server.Options = .{};
    var allow_hosts: std.ArrayList([]const u8) = .empty;
    var online_private = false;
    var open_browser = false;
    var password: []const u8 = "";
    var trust: std.ArrayList([]const u8) = .empty;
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
        } else if (eql(flag, "--trust")) {
            try trust.append(ctx.arena, try a.value(ctx, flag));
        } else if (eql(flag, "--max-upload")) {
            const mb = try a.number(ctx, flag);
            if (!(mb >= 1 and mb <= 1 << 20)) return ctx.fail("serve: --max-upload must be between 1 and 1048576 (MB)", .{});
            opts.max_body = @intFromFloat(mb * 1024 * 1024);
        } else if (eql(flag, "--script-memory")) {
            const mb = try a.number(ctx, flag);
            if (!(mb >= 1 and mb <= 1 << 20)) return ctx.fail("serve: --script-memory must be between 1 and 1048576 (MB)", .{});
            opts.scripts_total = @intFromFloat(mb * 1024 * 1024);
        } else if (eql(flag, "--dev-assets")) {
            opts.assets_dir = try a.value(ctx, flag);
        } else if (eql(flag, "--online-private")) {
            online_private = true;
        } else if (eql(flag, "--quiet") or eql(flag, "-q")) {
            opts.log_requests = false;
        } else if (eql(flag, "--no-system-fonts")) {
            ctx.no_system_fonts = true;
        } else if (eql(flag, "--help") or eql(flag, "-h")) {
            try ctx.stdout.writeAll(usage);
            return;
        } else {
            return ctx.fail("serve: unknown option '{s}'\n{s}", .{ flag, usage });
        }
    }

    opts.allow_hosts = allow_hosts.items;
    opts.system_fonts = ctx.systemFonts();
    var srv: server.Server = .init(ctx.gpa, ctx.io, opts);
    defer srv.deinit();
    srv.store.fragments_root = ctx.fragments;
    srv.store.online_private = online_private;
    if (trust.items.len > 0) {
        // Loaded now, with the system's, so that a bad file stops here.
        var failed: []const u8 = "";
        srv.store.roots = pdf.signature.Roots.load(ctx.gpa, ctx.io, true, trust.items, &failed) catch |err| switch (err) {
            error.TrustFileUnreadable => return ctx.fail("serve: cannot read the certificates in '{s}'", .{failed}),
            else => |e| return e,
        };
    }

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
        // Images its XFA form names by relative paths: under its directory.
        try s.images.setBase(ctx.gpa, ctx.io, std.fs.path.dirname(path) orelse ".");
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
        else => if (linker_exec.linker_path) |linker| termux: {
            // Started through Android's system linker: Termux's files can
            // only be run through it too, so run termux-open-url's shell
            // script that way, as termux-exec does.
            const prefix = ctx.getenv("PREFIX") orelse "/data/data/com.termux/files/usr";
            const sh = std.fmt.allocPrint(ctx.arena, "{s}/bin/sh", .{prefix}) catch return;
            const script = std.fmt.allocPrint(ctx.arena, "{s}/bin/termux-open-url", .{prefix}) catch return;
            break :termux &.{&.{ std.mem.span(linker), sh, script, url }};
        } else &.{ &.{ "xdg-open", url }, &.{ "termux-open-url", url } },
    };
    for (commands, 1..) |argv, n| {
        runCommand(ctx, argv) catch |err| {
            if (err == error.FileNotFound and n < commands.len) continue;
            ctx.warn("cannot open a browser: {s}", .{@errorName(err)});
            return;
        };
        return;
    }
}

/// Runs `argv` with its standard streams on the null device and waits for it.
fn runCommand(ctx: *Ctx, argv: []const []const u8) !void {
    if (@import("builtin").os.tag == .linux) return runLinux(ctx, argv);
    var child = try std.process.spawn(ctx.io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    _ = child.wait(ctx.io) catch {};
}

/// std.process.spawn starts the child with the fork system call and sets up
/// its streams with dup2. Android's seccomp filter allows neither to 64-bit
/// apps and kills Termux on x86_64 for them, so on Linux this uses clone and
/// dup3, as bionic does.
fn runLinux(ctx: *Ctx, argv: []const []const u8) !void {
    const linux = std.os.linux;
    const a = ctx.arena;
    // Everything the child needs is made first: it only makes system calls.
    const args = try a.allocSentinel(?[*:0]const u8, argv.len, null);
    for (argv, args) |arg, *p| p.* = (try a.dupeSentinel(u8, arg, 0)).ptr;
    const env = try ctx.environ.createPosixBlock(a, .{});
    // The program, or each place on PATH it may be.
    var paths: std.ArrayList([*:0]const u8) = .empty;
    if (std.mem.indexOfScalar(u8, argv[0], '/') != null) {
        try paths.append(a, args[0].?);
    } else {
        var dirs = std.mem.tokenizeScalar(u8, ctx.getenv("PATH") orelse "/usr/local/bin:/usr/bin:/bin", ':');
        while (dirs.next()) |dir| try paths.append(a, try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ dir, argv[0] }, 0));
    }

    const null_rc = linux.openat(linux.AT.FDCWD, "/dev/null", .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
    if (linux.errno(null_rc) != .SUCCESS) return error.NoDevice;
    const null_fd: linux.fd_t = @intCast(null_rc);
    defer _ = linux.close(null_fd);
    // The child reports why exec failed through this pipe; exec closes it.
    var pipe: [2]linux.fd_t = undefined;
    if (linux.errno(linux.pipe2(&pipe, .{ .CLOEXEC = true })) != .SUCCESS) return error.SystemResources;
    defer _ = linux.close(pipe[0]);

    const pid = linux.syscall2(.clone, @backingInt(linux.SIG.CHLD), 0);
    if (pid == 0) {
        for ([_]linux.fd_t{ 0, 1, 2 }) |fd| _ = linux.dup3(null_fd, fd, 0);
        var err: linux.E = .NOENT;
        for (paths.items) |path| {
            const e = linux.errno(linux.execve(path, args.ptr, env.slice.ptr));
            // A reason other than "not here" is the one worth reporting.
            if (e != .NOENT and e != .NOTDIR) err = e;
        }
        const code: u16 = @backingInt(err);
        _ = linux.write(pipe[1], std.mem.asBytes(&code), @sizeOf(u16));
        linux.exit_group(127);
    }
    _ = linux.close(pipe[1]);
    if (linux.errno(pid) != .SUCCESS) return error.SystemResources;
    var code: u16 = 0;
    const got = linux.read(pipe[0], std.mem.asBytes(&code), @sizeOf(u16));
    var status: i32 = 0;
    _ = linux.wait4(@intCast(pid), &status, 0, null);
    if (got != @sizeOf(u16)) return;
    return switch (@as(linux.E, @fromBackingInt(@intCast(code)))) {
        .NOENT, .NOTDIR => error.FileNotFound,
        .ACCES, .PERM => error.AccessDenied,
        else => error.Unexpected,
    };
}

test {
    _ = server;
}
