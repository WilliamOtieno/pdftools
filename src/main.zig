//! pdftools command line. `pdftools <command> ...` runs one of the commands
//! below; any other argument list is read as a pdftk, pdfjam or ImageMagick
//! convert command line (see foreignSyntax).

const std = @import("std");
const pdf = @import("pdf");
const common = @import("cli/common.zig");
const basic = @import("cli/basic.zig");
const pdftk = @import("cli/pdftk.zig");
const jam = @import("cli/jam.zig");
const forms = @import("cli/forms.zig");
const text = @import("cli/text.zig");
const content = @import("cli/content.zig");
const convert = @import("cli/convert.zig");
const serve = @import("cli/serve.zig");
const render = @import("cli/render.zig");
const sign = @import("cli/sign.zig");
const linker_exec = @import("linker_exec.zig");

const Ctx = common.Ctx;
const Command = common.Command;

pub const version = @import("build_options").version;

pub const commands = [_]Command{
    .{ .name = "info", .summary = "Show document information, metadata and page sizes", .usage = basic.info_usage, .run = basic.runInfo },
    .{ .name = "merge", .aliases = &.{"cat"}, .summary = "Concatenate PDFs or page ranges into one file", .usage = basic.merge_usage, .run = basic.runMerge },
    .{ .name = "split", .aliases = &.{"burst"}, .summary = "Split into single pages or chunks", .usage = basic.split_usage, .run = basic.runSplit },
    .{ .name = "pages", .aliases = &.{"select"}, .summary = "Select, reorder, or delete pages", .usage = basic.pages_usage, .run = basic.runPages },
    .{ .name = "rotate", .summary = "Rotate pages", .usage = basic.rotate_usage, .run = basic.runRotate },
    .{ .name = "stamp", .summary = "Overlay a PDF page (or image) on pages", .usage = basic.stamp_usage, .run = basic.runStamp },
    .{ .name = "background", .summary = "Put a PDF page (or image) behind pages", .usage = basic.background_usage, .run = basic.runBackground },
    .{ .name = "meta", .summary = "Get or set document metadata", .usage = basic.meta_usage, .run = basic.runMeta },
    .{ .name = "attach", .summary = "Attach files to a PDF", .usage = basic.attach_usage, .run = basic.runAttach },
    .{ .name = "unpack", .summary = "Extract attached files", .usage = basic.unpack_usage, .run = basic.runUnpack },
    .{ .name = "compress", .aliases = &.{"optimize"}, .summary = "Rewrite with compressed streams and object streams", .usage = basic.compress_usage, .run = basic.runCompress },
    .{ .name = "uncompress", .aliases = &.{"decompress"}, .summary = "Rewrite with decoded streams (for inspection)", .usage = basic.uncompress_usage, .run = basic.runUncompress },
    .{ .name = "encrypt", .summary = "Password-protect a PDF", .usage = basic.encrypt_usage, .run = basic.runEncrypt },
    .{ .name = "decrypt", .summary = "Remove password protection", .usage = basic.decrypt_usage, .run = basic.runDecrypt },
    .{ .name = "fields", .summary = "List form fields (pdftk dump_data_fields format)", .usage = forms.fields_usage, .run = forms.runFields },
    .{ .name = "fill", .summary = "Fill form fields from FDF, XFDF or JSON", .usage = forms.fill_usage, .run = forms.runFill },
    .{ .name = "fdf", .summary = "Export form data as FDF or XFDF", .usage = forms.fdf_usage, .run = forms.runFdf },
    .{ .name = "flatten", .summary = "Flatten form fields into page content", .usage = forms.flatten_usage, .run = forms.runFlatten },
    .{ .name = "xfa", .summary = "Export or import XFA form data as XML", .usage = forms.xfa_usage, .run = forms.runXfa },
    .{ .name = "signatures", .aliases = &.{"verify"}, .summary = "List and verify digital signatures", .usage = sign.signatures_usage, .run = sign.runSignatures },
    .{ .name = "sign", .summary = "Digitally sign a PDF (PAdES, incremental update)", .usage = sign.sign_usage, .run = sign.runSign },
    .{ .name = "timestamp", .summary = "Add a document time stamp from a time-stamping authority", .usage = sign.timestamp_usage, .run = sign.runTimestamp },
    .{ .name = "text", .summary = "Extract text", .usage = text.usage, .run = text.run },
    .{ .name = "content", .summary = "List and edit the text, paths and images of a page", .usage = content.usage, .run = content.run },
    .{ .name = "convert", .summary = "Convert images to PDF (ImageMagick-compatible)", .usage = convert.usage, .run = convert.run },
    .{ .name = "render", .summary = "Render pages to PNG images", .usage = render.usage, .run = render.run },
    .{ .name = "jam", .aliases = &.{"pdfjam"}, .summary = "Scale/offset pages onto paper (pdfjam-compatible)", .usage = jam.usage, .run = jam.run },
    .{ .name = "pdftk", .summary = "Run with pdftk command-line syntax", .usage = pdftk.usage, .run = pdftk.run },
    .{ .name = "serve", .summary = "Start the web editor", .usage = serve.usage, .run = serve.run },
};

pub fn main(init: std.process.Init) !u8 {
    linker_exec.init();
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var stdout_buf: [64 * 1024]u8 = undefined;
    var stderr_buf: [4096]u8 = undefined;
    // Streaming, not positional: a positional writer starts at offset 0, so
    // output redirected with >> (or a log shared with other programs) would
    // overwrite the start of the file.
    var stdout_w = std.Io.File.stdout().writerStreaming(init.io, &stdout_buf);
    var stderr_w = std.Io.File.stderr().writerStreaming(init.io, &stderr_buf);

    var ctx: Ctx = .{
        .gpa = init.gpa,
        .arena = arena,
        .io = init.io,
        .stdout = &stdout_w.interface,
        .stderr = &stderr_w.interface,
        .environ = init.environ_map,
    };
    defer if (ctx.system_fonts) |c| c.deinit();

    const status = dispatch(&ctx, args) catch |err| blk: {
        if (err != error.CommandFailed) {
            ctx.stderr.print("{s}: error: {s}\n", .{ ctx.prog, @errorName(err) }) catch {};
            if (@errorReturnTrace()) |trace| {
                if (std.debug.runtime_safety) std.debug.dumpErrorReturnTrace(trace);
            }
        }
        break :blk @as(u8, 1);
    };
    ctx.stdout.flush() catch {};
    ctx.stderr.flush() catch {};
    return status;
}

fn dispatch(ctx: *Ctx, args: []const [:0]const u8) !u8 {
    const argv: []const []const u8 = @ptrCast(args);
    const rest = if (argv.len > 1) argv[1..] else &[_][]const u8{};

    if (rest.len == 0) {
        try printHelp(ctx);
        return 2;
    }
    const cmd_name = rest[0];
    const cmd_args = rest[1..];

    if (common.eql(cmd_name, "help") or common.eql(cmd_name, "--help") or common.eql(cmd_name, "-h")) {
        if (cmd_args.len > 0) if (findCommand(cmd_args[0])) |c| {
            try ctx.stdout.print("{s}\n\n{s}\n", .{ c.summary, c.usage });
            return 0;
        };
        try printHelp(ctx);
        return 0;
    }
    if (common.eql(cmd_name, "version") or common.eql(cmd_name, "--version")) {
        try ctx.stdout.print("pdftools {s}\n", .{version});
        return 0;
    }

    if (findCommand(cmd_name)) |c| {
        for (cmd_args) |a| if (common.eql(a, "--help") or common.eql(a, "-h")) {
            try ctx.stdout.print("{s}\n\n{s}\n", .{ c.summary, c.usage });
            return 0;
        };
        try c.run(ctx, cmd_args);
        return 0;
    }

    // pdfjam, ImageMagick and pdftk command lines are accepted as they are,
    // so one binary can be configured in place of all three tools.
    switch (foreignSyntax(rest)) {
        .jam => try jam.run(ctx, rest),
        .convert => try convert.run(ctx, rest),
        .pdftk => try pdftk.run(ctx, rest),
        .none => {
            _ = ctx.fail("unknown command '{s}' (see 'pdftools help')", .{cmd_name}) catch {};
            return 2;
        },
    }
    return 0;
}

const Syntax = enum { none, pdftk, jam, convert };

fn foreignSyntax(args: []const []const u8) Syntax {
    for (args) |a| {
        if (common.eql(a, "--")) break;
        if (jam.isOption(a)) return .jam;
    }
    // pdftk: inputs, then an operation. Checked before the ImageMagick
    // options because a pdftk password may start with '-'.
    if (looksLikePdftkInput(args[0])) {
        for (args) |a| if (pdftk.isOperation(a) or common.eql(a, "output")) return .pdftk;
    }
    // ImageMagick: -option/+option, a "pdf:" output, or an image input.
    for (args) |a| {
        if (a.len > 1 and (a[0] == '-' or a[0] == '+') and std.ascii.isAlphabetic(a[1])) return .convert;
    }
    if (args.len > 0 and std.ascii.startsWithIgnoreCase(args[args.len - 1], "pdf:")) return .convert;
    if (isImagePath(args[0])) return .convert;
    // PDF to PNG: `in.pdf out.png`, `in.pdf[0] page.png`, `pdf:- out.png`.
    if (render.wantsRaster(args)) return .convert;
    if (looksLikePdftkInput(args[0])) return .pdftk;
    return .none;
}

fn isImagePath(arg: []const u8) bool {
    const exts = [_][]const u8{ ".png", ".jpg", ".jpeg", ".jpe", ".jfif", ".gif", ".bmp", ".dib", ".tif", ".tiff" };
    for (exts) |e| if (std.ascii.endsWithIgnoreCase(arg, e)) return true;
    return false;
}

fn findCommand(name: []const u8) ?*const Command {
    for (&commands) |*c| {
        if (common.eql(c.name, name)) return c;
        for (c.aliases) |a| if (common.eql(a, name)) return c;
    }
    return null;
}

fn looksLikePdftkInput(arg: []const u8) bool {
    if (common.eql(arg, "-")) return true;
    if (std.ascii.endsWithIgnoreCase(arg, ".pdf")) return true;
    // Handle assignment: A=file.pdf
    if (std.mem.indexOfScalar(u8, arg, '=')) |eq| {
        if (eq > 0) {
            for (arg[0..eq]) |c| if (!std.ascii.isUpper(c)) return false;
            return true;
        }
    }
    return false;
}

fn printHelp(ctx: *Ctx) !void {
    const w = ctx.stdout;
    try w.print(
        \\pdftools {s} — PDF toolkit (pdftk / pdfjam / convert compatible)
        \\
        \\usage: pdftools <command> [args...]
        \\       pdftools <pdftk, pdfjam or convert arguments>
        \\
        \\commands:
        \\
    , .{version});
    for (commands) |c| {
        try w.print("  {s:<12} {s}\n", .{ c.name, c.summary });
    }
    try w.writeAll(
        \\
        \\Run 'pdftools help <command>' for details. Commands that open encrypted
        \\PDFs take --password PW, or --password-env NAME (an environment variable)
        \\or --password-file FILE (its first line), which keep the password out of
        \\the process list and the shell's history.
        \\
        \\pdftools replaces pdftk, pdfjam and ImageMagick's convert (image to PDF):
        \\their command lines work unchanged with pdftools as the program name.
        \\  pdftools in.pdf cat 1-3 output out.pdf
        \\  pdftools --nup 2x1 --landscape in.pdf --outfile out.pdf
        \\  pdftools photo.png -alpha off out.pdf
        \\  pdftools -density 150 in.pdf[0] page.png
        \\
    );
}

test foreignSyntax {
    const t = std.testing;
    const S = []const []const u8;
    try t.expectEqual(Syntax.pdftk, foreignSyntax(@as(S, &.{ "in.pdf", "cat", "1-3", "output", "o.pdf" })));
    try t.expectEqual(Syntax.pdftk, foreignSyntax(@as(S, &.{ "tpl.pdf", "fill_form", "-", "output", "-", "flatten" })));
    try t.expectEqual(Syntax.pdftk, foreignSyntax(@as(S, &.{ "A=-", "B=s.pdf", "cat", "A1", "B2", "output", "-" })));
    try t.expectEqual(Syntax.pdftk, foreignSyntax(@as(S, &.{ "in.pdf", "output", "o.pdf", "user_pw", "-secret" })));
    try t.expectEqual(Syntax.pdftk, foreignSyntax(@as(S, &.{"in.pdf"})));
    try t.expectEqual(Syntax.jam, foreignSyntax(@as(S, &.{ "--paper", "letterpaper", "--scale", "0.3", "s.pdf", "--outfile", "o.pdf" })));
    try t.expectEqual(Syntax.jam, foreignSyntax(@as(S, &.{ "in.pdf", "--nup", "2x1" })));
    try t.expectEqual(Syntax.jam, foreignSyntax(@as(S, &.{ "--a4paper", "in.pdf" })));
    try t.expectEqual(Syntax.convert, foreignSyntax(@as(S, &.{ "-", "-alpha", "off", "pdf:-" })));
    try t.expectEqual(Syntax.convert, foreignSyntax(@as(S, &.{ "in.png", "out.pdf" })));
    try t.expectEqual(Syntax.convert, foreignSyntax(@as(S, &.{ "scan.TIF", "out.pdf" })));
    try t.expectEqual(Syntax.convert, foreignSyntax(@as(S, &.{ "a.gif", "b.bmp", "out.pdf" })));
    try t.expectEqual(Syntax.convert, foreignSyntax(@as(S, &.{ "-", "out.pdf", "+matte" })));
    try t.expectEqual(Syntax.convert, foreignSyntax(@as(S, &.{ "in.pdf", "out.png" })));
    try t.expectEqual(Syntax.convert, foreignSyntax(@as(S, &.{ "in.pdf[0]", "page.png" })));
    try t.expectEqual(Syntax.convert, foreignSyntax(@as(S, &.{ "pdf:-", "png:-" })));
    try t.expectEqual(Syntax.convert, foreignSyntax(@as(S, &.{ "-density", "150", "in.pdf", "out-%d.png" })));
    try t.expectEqual(Syntax.none, foreignSyntax(@as(S, &.{"bogus"})));
}

test {
    _ = common;
    _ = basic;
    _ = pdftk;
    _ = jam;
    _ = serve;
    _ = sign;
    _ = @import("cli/forms.zig");
    _ = @import("cli/text.zig");
    _ = content;
    _ = @import("cli/convert.zig");
    _ = render;
}
