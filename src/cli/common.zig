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

    /// `--fragments DIR`: where the template fragments of XFA forms are
    /// read (else under the directory of the input PDF).
    fragments: ?[]const u8 = null,
    /// Fragment files warned about, by name.
    missing_fragments: std.StringHashMapUnmanaged(void) = .empty,

    /// The permissions a new output file may have (POSIX; less the umask):
    /// read and write for everyone, narrowed by the inputs, so that what
    /// was private stays so. An encrypted PDF leaves the owner's only, and
    /// an input file its group or others cannot read takes their access.
    out_mode: u32 = 0o666,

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

    /// Read a whole file, or stdin when `path` is "-". The files made from
    /// it get no access it denies its group or others (see out_mode).
    pub fn readInput(ctx: *Ctx, path: []const u8) ![]u8 {
        const bytes = try ctx.readFile(path);
        if (file_modes) {
            const st: ?Io.File.Stat = if (eql(path, "-"))
                Io.File.stdin().stat(ctx.io) catch null
            else
                Io.Dir.cwd().statFile(ctx.io, path, .{}) catch null;
            // A pipe or a terminal says nothing about who may read the data.
            if (st) |s| if (s.kind == .file) ctx.narrowMode(@intCast(s.permissions.toMode()));
        }
        return bytes;
    }

    /// Read a whole file, or stdin when `path` is "-", whose contents do
    /// not go into the output (a private key): unlike readInput, it leaves
    /// the permissions of the output files alone.
    pub fn readFile(ctx: *Ctx, path: []const u8) ![]u8 {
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

    /// New output files lose the access an input with permissions `mode`
    /// denies its group or others (the owner keeps read and write).
    pub fn narrowMode(ctx: *Ctx, mode: u32) void {
        var keep: u32 = 0o600;
        if (mode & 0o040 != 0) keep |= 0o060;
        if (mode & 0o004 != 0) keep |= 0o006;
        ctx.out_mode &= keep;
    }

    fn newFilePermissions(ctx: *const Ctx) Io.File.Permissions {
        if (!file_modes) return .default_file;
        return .fromMode(@intCast(ctx.out_mode));
    }

    /// Write bytes to a file, or stdout when `path` is "-".
    ///
    /// The file is written under a temporary name in its directory, then
    /// renamed over `path`: a failure leaves what was there, and writing
    /// over an input works. A symlink at `path` is replaced by the file,
    /// never written through. A new file gets out_mode (less the umask); a
    /// file replaced keeps its permissions, less what out_mode takes away.
    /// Devices, pipes and the names of the standard streams (/dev/stdout,
    /// /dev/fd/N, NUL) are written to as they are.
    pub fn writeOutput(ctx: *Ctx, path: []const u8, bytes: []const u8) !void {
        if (std.mem.eql(u8, path, "-")) {
            try ctx.stdout.writeAll(bytes);
            try ctx.stdout.flush();
            return;
        }
        const cwd = Io.Dir.cwd();
        const old: ?Io.File.Stat = cwd.statFile(ctx.io, path, .{ .follow_symlinks = false }) catch null;
        const in_place = if (old) |s| switch (s.kind) {
            .file => false,
            .directory => return ctx.fail("cannot write '{s}': it is a directory", .{path}),
            .sym_link => isStreamName(path),
            else => true,
        } else isStreamName(path);
        if (in_place) {
            return cwd.writeFile(ctx.io, .{ .sub_path = path, .data = bytes }) catch |err|
                ctx.fail("cannot write '{s}': {s}", .{ path, @errorName(err) });
        }
        var file = cwd.createFileAtomic(ctx.io, path, .{ .permissions = ctx.newFilePermissions(), .replace = true }) catch |err|
            return ctx.fail("cannot write '{s}': {s}", .{ path, @errorName(err) });
        defer file.deinit(ctx.io);
        if (file_modes) if (old) |s| if (s.kind == .file) {
            const mode: u32 = @intCast(s.permissions.toMode() & 0o777);
            file.file.setPermissions(ctx.io, .fromMode(@intCast(mode & (ctx.out_mode | 0o111)))) catch {};
        };
        file.file.writeStreamingAll(ctx.io, bytes) catch |err|
            return ctx.fail("cannot write '{s}': {s}", .{ path, @errorName(err) });
        file.replace(ctx.io) catch |err|
            return ctx.fail("cannot write '{s}': {s}", .{ path, @errorName(err) });
    }

    /// Write a file named by the input document (an attachment) where
    /// nothing exists yet. Something at `path` is an error that names
    /// `force_option`, unless `force`: then it is replaced. Either way a
    /// symlink at `path` is replaced, never written through.
    pub fn writeExtracted(ctx: *Ctx, path: []const u8, bytes: []const u8, force: bool, force_option: []const u8) !void {
        const cwd = Io.Dir.cwd();
        const opts: Io.Dir.WriteFileOptions = .{
            .sub_path = path,
            .data = bytes,
            .flags = .{ .exclusive = true, .permissions = ctx.newFilePermissions() },
        };
        cwd.writeFile(ctx.io, opts) catch |err| switch (err) {
            error.PathAlreadyExists => {
                if (!force) return ctx.existsError(path, force_option);
                cwd.deleteFile(ctx.io, path) catch |e| return ctx.fail("cannot replace '{s}': {s}", .{ path, @errorName(e) });
                cwd.writeFile(ctx.io, opts) catch |e| return ctx.fail("cannot write '{s}': {s}", .{ path, @errorName(e) });
            },
            else => return ctx.fail("cannot write '{s}': {s}", .{ path, @errorName(err) }),
        };
    }

    /// Fails, naming `force_option`, when something (a file, a directory,
    /// a symlink) exists at `path`: checked for every file before any is
    /// written.
    pub fn checkAbsent(ctx: *Ctx, path: []const u8, force_option: []const u8) !void {
        _ = Io.Dir.cwd().statFile(ctx.io, path, .{ .follow_symlinks = false }) catch return;
        return ctx.existsError(path, force_option);
    }

    fn existsError(ctx: *Ctx, path: []const u8, force_option: []const u8) error{CommandFailed} {
        return ctx.fail("'{s}' exists already and was left as it is; {s} replaces it", .{ printable(ctx.arena, path), force_option });
    }

    pub fn openPdf(ctx: *Ctx, path: []const u8, password: ?[]const u8) !*pdf.Document {
        const bytes = try ctx.readInput(path);
        const doc = try ctx.openPdfBytes(bytes, path, password);
        ctx.useFragments(doc, path);
        return doc;
    }

    /// `--fragments DIR`, checked.
    pub fn setFragments(ctx: *Ctx, dir: []const u8) !void {
        var d = Io.Dir.cwd().openDir(ctx.io, dir, .{}) catch |err|
            return ctx.fail("--fragments: cannot open the directory '{s}': {s}", .{ dir, @errorName(err) });
        d.close(ctx.io);
        ctx.fragments = dir;
    }

    /// Let the XFA form of `doc`, read from `path` ("-": stdin), take the
    /// template fragments it names (`usehref="lib.xdp#..."`) from local
    /// files: under --fragments DIR, else under the PDF's directory. Each
    /// file that cannot be read is warned about once.
    pub fn useFragments(ctx: *Ctx, doc: *pdf.Document, path: []const u8) void {
        const src = ctx.arena.create(FragmentFiles) catch return;
        const place = fragmentPlace(ctx.io, ctx.arena, ctx.environ, ctx.fragments, if (eql(path, "-")) null else path);
        src.* = .{ .ctx = ctx, .root = place.root };
        src.iface = .{ .ctx = src, .base = place.base, .readFn = FragmentFiles.read, .missingFn = FragmentFiles.missing };
        doc.xfa_fragments = &src.iface;
    }

    /// Open a PDF; when it is encrypted, the files made from it are
    /// created readable by the owner only.
    pub fn openPdfBytes(ctx: *Ctx, bytes: []const u8, label: []const u8, password: ?[]const u8) !*pdf.Document {
        const doc = pdf.Document.open(ctx.gpa, bytes, .{ .password = password orelse "", .borrow = true }) catch |err| return switch (err) {
            error.IncorrectPassword => ctx.fail("'{s}' is encrypted: wrong or missing password (use input_pw / --password)", .{label}),
            error.UnsupportedEncryption => ctx.fail("'{s}' uses an unsupported encryption method", .{label}),
            error.NotAPdf => ctx.fail("'{s}' is not a PDF file", .{label}),
            else => ctx.fail("cannot open '{s}': {s}", .{ label, @errorName(err) }),
        };
        if (doc.isEncrypted()) ctx.out_mode &= 0o600;
        return doc;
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

/// Write `atts` into `dir` under their file names (those that would leave
/// it are skipped); returns the paths written. A file that exists already
/// is an error naming `force_option` (checked for all of them before any
/// is written), unless `force`: then it is replaced.
pub fn extractAttachments(ctx: *Ctx, atts: []const pdf.attach.Attachment, dir: []const u8, force: bool, force_option: []const u8) ![]const []const u8 {
    var paths: std.ArrayList([]const u8) = .empty;
    for (atts) |att| {
        // Never let an embedded name escape the target directory.
        const name = (try pdf.attach.safeFileName(ctx.arena, att.name)) orelse {
            try paths.append(ctx.arena, "");
            continue;
        };
        const path = try std.fs.path.join(ctx.arena, &.{ dir, name });
        if (!force) try ctx.checkAbsent(path, force_option);
        try paths.append(ctx.arena, path);
    }
    var written: std.ArrayList([]const u8) = .empty;
    for (atts, paths.items) |att, path| {
        if (path.len == 0) continue;
        try ctx.writeExtracted(path, att.data, force, force_option);
        try written.append(ctx.arena, path);
    }
    return written.items;
}

/// Where the template fragments of a PDF read from `pdf_path` (null:
/// stdin or an upload) come from: the fragment root (`--fragments DIR`,
/// else the PDF's directory; null: none), and the PDF's directory under
/// it ("" when it is the root or not under it; null without a root).
pub const FragmentPlace = struct { root: ?[]const u8, base: ?[]const u8 };

pub fn fragmentPlace(io: Io, a: Allocator, environ: ?*const std.process.Environ.Map, dir: ?[]const u8, pdf_path: ?[]const u8) FragmentPlace {
    const path = pdf_path orelse return .{ .root = dir, .base = if (dir != null) "" else null };
    const pdf_dir = std.fs.path.dirname(path) orelse ".";
    const root = dir orelse return .{ .root = pdf_dir, .base = "" };
    // The PDF's directory under the root, when it is under it.
    const cwd = std.process.currentPathAlloc(io, a) catch return .{ .root = root, .base = "" };
    const rel = std.fs.path.relativeAlloc(a, cwd, environ, root, pdf_dir) catch return .{ .root = root, .base = "" };
    for (rel) |*c| if (c.* == '\\') {
        c.* = '/';
    };
    if (rel.len == 0 or std.fs.path.isAbsolute(rel) or eql(rel, "..") or std.mem.startsWith(u8, rel, "../") or std.mem.indexOfScalar(u8, rel, ':') != null)
        return .{ .root = root, .base = "" };
    return .{ .root = root, .base = rel };
}

/// Fragment files for the CLI: under a directory, with a warning for
/// each one that cannot be read.
const FragmentFiles = struct {
    ctx: *Ctx,
    root: ?[]const u8,
    iface: pdf.xfaproto.Fragments = undefined,

    fn read(p: *anyopaque, a: Allocator, file: pdf.xfaproto.File) pdf.xfaproto.ReadError![]const u8 {
        const src: *FragmentFiles = @ptrCast(@alignCast(p));
        const root = src.root orelse return error.NotFound;
        return pdf.xfaproto.readFile(src.ctx.io, root, file.path orelse return error.NotFound, a, file.limit);
    }

    fn missing(p: *anyopaque, written: []const u8, why: pdf.xfaproto.Why) void {
        const src: *FragmentFiles = @ptrCast(@alignCast(p));
        const ctx = src.ctx;
        if (ctx.missing_fragments.contains(written)) return;
        const name = ctx.arena.dupe(u8, written) catch return;
        ctx.missing_fragments.put(ctx.arena, name, {}) catch return;
        const shown = printable(ctx.arena, name);
        const where = src.root orelse "";
        switch (why) {
            .refused => ctx.warn("XFA fragment '{s}' is not a relative path to a local file: only local files are read, so the part of the form it holds is left out", .{shown}),
            .not_found => if (src.root == null)
                ctx.warn("XFA fragment '{s}' cannot be read: the PDF has no directory (use --fragments DIR), so the part of the form it holds is left out", .{shown})
            else
                ctx.warn("XFA fragment '{s}' was not found under '{s}' (see --fragments DIR), so the part of the form it holds is left out", .{ shown, where }),
            .outside => ctx.warn("XFA fragment '{s}' is outside '{s}' (use --fragments DIR with a directory that holds it), so the part of the form it holds is left out", .{ shown, where }),
            .too_large => ctx.warn("XFA fragment '{s}' is too large (fragment files may have 8 MiB each, 32 MiB in all), so the part of the form it holds is left out", .{shown}),
            .invalid => ctx.warn("XFA fragment '{s}' is not an XFA template (an XDP with a template, or a template), so the part of the form it holds is left out", .{shown}),
            .too_many => ctx.warn("XFA fragment '{s}' was not read: the form uses more than {d} fragment files, so the part of the form it holds is left out", .{ shown, pdf.xfaproto.max_files }),
            .link_outside => ctx.warn("XFA fragment '{s}' is a link under '{s}' to a file outside it: links may not leave the fragment root, so the part of the form it holds is left out", .{ shown, where }),
        }
    }
};

/// Whether files have POSIX permission bits.
const file_modes = builtin.os.tag != .windows and builtin.os.tag != .wasi;

/// Names that stand for a standard stream or the null device: written to
/// as they are, not replaced.
fn isStreamName(path: []const u8) bool {
    if (builtin.os.tag == .windows) return std.ascii.eqlIgnoreCase(path, "NUL") or std.ascii.eqlIgnoreCase(path, "CON");
    return eql(path, "/dev/stdout") or eql(path, "/dev/stderr") or eql(path, "/dev/null") or
        std.mem.startsWith(u8, path, "/dev/fd/") or std.mem.startsWith(u8, path, "/proc/self/fd/");
}

/// `s` with control characters shown as '?', for messages.
fn printable(a: Allocator, s: []const u8) []const u8 {
    for (s) |c| {
        if (c < 0x20 or c == 0x7f) break;
    } else return s;
    const out = a.dupe(u8, s) catch return "?";
    for (out) |*c| if (c.* < 0x20 or c.* == 0x7f) {
        c.* = '?';
    };
    return out;
}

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

/// Help for --password's other forms, for the commands' usage.
pub const password_help =
    \\  --password-env NAME, --password-file FILE: the password from an environment variable
    \\  or the first line of a file instead of --password PW, which other users can see in
    \\  the process list and the shell keeps in its history
;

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

/// A password option, given as `--NAME PW` (which other users see in the
/// process list, and the shell keeps in its history), `--NAME-env VAR`
/// (an environment variable) or `--NAME-file FILE` (the file's first
/// line), as sign's --key-password-env and --key-password-file.
pub const Secret = struct {
    /// The option, such as "--password".
    name: []const u8,
    /// Other names for it; those with two dashes have -env and -file
    /// forms too.
    aliases: []const []const u8 = &.{},
    value: ?[]const u8 = null,
    /// How it was given.
    form: ?Form = null,

    pub const Form = enum { direct, env, file };

    /// Takes the option `f` and its value when it is this one's.
    pub fn take(s: *Secret, ctx: *Ctx, a: *Args, f: []const u8) !bool {
        const form = s.formOf(f) orelse return false;
        const v = try a.value(ctx, f);
        if (s.form) |prev| if (prev != form)
            return ctx.fail("give one of {s}, {s}-env and {s}-file", .{ s.name, s.name, s.name });
        s.form = form;
        s.value = switch (form) {
            .direct => v,
            .env => try passwordFromEnv(ctx, v),
            .file => try passwordFromFile(ctx, v),
        };
        return true;
    }

    pub fn formOf(s: *const Secret, f: []const u8) ?Form {
        for ([_][]const []const u8{ &.{s.name}, s.aliases }) |names| for (names) |n| {
            if (eql(f, n)) return .direct;
            if (!std.mem.startsWith(u8, n, "--") or !std.mem.startsWith(u8, f, n)) continue;
            if (eql(f[n.len..], "-env")) return .env;
            if (eql(f[n.len..], "-file")) return .file;
        };
        return null;
    }
};

/// Ask for a password on the terminal (stderr), reading it from stdin
/// with echo off. Null when stdin is not a terminal.
pub fn promptPassword(ctx: *Ctx, prompt: []const u8) !?[]const u8 {
    const stdin = Io.File.stdin();
    if (!(stdin.isTty(ctx.io) catch false)) return null;
    // Echo goes off before the prompt shows, so that nothing typed as soon
    // as it does is echoed.
    const saved = echoOff(stdin.handle);
    defer if (saved) |s| echoRestore(stdin.handle, s);
    try ctx.stderr.writeAll(prompt);
    try ctx.stderr.flush();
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

/// A context for tests, with stdout and stderr kept in memory.
pub const TestCtx = struct {
    arena: std.heap.ArenaAllocator,
    out: Io.Writer.Allocating,
    err: Io.Writer.Allocating,
    environ: std.process.Environ.Map,
    ctx: Ctx,

    pub fn init(t: *TestCtx) void {
        const gpa = std.testing.allocator;
        t.arena = .init(gpa);
        t.out = .init(gpa);
        t.err = .init(gpa);
        t.environ = .init(gpa);
        t.ctx = .{
            .gpa = gpa,
            .arena = t.arena.allocator(),
            .io = std.testing.io,
            .stdout = &t.out.writer,
            .stderr = &t.err.writer,
            .environ = &t.environ,
        };
    }

    pub fn deinit(t: *TestCtx) void {
        t.environ.deinit();
        t.err.deinit();
        t.out.deinit();
        t.arena.deinit();
    }

    /// What was written to stderr.
    pub fn errors(t: *TestCtx) []const u8 {
        return t.err.written();
    }
};

/// A temporary directory's absolute path, for tests.
fn testDirPath(a: Allocator, tmp: *std.testing.TmpDir) ![]const u8 {
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    return a.dupe(u8, buf[0..try tmp.dir.realPath(std.testing.io, &buf)]);
}

test Secret {
    const t = std.testing;
    var tc: TestCtx = undefined;
    tc.init();
    defer tc.deinit();
    const ctx = &tc.ctx;
    const a = ctx.arena;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    // Made at run time: no password-like literal in the source.
    var raw: [8]u8 = undefined;
    std.testing.io.random(&raw);
    const pw = try std.fmt.allocPrint(a, "{x}", .{&raw});
    try tmp.dir.writeFile(t.io, .{ .sub_path = "pw.txt", .data = try std.fmt.allocPrint(a, "{s}\r\nsecond line\n", .{pw}) });
    const file = try std.fs.path.join(a, &.{ try testDirPath(a, &tmp), "pw.txt" });
    try tc.environ.put("PDFTOOLS_TEST_PW", pw);

    const forms = [_]struct { []const []const u8, Secret.Form }{
        .{ &.{ "--password", pw }, .direct },
        .{ &.{ "-p", pw }, .direct },
        .{ &.{ "--password-env", "PDFTOOLS_TEST_PW" }, .env },
        .{ &.{ "--password-file", file }, .file },
        .{ &.{try std.fmt.allocPrint(a, "--password-file={s}", .{file})}, .file },
    };
    for (forms) |c| {
        var args: Args = .init(c[0]);
        var s: Secret = .{ .name = "--password", .aliases = &.{"-p"} };
        const f = (try args.nextFlag(a)).?;
        try t.expect(try s.take(ctx, &args, f));
        try t.expectEqualStrings(pw, s.value.?);
        try t.expectEqual(c[1], s.form.?);
    }
    // Aliases with two dashes have the other forms too; other options are not taken.
    var user: Secret = .{ .name = "--user", .aliases = &.{"--user-password"} };
    try t.expectEqual(Secret.Form.env, user.formOf("--user-password-env").?);
    try t.expectEqual(Secret.Form.file, user.formOf("--user-file").?);
    try t.expect(user.formOf("--username") == null);
    try t.expect(user.formOf("--user-envx") == null);
    var single: Secret = .{ .name = "--password", .aliases = &.{"-p"} };
    try t.expect(single.formOf("-p-env") == null);

    // Two forms at once are refused; a missing variable or file is an error.
    var both: Args = .init(&.{ "--password", pw, "--password-env", "PDFTOOLS_TEST_PW" });
    var s: Secret = .{ .name = "--password" };
    try t.expect(try s.take(ctx, &both, (try both.nextFlag(a)).?));
    try t.expectError(error.CommandFailed, s.take(ctx, &both, (try both.nextFlag(a)).?));
    var unset: Args = .init(&.{ "--password-env", "PDFTOOLS_TEST_UNSET" });
    var u: Secret = .{ .name = "--password" };
    try t.expectError(error.CommandFailed, u.take(ctx, &unset, (try unset.nextFlag(a)).?));
    try t.expect(std.mem.indexOf(u8, tc.errors(), "PDFTOOLS_TEST_UNSET") != null);
}

test "writeOutput replaces atomically, keeps permissions, does not follow symlinks" {
    if (!file_modes) return error.SkipZigTest;
    const t = std.testing;
    var tc: TestCtx = undefined;
    tc.init();
    defer tc.deinit();
    const ctx = &tc.ctx;
    const a = ctx.arena;
    const io = t.io;
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try testDirPath(a, &tmp);

    // A symlink at the output name is replaced; its target is left alone.
    try tmp.dir.writeFile(io, .{ .sub_path = "victim", .data = "keep me" });
    try tmp.dir.symLink(io, "victim", "out.pdf", .{});
    const out = try std.fs.path.join(a, &.{ root, "out.pdf" });
    try ctx.writeOutput(out, "new");
    try t.expectEqualStrings("keep me", try tmp.dir.readFileAlloc(io, "victim", a, .limited(64)));
    try t.expectEqualStrings("new", try tmp.dir.readFileAlloc(io, "out.pdf", a, .limited(64)));
    try t.expectEqual(Io.File.Kind.file, (try tmp.dir.statFile(io, "out.pdf", .{ .follow_symlinks = false })).kind);

    // A file replaced keeps its permissions.
    try tmp.dir.setFilePermissions(io, "out.pdf", .fromMode(0o640), .{});
    try ctx.writeOutput(out, "newer");
    try t.expectEqualStrings("newer", try tmp.dir.readFileAlloc(io, "out.pdf", a, .limited(64)));
    try t.expectEqual(@as(u32, 0o640), @as(u32, @intCast((try tmp.dir.statFile(io, "out.pdf", .{})).permissions.toMode() & 0o777)));

    // An input others cannot read makes new outputs the owner's only, and
    // takes the group's and others' access from a file replaced.
    try tmp.dir.writeFile(io, .{ .sub_path = "private.pdf", .data = "secret", .flags = .{ .permissions = .fromMode(0o600) } });
    try tmp.dir.setFilePermissions(io, "private.pdf", .fromMode(0o600), .{});
    _ = try ctx.readInput(try std.fs.path.join(a, &.{ root, "private.pdf" }));
    try t.expectEqual(@as(u32, 0o600), ctx.out_mode);
    try ctx.writeOutput(try std.fs.path.join(a, &.{ root, "fresh.pdf" }), "x");
    try t.expectEqual(@as(u32, 0), @as(u32, @intCast((try tmp.dir.statFile(io, "fresh.pdf", .{})).permissions.toMode() & 0o077)));
    try ctx.writeOutput(out, "newest");
    try t.expectEqual(@as(u32, 0o600), @as(u32, @intCast((try tmp.dir.statFile(io, "out.pdf", .{})).permissions.toMode() & 0o777)));

    // A directory is an error; no temporary file is left behind.
    try tmp.dir.createDir(io, "sub", .default_dir);
    try t.expectError(error.CommandFailed, ctx.writeOutput(try std.fs.path.join(a, &.{ root, "sub" }), "x"));
    var names: std.ArrayList([]const u8) = .empty;
    var it = tmp.dir.iterate();
    while (try it.next(io)) |e| try names.append(a, try a.dupe(u8, e.name));
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lt);
    try t.expectEqualStrings("fresh.pdf out.pdf private.pdf sub victim", try std.mem.join(a, " ", names.items));
}

test "readInput: an encrypted or private input narrows the output permissions" {
    var tc: TestCtx = undefined;
    tc.init();
    defer tc.deinit();
    const ctx = &tc.ctx;
    ctx.narrowMode(0o644);
    try std.testing.expectEqual(@as(u32, 0o666), ctx.out_mode);
    ctx.narrowMode(0o640);
    try std.testing.expectEqual(@as(u32, 0o660), ctx.out_mode);
    ctx.narrowMode(0o604);
    try std.testing.expectEqual(@as(u32, 0o600), ctx.out_mode);
}

test "writeExtracted: an existing file is kept unless forced; symlinks are not followed" {
    if (!file_modes) return error.SkipZigTest;
    const t = std.testing;
    var tc: TestCtx = undefined;
    tc.init();
    defer tc.deinit();
    const ctx = &tc.ctx;
    const a = ctx.arena;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try testDirPath(a, &tmp);
    const rc = try std.fs.path.join(a, &.{ root, ".bashrc" });

    try tmp.dir.writeFile(io, .{ .sub_path = ".bashrc", .data = "# mine" });
    try t.expectError(error.CommandFailed, ctx.checkAbsent(rc, "--force"));
    try t.expectError(error.CommandFailed, ctx.writeExtracted(rc, "evil", false, "--force"));
    try t.expect(std.mem.indexOf(u8, tc.errors(), "--force") != null);
    try t.expectEqualStrings("# mine", try tmp.dir.readFileAlloc(io, ".bashrc", a, .limited(64)));
    try ctx.writeExtracted(rc, "forced", true, "--force");
    try t.expectEqualStrings("forced", try tmp.dir.readFileAlloc(io, ".bashrc", a, .limited(64)));

    // A planted symlink: refused, and replaced (not written through) when forced.
    try tmp.dir.writeFile(io, .{ .sub_path = "target", .data = "keep" });
    try tmp.dir.symLink(io, "target", "link", .{});
    const link = try std.fs.path.join(a, &.{ root, "link" });
    try t.expectError(error.CommandFailed, ctx.checkAbsent(link, "--force"));
    try t.expectError(error.CommandFailed, ctx.writeExtracted(link, "x", false, "--force"));
    try ctx.writeExtracted(link, "x", true, "--force");
    try t.expectEqualStrings("keep", try tmp.dir.readFileAlloc(io, "target", a, .limited(64)));
    try t.expectEqual(Io.File.Kind.file, (try tmp.dir.statFile(io, "link", .{ .follow_symlinks = false })).kind);

    // Nothing there: written.
    const fresh = try std.fs.path.join(a, &.{ root, "fresh.txt" });
    try ctx.checkAbsent(fresh, "--force");
    try ctx.writeExtracted(fresh, "data", false, "--force");
}
