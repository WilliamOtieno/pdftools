//! CLI: text extraction.
//!
//!   pdftools text <in.pdf> [-o out.txt] [--pages RANGES] [--password PW]
//!
//! Output is UTF-8; each page is followed by a form feed (like pdftotext).
//! Without -o (or with `-o -`) the text goes to stdout.
const std = @import("std");
const pdf = @import("pdf");
const common = @import("common.zig");
const Ctx = common.Ctx;
const Args = common.Args;

pub const usage =
    \\usage: pdftools text <in.pdf|-> [-o out.txt] [--pages RANGES] [--password PW]
    \\
    \\Extracts the text of each page as UTF-8, pages separated by form feeds.
    \\RANGES: comma-separated pdftk-style ranges, e.g. 1-3,7,9-end
    \\
    \\Fonts without a ToUnicode map are read through their encoding. Chinese,
    \\Japanese and Korean fonts use built-in tables of the Adobe-GB1, -CNS1,
    \\-Japan1 and -Korea1 collections and of the predefined CMaps (90ms-RKSJ-H,
    \\GBK-EUC-H, UniJIS-UTF16-V, ...); vertical forms come out as Unicode
    \\vertical presentation forms, like pdftotext. Embedded TrueType fonts
    \\without an Adobe collection are read through their own cmap table.
    \\
++ common.password_help;

pub fn run(ctx: *Ctx, args: []const []const u8) anyerror!void {
    var a = Args.init(args);
    var output: ?[]const u8 = null;
    var pages_spec: ?[]const u8 = null;
    var password: common.Secret = .{ .name = "--password", .aliases = &.{"--pw"} };
    while (try a.nextFlag(ctx.arena)) |f| {
        if (try password.take(ctx, &a, f)) continue;
        if (common.eql(f, "-o") or common.eql(f, "--output")) {
            output = try a.value(ctx, f);
        } else if (common.eql(f, "--pages") or common.eql(f, "-p") or common.eql(f, "--page")) {
            pages_spec = try a.value(ctx, f);
        } else return ctx.fail("text: unknown option {s}\n{s}", .{ f, usage });
    }
    if (a.positional.items.len < 1 or a.positional.items.len > 2) return ctx.fail("{s}", .{usage});
    // `pdftools text in.pdf out.txt` (pdftotext style) is accepted too.
    if (a.positional.items.len == 2) {
        if (output != null) return ctx.fail("{s}", .{usage});
        output = a.positional.items[1];
    }
    const doc = try ctx.openPdf(a.positional.items[0], password.value);
    defer doc.deinit();
    const count = try doc.pageCount();

    var pages: ?[]const u32 = null;
    if (pages_spec) |spec| {
        const ranges = pdf.pagespec.parseList(ctx.arena, spec) catch
            return ctx.fail("text: invalid page range '{s}'", .{spec});
        pages = pdf.pagespec.resolveList(ctx.arena, ranges, count) catch |err|
            return ctx.fail("text: page range '{s}': {s} (document has {d} pages)", .{ spec, @errorName(err), count });
    }

    const out_path = output orelse "-";
    if (common.eql(out_path, "-")) {
        pdf.text.extract(doc, ctx.gpa, pages, ctx.stdout) catch |err| switch (err) {
            error.WriteFailed => return err,
            else => return ctx.fail("text: {s}", .{@errorName(err)}),
        };
        try ctx.stdout.flush();
        return;
    }
    var aw: std.Io.Writer.Allocating = .init(ctx.gpa);
    defer aw.deinit();
    pdf.text.extract(doc, ctx.gpa, pages, &aw.writer) catch |err| {
        return ctx.fail("text: {s}", .{@errorName(err)});
    };
    try ctx.writeOutput(out_path, aw.written());
}
