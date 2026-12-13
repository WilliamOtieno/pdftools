//! Digital signatures: `signatures` (verify), `sign` and `timestamp`.

const std = @import("std");
const pdf = @import("pdf");
const common = @import("common.zig");
const Ctx = common.Ctx;
const Args = common.Args;
const signature = pdf.signature;

pub const signatures_usage =
    \\usage: pdftools signatures <in.pdf> [--json] [--trust roots.pem]... [--no-system-trust]
    \\         [--online [--online-private]] [--password PW]
    \\  lists every signature field and checks each signature:
    \\    integrity    the signed bytes are unchanged and the signature verifies
    \\    coverage     what the signature covers; incremental updates made after it
    \\    changes      what those updates changed, against what the signature permits:
    \\                 a certification (DocMDP) allows no changes, form filling and
    \\                 signing, or also annotations; a field lock (FieldMDP) forbids
    \\                 changes to the fields it names. Validation data (DSS), document
    \\                 time stamps and metadata are always allowed
    \\    certificate  the signer's certificate was valid at the signing time
    \\    trust        the certificate chains to a trusted root (the system's store
    \\                 and --trust files)
    \\    revocation   no certificate of the chain was revoked at the signing time (a
    \\                 time stamp's time, else the time the signer claims), by the CRLs
    \\                 and OCSP responses in the signature and the document's DSS
    \\  --online     also ask the CAs: OCSP responders and CRLs (http) named in the
    \\               certificates, and missing issuer certificates; this tells the CAs
    \\               which certificates you check. Without it nothing uses the network.
    \\               The CAs are asked only about chains to a trusted root, only public
    \\               hosts on the default port are contacted, and redirects are checked
    \\               the same way; the URLs come from the document
    \\  --online-private  also contact hosts on loopback, private and other non-public
    \\               addresses, and other ports (a CA inside your network)
    \\  supported: adbe.pkcs7.detached, ETSI.CAdES.detached, adbe.pkcs7.sha1, ETSI.RFC3161
    \\  exit status 1 when a signature is broken (integrity, byte range or coverage
    \\  failed), the document was changed in a way a certification or field lock does
    \\  not permit, a certificate was revoked before the signing time (or after an
    \\  untrusted one, for a compromised key), or its time stamp is forged or void
    \\
++ common.password_help;

pub fn runSignatures(ctx: *Ctx, args: []const []const u8) anyerror!void {
    var a = Args.init(args);
    var password: common.Secret = .{ .name = "--password" };
    var json = false;
    var system = true;
    var trust: std.ArrayList([]const u8) = .empty;
    var online = false;
    var private = false;
    while (try a.nextFlag(ctx.arena)) |f| {
        if (try password.take(ctx, &a, f)) continue;
        if (common.eql(f, "--json")) {
            json = true;
        } else if (common.eql(f, "--online")) {
            online = true;
        } else if (common.eql(f, "--online-private")) {
            private = true;
        } else if (common.eql(f, "--trust")) {
            try trust.append(ctx.arena, try a.value(ctx, f));
        } else if (common.eql(f, "--no-system-trust")) {
            system = false;
        } else return ctx.fail("unknown option '{s}'\n{s}", .{ f, signatures_usage });
    }
    if (a.positional.items.len != 1) return ctx.fail("{s}", .{signatures_usage});
    const path = a.positional.items[0];
    const bytes = try ctx.readInput(path);
    const doc = try ctx.openPdfBytes(bytes, path, password.value);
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
    var net_state: pdf.revocation.Online = .{ .fetcher = http.fetcher(), .io = ctx.io, .allow_private = private };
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
    var modified: usize = 0;
    var revoked: usize = 0;
    var stamped: usize = 0;
    for (sigs) |*s| {
        broken += @intFromBool(s.broken());
        modified += @intFromBool(!s.broken() and s.notPermitted());
        const other = !s.broken() and !s.notPermitted() and s.invalid();
        revoked += @intFromBool(other and s.revocation.revoked);
        stamped += @intFromBool(other and !s.revocation.revoked);
    }
    var why: std.ArrayList([]const u8) = .empty;
    if (broken > 0) try why.append(ctx.arena, try std.fmt.allocPrint(ctx.arena, "{d} not matching the document", .{broken}));
    if (modified > 0) try why.append(ctx.arena, try std.fmt.allocPrint(ctx.arena, "{d} invalidated by later changes their certification or field lock does not permit", .{modified}));
    if (revoked > 0) try why.append(ctx.arena, try std.fmt.allocPrint(ctx.arena, "{d} made with a certificate revoked before the signing time (or after an untrusted one, its key compromised)", .{revoked}));
    if (stamped > 0) try why.append(ctx.arena, try std.fmt.allocPrint(ctx.arena, "{d} with a forged or void time stamp", .{stamped}));
    if (why.items.len > 0) return ctx.fail("{d} signature(s) are not valid: {s}", .{ broken + modified + revoked + stamped, try std.mem.join(ctx.arena, "; ", why.items) });
}

pub const sign_usage =
    \\usage: pdftools sign <in.pdf> --key key.pem|id.p12 [--cert cert.pem] [-o out.pdf] [--chain ca.pem]...
    \\         [--key-password-env NAME | --key-password-file FILE]
    \\         [--field NAME] [--page N] [--rect 'x y w h'] [--image sig.png]
    \\         [--name NAME] [--reason TEXT] [--location TEXT] [--contact TEXT] [--password PW]
    \\         [--tsa URL [--tsa-user USER --tsa-password PW]] [--ltv] [--online-private]
    \\  --password-env NAME, --password-file FILE and --tsa-password-env NAME,
    \\  --tsa-password-file FILE give those passwords from an environment variable or the first
    \\  line of a file instead, out of the process list and shell history
    \\  adds a PAdES signature (ETSI.CAdES.detached, SHA-256) in an incremental update; the
    \\  original bytes and earlier signatures stay intact. Output defaults to stdout.
    \\  --field    an empty signature field to sign, or the name of a new field; without it the
    \\             document's only empty signature field is signed (several: name one), and a
    \\             new field (SignatureN) is made when it has none or --page/--rect is given
    \\  --page N   page of a new field (default 1)
    \\  --rect     makes the new field visible: x, y, width and height from the page's bottom-left
    \\             corner, in points (or with a unit: 2cm, 1in); without it the field is invisible
    \\  --image    PNG, JPEG, GIF, BMP or TIFF shown in the field instead of the signer's name and the date
    \\  --name     signer name to show and store (default: the certificate's common name)
    \\  --key      the private key: RSA 2048-4096 bits or EC P-256/P-384, as PEM or DER
    \\             (PKCS #1, SEC1 or PKCS #8), password-protected PEM (ENCRYPTED PRIVATE
    \\             KEY, or Proc-Type: 4,ENCRYPTED with AES-128/256-CBC or DES-EDE3-CBC)
    \\             or a PKCS #12 file (.p12, .pfx), whose certificates are used too
    \\  --cert     the signer's certificate, optionally followed by the chain (PEM or DER);
    \\             needed unless the --key file holds it; --chain adds more certificates
    \\  --key-password-env NAME, --key-password-file FILE
    \\             the key's password, from an environment variable or the first line of
    \\             a file; without them an encrypted key's password is asked for when
    \\             stdin is a terminal (a key with an empty password needs none)
    \\  --tsa      an RFC 3161 time-stamping authority (http: or https: URL): the signature
    \\             gets a trusted time stamp (PAdES baseline T). The TSA sees a digest of the
    \\             signature, nothing of the document; two requests are made (the first
    \\             measures the token). --tsa-user and --tsa-password log in to it (HTTP Basic
    \\             authentication), over https: only
    \\  --ltv      then add the chain's certificates and their revocation data, fetched from
    \\             the CAs' OCSP responders and CRLs (http), to the document's DSS (PAdES
    \\             baseline LT; with --tsa, the time-stamping authority's too); the CAs
    \\             learn which certificates are checked
    \\  --online-private  the TSA, OCSP responders and CRLs may be on loopback, private
    \\             and other non-public addresses, and other ports (otherwise refused)
    \\  encrypted input is signed with its encryption kept (--password: user or owner password);
    \\  a document certified with no changes allowed (DocMDP P=1) is refused
;

pub fn runSign(ctx: *Ctx, args: []const []const u8) anyerror!void {
    var a = Args.init(args);
    var password: common.Secret = .{ .name = "--password" };
    var output: []const u8 = "-";
    var cert_path: ?[]const u8 = null;
    var key_path: ?[]const u8 = null;
    var key_pw_env: ?[]const u8 = null;
    var key_pw_file: ?[]const u8 = null;
    var chain_paths: std.ArrayList([]const u8) = .empty;
    var image_path: ?[]const u8 = null;
    var page: ?usize = null;
    var opts: pdf.sign.Options = .{ .cert = "", .key = undefined, .time = 0 };
    var tsa: TsaArgs = .{};
    var ltv = false;
    while (try a.nextFlag(ctx.arena)) |f| {
        if (try password.take(ctx, &a, f)) continue;
        if (try tsa.flag(ctx, &a, f)) {
            // taken
        } else if (common.eql(f, "--ltv")) {
            ltv = true;
        } else if (common.eql(f, "-o") or common.eql(f, "--output")) {
            output = try a.value(ctx, f);
        } else if (common.eql(f, "--cert")) {
            cert_path = try a.value(ctx, f);
        } else if (common.eql(f, "--key")) {
            key_path = try a.value(ctx, f);
        } else if (common.eql(f, "--key-password-env")) {
            key_pw_env = try a.value(ctx, f);
        } else if (common.eql(f, "--key-password-file")) {
            key_pw_file = try a.value(ctx, f);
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
        } else return ctx.fail("unknown option '{s}'\n{s}", .{ f, sign_usage });
    }
    if (a.positional.items.len != 1) return ctx.fail("{s}", .{sign_usage});
    const key_file = key_path orelse return ctx.fail("--key is required\n{s}", .{sign_usage});
    opts.page = page;

    var key_password: ?[]const u8 = null;
    if (key_pw_env != null and key_pw_file != null) return ctx.fail("give --key-password-env or --key-password-file, not both", .{});
    if (key_pw_env) |name| key_password = try common.passwordFromEnv(ctx, name);
    if (key_pw_file) |p| key_password = try common.passwordFromFile(ctx, p);
    // Read as it is: the key does not go into the output, so its permissions do not narrow the output's.
    const key_text = try ctx.readFile(key_file);
    // The key file, its password and the key are wiped when done.
    defer std.crypto.secureZero(u8, key_text);
    defer if (key_pw_file != null) if (key_password) |p| std.crypto.secureZero(u8, @constCast(p));
    const bundle = try loadKey(ctx, key_file, key_text, key_password);

    // Certificates: the first of --cert signs, the rest are the chain;
    // without --cert, those of the key file (PKCS #12 or PEM).
    var certs: std.ArrayList([]const u8) = .empty;
    if (cert_path == null) {
        if (bundle.certs.len == 0) return ctx.fail("--cert is required: '{s}' holds no certificate\n{s}", .{ key_file, sign_usage });
        for (bundle.certs) |c| {
            _ = pdf.x509.Certificate.parse(c) catch return ctx.fail("'{s}' holds a certificate that cannot be parsed", .{key_file});
            try certs.append(ctx.arena, c);
        }
    }
    const cert_paths: []const []const u8 = if (cert_path) |c| try ctx.arena.dupe([]const u8, &.{c}) else &.{};
    for ([_][]const []const u8{ cert_paths, chain_paths.items }) |paths| for (paths) |p| {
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
    const cert_file = cert_path orelse key_file;
    opts.cert = certs.items[0];
    opts.chain = certs.items[1..];
    const key = bundle.key;
    defer key.wipe();
    opts.key = &key;
    if (image_path) |p| opts.image = try ctx.readInput(p);
    opts.time = std.Io.Timestamp.now(ctx.io, .real).toSeconds();
    var http: pdf.net.Http = .{ .gpa = ctx.gpa, .io = ctx.io };
    var client: pdf.tsp.Client = undefined;
    if (try tsa.client(ctx, &http, &client)) {
        client.allow_private = tsa.private;
        opts.tsa = &client;
    }

    const path = a.positional.items[0];
    const bytes = try ctx.readInput(path);
    const doc = try ctx.openPdfBytes(bytes, path, password.value);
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
        error.TimeStampFailed => ctx.fail("cannot time-stamp: {s}", .{client.problem()}),
        error.TimeStampTooLarge => ctx.fail("the time-stamp token is larger than the size measured for it; try again", .{}),
        else => ctx.fail("cannot sign: {s}", .{@errorName(err)}),
    };
    defer ctx.gpa.free(signed.bytes);
    if (ltv) {
        var online: pdf.revocation.Online = .{ .fetcher = http.fetcher(), .io = ctx.io, .allow_private = tsa.private };
        if (try addLtv(ctx, signed.bytes, signed.field, password.value, &online, opts.time)) |with_dss| {
            defer ctx.gpa.free(with_dss);
            return ctx.writeOutput(output, with_dss);
        }
    }
    try ctx.writeOutput(output, signed.bytes);
}

/// The private key and certificates of `path` (contents `text`). When it
/// is encrypted and no password was given, asks for one on a terminal.
fn loadKey(ctx: *Ctx, path: []const u8, text: []const u8, password: ?[]const u8) anyerror!pdf.keys.Bundle {
    return pdf.keys.load(ctx.arena, text, password) catch |err| switch (err) {
        error.PasswordRequired => {
            const prompt = try std.fmt.allocPrint(ctx.arena, "Password for '{s}': ", .{path});
            if (try common.promptPassword(ctx, prompt)) |pw| {
                defer std.crypto.secureZero(u8, @constCast(pw));
                return loadKey(ctx, path, text, pw);
            }
            return ctx.fail("'{s}' is encrypted: give its password with --key-password-env NAME or --key-password-file FILE, or run in a terminal to be asked for it", .{path});
        },
        error.WrongPassword => ctx.fail("wrong password for '{s}'", .{path}),
        error.MacMismatch => ctx.fail("'{s}': the password is right but the file's integrity check (MAC) fails; it is damaged or was altered", .{path}),
        error.UnsupportedEncryption => ctx.fail("'{s}' is encrypted with an algorithm or PKCS #12 mode that is not supported", .{path}),
        error.TooManyIterations => ctx.fail("'{s}' asks for more key-derivation work than allowed ({d} iterations)", .{ path, pdf.pbe.max_iterations }),
        error.UnsupportedKey => ctx.fail("'{s}': unsupported key type (RSA and EC P-256/P-384 keys are supported)", .{path}),
        error.KeyTooSmall => ctx.fail("'{s}': RSA keys must have at least 2048 bits", .{path}),
        error.KeyTooLarge => ctx.fail("'{s}': RSA keys may have at most 4096 bits", .{path}),
        error.InvalidKey => ctx.fail("no private key in '{s}'", .{path}),
        error.OutOfMemory => error.OutOfMemory,
    };
}

/// The signed file with the validation data of field `field` in its DSS,
/// or null (with a warning) when none could be fetched. Reports what was
/// found for each certificate on stderr.
fn addLtv(ctx: *Ctx, signed: []const u8, field: []const u8, password: ?[]const u8, online: *pdf.revocation.Online, now: i64) !?[]u8 {
    const doc = try ctx.openPdfBytes(signed, "the signed file", password);
    defer doc.deinit();
    const a = ctx.arena;
    const data = pdf.sign.validationData(doc, a, field, online, now) catch |err| {
        return ctx.fail("cannot read the new signature: {s}", .{@errorName(err)});
    };
    for (data.verdicts.items) |v| {
        const what = switch (v.state) {
            .good, .revoked => try std.fmt.allocPrint(a, "{s} ({s})", .{ @tagName(v.state), v.method.?.text() }),
            .unknown => try std.fmt.allocPrint(a, "no answer: {s}", .{v.note orelse "?"}),
            .not_checked => try std.fmt.allocPrint(a, "not checked: {s}", .{v.note orelse "?"}),
        };
        try ctx.stderr.print("{f}: {f}\n", .{ signature.safe(v.name), signature.safe(what) });
    }
    if (data.empty()) {
        ctx.warn("no revocation data could be fetched; the signature is written without a DSS", .{});
        return null;
    }
    const out = pdf.sign.addValidationData(doc, ctx.gpa, field, &data) catch |err| {
        return ctx.fail("cannot add the validation data: {s}", .{@errorName(err)});
    };
    try ctx.stderr.print("added {d} certificate(s), {d} OCSP response(s) and {d} CRL(s) to the DSS\n", .{ data.certs.items.len, data.ocsps.items.len, data.crls.items.len });
    try ctx.stderr.flush();
    return out.bytes;
}

/// --tsa, --tsa-user, --tsa-password (-env, -file) and --online-private.
const TsaArgs = struct {
    url: ?[]const u8 = null,
    user: ?[]const u8 = null,
    password: common.Secret = .{ .name = "--tsa-password" },
    private: bool = false,

    fn flag(t: *TsaArgs, ctx: *Ctx, a: *Args, f: []const u8) !bool {
        if (try t.password.take(ctx, a, f)) return true;
        if (common.eql(f, "--tsa")) {
            t.url = try a.value(ctx, f);
        } else if (common.eql(f, "--tsa-user")) {
            t.user = try a.value(ctx, f);
        } else if (common.eql(f, "--online-private")) {
            t.private = true;
        } else return false;
        return true;
    }

    /// Set up `client` when --tsa was given.
    fn client(t: *const TsaArgs, ctx: *Ctx, http: *pdf.net.Http, out: *pdf.tsp.Client) !bool {
        const password = t.password.value;
        const url = t.url orelse {
            if (t.user != null or password != null) return ctx.fail("--tsa-user and --tsa-password go with --tsa", .{});
            return false;
        };
        if (!pdf.net.allowedUrl(url, true)) return ctx.fail("--tsa needs an http: or https: URL, got '{s}'", .{url});
        if (password != null and t.user == null) return ctx.fail("--tsa-password needs --tsa-user", .{});
        if (t.user) |u| if (std.mem.indexOfScalar(u8, u, ':') != null) return ctx.fail("--tsa-user may not contain ':'", .{});
        // HTTP Basic authentication sends them as they are.
        if (t.user != null and !isHttps(url))
            return ctx.fail("--tsa-user and --tsa-password are sent over https only, and '{s}' is not an https: URL", .{url});
        out.* = .{ .fetcher = http.fetcher(), .io = ctx.io, .url = url, .user = t.user, .password = password };
        return true;
    }
};

fn isHttps(url: []const u8) bool {
    const uri = std.Uri.parse(url) catch return false;
    return std.ascii.eqlIgnoreCase(uri.scheme, "https");
}

pub const timestamp_usage =
    \\usage: pdftools timestamp <in.pdf> --tsa URL [-o out.pdf] [--field NAME]
    \\         [--tsa-user USER --tsa-password PW] [--online-private] [--password PW]
    \\  --tsa-user and --tsa-password log in to the TSA (HTTP Basic authentication), over
    \\  https: only; --tsa-password-env NAME, --tsa-password-file FILE, --password-env NAME
    \\  and --password-file FILE give the passwords from an environment variable or the
    \\  first line of a file instead, out of the process list and shell history
    \\  adds a document time stamp (ETSI.RFC3161) from an RFC 3161 time-stamping authority
    \\  (http: or https: URL) in an incremental update: it proves the whole file, signatures
    \\  included, existed at that time. The TSA sees a digest, nothing of the document; two
    \\  requests are made (the first measures the token). Output defaults to stdout.
    \\  --field    name of the new invisible field (default TimestampN)
    \\  --online-private  the TSA may be on a loopback, private or other non-public
    \\             address, or another port than its scheme's (otherwise refused)
;

pub fn runTimestamp(ctx: *Ctx, args: []const []const u8) anyerror!void {
    var a = Args.init(args);
    var password: common.Secret = .{ .name = "--password" };
    var output: []const u8 = "-";
    var field: ?[]const u8 = null;
    var tsa: TsaArgs = .{};
    while (try a.nextFlag(ctx.arena)) |f| {
        if (try password.take(ctx, &a, f)) continue;
        if (try tsa.flag(ctx, &a, f)) {
            // taken
        } else if (common.eql(f, "-o") or common.eql(f, "--output")) {
            output = try a.value(ctx, f);
        } else if (common.eql(f, "--field")) {
            field = try a.value(ctx, f);
        } else return ctx.fail("unknown option '{s}'\n{s}", .{ f, timestamp_usage });
    }
    if (a.positional.items.len != 1) return ctx.fail("{s}", .{timestamp_usage});
    if (tsa.url == null) return ctx.fail("--tsa is required\n{s}", .{timestamp_usage});
    var http: pdf.net.Http = .{ .gpa = ctx.gpa, .io = ctx.io };
    var client: pdf.tsp.Client = undefined;
    _ = try tsa.client(ctx, &http, &client);
    client.allow_private = tsa.private;

    const path = a.positional.items[0];
    const bytes = try ctx.readInput(path);
    const doc = try ctx.openPdfBytes(bytes, path, password.value);
    defer doc.deinit();
    const stamped = pdf.sign.timestamp(doc, ctx.gpa, .{ .tsa = &client, .field = field }) catch |err| return switch (err) {
        error.TimeStampFailed => ctx.fail("cannot time-stamp: {s}", .{client.problem()}),
        error.TimeStampTooLarge => ctx.fail("the time-stamp token is larger than the size measured for it; try again", .{}),
        error.CertifiedNoChanges => ctx.fail("'{s}' is certified with no changes allowed (DocMDP P=1); a time stamp would invalidate the certification", .{path}),
        error.InvalidFieldName => ctx.fail("invalid field name (it may not be empty or contain a period)", .{}),
        error.DuplicateFieldName => ctx.fail("a field named '{s}' exists already", .{field orelse "?"}),
        error.PageOutOfRange => ctx.fail("'{s}' has no pages", .{path}),
        error.DamagedDocument => ctx.fail("'{s}' is damaged (its cross-reference table had to be rebuilt), so it cannot be updated incrementally; rewrite it first with 'pdftools compress'", .{path}),
        else => ctx.fail("cannot time-stamp: {s}", .{@errorName(err)}),
    };
    defer ctx.gpa.free(stamped.bytes);
    try ctx.writeOutput(output, stamped.bytes);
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

test "TSA credentials go over https only" {
    const t = std.testing;
    var tc: common.TestCtx = undefined;
    tc.init();
    defer tc.deinit();
    const ctx = &tc.ctx;
    var raw: [8]u8 = undefined;
    t.io.random(&raw);
    const pw = try std.fmt.allocPrint(ctx.arena, "{x}", .{&raw});
    try tc.environ.put("PDFTOOLS_TEST_TSA_PW", pw);
    var http: pdf.net.Http = .{ .gpa = t.allocator, .io = t.io };
    var client: pdf.tsp.Client = undefined;
    const Case = struct { args: []const []const u8, ok: bool };
    const cases = [_]Case{
        .{ .args = &.{ "--tsa", "https://tsa.example/", "--tsa-user", "me", "--tsa-password-env", "PDFTOOLS_TEST_TSA_PW" }, .ok = true },
        .{ .args = &.{ "--tsa", "HTTPS://tsa.example/", "--tsa-user", "me" }, .ok = true },
        .{ .args = &.{ "--tsa", "http://tsa.example/" }, .ok = true },
        .{ .args = &.{ "--tsa", "http://tsa.example/", "--tsa-user", "me", "--tsa-password-env", "PDFTOOLS_TEST_TSA_PW" }, .ok = false },
        .{ .args = &.{ "--tsa", "http://tsa.example/", "--tsa-user", "me" }, .ok = false },
    };
    for (cases) |c| {
        var a = Args.init(c.args);
        var tsa: TsaArgs = .{};
        while (try a.nextFlag(ctx.arena)) |f| try t.expect(try tsa.flag(ctx, &a, f));
        if (c.ok) {
            try t.expect(try tsa.client(ctx, &http, &client));
            if (tsa.password.value) |v| try t.expectEqualStrings(pw, v);
            try t.expectEqualStrings(pw, client.password orelse pw);
        } else {
            try t.expectError(error.CommandFailed, tsa.client(ctx, &http, &client));
            try t.expect(std.mem.indexOf(u8, tc.errors(), "sent over https only") != null);
        }
    }
}
