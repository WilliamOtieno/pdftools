//! CLI: `pdftools serve` — the web editor.
const std = @import("std");
const builtin = @import("builtin");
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
    \\  --password PW     password for the preloaded encrypted files; --password-env NAME
    \\                    and --password-file FILE take it from an environment variable or
    \\                    the first line of a file, out of the process list and history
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
    var password: common.Secret = .{ .name = "--password" };
    var trust: std.ArrayList([]const u8) = .empty;
    var a = common.Args.init(args);
    while (try a.nextFlag(ctx.arena)) |flag| {
        if (try password.take(ctx, &a, flag)) continue;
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
        const s = srv.store.open(std.fs.path.basename(path), data, password.value orelse "") catch |err| {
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

/// Opens `url` in the default browser. The opener is started and left to
/// run: the server does not wait for it (xdg-open may run the browser
/// itself until it is closed), and a thread reaps it when it exits.
/// Programs are run by absolute paths, never looked up in the current
/// directory, so a file planted where the server is started cannot run.
fn openBrowser(ctx: *Ctx, url: []const u8) void {
    if (builtin.os.tag == .windows) return openWindows(ctx, url);
    if (builtin.os.tag == .macos) return startOpener(ctx, &.{ "/usr/bin/open", url }) catch |err|
        ctx.warn("cannot open a browser: {s}", .{@errorName(err)});
    // Termux on Android has termux-open-url instead of xdg-open.
    if (linker_exec.linker_path) |linker| {
        // Started through Android's system linker: Termux's files can only
        // be run through it too, so run termux-open-url's shell script
        // that way, as termux-exec does.
        const default_prefix = "/data/data/com.termux/files/usr";
        const env_prefix = ctx.getenv("PREFIX") orelse default_prefix;
        const prefix = if (std.fs.path.isAbsolutePosix(env_prefix)) env_prefix else default_prefix;
        const sh = std.fmt.allocPrint(ctx.arena, "{s}/bin/sh", .{prefix}) catch return;
        const script = std.fmt.allocPrint(ctx.arena, "{s}/bin/termux-open-url", .{prefix}) catch return;
        return startOpener(ctx, &.{ std.mem.span(linker), sh, script, url }) catch |err|
            ctx.warn("cannot open a browser: {s}", .{@errorName(err)});
    }
    for ([_][]const u8{ "xdg-open", "termux-open-url" }) |name| {
        const program = findProgram(ctx, name) orelse continue;
        return startOpener(ctx, &.{ program, url }) catch |err|
            ctx.warn("cannot open a browser: {s}", .{@errorName(err)});
    }
    ctx.warn("cannot open a browser: neither xdg-open nor termux-open-url is installed", .{});
}

/// The first `name` in the absolute directories of PATH; relative ones
/// (".", "bin", and the empty entry, which means the current directory)
/// are skipped.
fn findProgram(ctx: *Ctx, name: []const u8) ?[]const u8 {
    var dirs = std.mem.tokenizeScalar(u8, ctx.getenv("PATH") orelse "/usr/local/bin:/usr/bin:/bin", ':');
    while (dirs.next()) |dir| {
        if (!std.fs.path.isAbsolutePosix(dir)) continue;
        const path = std.fs.path.join(ctx.arena, &.{ dir, name }) catch return null;
        const st = std.Io.Dir.cwd().statFile(ctx.io, path, .{}) catch continue;
        if (st.kind == .file and st.permissions.toMode() & 0o111 != 0) return path;
    }
    return null;
}

/// Starts `argv` (argv[0] an absolute path) with its standard streams on
/// the null device; a thread waits for it to exit.
fn startOpener(ctx: *Ctx, argv: []const []const u8) !void {
    std.debug.assert(std.fs.path.isAbsolute(argv[0]));
    if (builtin.os.tag == .linux) return startLinux(ctx, argv);
    const child = try std.process.spawn(ctx.io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    const reaper = std.Thread.spawn(.{ .stack_size = 64 * 1024 }, reapChild, .{ ctx.io, child }) catch return;
    reaper.detach();
}

fn reapChild(io: std.Io, child: std.process.Child) void {
    var c = child;
    _ = c.wait(io) catch {};
}

/// std.process.spawn starts the child with the fork system call and sets up
/// its streams with dup2. Android's seccomp filter allows neither to 64-bit
/// apps and kills Termux on x86_64 for them, so on Linux this uses clone and
/// dup3, as bionic does.
fn startLinux(ctx: *Ctx, argv: []const []const u8) !void {
    const linux = std.os.linux;
    const a = ctx.arena;
    // Everything the child needs is made first: it only makes system calls.
    const args = try a.allocSentinel(?[*:0]const u8, argv.len, null);
    for (argv, args) |arg, *p| p.* = (try a.dupeSentinel(u8, arg, 0)).ptr;
    const env = try ctx.environ.createPosixBlock(a, .{});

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
        const err = linux.errno(linux.execve(args[0].?, args.ptr, env.slice.ptr));
        const code: u16 = @backingInt(err);
        _ = linux.write(pipe[1], std.mem.asBytes(&code), @sizeOf(u16));
        linux.exit_group(127);
    }
    _ = linux.close(pipe[1]);
    if (linux.errno(pid) != .SUCCESS) return error.SystemResources;
    var code: u16 = 0;
    const got = linux.read(pipe[0], std.mem.asBytes(&code), @sizeOf(u16));
    if (got == @sizeOf(u16)) {
        reapPid(@intCast(pid));
        return switch (@as(linux.E, @fromBackingInt(@intCast(code)))) {
            .NOENT, .NOTDIR => error.FileNotFound,
            .ACCES, .PERM => error.AccessDenied,
            else => error.Unexpected,
        };
    }
    // Started: reaped when it exits, without waiting for it here.
    const reaper = std.Thread.spawn(.{ .stack_size = 64 * 1024 }, reapPid, .{@as(linux.pid_t, @intCast(pid))}) catch return;
    reaper.detach();
}

fn reapPid(pid: std.os.linux.pid_t) void {
    var status: i32 = 0;
    _ = std.os.linux.wait4(pid, &status, 0, null);
}

/// Windows: ShellExecuteW opens the URL with the default browser itself,
/// without cmd.exe (which would be looked up in the current directory
/// first, and would parse the URL as a command line).
fn openWindows(ctx: *Ctx, url: []const u8) void {
    const wide = std.unicode.wtf8ToWtf16LeAllocZ(ctx.arena, url) catch return;
    const opener = std.Thread.spawn(.{}, shellOpen, .{wide}) catch return shellOpen(wide);
    opener.detach();
}

fn shellOpen(url: [:0]const u16) void {
    const sw_shownormal = 1;
    const result = ShellExecuteW(null, std.unicode.utf8ToUtf16LeStringLiteral("open"), url.ptr, null, null, sw_shownormal);
    // Values above 32 mean success.
    const code = @intFromPtr(result);
    if (code <= 32) std.debug.print("pdftools: warning: cannot open a browser (ShellExecute error {d})\n", .{code});
}

extern "shell32" fn ShellExecuteW(
    hwnd: ?*anyopaque,
    operation: ?[*:0]const u16,
    file: [*:0]const u16,
    parameters: ?[*:0]const u16,
    directory: ?[*:0]const u16,
    show: c_int,
) callconv(.winapi) ?*anyopaque;

test findProgram {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const t = std.testing;
    var tc: common.TestCtx = undefined;
    tc.init();
    defer tc.deinit();
    const ctx = &tc.ctx;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try ctx.arena.dupe(u8, buf[0..try tmp.dir.realPath(t.io, &buf)]);
    const relative = try std.fs.path.join(ctx.arena, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "opener", .data = "#!/bin/sh\n", .flags = .{ .permissions = .fromMode(0o755) } });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "plain", .data = "", .flags = .{ .permissions = .fromMode(0o644) } });

    // Found in an absolute directory of PATH.
    try tc.environ.put("PATH", try std.mem.join(ctx.arena, ":", &.{ "/nonexistent", root }));
    try t.expectEqualStrings(try std.fs.path.join(ctx.arena, &.{ root, "opener" }), findProgram(ctx, "opener").?);
    // Not an executable file: skipped.
    try t.expect(findProgram(ctx, "plain") == null);
    // Relative directories, the empty entry among them, are never searched,
    // though the program is there.
    try tc.environ.put("PATH", try std.mem.join(ctx.arena, ":", &.{ "", ".", relative, "" }));
    try t.expect(findProgram(ctx, "opener") == null);
}

test "startOpener does not wait for the program" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const t = std.testing;
    var tc: common.TestCtx = undefined;
    tc.init();
    defer tc.deinit();
    const start = std.Io.Timestamp.now(t.io, .awake);
    // Like a browser that xdg-open runs in the foreground; a thread reaps it.
    try startOpener(&tc.ctx, &.{ "/bin/sleep", "3" });
    const elapsed = start.durationTo(std.Io.Timestamp.now(t.io, .awake));
    try t.expect(elapsed.toMilliseconds() < 2500);
    try t.expectError(error.FileNotFound, startOpener(&tc.ctx, &.{ "/nonexistent/opener", "http://127.0.0.1:1/" }));
}

test {
    _ = server;
}
