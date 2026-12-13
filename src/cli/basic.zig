//! CLI: general document commands.
const std = @import("std");
const pdf = @import("pdf");
const common = @import("common.zig");
const Ctx = common.Ctx;
const Args = common.Args;
const pdftk = @import("pdftk.zig");

pub const info_usage = "usage: pdftools info <in.pdf> [--password PW] [--json]\n" ++ common.password_help;
pub const merge_usage =
    \\usage: pdftools merge -o out.pdf <in.pdf>[:RANGES] ...
    \\  RANGES: comma list of pdftk-style ranges, e.g. a.pdf:1-3,5east b.pdf c.pdf:r1
;
pub const split_usage =
    \\usage: pdftools split <in.pdf> [-o pattern_%03d.pdf] [--every N | --ranges '1-3;4-end']
;
pub const pages_usage =
    \\usage: pdftools pages <in.pdf> <RANGES>... -o out.pdf
    \\  e.g. pages in.pdf 3-1,5-endodd,2left -o out.pdf   (reorder, delete, duplicate, rotate)
;
pub const rotate_usage =
    \\usage: pdftools rotate <in.pdf> <90|180|270|-90> [--pages RANGES] [--absolute] -o out.pdf
;
pub const stamp_usage =
    \\usage: pdftools stamp <in.pdf> <stamp.pdf|image> -o out.pdf
    \\         [--pages RANGES] [--multi] [--rect 'x y w h'] [--stretch] [--alpha-off]
    \\An image is a PNG, JPEG, GIF, BMP or TIFF file.
;
pub const background_usage =
    \\usage: pdftools background <in.pdf> <bg.pdf|image> -o out.pdf
    \\         [--pages RANGES] [--multi] [--rect 'x y w h'] [--stretch] [--alpha-off]
    \\An image is a PNG, JPEG, GIF, BMP or TIFF file.
;
pub const meta_usage =
    \\usage: pdftools meta <in.pdf>                         (print info, bookmarks, labels)
    \\       pdftools meta <in.pdf> --set Key=Value ... -o out.pdf   (empty value removes)
    \\       pdftools meta <in.pdf> --update data.txt -o out.pdf     (pdftk update_info format)
;
pub const attach_usage =
    \\usage: pdftools attach <in.pdf> <file...> -o out.pdf [--page N] [--description TEXT]
;
pub const unpack_usage =
    \\usage: pdftools unpack <in.pdf> [-d dir] [--list] [--force] [--password PW]
    \\  writes the attached files into dir (default: the current directory) under their
    \\  own names, without their folders; --list only lists them. A file that exists
    \\  already is not replaced (nothing is written then) unless --force (-f) is given;
    \\  a symlink in the way is replaced, never written through
    \\
++ common.password_help;
pub const compress_usage = "usage: pdftools compress <in.pdf> -o out.pdf";
pub const uncompress_usage = "usage: pdftools uncompress <in.pdf> -o out.pdf";
pub const encrypt_usage =
    \\usage: pdftools encrypt <in.pdf> -o out.pdf [--user PW] [--owner PW]
    \\         [--method aes256|aes128|rc4-128|rc4-40] [--allow print,copy,...] [--keep-metadata-clear]
    \\  --user PW, --owner PW: the new user password (needed to open the file) and owner
    \\  password (needed to change its permissions); --user-env NAME, --user-file FILE,
    \\  --owner-env NAME and --owner-file FILE take them from an environment variable or
    \\  the first line of a file instead, out of the process list and shell history
    \\  method (default aes256): AES-256, AES-128, or RC4 with 128 or 40 bits (weak)
    \\  permissions (default all): print, print-low, modify, copy, annotate, fill, accessibility, assemble, all, none
;
pub const decrypt_usage = "usage: pdftools decrypt <in.pdf> --password PW -o out.pdf\n" ++ common.password_help;

pub fn runInfo(ctx: *Ctx, args: []const []const u8) anyerror!void {
    var a = Args.init(args);
    var password = passwordOption();
    while (try a.nextFlag(ctx.arena)) |f| {
        if (try password.take(ctx, &a, f)) continue;
        return ctx.fail("info: unknown option {s}", .{f});
    }
    if (a.positional.items.len != 1) return ctx.fail("{s}", .{info_usage});
    const doc = try ctx.openPdf(a.positional.items[0], password.value);
    defer doc.deinit();
    const w = ctx.stdout;
    try w.print("Version: {d}.{d}\n", .{ doc.version.major, doc.version.minor });
    try w.print("Pages: {d}\n", .{try doc.pageCount()});
    try w.print("Objects: {d}\n", .{doc.objectCount()});
    try w.print("Encrypted: {s}\n", .{if (doc.isEncrypted()) "yes" else "no"});
    if (doc.repaired) try w.writeAll("Repaired: yes (cross-reference table was damaged)\n");
    if (try doc.info()) |info| {
        for (info.entries.items) |e| {
            const v = try doc.resolve(e.value);
            if (v.asString()) |s| {
                const u = try pdf.textstr.toUtf8(ctx.arena, s);
                try w.print("{s}: {s}\n", .{ e.key, u });
            }
        }
    }
    const pages = try doc.pages();
    for (pages, 0..) |_, i| {
        const pd = try doc.pageDict(i);
        const mb = try doc.pageMediaBox(pd);
        const rot = try doc.pageRotation(pd);
        try w.print("Page {d}: {d:.2} x {d:.2} pt", .{ i + 1, mb[2] - mb[0], mb[3] - mb[1] });
        if (rot != 0) try w.print(", rotated {d}", .{rot});
        try w.writeByte('\n');
        if (i >= 49 and pages.len > 60) {
            try w.print("... ({d} more pages)\n", .{pages.len - i - 1});
            break;
        }
    }
}

fn rewrite(ctx: *Ctx, args: []const []const u8, opts: pdf.SaveOptions, usage: []const u8) !void {
    var a = Args.init(args);
    var output: ?[]const u8 = null;
    var password = passwordOption();
    while (try a.nextFlag(ctx.arena)) |f| {
        if (try password.take(ctx, &a, f)) continue;
        if (isOutputFlag(f)) output = try a.value(ctx, f) else return ctx.fail("unknown option {s}", .{f});
    }
    if (a.positional.items.len != 1 or output == null) return ctx.fail("{s}", .{usage});
    const doc = try ctx.openPdf(a.positional.items[0], password.value);
    defer doc.deinit();
    try ctx.savePdf(doc, output.?, opts);
}

pub fn runCompress(ctx: *Ctx, args: []const []const u8) anyerror!void {
    return rewrite(ctx, args, .{ .compress = true, .object_streams = true, .flate_level = .best }, compress_usage);
}
pub fn runUncompress(ctx: *Ctx, args: []const []const u8) anyerror!void {
    return rewrite(ctx, args, .{ .uncompress = true, .compress = false }, uncompress_usage);
}

/// Parse comma-separated pdftk-style ranges for one document into
/// selections (with per-range rotation).
fn rangeSelections(ctx: *Ctx, doc: *pdf.Document, input: usize, spec: []const u8, out: *std.ArrayList(pdf.ops.PageSel)) !void {
    const a = ctx.arena;
    const n = try doc.pageCount();
    const ranges = pdf.pagespec.parseList(a, spec) catch return ctx.fail("invalid page ranges '{s}'", .{spec});
    if (ranges.len == 0) return ctx.fail("empty page range '{s}'", .{spec});
    for (ranges) |r| {
        if (r.handle != null) return ctx.fail("handles are not used here ('{s}'); use 'pdftools pdftk' for handle syntax", .{spec});
        const idx = r.resolve(a, n) catch return ctx.fail("page range '{s}' is out of range (document has {d} pages)", .{ spec, n });
        for (idx) |p| try out.append(a, .{ .input = input, .page = p, .rotation = r.rotation });
    }
}

fn pageIndices(ctx: *Ctx, doc: *pdf.Document, spec: ?[]const u8) ![]u32 {
    const a = ctx.arena;
    const n = try doc.pageCount();
    const text = spec orelse {
        const all = try a.alloc(u32, n);
        for (all, 0..) |*v, i| v.* = @intCast(i);
        return all;
    };
    const ranges = pdf.pagespec.parseList(a, text) catch return ctx.fail("invalid page ranges '{s}'", .{text});
    return pdf.pagespec.resolveList(a, ranges, n) catch ctx.fail("page range '{s}' is out of range (document has {d} pages)", .{ text, n });
}

fn isOutputFlag(f: []const u8) bool {
    return common.eql(f, "-o") or common.eql(f, "--output");
}

/// --password PW (-p PW), --password-env NAME or --password-file FILE:
/// the password of an encrypted input.
fn passwordOption() common.Secret {
    return .{ .name = "--password", .aliases = &.{"-p"} };
}

/// `file.pdf:1-3,5` -> ("file.pdf", "1-3,5"); a suffix that does not parse
/// as page ranges is kept as part of the file name.
fn splitFileRanges(ctx: *Ctx, arg: []const u8) struct { []const u8, ?[]const u8 } {
    const colon = std.mem.lastIndexOfScalar(u8, arg, ':') orelse return .{ arg, null };
    const suffix = arg[colon + 1 ..];
    if (suffix.len == 0) return .{ arg, null };
    _ = pdf.pagespec.parseList(ctx.arena, suffix) catch return .{ arg, null };
    return .{ arg[0..colon], suffix };
}

// merge / split / pages / rotate

pub fn runMerge(ctx: *Ctx, args: []const []const u8) anyerror!void {
    var a = Args.init(args);
    var output: ?[]const u8 = null;
    var password = passwordOption();
    while (try a.nextFlag(ctx.arena)) |f| {
        if (try password.take(ctx, &a, f)) continue;
        if (isOutputFlag(f)) output = try a.value(ctx, f) else return ctx.fail("merge: unknown option {s}", .{f});
    }
    if (a.positional.items.len == 0 or output == null) return ctx.fail("{s}", .{merge_usage});
    var docs: std.ArrayList(*pdf.Document) = .empty;
    defer for (docs.items) |d| d.deinit();
    var sels: std.ArrayList(pdf.ops.PageSel) = .empty;
    for (a.positional.items) |arg| {
        const file, const ranges = splitFileRanges(ctx, arg);
        const doc = try ctx.openPdf(file, password.value);
        try docs.append(ctx.arena, doc);
        const k = docs.items.len - 1;
        if (ranges) |r| {
            try rangeSelections(ctx, doc, k, r, &sels);
        } else for (0..try doc.pageCount()) |p| try sels.append(ctx.arena, .{ .input = k, .page = @intCast(p) });
    }
    const out = pdf.ops.assemble(ctx.gpa, docs.items, sels.items) catch |err| return ctx.fail("merge failed: {s}", .{@errorName(err)});
    defer out.deinit();
    try ctx.savePdf(out, output.?, .{});
}

pub fn runSplit(ctx: *Ctx, args: []const []const u8) anyerror!void {
    var a = Args.init(args);
    var pattern: ?[]const u8 = null;
    var password = passwordOption();
    var every: usize = 1;
    var ranges: ?[]const u8 = null;
    while (try a.nextFlag(ctx.arena)) |f| {
        if (try password.take(ctx, &a, f)) continue;
        if (isOutputFlag(f)) {
            pattern = try a.value(ctx, f);
        } else if (common.eql(f, "--every") or common.eql(f, "-n")) {
            const v = try a.number(ctx, f);
            if (!(v >= 1)) return ctx.fail("--every must be at least 1", .{});
            every = std.math.lossyCast(usize, v);
        } else if (common.eql(f, "--ranges")) {
            ranges = try a.value(ctx, f);
        } else return ctx.fail("split: unknown option {s}", .{f});
    }
    if (a.positional.items.len != 1) return ctx.fail("{s}", .{split_usage});
    const in_path = a.positional.items[0];
    const doc = try ctx.openPdf(in_path, password.value);
    defer doc.deinit();
    const n = try doc.pageCount();
    const pat = pattern orelse try std.fmt.allocPrint(ctx.arena, "{s}_%03d.pdf", .{std.fs.path.stem(in_path)});
    try pdftk.checkPattern(ctx, pat);

    // Each part is a list of page selections.
    var parts: std.ArrayList([]pdf.ops.PageSel) = .empty;
    if (ranges) |spec| {
        // Semicolon- or space-separated groups, each a comma list: "1-3;4-6".
        var it = std.mem.tokenizeAny(u8, spec, "; ");
        while (it.next()) |group| {
            var sel: std.ArrayList(pdf.ops.PageSel) = .empty;
            try rangeSelections(ctx, doc, 0, group, &sel);
            try parts.append(ctx.arena, sel.items);
        }
    } else {
        var p: usize = 0;
        while (p < n) : (p += every) {
            const end = @min(p + every, n);
            const sel = try ctx.arena.alloc(pdf.ops.PageSel, end - p);
            for (sel, p..) |*s, q| s.* = .{ .page = @intCast(q) };
            try parts.append(ctx.arena, sel);
        }
    }
    for (parts.items, 1..) |sel, k| {
        const out = pdf.ops.assemble(ctx.gpa, &.{doc}, sel) catch |err| return ctx.fail("split failed: {s}", .{@errorName(err)});
        defer out.deinit();
        const name = try pdftk.formatPattern(ctx.arena, pat, k);
        try ctx.savePdf(out, name, .{});
        try ctx.stdout.print("{s}\n", .{name});
    }
}

pub fn runPages(ctx: *Ctx, args: []const []const u8) anyerror!void {
    var a = Args.init(args);
    var output: ?[]const u8 = null;
    var password = passwordOption();
    while (try a.nextFlag(ctx.arena)) |f| {
        if (try password.take(ctx, &a, f)) continue;
        if (isOutputFlag(f)) output = try a.value(ctx, f) else return ctx.fail("pages: unknown option {s}", .{f});
    }
    if (a.positional.items.len < 2 or output == null) return ctx.fail("{s}", .{pages_usage});
    const doc = try ctx.openPdf(a.positional.items[0], password.value);
    defer doc.deinit();
    var sels: std.ArrayList(pdf.ops.PageSel) = .empty;
    for (a.positional.items[1..]) |spec| try rangeSelections(ctx, doc, 0, spec, &sels);
    const out = pdf.ops.assemble(ctx.gpa, &.{doc}, sels.items) catch |err| return ctx.fail("pages failed: {s}", .{@errorName(err)});
    defer out.deinit();
    try ctx.savePdf(out, output.?, .{});
}

pub fn runRotate(ctx: *Ctx, args: []const []const u8) anyerror!void {
    var a = Args.init(args);
    var output: ?[]const u8 = null;
    var password = passwordOption();
    var pages_spec: ?[]const u8 = null;
    var absolute = false;
    while (try a.nextFlag(ctx.arena)) |f| {
        if (try password.take(ctx, &a, f)) continue;
        if (isOutputFlag(f)) {
            output = try a.value(ctx, f);
        } else if (common.eql(f, "--pages")) {
            pages_spec = try a.value(ctx, f);
        } else if (common.eql(f, "--absolute")) {
            absolute = true;
        } else if (std.fmt.parseInt(i64, f, 10)) |_| {
            try a.positional.append(ctx.arena, f); // negative angle, e.g. -90
        } else |_| return ctx.fail("rotate: unknown option {s}", .{f});
    }
    if (a.positional.items.len != 2 or output == null) return ctx.fail("{s}", .{rotate_usage});
    const angle = std.fmt.parseInt(i64, a.positional.items[1], 10) catch return ctx.fail("rotate: angle must be a multiple of 90", .{});
    if (@mod(angle, 90) != 0) return ctx.fail("rotate: angle must be a multiple of 90", .{});
    const rot: pdf.pagespec.Rotation = if (absolute) switch (@mod(angle, 360)) {
        0 => .north,
        90 => .east,
        180 => .south,
        else => .west,
    } else switch (@mod(angle, 360)) {
        0 => .none,
        90 => .right,
        180 => .down,
        else => .left,
    };
    const doc = try ctx.openPdf(a.positional.items[0], password.value);
    defer doc.deinit();
    try pdf.ops.rotatePages(doc, try pageIndices(ctx, doc, pages_spec), rot);
    try ctx.savePdf(doc, output.?, .{});
}

// stamp / background

fn overlay(ctx: *Ctx, args: []const []const u8, mode: pdf.ops.OverlayMode, usage: []const u8) !void {
    var a = Args.init(args);
    var output: ?[]const u8 = null;
    var password = passwordOption();
    var pages_spec: ?[]const u8 = null;
    var multi = false;
    var rect: ?[4]f64 = null;
    var alpha_off = false;
    var stretch = false;
    while (try a.nextFlag(ctx.arena)) |f| {
        if (try password.take(ctx, &a, f)) continue;
        if (isOutputFlag(f)) {
            output = try a.value(ctx, f);
        } else if (common.eql(f, "--pages")) {
            pages_spec = try a.value(ctx, f);
        } else if (common.eql(f, "--multi")) {
            multi = true;
        } else if (common.eql(f, "--stretch")) {
            stretch = true;
        } else if (common.eql(f, "--alpha-off")) {
            alpha_off = true;
        } else if (common.eql(f, "--rect")) {
            const v = try a.value(ctx, f);
            var it = std.mem.tokenizeAny(u8, v, ", ");
            var r: [4]f64 = undefined;
            for (&r) |*x| x.* = common.parseLength(it.next() orelse return ctx.fail("--rect needs 'x y width height'", .{})) orelse
                return ctx.fail("--rect: invalid length in '{s}'", .{v});
            rect = .{ r[0], r[1], r[0] + r[2], r[1] + r[3] };
        } else return ctx.fail("unknown option {s}", .{f});
    }
    if (a.positional.items.len != 2 or output == null) return ctx.fail("{s}", .{usage});
    const doc = try ctx.openPdf(a.positional.items[0], password.value);
    defer doc.deinit();
    const ov_bytes = try ctx.readInput(a.positional.items[1]);
    const pages = try pageIndices(ctx, doc, pages_spec);

    switch (pdf.image.detectFormat(ov_bytes)) {
        .png, .jpeg, .gif, .bmp, .tiff => {
            const img = pdf.image.embedImage(doc, ov_bytes, .{ .alpha_off = alpha_off }) catch |err|
                return ctx.fail("cannot read image '{s}': {s}", .{ a.positional.items[1], @errorName(err) });
            for (pages) |p| {
                const target = rect orelse try doc.pageCropBox(try doc.pageDict(p));
                try pdf.ops.drawImage(doc, img.ref, img.width, img.height, .{
                    .page = p,
                    .rect = target,
                    .under = mode == .background,
                    .keep_aspect = !stretch,
                });
            }
        },
        .unknown => {
            const ov = try ctx.openPdfBytes(ov_bytes, a.positional.items[1], null);
            defer ov.deinit();
            pdf.ops.overlayPdf(doc, ov, .{
                .mode = mode,
                .multi = multi,
                .pages = if (pages_spec != null) pages else null,
                .fit = if (stretch) .stretch else .fit,
            }) catch |err| return ctx.fail("overlay failed: {s}", .{@errorName(err)});
        },
    }
    try ctx.savePdf(doc, output.?, .{});
}

pub fn runStamp(ctx: *Ctx, args: []const []const u8) anyerror!void {
    return overlay(ctx, args, .stamp, stamp_usage);
}
pub fn runBackground(ctx: *Ctx, args: []const []const u8) anyerror!void {
    return overlay(ctx, args, .background, background_usage);
}

// meta / attach / unpack

pub fn runMeta(ctx: *Ctx, args: []const []const u8) anyerror!void {
    var a = Args.init(args);
    var output: ?[]const u8 = null;
    var password = passwordOption();
    var sets: std.ArrayList([]const u8) = .empty;
    var update: ?[]const u8 = null;
    while (try a.nextFlag(ctx.arena)) |f| {
        if (try password.take(ctx, &a, f)) continue;
        if (isOutputFlag(f)) {
            output = try a.value(ctx, f);
        } else if (common.eql(f, "--set")) {
            try sets.append(ctx.arena, try a.value(ctx, f));
        } else if (common.eql(f, "--update")) {
            update = try a.value(ctx, f);
        } else return ctx.fail("meta: unknown option {s}", .{f});
    }
    if (a.positional.items.len != 1) return ctx.fail("{s}", .{meta_usage});
    const doc = try ctx.openPdf(a.positional.items[0], password.value);
    defer doc.deinit();
    if (sets.items.len == 0 and update == null) {
        // Report in pdftk dump_data_utf8 format.
        var aw: std.Io.Writer.Allocating = .init(ctx.gpa);
        defer aw.deinit();
        try pdf.meta.dumpData(doc, ctx.gpa, &aw.writer, true);
        try ctx.stdout.writeAll(aw.written());
        return;
    }
    if (output == null) return ctx.fail("meta: -o <out.pdf> is required when changing metadata", .{});
    if (update) |path| try pdf.meta.updateInfo(doc, ctx.gpa, try ctx.readInput(path), true);
    for (sets.items) |kv| {
        const eq = std.mem.indexOfScalar(u8, kv, '=') orelse return ctx.fail("--set expects Key=Value, got '{s}'", .{kv});
        const key = kv[0..eq];
        const val = kv[eq + 1 ..];
        try pdf.meta.setInfo(doc, key, if (val.len == 0) null else val);
    }
    try ctx.savePdf(doc, output.?, .{});
}

pub fn runAttach(ctx: *Ctx, args: []const []const u8) anyerror!void {
    var a = Args.init(args);
    var output: ?[]const u8 = null;
    var password = passwordOption();
    var page: ?u32 = null;
    var description: []const u8 = "";
    while (try a.nextFlag(ctx.arena)) |f| {
        if (try password.take(ctx, &a, f)) continue;
        if (isOutputFlag(f)) {
            output = try a.value(ctx, f);
        } else if (common.eql(f, "--page")) {
            const v = try a.number(ctx, f);
            if (!(v >= 1)) return ctx.fail("--page is 1-based", .{});
            page = std.math.lossyCast(u32, v - 1);
        } else if (common.eql(f, "--description")) {
            description = try a.value(ctx, f);
        } else return ctx.fail("attach: unknown option {s}", .{f});
    }
    if (a.positional.items.len < 2 or output == null) return ctx.fail("{s}", .{attach_usage});
    const doc = try ctx.openPdf(a.positional.items[0], password.value);
    defer doc.deinit();
    if (page) |p| if (p >= try doc.pageCount()) return ctx.fail("--page {d} is out of range", .{p + 1});
    for (a.positional.items[1..]) |path| {
        const data = try ctx.readInput(path);
        try pdf.attach.add(doc, std.fs.path.basename(path), data, .{ .page = page, .description = description });
    }
    try ctx.savePdf(doc, output.?, .{});
}

pub fn runUnpack(ctx: *Ctx, args: []const []const u8) anyerror!void {
    var a = Args.init(args);
    var dir: []const u8 = ".";
    var password = passwordOption();
    var list_only = false;
    var force = false;
    while (try a.nextFlag(ctx.arena)) |f| {
        if (try password.take(ctx, &a, f)) continue;
        if (common.eql(f, "-d") or common.eql(f, "--dir")) {
            dir = try a.value(ctx, f);
        } else if (common.eql(f, "--list") or common.eql(f, "-l")) {
            list_only = true;
        } else if (common.eql(f, "--force") or common.eql(f, "-f")) {
            force = true;
        } else return ctx.fail("unpack: unknown option {s}", .{f});
    }
    if (a.positional.items.len != 1) return ctx.fail("{s}", .{unpack_usage});
    const doc = try ctx.openPdf(a.positional.items[0], password.value);
    defer doc.deinit();
    const atts = try pdf.attach.list(doc, ctx.arena);
    if (atts.len == 0) ctx.warn("no attachments found", .{});
    if (list_only) {
        for (atts) |att| {
            const name = (try pdf.attach.safeFileName(ctx.arena, att.name)) orelse continue;
            try ctx.stdout.print("{s}\t{d} bytes", .{ name, att.data.len });
            if (att.page) |p| try ctx.stdout.print("\tpage {d}", .{p + 1});
            if (att.description.len > 0) try ctx.stdout.print("\t{s}", .{att.description});
            try ctx.stdout.writeByte('\n');
        }
        return;
    }
    for (try common.extractAttachments(ctx, atts, dir, force, "--force")) |path| try ctx.stdout.print("{s}\n", .{path});
}

// encrypt / decrypt

/// Comma-separated permission names: print, print-high, modify, copy,
/// annotate, fill, accessibility, assemble, all, none.
fn parsePermissions(ctx: *Ctx, text: []const u8) !pdf.crypt.Permissions {
    var p = pdf.crypt.Permissions.none;
    var it = std.mem.tokenizeAny(u8, text, ", ");
    while (it.next()) |name| {
        const eq = std.ascii.eqlIgnoreCase;
        if (eq(name, "all")) {
            p = .all;
        } else if (eq(name, "none")) {
            p = .none;
        } else if (eq(name, "print")) {
            p.print = true;
            p.print_high = true;
        } else if (eq(name, "print-low") or eq(name, "degraded-print")) {
            p.print = true;
        } else if (eq(name, "modify")) {
            p.modify = true;
        } else if (eq(name, "copy")) {
            p.copy = true;
            p.accessibility = true;
        } else if (eq(name, "annotate")) {
            p.annotate = true;
            p.fill_forms = true;
        } else if (eq(name, "fill") or eq(name, "fill-forms")) {
            p.fill_forms = true;
        } else if (eq(name, "accessibility")) {
            p.accessibility = true;
        } else if (eq(name, "assemble")) {
            p.assemble = true;
        } else return ctx.fail("unknown permission '{s}' (use print, print-low, modify, copy, annotate, fill, accessibility, assemble, all, none)", .{name});
    }
    return p;
}

pub fn runEncrypt(ctx: *Ctx, args: []const []const u8) anyerror!void {
    var a = Args.init(args);
    var output: ?[]const u8 = null;
    var password = passwordOption();
    var user: common.Secret = .{ .name = "--user", .aliases = &.{"--user-password"} };
    var owner: common.Secret = .{ .name = "--owner", .aliases = &.{"--owner-password"} };
    var opts: pdf.crypt.EncryptOptions = .{ .io = ctx.io };
    while (try a.nextFlag(ctx.arena)) |f| {
        if (try password.take(ctx, &a, f) or try user.take(ctx, &a, f) or try owner.take(ctx, &a, f)) continue;
        if (isOutputFlag(f)) {
            output = try a.value(ctx, f);
        } else if (common.eql(f, "--allow")) {
            opts.permissions = try parsePermissions(ctx, try a.value(ctx, f));
        } else if (common.eql(f, "--keep-metadata-clear")) {
            opts.encrypt_metadata = false;
        } else if (common.eql(f, "--method")) {
            const m = try a.value(ctx, f);
            opts.method = if (common.eql(m, "aes256") or common.eql(m, "aes-256"))
                .aes_256
            else if (common.eql(m, "aes128") or common.eql(m, "aes-128"))
                .aes_128
            else if (common.eql(m, "rc4-128") or common.eql(m, "rc4_128") or common.eql(m, "128"))
                .rc4_128
            else if (common.eql(m, "rc4-40") or common.eql(m, "rc4_40") or common.eql(m, "40"))
                .rc4_40
            else
                return ctx.fail("unknown --method '{s}' (aes256, aes128, rc4-128, rc4-40)", .{m});
        } else return ctx.fail("encrypt: unknown option {s}", .{f});
    }
    if (a.positional.items.len != 1 or output == null) return ctx.fail("{s}", .{encrypt_usage});
    opts.user_password = user.value orelse "";
    opts.owner_password = owner.value orelse "";
    if (opts.user_password.len == 0 and opts.owner_password.len == 0)
        return ctx.fail("encrypt: give --user and/or --owner password", .{});
    const doc = try ctx.openPdf(a.positional.items[0], password.value);
    defer doc.deinit();
    try ctx.savePdf(doc, output.?, .{ .encrypt = opts });
}

pub fn runDecrypt(ctx: *Ctx, args: []const []const u8) anyerror!void {
    var a = Args.init(args);
    var output: ?[]const u8 = null;
    var password = passwordOption();
    while (try a.nextFlag(ctx.arena)) |f| {
        if (try password.take(ctx, &a, f)) continue;
        if (isOutputFlag(f)) output = try a.value(ctx, f) else return ctx.fail("decrypt: unknown option {s}", .{f});
    }
    if (a.positional.items.len != 1 or output == null) return ctx.fail("{s}", .{decrypt_usage});
    const doc = try ctx.openPdf(a.positional.items[0], password.value);
    defer doc.deinit();
    if (!doc.isEncrypted()) ctx.warn("input is not encrypted; writing an unchanged copy", .{});
    try ctx.savePdf(doc, output.?, .{});
}
