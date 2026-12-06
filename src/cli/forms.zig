//! CLI: form commands (fields, fill, fdf, flatten).
const std = @import("std");
const pdf = @import("pdf");
const common = @import("common.zig");
const Ctx = common.Ctx;
const Args = common.Args;
const forms = pdf.forms;

pub const fields_usage =
    \\usage: pdftools fields <in.pdf> [--utf8] [--json] [--password PW]
    \\  default output is pdftk's dump_data_fields format (--utf8: dump_data_fields_utf8)
;
pub const fill_usage =
    \\usage: pdftools fill <in.pdf> <data.fdf|data.xfdf|data.json|-> [-o out.pdf] [--flatten]
    \\         [--need-appearances] [--keep-xfa] [--password PW]
    \\  data format is detected from content; JSON: {"name": "text" | true | false | ["a","b"]}
    \\  output defaults to stdout
;
pub const fdf_usage = "usage: pdftools fdf <in.pdf> [-o out.fdf] [--xfdf] [--password PW]";
pub const flatten_usage = "usage: pdftools flatten <in.pdf> [-o out.pdf] [--password PW]";

pub fn runFields(ctx: *Ctx, args: []const []const u8) anyerror!void {
    var a = Args.init(args);
    var password: ?[]const u8 = null;
    var utf8 = false;
    var json = false;
    while (try a.nextFlag(ctx.arena)) |f| {
        if (common.eql(f, "--utf8")) {
            utf8 = true;
        } else if (common.eql(f, "--json")) {
            json = true;
        } else if (common.eql(f, "--password") or common.eql(f, "-p")) {
            password = try a.value(ctx, f);
        } else return ctx.fail("fields: unknown option {s}", .{f});
    }
    if (a.positional.items.len != 1) return ctx.fail("{s}", .{fields_usage});
    const doc = try ctx.openPdf(a.positional.items[0], password);
    defer doc.deinit();
    if (json) {
        const fields = forms.listFields(doc, ctx.gpa) catch |err| return ctx.fail("cannot read form fields: {s}", .{@errorName(err)});
        try forms.writeFieldsJson(ctx.stdout, fields);
    } else {
        forms.dumpDataFields(doc, ctx.gpa, ctx.stdout, utf8) catch |err| return ctx.fail("cannot read form fields: {s}", .{@errorName(err)});
    }
    try ctx.stdout.flush();
}

pub fn runFill(ctx: *Ctx, args: []const []const u8) anyerror!void {
    var a = Args.init(args);
    var password: ?[]const u8 = null;
    var output: []const u8 = "-";
    var opts: forms.FillOptions = .{ .drop_xfa = true };
    while (try a.nextFlag(ctx.arena)) |f| {
        if (common.eql(f, "-o") or common.eql(f, "--output")) {
            output = try a.value(ctx, f);
        } else if (common.eql(f, "--flatten")) {
            opts.flatten = true;
        } else if (common.eql(f, "--need-appearances")) {
            opts.need_appearances = true;
        } else if (common.eql(f, "--keep-xfa")) {
            opts.drop_xfa = false;
        } else if (common.eql(f, "--password") or common.eql(f, "-p")) {
            password = try a.value(ctx, f);
        } else return ctx.fail("fill: unknown option {s}", .{f});
    }
    if (a.positional.items.len != 2) return ctx.fail("{s}", .{fill_usage});
    const in_path = a.positional.items[0];
    const data_path = a.positional.items[1];
    if (common.eql(in_path, "-") and common.eql(data_path, "-")) return ctx.fail("fill: the PDF and the form data cannot both come from stdin", .{});
    const data = try ctx.readInput(data_path);
    const doc = try ctx.openPdf(in_path, password);
    defer doc.deinit();
    const report = forms.fillForm(doc, ctx.gpa, data, opts) catch |err| switch (err) {
        error.UnknownFormat => return ctx.fail("fill: '{s}' is not FDF, XFDF or JSON form data", .{data_path}),
        error.InvalidFdf, error.InvalidXfdf, error.InvalidJson => return ctx.fail("fill: cannot parse '{s}': {s}", .{ data_path, @errorName(err) }),
        else => return ctx.fail("fill: {s}", .{@errorName(err)}),
    };
    if (report.unknown.len > 0) {
        ctx.stderr.print("{s}: warning: {d} name(s) match no form field:", .{ ctx.prog, report.unknown.len }) catch {};
        for (report.unknown[0..@min(report.unknown.len, 10)]) |n| ctx.stderr.print(" '{s}'", .{n}) catch {};
        if (report.unknown.len > 10) ctx.stderr.writeAll(" ...") catch {};
        ctx.stderr.writeByte('\n') catch {};
        ctx.stderr.flush() catch {};
    }
    try ctx.savePdf(doc, output, .{});
}

pub fn runFdf(ctx: *Ctx, args: []const []const u8) anyerror!void {
    var a = Args.init(args);
    var password: ?[]const u8 = null;
    var output: []const u8 = "-";
    var xfdf = false;
    while (try a.nextFlag(ctx.arena)) |f| {
        if (common.eql(f, "-o") or common.eql(f, "--output")) {
            output = try a.value(ctx, f);
        } else if (common.eql(f, "--xfdf")) {
            xfdf = true;
        } else if (common.eql(f, "--password") or common.eql(f, "-p")) {
            password = try a.value(ctx, f);
        } else return ctx.fail("fdf: unknown option {s}", .{f});
    }
    if (a.positional.items.len != 1) return ctx.fail("{s}", .{fdf_usage});
    const doc = try ctx.openPdf(a.positional.items[0], password);
    defer doc.deinit();
    const bytes = (if (xfdf) forms.generateXfdf(doc, ctx.gpa) else forms.generateFdf(doc, ctx.gpa)) catch |err|
        return ctx.fail("fdf: {s}", .{@errorName(err)});
    defer ctx.gpa.free(bytes);
    try ctx.writeOutput(output, bytes);
}

pub fn runFlatten(ctx: *Ctx, args: []const []const u8) anyerror!void {
    var a = Args.init(args);
    var password: ?[]const u8 = null;
    var output: []const u8 = "-";
    while (try a.nextFlag(ctx.arena)) |f| {
        if (common.eql(f, "-o") or common.eql(f, "--output")) {
            output = try a.value(ctx, f);
        } else if (common.eql(f, "--password") or common.eql(f, "-p")) {
            password = try a.value(ctx, f);
        } else return ctx.fail("flatten: unknown option {s}", .{f});
    }
    if (a.positional.items.len != 1) return ctx.fail("{s}", .{flatten_usage});
    const doc = try ctx.openPdf(a.positional.items[0], password);
    defer doc.deinit();
    forms.flatten(doc, ctx.gpa) catch |err| return ctx.fail("flatten: {s}", .{@errorName(err)});
    try ctx.savePdf(doc, output, .{});
}
