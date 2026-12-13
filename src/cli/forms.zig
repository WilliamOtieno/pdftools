//! CLI: form commands (fields, fill, fdf, flatten, xfa).
const std = @import("std");
const pdf = @import("pdf");
const common = @import("common.zig");
const Ctx = common.Ctx;
const Args = common.Args;
const forms = pdf.forms;
const xfa = pdf.xfa;
const assets = @import("../server/assets.zig");

/// The bundled fonts XFA forms are drawn with where the PDF has none.
const std_fonts = assets.renderFonts();

/// Help for --fragments, shared by the commands that load XFA forms.
pub const fragments_help =
    \\  --fragments DIR: an XFA template's fragments in other files (usehref="lib.xdp#...")
    \\  are read under DIR, by default the PDF's directory; paths that leave it, URLs and
    \\  absolute paths are not read, and each file that cannot be read is warned about
;
pub const fields_usage =
    \\usage: pdftools fields <in.pdf> [--utf8] [--json] [--fragments DIR] [--password PW]
    \\  default output is pdftk's dump_data_fields format (--utf8: dump_data_fields_utf8)
    \\  an XFA-only form lists its XFA fields, named by SOM path (form1[0].Page1[0].Name[0])
    \\
++ fragments_help ++ "\n" ++ common.password_help;
pub const fill_usage =
    \\usage: pdftools fill <in.pdf> <data.fdf|data.xfdf|data.json|-> [-o out.pdf] [--flatten]
    \\         [--need-appearances] [--drop-xfa] [--no-scripts] [--answers JSON] [--click FIELD]
    \\         [--import-data FILE] [--export-data FILE] [--fragments DIR] [--no-system-fonts]
    \\         [--password PW]
    \\  data format is detected from content; JSON: {"name": "text" | true | false | ["a","b"]}
    \\  the form's scripts run, sandboxed, with notes on stderr; --no-scripts skips them
    \\  AcroForm JavaScript: the document's scripts first; each value goes through its
    \\  field's keystroke and validate scripts (a value they reject is not set), then the
    \\  calculations run in the form's order and format scripts set the text shown;
    \\  a fill is not interactive: alerts are notes, answered with their first button (OK,
    \\  Yes), app.response with null, unless --answers gives answers to the questions in
    \\  order (e.g. '["No", "Jane"]'); timers set by scripts do not fire
    \\  XFA forms: the values also go into the XFA form data; XFA-only fields are named as
    \\  'pdftools fields' lists them ([0] may be left out); --drop-xfa removes the XFA instead
    \\  fields bind to data as the root subform's mergeMode says (consumeData or
    \\  matchTemplate), and new data takes the shape of the form's data description
    \\  the XFA form's scripts run (FormCalc and JavaScript) after the AcroForm's (a
    \\  hybrid form's widget validate action gives way to its XFA field's validation),
    \\  as when it is opened, filled in and saved: initialize, docReady; then for each
    \\  field given, in document order, enter, change (when the value differs), exit (and
    \\  click for check boxes and radio buttons); --click FIELD then clicks a button (its
    \\  click event runs; a submit, execute or signData button runs preSubmit/postSubmit,
    \\  preExecute/postExecute or preSign/postSign around what it would do, which is not
    \\  done: nothing is sent); then calculations, validations, preSave and postSave.
    \\  When a script calls xfa.host.importData, the data in --import-data FILE is
    \\  imported once the scripts have run (as 'pdftools xfa import');
    \\  xfa.host.exportData writes the data to --export-data FILE (as 'pdftools xfa export')
    \\  a dynamic (XFA-only) form gets the subform instances the values name (Item[3]),
    \\  and its scripts may add and remove instances; a static form's instances are fixed
    \\  --flatten on an XFA-only form draws its pages and removes the XFA, as flatten does
    \\  output defaults to stdout
    \\
++ fragments_help ++ "\n" ++ common.password_help;
pub const fdf_usage = "usage: pdftools fdf <in.pdf> [-o out.fdf] [--xfdf] [--password PW]\n" ++ common.password_help;
pub const flatten_usage =
    \\usage: pdftools flatten <in.pdf> [-o out.pdf] [--no-scripts] [--fragments DIR] [--no-system-fonts]
    \\         [--password PW]
    \\  draws the form fields into the pages and removes the form; an XFA-only form is
    \\  laid out and its pages are drawn in place of its placeholder page (after the
    \\  scripts that run when it opens, unless --no-scripts), without the XFA; images it
    \\  names by file are read from the PDF's folder, never from the network; characters
    \\  no font of the PDF has come from the system's fonts (not with --no-system-fonts
    \\  or PDFTOOLS_NO_SYSTEM_FONTS=1)
    \\
++ fragments_help ++ "\n" ++ common.password_help;
pub const xfa_usage =
    \\usage: pdftools xfa export <in.pdf> [-o data.xml] [--xdp] [--fragments DIR] [--password PW]
    \\       pdftools xfa import <in.pdf> <data.xml|-> [-o out.pdf] [--no-scripts] [--fragments DIR] [--password PW]
    \\       pdftools xfa layout <in.pdf> [-o boxes.json] [--no-scripts] [--fragments DIR] [--no-system-fonts]
    \\         [--password PW]
    \\  export writes the XFA form data (the datasets packet); --xdp writes all packets as XDP
    \\  import replaces the form data with a datasets packet, an XDP file or a data record
    \\  (as Acrobat exports it), runs the form's scripts (unless --no-scripts) and sets the
    \\  AcroForm fields of a hybrid form to match
    \\  layout writes where the form's pages put its subforms, fields and draws (JSON, points
    \\  from the top left corner of each page), as render and flatten draw them; pages added
    \\  blank (for occur minimums and page parity) are marked "blank"
    \\  output defaults to stdout
    \\
++ fragments_help ++ "\n" ++ common.password_help;

pub fn runFields(ctx: *Ctx, args: []const []const u8) anyerror!void {
    var a = Args.init(args);
    var password: common.Secret = .{ .name = "--password", .aliases = &.{"-p"} };
    var utf8 = false;
    var json = false;
    while (try a.nextFlag(ctx.arena)) |f| {
        if (try password.take(ctx, &a, f)) continue;
        if (common.eql(f, "--utf8")) {
            utf8 = true;
        } else if (common.eql(f, "--json")) {
            json = true;
        } else if (common.eql(f, "--fragments")) {
            try ctx.setFragments(try a.value(ctx, f));
        } else return ctx.fail("fields: unknown option {s}", .{f});
    }
    if (a.positional.items.len != 1) return ctx.fail("{s}", .{fields_usage});
    const doc = try ctx.openPdf(a.positional.items[0], password.value);
    defer doc.deinit();
    if (xfa.isXfaOnly(doc) catch false) {
        const fields = xfa.listFields(doc, ctx.gpa) catch |err| return ctx.fail("fields: {s}", .{xfa.describe(err)});
        if (json) try forms.writeFieldsJson(ctx.stdout, fields) else try forms.writeDumpFields(ctx.gpa, ctx.stdout, fields, utf8);
    } else if (json) {
        const fields = forms.listFields(doc, ctx.gpa) catch |err| return ctx.fail("cannot read form fields: {s}", .{@errorName(err)});
        try forms.writeFieldsJson(ctx.stdout, fields);
    } else {
        forms.dumpDataFields(doc, ctx.gpa, ctx.stdout, utf8) catch |err| return ctx.fail("cannot read form fields: {s}", .{@errorName(err)});
    }
    try ctx.stdout.flush();
}

/// Draw the pages of an XFA-only form in place of its placeholder page
/// ("Please wait..."), and remove the XFA. False when `doc` is not an
/// XFA-only form; errors when its XFA cannot be laid out.
/// `path` is the PDF's (images the form names by a relative path are
/// read from its directory); null or "-" when it has none.
pub fn drawXfaPages(ctx: *Ctx, doc: *pdf.Document, scripts: bool, path: ?[]const u8) !bool {
    if (!(xfa.isXfaOnly(doc) catch false)) return false;
    const now = std.Io.Timestamp.now(ctx.io, .real).toMilliseconds();
    var dir: ?std.Io.Dir = null;
    defer if (dir) |d| d.close(ctx.io);
    if (path) |p| if (!common.eql(p, "-")) {
        dir = std.Io.Dir.cwd().openDir(ctx.io, std.fs.path.dirname(p) orelse ".", .{}) catch null;
    };
    const res = (try pdf.xfapages.drawForm(doc, ctx.gpa, .{
        .scripts = scripts,
        .now = now,
        .std_fonts = &std_fonts,
        .base_dir = dir,
        .io = ctx.io,
        .system_fonts = ctx.systemFonts(),
    })) orelse return error.NoXfa;
    printNotes(ctx, res.script_notes);
    for (res.notes) |n| ctx.warn("XFA layout: {s}", .{n});
    return true;
}

/// Flattening an XFA-only form draws its pages: they exist only in the
/// XFA template, so flattening alone would leave the placeholder page.
fn flattenXfa(ctx: *Ctx, doc: *pdf.Document, cmd: []const u8, scripts: bool, path: []const u8) !void {
    _ = drawXfaPages(ctx, doc, scripts, path) catch |err|
        return ctx.fail("{s}: cannot lay out the XFA-only form: {s}", .{ cmd, xfa.describe(err) });
}

pub fn runFill(ctx: *Ctx, args: []const []const u8) anyerror!void {
    var a = Args.init(args);
    var password: common.Secret = .{ .name = "--password", .aliases = &.{"-p"} };
    var output: []const u8 = "-";
    var opts: forms.FillOptions = .{};
    var import_path: ?[]const u8 = null;
    var export_path: ?[]const u8 = null;
    while (try a.nextFlag(ctx.arena)) |f| {
        if (try password.take(ctx, &a, f)) continue;
        if (common.eql(f, "-o") or common.eql(f, "--output")) {
            output = try a.value(ctx, f);
        } else if (common.eql(f, "--flatten")) {
            opts.flatten = true;
        } else if (common.eql(f, "--need-appearances")) {
            opts.need_appearances = true;
        } else if (common.eql(f, "--drop-xfa")) {
            opts.drop_xfa = true;
        } else if (common.eql(f, "--keep-xfa")) {
            // The XFA is kept (and filled) by default; accepted for older scripts.
        } else if (common.eql(f, "--no-scripts")) {
            opts.scripts = false;
        } else if (common.eql(f, "--no-system-fonts")) {
            ctx.no_system_fonts = true;
        } else if (common.eql(f, "--click")) {
            opts.click = try a.value(ctx, f);
        } else if (common.eql(f, "--import-data")) {
            import_path = try a.value(ctx, f);
        } else if (common.eql(f, "--export-data")) {
            export_path = try a.value(ctx, f);
        } else if (common.eql(f, "--fragments")) {
            try ctx.setFragments(try a.value(ctx, f));
        } else if (common.eql(f, "--answers")) {
            opts.answers = parseAnswers(ctx.arena, try a.value(ctx, f)) catch
                return ctx.fail("fill: --answers takes a JSON array of answers (\"Yes\", \"No\", \"Cancel\", text or null), at most {d}", .{pdf.acrojs.max_answers});
        } else return ctx.fail("fill: unknown option {s}", .{f});
    }
    opts.now = std.Io.Timestamp.now(ctx.io, .real).toMilliseconds();
    if (a.positional.items.len != 2) return ctx.fail("{s}", .{fill_usage});
    const in_path = a.positional.items[0];
    const data_path = a.positional.items[1];
    // Scripts see the file's name (doc.documentFileName), without its directories.
    if (!common.eql(in_path, "-")) opts.file_name = in_path;
    if (common.eql(in_path, "-") and common.eql(data_path, "-")) return ctx.fail("fill: the PDF and the form data cannot both come from stdin", .{});
    const data = try ctx.readInput(data_path);
    const doc = try ctx.openPdf(in_path, password.value);
    defer doc.deinit();
    // An XFA-only form is filled, then its pages are drawn.
    const draw_xfa = opts.flatten and (xfa.isXfaOnly(doc) catch false);
    if (draw_xfa) opts.flatten = false;
    const report = forms.fillForm(doc, ctx.gpa, data, opts) catch |err| switch (err) {
        error.UnknownFormat => return ctx.fail("fill: '{s}' is not FDF, XFDF or JSON form data", .{data_path}),
        error.InvalidFdf, error.InvalidXfdf, error.InvalidJson => return ctx.fail("fill: cannot parse '{s}': {s}", .{ data_path, @errorName(err) }),
        else => return ctx.fail("fill: {s}", .{@errorName(err)}),
    };
    if (report.xfa_error) |err| {
        // An XFA-only form has nothing else to fill.
        if (xfa.isXfaOnly(doc) catch false) return ctx.fail("fill: {s}", .{xfa.describe(err)});
        ctx.warn("the XFA form data was not updated ({s}); XFA viewers show the old values", .{xfa.describe(err)});
    }
    printNotes(ctx, report.notes);
    if (opts.click) |name| if (!report.clicked) {
        if (!opts.scripts) return ctx.fail("fill: --click needs the form's scripts (drop --no-scripts)", .{});
        return ctx.fail("fill: the XFA form has no field '{s}' with scripts to run", .{name});
    };
    if (report.unknown.len > 0) {
        ctx.stderr.print("{s}: warning: {d} name(s) match no form field:", .{ ctx.prog, report.unknown.len }) catch {};
        for (report.unknown[0..@min(report.unknown.len, 10)]) |n| ctx.stderr.print(" '{s}'", .{n}) catch {};
        if (report.unknown.len > 10) ctx.stderr.writeAll(" ...") catch {};
        ctx.stderr.writeByte('\n') catch {};
        ctx.stderr.flush() catch {};
    }
    // What the scripts asked the viewer for: exporting or importing the data.
    var exported = false;
    var imported = false;
    for (report.requests) |q| switch (q.kind) {
        .export_data => if (export_path) |p| if (!exported) {
            exported = true;
            const bytes = xfa.exportXml(doc, ctx.gpa, q.xdp) catch |err| return ctx.fail("fill: exporting the data: {s}", .{xfa.describe(err)});
            defer ctx.gpa.free(bytes);
            try ctx.writeOutput(p, bytes);
        },
        .import_data => if (import_path) |p| if (!imported) {
            imported = true;
            const data2 = try ctx.readInput(p);
            const res = xfa.importXml(doc, ctx.gpa, data2, .{ .scripts = opts.scripts, .now = opts.now }) catch |err| return switch (err) {
                error.InvalidXfa => ctx.fail("fill: '{s}' is not XFA form data", .{p}),
                else => ctx.fail("fill: importing '{s}': {s}", .{ p, xfa.describe(err) }),
            };
            printNotes(ctx, res.notes);
        },
        .print => {},
    };
    if (draw_xfa) try flattenXfa(ctx, doc, "fill", opts.scripts, a.positional.items[0]);
    try ctx.savePdf(doc, output, .{});
}

/// --answers: a JSON array, one answer for each question the AcroForm
/// scripts ask, in order: a button of a Yes/No or OK/Cancel alert ("Yes",
/// "No", "OK", "Cancel", or its number 1 OK, 2 Cancel, 3 No, 4 Yes), the
/// text of an app.response, or null to cancel one.
fn parseAnswers(a: std.mem.Allocator, text: []const u8) ![]const pdf.acrojs.Answer {
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, text, .{});
    return (try pdf.acrojs.answersFromJson(a, v)) orelse error.InvalidAnswers;
}

/// What the scripts of an XFA form reported, on stderr.
fn printNotes(ctx: *Ctx, notes: []const xfa.Note) void {
    for (notes) |n| switch (n.level) {
        .info => {
            ctx.stderr.print("{s}: note: {s}\n", .{ ctx.prog, n.text }) catch {};
            ctx.stderr.flush() catch {};
        },
        .warning => ctx.warn("{s}", .{n.text}),
    };
}

pub fn runFdf(ctx: *Ctx, args: []const []const u8) anyerror!void {
    var a = Args.init(args);
    var password: common.Secret = .{ .name = "--password", .aliases = &.{"-p"} };
    var output: []const u8 = "-";
    var xfdf = false;
    while (try a.nextFlag(ctx.arena)) |f| {
        if (try password.take(ctx, &a, f)) continue;
        if (common.eql(f, "-o") or common.eql(f, "--output")) {
            output = try a.value(ctx, f);
        } else if (common.eql(f, "--xfdf")) {
            xfdf = true;
        } else return ctx.fail("fdf: unknown option {s}", .{f});
    }
    if (a.positional.items.len != 1) return ctx.fail("{s}", .{fdf_usage});
    const doc = try ctx.openPdf(a.positional.items[0], password.value);
    defer doc.deinit();
    const bytes = (if (xfdf) forms.generateXfdf(doc, ctx.gpa) else forms.generateFdf(doc, ctx.gpa)) catch |err|
        return ctx.fail("fdf: {s}", .{@errorName(err)});
    defer ctx.gpa.free(bytes);
    try ctx.writeOutput(output, bytes);
}

pub fn runFlatten(ctx: *Ctx, args: []const []const u8) anyerror!void {
    var a = Args.init(args);
    var password: common.Secret = .{ .name = "--password", .aliases = &.{"-p"} };
    var output: []const u8 = "-";
    var scripts = true;
    while (try a.nextFlag(ctx.arena)) |f| {
        if (try password.take(ctx, &a, f)) continue;
        if (common.eql(f, "-o") or common.eql(f, "--output")) {
            output = try a.value(ctx, f);
        } else if (common.eql(f, "--no-scripts")) {
            scripts = false;
        } else if (common.eql(f, "--no-system-fonts")) {
            ctx.no_system_fonts = true;
        } else if (common.eql(f, "--fragments")) {
            try ctx.setFragments(try a.value(ctx, f));
        } else return ctx.fail("flatten: unknown option {s}", .{f});
    }
    if (a.positional.items.len != 1) return ctx.fail("{s}", .{flatten_usage});
    const doc = try ctx.openPdf(a.positional.items[0], password.value);
    defer doc.deinit();
    try flattenXfa(ctx, doc, "flatten", scripts, a.positional.items[0]);
    forms.flatten(doc, ctx.gpa) catch |err| return ctx.fail("flatten: {s}", .{@errorName(err)});
    try ctx.savePdf(doc, output, .{});
}

pub fn runXfa(ctx: *Ctx, args: []const []const u8) anyerror!void {
    var a = Args.init(args);
    var password: common.Secret = .{ .name = "--password", .aliases = &.{"-p"} };
    var output: []const u8 = "-";
    var whole = false;
    var scripts = true;
    while (try a.nextFlag(ctx.arena)) |f| {
        if (try password.take(ctx, &a, f)) continue;
        if (common.eql(f, "-o") or common.eql(f, "--output")) {
            output = try a.value(ctx, f);
        } else if (common.eql(f, "--xdp")) {
            whole = true;
        } else if (common.eql(f, "--no-scripts")) {
            scripts = false;
        } else if (common.eql(f, "--no-system-fonts")) {
            ctx.no_system_fonts = true;
        } else if (common.eql(f, "--fragments")) {
            try ctx.setFragments(try a.value(ctx, f));
        } else return ctx.fail("xfa: unknown option {s}", .{f});
    }
    const pos = a.positional.items;
    if (pos.len == 2 and common.eql(pos[0], "export")) {
        const doc = try ctx.openPdf(pos[1], password.value);
        defer doc.deinit();
        const bytes = xfa.exportXml(doc, ctx.gpa, whole) catch |err| return switch (err) {
            error.NoXfa => ctx.fail("xfa: '{s}' has no XFA form", .{pos[1]}),
            else => ctx.fail("xfa: {s}", .{xfa.describe(err)}),
        };
        defer ctx.gpa.free(bytes);
        return ctx.writeOutput(output, bytes);
    }
    if (pos.len == 2 and common.eql(pos[0], "layout") and !whole) {
        const doc = try ctx.openPdf(pos[1], password.value);
        defer doc.deinit();
        var arena: std.heap.ArenaAllocator = .init(ctx.gpa);
        defer arena.deinit();
        const now = std.Io.Timestamp.now(ctx.io, .real).toMilliseconds();
        const view = (xfa.formView(doc, arena.allocator(), .{ .scripts = scripts, .now = now, .gpa = ctx.gpa }) catch |err|
            return ctx.fail("xfa: {s}", .{xfa.describe(err)})) orelse return ctx.fail("xfa: '{s}' has no XFA form", .{pos[1]});
        const book = try pdf.xfafont.Book.init(arena.allocator(), doc, &std_fonts);
        book.useSystemFonts(ctx.systemFonts());
        defer book.deinit();
        const res = pdf.xfalayout.layout(arena.allocator(), view, .{ .fonts = book }) catch |err|
            return ctx.fail("xfa: cannot lay out the form: {s}", .{xfa.describe(err)});
        var aw: std.Io.Writer.Allocating = .init(arena.allocator());
        try pdf.xfalayout.writeJson(res, &aw.writer);
        return ctx.writeOutput(output, aw.written());
    }
    if (pos.len == 3 and common.eql(pos[0], "import") and !whole) {
        if (common.eql(pos[1], "-") and common.eql(pos[2], "-")) return ctx.fail("xfa: the PDF and the data cannot both come from stdin", .{});
        const data = try ctx.readInput(pos[2]);
        const doc = try ctx.openPdf(pos[1], password.value);
        defer doc.deinit();
        const now = std.Io.Timestamp.now(ctx.io, .real).toMilliseconds();
        const res = xfa.importXml(doc, ctx.gpa, data, .{ .scripts = scripts, .now = now }) catch |err| return switch (err) {
            error.NoXfa => ctx.fail("xfa: '{s}' has no XFA form", .{pos[1]}),
            error.InvalidXfa => ctx.fail("xfa: '{s}' is not XFA form data, or the form's XFA is damaged", .{pos[2]}),
            error.TooComplex, error.TooDeep => ctx.fail("xfa: the form or the data is nested too deeply or too large", .{}),
            else => ctx.fail("xfa: {s}", .{xfa.describe(err)}),
        };
        printNotes(ctx, res.notes);
        return ctx.savePdf(doc, output, .{});
    }
    return ctx.fail("{s}", .{xfa_usage});
}
