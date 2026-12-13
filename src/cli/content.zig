//! CLI: list and edit what a page's own content draws.
//!
//!   pdftools content <in.pdf> [--page N] [--json]
//!   pdftools content <in.pdf> --page N (--delete IDS | --move IDS DX DY |
//!       --transform IDS A,B,C,D,E,F | --set-text ID TEXT [--size PT]
//!       [--color RRGGBB]) -o out.pdf
const std = @import("std");
const pdf = @import("pdf");
const common = @import("common.zig");
const Ctx = common.Ctx;
const Args = common.Args;
const pc = pdf.pagecontent;

pub const usage =
    \\usage: pdftools content <in.pdf|-> [--page N] [--json] [--password PW]
    \\       pdftools content <in.pdf|-> --page N EDIT -o out.pdf
    \\
    \\Lists the objects a page's own content draws: text lines, paths, images,
    \\form XObjects and groups (marked-content sequences or q..Q blocks that
    \\draw several things), with ids and bounding boxes in PDF points. --page
    \\is 1-based (default 1). EDIT is one of:
    \\
    \\  --delete IDS                  remove objects or text lines
    \\  --move IDS DX DY              move them by DX, DY points (y up)
    \\  --transform IDS A,B,C,D,E,F   apply a matrix in page space
    \\  --set-text ID TEXT [--size PT] [--color RRGGBB]
    \\                                retype a text line
    \\
    \\IDS: comma-separated ids from the listing (o3,l7). Text that follows an
    \\edited line in the same text object stays where it was. A line keeps
    \\its own font when that can draw every new character; otherwise it
    \\switches to the closest standard font (Helvetica, Times or Courier),
    \\scaled to the line's width. The content of form XObjects is not edited.
    \\
++ common.password_help;

pub fn run(ctx: *Ctx, args: []const []const u8) anyerror!void {
    var a = Args.init(args);
    var output: ?[]const u8 = null;
    var password: common.Secret = .{ .name = "--password", .aliases = &.{"--pw"} };
    var page: usize = 1;
    var json = false;
    const Edit = enum { none, delete, move, transform, set_text };
    var edit: Edit = .none;
    var ids: []const u8 = "";
    var matrix: [6]f64 = .{ 1, 0, 0, 1, 0, 0 };
    var new_text: []const u8 = "";
    var opts: pc.SetTextOptions = .{};
    while (try a.nextFlag(ctx.arena)) |f| {
        if (try password.take(ctx, &a, f)) continue;
        if (common.eql(f, "-o") or common.eql(f, "--output")) {
            output = try a.value(ctx, f);
        } else if (common.eql(f, "--page") or common.eql(f, "-p")) {
            const v = try a.value(ctx, f);
            page = std.fmt.parseInt(usize, v, 10) catch return ctx.fail("content: --page '{s}' is not a page number", .{v});
            if (page == 0) return ctx.fail("content: pages are numbered from 1", .{});
        } else if (common.eql(f, "--json")) {
            json = true;
        } else if (common.eql(f, "--delete")) {
            edit = .delete;
            ids = try a.value(ctx, f);
        } else if (common.eql(f, "--move")) {
            edit = .move;
            ids = try a.value(ctx, f);
            matrix[4] = try a.number(ctx, f);
            matrix[5] = try a.number(ctx, f);
        } else if (common.eql(f, "--transform")) {
            edit = .transform;
            ids = try a.value(ctx, f);
            const v = try a.value(ctx, f);
            var it = std.mem.tokenizeAny(u8, v, ", ");
            for (&matrix) |*m| {
                const s = it.next() orelse return ctx.fail("content: --transform needs six numbers", .{});
                m.* = std.fmt.parseFloat(f64, s) catch return ctx.fail("content: '{s}' is not a number", .{s});
            }
            if (it.next() != null) return ctx.fail("content: --transform needs six numbers", .{});
        } else if (common.eql(f, "--set-text")) {
            edit = .set_text;
            ids = try a.value(ctx, f);
            new_text = try a.value(ctx, f);
        } else if (common.eql(f, "--size")) {
            opts.size = try a.number(ctx, f);
        } else if (common.eql(f, "--color") or common.eql(f, "--colour")) {
            const v = try a.value(ctx, f);
            opts.color = parseColor(v) orelse return ctx.fail("content: --color '{s}' is not RRGGBB", .{v});
        } else return ctx.fail("content: unknown option {s}\n{s}", .{ f, usage });
    }
    if (a.positional.items.len != 1) return ctx.fail("{s}", .{usage});
    if (edit != .none and output == null) return ctx.fail("content: editing needs -o out.pdf", .{});
    if (edit == .none and output != null) return ctx.fail("content: -o is for edits (--delete, --move, --transform, --set-text)", .{});

    const doc = try ctx.openPdf(a.positional.items[0], password.value);
    defer doc.deinit();
    const count = try doc.pageCount();
    if (page > count) return ctx.fail("content: page {d} out of range (document has {d} pages)", .{ page, count });
    const p = pc.analyze(ctx.gpa, doc, page - 1) catch |err| switch (err) {
        error.TooComplex => return ctx.fail("content: page {d} is too complex to edit", .{page}),
        else => return ctx.fail("content: {s}", .{@errorName(err)}),
    };
    defer p.deinit();

    if (edit == .none) {
        if (json) {
            var jw: std.json.Stringify = .{ .writer = ctx.stdout };
            try jw.beginObject();
            try jw.objectField("page");
            try jw.write(page);
            try jw.objectField("objects");
            try pc.writeObjects(p, &jw);
            try jw.endObject();
            try ctx.stdout.writeByte('\n');
        } else try pc.writeText(p, ctx.stdout);
        try ctx.stdout.flush();
        return;
    }

    var list: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, ids, ", ");
    while (it.next()) |id| try list.append(ctx.arena, id);
    const res: anyerror!void = switch (edit) {
        .delete => pc.delete(p, list.items),
        .move, .transform => pc.transform(p, list.items, matrix),
        .set_text => blk: {
            if (list.items.len != 1) return ctx.fail("content: --set-text takes one line id", .{});
            const r = pc.setText(p, list.items[0], new_text, opts) catch |err| break :blk err;
            if (r.fallback) |f| ctx.warn("content: the line now uses {s}", .{f});
            break :blk {};
        },
        .none => unreachable,
    };
    res catch |err| switch (err) {
        error.Refused => return ctx.fail("content: {s}", .{p.message}),
        else => return ctx.fail("content: {s}", .{@errorName(err)}),
    };
    try ctx.savePdf(doc, output.?, .{});
}

fn parseColor(s_in: []const u8) ?[3]f64 {
    const s = if (s_in.len > 0 and s_in[0] == '#') s_in[1..] else s_in;
    if (s.len != 6) return null;
    var c: [3]f64 = undefined;
    for (0..3) |i| {
        const v = std.fmt.parseInt(u8, s[i * 2 .. i * 2 + 2], 16) catch return null;
        c[i] = @as(f64, @floatFromInt(v)) / 255;
    }
    return c;
}

test parseColor {
    try std.testing.expectEqual(@as(?[3]f64, .{ 1, 0, 0 }), parseColor("#ff0000"));
    try std.testing.expectEqual(@as(?[3]f64, null), parseColor("red"));
}
