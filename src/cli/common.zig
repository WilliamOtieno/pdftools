//! Shared plumbing for CLI commands: I/O helpers, argument helpers, errors.

const std = @import("std");
const builtin = @import("builtin");
const pdf = @import("pdf");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Ctx = struct {
    gpa: Allocator,
    /// Freed when the process exits.
    arena: Allocator,
    io: Io,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
    environ: *std.process.Environ.Map,
    /// Program name used in messages.
    prog: []const u8 = "pdftools",
    /// --no-system-fonts: XFA text draws no character from the system's
    /// fonts (also PDFTOOLS_NO_SYSTEM_FONTS=1).
    no_system_fonts: bool = false,
    /// Made by systemFonts; freed when main returns.
    system_fonts: ?*pdf.sysfonts.Cache = null,

    /// The system's fonts, which XFA text may draw characters no other
    /// font has from (their folders indexed once for the process); none
    /// with --no-system-fonts or PDFTOOLS_NO_SYSTEM_FONTS.
    pub fn systemFonts(ctx: *Ctx) ?*pdf.sysfonts.Cache {
        if (ctx.system_fonts) |c| return c;
        if (ctx.no_system_fonts) return null;
        if (ctx.getenv("PDFTOOLS_NO_SYSTEM_FONTS")) |v| if (v.len > 0 and !std.mem.eql(u8, v, "0")) return null;
        const dirs = pdf.sysfonts.defaultDirs(ctx.arena, ctx.io, ctx.environ) catch return null;
        if (dirs.len == 0) return null;
        const c = ctx.arena.create(pdf.sysfonts.Cache) catch return null;
        c.* = .init(ctx.gpa, ctx.io, dirs);
        ctx.system_fonts = c;
        return c;
    }

    /// Read a whole file, or stdin when `path` is "-".
    pub fn readInput(ctx: *Ctx, path: []const u8) ![]u8 {
        if (std.mem.eql(u8, path, "-")) {
            var buf: [64 * 1024]u8 = undefined;
            var r = Io.File.stdin().reader(ctx.io, &buf);
            return r.interface.allocRemaining(ctx.arena, .unlimited) catch |err| switch (err) {
                error.ReadFailed => return r.err orelse error.ReadFailed,
                else => |e| return e,
            };
        }
        return Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.arena, .unlimited) catch |err| {
            return ctx.fail("cannot read '{s}': {s}", .{ path, @errorName(err) });
        };
    }

    /// Write bytes to a file, or stdout when `path` is "-".
    pub fn writeOutput(ctx: *Ctx, path: []const u8, bytes: []const u8) !void {
        if (std.mem.eql(u8, path, "-")) {
            try ctx.stdout.writeAll(bytes);
            try ctx.stdout.flush();
            return;
        }
        Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = path, .data = bytes }) catch |err| {
            return ctx.fail("cannot write '{s}': {s}", .{ path, @errorName(err) });
        };
    }

    /// Write a file named by the input document (an attachment): an
    /// existing file is replaced, but a symlink planted at `path` is
    /// replaced too rather than written through.
    pub fn writeExtracted(ctx: *Ctx, path: []const u8, bytes: []const u8) !void {
        const cwd = Io.Dir.cwd();
        const opts: Io.Dir.WriteFileOptions = .{ .sub_path = path, .data = bytes, .flags = .{ .exclusive = true } };
        cwd.writeFile(ctx.io, opts) catch |err| switch (err) {
            error.PathAlreadyExists => {
                cwd.deleteFile(ctx.io, path) catch |e| return ctx.fail("cannot replace '{s}': {s}", .{ path, @errorName(e) });
                cwd.writeFile(ctx.io, opts) catch |e| return ctx.fail("cannot write '{s}': {s}", .{ path, @errorName(e) });
            },
            else => return ctx.fail("cannot write '{s}': {s}", .{ path, @errorName(err) }),
        };
    }

    pub fn openPdf(ctx: *Ctx, path: []const u8, password: ?[]const u8) !*pdf.Document {
        const bytes = try ctx.readInput(path);
        return ctx.openPdfBytes(bytes, path, password);
    }

    pub fn openPdfBytes(ctx: *Ctx, bytes: []const u8, label: []const u8, password: ?[]const u8) !*pdf.Document {
        return pdf.Document.open(ctx.gpa, bytes, .{ .password = password orelse "", .borrow = true }) catch |err| switch (err) {
            error.IncorrectPassword => ctx.fail("'{s}' is encrypted: wrong or missing password (use input_pw / --password)", .{label}),
            error.UnsupportedEncryption => ctx.fail("'{s}' uses an unsupported encryption method", .{label}),
            error.NotAPdf => ctx.fail("'{s}' is not a PDF file", .{label}),
            else => ctx.fail("cannot open '{s}': {s}", .{ label, @errorName(err) }),
        };
    }

    pub fn savePdf(ctx: *Ctx, doc: *pdf.Document, path: []const u8, opts: pdf.SaveOptions) !void {
        const bytes = pdf.writer.saveToBytes(doc, ctx.gpa, opts) catch |err| {
            return ctx.fail("cannot serialize PDF: {s}", .{@errorName(err)});
        };
        defer ctx.gpa.free(bytes);
        try ctx.writeOutput(path, bytes);
    }

    /// Print "prog: error: ..." and return error.CommandFailed.
    pub fn fail(ctx: *Ctx, comptime fmt: []const u8, args: anytype) error{CommandFailed} {
        ctx.stderr.print("{s}: error: ", .{ctx.prog}) catch {};
        ctx.stderr.print(fmt ++ "\n", args) catch {};
        ctx.stderr.flush() catch {};
        return error.CommandFailed;
    }

    pub fn warn(ctx: *Ctx, comptime fmt: []const u8, args: anytype) void {
        ctx.stderr.print("{s}: warning: ", .{ctx.prog}) catch {};
        ctx.stderr.print(fmt ++ "\n", args) catch {};
        ctx.stderr.flush() catch {};
    }

    pub fn getenv(ctx: *Ctx, name: []const u8) ?[]const u8 {
        return ctx.environ.get(name);
    }
};

/// Simple flag parser over an argument slice. Supports `--flag value`,
/// `--flag=value`, short flags, and positional arguments.
pub const Args = struct {
    items: []const []const u8,
    index: usize = 0,
    positional: std.ArrayList([]const u8) = .empty,
    /// Value attached via `--flag=value` for the current flag.
    inline_value: ?[]const u8 = null,

    pub fn init(items: []const []const u8) Args {
        return .{ .items = items };
    }

    /// Next flag name (e.g. "--output" or "-o"), or null when done.
    /// Positional arguments are collected into `positional`.
    pub fn nextFlag(a: *Args, alloc: Allocator) !?[]const u8 {
        a.inline_value = null;
        while (a.index < a.items.len) {
            const arg = a.items[a.index];
            a.index += 1;
            if (std.mem.eql(u8, arg, "--")) {
                while (a.index < a.items.len) : (a.index += 1) try a.positional.append(alloc, a.items[a.index]);
                return null;
            }
            if (arg.len > 1 and arg[0] == '-' and !isNumberLike(arg)) {
                if (std.mem.startsWith(u8, arg, "--")) {
                    if (std.mem.indexOfScalar(u8, arg, '=')) |eq| {
                        a.inline_value = arg[eq + 1 ..];
                        return arg[0..eq];
                    }
                }
                return arg;
            }
            try a.positional.append(alloc, arg);
        }
        return null;
    }

    /// Value for the flag just returned by `nextFlag`.
    pub fn value(a: *Args, ctx: *Ctx, flag: []const u8) ![]const u8 {
        if (a.inline_value) |v| return v;
        if (a.index >= a.items.len) return ctx.fail("missing value for {s}", .{flag});
        const v = a.items[a.index];
        a.index += 1;
        return v;
    }

    pub fn number(a: *Args, ctx: *Ctx, flag: []const u8) !f64 {
        const v = try a.value(ctx, flag);
        return std.fmt.parseFloat(f64, v) catch ctx.fail("{s}: '{s}' is not a number", .{ flag, v });
    }
};

fn isNumberLike(s: []const u8) bool {
    if (s.len < 2) return false;
    return std.ascii.isDigit(s[1]) or s[1] == '.';
}

pub fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// Parse a length with an optional unit (pt, in, cm, mm); default points.
pub fn parseLength(text: []const u8) ?f64 {
    const units = [_]struct { []const u8, f64 }{
        .{ "pt", 1 }, .{ "bp", 1 }, .{ "in", 72 }, .{ "cm", 72.0 / 2.54 }, .{ "mm", 72.0 / 25.4 }, .{ "px", 0.75 },
    };
    const t = std.mem.trim(u8, text, " \t");
    for (units) |u| {
        if (std.mem.endsWith(u8, t, u[0])) {
            const n = std.fmt.parseFloat(f64, std.mem.trim(u8, t[0 .. t.len - u[0].len], " ")) catch return null;
            return n * u[1];
        }
    }
    return std.fmt.parseFloat(f64, t) catch null;
}

test "parseLength" {
    try std.testing.expectApproxEqAbs(@as(f64, 72), parseLength("1in").?, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 28.3464566929), parseLength("1cm").?, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, -14.1732283), parseLength("-0.5cm").?, 1e-6);
    try std.testing.expectEqual(@as(f64, 12), parseLength("12").?);
}

pub const RunFn = *const fn (ctx: *Ctx, args: []const []const u8) anyerror!void;

pub const Command = struct {
    name: []const u8,
    aliases: []const []const u8 = &.{},
    summary: []const u8,
    usage: []const u8,
    run: RunFn,
};

// Passwords

/// The longest password read from a file or a terminal.
pub const max_password_len = 1024;

/// The first line of `path` (without its line ending) as a password.
pub fn passwordFromFile(ctx: *Ctx, path: []const u8) ![]const u8 {
    const text = Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.arena, .limited(64 * 1024)) catch |err| {
        return ctx.fail("cannot read the password file '{s}': {s}", .{ path, @errorName(err) });
    };
    const line = text[0 .. std.mem.indexOfAny(u8, text, "\r\n") orelse text.len];
    if (line.len > max_password_len) return ctx.fail("the password in '{s}' is longer than {d} bytes", .{ path, max_password_len });
    return line;
}

/// The value of environment variable `name` as a password.
pub fn passwordFromEnv(ctx: *Ctx, name: []const u8) ![]const u8 {
    const v = ctx.getenv(name) orelse return ctx.fail("environment variable '{s}' is not set", .{name});
    if (v.len > max_password_len) return ctx.fail("the password in '{s}' is longer than {d} bytes", .{ name, max_password_len });
    return v;
}

/// Ask for a password on the terminal (stderr), reading it from stdin
/// with echo off. Null when stdin is not a terminal.
pub fn promptPassword(ctx: *Ctx, prompt: []const u8) !?[]const u8 {
    const stdin = Io.File.stdin();
    if (!(stdin.isTty(ctx.io) catch false)) return null;
    try ctx.stderr.writeAll(prompt);
    try ctx.stderr.flush();
    const saved = echoOff(stdin.handle);
    defer if (saved) |s| echoRestore(stdin.handle, s);
    var buf: [max_password_len + 2]u8 = undefined;
    defer std.crypto.secureZero(u8, &buf);
    var r = stdin.readerStreaming(ctx.io, &buf);
    const line = r.interface.takeDelimiter('\n') catch |err| {
        ctx.stderr.writeAll("\n") catch {};
        return switch (err) {
            error.StreamTooLong => ctx.fail("the password is longer than {d} bytes", .{max_password_len}),
            else => ctx.fail("cannot read the password", .{}),
        };
    };
    ctx.stderr.writeAll("\n") catch {};
    ctx.stderr.flush() catch {};
    const text = line orelse return ctx.fail("no password given", .{});
    return try ctx.arena.dupe(u8, std.mem.trimEnd(u8, text, "\r"));
}

const EchoState = if (builtin.os.tag == .windows) u32 else std.posix.termios;

extern "kernel32" fn GetConsoleMode(console: std.os.windows.HANDLE, mode: *u32) callconv(.winapi) c_int;
extern "kernel32" fn SetConsoleMode(console: std.os.windows.HANDLE, mode: u32) callconv(.winapi) c_int;

fn echoOff(h: Io.File.Handle) ?EchoState {
    if (builtin.os.tag == .windows) {
        var mode: u32 = 0;
        if (GetConsoleMode(h, &mode) == 0) return null;
        const enable_echo_input: u32 = 0x0004;
        if (SetConsoleMode(h, mode & ~enable_echo_input) == 0) return null;
        return mode;
    } else {
        const saved = std.posix.tcgetattr(h) catch return null;
        var quiet = saved;
        quiet.lflag.ECHO = false;
        std.posix.tcsetattr(h, .NOW, quiet) catch return null;
        return saved;
    }
}

fn echoRestore(h: Io.File.Handle, saved: EchoState) void {
    if (builtin.os.tag == .windows) {
        _ = SetConsoleMode(h, saved);
    } else {
        std.posix.tcsetattr(h, .NOW, saved) catch {};
    }
}
