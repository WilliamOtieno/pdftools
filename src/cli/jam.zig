//! CLI: pdfjam-compatible page placement (scale, offset, paper, n-up).
//!
//!   pdfjam [options] [--] <file> [<pages>] [<file> [<pages>]]... [--outfile <out>]
//!
//! Placement reproduces pdfpages, including its TeX fixed-point arithmetic.

const std = @import("std");
const pdf = @import("pdf");
const common = @import("common.zig");
const Ctx = common.Ctx;

pub const usage =
    \\usage: pdftools jam [options] <in.pdf> [pages] [<in2.pdf> [pages]...] [--outfile out.pdf]
    \\
    \\options (pdfjam-compatible):
    \\  --paper NAME        letterpaper, a4paper, a3paper, a5paper, legalpaper, ... (default a4paper)
    \\  --a4paper, --letterpaper, ...   shorthands for --paper
    \\  --papersize '{W,H}' custom paper, e.g. '{10cm,15cm}'
    \\  --landscape         landscape sheets
    \\  --scale S           extra scale after fitting (e.g. 0.2)
    \\  --offset 'X Y'      shift from centered position, e.g. '1cm -0.5in'
    \\  --nup CxR           pages per sheet, e.g. 2x1 (at most 10000)
    \\  --delta 'X Y'       gap between n-up cells
    \\  --fitpaper true     sheet size = page size
    \\  --noautoscale true  do not scale pages to fit
    \\  --angle N           rotate placed pages counter-clockwise by N (multiple of 90)
    \\  --frame true        draw a frame around each page
    \\  --column true       n-up in column-major order
    \\  --outfile FILE      output file or directory ('-' for stdout)
    \\  --suffix S          output name suffix when --outfile is absent/a directory (default "pdfjam")
    \\pages: comma-separated ranges like 1-3,5 or '-' / '{}' for all pages.
;

const Paper = struct { name: []const u8, w: f64, h: f64 };

const papers = [_]Paper{
    .{ .name = "letter", .w = 612, .h = 792 },
    .{ .name = "legal", .w = 612, .h = 1008 },
    .{ .name = "executive", .w = 522, .h = 756 },
    .{ .name = "ledger", .w = 1224, .h = 792 },
    .{ .name = "tabloid", .w = 792, .h = 1224 },
    .{ .name = "a0", .w = 2383.937, .h = 3370.394 },
    .{ .name = "a1", .w = 1683.780, .h = 2383.937 },
    .{ .name = "a2", .w = 1190.551, .h = 1683.780 },
    .{ .name = "a3", .w = 841.890, .h = 1190.551 },
    .{ .name = "a4", .w = 595.276, .h = 841.890 },
    .{ .name = "a5", .w = 419.528, .h = 595.276 },
    .{ .name = "a6", .w = 297.638, .h = 419.528 },
    .{ .name = "b4", .w = 708.661, .h = 1000.630 },
    .{ .name = "b5", .w = 498.898, .h = 708.661 },
    .{ .name = "b6", .w = 354.331, .h = 498.898 },
};

/// "letterpaper", "a4paper", "a4", "Letter" -> size in points.
pub fn paperSize(name_in: []const u8) ?[2]f64 {
    var name = name_in;
    if (std.ascii.endsWithIgnoreCase(name, "paper")) name = name[0 .. name.len - 5];
    for (papers) |p| if (std.ascii.eqlIgnoreCase(p.name, name)) return .{ p.w, p.h };
    return null;
}

/// TeX dimension: pt (TeX point, 1/72.27in), bp, in, cm, mm, pc, dd, cc, sp.
/// Returns PDF points (bp). A bare number is taken as bp.
pub fn texLength(text: []const u8) ?f64 {
    const t = std.mem.trim(u8, text, " \t");
    const units = [_]struct { []const u8, f64 }{
        .{ "bp", 1 },                              .{ "pt", 72.0 / 72.27 },                          .{ "in", 72 },
        .{ "cm", 72.0 / 2.54 },                    .{ "mm", 72.0 / 25.4 },                           .{ "pc", 12.0 * 72.0 / 72.27 },
        .{ "dd", 1238.0 / 1157.0 * 72.0 / 72.27 }, .{ "cc", 12.0 * 1238.0 / 1157.0 * 72.0 / 72.27 }, .{ "sp", 72.0 / 72.27 / 65536.0 },
    };
    for (units) |u| {
        if (std.mem.endsWith(u8, t, u[0])) {
            const n = std.fmt.parseFloat(f64, std.mem.trim(u8, t[0 .. t.len - u[0].len], " ")) catch return null;
            return n * u[1];
        }
    }
    return std.fmt.parseFloat(f64, t) catch null;
}

fn parsePair(text: []const u8) ?[2]f64 {
    var t = std.mem.trim(u8, text, " \t");
    if (t.len >= 2 and t[0] == '{' and t[t.len - 1] == '}') t = t[1 .. t.len - 1];
    var it = std.mem.tokenizeAny(u8, t, " ,\t");
    const x = texLength(it.next() orelse return null) orelse return null;
    const y = texLength(it.next() orelse return null) orelse return null;
    return .{ x, y };
}

/// The most pages --nup may put on one sheet.
const max_nup = 10000;

/// --nup CxR: columns and rows.
fn parseNup(val: []const u8) error{ Invalid, TooMany }![2]u32 {
    const x = std.mem.indexOfAny(u8, val, "xX") orelse return error.Invalid;
    const c = std.fmt.parseInt(u32, val[0..x], 10) catch return error.Invalid;
    const r = std.fmt.parseInt(u32, val[x + 1 ..], 10) catch return error.Invalid;
    if (c == 0 or r == 0) return error.Invalid;
    if (@as(u64, c) * r > max_nup) return error.TooMany;
    return .{ c, r };
}

test parseNup {
    const t = std.testing;
    try t.expectEqual([2]u32{ 2, 1 }, try parseNup("2x1"));
    try t.expectEqual([2]u32{ 4, 3 }, try parseNup("4X3"));
    try t.expectEqual([2]u32{ 1, 10000 }, try parseNup("1x10000"));
    try t.expectError(error.TooMany, parseNup("100000x100000"));
    try t.expectError(error.TooMany, parseNup("101x100"));
    try t.expectError(error.Invalid, parseNup("4294967296x1"));
    try t.expectError(error.Invalid, parseNup("0x2"));
    try t.expectError(error.Invalid, parseNup("2x"));
    try t.expectError(error.Invalid, parseNup("2"));
    try t.expectError(error.Invalid, parseNup("-1x2"));
}

fn parseBool(s: []const u8) ?bool {
    if (std.ascii.eqlIgnoreCase(s, "true")) return true;
    if (std.ascii.eqlIgnoreCase(s, "false")) return false;
    return null;
}

const InputSpec = struct { path: []const u8, pages: ?[]const u8 = null };

/// pdfjam options that take a value (booleans take an optional one).
const valued_options = [_][]const u8{ "paper", "papersize", "scale", "offset", "nup", "delta", "angle", "outfile", "suffix", "trim", "pagecommand", "preamble", "fitpaper", "noautoscale", "frame", "landscape", "clip", "twoside", "keepinfo", "pdftitle", "pdfauthor", "pdfsubject", "pdfkeywords", "column", "columnstrict", "openright", "booklet", "otheredge", "reflect", "signature" };
const bool_options = [_][]const u8{ "fitpaper", "noautoscale", "frame", "landscape", "clip", "twoside", "keepinfo", "column", "columnstrict", "openright", "booklet", "otheredge", "reflect" };

fn inList(list: []const []const u8, name: []const u8) bool {
    for (list) |item| if (std.mem.eql(u8, item, name)) return true;
    return false;
}

/// True for a pdfjam long option ("--nup", "--a4paper", "--scale=2"), used
/// to recognise pdfjam command lines given to plain `pdftools`.
pub fn isOption(arg: []const u8) bool {
    if (arg.len <= 2 or !std.mem.startsWith(u8, arg, "--")) return false;
    var name = arg[2..];
    if (std.mem.indexOfScalar(u8, name, '=')) |eq| name = name[0..eq];
    if (inList(&valued_options, name)) return true;
    if (std.mem.eql(u8, name, "quiet") or std.mem.eql(u8, name, "no-landscape")) return true;
    return std.mem.endsWith(u8, name, "paper") and paperSize(name) != null;
}

pub fn run(ctx: *Ctx, args: []const []const u8) anyerror!void {
    const a = ctx.arena;
    // pdfjam's default paper is A4.
    var opts: pdf.ops.JamOptions = .{ .paper = paperSize("a4").? };
    var outfile: ?[]const u8 = null;
    var suffix: []const u8 = "pdfjam";
    var inputs: std.ArrayList(InputSpec) = .empty;
    var quiet = false;

    var i: usize = 0;
    var only_files = false;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (!only_files and std.mem.eql(u8, arg, "--")) {
            only_files = true;
            continue;
        }
        if (!only_files and arg.len > 2 and std.mem.startsWith(u8, arg, "--")) {
            var name = arg[2..];
            var inline_val: ?[]const u8 = null;
            if (std.mem.indexOfScalar(u8, name, '=')) |eq| {
                inline_val = name[eq + 1 ..];
                name = name[0..eq];
            }
            const is_valued = inList(&valued_options, name);
            const is_bool = inList(&bool_options, name);
            var val: []const u8 = "";
            if (is_valued) {
                if (inline_val) |v| {
                    val = v;
                } else if (is_bool) {
                    // Booleans take an optional true/false.
                    if (i + 1 < args.len and parseBool(args[i + 1]) != null) {
                        i += 1;
                        val = args[i];
                    } else val = "true";
                } else {
                    if (i + 1 >= args.len) return ctx.fail("--{s} needs a value", .{name});
                    i += 1;
                    val = args[i];
                }
            }

            if (std.mem.eql(u8, name, "paper")) {
                const p = paperSize(val) orelse return ctx.fail("unknown paper '{s}'", .{val});
                opts.paper = p;
            } else if (paperSize(name) != null and std.mem.endsWith(u8, name, "paper")) {
                opts.paper = paperSize(name).?;
            } else if (std.mem.eql(u8, name, "papersize")) {
                opts.paper = parsePair(val) orelse return ctx.fail("invalid --papersize '{s}' (expected '{{W,H}}')", .{val});
            } else if (std.mem.eql(u8, name, "scale")) {
                opts.scale = std.fmt.parseFloat(f64, val) catch return ctx.fail("invalid --scale '{s}'", .{val});
            } else if (std.mem.eql(u8, name, "offset")) {
                opts.offset = parsePair(val) orelse return ctx.fail("invalid --offset '{s}' (expected 'X Y')", .{val});
            } else if (std.mem.eql(u8, name, "delta")) {
                opts.delta = parsePair(val) orelse return ctx.fail("invalid --delta '{s}'", .{val});
            } else if (std.mem.eql(u8, name, "nup")) {
                opts.nup = parseNup(val) catch |err| return switch (err) {
                    error.Invalid => ctx.fail("invalid --nup '{s}' (expected CxR, such as 2x1)", .{val}),
                    error.TooMany => ctx.fail("--nup '{s}' puts too many pages on a sheet (at most {d})", .{ val, max_nup }),
                };
            } else if (std.mem.eql(u8, name, "angle")) {
                const ang = std.fmt.parseInt(i64, val, 10) catch return ctx.fail("invalid --angle '{s}'", .{val});
                if (@mod(ang, 90) != 0) return ctx.fail("--angle must be a multiple of 90", .{});
                opts.angle = ang;
            } else if (std.mem.eql(u8, name, "outfile")) {
                outfile = val;
            } else if (std.mem.eql(u8, name, "suffix")) {
                suffix = val;
            } else if (std.mem.eql(u8, name, "landscape")) {
                opts.landscape = parseBool(val) orelse true;
            } else if (std.mem.eql(u8, name, "no-landscape")) {
                opts.landscape = false;
            } else if (std.mem.eql(u8, name, "fitpaper")) {
                opts.fitpaper = parseBool(val) orelse true;
            } else if (std.mem.eql(u8, name, "noautoscale")) {
                opts.noautoscale = parseBool(val) orelse true;
            } else if (std.mem.eql(u8, name, "column")) {
                opts.column = parseBool(val) orelse true;
            } else if (std.mem.eql(u8, name, "frame")) {
                opts.frame = parseBool(val) orelse true;
            } else if (std.mem.eql(u8, name, "quiet")) {
                quiet = true;
            } else if (is_valued) {
                ctx.warn("pdfjam option --{s} is not supported; ignored", .{name});
            } else {
                ctx.warn("unknown option --{s}; ignored", .{name});
            }
            continue;
        }
        if (!only_files and (std.mem.eql(u8, arg, "-q"))) {
            quiet = true;
            continue;
        }
        // A file, or a page spec following a file.
        if (inputs.items.len > 0 and inputs.items[inputs.items.len - 1].pages == null and isPageSpec(arg)) {
            inputs.items[inputs.items.len - 1].pages = arg;
            continue;
        }
        try inputs.append(a, .{ .path = arg });
    }
    if (inputs.items.len == 0) return ctx.fail("no input file\n{s}", .{usage});

    // Open inputs and collect the selected pages into one source document.
    var docs: std.ArrayList(*pdf.Document) = .empty;
    defer for (docs.items) |d| d.deinit();
    var sels: std.ArrayList(pdf.ops.PageSel) = .empty;
    for (inputs.items, 0..) |in, k| {
        const doc = try ctx.openPdf(in.path, null);
        try docs.append(a, doc);
        const n = try doc.pageCount();
        const spec = in.pages orelse "-";
        if (std.mem.eql(u8, spec, "-") or std.mem.eql(u8, spec, "{}") or spec.len == 0) {
            for (0..n) |p| try sels.append(a, .{ .input = k, .page = @intCast(p) });
        } else {
            var it = std.mem.tokenizeScalar(u8, spec, ',');
            while (it.next()) |tok| {
                if (std.mem.eql(u8, tok, "{}")) {
                    // pdfjam blank page: not supported; skip
                    ctx.warn("blank pages ('{{}}') are not supported; skipped", .{});
                    continue;
                }
                const r = pdf.pagespec.parse(a, tok) catch return ctx.fail("invalid page selection '{s}'", .{tok});
                const idx = r.resolve(a, n) catch return ctx.fail("page selection '{s}' out of range ({d} pages)", .{ tok, n });
                for (idx) |p| try sels.append(a, .{ .input = k, .page = p });
            }
        }
    }

    var src = docs.items[0];
    var merged: ?*pdf.Document = null;
    defer if (merged) |m| m.deinit();
    var pages: std.ArrayList(u32) = .empty;
    const simple = docs.items.len == 1;
    if (simple) {
        for (sels.items) |s| try pages.append(a, s.page);
    } else {
        merged = try pdf.ops.assemble(ctx.gpa, docs.items, sels.items);
        src = merged.?;
        for (0..sels.items.len) |p| try pages.append(a, @intCast(p));
    }

    const out = pdf.ops.jam(ctx.gpa, src, pages.items, opts) catch |err| return ctx.fail("jam failed: {s}", .{@errorName(err)});
    defer out.deinit();

    const out_path = try outputPath(ctx, outfile, inputs.items[0].path, suffix);
    try ctx.savePdf(out, out_path, .{});
    if (!quiet and !std.mem.eql(u8, out_path, "-")) {
        ctx.stderr.print("{s}: Finished.  Output was written to '{s}'.\n", .{ ctx.prog, out_path }) catch {};
        ctx.stderr.flush() catch {};
    }
}

fn isPageSpec(s: []const u8) bool {
    if (std.mem.eql(u8, s, "-") or std.mem.eql(u8, s, "{}")) return true;
    if (std.ascii.endsWithIgnoreCase(s, ".pdf")) return false;
    for (s) |c| {
        if (!(std.ascii.isDigit(c) or c == ',' or c == '-' or c == '{' or c == '}' or c == 'r' or c == 'e' or c == 'n' or c == 'd' or c == 'v' or c == 'o')) return false;
    }
    return true;
}

fn outputPath(ctx: *Ctx, outfile: ?[]const u8, first_input: []const u8, suffix: []const u8) ![]const u8 {
    const base = std.fs.path.stem(first_input);
    const default_name = try std.fmt.allocPrint(ctx.arena, "{s}-{s}.pdf", .{ if (std.mem.eql(u8, first_input, "-")) "stdin" else base, suffix });
    const o = outfile orelse return default_name;
    if (std.mem.eql(u8, o, "-")) return o;
    // Directory given: put the default name inside it.
    if (std.mem.endsWith(u8, o, "/")) return std.fs.path.join(ctx.arena, &.{ o, default_name });
    if (std.Io.Dir.cwd().openDir(ctx.io, o, .{})) |d| {
        var dir = d;
        dir.close(ctx.io);
        return std.fs.path.join(ctx.arena, &.{ o, default_name });
    } else |_| {}
    return o;
}

test "texLength and papers" {
    try std.testing.expectApproxEqAbs(@as(f64, 28.3464567), texLength("1cm").?, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 72.0 / 72.27), texLength("1pt").?, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, -36), texLength("-0.5in").?, 1e-9);
    try std.testing.expectEqual(@as(f64, 612), paperSize("letterpaper").?[0]);
    try std.testing.expectEqual(@as(f64, 595.276), paperSize("A4").?[0]);
    const p = parsePair("{10cm,15cm}").?;
    try std.testing.expectApproxEqAbs(@as(f64, 283.464567), p[0], 1e-5);
}
