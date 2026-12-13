//! CLI: pdftk-compatible front end (pdftk-java 3.x syntax).
//!
//!   pdftk <inputs> [input_pw <pws>] [<operation> <args>] [output <file>] [options]
//!
//! Inputs are files, `-` (stdin), or handle assignments (A=file.pdf).

const std = @import("std");
const pdf = @import("pdf");
const common = @import("common.zig");
const forms_cli = @import("forms.zig");
const Ctx = common.Ctx;
const Document = pdf.Document;

pub const usage =
    \\usage: pdftools pdftk <input PDFs | - | H=file.pdf ...> [input_pw <pw...>]
    \\           [<operation> <operation args>] [output <file | - >]
    \\           [encrypt_40bit | encrypt_128bit | encrypt_aes128 | encrypt_aes256]
    \\           [allow <perms...>] [owner_pw <pw>] [user_pw <pw>]
    \\           [flatten] [need_appearances] [compress | uncompress]
    \\           [keep_first_id | keep_final_id] [drop_xfa] [drop_xmp] [verbose]
    \\           [dont_ask | do_ask] [fragments <dir>]
    \\
    \\operations: cat, shuffle, burst, rotate, generate_fdf, fill_form,
    \\  background, multibackground, stamp, multistamp, dump_data, dump_data_utf8,
    \\  dump_data_fields, dump_data_fields_utf8, dump_data_annots, update_info,
    \\  update_info_utf8, attach_files, unpack_files
    \\
    \\page ranges: [handle][begin[-end[even|odd]]][north|south|east|west|left|right|down][~excl]
    \\  e.g. 1-5  A  B3-end  1-endodd  r1  5-1  A2east  1-end~3-5
    \\
    \\passwords: PROMPT in place of a password (input_pw PROMPT, A=PROMPT, owner_pw PROMPT,
    \\  user_pw PROMPT) asks for it on the terminal, without echo; a new password is asked
    \\  for twice. stdin must be a terminal then.
    \\encryption: owner_pw or user_pw without an encrypt_* keyword encrypts with AES-256
    \\  (pdftk uses RC4 128-bit); allow defaults to no permissions
    \\unpack_files: a file that exists already in the output directory is not replaced
    \\  (nothing is written then) unless dont_ask is given
    \\
    \\fragments <dir> (or --fragments <dir>; a pdftools addition): read the XFA
    \\  template fragments the forms name (usehref="lib.xdp#...") under <dir>
    \\  instead of each PDF's own directory, as 'pdftools fill --fragments DIR'
;

const operations = [_][]const u8{
    "cat",         "shuffle",          "burst",            "rotate",                "generate_fdf",
    "fill_form",   "background",       "multibackground",  "stamp",                 "multistamp",
    "dump_data",   "dump_data_utf8",   "dump_data_fields", "dump_data_fields_utf8", "dump_data_annots",
    "update_info", "update_info_utf8", "attach_files",     "unpack_files",
};

const option_words = [_][]const u8{
    "output",     "input_pw",      "encrypt_40bit", "encrypt_128bit", "encrypt_aes128",   "encrypt_aes256",
    "allow",      "owner_pw",      "user_pw",       "flatten",        "need_appearances", "compress",
    "uncompress", "keep_first_id", "keep_final_id", "drop_xfa",       "drop_xmp",         "replacement_font",
    "verbose",    "dont_ask",      "do_ask",        "fragments",      "--fragments",
};

pub fn isOperation(s: []const u8) bool {
    for (operations) |o| if (std.mem.eql(u8, o, s)) return true;
    return false;
}

fn isKeyword(s: []const u8) bool {
    if (isOperation(s)) return true;
    for (option_words) |o| if (std.mem.eql(u8, o, s)) return true;
    return false;
}

const Input = struct {
    handle: ?[]const u8,
    path: []const u8,
    password: ?[]const u8 = null,
    doc: ?*Document = null,
};

const Command = struct {
    inputs: std.ArrayList(Input) = .empty,
    op: ?[]const u8 = null,
    op_args: std.ArrayList([]const u8) = .empty,
    output: ?[]const u8 = null,
    encrypt: ?pdf.crypt.Method = null,
    owner_pw: ?[]const u8 = null,
    user_pw: ?[]const u8 = null,
    perms: ?pdf.crypt.Permissions = null,
    flatten: bool = false,
    need_appearances: bool = false,
    compress: bool = false,
    uncompress: bool = false,
    keep_final_id: bool = false,
    drop_xfa: bool = false,
    drop_xmp: bool = false,
    verbose: bool = false,
    /// dont_ask: unpack_files replaces existing files.
    dont_ask: bool = false,
    /// `fragments DIR`: where XFA template fragments are read.
    fragments: ?[]const u8 = null,
};

pub fn run(ctx: *Ctx, args: []const []const u8) anyerror!void {
    if (args.len == 0 or common.eql(args[0], "--help") or common.eql(args[0], "help")) {
        try ctx.stdout.print("{s}\n", .{usage});
        return;
    }
    var cmd = try parse(ctx, args);
    defer for (cmd.inputs.items) |in| if (in.doc) |d| d.deinit();
    try askPasswords(ctx, &cmd, common.promptPassword);
    try execute(ctx, &cmd);
}

fn parse(ctx: *Ctx, args: []const []const u8) !Command {
    const a = ctx.arena;
    var cmd: Command = .{};
    var i: usize = 0;
    while (i < args.len and !isKeyword(args[i])) : (i += 1) {
        const arg = args[i];
        if (std.mem.indexOfScalar(u8, arg, '=')) |eq| {
            const h = arg[0..eq];
            var all_upper = h.len > 0;
            for (h) |c| if (!std.ascii.isUpper(c)) {
                all_upper = false;
            };
            if (all_upper) {
                try cmd.inputs.append(a, .{ .handle = h, .path = arg[eq + 1 ..] });
                continue;
            }
        }
        try cmd.inputs.append(a, .{ .handle = null, .path = arg });
    }
    if (cmd.inputs.items.len == 0) return ctx.fail("no input PDF given\n{s}", .{usage});

    while (i < args.len) {
        const kw = args[i];
        i += 1;
        if (isOperation(kw)) {
            if (cmd.op != null) return ctx.fail("only one operation may be given (got '{s}' after '{s}')", .{ kw, cmd.op.? });
            cmd.op = kw;
            while (i < args.len and !isKeyword(args[i])) : (i += 1) try cmd.op_args.append(a, args[i]);
            // attach_files may be followed by `to_page N`, which is not a keyword.
        } else if (common.eql(kw, "input_pw")) {
            var k: usize = 0;
            while (i < args.len and !isKeyword(args[i])) : (i += 1) {
                const pw = args[i];
                if (std.mem.indexOfScalar(u8, pw, '=')) |eq| {
                    const h = pw[0..eq];
                    for (cmd.inputs.items) |*in| if (in.handle) |ih| if (common.eql(ih, h)) {
                        in.password = pw[eq + 1 ..];
                    };
                } else {
                    if (k < cmd.inputs.items.len) cmd.inputs.items[k].password = pw;
                    k += 1;
                }
            }
        } else if (common.eql(kw, "output")) {
            if (i >= args.len) return ctx.fail("missing filename after 'output'", .{});
            cmd.output = args[i];
            i += 1;
        } else if (common.eql(kw, "encrypt_40bit")) {
            cmd.encrypt = .rc4_40;
        } else if (common.eql(kw, "encrypt_128bit")) {
            cmd.encrypt = .rc4_128;
        } else if (common.eql(kw, "encrypt_aes128")) {
            cmd.encrypt = .aes_128;
        } else if (common.eql(kw, "encrypt_aes256")) {
            cmd.encrypt = .aes_256;
        } else if (common.eql(kw, "owner_pw")) {
            if (i >= args.len) return ctx.fail("missing password after 'owner_pw'", .{});
            cmd.owner_pw = args[i];
            i += 1;
        } else if (common.eql(kw, "user_pw")) {
            if (i >= args.len) return ctx.fail("missing password after 'user_pw'", .{});
            cmd.user_pw = args[i];
            i += 1;
        } else if (common.eql(kw, "allow")) {
            var p = pdf.crypt.Permissions.none;
            while (i < args.len and !isKeyword(args[i])) : (i += 1) {
                try applyPermission(ctx, &p, args[i]);
            }
            cmd.perms = p;
        } else if (common.eql(kw, "flatten")) {
            cmd.flatten = true;
        } else if (common.eql(kw, "need_appearances")) {
            cmd.need_appearances = true;
        } else if (common.eql(kw, "compress")) {
            cmd.compress = true;
        } else if (common.eql(kw, "uncompress")) {
            cmd.uncompress = true;
        } else if (common.eql(kw, "keep_final_id")) {
            cmd.keep_final_id = true;
        } else if (common.eql(kw, "keep_first_id")) {
            cmd.keep_final_id = false;
        } else if (common.eql(kw, "drop_xfa")) {
            cmd.drop_xfa = true;
        } else if (common.eql(kw, "drop_xmp")) {
            cmd.drop_xmp = true;
        } else if (common.eql(kw, "replacement_font")) {
            if (i < args.len) i += 1; // accepted for compatibility; not used
        } else if (common.eql(kw, "verbose")) {
            cmd.verbose = true;
        } else if (common.eql(kw, "fragments") or common.eql(kw, "--fragments")) {
            if (i >= args.len) return ctx.fail("missing directory after '{s}'", .{kw});
            cmd.fragments = args[i];
            i += 1;
        } else if (common.eql(kw, "dont_ask")) {
            cmd.dont_ask = true;
        } else if (common.eql(kw, "do_ask")) {
            cmd.dont_ask = false;
        } else {
            return ctx.fail("unexpected argument '{s}'", .{kw});
        }
    }
    return cmd;
}

/// pdftk's keyword for a password to be asked for.
const prompt_keyword = "PROMPT";

/// Replace the passwords given as PROMPT with ones asked for by `ask`
/// (common.promptPassword: on the terminal, without echo): an input's
/// once, a new owner or user password twice. `ask` returns null when it
/// cannot ask (stdin is not a terminal), which is an error.
fn askPasswords(ctx: *Ctx, cmd: *Command, comptime ask: anytype) !void {
    for (cmd.inputs.items) |*in| if (in.password) |pw| if (common.eql(pw, prompt_keyword)) {
        const label = if (common.eql(in.path, "-")) "stdin" else in.path;
        const prompt = try std.fmt.allocPrint(ctx.arena, "Password for '{s}': ", .{label});
        in.password = try askOnce(ctx, ask, prompt, "input_pw");
    };
    if (cmd.owner_pw) |pw| if (common.eql(pw, prompt_keyword)) {
        cmd.owner_pw = try askNew(ctx, ask, "Owner password for the output: ", "owner_pw");
    };
    if (cmd.user_pw) |pw| if (common.eql(pw, prompt_keyword)) {
        cmd.user_pw = try askNew(ctx, ask, "User password for the output: ", "user_pw");
    };
}

fn askOnce(ctx: *Ctx, comptime ask: anytype, prompt: []const u8, keyword: []const u8) ![]const u8 {
    return (try ask(ctx, prompt)) orelse
        ctx.fail("{s} PROMPT asks for the password on the terminal, but stdin is not a terminal", .{keyword});
}

fn askNew(ctx: *Ctx, comptime ask: anytype, prompt: []const u8, keyword: []const u8) ![]const u8 {
    const pw = try askOnce(ctx, ask, prompt, keyword);
    const again = try askOnce(ctx, ask, "Repeat it: ", keyword);
    if (!common.eql(pw, again)) return ctx.fail("{s}: the passwords do not match", .{keyword});
    return pw;
}

fn applyPermission(ctx: *Ctx, p: *pdf.crypt.Permissions, name: []const u8) !void {
    const eq = std.ascii.eqlIgnoreCase;
    if (eq(name, "Printing")) {
        p.print = true;
        p.print_high = true;
    } else if (eq(name, "DegradedPrinting")) {
        p.print = true;
    } else if (eq(name, "ModifyContents")) {
        p.modify = true;
        p.assemble = true;
    } else if (eq(name, "Assembly")) {
        p.assemble = true;
    } else if (eq(name, "CopyContents")) {
        p.copy = true;
        p.accessibility = true;
    } else if (eq(name, "ScreenReaders")) {
        p.accessibility = true;
    } else if (eq(name, "ModifyAnnotations")) {
        p.annotate = true;
        p.fill_forms = true;
    } else if (eq(name, "FillIn")) {
        p.fill_forms = true;
    } else if (eq(name, "AllFeatures")) {
        p.* = .all;
    } else return ctx.fail("unknown permission '{s}' for allow", .{name});
}

fn openInputs(ctx: *Ctx, cmd: *Command) !void {
    if (cmd.fragments) |dir| try ctx.setFragments(dir);
    var stdin_used = false;
    for (cmd.inputs.items) |*in| {
        if (common.eql(in.path, "-")) {
            if (stdin_used) return ctx.fail("stdin ('-') can only be used for one input", .{});
            stdin_used = true;
        }
        const label = if (common.eql(in.path, "-")) "stdin" else in.path;
        const bytes = try ctx.readInput(in.path);
        const doc = try ctx.openPdfBytes(bytes, label, in.password);
        in.doc = doc;
        ctx.useFragments(doc, in.path);
    }
}

fn findInput(ctx: *Ctx, cmd: *Command, handle: ?[]const u8, token: []const u8) !usize {
    const h = handle orelse return 0;
    for (cmd.inputs.items, 0..) |in, k| if (in.handle) |ih| if (common.eql(ih, h)) return k;
    return ctx.fail("given handle has no associated file: {s}, used here: {s}", .{ h, token });
}

/// Expand page range arguments into page selections.
fn selections(ctx: *Ctx, cmd: *Command, tokens: []const []const u8) ![]pdf.ops.PageSel {
    const a = ctx.arena;
    var out: std.ArrayList(pdf.ops.PageSel) = .empty;
    if (tokens.len == 0) {
        for (cmd.inputs.items, 0..) |in, k| {
            const n = try in.doc.?.pageCount();
            for (0..n) |p| try out.append(a, .{ .input = k, .page = @intCast(p) });
        }
        return out.toOwnedSlice(a);
    }
    for (tokens) |tok| {
        const r = pdf.pagespec.parse(a, tok) catch return ctx.fail("invalid page range '{s}'", .{tok});
        const k = try findInput(ctx, cmd, r.handle, tok);
        const doc = cmd.inputs.items[k].doc.?;
        const idx = r.resolve(a, try doc.pageCount()) catch return ctx.fail("page range '{s}' is out of range (input has {d} pages)", .{ tok, try doc.pageCount() });
        for (idx) |p| try out.append(a, .{ .input = k, .page = p, .rotation = r.rotation });
    }
    return out.toOwnedSlice(a);
}

fn saveOptions(ctx: *Ctx, cmd: *const Command) pdf.SaveOptions {
    var opts: pdf.SaveOptions = .{};
    if (cmd.uncompress) opts.uncompress = true;
    if (cmd.compress) {
        opts.object_streams = true;
    }
    if (cmd.encrypt != null or cmd.owner_pw != null or cmd.user_pw != null) {
        opts.encrypt = .{
            // pdftk's default is RC4 128-bit; pdftools encrypt's and the editor's is AES-256.
            .method = cmd.encrypt orelse .aes_256,
            .user_password = cmd.user_pw orelse "",
            .owner_password = cmd.owner_pw orelse "",
            .permissions = cmd.perms orelse .none,
            .io = ctx.io,
        };
    }
    return opts;
}

/// Apply output-time options (flatten, drop_xfa, ...) and write to
/// `output_override`, or the command's `output`.
fn finish(ctx: *Ctx, cmd: *const Command, doc: *Document, output_override: ?[]const u8) !void {
    const gpa = ctx.gpa;
    if (cmd.need_appearances) {
        if (doc.catalog() catch null) |cat| if (doc.getDict(cat, "AcroForm") catch null) |af| {
            try af.put(doc.allocator(), "NeedAppearances", .{ .boolean = true });
        };
    }
    if (cmd.flatten) {
        // An XFA-only form's pages are drawn from its template first.
        const path: ?[]const u8 = if (cmd.inputs.items.len == 1) cmd.inputs.items[0].path else null;
        _ = forms_cli.drawXfaPages(ctx, doc, true, path) catch |err| return ctx.fail("flatten failed: {s}", .{pdf.xfa.describe(err)});
        pdf.forms.flatten(doc, gpa) catch |err| return ctx.fail("flatten failed: {s}", .{@errorName(err)});
    }
    if (cmd.drop_xfa) pdf.forms.dropXfa(doc) catch |err| return ctx.fail("drop_xfa failed: {s}", .{@errorName(err)});
    if (cmd.drop_xmp) {
        const cat = try doc.catalog();
        _ = cat.remove("Metadata");
    }
    const out = output_override orelse cmd.output orelse return ctx.fail("missing 'output <file>'", .{});
    try ctx.savePdf(doc, out, saveOptions(ctx, cmd));
}

fn requireOutput(ctx: *Ctx, cmd: *const Command) ![]const u8 {
    return cmd.output orelse ctx.fail("missing 'output <file>' for {s}", .{cmd.op orelse "cat"});
}

fn execute(ctx: *Ctx, cmd: *Command) !void {
    const gpa = ctx.gpa;
    try openInputs(ctx, cmd);
    const first = cmd.inputs.items[0].doc.?;
    const op = cmd.op orelse {
        // Filter mode: one input, output options only.
        if (cmd.inputs.items.len > 1) return runCat(ctx, cmd, false);
        return finish(ctx, cmd, first, null);
    };

    if (common.eql(op, "cat")) return runCat(ctx, cmd, false);
    if (common.eql(op, "shuffle")) return runCat(ctx, cmd, true);
    if (common.eql(op, "rotate")) {
        const a = ctx.arena;
        var rotations = try a.alloc(pdf.pagespec.Rotation, try first.pageCount());
        @memset(rotations, .none);
        for (cmd.op_args.items) |tok| {
            const r = pdf.pagespec.parse(a, tok) catch return ctx.fail("invalid page range '{s}'", .{tok});
            const idx = r.resolve(a, rotations.len) catch return ctx.fail("page range '{s}' is out of range", .{tok});
            for (idx) |p| rotations[p] = r.rotation;
        }
        for (rotations, 0..) |r, p| if (r != .none) try pdf.ops.rotatePages(first, &.{@intCast(p)}, r);
        return finish(ctx, cmd, first, null);
    }
    if (common.eql(op, "burst")) return runBurst(ctx, cmd);
    if (common.eql(op, "background") or common.eql(op, "multibackground") or
        common.eql(op, "stamp") or common.eql(op, "multistamp"))
    {
        if (cmd.op_args.items.len != 1) return ctx.fail("{s} takes exactly one PDF filename", .{op});
        const ov = try ctx.openPdf(cmd.op_args.items[0], null);
        defer ov.deinit();
        const is_bg = std.mem.endsWith(u8, op, "background");
        pdf.ops.overlayPdf(first, ov, .{
            .mode = if (is_bg) .background else .stamp,
            .multi = std.mem.startsWith(u8, op, "multi"),
        }) catch |err| return ctx.fail("{s} failed: {s}", .{ op, @errorName(err) });
        return finish(ctx, cmd, first, null);
    }
    if (common.eql(op, "fill_form")) {
        if (cmd.op_args.items.len != 1) return ctx.fail("fill_form takes one FDF, XFDF or JSON file (or -)", .{});
        const data = try ctx.readInput(cmd.op_args.items[0]);
        // As pdftk, without running the scripts of an XFA form; the
        // AcroForm's JavaScript runs (pdftools fill --no-scripts skips it),
        // and its warnings (rejected values, script errors) are shown.
        const path = cmd.inputs.items[0].path;
        const report = pdf.forms.fillForm(first, gpa, data, .{
            .need_appearances = cmd.need_appearances,
            .xfa_scripts = false,
            .file_name = if (common.eql(path, "-")) "document.pdf" else path,
        }) catch |err|
            return ctx.fail("fill_form failed: {s}", .{@errorName(err)});
        for (report.notes) |n| if (n.level == .warning) ctx.warn("{s}", .{n.text});
        return finish(ctx, cmd, first, null);
    }
    if (common.eql(op, "generate_fdf")) {
        const fdf = pdf.forms.generateFdf(first, gpa) catch |err| return ctx.fail("generate_fdf failed: {s}", .{@errorName(err)});
        defer gpa.free(fdf);
        return ctx.writeOutput(cmd.output orelse "-", fdf);
    }
    if (common.eql(op, "dump_data") or common.eql(op, "dump_data_utf8")) {
        var aw: std.Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();
        try pdf.meta.dumpData(first, gpa, &aw.writer, common.eql(op, "dump_data_utf8"));
        return ctx.writeOutput(cmd.output orelse "-", aw.written());
    }
    if (common.eql(op, "dump_data_fields") or common.eql(op, "dump_data_fields_utf8")) {
        var aw: std.Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();
        pdf.forms.dumpDataFields(first, gpa, &aw.writer, common.eql(op, "dump_data_fields_utf8")) catch |err|
            return ctx.fail("dump_data_fields failed: {s}", .{@errorName(err)});
        return ctx.writeOutput(cmd.output orelse "-", aw.written());
    }
    if (common.eql(op, "dump_data_annots")) {
        var aw: std.Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();
        try dumpAnnots(first, ctx.arena, &aw.writer);
        return ctx.writeOutput(cmd.output orelse "-", aw.written());
    }
    if (common.eql(op, "update_info") or common.eql(op, "update_info_utf8")) {
        if (cmd.op_args.items.len != 1) return ctx.fail("{s} takes one filename (or -)", .{op});
        const data = try ctx.readInput(cmd.op_args.items[0]);
        try pdf.meta.updateInfo(first, gpa, data, common.eql(op, "update_info_utf8"));
        return finish(ctx, cmd, first, null);
    }
    if (common.eql(op, "attach_files")) {
        var files = cmd.op_args.items;
        var to_page: ?u32 = null;
        if (files.len >= 2 and common.eql(files[files.len - 2], "to_page")) {
            const pn = std.fmt.parseInt(u32, files[files.len - 1], 10) catch return ctx.fail("invalid to_page number", .{});
            const n = try first.pageCount();
            if (pn < 1 or pn > n) return ctx.fail("to_page {d} is out of range (1-{d})", .{ pn, n });
            to_page = pn - 1;
            files = files[0 .. files.len - 2];
        }
        if (files.len == 0) return ctx.fail("attach_files needs at least one file", .{});
        for (files) |f| {
            const data = try ctx.readInput(f);
            try pdf.attach.add(first, f, data, .{ .page = to_page });
        }
        return finish(ctx, cmd, first, null);
    }
    if (common.eql(op, "unpack_files")) {
        const dir = cmd.output orelse ".";
        const atts = try pdf.attach.list(first, ctx.arena);
        // As pdftk, dont_ask lets existing files be replaced.
        const written = try common.extractAttachments(ctx, atts, dir, cmd.dont_ask, "dont_ask");
        if (cmd.verbose) for (written) |path| try ctx.stdout.print("unpacked {s}\n", .{path});
        return;
    }
    return ctx.fail("operation '{s}' is not supported", .{op});
}

fn runCat(ctx: *Ctx, cmd: *Command, shuffle: bool) !void {
    var docs = try ctx.arena.alloc(*Document, cmd.inputs.items.len);
    for (cmd.inputs.items, 0..) |in, k| docs[k] = in.doc.?;
    var items: []pdf.ops.PageSel = undefined;
    if (!shuffle) {
        items = try selections(ctx, cmd, cmd.op_args.items);
    } else {
        // Collate: take one page from each range in turn.
        const a = ctx.arena;
        var groups: std.ArrayList([]pdf.ops.PageSel) = .empty;
        const toks = cmd.op_args.items;
        if (toks.len == 0) {
            for (0..cmd.inputs.items.len) |k| {
                const n = try docs[k].pageCount();
                var g = try a.alloc(pdf.ops.PageSel, n);
                for (0..n) |p| g[p] = .{ .input = k, .page = @intCast(p) };
                try groups.append(a, g);
            }
        } else for (toks) |t| try groups.append(a, try selections(ctx, cmd, &.{t}));
        var out: std.ArrayList(pdf.ops.PageSel) = .empty;
        var round: usize = 0;
        while (true) : (round += 1) {
            var any = false;
            for (groups.items) |g| if (round < g.len) {
                try out.append(a, g[round]);
                any = true;
            };
            if (!any) break;
        }
        items = out.items;
    }
    const result = pdf.ops.assemble(ctx.gpa, docs, items) catch |err| return ctx.fail("cat failed: {s}", .{@errorName(err)});
    defer result.deinit();
    try finish(ctx, cmd, result, null);
}

fn runBurst(ctx: *Ctx, cmd: *Command) !void {
    const gpa = ctx.gpa;
    const src = cmd.inputs.items[0].doc.?;
    const pattern = cmd.output orelse "pg_%04d.pdf";
    try checkPattern(ctx, pattern);
    const n = try src.pageCount();
    for (0..n) |p| {
        const out = try pdf.ops.assemble(gpa, &.{src}, &.{.{ .page = @intCast(p) }});
        defer out.deinit();
        const name = try formatPattern(ctx.arena, pattern, p + 1);
        try finish(ctx, cmd, out, name);
        if (cmd.verbose) try ctx.stdout.print("wrote {s}\n", .{name});
    }
    // pdftk also writes doc_data.txt next to the pages.
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try pdf.meta.dumpData(src, gpa, &aw.writer, false);
    const dir = std.fs.path.dirname(pattern) orelse ".";
    try ctx.writeOutput(try std.fs.path.join(ctx.arena, &.{ dir, "doc_data.txt" }), aw.written());
}

/// The widest a pattern's number may be padded (%0255d): a longer name
/// cannot be made on common file systems.
pub const max_pattern_width = 255;

/// Fails when `pattern` pads its number wider than max_pattern_width.
pub fn checkPattern(ctx: *Ctx, pattern: []const u8) !void {
    _ = formatPattern(ctx.arena, pattern, 1) catch |err| switch (err) {
        error.PatternTooWide => return ctx.fail("the output name pattern '{s}' pads its number to more than {d} characters", .{ pattern, max_pattern_width }),
        else => |e| return e,
    };
}

/// Expand a printf-style %d / %0Nd in `pattern` with `n`
/// (error.PatternTooWide for a width over max_pattern_width).
pub fn formatPattern(alloc: std.mem.Allocator, pattern: []const u8, n: usize) ![]u8 {
    const pct = std.mem.indexOfScalar(u8, pattern, '%') orelse
        return std.fmt.allocPrint(alloc, "{s}_{d:0>4}.pdf", .{ std.mem.trimEnd(u8, pattern, ".pdf"), n });
    var j = pct + 1;
    var zero = false;
    if (j < pattern.len and pattern[j] == '0') {
        zero = true;
        j += 1;
    }
    var width: usize = 0;
    while (j < pattern.len and std.ascii.isDigit(pattern[j])) : (j += 1) width = @min(width * 10 + (pattern[j] - '0'), max_pattern_width + 1);
    if (j >= pattern.len or pattern[j] != 'd') return alloc.dupe(u8, pattern);
    if (width > max_pattern_width) return error.PatternTooWide;
    var num_buf: [32]u8 = undefined;
    const digits = std.fmt.bufPrint(&num_buf, "{d}", .{n}) catch unreachable;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(alloc, pattern[0..pct]);
    if (digits.len < width) try out.appendNTimes(alloc, if (zero) '0' else ' ', width - digits.len);
    try out.appendSlice(alloc, digits);
    try out.appendSlice(alloc, pattern[j + 1 ..]);
    return out.toOwnedSlice(alloc);
}

/// pdftk dump_data_annots: every /Type /Annot annotation with its raw /Rect,
/// plus the URI of URI link actions. Strings are XML-escaped.
fn dumpAnnots(doc: *Document, a: std.mem.Allocator, w: *std.Io.Writer) !void {
    const pages = try doc.pages();
    try w.print("NumberOfPages: {d}\n", .{pages.len});
    const root = try doc.catalog();
    if (try doc.getDict(root, "URI")) |uri| if (try doc.getString(uri, "Base")) |base| {
        try w.writeAll("PdfUriBase: ");
        try pdf.meta.writeDumpValue(w, try pdf.textstr.toUtf8(a, base), false);
        try w.writeByte('\n');
    };
    for (pages, 0..) |_, i| {
        const pd = try doc.pageDict(i);
        const annots = (try doc.getArray(pd, "Annots")) orelse continue;
        for (annots.items) |item| {
            const ad = (try doc.resolveDict(item)) orelse continue;
            const t = (try doc.getName(ad, "Type")) orelse continue;
            if (!std.mem.eql(u8, t, "Annot")) continue;
            try w.writeAll("---\n");
            const subtype = try doc.getName(ad, "Subtype");
            if (subtype) |st| try w.print("AnnotSubtype: {s}\n", .{st});
            // A missing or malformed /Rect prints as zeros, as in pdftk.
            var rect: [4]f64 = .{ 0, 0, 0, 0 };
            if (try doc.getArray(ad, "Rect")) |r| if (r.items.len == 4) {
                for (r.items, 0..) |v, k| rect[k] = (try doc.resolve(v)).asNumber() orelse 0;
            };
            try w.writeAll("AnnotRect:");
            for (rect) |v| {
                try w.writeByte(' ');
                try writeJavaFloat(w, @floatCast(v));
            }
            try w.print("\nAnnotPageNumber: {d}\n", .{i + 1});
            if (subtype == null or !std.mem.eql(u8, subtype.?, "Link")) continue;
            const action = (try doc.getDict(ad, "A")) orelse continue;
            const s = (try doc.getName(action, "S")) orelse continue;
            if (!std.mem.eql(u8, s, "URI")) continue;
            try w.writeAll("AnnotActionSubtype: URI\n");
            if (try doc.getString(action, "URI")) |uri| {
                try w.writeAll("AnnotActionURI: ");
                try pdf.meta.writeDumpValue(w, try pdf.textstr.toUtf8(a, uri), false);
                try w.writeByte('\n');
            }
        }
    }
}

/// Java's Float.toString: shortest round-trip digits, at least one decimal,
/// scientific notation ("1.0E7", "1.0E-4") outside [1e-3, 1e7).
fn writeJavaFloat(w: *std.Io.Writer, v: f32) !void {
    if (std.math.isNan(v)) return w.writeAll("NaN");
    if (std.math.isInf(v)) return w.writeAll(if (v > 0) "Infinity" else "-Infinity");
    var buf: [64]u8 = undefined;
    const mag = @abs(v);
    if (mag != 0 and (mag < 1e-3 or mag >= 1e7)) {
        const e = try std.fmt.bufPrint(&buf, "{e}", .{v});
        const x = std.mem.indexOfScalar(u8, e, 'e').?;
        try w.writeAll(e[0..x]);
        if (std.mem.indexOfScalar(u8, e[0..x], '.') == null) try w.writeAll(".0");
        try w.print("E{s}", .{e[x + 1 ..]});
        return;
    }
    const d = try std.fmt.bufPrint(&buf, "{d}", .{v});
    try w.writeAll(d);
    if (std.mem.indexOfScalar(u8, d, '.') == null) try w.writeAll(".0");
}

test writeJavaFloat {
    const cases = [_]struct { f32, []const u8 }{
        .{ 150, "150.0" },                  .{ 100.5, "100.5" },   .{ 50.123456, "50.123455" },
        .{ 1e7, "1.0E7" },                  .{ 0.0001, "1.0E-4" }, .{ 0.001, "0.001" },
        .{ 123456.789, "123456.79" },       .{ -5, "-5.0" },       .{ 0, "0.0" },
        .{ std.math.inf(f32), "Infinity" }, .{ 1.5e-5, "1.5E-5" },
    };
    for (cases) |c| {
        var buf: [64]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try writeJavaFloat(&w, c[0]);
        try std.testing.expectEqualStrings(c[1], w.buffered());
    }
}

test "formatPattern" {
    const a = std.testing.allocator;
    const s = try formatPattern(a, "out/pg_%04d.pdf", 7);
    defer a.free(s);
    try std.testing.expectEqualStrings("out/pg_0007.pdf", s);
    const t = try formatPattern(a, "page%d.pdf", 12);
    defer a.free(t);
    try std.testing.expectEqualStrings("page12.pdf", t);
    // A huge width neither overflows nor allocates: it is refused.
    try std.testing.expectError(error.PatternTooWide, formatPattern(a, "%99999999999999999999999d", 1));
    try std.testing.expectError(error.PatternTooWide, formatPattern(a, "%0256d.pdf", 1));
    const u = try formatPattern(a, "%0255d", 1);
    defer a.free(u);
    try std.testing.expectEqual(@as(usize, 255), u.len);
    // Not a %d: kept as it is, whatever the digits.
    const v = try formatPattern(a, "%999999999x.pdf", 1);
    defer a.free(v);
    try std.testing.expectEqualStrings("%999999999x.pdf", v);
}

/// A password made at run time, for tests.
fn testPassword(a: std.mem.Allocator) ![]const u8 {
    var raw: [8]u8 = undefined;
    std.testing.io.random(&raw);
    return std.fmt.allocPrint(a, "{x}", .{&raw});
}

/// Answers for askPasswords in tests, in order; null: not a terminal.
const TestAnswers = struct {
    var answers: []const ?[]const u8 = &.{};
    var asked: usize = 0;

    fn set(list: []const ?[]const u8) void {
        answers = list;
        asked = 0;
    }

    fn ask(_: *Ctx, _: []const u8) !?[]const u8 {
        defer asked += 1;
        return answers[asked];
    }
};

test "PROMPT asks for the passwords; a new one twice" {
    const t = std.testing;
    var tc: common.TestCtx = undefined;
    tc.init();
    defer tc.deinit();
    const ctx = &tc.ctx;
    const a = ctx.arena;
    const in_pw = try testPassword(a);
    const owner = try testPassword(a);
    const user = try testPassword(a);

    var cmd = try parse(ctx, &.{ "A=in.pdf", "B=b.pdf", "input_pw", "A=PROMPT", "output", "o.pdf", "owner_pw", "PROMPT", "user_pw", "PROMPT" });
    TestAnswers.set(&.{ in_pw, owner, owner, user, user });
    try askPasswords(ctx, &cmd, TestAnswers.ask);
    try t.expectEqual(@as(usize, 5), TestAnswers.asked);
    try t.expectEqualStrings(in_pw, cmd.inputs.items[0].password.?);
    try t.expect(cmd.inputs.items[1].password == null);
    try t.expectEqualStrings(owner, cmd.owner_pw.?);
    try t.expectEqualStrings(user, cmd.user_pw.?);

    // In input order, too.
    cmd = try parse(ctx, &.{ "in.pdf", "input_pw", "PROMPT", "cat", "output", "o.pdf" });
    TestAnswers.set(&.{in_pw});
    try askPasswords(ctx, &cmd, TestAnswers.ask);
    try t.expectEqualStrings(in_pw, cmd.inputs.items[0].password.?);

    // Only PROMPT itself asks.
    cmd = try parse(ctx, &.{ "in.pdf", "input_pw", "prompt", "output", "o.pdf", "user_pw", "PROMPTS" });
    TestAnswers.set(&.{});
    try askPasswords(ctx, &cmd, TestAnswers.ask);
    try t.expectEqualStrings("prompt", cmd.inputs.items[0].password.?);
    try t.expectEqualStrings("PROMPTS", cmd.user_pw.?);

    // A new password typed differently the second time is refused.
    cmd = try parse(ctx, &.{ "in.pdf", "output", "o.pdf", "user_pw", "PROMPT" });
    TestAnswers.set(&.{ user, owner });
    try t.expectError(error.CommandFailed, askPasswords(ctx, &cmd, TestAnswers.ask));
    try t.expect(std.mem.indexOf(u8, tc.errors(), "do not match") != null);

    // Without a terminal it fails rather than use "PROMPT" as the password.
    cmd = try parse(ctx, &.{ "in.pdf", "output", "o.pdf", "owner_pw", "PROMPT" });
    TestAnswers.set(&.{null});
    try t.expectError(error.CommandFailed, askPasswords(ctx, &cmd, TestAnswers.ask));
    try t.expect(std.mem.indexOf(u8, tc.errors(), "owner_pw PROMPT asks for the password on the terminal") != null);
}

test "a password without encrypt_* encrypts with AES-256" {
    const t = std.testing;
    var tc: common.TestCtx = undefined;
    tc.init();
    defer tc.deinit();
    const ctx = &tc.ctx;
    const pw = try testPassword(ctx.arena);
    const cases = [_]struct { ?[]const u8, pdf.crypt.Method }{
        .{ null, .aes_256 },
        .{ "encrypt_40bit", .rc4_40 },
        .{ "encrypt_128bit", .rc4_128 },
        .{ "encrypt_aes128", .aes_128 },
        .{ "encrypt_aes256", .aes_256 },
    };
    for (cases) |c| for ([_][]const u8{ "owner_pw", "user_pw" }) |kw| {
        var args: std.ArrayList([]const u8) = .empty;
        try args.appendSlice(ctx.arena, &.{ "in.pdf", "output", "o.pdf", kw, pw });
        if (c[0]) |e| try args.append(ctx.arena, e);
        const cmd = try parse(ctx, args.items);
        try t.expectEqual(c[1], saveOptions(ctx, &cmd).encrypt.?.method);
    };
    // No password, no encryption keyword: not encrypted.
    const plain = try parse(ctx, &.{ "in.pdf", "output", "o.pdf" });
    try t.expect(saveOptions(ctx, &plain).encrypt == null);
}

test "unpack_files keeps existing files unless dont_ask" {
    const t = std.testing;
    var tc: common.TestCtx = undefined;
    tc.init();
    defer tc.deinit();
    const ctx = &tc.ctx;
    const a = ctx.arena;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try a.dupe(u8, buf[0..try tmp.dir.realPath(io, &buf)]);

    const base = try pdf.document.buildTestPdf(t.allocator, 1);
    defer t.allocator.free(base);
    const doc = try Document.open(t.allocator, base, .{});
    defer doc.deinit();
    try pdf.attach.add(doc, ".bashrc", "evil", .{});
    try pdf.attach.add(doc, "notes.txt", "notes", .{});
    const bytes = try pdf.writer.saveToBytes(doc, t.allocator, .{});
    defer t.allocator.free(bytes);
    try tmp.dir.writeFile(io, .{ .sub_path = "in.pdf", .data = bytes });
    try tmp.dir.writeFile(io, .{ .sub_path = ".bashrc", .data = "# mine" });
    const in = try std.fs.path.join(a, &.{ root, "in.pdf" });

    // Refused before anything is written.
    try t.expectError(error.CommandFailed, run(ctx, &.{ in, "unpack_files", "output", root }));
    try t.expect(std.mem.indexOf(u8, tc.errors(), "dont_ask") != null);
    try t.expectEqualStrings("# mine", try tmp.dir.readFileAlloc(io, ".bashrc", a, .limited(64)));
    try t.expectError(error.FileNotFound, tmp.dir.statFile(io, "notes.txt", .{}));

    try run(ctx, &.{ in, "unpack_files", "output", root, "dont_ask" });
    try t.expectEqualStrings("evil", try tmp.dir.readFileAlloc(io, ".bashrc", a, .limited(64)));
    try t.expectEqualStrings("notes", try tmp.dir.readFileAlloc(io, "notes.txt", a, .limited(64)));
}

test "burst refuses a pattern padded wider than a file name" {
    var tc: common.TestCtx = undefined;
    tc.init();
    defer tc.deinit();
    try std.testing.expectError(error.CommandFailed, checkPattern(&tc.ctx, "%999999999d.pdf"));
    try std.testing.expect(std.mem.indexOf(u8, tc.errors(), "more than 255 characters") != null);
    try checkPattern(&tc.ctx, "pg_%04d.pdf");
    try checkPattern(&tc.ctx, "no-number.pdf");
}
