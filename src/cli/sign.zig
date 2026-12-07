//! Digital signatures: `signatures` (verify) and `sign`.

const std = @import("std");
const pdf = @import("pdf");
const common = @import("common.zig");
const Ctx = common.Ctx;
const Args = common.Args;
const signature = pdf.signature;

pub const signatures_usage =
    \\usage: pdftools signatures <in.pdf> [--json] [--trust roots.pem]... [--no-system-trust]
    \\         [--password PW]
    \\  lists every signature field and checks each signature:
    \\    integrity    the signed bytes are unchanged and the signature verifies
    \\    coverage     what the signature covers; incremental updates made after it
    \\    certificate  the signer's certificate was valid at the signing time
    \\    trust        the certificate chains to a trusted root (the system's store
    \\                 and --trust files); revocation is not checked
    \\  supported: adbe.pkcs7.detached, ETSI.CAdES.detached, adbe.pkcs7.sha1, ETSI.RFC3161
    \\  exit status 1 when a signature is broken (integrity or byte range failed)
;

pub fn runSignatures(ctx: *Ctx, args: []const []const u8) anyerror!void {
    var a = Args.init(args);
    var password: ?[]const u8 = null;
    var json = false;
    var system = true;
    var trust: std.ArrayList([]const u8) = .empty;
    while (try a.nextFlag(ctx.arena)) |f| {
        if (common.eql(f, "--json")) {
            json = true;
        } else if (common.eql(f, "--trust")) {
            try trust.append(ctx.arena, try a.value(ctx, f));
        } else if (common.eql(f, "--no-system-trust")) {
            system = false;
        } else if (common.eql(f, "--password")) {
            password = try a.value(ctx, f);
        } else return ctx.fail("unknown option '{s}'\n{s}", .{ f, signatures_usage });
    }
    if (a.positional.items.len != 1) return ctx.fail("{s}", .{signatures_usage});
    const path = a.positional.items[0];
    const bytes = try ctx.readInput(path);
    const doc = try ctx.openPdfBytes(bytes, path, password);
    defer doc.deinit();

    var failed: []const u8 = "";
    var roots = signature.Roots.load(ctx.gpa, ctx.io, system, trust.items, &failed) catch |err| switch (err) {
        error.TrustFileUnreadable => return ctx.fail("cannot read the certificates in '{s}'", .{failed}),
        else => |e| return e,
    };
    defer roots.deinit(ctx.gpa);

    const sigs = signature.verify(doc, ctx.arena, bytes, roots.options()) catch |err| {
        return ctx.fail("cannot read the signatures: {s}", .{@errorName(err)});
    };
    if (json) {
        var jw: std.json.Stringify = .{ .writer = ctx.stdout, .options = .{ .whitespace = .indent_2 } };
        try signature.writeJson(&jw, ctx.arena, sigs, null);
        try ctx.stdout.writeByte('\n');
    } else {
        try signature.writeText(ctx.stdout, ctx.arena, sigs);
    }
    try ctx.stdout.flush();
    var broken: usize = 0;
    for (sigs) |*s| broken += @intFromBool(s.broken());
    if (broken > 0) return ctx.fail("{d} signature(s) do not match the document", .{broken});
}
