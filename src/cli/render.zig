//! CLI: render PDF pages to PNG images.
//!
//!   pdftools render in.pdf [--pages RANGES] [--dpi N | --scale F] [--gray]
//!                   [--transparent] [--no-annots] [--password PW] -o out_%d.png
//!
//! Also the PDF-input side of the ImageMagick `convert` syntax
//! (`pdftools -density 150 in.pdf[0] page.png`), see `runConvert`.
const std = @import("std");
const pdf = @import("pdf");
const common = @import("common.zig");
const forms_cli = @import("forms.zig");
const assets = @import("../server/assets.zig");
const Ctx = common.Ctx;
const Args = common.Args;
const render = pdf.render;

pub const usage =
    \\usage: pdftools render <in.pdf|-> -o <out.png|out_%d.png|-> [--pages RANGES]
    \\                       [--dpi N | --scale F] [--gray] [--transparent]
    \\                       [--no-annots] [--no-scripts] [--fragments DIR] [--no-system-fonts]
    \\                       [--password PW]
    \\
    \\Renders pages to PNG images, one file per page. %d in the output name
    \\is replaced by the page number (printf-style widths such as %03d work);
    \\without it, several pages are written as out-1.png, out-2.png, ...
    \\'-o -' writes a single page to stdout.
    \\
    \\  --dpi N         resolution (default 72; --scale F is the same as --dpi 72*F)
    \\  --pages RANGES  pdftk-style ranges, e.g. 1-3,7,9-end (default: all pages)
    \\  --gray          8-bit grayscale output
    \\  --transparent   keep the page background transparent (RGBA output)
    \\  --no-annots     don't draw annotations (form fields, stamps, comments)
    \\  --no-scripts    an XFA-only form: don't run its scripts before drawing it
    \\  --no-system-fonts
    \\                  an XFA-only form: draw characters no font of the PDF has as
    \\                  boxes instead of from the system's fonts (also
    \\                  PDFTOOLS_NO_SYSTEM_FONTS=1)
    \\  --fragments DIR an XFA-only form: read its template's fragments in other files
    \\                  (usehref="lib.xdp#...") under DIR, by default the PDF's directory
    \\  --password-env NAME, --password-file FILE
    \\                  the password from an environment variable or the first line of
    \\                  a file instead of --password PW, which other users can see in
    \\                  the process list and the shell keeps in its history
    \\
    \\Output is sRGB. Colours the PDF gives ICC profiles for are colour managed:
    \\ICCBased spaces, DefaultGray/RGB/CMYK resources, and device colours of
    \\the kind an output intent's profile describes (usually DeviceCMYK), with
    \\the rendering intent of ri, /RI or an image's /Intent.
    \\
    \\An XFA-only form (whose pages exist only in its XFA template; other viewers
    \\show a "Please wait..." page) is laid out and its pages are drawn, with its
    \\data and after the scripts that run when it opens. --pages counts those pages.
    \\Images the form names by file are read from the PDF's folder, never from the
    \\network.
    \\
    \\ImageMagick syntax works too: pdftools -density 150 in.pdf[0] page.png
;

/// Substitutes for fonts a PDF does not embed (the PDF.js standard fonts).
const std_fonts = assets.renderFonts();

const max_dpi = 4800;

pub const Job = struct {
    dpi: f64 = 72,
    gray: bool = false,
    /// null: transparent background (RGBA output).
    background: ?[3]u8 = .{ 255, 255, 255 },
    annotations: bool = true,
    level: u4 = 6,
};

/// One input document with the pages to render.
const Input = struct {
    doc: *pdf.Document,
    pages: []const u32,
};

/// An XFA-only form: its pages, laid out from the XFA template, in place
/// of its placeholder page (which is drawn when that fails).
fn drawXfa(ctx: *Ctx, doc: *pdf.Document, scripts: bool, path: []const u8) void {
    _ = forms_cli.drawXfaPages(ctx, doc, scripts, path) catch |err|
        ctx.warn("cannot lay out the XFA form ({s}); drawing its placeholder page", .{pdf.xfa.describe(err)});
}

pub fn run(ctx: *Ctx, args: []const []const u8) anyerror!void {
    var a = Args.init(args);
    var output: ?[]const u8 = null;
    var pages_spec: ?[]const u8 = null;
    var password: common.Secret = .{ .name = "--password", .aliases = &.{"--pw"} };
    var job: Job = .{};
    var scripts = true;
    while (try a.nextFlag(ctx.arena)) |f| {
        if (try password.take(ctx, &a, f)) continue;
        if (common.eql(f, "-o") or common.eql(f, "--output")) {
            output = try a.value(ctx, f);
        } else if (common.eql(f, "--pages") or common.eql(f, "-p") or common.eql(f, "--page")) {
            pages_spec = try a.value(ctx, f);
        } else if (common.eql(f, "--dpi") or common.eql(f, "-r") or common.eql(f, "--density") or common.eql(f, "--resolution")) {
            job.dpi = try a.number(ctx, f);
        } else if (common.eql(f, "--scale")) {
            job.dpi = 72 * try a.number(ctx, f);
        } else if (common.eql(f, "--gray") or common.eql(f, "--grey") or common.eql(f, "--grayscale")) {
            job.gray = true;
        } else if (common.eql(f, "--transparent") or common.eql(f, "--alpha")) {
            job.background = null;
        } else if (common.eql(f, "--no-annots") or common.eql(f, "--no-annotations")) {
            job.annotations = false;
        } else if (common.eql(f, "--no-scripts")) {
            scripts = false;
        } else if (common.eql(f, "--no-system-fonts")) {
            ctx.no_system_fonts = true;
        } else if (common.eql(f, "--fragments")) {
            try ctx.setFragments(try a.value(ctx, f));
        } else return ctx.fail("render: unknown option {s}\n{s}", .{ f, usage });
    }
    if (a.positional.items.len == 2 and output == null) output = a.positional.items[1];
    if (a.positional.items.len < 1 or a.positional.items.len > 2 or output == null) return ctx.fail("{s}", .{usage});
    if (!(job.dpi > 0) or job.dpi > max_dpi) return ctx.fail("render: resolution must be between 0 and {d} dpi", .{max_dpi});

    const doc = try ctx.openPdf(a.positional.items[0], password.value);
    defer doc.deinit();
    drawXfa(ctx, doc, scripts, a.positional.items[0]);
    const count = doc.pageCount() catch |err| return ctx.fail("render: cannot read the page tree: {s}", .{@errorName(err)});
    var pages: []const u32 = undefined;
    if (pages_spec) |spec| {
        const ranges = pdf.pagespec.parseList(ctx.arena, spec) catch
            return ctx.fail("render: invalid page range '{s}'", .{spec});
        pages = pdf.pagespec.resolveList(ctx.arena, ranges, count) catch |err|
            return ctx.fail("render: page range '{s}': {s} (document has {d} pages)", .{ spec, @errorName(err), count });
    } else {
        const all = try ctx.arena.alloc(u32, count);
        for (all, 0..) |*p, i| p.* = @intCast(i);
        pages = all;
    }
    if (pages.len == 0) return ctx.fail("render: no pages to render", .{});
    const out = output.?;
    if (common.eql(out, "-") and pages.len > 1) return ctx.fail("render: '-o -' writes one page; select it with --pages", .{});
    // Output names use 1-based page numbers.
    try renderPages(ctx, &.{.{ .doc = doc, .pages = pages }}, job, out, .page_number, 0);
}

const Numbering = enum {
    /// pdftools render: the page number in the document.
    page_number,
    /// ImageMagick: the index of the image in the output sequence.
    scene,
};

fn renderPages(ctx: *Ctx, inputs: []const Input, job: Job, out: []const u8, numbering: Numbering, first_scene: usize) !void {
    var total: usize = 0;
    for (inputs) |in| total += in.pages.len;
    const has_format = formatSpec(out) != null;
    var scene: usize = first_scene;
    for (inputs) |in| {
        var r = render.Renderer.init(ctx.gpa, in.doc, .{
            .scale = job.dpi / 72,
            .annotations = job.annotations,
            .background = job.background,
            .std_fonts = &std_fonts,
        });
        defer r.deinit();
        for (in.pages) |p| {
            defer scene += 1;
            const num = if (numbering == .page_number) @as(usize, p) + 1 else scene;
            const name = if (common.eql(out, "-"))
                "-"
            else if (has_format)
                try formatName(ctx.arena, out, num)
            else if (total > 1)
                try insertNumber(ctx.arena, out, num)
            else
                out;
            var bm = r.renderPage(p) catch |err| switch (err) {
                error.PageTooLarge => return ctx.fail("page {d} is too large to render at {d} dpi (limit 100 megapixels); use a lower --dpi", .{ p + 1, job.dpi }),
                error.OutOfMemory => return err,
                else => return ctx.fail("page {d}: {s}", .{ p + 1, @errorName(err) }),
            };
            defer bm.deinit(ctx.gpa);
            const png = try render.encodePng(ctx.gpa, &bm, .{ .dpi = job.dpi, .gray = job.gray, .alpha = job.background == null, .level = job.level });
            defer ctx.gpa.free(png);
            try ctx.writeOutput(name, png);
        }
        for (r.warnings.items) |w| ctx.warn("{s}", .{w});
    }
}

const Format = struct { start: usize, end: usize, width: usize, zero: bool };

/// The first printf-style %d (with optional 0 flag and width) in `name`.
fn formatSpec(name: []const u8) ?Format {
    var i: usize = 0;
    while (i < name.len) : (i += 1) {
        if (name[i] != '%') continue;
        var j = i + 1;
        if (j < name.len and name[j] == '%') {
            i = j;
            continue;
        }
        var zero = false;
        if (j < name.len and name[j] == '0') {
            zero = true;
            j += 1;
        }
        var width: usize = 0;
        while (j < name.len and std.ascii.isDigit(name[j]) and width < 100) : (j += 1) width = width * 10 + (name[j] - '0');
        if (j < name.len and name[j] == 'd') return .{ .start = i, .end = j + 1, .width = width, .zero = zero };
    }
    return null;
}

fn formatName(alloc: std.mem.Allocator, name: []const u8, num: usize) ![]const u8 {
    const f = formatSpec(name).?;
    var digits_buf: [24]u8 = undefined;
    const digits = std.fmt.bufPrint(&digits_buf, "{d}", .{num}) catch unreachable;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(alloc, name[0..f.start]);
    if (f.width > digits.len) try out.appendNTimes(alloc, if (f.zero) '0' else ' ', f.width - digits.len);
    try out.appendSlice(alloc, digits);
    try out.appendSlice(alloc, name[f.end..]);
    return out.toOwnedSlice(alloc);
}

/// out.png -> out-N.png (ImageMagick's naming for multi-image output).
fn insertNumber(alloc: std.mem.Allocator, name: []const u8, num: usize) ![]const u8 {
    const base = std.fs.path.basename(name);
    const dot = std.mem.lastIndexOfScalar(u8, base, '.');
    const cut = if (dot) |d| (if (d == 0) name.len else name.len - base.len + d) else name.len;
    return std.fmt.allocPrint(alloc, "{s}-{d}{s}", .{ name[0..cut], num, name[cut..] });
}

// ImageMagick `convert` with PDF input

/// Whether an ImageMagick-style command line renders a PDF: a PDF input
/// and an image output as the last argument (and no friendly `-o`).
pub fn wantsRaster(args: []const []const u8) bool {
    if (args.len < 2) return false;
    const out = args[args.len - 1];
    if (!isPngOutput(out) and !isOtherImageOutput(out)) return false;
    var pdf_input = false;
    for (args[0 .. args.len - 1]) |a| {
        if (common.eql(a, "-o") or std.mem.startsWith(u8, a, "--")) return false;
        if (isPdfInput(a)) pdf_input = true;
    }
    return pdf_input;
}

/// `in.pdf`, `in.pdf[0]`, `pdf:-`, `pdf:file`.
pub fn isPdfInput(arg: []const u8) bool {
    if (std.ascii.startsWithIgnoreCase(arg, "pdf:")) return true;
    return std.ascii.endsWithIgnoreCase(splitSelector(arg).path, ".pdf");
}

fn isPngOutput(spec: []const u8) bool {
    const prefixes = [_][]const u8{ "png:", "png8:", "png24:", "png32:", "png48:", "png64:", "png00:" };
    for (prefixes) |p| if (std.ascii.startsWithIgnoreCase(spec, p)) return true;
    return std.ascii.endsWithIgnoreCase(spec, ".png");
}

fn isOtherImageOutput(spec: []const u8) bool {
    const exts = [_][]const u8{ ".jpg", ".jpeg", ".gif", ".tif", ".tiff", ".bmp", ".webp", ".ppm", ".pgm", ".pnm" };
    for (exts) |e| if (std.ascii.endsWithIgnoreCase(spec, e)) return true;
    const prefixes = [_][]const u8{ "jpg:", "jpeg:", "gif:", "tif:", "tiff:", "bmp:", "webp:", "ppm:", "pgm:", "pnm:" };
    for (prefixes) |p| if (std.ascii.startsWithIgnoreCase(spec, p)) return true;
    return false;
}

/// ImageMagick-compatible PDF -> PNG: `convert [options] in.pdf[N]... out.png`.
pub fn runConvert(ctx: *Ctx, args: []const []const u8, one_arg: []const []const u8) anyerror!void {
    const out_spec = args[args.len - 1];
    if (!isPngOutput(out_spec)) {
        return ctx.fail("convert: only PNG output is supported for PDF input (got '{s}')", .{out_spec});
    }
    var job: Job = .{ .background = null };
    var density: f64 = 72;
    var units_cm = false;
    var alpha_off = false;
    var flatten = false;
    var bg: [3]u8 = .{ 255, 255, 255 };
    var bg_transparent = false;
    var first_scene: usize = 0;
    var inputs: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < args.len - 1) : (i += 1) {
        const arg = args[i];
        if (arg.len < 2 or (arg[0] != '-' and arg[0] != '+')) {
            try inputs.append(ctx.arena, arg);
            continue;
        }
        const plus = arg[0] == '+';
        const name = std.mem.trimStart(u8, arg, "-+");
        const val: ?[]const u8 = if (i + 1 < args.len - 1) args[i + 1] else null;
        if (common.eql(name, "density") or common.eql(name, "resample") or common.eql(name, "dpi") or common.eql(name, "r")) {
            if (plus) continue;
            const v = val orelse return ctx.fail("missing argument for option '{s}'", .{arg});
            i += 1;
            const first = if (std.mem.indexOfScalar(u8, v, 'x')) |x| v[0..x] else v;
            density = std.fmt.parseFloat(f64, first) catch return ctx.fail("invalid argument for option '{s}': {s}", .{ arg, v });
        } else if (common.eql(name, "units")) {
            if (plus) continue;
            const v = val orelse return ctx.fail("missing argument for option '{s}'", .{arg});
            i += 1;
            units_cm = std.ascii.eqlIgnoreCase(v, "PixelsPerCentimeter");
        } else if (common.eql(name, "alpha")) {
            if (plus) {
                alpha_off = true;
                continue;
            }
            const v = val orelse return ctx.fail("missing argument for option '{s}'", .{arg});
            i += 1;
            const eq = std.ascii.eqlIgnoreCase;
            if (eq(v, "off") or eq(v, "deactivate") or eq(v, "disable") or eq(v, "opaque")) {
                alpha_off = true;
            } else if (eq(v, "remove") or eq(v, "flatten") or eq(v, "background")) {
                flatten = true;
            } else if (eq(v, "on") or eq(v, "set") or eq(v, "activate")) {
                alpha_off = false;
                flatten = false;
            } else ctx.warn("ignoring unsupported -alpha {s}", .{v});
        } else if (common.eql(name, "background")) {
            if (plus) continue;
            const v = val orelse return ctx.fail("missing argument for option '{s}'", .{arg});
            i += 1;
            if (std.ascii.eqlIgnoreCase(v, "none") or std.ascii.eqlIgnoreCase(v, "transparent")) {
                bg_transparent = true;
            } else if (@import("convert.zig").parseColor(v)) |c| {
                bg = c;
                bg_transparent = false;
            } else ctx.warn("unrecognized colour '{s}', using white", .{v});
        } else if (common.eql(name, "flatten") or common.eql(name, "mosaic")) {
            if (!plus) flatten = true;
        } else if (common.eql(name, "layers")) {
            const v = val orelse return ctx.fail("missing argument for option '{s}'", .{arg});
            i += 1;
            if (std.ascii.eqlIgnoreCase(v, "flatten") or std.ascii.eqlIgnoreCase(v, "merge")) flatten = true;
        } else if (common.eql(name, "quality")) {
            const v = val orelse return ctx.fail("missing argument for option '{s}'", .{arg});
            i += 1;
            // PNG: the tens digit is the zlib compression level.
            const q = std.fmt.parseInt(u32, v, 10) catch return ctx.fail("invalid argument for option '-quality': {s}", .{v});
            job.level = @intCast(@min(9, q / 10));
        } else if (common.eql(name, "colorspace") or common.eql(name, "type")) {
            const v = val orelse return ctx.fail("missing argument for option '{s}'", .{arg});
            i += 1;
            if (std.ascii.startsWithIgnoreCase(v, "gray") or std.ascii.startsWithIgnoreCase(v, "grey")) {
                job.gray = true;
            } else if (std.ascii.eqlIgnoreCase(v, "sRGB") or std.ascii.eqlIgnoreCase(v, "RGB") or std.ascii.eqlIgnoreCase(v, "TrueColor") or std.ascii.eqlIgnoreCase(v, "TrueColorAlpha")) {
                job.gray = false;
            } else ctx.warn("ignoring option {s} {s}", .{ arg, v });
        } else if (common.eql(name, "scene")) {
            const v = val orelse return ctx.fail("missing argument for option '{s}'", .{arg});
            i += 1;
            first_scene = std.fmt.parseInt(usize, v, 10) catch return ctx.fail("invalid argument for option '-scene': {s}", .{v});
        } else if (common.eql(name, "quiet") or common.eql(name, "strip") or common.eql(name, "verbose") or
            common.eql(name, "antialias") or common.eql(name, "adjoin") or common.eql(name, "regard-warnings") or common.eql(name, "matte"))
        {
            // No effect on the rendering.
        } else {
            var n: usize = 0;
            if (common.eql(name, "set") or common.eql(name, "limit") or common.eql(name, "annotate")) n = 2;
            for (one_arg) |o| if (common.eql(o, name)) {
                n = 1;
            };
            if (i + n >= args.len - 1 and n > 0) return ctx.fail("missing argument for option '{s}'", .{arg});
            if (n == 0) ctx.warn("ignoring unsupported option {s}", .{arg}) else ctx.warn("ignoring unsupported option {s} {s}", .{ arg, args[i + 1] });
            i += n;
        }
    }
    if (inputs.items.len == 0) return ctx.fail("convert: no input files", .{});
    if (units_cm) density *= 2.54;
    if (!(density > 0) or density > max_dpi) return ctx.fail("convert: density must be between 0 and {d}", .{max_dpi});
    job.dpi = density;
    // ImageMagick renders PDFs with a transparent background; -alpha off,
    // -alpha remove and -flatten put the page on the background colour.
    if (alpha_off) job.background = .{ 255, 255, 255 };
    if (flatten and !bg_transparent) job.background = bg;

    var docs: std.ArrayList(Input) = .empty;
    defer for (docs.items) |in| in.doc.deinit();
    var stdin_used = false;
    for (inputs.items) |spec| {
        const sel = splitSelector(spec);
        var path = sel.path;
        if (std.ascii.startsWithIgnoreCase(path, "pdf:")) path = path[4..];
        if (path.len == 0) path = "-";
        if (common.eql(path, "-")) {
            if (stdin_used) return ctx.fail("convert: stdin can only be read once", .{});
            stdin_used = true;
        } else if (!std.ascii.endsWithIgnoreCase(path, ".pdf") and !std.ascii.endsWithIgnoreCase(path, ".ai")) {
            return ctx.fail("convert: '{s}': only PDF input can be converted to PNG", .{spec});
        }
        const bytes = try ctx.readInput(path);
        if (!std.mem.startsWith(u8, std.mem.trimStart(u8, bytes[0..@min(bytes.len, 1024)], "\x00\t\r\n "), "%PDF") and std.mem.indexOf(u8, bytes[0..@min(bytes.len, 1024)], "%PDF") == null) {
            return ctx.fail("convert: '{s}': not a PDF file", .{spec});
        }
        const doc = try ctx.openPdfBytes(bytes, spec, null);
        ctx.useFragments(doc, path);
        docs.append(ctx.arena, .{ .doc = doc, .pages = &.{} }) catch |err| {
            doc.deinit();
            return err;
        };
        drawXfa(ctx, doc, true, path);
        const count = doc.pageCount() catch |err| return ctx.fail("convert: '{s}': {s}", .{ spec, @errorName(err) });
        var pages: std.ArrayList(u32) = .empty;
        if (sel.selector) |s| {
            var it = std.mem.tokenizeScalar(u8, s, ',');
            while (it.next()) |tok| {
                const dash = std.mem.indexOfScalar(u8, tok, '-');
                const lo_s = if (dash) |d| tok[0..d] else tok;
                const hi_s = if (dash) |d| tok[d + 1 ..] else tok;
                const lo = std.fmt.parseInt(u32, lo_s, 10) catch return ctx.fail("convert: bad page selector in '{s}'", .{spec});
                const hi = std.fmt.parseInt(u32, hi_s, 10) catch return ctx.fail("convert: bad page selector in '{s}'", .{spec});
                if (lo >= count or hi >= count) return ctx.fail("convert: '{s}': page index out of range (document has {d} pages, numbered from 0)", .{ spec, count });
                var p = lo;
                while (true) {
                    try pages.append(ctx.arena, p);
                    if (p == hi) break;
                    if (lo < hi) p += 1 else p -= 1;
                }
            }
        } else {
            for (0..count) |p| try pages.append(ctx.arena, @intCast(p));
        }
        docs.items[docs.items.len - 1].pages = pages.items;
    }
    var out = out_spec;
    if (std.mem.indexOfScalar(u8, out, ':')) |c| if (c >= 3 and c <= 5) {
        out = out[c + 1 ..];
    };
    if (out.len == 0) out = "-";
    var total: usize = 0;
    for (docs.items) |d| total += d.pages.len;
    if (total == 0) return ctx.fail("convert: no pages to render", .{});
    if (common.eql(out, "-") and total > 1) return ctx.fail("convert: several pages can't be written to stdout; select one with in.pdf[N]", .{});
    try renderPages(ctx, docs.items, job, out, .scene, first_scene);
}

const Selector = struct { path: []const u8, selector: ?[]const u8 };

/// `file.pdf[0-2,5]` -> path and selector.
fn splitSelector(spec: []const u8) Selector {
    if (spec.len > 3 and spec[spec.len - 1] == ']') {
        if (std.mem.lastIndexOfScalar(u8, spec, '[')) |b| {
            const inner = spec[b + 1 .. spec.len - 1];
            var ok = inner.len > 0;
            for (inner) |ch| {
                if (!std.ascii.isDigit(ch) and ch != ',' and ch != '-') ok = false;
            }
            if (ok) return .{ .path = spec[0..b], .selector = inner };
        }
    }
    return .{ .path = spec, .selector = null };
}

test "output names" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqualStrings("out_7.png", try formatName(a, "out_%d.png", 7));
    try t.expectEqualStrings("p-007.png", try formatName(a, "p-%03d.png", 7));
    try t.expect(formatSpec("plain.png") == null);
    try t.expectEqualStrings("out-0.png", try insertNumber(a, "out.png", 0));
    try t.expectEqualStrings("dir.v2/out-12", try insertNumber(a, "dir.v2/out", 12));
    const s = splitSelector("in.pdf[0-2,5]");
    try t.expectEqualStrings("in.pdf", s.path);
    try t.expectEqualStrings("0-2,5", s.selector.?);
    try t.expect(splitSelector("in.pdf").selector == null);
    try t.expect(wantsRaster(&.{ "in.pdf", "out.png" }));
    try t.expect(wantsRaster(&.{ "-density", "150", "in.pdf", "png:-" }));
    try t.expect(!wantsRaster(&.{ "in.png", "out.pdf" }));
    try t.expect(!wantsRaster(&.{ "-o", "out.pdf", "a.png", "b.png" }));
    try t.expect(!wantsRaster(&.{ "a.png", "b.png" }));
    try t.expect(wantsRaster(&.{ "pdf:-[0]", "-flatten", "png:-" }));
}
