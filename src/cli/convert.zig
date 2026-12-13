//! CLI: image -> PDF conversion, ImageMagick `convert` compatible.
//!
//! Friendly form:
//!   pdftools convert a.png b.jpg scan.tif -o out.pdf [--page a4|letter|WxH[pt|in|mm|cm]]
//!                    [--margin L] [--dpi N] [--alpha-off] [--background COLOR] [--shrink-only]
//!
//! ImageMagick form (also accepted by plain `pdftools`):
//!   pdftools convert [options] input... output
//!   inputs: file (PNG, JPEG, GIF, BMP, TIFF), `-` (stdin), `png:-`, `jpg:file`, `file[0]`
//!   output: `file.pdf`, `pdf:file`, `pdf:-` / `-` (stdout)
//!   options: -alpha off|remove|on|set|..., -background COLOR, -flatten,
//!            -density N[xM], -units PixelsPerInch|PixelsPerCentimeter,
//!            -page Letter|A4|WxH[+X+Y]; everything else is ignored with a warning.
const std = @import("std");
const pdf = @import("pdf");
const common = @import("common.zig");
const Ctx = common.Ctx;
const image = pdf.image;
const render_cli = @import("render.zig");

pub const usage =
    \\usage: pdftools convert <image...> -o out.pdf [--page a4|letter|WxH[unit]] [--margin L]
    \\                        [--dpi N] [--alpha-off] [--background COLOR] [--shrink-only]
    \\       pdftools convert [ImageMagick options] <image...|-> <out.pdf|pdf:->
    \\
    \\Images: PNG (all types), JPEG, GIF (the first frame), BMP and TIFF (the first
    \\image). Without --page each page is the size of its image at the image
    \\resolution (72 dpi when the file has none).
    \\ImageMagick options understood: -alpha off|remove|on, -background C, -flatten,
    \\-density N, -units, -page Letter|A4|WxH[+X+Y]. Other options are ignored.
    \\
    \\PDF to PNG (pages are rendered, see 'pdftools help render'):
    \\       pdftools convert [-density N] [-background C -flatten] [-alpha off]
    \\                        [-colorspace Gray] [-quality Q] <in.pdf[N]|pdf:-> <out.png|out-%d.png>
    \\Pages are rendered at 72 dpi unless -density is given, on a transparent
    \\background unless -alpha off, -alpha remove or -flatten is given. Several
    \\pages are written as out-0.png, out-1.png, ... (or by the %d pattern).
;

const Settings = struct {
    alpha_off: bool = false,
    /// -alpha remove / -flatten: composite onto `background`.
    composite: bool = false,
    background: ?[3]u8 = .{ 255, 255, 255 },
    density: ?f64 = null,
    units_cm: bool = false,
    /// Friendly --page: points, fit + centre.
    page_size: ?[2]f64 = null,
    margin: f64 = 0,
    fit: image.ConvertOptions.Fit = .fit,
    /// ImageMagick -page geometry (pixels at the image resolution).
    im_page: ?ImPage = null,
};

const ImPage = struct {
    w: f64,
    h: f64,
    x: f64 = 0,
    y: f64 = 0,
};

/// ImageMagick options that take one argument (all others take none).
const one_arg = [_][]const u8{
    "affine",             "alpha-color",       "attenuate",         "authenticate",         "black-threshold",
    "blue-primary",       "blur",              "border",            "bordercolor",          "brightness-contrast",
    "caption",            "channel",           "channel-fx",        "charcoal",             "chop",
    "clip-path",          "clone",             "colorize",          "colors",               "colorspace",
    "comment",            "compose",           "compress",          "connected-components", "contrast-stretch",
    "crop",               "cycle",             "debug",             "define",               "delay",
    "delete",             "depth",             "deskew",            "direction",            "display",
    "dispose",            "dither",            "draw",              "edge",                 "emboss",
    "encoding",           "endian",            "evaluate-sequence", "extent",               "extract",
    "family",             "fill",              "filter",            "font",                 "format",
    "frame",              "fuzz",              "fx",                "gamma",                "gaussian-blur",
    "geometry",           "gravity",           "green-primary",     "implode",              "intent",
    "interlace",          "interline-spacing", "interpolate",       "interword-spacing",    "kerning",
    "kuwahara",           "label",             "lat",               "level",                "level-colors",
    "linear-stretch",     "liquid-rescale",    "log",               "loop",                 "map",
    "mask",               "matte-color",       "mattecolor",        "median",               "metric",
    "mode",               "modulate",          "morphology",        "motion-blur",          "opaque",
    "orient",             "paint",             "perceptible",       "pointsize",            "polaroid",
    "posterize",          "precision",         "preview",           "print",                "process",
    "profile",            "quality",           "quantize",          "radial-blur",          "raise",
    "random-threshold",   "red-primary",       "region",            "remap",                "resize",
    "roll",               "rotate",            "sample",            "sampling-factor",      "scale",
    "scene",              "seed",              "segment",           "selective-blur",       "sepia-tone",
    "shade",              "shadow",            "shave",             "sharpen",              "shear",
    "sigmoidal-contrast", "size",              "sketch",            "solarize",             "sparse-color",
    "splice",             "spread",            "statistic",         "stretch",              "stroke",
    "strokewidth",        "style",             "swap",              "swirl",                "texture",
    "threshold",          "thumbnail",         "tile",              "tile-offset",          "tint",
    "title",              "transparent",       "transparent-color", "treedepth",            "type",
    "undercolor",         "unsharp",           "vignette",          "virtual-pixel",        "wave",
    "weight",             "white-point",       "white-threshold",   "write",                "auto-threshold",
};

fn takesArgs(name: []const u8) usize {
    if (common.eql(name, "set") or common.eql(name, "limit") or common.eql(name, "annotate")) return 2;
    for (one_arg) |o| if (common.eql(o, name)) return 1;
    return 0;
}

pub fn run(ctx: *Ctx, args: []const []const u8) anyerror!void {
    // PDF in, PNG out: rendering (`pdftools -density 150 in.pdf out.png`).
    if (render_cli.wantsRaster(args)) return render_cli.runConvert(ctx, args, &one_arg);
    var s: Settings = .{};
    var inputs: std.ArrayList([]const u8) = .empty;
    var output: ?[]const u8 = null;
    var friendly_output = false;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        const nextVal = struct {
            fn f(c: *Ctx, as: []const []const u8, idx: *usize, flag: []const u8) ![]const u8 {
                if (std.mem.indexOfScalar(u8, flag, '=')) |eq| if (std.mem.startsWith(u8, flag, "--")) return flag[eq + 1 ..];
                if (idx.* + 1 >= as.len) return c.fail("missing value for {s}", .{flag});
                idx.* += 1;
                return as[idx.*];
            }
        }.f;
        if (arg.len < 2 or (arg[0] != '-' and arg[0] != '+')) {
            try inputs.append(ctx.arena, arg);
            continue;
        }
        // Friendly long options (also accept --opt=value).
        if (std.mem.startsWith(u8, arg, "--")) {
            const name = if (std.mem.indexOfScalar(u8, arg, '=')) |eq| arg[0..eq] else arg;
            if (common.eql(name, "--output")) {
                output = try nextVal(ctx, args, &i, arg);
                friendly_output = true;
            } else if (common.eql(name, "--page") or common.eql(name, "--paper") or common.eql(name, "--page-size")) {
                const v = try nextVal(ctx, args, &i, arg);
                s.page_size = parsePageSize(v) orelse return ctx.fail("convert: bad page size '{s}'", .{v});
            } else if (common.eql(name, "--margin")) {
                const v = try nextVal(ctx, args, &i, arg);
                s.margin = common.parseLength(v) orelse return ctx.fail("convert: bad margin '{s}'", .{v});
            } else if (common.eql(name, "--dpi") or common.eql(name, "--density")) {
                const v = try nextVal(ctx, args, &i, arg);
                s.density = parseDensity(v) orelse return ctx.fail("convert: bad dpi '{s}'", .{v});
            } else if (common.eql(name, "--alpha-off") or common.eql(name, "--no-alpha")) {
                s.alpha_off = true;
            } else if (common.eql(name, "--alpha")) {
                const v = try nextVal(ctx, args, &i, arg);
                try applyAlpha(ctx, &s, v);
            } else if (common.eql(name, "--background")) {
                const v = try nextVal(ctx, args, &i, arg);
                s.background = parseColor(v) orelse return ctx.fail("convert: bad colour '{s}'", .{v});
                s.composite = s.background != null;
            } else if (common.eql(name, "--flatten")) {
                s.composite = true;
            } else if (common.eql(name, "--shrink-only")) {
                s.fit = .shrink;
            } else {
                return ctx.fail("convert: unknown option {s}\n{s}", .{ arg, usage });
            }
            continue;
        }
        if (common.eql(arg, "-o")) {
            output = try nextVal(ctx, args, &i, arg);
            friendly_output = true;
            continue;
        }
        // ImageMagick-style single-dash (or +) options.
        const plus = arg[0] == '+';
        const name = arg[1..];
        if (common.eql(name, "alpha") or common.eql(name, "matte")) {
            if (plus or common.eql(name, "matte")) {
                if (plus) s.alpha_off = true;
                continue;
            }
            try applyAlpha(ctx, &s, try nextVal(ctx, args, &i, arg));
        } else if (common.eql(name, "background")) {
            if (plus) continue;
            const v = try nextVal(ctx, args, &i, arg);
            s.background = parseColor(v) orelse blk: {
                if (isTransparentName(v)) break :blk null;
                ctx.warn("unrecognized colour '{s}', using white", .{v});
                break :blk .{ 255, 255, 255 };
            };
        } else if (common.eql(name, "flatten") or common.eql(name, "mosaic")) {
            if (!plus) s.composite = true;
        } else if (common.eql(name, "layers")) {
            const v = try nextVal(ctx, args, &i, arg);
            if (std.ascii.eqlIgnoreCase(v, "flatten") or std.ascii.eqlIgnoreCase(v, "merge") or std.ascii.eqlIgnoreCase(v, "mosaic")) {
                s.composite = true;
            } else ctx.warn("ignoring option {s} {s}", .{ arg, v });
        } else if (common.eql(name, "density") or common.eql(name, "resample")) {
            if (plus) {
                s.density = null;
                continue;
            }
            const v = try nextVal(ctx, args, &i, arg);
            s.density = parseDensity(v) orelse return ctx.fail("invalid argument for option '{s}': {s}", .{ arg, v });
            if (common.eql(name, "resample")) ctx.warn("-resample: pixels are kept, only the resolution changes", .{});
        } else if (common.eql(name, "units")) {
            if (plus) continue;
            const v = try nextVal(ctx, args, &i, arg);
            s.units_cm = std.ascii.eqlIgnoreCase(v, "PixelsPerCentimeter");
        } else if (common.eql(name, "page")) {
            if (plus) {
                s.im_page = null;
                continue;
            }
            const v = try nextVal(ctx, args, &i, arg);
            s.im_page = parseImPage(v) orelse return ctx.fail("invalid argument for option '-page': {s}", .{v});
        } else if (common.eql(name, "quiet") or common.eql(name, "strip") or common.eql(name, "verbose") or
            common.eql(name, "adjoin") or common.eql(name, "regard-warnings"))
        {
            // harmless, no effect on PDF output
        } else {
            const n = takesArgs(name);
            if (i + n >= args.len) return ctx.fail("missing argument for option '{s}'", .{arg});
            if (n == 0) ctx.warn("ignoring unsupported option {s}", .{arg}) else ctx.warn("ignoring unsupported option {s} {s}", .{ arg, args[i + 1] });
            i += n;
        }
    }

    if (!friendly_output) {
        if (inputs.items.len < 2) return ctx.fail("{s}", .{usage});
        output = inputs.pop();
    }
    if (inputs.items.len == 0) return ctx.fail("convert: no input images\n{s}", .{usage});
    const out_path = try outputPath(ctx, output.?);

    var density = s.density;
    if (density) |d| if (s.units_cm) {
        density = d * 2.54;
    };

    const doc = try pdf.Document.create(ctx.gpa);
    defer doc.deinit();
    doc.version = .{ .major = 1, .minor = 3 };
    var refs: std.ArrayList(pdf.Ref) = .empty;
    var stdin_used = false;

    for (inputs.items) |spec| {
        const path = inputPath(spec);
        if (common.eql(path, "-")) {
            if (stdin_used) return ctx.fail("convert: stdin can only be read once", .{});
            stdin_used = true;
        }
        const bytes = try ctx.readInput(path);
        if (bytes.len == 0) return ctx.fail("convert: '{s}': empty input", .{spec});
        const bg: ?[3]u8 = if (s.composite and !s.alpha_off) s.background else null;
        const img = image.embedImage(doc, bytes, .{ .alpha_off = s.alpha_off, .background = bg }) catch |err| switch (err) {
            error.UnsupportedImageFormat => return ctx.fail("convert: '{s}': unsupported image format (PNG, JPEG, GIF, BMP and TIFF are supported)", .{spec}),
            error.InvalidImage => return ctx.fail("convert: '{s}': corrupt or invalid image", .{spec}),
            error.ImageTooLarge => return ctx.fail("convert: '{s}': image too large", .{spec}),
            else => return err,
        };
        const size = img.sizePoints(density);
        var media: [2]f64 = undefined;
        var place: [4]f64 = undefined;
        if (s.page_size) |ps| {
            media = ps;
            place = image.fitRect(ps, s.margin, size, s.fit);
        } else if (s.im_page) |pg| {
            // ImageMagick: the page geometry is in pixels at the image
            // resolution; images larger than the page are shrunk to fit,
            // and placed at the page offset (in points, unscaled) from the
            // bottom-left corner.
            const rx = density orelse img.dpi_x;
            const ry = density orelse img.dpi_y;
            const iw: f64 = @floatFromInt(img.width);
            const ih: f64 = @floatFromInt(img.height);
            const sc = @min(1.0, @min(pg.w / iw, pg.h / ih));
            media = .{ pg.w * 72 / rx, pg.h * 72 / ry };
            place = .{ pg.x, pg.y, iw * sc * 72 / rx, ih * sc * 72 / ry };
        } else {
            media = .{ size[0] + 2 * s.margin, size[1] + 2 * s.margin };
            place = .{ s.margin, s.margin, size[0], size[1] };
        }
        try refs.append(ctx.arena, try image.addImagePage(doc, img, media, place));
    }
    try doc.setPages(refs.items);
    try ctx.savePdf(doc, out_path, .{});
}

fn applyAlpha(ctx: *Ctx, s: *Settings, v: []const u8) !void {
    const eq = std.ascii.eqlIgnoreCase;
    if (eq(v, "off") or eq(v, "deactivate") or eq(v, "disable") or eq(v, "opaque")) {
        s.alpha_off = true;
        s.composite = false;
    } else if (eq(v, "remove") or eq(v, "flatten") or eq(v, "background")) {
        s.alpha_off = false;
        s.composite = true;
        if (s.background == null) s.background = .{ 255, 255, 255 };
    } else if (eq(v, "on") or eq(v, "set") or eq(v, "activate") or eq(v, "associate") or eq(v, "disassociate") or eq(v, "discrete")) {
        s.alpha_off = false;
    } else {
        ctx.warn("ignoring unsupported -alpha {s}", .{v});
    }
}

/// Strip ImageMagick format prefixes (`png:`) and frame selectors (`[0]`).
fn inputPath(spec: []const u8) []const u8 {
    var p = spec;
    if (std.mem.indexOfScalar(u8, p, ':')) |c| {
        // Only short alphanumeric prefixes are formats (not "C:\..." drive letters).
        if (c >= 2 and c <= 5) {
            var all_alnum = true;
            for (p[0..c]) |ch| {
                if (!std.ascii.isAlphanumeric(ch)) all_alnum = false;
            }
            if (all_alnum) p = p[c + 1 ..];
        }
    }
    if (p.len > 3 and p[p.len - 1] == ']') {
        if (std.mem.lastIndexOfScalar(u8, p, '[')) |b| {
            var digits = true;
            for (p[b + 1 .. p.len - 1]) |ch| {
                if (!std.ascii.isDigit(ch) and ch != ',' and ch != '-') digits = false;
            }
            if (digits) p = p[0..b];
        }
    }
    return p;
}

fn outputPath(ctx: *Ctx, spec: []const u8) ![]const u8 {
    if (common.eql(spec, "-")) return "-";
    if (std.ascii.startsWithIgnoreCase(spec, "pdf:")) {
        const rest = spec[4..];
        return if (rest.len == 0) "-" else rest;
    }
    if (std.mem.indexOfScalar(u8, spec, ':')) |c| if (c >= 2 and c <= 5) {
        return ctx.fail("convert: only PDF output is supported (got '{s}')", .{spec});
    };
    const ext = std.fs.path.extension(spec);
    if (ext.len > 0 and !std.ascii.eqlIgnoreCase(ext, ".pdf")) {
        return ctx.fail("convert: only PDF output is supported (got '{s}')", .{spec});
    }
    return spec;
}

fn isTransparentName(v: []const u8) bool {
    return std.ascii.eqlIgnoreCase(v, "none") or std.ascii.eqlIgnoreCase(v, "transparent");
}

/// Colour names, #RGB, #RRGGBB, #RRGGBBAA, rgb(r,g,b), rgba(...), gray(N).
/// Returns null for "none"/"transparent" and unknown colours.
pub fn parseColor(text: []const u8) ?[3]u8 {
    const t = std.mem.trim(u8, text, " \t\"'");
    const names = [_]struct { []const u8, [3]u8 }{
        .{ "white", .{ 255, 255, 255 } }, .{ "black", .{ 0, 0, 0 } },
        .{ "red", .{ 255, 0, 0 } },       .{ "green", .{ 0, 128, 0 } },
        .{ "lime", .{ 0, 255, 0 } },      .{ "blue", .{ 0, 0, 255 } },
        .{ "yellow", .{ 255, 255, 0 } },  .{ "cyan", .{ 0, 255, 255 } },
        .{ "magenta", .{ 255, 0, 255 } }, .{ "gray", .{ 190, 190, 190 } },
        .{ "grey", .{ 190, 190, 190 } },  .{ "silver", .{ 192, 192, 192 } },
        .{ "orange", .{ 255, 165, 0 } },  .{ "navy", .{ 0, 0, 128 } },
        .{ "ivory", .{ 255, 255, 240 } }, .{ "snow", .{ 255, 250, 250 } },
    };
    for (names) |n| if (std.ascii.eqlIgnoreCase(t, n[0])) return n[1];
    if (t.len > 1 and t[0] == '#') {
        const hex = t[1..];
        const hv = struct {
            fn f(s: []const u8) ?u8 {
                return std.fmt.parseInt(u8, s, 16) catch null;
            }
        }.f;
        switch (hex.len) {
            3, 4 => {
                var out: [3]u8 = undefined;
                for (0..3) |k| out[k] = (hv(hex[k .. k + 1]) orelse return null) * 17;
                return out;
            },
            6, 8 => {
                var out: [3]u8 = undefined;
                for (0..3) |k| out[k] = hv(hex[k * 2 .. k * 2 + 2]) orelse return null;
                return out;
            },
            12, 16 => {
                var out: [3]u8 = undefined;
                for (0..3) |k| out[k] = hv(hex[k * 4 .. k * 4 + 2]) orelse return null;
                return out;
            },
            else => return null,
        }
    }
    const lower_starts = struct {
        fn f(s: []const u8, p: []const u8) bool {
            return std.ascii.startsWithIgnoreCase(s, p);
        }
    }.f;
    if ((lower_starts(t, "rgb(") or lower_starts(t, "rgba(") or lower_starts(t, "srgb(") or lower_starts(t, "srgba(")) and t[t.len - 1] == ')') {
        const open = std.mem.indexOfScalar(u8, t, '(').?;
        var it = std.mem.tokenizeAny(u8, t[open + 1 .. t.len - 1], ", ");
        var out: [3]u8 = undefined;
        for (0..3) |k| {
            const comp = it.next() orelse return null;
            out[k] = parseComponent(comp) orelse return null;
        }
        return out;
    }
    if ((lower_starts(t, "gray(") or lower_starts(t, "grey(")) and t[t.len - 1] == ')') {
        const v = parseComponent(t[5 .. t.len - 1]) orelse return null;
        return .{ v, v, v };
    }
    if (std.ascii.startsWithIgnoreCase(t, "gray") or std.ascii.startsWithIgnoreCase(t, "grey")) {
        // X11 grayN (0..100)
        const n = std.fmt.parseInt(u8, t[4..], 10) catch return null;
        if (n > 100) return null;
        const v: u8 = @intCast((@as(u32, n) * 255 + 50) / 100);
        return .{ v, v, v };
    }
    return null;
}

fn parseComponent(c: []const u8) ?u8 {
    const s = std.mem.trim(u8, c, " ");
    if (s.len > 0 and s[s.len - 1] == '%') {
        const f = std.fmt.parseFloat(f64, s[0 .. s.len - 1]) catch return null;
        return @intFromFloat(std.math.clamp(@round(f * 2.55), 0, 255));
    }
    const f = std.fmt.parseFloat(f64, s) catch return null;
    return @intFromFloat(std.math.clamp(@round(f), 0, 255));
}

fn parseDensity(v: []const u8) ?f64 {
    const first = if (std.mem.indexOfScalar(u8, v, 'x')) |x| v[0..x] else v;
    const d = std.fmt.parseFloat(f64, first) catch return null;
    if (!(d > 0) or d > 1e6) return null;
    return d;
}

const Paper = struct { []const u8, f64, f64 };

/// ImageMagick's page size table (points).
const papers = [_]Paper{
    .{ "letter", 612, 792 },     .{ "legal", 612, 1008 },    .{ "tabloid", 792, 1224 },
    .{ "ledger", 1224, 792 },    .{ "executive", 540, 720 }, .{ "statement", 396, 612 },
    .{ "halfletter", 396, 612 }, .{ "folio", 612, 936 },     .{ "quarto", 610, 780 },
    .{ "a0", 2384, 3370 },       .{ "a1", 1684, 2384 },      .{ "a2", 1191, 1684 },
    .{ "a3", 842, 1191 },        .{ "a4", 595, 842 },        .{ "a5", 420, 595 },
    .{ "a6", 297, 420 },         .{ "a7", 210, 297 },        .{ "a8", 148, 210 },
    .{ "a9", 105, 148 },         .{ "a10", 73, 105 },        .{ "b0", 2836, 4008 },
    .{ "b1", 2004, 2836 },       .{ "b2", 1417, 2004 },      .{ "b3", 1000, 1417 },
    .{ "b4", 708, 1000 },        .{ "b5", 498, 708 },        .{ "c4", 649, 918 },
    .{ "c5", 459, 649 },         .{ "c6", 323, 459 },        .{ "11x17", 792, 1224 },
};

fn findPaper(name: []const u8) ?[2]f64 {
    var n = name;
    if (std.ascii.endsWithIgnoreCase(n, "paper")) n = n[0 .. n.len - 5];
    for (papers) |p| if (std.ascii.eqlIgnoreCase(n, p[0])) return .{ p[1], p[2] };
    return null;
}

/// Friendly page size: paper name (optionally with "-landscape"), or
/// WxH with an optional unit (pt, in, mm, cm; default pt).
fn parsePageSize(v: []const u8) ?[2]f64 {
    var t = v;
    var landscape = false;
    for ([_][]const u8{ "-landscape", ":landscape", "landscape" }) |suf| {
        if (std.ascii.endsWithIgnoreCase(t, suf) and t.len > suf.len) {
            t = t[0 .. t.len - suf.len];
            landscape = true;
            break;
        }
    }
    if (findPaper(t)) |p| return if (landscape) .{ p[1], p[0] } else p;
    const xi = std.mem.indexOfAny(u8, t, "xX") orelse return null;
    const wt = std.mem.trim(u8, t[0..xi], " ");
    const ht = std.mem.trim(u8, t[xi + 1 ..], " ");
    const h = common.parseLength(ht) orelse return null;
    // A unit written once at the end applies to both ("210x297mm").
    const w = if (std.fmt.parseFloat(f64, wt)) |bare| blk: {
        var e = ht.len;
        while (e > 0 and std.ascii.isAlphabetic(ht[e - 1])) e -= 1;
        const num_h = std.fmt.parseFloat(f64, ht[0..e]) catch break :blk bare;
        break :blk if (num_h != 0) bare * (h / num_h) else bare;
    } else |_| common.parseLength(wt) orelse return null;
    if (!(w > 0 and h > 0)) return null;
    return if (landscape) .{ h, w } else .{ w, h };
}

/// ImageMagick -page: paper name or WxH[+X+Y] (pixels), with optional
/// trailing flags (!, >, <, ^) that we ignore.
fn parseImPage(v: []const u8) ?ImPage {
    var t = std.mem.trimEnd(u8, v, "!<>^%");
    // +X+Y offsets
    var x: f64 = 0;
    var y: f64 = 0;
    if (std.mem.indexOfAny(u8, t, "+-")) |off| {
        const offs = t[off..];
        t = t[0..off];
        var k: usize = 0;
        var vals: [2]f64 = .{ 0, 0 };
        var n: usize = 0;
        while (k < offs.len and n < 2) {
            const sign: f64 = if (offs[k] == '-') -1 else 1;
            k += 1;
            const st = k;
            while (k < offs.len and offs[k] != '+' and offs[k] != '-') k += 1;
            vals[n] = sign * (std.fmt.parseFloat(f64, offs[st..k]) catch return null);
            n += 1;
        }
        x = vals[0];
        y = vals[1];
    }
    if (findPaper(t)) |p| return .{ .w = p[0], .h = p[1], .x = x, .y = y };
    const xi = std.mem.indexOfAny(u8, t, "xX") orelse return null;
    const w = std.fmt.parseFloat(f64, t[0..xi]) catch return null;
    const h = std.fmt.parseFloat(f64, t[xi + 1 ..]) catch return null;
    if (!(w > 0 and h > 0)) return null;
    return .{ .w = w, .h = h, .x = x, .y = y };
}

test "convert option parsing helpers" {
    try std.testing.expectEqual([3]u8{ 255, 255, 255 }, parseColor("white").?);
    try std.testing.expectEqual([3]u8{ 0x11, 0x22, 0x33 }, parseColor("#123").?);
    try std.testing.expectEqual([3]u8{ 0x12, 0x34, 0x56 }, parseColor("#123456").?);
    try std.testing.expectEqual([3]u8{ 10, 20, 30 }, parseColor("rgb(10,20,30)").?);
    try std.testing.expect(parseColor("none") == null);
    try std.testing.expectEqual([2]f64{ 595, 842 }, parsePageSize("A4").?);
    try std.testing.expectEqual([2]f64{ 792, 612 }, parsePageSize("letter-landscape").?);
    const mm = parsePageSize("210x297mm").?;
    try std.testing.expectApproxEqAbs(@as(f64, 595.2756), mm[0], 1e-3);
    try std.testing.expectApproxEqAbs(@as(f64, 841.8898), mm[1], 1e-3);
    try std.testing.expectEqual([2]f64{ 144, 72 }, parsePageSize("2inx1in").?);
    const pg = parseImPage("200x100+10+20").?;
    try std.testing.expectEqual(@as(f64, 200), pg.w);
    try std.testing.expectEqual(@as(f64, 20), pg.y);
    try std.testing.expectEqual(@as(f64, 595), parseImPage("A4").?.w);
    try std.testing.expectEqualStrings("-", inputPath("png:-"));
    try std.testing.expectEqualStrings("a.png", inputPath("a.png[0]"));
    try std.testing.expectEqual(@as(usize, 1), takesArgs("quality"));
    try std.testing.expectEqual(@as(usize, 0), takesArgs("auto-orient"));
}
