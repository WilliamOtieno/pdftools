//! Digital signatures: `signatures` (verify) and `sign`.

const std = @import("std");
const pdf = @import("pdf");
const common = @import("common.zig");
const Ctx = common.Ctx;
const Args = common.Args;
const signature = pdf.signature;

pub const signatures_usage =
    \\usage: pdftools signatures <in.pdf> [--json] [--trust roots.pem]... [--no-system-trust]
    \\         [--online] [--password PW]
    \\  lists every signature field and checks each signature:
    \\    integrity    the signed bytes are unchanged and the signature verifies
    \\    coverage     what the signature covers; incremental updates made after it
    \\    certificate  the signer's certificate was valid at the signing time
    \\    trust        the certificate chains to a trusted root (the system's store
    \\                 and --trust files)
    \\    revocation   no certificate of the chain was revoked at the signing time (a
    \\                 time stamp's time, else the time the signer claims), by the CRLs
    \\                 and OCSP responses in the signature and the document's DSS
    \\  --online     also ask the CAs: OCSP responders and CRLs (http) named in the
    \\               certificates, and missing issuer certificates; this tells the CAs
    \\               which certificates you check. Without it nothing uses the network
    \\  supported: adbe.pkcs7.detached, ETSI.CAdES.detached, adbe.pkcs7.sha1, ETSI.RFC3161
    \\  exit status 1 when a signature is broken (integrity or byte range failed) or a
    \\  certificate was revoked before the signing time
;

pub fn runSignatures(ctx: *Ctx, args: []const []const u8) anyerror!void {
    var a = Args.init(args);
    var password: ?[]const u8 = null;
    var json = false;
    var system = true;
    var trust: std.ArrayList([]const u8) = .empty;
    var online = false;
    while (try a.nextFlag(ctx.arena)) |f| {
        if (common.eql(f, "--json")) {
            json = true;
        } else if (common.eql(f, "--online")) {
            online = true;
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

    var opts = roots.options();
    opts.now = std.Io.Timestamp.now(ctx.io, .real).toSeconds();
    var http: pdf.net.Http = .{ .gpa = ctx.gpa, .io = ctx.io };
    var net_state: pdf.revocation.Online = .{ .fetcher = http.fetcher(), .io = ctx.io };
    if (online) opts.online = &net_state;
    const sigs = signature.verify(doc, ctx.arena, bytes, opts) catch |err| {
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
    var revoked: usize = 0;
    for (sigs) |*s| {
        broken += @intFromBool(s.broken());
        revoked += @intFromBool(!s.broken() and s.invalid());
    }
    if (broken > 0 and revoked > 0) return ctx.fail("{d} signature(s) do not match the document, and {d} were made with a revoked certificate", .{ broken, revoked });
    if (broken > 0) return ctx.fail("{d} signature(s) do not match the document", .{broken});
    if (revoked > 0) return ctx.fail("{d} signature(s) were made with a certificate revoked before the signing time", .{revoked});
}

pub const sign_usage =
    \\usage: pdftools sign <in.pdf> --cert cert.pem --key key.pem [-o out.pdf] [--chain ca.pem]...
    \\         [--field NAME] [--page N] [--rect 'x y w h'] [--image sig.png]
    \\         [--name NAME] [--reason TEXT] [--location TEXT] [--contact TEXT] [--password PW]
    \\  adds a PAdES signature (ETSI.CAdES.detached, SHA-256) in an incremental update; the
    \\  original bytes and earlier signatures stay intact. Output defaults to stdout.
    \\  --field    an empty signature field to sign, or the name of a new field; without it the
    \\             document's only empty signature field is signed (several: name one), and a
    \\             new field (SignatureN) is made when it has none or --page/--rect is given
    \\  --page N   page of a new field (default 1)
    \\  --rect     makes the new field visible: x, y, width and height from the page's bottom-left
    \\             corner, in points (or with a unit: 2cm, 1in); without it the field is invisible
    \\  --image    PNG or JPEG shown in the field instead of the signer's name and the date
    \\  --name     signer name to show and store (default: the certificate's common name)
    \\  --cert     the signer's certificate, optionally followed by the chain (PEM or DER);
    \\             --chain adds more certificates
    \\  --key      unencrypted PEM private key: RSA 2048-4096 bits (PKCS #1 or #8) or
    \\             EC P-256/P-384 (SEC1 or PKCS #8)
    \\  encrypted input is signed with its encryption kept (--password: user or owner password);
    \\  a document certified with no changes allowed (DocMDP P=1) is refused
;

pub fn runSign(ctx: *Ctx, args: []const []const u8) anyerror!void {
    var a = Args.init(args);
    var password: ?[]const u8 = null;
    var output: []const u8 = "-";
    var cert_path: ?[]const u8 = null;
    var key_path: ?[]const u8 = null;
    var chain_paths: std.ArrayList([]const u8) = .empty;
    var image_path: ?[]const u8 = null;
    var page: ?usize = null;
    var opts: pdf.sign.Options = .{ .cert = "", .key = undefined, .time = 0 };
    while (try a.nextFlag(ctx.arena)) |f| {
        if (common.eql(f, "-o") or common.eql(f, "--output")) {
            output = try a.value(ctx, f);
        } else if (common.eql(f, "--cert")) {
            cert_path = try a.value(ctx, f);
        } else if (common.eql(f, "--key")) {
            key_path = try a.value(ctx, f);
        } else if (common.eql(f, "--chain")) {
            try chain_paths.append(ctx.arena, try a.value(ctx, f));
        } else if (common.eql(f, "--field")) {
            opts.field = try a.value(ctx, f);
        } else if (common.eql(f, "--page")) {
            const v = try a.value(ctx, f);
            const n = std.fmt.parseInt(usize, v, 10) catch 0;
            if (n == 0) return ctx.fail("--page needs a page number (1 for the first page), got '{s}'", .{v});
            page = n - 1;
        } else if (common.eql(f, "--rect")) {
            const v = try a.value(ctx, f);
            opts.rect = parseRect(v) orelse return ctx.fail("--rect needs four lengths 'x y width height', got '{s}'", .{v});
        } else if (common.eql(f, "--image")) {
            image_path = try a.value(ctx, f);
        } else if (common.eql(f, "--name")) {
            opts.name = try a.value(ctx, f);
        } else if (common.eql(f, "--reason")) {
            opts.reason = try a.value(ctx, f);
        } else if (common.eql(f, "--location")) {
            opts.location = try a.value(ctx, f);
        } else if (common.eql(f, "--contact")) {
            opts.contact = try a.value(ctx, f);
        } else if (common.eql(f, "--password")) {
            password = try a.value(ctx, f);
        } else return ctx.fail("unknown option '{s}'\n{s}", .{ f, sign_usage });
    }
    if (a.positional.items.len != 1) return ctx.fail("{s}", .{sign_usage});
    const cert_file = cert_path orelse return ctx.fail("--cert is required\n{s}", .{sign_usage});
    const key_file = key_path orelse return ctx.fail("--key is required\n{s}", .{sign_usage});
    opts.page = page;

    // Certificates: the first of --cert signs, the rest are the chain.
    var certs: std.ArrayList([]const u8) = .empty;
    for ([_][]const []const u8{ &.{cert_file}, chain_paths.items }) |paths| for (paths) |p| {
        const text = try ctx.readInput(p);
        const blocks = pdf.der.pemBlocks(ctx.arena, text) catch return ctx.fail("cannot read the certificates in '{s}'", .{p});
        var any = false;
        for (blocks) |b| {
            if (b.label.len > 0 and !std.mem.eql(u8, b.label, "CERTIFICATE")) continue;
            _ = pdf.x509.Certificate.parse(b.der) catch return ctx.fail("'{s}' holds a certificate that cannot be parsed", .{p});
            try certs.append(ctx.arena, b.der);
            any = true;
        }
        if (!any) return ctx.fail("no certificate in '{s}'", .{p});
    };
    opts.cert = certs.items[0];
    opts.chain = certs.items[1..];

    const key = pdf.keys.parse(ctx.arena, try ctx.readInput(key_file)) catch |err| return switch (err) {
        error.EncryptedKey => ctx.fail("'{s}' is encrypted; decrypt it first, e.g. openssl pkey -in {s} -out plain-key.pem", .{ key_file, key_file }),
        error.Pkcs12NotSupported => ctx.fail("'{s}' is a PKCS #12 file, which is not supported; extract the key and certificates with openssl pkcs12 -in {s} -nodes -out signer.pem and pass that file to both --cert and --key", .{ key_file, key_file }),
        error.UnsupportedKey => ctx.fail("'{s}': unsupported key type (RSA and EC P-256/P-384 keys are supported)", .{key_file}),
        error.KeyTooSmall => ctx.fail("'{s}': RSA keys must have at least 2048 bits", .{key_file}),
        error.KeyTooLarge => ctx.fail("'{s}': RSA keys may have at most 4096 bits", .{key_file}),
        error.InvalidKey => ctx.fail("no private key in '{s}'", .{key_file}),
        else => |e| e,
    };
    opts.key = &key;
    if (image_path) |p| opts.image = try ctx.readInput(p);
    opts.time = std.Io.Timestamp.now(ctx.io, .real).toSeconds();

    const path = a.positional.items[0];
    const bytes = try ctx.readInput(path);
    const doc = try ctx.openPdfBytes(bytes, path, password);
    defer doc.deinit();
    const signed = pdf.sign.sign(doc, ctx.gpa, ctx.io, opts) catch |err| return switch (err) {
        error.InvalidCertificate => ctx.fail("the signer's certificate cannot be parsed", .{}),
        error.KeyDoesNotMatchCertificate => ctx.fail("the private key does not belong to the certificate in '{s}'", .{cert_file}),
        error.FieldAlreadySigned => ctx.fail("field '{s}' is already signed", .{opts.field.?}),
        error.NotASignatureField => ctx.fail("'{s}' is a form field that is not a signature field", .{opts.field.?}),
        error.FieldExists => ctx.fail("signature field '{s}' exists already; leave out --page and --rect to sign it in place", .{opts.field.?}),
        error.SeveralEmptyFields => blk: {
            const names = pdf.sign.emptyFields(doc, ctx.arena) catch &.{};
            break :blk ctx.fail("'{s}' has several empty signature fields ({s}); choose one with --field NAME, or make a new one with --page or --rect", .{ path, try std.mem.join(ctx.arena, ", ", names) });
        },
        error.CertifiedNoChanges => ctx.fail("'{s}' is certified with no changes allowed (DocMDP P=1); another signature would invalidate the certification", .{path}),
        error.InvalidFieldName => ctx.fail("invalid field name (it may not be empty or contain a period)", .{}),
        error.DuplicateFieldName => ctx.fail("a field named '{s}' exists already", .{opts.field.?}),
        error.InvalidRect => ctx.fail("--rect is too small (at least 2 x 2 points)", .{}),
        error.PageOutOfRange => ctx.fail("page {d} does not exist", .{(opts.page orelse 0) + 1}),
        error.DamagedDocument => ctx.fail("'{s}' is damaged (its cross-reference table had to be rebuilt), so it cannot be updated incrementally; rewrite it first with 'pdftools compress' and sign the result", .{path}),
        error.UnsupportedImageFormat, error.InvalidImage, error.ImageTooLarge => ctx.fail("cannot use the --image file: {s}", .{@errorName(err)}),
        else => ctx.fail("cannot sign: {s}", .{@errorName(err)}),
    };
    defer ctx.gpa.free(signed.bytes);
    try ctx.writeOutput(output, signed.bytes);
}

/// "x y w h", separated by spaces or commas; each a length.
fn parseRect(text: []const u8) ?[4]f64 {
    var out: [4]f64 = undefined;
    var it = std.mem.tokenizeAny(u8, text, " ,\t");
    var i: usize = 0;
    while (it.next()) |tok| : (i += 1) {
        if (i == 4) return null;
        out[i] = common.parseLength(tok) orelse return null;
        if (!std.math.isFinite(out[i])) return null;
    }
    return if (i == 4) out else null;
}

test parseRect {
    const t = std.testing;
    try t.expectEqual([4]f64{ 72, 100, 200, 50 }, parseRect("72 100 200 50").?);
    try t.expectEqual([4]f64{ 72, 100, 200, 50 }, parseRect("1in,100, 200,50").?);
    try t.expect(parseRect("1 2 3") == null);
    try t.expect(parseRect("1 2 3 4 5") == null);
    try t.expect(parseRect("1 2 x 4") == null);
}
