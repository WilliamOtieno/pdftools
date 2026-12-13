//! JSON API of the web editor.
//!
//!   GET    /api/version
//!   GET    /api/commands                      the CLI command table
//!   GET    /api/ops                           the op reference (`op_docs`)
//!   GET    /api/docs                          list open documents
//!   POST   /api/docs?name=                    open a PDF (raw request body); the password of
//!                                             an encrypted one in the X-PDF-Password header
//!                                             (percent-encoded), never in the URL
//!   GET    /api/docs/:id                      document info (pages, metadata, outline,
//!                                             attachments, form fields, annotations,
//!                                             signature field counts)
//!   DELETE /api/docs/:id                      close (an XFA form's docClose scripts run;
//!                                             the reply has their `notes`)
//!   GET    /api/docs/:id/pdf                  current PDF bytes (for PDF.js); ?print=1: to
//!                                             print (an XFA-only form's pages drawn);
//!                                             ?xfa_view=1: for PDF.js's XFA layer, the
//!                                             template with its fragment files put in,
//!                                             and the images it names by href (files,
//!                                             uploads, data: URIs) as base64
//!   GET    /api/docs/:id/download?object_streams=1&uncompress=1&name=
//!   POST   /api/docs/:id/download             JSON {object_streams, uncompress, name, encrypt:{...}}
//!   POST   /api/docs/:id/ops                  JSON op, or {"ops":[...], "version":N}; the
//!                                             reply adds `notes`, `warnings` and `select`
//!                                             {page, index}. Edits of a signed document are
//!                                             appended as incremental updates
//!   POST   /api/docs/:id/events               JSON {event, field?, page?, index?, value?, change?,
//!                                             selStart?, selEnd?, changeEx?, timer?, answers?}: an event of
//!                                             the editor for the form's scripts (`formEvent`)
//!   POST   /api/docs/:id/undo | /redo
//!   GET    /api/docs/:id/text?page=N          extracted text (all pages without `page`)
//!   GET    /api/docs/:id/content?page=N       what the page's own content draws: objects
//!                                             (id, kind, bbox) and text lines, for content_* ops
//!   GET    /api/docs/:id/render?page=N&dpi=D  the page as PNG (`annots=0`, `gray=1`)
//!   GET    /api/docs/:id/signatures?online=1  signature fields and verification verdicts, with
//!                                             what the report describes (version, edited,
//!                                             rewritten, decrypted, online); `online=1` also
//!                                             asks the CAs about revocation (network requests)
//!   POST   /api/docs/:id/sign                 JSON {cert, key, chain?, field?, page?, rect?,
//!                                             name?, reason?, location?, contact?, tsa?,
//!                                             tsa_user?, tsa_password?, ltv?, version?}: sign
//!                                             in a new revision; the key is used for this
//!                                             request only and never stored
//!   GET    /api/docs/:id/attachments/:i       embedded file bytes
//!   POST   /api/docs/:id/images?name=         an image the XFA form names by a relative path
//!                                             (raw body), as `xfa.missing_images` lists it, for
//!                                             drawing its pages; the reply is the document info
//!   GET    /api/docs/:id/xfa?xdp=1            the XFA form data as XML (as `pdftools xfa export`)
//!   POST   /api/docs/:id/fragments?name=      a fragment file of the XFA template (raw body), for
//!                                             `usehref` references to `name` (the path as the
//!                                             usehref writes it, as `xfa.missing_fragments` lists
//!                                             it); the reply is the document info
//!   POST   /api/blobs?name=                   upload a resource (image/PDF) for later ops
//!
//! HEAD is answered wherever GET is (without the body). Errors are
//! `{"error": message, "code": ErrorName, "status": N}`.
//!
//! Request bodies are limited per endpoint (`max_*_body`): JSON requests
//! are small, files go through /api/blobs, /images and /fragments, and
//! PDFs through POST /api/docs. JSON edits and events are parsed only when
//! they have at most `max_json_values` values, and at most `max_ops` ops.

const std = @import("std");
const pdf = @import("pdf");
const server = @import("server.zig");
const session = @import("session.zig");
const images = @import("images.zig");
const annots = @import("annots.zig");
const assets = @import("assets.zig");
const secret = @import("secret.zig");
const Allocator = std.mem.Allocator;
const Stringify = std.json.Stringify;
const Exchange = server.Exchange;
const Session = session.Session;
const Status = std.http.Status;

pub const api_version = 1;

pub fn handle(x: *Exchange) !void {
    var segs: [6][]const u8 = undefined;
    var n: usize = 0;
    var it = std.mem.tokenizeScalar(u8, x.path["/api/".len..], '/');
    while (it.next()) |s| {
        if (n == segs.len) return x.sendError(.not_found, "NotFound", "no such endpoint");
        segs[n] = s;
        n += 1;
    }
    const p = segs[0..n];
    if (n == 0) return x.sendError(.not_found, "NotFound", "no such endpoint");
    // HEAD is answered wherever GET is: the same reply, without its body
    // (the HTTP server leaves it out).
    const method: std.http.Method = if (x.method == .HEAD) .GET else x.method;

    if (eql(p[0], "version") and n == 1) {
        if (method != .GET) return methodNotAllowed(x);
        return x.sendJson(.ok, "{\"name\":\"pdftools\",\"api\":1}");
    }
    if (eql(p[0], "commands") and n == 1) return if (method == .GET) listCommands(x) else methodNotAllowed(x);
    if (eql(p[0], "ops") and n == 1) {
        if (method != .GET) return methodNotAllowed(x);
        const o = try JsonOut.create(x.arena);
        try o.jw.write(.{ .ops = op_docs });
        return x.sendJson(.ok, o.bytes());
    }
    if (eql(p[0], "blobs") and n == 1) {
        if (method != .POST) return methodNotAllowed(x);
        return putBlob(x);
    }
    if (!eql(p[0], "docs")) return x.sendError(.not_found, "NotFound", "no such endpoint");
    if (n == 1) return switch (method) {
        .GET => listDocs(x),
        .POST => openDoc(x),
        else => methodNotAllowed(x),
    };

    const store = &x.server.store;
    const sess = store.acquire(p[1]) orelse return x.sendError(.not_found, "NoSuchDocument", "unknown document id (the server may have been restarted)");
    defer store.release(sess);

    if (n == 2) return switch (method) {
        .GET => sendInfo(x, sess, .ok, .{}),
        .DELETE => {
            const notes = try closeForm(x, sess);
            _ = store.remove(&sess.id);
            const o = try JsonOut.create(x.arena);
            try o.jw.write(.{ .ok = true, .notes = notes });
            return x.sendJson(.ok, o.bytes());
        },
        else => methodNotAllowed(x),
    };
    const sub = p[2];
    if (n == 3) {
        if (eql(sub, "pdf")) return if (method == .GET) (if (x.queryFlag("print")) sendPrintPdf(x, sess) else if (x.queryFlag("xfa_view")) sendViewPdf(x, sess) else sendPdf(x, sess, false)) else methodNotAllowed(x);
        if (eql(sub, "download")) return switch (method) {
            .GET => download(x, sess, null),
            .POST => downloadPost(x, sess),
            else => methodNotAllowed(x),
        };
        if (eql(sub, "ops")) return if (method == .POST) applyOps(x, sess) else methodNotAllowed(x);
        if (eql(sub, "events")) return if (method == .POST) formEvent(x, sess) else methodNotAllowed(x);
        if (eql(sub, "undo") or eql(sub, "redo")) {
            if (method != .POST) return methodNotAllowed(x);
            return undoRedo(x, sess, eql(sub, "undo"));
        }
        if (eql(sub, "text")) return if (method == .GET) extractText(x, sess) else methodNotAllowed(x);
        if (eql(sub, "images")) return if (method == .POST) putImage(x, sess) else methodNotAllowed(x);
        if (eql(sub, "content")) return if (method == .GET) listContent(x, sess) else methodNotAllowed(x);
        if (eql(sub, "render")) return if (method == .GET) renderPage(x, sess) else methodNotAllowed(x);
        if (eql(sub, "signatures")) return if (method == .GET or method == .POST) signatures(x, sess) else methodNotAllowed(x);
        if (eql(sub, "xfa")) return if (method == .GET) exportXfa(x, sess) else methodNotAllowed(x);
        if (eql(sub, "fragments")) return if (method == .POST) putFragment(x, sess) else methodNotAllowed(x);
        if (eql(sub, "sign")) return if (method == .POST) signDoc(x, sess) else methodNotAllowed(x);
    }
    if (n == 4 and eql(sub, "attachments")) {
        if (method != .GET) return methodNotAllowed(x);
        const idx = std.fmt.parseInt(usize, p[3], 10) catch return x.sendError(.bad_request, "BadIndex", "attachment index must be a number");
        return getAttachment(x, sess, idx);
    }
    return x.sendError(.not_found, "NotFound", "no such endpoint");
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn methodNotAllowed(x: *Exchange) !void {
    return x.sendError(.method_not_allowed, "MethodNotAllowed", "method not allowed for this endpoint");
}

const JsonOut = struct {
    aw: std.Io.Writer.Allocating,
    jw: Stringify,

    fn create(a: Allocator) !*JsonOut {
        const o = try a.create(JsonOut);
        o.aw = .init(a);
        o.jw = .{ .writer = &o.aw.writer };
        return o;
    }
    fn bytes(o: *JsonOut) []const u8 {
        return o.aw.written();
    }
};

/// The CLI command table of src/main.zig. Under `zig build test` the root
/// module is the test runner, which has none.
fn listCommands(x: *Exchange) !void {
    const root = @import("root");
    const o = try JsonOut.create(x.arena);
    const jw = &o.jw;
    try jw.beginObject();
    try jw.objectField("commands");
    try jw.beginArray();
    if (@hasDecl(root, "commands")) {
        for (root.commands) |c| {
            try jw.write(.{ .name = c.name, .aliases = c.aliases, .summary = c.summary, .usage = c.usage });
        }
    }
    try jw.endArray();
    if (@hasDecl(root, "version")) {
        try jw.objectField("version");
        try jw.write(root.version);
    }
    try jw.endObject();
    try x.sendJson(.ok, o.bytes());
}

// Documents

fn listDocs(x: *Exchange) !void {
    const store = &x.server.store;
    const list = try store.list(x.arena);
    defer for (list) |s| store.release(s);
    const o = try JsonOut.create(x.arena);
    const jw = &o.jw;
    try jw.beginObject();
    try jw.objectField("docs");
    try jw.beginArray();
    for (list) |s| {
        // A document another request holds is listed as it was last seen:
        // the list never waits for one.
        if (s.mutex.tryLock()) {
            defer s.mutex.unlock(x.io());
            const pages = if (s.doc(x.gpa())) |d| d.pageCount() catch 0 else |_| 0;
            s.listed_pages.store(pages, .monotonic);
        }
        try jw.beginObject();
        try jw.objectField("id");
        try jw.write(s.idSlice());
        try jw.objectField("name");
        try jw.write(s.name);
        try jw.objectField("version");
        try jw.write(s.listed_version.load(.monotonic));
        try jw.objectField("size");
        try jw.write(s.listed_size.load(.monotonic));
        try jw.objectField("pageCount");
        try jw.write(s.listed_pages.load(.monotonic));
        try jw.endObject();
    }
    try jw.endArray();
    try jw.endObject();
    try x.sendJson(.ok, o.bytes());
}

/// Header of the password of an encrypted PDF that POST /api/docs opens,
/// percent-encoded (header values are Latin-1 in browsers).
pub const password_header = "x-pdf-password";

fn openDoc(x: *Exchange) !void {
    const gpa = x.gpa();
    // A URL ends up in logs and histories; it did carry the password once.
    if (x.queryParam("password") != null) return x.sendError(.bad_request, "PasswordInUrl", "send the password in the X-PDF-Password header (percent-encoded), not in the URL");
    const name = x.queryParam("name") orelse "document.pdf";
    // The password lives in memory cleared when the request ends, and is
    // cleared from the connection's receive buffer at once.
    var zeroing: secret.ZeroingAllocator = .{ .parent = gpa };
    var secret_arena: std.heap.ArenaAllocator = .init(zeroing.allocator());
    defer secret_arena.deinit();
    const password: []const u8 = if (x.header(password_header)) |v| pw: {
        const decoded = try server.percentDecode(secret_arena.allocator(), v, false);
        std.crypto.secureZero(u8, @constCast(v));
        break :pw decoded;
    } else "";
    const body = try x.readBody(gpa);
    if (body.len == 0) {
        gpa.free(body);
        return x.sendError(.bad_request, "EmptyBody", "send the PDF file as the request body");
    }
    const store = &x.server.store;
    const sess = store.open(baseName(name), body, password) catch |err| {
        if (err == error.IncorrectPassword and password.len == 0)
            return x.sendError(.unauthorized, "DocumentPasswordRequired", "the PDF is encrypted: send its password in the X-PDF-Password header");
        const msg = switch (err) {
            error.IncorrectPassword => "wrong password for the PDF",
            error.UnsupportedEncryption => "the PDF uses an unsupported encryption method",
            error.NotAPdf => "not a PDF file",
            error.InvalidPdf => "the PDF is damaged beyond repair",
            error.OutOfMemory => "out of memory",
            error.TooManyDocuments => "too many open documents: close some first",
            error.DocumentMemoryFull => server.document_memory_full,
        };
        const status: Status = switch (err) {
            error.IncorrectPassword => .unauthorized,
            error.OutOfMemory, error.TooManyDocuments => .service_unavailable,
            error.DocumentMemoryFull => .insufficient_storage,
            else => .unprocessable_entity,
        };
        return x.sendError(status, @errorName(err), msg);
    };
    defer store.release(sess);
    server.logLine("opened '{s}' as {s} ({d} bytes)", .{ server.logSafe(x.arena, baseName(name)), sess.idSlice(), body.len });
    return sendInfo(x, sess, .created, .{});
}

fn baseName(path: []const u8) []const u8 {
    var p = path;
    if (std.mem.lastIndexOfAny(u8, p, "/\\")) |i| p = p[i + 1 ..];
    return if (p.len == 0) "document.pdf" else p;
}

/// Extra fields of an ops reply: notes for the status bar, warnings, the
/// annotation an op created or moved, the field a signature went into,
/// and what the form's scripts ask of the editor.
const Outcome = struct {
    notes: []const []const u8 = &.{},
    warnings: []const []const u8 = &.{},
    select: ?annots.Location = null,
    /// What an XFA form's scripts asked the editor to do.
    requests: []const pdf.xfa.Request = &.{},
    /// A form script cancelled what the editor was about to do.
    cancelled: bool = false,
    signed_field: ?[]const u8 = null,
    /// What the AcroForm's scripts ask of the editor.
    script: ?*const ScriptOut = null,
};

/// What the form's scripts ask of the editor: dialogs to show, a
/// question to answer (the request was dropped: send it again with the
/// answer), timers to set or clear, a field to focus, a page to show.
const ScriptOut = struct {
    dialogs: std.ArrayList(pdf.acrojs.Dialog) = .empty,
    ask: ?pdf.acrojs.Dialog = null,
    timers: std.ArrayList(pdf.acrojs.Timer) = .empty,
    cleared: std.ArrayList(u32) = .empty,
    focus: ?[]const u8 = null,
    page: ?usize = null,

    fn add(o: *ScriptOut, a: Allocator, res: pdf.acrojs.Result) !void {
        try o.dialogs.appendSlice(a, res.dialogs);
        if (res.ask) |q| o.ask = q;
        try o.timers.appendSlice(a, res.timers);
        try o.cleared.appendSlice(a, res.cleared);
        if (res.focus) |f| o.focus = f;
        if (res.page) |p| o.page = p;
    }

    fn empty(o: *const ScriptOut) bool {
        return o.dialogs.items.len == 0 and o.ask == null and o.timers.items.len == 0 and o.cleared.items.len == 0 and o.focus == null and o.page == null;
    }

    fn write(o: *const ScriptOut, jw: *Stringify) !void {
        try jw.beginObject();
        try jw.objectField("dialogs");
        try jw.beginArray();
        for (o.dialogs.items) |d| try writeDialog(jw, d);
        try jw.endArray();
        if (o.ask) |q| {
            try jw.objectField("ask");
            try writeDialog(jw, q);
        }
        try jw.objectField("timers");
        try jw.write(o.timers.items);
        try jw.objectField("cleared");
        try jw.write(o.cleared.items);
        if (o.focus) |f| {
            try jw.objectField("focus");
            try jw.write(f);
        }
        if (o.page) |p| {
            try jw.objectField("page");
            try jw.write(p);
        }
        try jw.endObject();
    }
};

fn writeDialog(jw: *Stringify, d: pdf.acrojs.Dialog) !void {
    try jw.beginObject();
    try jw.objectField("kind");
    try jw.write(@tagName(d.kind));
    try jw.objectField("message");
    try jw.write(d.message);
    try jw.objectField("title");
    try jw.write(d.title);
    if (d.kind == .alert) {
        try jw.objectField("icon");
        try jw.write(d.icon);
        try jw.objectField("buttons");
        try jw.write(d.buttons);
    } else {
        try jw.objectField("default");
        try jw.write(d.default);
        try jw.objectField("label");
        try jw.write(d.label);
        try jw.objectField("password");
        try jw.write(d.password);
    }
    try jw.endObject();
}

/// Answers to the scripts' dialogs (`answers` of a request): a number is
/// an alert's button (1 OK, 2 Cancel, 3 No, 4 Yes), a string the text
/// given to a question (or a button's name), null a cancelled question.
fn parseAnswers(a: Allocator, v: ?std.json.Value) !?[]const pdf.acrojs.Answer {
    const list = v orelse return &.{};
    if (list == .null) return &.{};
    return pdf.acrojs.answersFromJson(a, list);
}

fn sendInfo(x: *Exchange, sess: *Session, status: Status, out: Outcome) !void {
    sess.mutex.lockUncancelable(x.io());
    defer sess.mutex.unlock(x.io());
    const o = try JsonOut.create(x.arena);
    try writeInfo(x, &o.jw, sess, out);
    try x.sendJson(status, o.bytes());
}

fn sectionError(jw: *Stringify, field: []const u8, err: anyerror) !void {
    try jw.objectField(field);
    try jw.write(null);
    var buf: [64]u8 = undefined;
    const ef = std.fmt.bufPrint(&buf, "{s}Error", .{field}) catch "error";
    try jw.objectField(ef);
    try jw.write(@errorName(err));
}

/// The full document description. Caller holds `sess.mutex`.
fn writeInfo(x: *Exchange, jw: *Stringify, sess: *Session, out: Outcome) !void {
    const arena = x.arena;
    try jw.beginObject();
    try jw.objectField("id");
    try jw.write(sess.idSlice());
    try jw.objectField("name");
    try jw.write(sess.name);
    try jw.objectField("version");
    try jw.write(sess.version);
    try jw.objectField("size");
    try jw.write(sess.bytes.len);
    try jw.objectField("canUndo");
    try jw.write(sess.undo.items.len > 0);
    try jw.objectField("canRedo");
    try jw.write(sess.redo.items.len > 0);
    try jw.objectField("undoLabel");
    try jw.write(sess.undoLabel());
    try jw.objectField("redoLabel");
    try jw.write(sess.redoLabel());
    if (out.notes.len > 0) {
        try jw.objectField("notes");
        try jw.write(out.notes);
    }
    if (out.warnings.len > 0) {
        try jw.objectField("warnings");
        try jw.write(out.warnings);
    }
    if (out.select) |sel| {
        try jw.objectField("select");
        try jw.write(sel);
    }
    if (out.cancelled) {
        try jw.objectField("cancelled");
        try jw.write(true);
    }
    if (out.requests.len > 0) {
        try jw.objectField("requests");
        try jw.beginArray();
        for (out.requests) |q| try jw.write(.{ .kind = @tagName(q.kind), .file = q.file, .xdp = q.xdp });
        try jw.endArray();
    }
    if (out.signed_field) |f| {
        try jw.objectField("signedField");
        try jw.write(f);
    }
    if (out.script) |so| if (!so.empty()) {
        try jw.objectField("script");
        try so.write(jw);
    };

    const doc = sess.doc(x.gpa()) catch |err| {
        try jw.objectField("error");
        try jw.write(@errorName(err));
        try jw.endObject();
        return;
    };
    try jw.objectField("pdfVersion");
    try jw.print("\"{d}.{d}\"", .{ doc.version.major, doc.version.minor });

    // Pages.
    const count = doc.pageCount() catch 0;
    try jw.objectField("pageCount");
    try jw.write(count);
    try jw.objectField("pages");
    try jw.beginArray();
    for (0..count) |i| {
        try jw.beginObject();
        if (doc.pageDict(i)) |page| {
            const mb = doc.pageMediaBox(page) catch [4]f64{ 0, 0, 612, 792 };
            const cb = doc.pageCropBox(page) catch mb;
            try jw.objectField("w");
            try jw.write(cb[2] - cb[0]);
            try jw.objectField("h");
            try jw.write(cb[3] - cb[1]);
            try jw.objectField("rotate");
            try jw.write(doc.pageRotation(page) catch 0);
            try jw.objectField("mediaBox");
            try jw.write(mb);
            try jw.objectField("cropBox");
            try jw.write(cb);
            // Page open and close actions (the editor sends PageOpen and
            // PageClose events for them).
            if (doc.getDict(page, "AA") catch null) |aa| {
                try jw.objectField("actions");
                try jw.beginArray();
                for ([_][]const u8{ "O", "C" }) |k| if (aa.get(k) != null) try jw.write(k);
                try jw.endArray();
            }
        } else |err| {
            try jw.objectField("error");
            try jw.write(@errorName(err));
        }
        try jw.endObject();
    }
    try jw.endArray();

    // Metadata (pdf.meta).
    if (pdf.meta.getInfo(doc, arena)) |entries| {
        try jw.objectField("info");
        try jw.write(entries);
    } else |err| try sectionError(jw, "info", err);

    if (pdf.meta.outline(doc, arena)) |items| {
        try jw.objectField("outline");
        try jw.write(items);
    } else |err| try sectionError(jw, "outline", err);

    // Attachments (pdf.attach) — without their data.
    if (pdf.attach.list(doc, arena)) |atts| {
        try jw.objectField("attachments");
        try jw.beginArray();
        for (atts, 0..) |att, i| {
            try jw.beginObject();
            try jw.objectField("index");
            try jw.write(i);
            try jw.objectField("name");
            try jw.write(att.name);
            try jw.objectField("description");
            try jw.write(att.description);
            try jw.objectField("size");
            try jw.write(att.data.len);
            try jw.objectField("page");
            try jw.write(att.page);
            try jw.endObject();
        }
        try jw.endArray();
    } else |err| try sectionError(jw, "attachments", err);

    // Form fields (pdf.forms) — serialized generically (plain data only).
    if (pdf.forms.listFields(doc, arena)) |fields| {
        try jw.objectField("fields");
        try writePlain(jw, fields, 0);
        try writeDisplay(jw, fields, sess.scripts);
    } else |err| try sectionError(jw, "fields", err);

    // The XFA form: its fields, buttons and events (pdf.xfa).
    if (pdf.xfa.formInfo(doc, arena)) |fi| {
        if (fi) |info| {
            var form = info;
            // Images an XFA-only form names that cannot be read: the
            // editor offers to upload them.
            if (form.dynamic) {
                var src: images.Source = .{ .im = &sess.images, .io = x.io() };
                const iface = src.iface();
                const base = sess.images.openBase(x.io());
                defer if (base) |d| d.close(x.io());
                form.missing_images = pdf.xfapages.missingImages(doc, arena, .{ .base_dir = base, .io = x.io(), .images = &iface }) catch &.{};
            }
            try jw.objectField("xfa");
            try writePlain(jw, form, 0);
        }
    } else |err| try sectionError(jw, "xfa", err);

    // Annotations, including widgets with their field data (annots.zig).
    if (annots.list(doc, arena)) |items| {
        try jw.objectField("annotations");
        try jw.write(items);
    } else |err| try sectionError(jw, "annotations", err);

    // Signature fields, counted (GET signatures checks them).
    if (signatureCounts(doc, arena)) |counts| {
        try jw.objectField("signatures");
        try jw.write(counts);
    } else |err| try sectionError(jw, "signatures", err);

    try writeFormScripts(jw, doc, arena);
    try jw.endObject();
}

/// `display`: the text the format scripts show for the fields whose value
/// they formatted (`{name: text}`), which the editor shows in a field
/// that does not have the focus.
fn writeDisplay(jw: *Stringify, fields: []const pdf.forms.Field, scripts: ?*pdf.acrojs.Session) !void {
    try jw.objectField("display");
    try jw.beginObject();
    if (scripts) |sc| for (fields) |f| {
        if (sc.displayText(f.name, if (f.values.len > 0) f.values[0] else "")) |text| {
            try jw.objectField(f.name);
            try jw.write(text);
        }
    };
    try jw.endObject();
}

/// `formScripts`: whether the document has scripts to run when it is
/// opened (document-level JavaScript, an open action), and the document
/// actions it has (WS, DS, WC, WP, DP), which the editor sends events for.
fn writeFormScripts(jw: *Stringify, doc: *pdf.Document, arena: Allocator) !void {
    const cat = doc.catalog() catch return;
    var open = false;
    if (doc.getDict(cat, "Names") catch null) |names| open = (doc.getObj(names, "JavaScript") catch null) != null;
    if (!open) if (doc.getDict(cat, "OpenAction") catch null) |oa| {
        open = if (doc.getName(oa, "S") catch null) |s| eql(s, "JavaScript") else false;
    };
    var actions: std.ArrayList([]const u8) = .empty;
    if (doc.getDict(cat, "AA") catch null) |aa| for ([_][]const u8{ "WS", "DS", "WC", "WP", "DP" }) |k| {
        if (aa.get(k) != null) try actions.append(arena, k);
    };
    try jw.objectField("formScripts");
    try jw.write(.{ .open = open, .actions = actions.items });
}

const SignatureCounts = struct {
    /// Signature fields, signed or not.
    fields: usize = 0,
    /// Signed fields, document time stamps included.
    signed: usize = 0,
    /// Document time stamps.
    timestamps: usize = 0,
};

fn signatureCounts(doc: *pdf.Document, a: Allocator) !SignatureCounts {
    var c: SignatureCounts = .{};
    for (try pdf.signature.collectFields(doc, a)) |f| {
        c.fields += 1;
        const v = (try doc.getDict(f.dict, "V")) orelse continue;
        c.signed += 1;
        if (v.isType("DocTimeStamp")) c.timestamps += 1;
    }
    return c;
}

/// Serialize plain data (numbers, strings, enums, optionals, slices, structs
/// and tagged unions of those); pointers to single objects (document
/// internals) are skipped so arbitrary library structs are safe to dump.
fn writePlain(jw: *Stringify, v: anytype, comptime depth: u32) Stringify.Error!void {
    const T = @TypeOf(v);
    if (comptime depth > 6) return jw.write(null);
    switch (@typeInfo(T)) {
        .bool, .int, .comptime_int, .null => try jw.write(v),
        .float, .comptime_float => try jw.write(if (std.math.isFinite(v)) v else 0),
        .@"enum", .enum_literal => try jw.write(v),
        .optional => if (v) |inner| try writePlain(jw, inner, depth) else try jw.write(null),
        .array => |info| {
            if (info.child == u8) return jw.write(&v);
            try jw.beginArray();
            for (v) |item| try writePlain(jw, item, depth + 1);
            try jw.endArray();
        },
        .pointer => |info| switch (info.size) {
            .slice => {
                if (info.child == u8) return jw.write(v);
                try jw.beginArray();
                for (v) |item| try writePlain(jw, item, depth + 1);
                try jw.endArray();
            },
            .one => switch (@typeInfo(info.child)) {
                .array => try writePlain(jw, v.*, depth),
                else => try jw.write(null),
            },
            else => try jw.write(null),
        },
        .@"struct" => |info| {
            try jw.beginObject();
            inline for (info.field_names, info.field_types) |fname, ftype| {
                if (comptime isPlain(ftype, 0)) {
                    try jw.objectField(fname);
                    try writePlain(jw, @field(v, fname), depth + 1);
                }
            }
            try jw.endObject();
        },
        .@"union" => |info| {
            if (info.tag_type == null) return jw.write(null);
            switch (v) {
                inline else => |payload| try writePlain(jw, payload, depth + 1),
            }
        },
        else => try jw.write(null),
    }
}

fn isPlain(comptime T: type, comptime depth: u32) bool {
    if (depth > 4) return true;
    return switch (@typeInfo(T)) {
        .bool, .int, .float, .@"enum", .comptime_int, .comptime_float => true,
        .optional => |o| isPlain(o.child, depth + 1),
        .array => |a| isPlain(a.child, depth + 1),
        .pointer => |p| p.size == .slice or (p.size == .one and @typeInfo(p.child) == .array),
        .@"struct", .@"union" => true,
        else => false,
    };
}

// PDF bytes, download

fn contentDisposition(a: Allocator, kind: []const u8, name: []const u8) ![]const u8 {
    var ascii: std.ArrayList(u8) = .empty;
    var pct: std.ArrayList(u8) = .empty;
    for (name) |c| {
        try ascii.append(a, if (c >= 0x20 and c < 0x7f and c != '"' and c != '\\') c else '_');
        if (std.ascii.isAlphanumeric(c) or c == '.' or c == '-' or c == '_') {
            try pct.append(a, c);
        } else {
            try pct.print(a, "%{X:0>2}", .{c});
        }
    }
    return std.fmt.allocPrint(a, "{s}; filename=\"{s}\"; filename*=UTF-8''{s}", .{ kind, ascii.items, pct.items });
}

fn sendPdf(x: *Exchange, sess: *Session, attachment: bool) !void {
    var ver_buf: [16]u8 = undefined;
    sess.mutex.lockUncancelable(x.io());
    const bytes = x.arena.dupe(u8, sess.bytes) catch |err| {
        sess.mutex.unlock(x.io());
        return err;
    };
    const ver = std.fmt.bufPrint(&ver_buf, "{d}", .{sess.version}) catch "0";
    const name = try x.arena.dupe(u8, sess.name);
    sess.mutex.unlock(x.io());
    try x.send(.ok, "application/pdf", bytes, &.{
        .{ .name = "cache-control", .value = "no-store" },
        .{ .name = "x-pdf-version", .value = ver },
        .{ .name = "content-disposition", .value = try contentDisposition(x.arena, if (attachment) "attachment" else "inline", name) },
    });
}

/// The PDF for PDF.js's XFA layer: the template packet with what it
/// takes from fragment files put in (pdf.xfa.inlineFragments), and the
/// images the form names by href put in as base64, read as its pages are
/// drawn (uploads, the opened file's folder, data: URIs, the PDF's named
/// images: pdf.xfapages.inlineImages); else the document as it is. Only
/// for viewing: the document is not changed.
fn sendViewPdf(x: *Exchange, sess: *Session) !void {
    var ver_buf: [16]u8 = undefined;
    sess.mutex.lockUncancelable(x.io());
    const bytes = x.arena.dupe(u8, sess.bytes) catch |err| {
        sess.mutex.unlock(x.io());
        return err;
    };
    const ver = std.fmt.bufPrint(&ver_buf, "{d}", .{sess.version}) catch "0";
    const name = try x.arena.dupe(u8, sess.name);
    sess.mutex.unlock(x.io());
    var out = bytes;
    inlined: {
        const doc = sess.openDoc(x.gpa(), bytes) catch break :inlined;
        defer doc.deinit();
        const fragments = pdf.xfa.inlineFragments(doc, x.gpa()) catch false;
        var src: images.Source = .{ .im = &sess.images, .io = x.io() };
        const iface = src.iface();
        const base = sess.images.openBase(x.io());
        defer if (base) |d| d.close(x.io());
        const pictures = pdf.xfapages.inlineImages(doc, x.gpa(), .{ .io = x.io(), .base_dir = base, .images = &iface }) catch false;
        if (!fragments and !pictures) break :inlined;
        const saved = pdf.writer.saveToBytes(doc, x.gpa(), .{}) catch break :inlined;
        defer x.gpa().free(saved);
        out = try x.arena.dupe(u8, saved);
    }
    try x.send(.ok, "application/pdf", out, &.{
        .{ .name = "cache-control", .value = "no-store" },
        .{ .name = "x-pdf-version", .value = ver },
        .{ .name = "content-disposition", .value = try contentDisposition(x.arena, "inline", name) },
    });
}

/// The PDF to print: an XFA-only form with its pages drawn from the form
/// (laid out as pdftools render draws it), else the document as it is.
fn sendPrintPdf(x: *Exchange, sess: *Session) !void {
    sess.mutex.lockUncancelable(x.io());
    const bytes = x.arena.dupe(u8, sess.bytes) catch |err| {
        sess.mutex.unlock(x.io());
        return err;
    };
    const name = try x.arena.dupe(u8, sess.name);
    sess.mutex.unlock(x.io());
    var out = bytes;
    drawn: {
        const doc = sess.openDoc(x.gpa(), bytes) catch break :drawn;
        defer doc.deinit();
        if (!(pdf.xfa.isXfaOnly(doc) catch false)) break :drawn;
        const now = std.Io.Timestamp.now(x.io(), .real).toMilliseconds();
        var src: images.Source = .{ .im = &sess.images, .io = x.io() };
        const iface = src.iface();
        const base = sess.images.openBase(x.io());
        defer if (base) |d| d.close(x.io());
        const res = pdf.xfapages.drawForm(doc, x.gpa(), .{
            .now = now,
            .std_fonts = &render_fonts,
            .io = x.io(),
            .system_fonts = x.server.opts.system_fonts,
            .base_dir = base,
            .images = &iface,
        }) catch break :drawn;
        if (res == null) break :drawn;
        const saved = pdf.writer.saveToBytes(doc, x.gpa(), .{}) catch break :drawn;
        defer x.gpa().free(saved);
        out = try x.arena.dupe(u8, saved);
    }
    try x.send(.ok, "application/pdf", out, &.{
        .{ .name = "cache-control", .value = "no-store" },
        .{ .name = "content-disposition", .value = try contentDisposition(x.arena, "inline", name) },
    });
}

const EncryptReq = struct {
    user_password: []const u8 = "",
    owner_password: []const u8 = "",
    method: []const u8 = "aes_256",
    print: bool = true,
    print_high: bool = true,
    copy: bool = true,
    modify: bool = true,
    annotate: bool = true,
    fill_forms: bool = true,
    assemble: bool = true,
    accessibility: bool = true,
};

const DownloadReq = struct {
    object_streams: bool = false,
    uncompress: bool = false,
    name: ?[]const u8 = null,
    encrypt: ?EncryptReq = null,
};

/// Largest POST download request: options and passwords.
const max_download_body = 64 * 1024;

fn downloadPost(x: *Exchange, sess: *Session) !void {
    // The passwords to encrypt with live in memory cleared when the request
    // ends, and are cleared from the connection's receive buffer.
    var zeroing: secret.ZeroingAllocator = .{ .parent = x.gpa() };
    var secret_arena: std.heap.ArenaAllocator = .init(zeroing.allocator());
    defer secret_arena.deinit();
    const sa = secret_arena.allocator();
    const body = try x.readBodyMax(sa, max_download_body);
    x.wipeReceived();
    const req = std.json.parseFromSliceLeaky(DownloadReq, sa, if (body.len == 0) "{}" else body, .{ .ignore_unknown_fields = true }) catch
        return x.sendError(.bad_request, "InvalidJson", "expected {object_streams, name, encrypt:{user_password, owner_password, method, print, copy, ...}}");
    return download(x, sess, req);
}

fn download(x: *Exchange, sess: *Session, req_in: ?DownloadReq) !void {
    var req = req_in orelse DownloadReq{};
    if (req_in == null) {
        req.object_streams = x.queryFlag("object_streams");
        req.uncompress = x.queryFlag("uncompress");
        req.name = x.queryParam("name");
    }
    const plain = !req.object_streams and !req.uncompress and req.encrypt == null;
    if (plain and req.name == null) return sendPdf(x, sess, true);

    var name: []const u8 = undefined;
    var bytes: []const u8 = undefined;
    {
        sess.mutex.lockUncancelable(x.io());
        defer sess.mutex.unlock(x.io());
        name = try x.arena.dupe(u8, req.name orelse sess.name);
        if (plain) {
            bytes = try x.arena.dupe(u8, sess.bytes);
        } else {
            var opts: pdf.SaveOptions = .{ .object_streams = req.object_streams, .uncompress = req.uncompress };
            if (req.encrypt) |e| {
                const method = std.meta.stringToEnum(pdf.crypt.Method, e.method) orelse
                    return x.sendError(.bad_request, "BadMethod", "encryption method must be one of rc4_40, rc4_128, aes_128, aes_256");
                var perms: pdf.crypt.Permissions = .all;
                perms.print = e.print;
                perms.print_high = e.print_high;
                perms.copy = e.copy;
                perms.modify = e.modify;
                perms.annotate = e.annotate;
                perms.fill_forms = e.fill_forms;
                perms.assemble = e.assemble;
                perms.accessibility = e.accessibility;
                opts.encrypt = .{
                    .method = method,
                    .user_password = e.user_password,
                    .owner_password = if (e.owner_password.len > 0) e.owner_password else e.user_password,
                    .permissions = perms,
                };
            }
            const doc = pdf.Document.open(x.gpa(), sess.bytes, .{ .borrow = true }) catch |err|
                return x.sendError(.internal_server_error, @errorName(err), "cannot parse the current document");
            defer doc.deinit();
            const out = pdf.writer.saveToBytes(doc, x.gpa(), opts) catch |err| {
                const status: Status = if (err == error.UnsupportedEncryption) .unprocessable_entity else .internal_server_error;
                const msg = if (err == error.UnsupportedEncryption) "unsupported encryption method" else "cannot serialize the document";
                return x.sendError(status, @errorName(err), msg);
            };
            defer x.gpa().free(out);
            bytes = try x.arena.dupe(u8, out);
        }
    }
    try x.send(.ok, "application/pdf", bytes, &.{
        .{ .name = "cache-control", .value = "no-store" },
        .{ .name = "content-disposition", .value = try contentDisposition(x.arena, "attachment", name) },
    });
}

// Undo / redo

fn undoRedo(x: *Exchange, sess: *Session, undo: bool) !void {
    // The form's scripts go back to the revision too: their timers.
    var script: ScriptOut = .{};
    var notes: []const []const u8 = &.{};
    const changed = blk: {
        sess.mutex.lockUncancelable(x.io());
        defer sess.mutex.unlock(x.io());
        const moved = if (undo) try sess.undoStep(x.gpa()) else try sess.redoStep(x.gpa());
        if (moved) {
            const r = try sess.restoreScripts(x.arena);
            try script.timers.appendSlice(x.arena, r.timers);
            try script.cleared.appendSlice(x.arena, r.cleared);
            notes = r.notes;
            scriptsDone(x, sess);
        }
        break :blk moved;
    };
    if (!changed) return x.sendError(.conflict, if (undo) "NothingToUndo" else "NothingToRedo", if (undo) "nothing to undo" else "nothing to redo");
    return sendInfo(x, sess, .ok, .{ .script = &script, .notes = notes });
}

/// After a request that may have run the form's scripts (caller holds
/// `sess.mutex`): the memory of all documents' scripts within the total.
fn scriptsDone(x: *Exchange, sess: *Session) void {
    if (sess.scripts == null) return;
    sess.scriptsRan();
    x.server.store.trimScripts(sess);
}

/// A request that ran the form's scripts changed nothing: their state goes
/// back to what it was before it. The notes (in `a`) say what could not.
fn rollbackScripts(sess: *Session, a: Allocator) []const []const u8 {
    const st = sess.before orelse return &.{};
    const scripts = sess.scripts orelse return &.{};
    const r = scripts.restore(st, a) catch return &.{};
    return r.notes;
}

/// An error message with the notes of the scripts' rollback.
fn withNotes(a: Allocator, msg: []const u8, notes: []const []const u8) Allocator.Error![]const u8 {
    if (notes.len == 0) return msg;
    return std.mem.concat(a, u8, &.{ msg, " (", try std.mem.join(a, "; ", notes), ")" });
}

// Text, attachments, blobs

/// What a signature report describes, sent before its fields.
const ReportState = struct {
    /// The document version checked.
    version: u32,
    /// The document was edited since it was opened (it is not the file as
    /// opened).
    edited: bool,
    /// An edit rewrote the signed document in full (see
    /// `Session.rewritten`): its signatures no longer verify.
    rewritten: bool,
    /// The file was encrypted and its signatures were checked when it was
    /// opened; the editor works on a decrypted copy, which is not signed.
    decrypted: bool,
    /// Checking the file as opened online needs its password again (it is
    /// not kept): POST it with the request.
    needs_password: bool = false,
    /// Revocation was also checked with the CAs.
    online: bool = false,
};

/// `report` (a JSON object) with the fields of `state` in front.
fn withState(a: Allocator, report: []const u8, state: ReportState) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(a);
    var jw: Stringify = .{ .writer = &aw.writer };
    try jw.write(state);
    const head = aw.written();
    const body = std.mem.trim(u8, report, " \t\r\n");
    if (body.len < 2 or body[0] != '{') return error.InvalidReport;
    const rest = std.mem.trimStart(u8, body[1..], " \t\r\n");
    const sep: []const u8 = if (rest.len > 0 and rest[0] == '}') "" else ",";
    return std.mem.concat(a, u8, &.{ head[0 .. head.len - 1], sep, rest });
}

/// GET /api/docs/:id/signatures: the `pdftools signatures --json` report
/// of the current document, after `ReportState`. An encrypted file is
/// reported as opened while no edit has been made (the session holds a
/// decrypted rewrite, and the encrypted file for online checks). With
/// `online=1`, revocation is also checked with the CAs: network requests,
/// made without holding the document. POST {"password"} with `online=1`
/// re-checks an encrypted file as opened whose user password is not empty;
/// the password is used for this request only.
fn signatures(x: *Exchange, sess: *Session) !void {
    const gpa = x.gpa();
    const store = &x.server.store;
    const online = x.queryFlag("online");
    // The password of an encrypted file as opened, in memory cleared when
    // the request ends (as for signing).
    var zeroing: secret.ZeroingAllocator = .{ .parent = gpa };
    var secret_arena: std.heap.ArenaAllocator = .init(zeroing.allocator());
    defer secret_arena.deinit();
    var password: ?[]const u8 = null;
    if (x.method == .POST) {
        const sa = secret_arena.allocator();
        x.keep_alive = false;
        const body = try x.readBodyMax(sa, 16 * 1024);
        x.wipeReceived();
        const req = std.json.parseFromSliceLeaky(struct { password: ?[]const u8 = null }, sa, body, .{ .ignore_unknown_fields = true }) catch
            return x.sendError(.bad_request, "InvalidJson", "expected {password}");
        password = req.password;
    }
    var state: ReportState = undefined;
    var bytes: []const u8 = undefined;
    var as_opened = false;
    {
        sess.mutex.lockUncancelable(x.io());
        defer sess.mutex.unlock(x.io());
        state = .{
            .version = sess.version,
            .edited = !sess.pristine,
            .rewritten = sess.rewritten,
            .decrypted = sess.opened_signatures != null,
            .needs_password = sess.opened_needs_password,
        };
        if (sess.pristine) if (sess.opened_signatures) |j| {
            if (!online) return x.sendJson(.ok, try withState(x.arena, j, state));
            const original = sess.opened_original orelse return x.sendError(.conflict, "OnlineCheckUnavailable", "the signatures were checked on the encrypted file as opened, which is not kept; " ++
                "check that file with pdftools signatures --online");
            if (sess.opened_needs_password and password == null) return x.sendError(.unauthorized, "DocumentPasswordRequired", "the file as opened is encrypted: send its password to check it online");
            bytes = try x.arena.dupe(u8, original);
            as_opened = true;
        };
        if (!as_opened) {
            if (!online) {
                const doc = sess.doc(gpa) catch |err| return x.sendError(.internal_server_error, @errorName(err), "cannot parse document");
                const json = store.signatureReport(x.arena, doc, sess.bytes, null, null) catch |err| {
                    return x.sendError(.internal_server_error, @errorName(err), "cannot read the signatures");
                };
                return x.sendJson(.ok, try withState(x.arena, json, state));
            }
            bytes = try x.arena.dupe(u8, sess.bytes);
        }
    }
    const doc = pdf.Document.open(zeroing.allocator(), bytes, .{ .borrow = true, .password = if (as_opened) password orelse "" else "" }) catch |err| switch (err) {
        error.IncorrectPassword => return x.sendError(.unauthorized, "IncorrectPassword", "wrong password for the file as opened"),
        else => return x.sendError(.internal_server_error, @errorName(err), "cannot parse document"),
    };
    defer doc.deinit();
    var http: pdf.net.Http = .{ .gpa = gpa, .io = x.io() };
    var net_state: pdf.revocation.Online = .{ .fetcher = http.fetcher(), .io = x.io(), .allow_private = store.online_private };
    const note: ?[]const u8 = if (as_opened) "checked on the encrypted file as opened; the editor works on a decrypted copy, which is not signed" else null;
    const json = store.signatureReport(x.arena, doc, bytes, note, &net_state) catch |err| {
        return x.sendError(.internal_server_error, @errorName(err), "cannot read the signatures");
    };
    state.online = true;
    return x.sendJson(.ok, try withState(x.arena, json, state));
}

// Signing

/// POST /api/docs/:id/sign. `cert`, `key` and `chain` are PEM text, or the
/// base64 (or a data: URL) of a PEM or DER file; the certificates come from
/// `key` when `cert` is empty. `rect` is [x0, y0, x1, y1] of a new visible
/// field on `page`; see sign.Options for the rest.
const SignReq = struct {
    version: ?u32 = null,
    cert: []const u8 = "",
    key: []const u8 = "",
    /// The key file's password; empty or absent: none (the empty password
    /// is tried).
    key_password: ?[]const u8 = null,
    chain: ?[]const u8 = null,
    field: ?[]const u8 = null,
    page: ?u32 = null,
    rect: ?[4]f64 = null,
    name: ?[]const u8 = null,
    reason: ?[]const u8 = null,
    location: ?[]const u8 = null,
    contact: ?[]const u8 = null,
    tsa: ?[]const u8 = null,
    tsa_user: ?[]const u8 = null,
    tsa_password: ?[]const u8 = null,
    ltv: bool = false,
    /// PNG or JPEG (base64) shown in a visible signature instead of the
    /// text.
    image: ?[]const u8 = null,
};

/// Largest sign request: a key, certificates and an image.
const max_sign_body = 8 << 20;

/// A file sent as PEM text, or base64 of its bytes; null if neither.
fn fileInput(a: Allocator, s: []const u8) !?[]const u8 {
    if (std.mem.indexOf(u8, s, "-----BEGIN ") != null) return s;
    const b64 = if (std.mem.indexOf(u8, s, "base64,")) |i| s[i + "base64,".len ..] else s;
    const dec = std.base64.standard.decoderWithIgnore(" \t\r\n");
    const buf = try a.alloc(u8, dec.calcSizeUpperBound(b64.len));
    const n = dec.decode(buf, b64) catch return null;
    if (n == 0) return null;
    return buf[0..n];
}

/// Why a request is refused.
const Refusal = struct { status: Status, code: []const u8, msg: []const u8 };

const Credentials = struct {
    key: pdf.keys.PrivateKey,
    /// The signer's certificate, then its chain (DER).
    certs: []const []const u8,
};

/// The key and certificates of a sign request, parsed in `sa` (secret
/// memory), or why they are refused (messages in `a`).
fn readCredentials(sa: Allocator, a: Allocator, req: SignReq, out: *Credentials) !?Refusal {
    if (req.key.len == 0) return .{ .status = .bad_request, .code = "MissingKey", .msg = "send the private key ('key')" };
    const key_file = (try fileInput(sa, req.key)) orelse
        return .{ .status = .unprocessable_entity, .code = "InvalidKey", .msg = "the private key is neither PEM text nor base64" };
    const bundle = pdf.keys.load(sa, key_file, optText(req.key_password)) catch |err| {
        const r: Refusal = .{ .status = .unprocessable_entity, .code = @errorName(err), .msg = "" };
        return switch (err) {
            error.PasswordRequired => .{ .status = r.status, .code = "KeyPasswordRequired", .msg = "the key file is encrypted: enter its password" },
            error.WrongPassword => .{ .status = r.status, .code = "WrongKeyPassword", .msg = "wrong password for the key file" },
            error.MacMismatch => .{ .status = r.status, .code = "KeyFileDamaged", .msg = "the password is right but the key file's integrity check (MAC) fails: it is damaged or was altered" },
            error.UnsupportedEncryption => .{ .status = r.status, .code = "UnsupportedKeyEncryption", .msg = "the key file is encrypted with an algorithm or PKCS #12 mode that is not supported" },
            error.TooManyIterations => .{ .status = r.status, .code = "KeyTooExpensive", .msg = "the key file asks for more key-derivation work than allowed" },
            error.UnsupportedKey => .{ .status = r.status, .code = r.code, .msg = "unsupported key type (RSA and EC P-256/P-384 keys are supported)" },
            error.KeyTooSmall => .{ .status = r.status, .code = r.code, .msg = "RSA keys must have at least 2048 bits" },
            error.KeyTooLarge => .{ .status = r.status, .code = r.code, .msg = "RSA keys may have at most 4096 bits" },
            error.InvalidKey => .{ .status = r.status, .code = r.code, .msg = "no private key in the key file" },
            error.OutOfMemory => error.OutOfMemory,
        };
    };
    out.key = bundle.key;
    var certs: std.ArrayList([]const u8) = .empty;
    // Without `cert`, the certificates come from the key file (PEM or PKCS #12).
    const separate = req.cert.len > 0;
    if (!separate) {
        if (bundle.certs.len == 0) return .{ .status = .unprocessable_entity, .code = "MissingCertificate", .msg = "send the signer's certificate ('cert'), or a key file that holds it" };
        for (bundle.certs) |c| {
            _ = pdf.x509.Certificate.parse(c) catch
                return .{ .status = .unprocessable_entity, .code = "InvalidCertificate", .msg = "the key file holds a certificate that cannot be parsed" };
            try certs.append(sa, c);
        }
    }
    for ([_]?[]const u8{ if (separate) req.cert else null, optText(req.chain) }, 0..) |input, i| {
        const what = if (i == 0) "certificate" else "chain";
        const text = input orelse continue;
        const file = (try fileInput(sa, text)) orelse return .{
            .status = .unprocessable_entity,
            .code = "InvalidCertificate",
            .msg = try std.fmt.allocPrint(a, "the {s} is neither PEM text nor base64", .{what}),
        };
        const blocks: []const pdf.der.PemBlock = pdf.der.pemBlocks(sa, file) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => &.{},
        };
        const before = certs.items.len;
        for (blocks) |b| {
            if (b.label.len > 0 and !std.mem.eql(u8, b.label, "CERTIFICATE")) continue;
            _ = pdf.x509.Certificate.parse(b.der) catch
                return .{ .status = .unprocessable_entity, .code = "InvalidCertificate", .msg = try std.fmt.allocPrint(a, "the {s} file holds a certificate that cannot be parsed", .{what}) };
            try certs.append(sa, b.der);
        }
        if (certs.items.len == before) return .{ .status = .unprocessable_entity, .code = "MissingCertificate", .msg = if (i > 0)
            "no certificate in the chain file"
        else
            "no certificate in the certificate file (PEM or DER)" };
    }
    out.certs = certs.items;
    return null;
}

/// Optional text: empty counts as absent.
fn optText(s: ?[]const u8) ?[]const u8 {
    const v = s orelse return null;
    return if (v.len == 0) null else v;
}

/// Sign the document in a new revision (an incremental update), as
/// `pdftools sign` does. The key, the certificates and the TSA password
/// live in memory that is zeroed when the request ends (secret.zig),
/// together with everything derived from them: the parsed request, the
/// signing document and the HTTP client of the time-stamping authority.
/// Nothing of them is logged or kept. The document is not held while the
/// time-stamping authority and the CAs are asked.
fn signDoc(x: *Exchange, sess: *Session) !void {
    const gpa = x.gpa();
    const io = x.io();
    var zeroing: secret.ZeroingAllocator = .{ .parent = gpa };
    const z = zeroing.allocator();
    var secret_arena: std.heap.ArenaAllocator = .init(z);
    defer secret_arena.deinit();
    const sa = secret_arena.allocator();
    // The connection closes after the reply, and the server clears its
    // receive buffer then.
    x.keep_alive = false;
    const body = try x.readBodyMax(sa, max_sign_body);
    x.wipeReceived();
    const req = std.json.parseFromSliceLeaky(SignReq, sa, body, .{ .ignore_unknown_fields = true }) catch
        return x.sendError(.bad_request, "InvalidJson", "expected {key, key_password?, cert?, chain?, field?, page?, rect?, image?, name?, reason?, location?, contact?, tsa?, tsa_user?, tsa_password?, ltv?, version?}");
    // HTTP Basic authentication sends the TSA's user name and password as
    // they are: over https only, as the CLI does.
    if (optText(req.tsa)) |url| if ((optText(req.tsa_user) != null or optText(req.tsa_password) != null) and !isHttps(url))
        return x.sendError(.bad_request, "TsaNeedsHttps", "a TSA user name and password are sent over https only, and the time-stamping authority's URL is not an https: URL");

    var opts: pdf.sign.Options = .{ .cert = "", .key = undefined, .time = 0 };
    opts.field = optText(req.field);
    opts.name = optText(req.name);
    opts.reason = optText(req.reason);
    opts.location = optText(req.location);
    opts.contact = optText(req.contact);
    if (req.page) |p| opts.page = p;
    if (req.rect) |r| {
        for (r) |v| if (!std.math.isFinite(v)) return x.sendError(.bad_request, "BadRect", "rect must be [x0, y0, x1, y1] in points");
        opts.rect = .{ @min(r[0], r[2]), @min(r[1], r[3]), @abs(r[2] - r[0]), @abs(r[3] - r[1]) };
    }
    if (optText(req.image)) |img| {
        opts.image = (try fileInput(sa, img)) orelse return x.sendError(.unprocessable_entity, "InvalidImage", "the image is not base64");
    }

    // The key, then the certificates: the first signs, the rest are its chain.
    var creds: Credentials = undefined;
    if (try readCredentials(sa, x.arena, req, &creds)) |r| return x.sendError(r.status, r.code, r.msg);
    opts.key = &creds.key;
    opts.cert = creds.certs[0];
    opts.chain = creds.certs[1..];

    // The time-stamping authority (and the CAs, for LTV), through an HTTP
    // client whose buffers are zeroed too: they hold the TSA password.
    var http: pdf.net.Http = .{ .gpa = z, .io = io };
    var tsa: pdf.tsp.Client = undefined;
    if (optText(req.tsa)) |url| {
        if (!pdf.net.allowedUrl(url, true)) return x.sendError(.bad_request, "BadTsaUrl", "the time-stamping authority needs an http: or https: URL");
        const user = optText(req.tsa_user);
        const password = optText(req.tsa_password);
        if (password != null and user == null) return x.sendError(.bad_request, "BadTsaUser", "a TSA password needs a TSA user name");
        if (user) |u| if (std.mem.indexOfScalar(u8, u, ':') != null) return x.sendError(.bad_request, "BadTsaUser", "the TSA user name may not contain ':'");
        tsa = .{ .fetcher = http.fetcher(), .io = io, .url = url, .user = user, .password = password, .allow_private = x.server.store.online_private };
        opts.tsa = &tsa;
    } else if (optText(req.tsa_user) != null or optText(req.tsa_password) != null) {
        return x.sendError(.bad_request, "BadTsaUser", "a TSA user name and password go with a TSA URL");
    }

    // A copy of the document, to sign without holding it.
    var version: u32 = undefined;
    var bytes: []const u8 = undefined;
    {
        sess.mutex.lockUncancelable(io);
        defer sess.mutex.unlock(io);
        if (req.version) |v| if (v != sess.version) {
            const msg = try std.fmt.allocPrint(x.arena, "the document changed (version {d}, expected {d}); reload and retry", .{ sess.version, v });
            return x.sendError(.conflict, "VersionConflict", msg);
        };
        version = sess.version;
        bytes = try x.arena.dupe(u8, sess.bytes);
    }

    opts.time = std.Io.Timestamp.now(io, .real).toSeconds();
    var notes: std.ArrayList([]const u8) = .empty;
    var doc = pdf.Document.open(z, bytes, .{ .borrow = true }) catch |err| return x.sendError(.internal_server_error, @errorName(err), "cannot parse the current document");
    defer doc.deinit();
    // A damaged file cannot be updated incrementally. Unsigned, it is
    // rewritten first, as any edit would; signed, rewriting would break its
    // signatures, so sign() refuses it.
    if (doc.repaired and !(pdf.signature.anySigned(doc) catch true)) {
        const clean = pdf.writer.saveToBytes(doc, x.arena, .{}) catch |err| return x.sendError(.internal_server_error, @errorName(err), "cannot rewrite the damaged document");
        const reopened = pdf.Document.open(z, clean, .{ .borrow = true }) catch |err| return x.sendError(.internal_server_error, @errorName(err), "cannot parse the rewritten document");
        doc.deinit();
        doc = reopened;
        try notes.append(x.arena, "the damaged file was rewritten before signing");
    }
    const signed = pdf.sign.sign(doc, z, io, opts) catch |err| return signError(x, doc, err, if (opts.tsa) |t| t.problem() else "");
    defer z.free(signed.bytes);
    const field = try x.arena.dupe(u8, signed.field);
    try notes.append(x.arena, try std.fmt.allocPrint(x.arena, "signed field {s}", .{field}));
    if (opts.tsa != null) try notes.append(x.arena, "with a signature time stamp");

    var out: []const u8 = signed.bytes;
    var ltv_bytes: ?[]u8 = null;
    defer if (ltv_bytes) |b| z.free(b);
    if (req.ltv) {
        const d2 = pdf.Document.open(z, signed.bytes, .{ .borrow = true }) catch |err| return x.sendError(.internal_server_error, @errorName(err), "cannot parse the signed document");
        defer d2.deinit();
        var online: pdf.revocation.Online = .{ .fetcher = http.fetcher(), .io = io, .allow_private = x.server.store.online_private };
        const data = pdf.sign.validationData(d2, d2.allocator(), signed.field, &online, opts.time) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return x.sendError(.internal_server_error, @errorName(err), "cannot read the new signature"),
        };
        for (data.verdicts.items) |v| {
            const what = switch (v.state) {
                .good, .revoked => try std.fmt.allocPrint(x.arena, "{s} ({s})", .{ @tagName(v.state), v.method.?.text() }),
                .unknown => try std.fmt.allocPrint(x.arena, "no answer: {s}", .{v.note orelse "?"}),
                .not_checked => try std.fmt.allocPrint(x.arena, "not checked: {s}", .{v.note orelse "?"}),
            };
            try notes.append(x.arena, try std.fmt.allocPrint(x.arena, "{s}: {s}", .{ v.name, what }));
        }
        if (data.empty()) {
            try notes.append(x.arena, "no revocation data could be fetched: the signature was saved without validation data");
        } else {
            const with = pdf.sign.addValidationData(d2, z, signed.field, &data) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return x.sendError(.internal_server_error, @errorName(err), "cannot add the validation data"),
            };
            ltv_bytes = with.bytes;
            out = with.bytes;
            try notes.append(x.arena, try std.fmt.allocPrint(x.arena, "added {d} certificate(s), {d} OCSP response(s) and {d} CRL(s) to the DSS", .{ data.certs.items.len, data.ocsps.items.len, data.crls.items.len }));
        }
    }

    // A lock or certification that the new signature itself breaks.
    var warnings: std.ArrayList([]const u8) = .empty;
    permissionWarnings(z, x.arena, bytes, out, &warnings) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {},
    };

    const final = try gpa.dupe(u8, out);
    {
        sess.mutex.lockUncancelable(io);
        defer sess.mutex.unlock(io);
        if (sess.version != version) {
            gpa.free(final);
            return x.sendError(.conflict, "VersionConflict", "the document changed while it was being signed; sign again");
        }
        sess.commit(gpa, final, "Digital signature") catch |err| {
            gpa.free(final);
            return err;
        };
    }
    server.logLine("signed field '{s}' of {s}", .{ server.logSafe(x.arena, field), sess.idSlice() });
    return sendInfo(x, sess, .ok, .{ .notes = notes.items, .warnings = warnings.items, .signed_field = field });
}

fn isHttps(url: []const u8) bool {
    const uri = std.Uri.parse(url) catch return false;
    return std.ascii.eqlIgnoreCase(uri.scheme, "https");
}

fn signError(x: *Exchange, doc: *pdf.Document, err: anyerror, tsa_problem: []const u8) !void {
    const status: Status, const msg: []const u8 = switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidCertificate => .{ .unprocessable_entity, "the signer's certificate cannot be parsed" },
        error.KeyDoesNotMatchCertificate => .{ .unprocessable_entity, "the private key does not belong to the signer's certificate (the first one given)" },
        error.FieldAlreadySigned => .{ .conflict, "this field is signed already" },
        error.NotASignatureField => .{ .unprocessable_entity, "a form field with this name exists and is not a signature field" },
        error.FieldExists => .{ .conflict, "this signature field exists already; leave out page and rect to sign it" },
        error.SeveralEmptyFields => .{ .unprocessable_entity, try std.fmt.allocPrint(x.arena, "the document has several empty signature fields ({s}): choose one", .{
            try std.mem.join(x.arena, ", ", pdf.sign.emptyFields(doc, x.arena) catch &.{}),
        }) },
        error.CertifiedNoChanges => .{ .conflict, "the document is certified with no changes allowed (DocMDP P=1); another signature would invalidate the certification" },
        error.InvalidFieldName => .{ .unprocessable_entity, "invalid field name (it may not be empty or contain a period)" },
        error.DuplicateFieldName => .{ .conflict, "a field with this name exists already" },
        error.InvalidRect => .{ .unprocessable_entity, "the rectangle is too small (at least 2 x 2 points)" },
        error.PageOutOfRange => .{ .unprocessable_entity, "page index out of range" },
        error.DamagedDocument => .{ .unprocessable_entity, "the document is damaged (its cross-reference table had to be rebuilt) and signed already: " ++
            "it cannot be updated incrementally, and rewriting it would break its signatures" },
        error.TimeStampFailed => .{ .bad_gateway, try std.fmt.allocPrint(x.arena, "cannot time-stamp: {s}", .{tsa_problem}) },
        error.TimeStampTooLarge => .{ .bad_gateway, "the time-stamp token is larger than the size measured for it; try again" },
        error.UnsupportedImageFormat => .{ .unprocessable_entity, "the image must be PNG or JPEG" },
        error.InvalidImage, error.ImageTooLarge => .{ .unprocessable_entity, try std.fmt.allocPrint(x.arena, "cannot use the image: {s}", .{@errorName(err)}) },
        else => .{ .unprocessable_entity, try std.fmt.allocPrint(x.arena, "cannot sign: {s}", .{@errorName(err)}) },
    };
    return x.sendError(status, @errorName(err), msg);
}

fn extractText(x: *Exchange, sess: *Session) !void {
    const gpa = x.gpa();
    sess.mutex.lockUncancelable(x.io());
    defer sess.mutex.unlock(x.io());
    const doc = sess.doc(gpa) catch |err| return x.sendError(.internal_server_error, @errorName(err), "cannot parse document");
    const count = doc.pageCount() catch 0;
    const o = try JsonOut.create(x.arena);
    const jw = &o.jw;
    if (x.queryParam("page")) |ps| {
        const pi = std.fmt.parseInt(usize, ps, 10) catch return x.sendError(.bad_request, "BadPage", "page must be a zero-based page index");
        if (pi >= count) return x.sendError(.unprocessable_entity, "PageOutOfRange", "page index out of range");
        const text = pdf.text.extractPage(doc, gpa, pi) catch |err| return textError(x, err);
        defer gpa.free(text);
        try jw.beginObject();
        try jw.objectField("page");
        try jw.write(pi);
        try jw.objectField("text");
        try jw.write(text);
        try jw.endObject();
    } else {
        try jw.beginObject();
        try jw.objectField("pages");
        try jw.beginArray();
        for (0..count) |pi| {
            const text = pdf.text.extractPage(doc, gpa, pi) catch |err| return textError(x, err);
            defer gpa.free(text);
            try jw.write(text);
        }
        try jw.endArray();
        try jw.endObject();
    }
    try x.sendJson(.ok, o.bytes());
}

/// GET /api/docs/:id/content?page=N: the objects of a page's own content
/// (pdf.pagecontent), with the ids the content_* ops take.
fn listContent(x: *Exchange, sess: *Session) !void {
    const gpa = x.gpa();
    const ps = x.queryParam("page") orelse return x.sendError(.bad_request, "BadPage", "page (a zero-based page index) is required");
    const pi = std.fmt.parseInt(usize, ps, 10) catch return x.sendError(.bad_request, "BadPage", "page must be a zero-based page index");
    sess.mutex.lockUncancelable(x.io());
    defer sess.mutex.unlock(x.io());
    const doc = sess.doc(gpa) catch |err| return x.sendError(.internal_server_error, @errorName(err), "cannot parse document");
    const count = doc.pageCount() catch 0;
    if (pi >= count) return x.sendError(.unprocessable_entity, "PageOutOfRange", "page index out of range");
    const p = pdf.pagecontent.analyze(gpa, doc, pi) catch |err| return switch (err) {
        error.TooComplex => x.sendError(.unprocessable_entity, "TooComplex", "the page is too complex to edit"),
        error.OutOfMemory => x.sendError(.service_unavailable, "OutOfMemory", "out of memory"),
        else => x.sendError(.unprocessable_entity, @errorName(err), "cannot read the page content"),
    };
    defer p.deinit();
    const o = try JsonOut.create(x.arena);
    const jw = &o.jw;
    try jw.beginObject();
    try jw.objectField("page");
    try jw.write(pi);
    try jw.objectField("version");
    try jw.write(sess.version);
    try jw.objectField("editable");
    try jw.write(!p.lossy);
    try jw.objectField("objects");
    try pdf.pagecontent.writeObjects(p, jw);
    try jw.endObject();
    try x.sendJson(.ok, o.bytes());
}

fn textError(x: *Exchange, err: anyerror) !void {
    return x.sendError(.unprocessable_entity, @errorName(err), "text extraction failed");
}

const render_fonts = assets.renderFonts();

/// Drawing work a page may take in the editor: about 2 seconds' worth
/// (large pages get more: see pdf.render.Options.max_work).
const render_work: u64 = 1 << 30;
/// Bytes of the renderer's warnings sent in the x-pdf-warnings header.
const max_warnings_header = 2048;

/// Stop a render (set `flag`) at `deadline`, or once the client has closed
/// its connection: nobody waits for the page any more.
pub fn watchRender(io: std.Io, conn: *server.Conn, flag: *std.atomic.Value(bool), deadline: std.Io.Clock.Timestamp) std.Io.Cancelable!void {
    while (true) {
        const left = deadline.durationFromNow(io).raw;
        if (left.nanoseconds <= 0 or conn.peerClosed()) break;
        try std.Io.sleep(io, .{ .nanoseconds = @min(left.nanoseconds, 100 * std.time.ns_per_ms) }, .awake);
    }
    flag.store(true, .monotonic);
}

/// The renderer's warnings as one header value: printable ASCII, joined by
/// "; ", at most max_warnings_header bytes.
fn warningsHeader(a: Allocator, warnings: []const []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (warnings, 0..) |w, i| {
        if (i > 0) try out.appendSlice(a, "; ");
        for (w) |c| try out.append(a, if (c >= 0x20 and c < 0x7f) c else '?');
        if (out.items.len > max_warnings_header) {
            out.shrinkRetainingCapacity(max_warnings_header - 3);
            try out.appendSlice(a, "...");
            break;
        }
    }
    return out.items;
}

test warningsHeader {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("a??b; c?", try warningsHeader(a, &.{ "a\r\nb", "c\xc3" }));
    const long: [3000]u8 = @splat('x');
    const h = try warningsHeader(a, &.{ "first", &long });
    try std.testing.expectEqual(@as(usize, max_warnings_header), h.len);
    try std.testing.expect(std.mem.endsWith(u8, h, "..."));
}

/// GET /api/docs/:id/render?page=N&dpi=D&annots=0&gray=1: one page as PNG.
fn renderPage(x: *Exchange, sess: *Session) !void {
    const gpa = x.gpa();
    const ps = x.queryParam("page") orelse "0";
    const pi = std.fmt.parseInt(usize, ps, 10) catch return x.sendError(.bad_request, "BadPage", "page must be a zero-based page index");
    var dpi: f64 = 72;
    if (x.queryParam("dpi")) |d| {
        dpi = std.fmt.parseFloat(f64, d) catch return x.sendError(.bad_request, "BadDpi", "dpi must be a number");
    } else if (x.queryParam("scale")) |s| {
        dpi = 72 * (std.fmt.parseFloat(f64, s) catch return x.sendError(.bad_request, "BadScale", "scale must be a number"));
    }
    if (!(dpi > 0) or dpi > 2400) return x.sendError(.bad_request, "BadDpi", "dpi must be between 0 and 2400");
    const annots_off = if (x.queryParam("annots")) |v| eql(v, "0") or eql(v, "false") or eql(v, "no") else false;

    // Render from a private copy so the session stays available and the
    // shared parsed document doesn't grow with decoded streams.
    var ver_buf: [16]u8 = undefined;
    sess.mutex.lockUncancelable(x.io());
    const bytes = x.arena.dupe(u8, sess.bytes) catch |err| {
        sess.mutex.unlock(x.io());
        return err;
    };
    const ver = std.fmt.bufPrint(&ver_buf, "{d}", .{sess.version}) catch "0";
    sess.mutex.unlock(x.io());

    const doc = sess.openDoc(gpa, bytes) catch |err| return x.sendError(.internal_server_error, @errorName(err), "cannot parse document");
    defer doc.deinit();
    // An XFA-only form: its pages laid out from the form, as pdftools
    // render draws them (the placeholder page when that fails).
    if (pdf.xfa.isXfaOnly(doc) catch false) {
        var src: images.Source = .{ .im = &sess.images, .io = x.io() };
        const iface = src.iface();
        const base = sess.images.openBase(x.io());
        defer if (base) |d| d.close(x.io());
        _ = pdf.xfapages.drawForm(doc, gpa, .{
            .now = std.Io.Timestamp.now(x.io(), .real).toMilliseconds(),
            .std_fonts = &render_fonts,
            .io = x.io(),
            .system_fonts = x.server.opts.system_fonts,
            .base_dir = base,
            .images = &iface,
        }) catch null;
    }
    const count = doc.pageCount() catch 0;
    if (pi >= count) return x.sendError(.unprocessable_entity, "PageOutOfRange", "page index out of range");
    // Stopped by a timer, or when the client goes away; the page is then
    // sent as drawn so far, with the renderer's warning.
    var cancel: std.atomic.Value(bool) = .init(false);
    const deadline: std.Io.Clock.Timestamp = .fromNow(x.io(), .{ .raw = x.server.opts.render_timeout, .clock = .awake });
    var watch = x.io().concurrent(watchRender, .{ x.io(), x.conn, &cancel, deadline }) catch null;
    defer if (watch) |*w| w.cancel(x.io()) catch {};
    if (x.server.opts.render_timeout.nanoseconds <= 0) cancel.store(true, .monotonic);
    var r = pdf.render.Renderer.init(gpa, doc, .{
        .scale = dpi / 72,
        .annotations = !annots_off,
        .std_fonts = &render_fonts,
        .max_pixels = 50_000_000,
        .max_work = render_work,
        .cancel = &cancel,
    });
    defer r.deinit();
    var bm = r.renderPage(pi) catch |err| switch (err) {
        error.PageTooLarge => return x.sendError(.unprocessable_entity, "PageTooLarge", "the page is too large to render at this resolution (limit 50 megapixels)"),
        error.OutOfMemory => return err,
        else => return x.sendError(.unprocessable_entity, @errorName(err), "the page could not be rendered"),
    };
    defer bm.deinit(gpa);
    // In the arena: the reply is written after this returns.
    const png = try pdf.render.encodePng(x.arena, &bm, .{ .dpi = dpi, .gray = x.queryFlag("gray") });
    var headers: [3]std.http.Header = .{
        .{ .name = "cache-control", .value = "no-store" },
        .{ .name = "x-pdf-version", .value = ver },
        undefined,
    };
    var n_headers: usize = 2;
    if (r.warnings.items.len > 0) {
        headers[2] = .{ .name = "x-pdf-warnings", .value = try warningsHeader(x.arena, r.warnings.items) };
        n_headers = 3;
    }
    try x.send(.ok, "image/png", png, headers[0..n_headers]);
}

/// Run the docClose scripts of an XFA form being closed; what they
/// reported. Nothing they change is kept.
fn closeForm(x: *Exchange, sess: *Session) ![]const []const u8 {
    sess.mutex.lockUncancelable(x.io());
    defer sess.mutex.unlock(x.io());
    const doc = sess.doc(x.gpa()) catch return &.{};
    if (!pdf.xfa.hasScripts(doc, x.arena)) return &.{};
    const now = std.Io.Timestamp.now(x.io(), .real).toSeconds();
    const res = pdf.xfa.formEvent(doc, x.gpa(), .doc_close, .{ .now = now * 1000 }) catch return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    for (res.notes) |n| try out.append(x.arena, try x.arena.dupe(u8, n.text));
    return out.items;
}

/// The XFA form data (with `xdp=1`, every packet as XDP), as a download.
fn exportXfa(x: *Exchange, sess: *Session) !void {
    const xdp = x.queryFlag("xdp");
    var bytes: []const u8 = undefined;
    var name: []const u8 = undefined;
    {
        sess.mutex.lockUncancelable(x.io());
        defer sess.mutex.unlock(x.io());
        const doc = sess.doc(x.gpa()) catch |err| return x.sendError(.internal_server_error, @errorName(err), "cannot parse document");
        const out = pdf.xfa.exportXml(doc, x.gpa(), xdp) catch |err| return switch (err) {
            error.NoXfa => x.sendError(.not_found, "NoXfa", "the document has no XFA form"),
            error.OutOfMemory => error.OutOfMemory,
            else => x.sendError(.unprocessable_entity, @errorName(err), pdf.xfa.describe(err)),
        };
        defer x.gpa().free(out);
        bytes = try x.arena.dupe(u8, out);
        const base = baseName(sess.name);
        const stem = if (std.mem.lastIndexOfScalar(u8, base, '.')) |i| base[0..i] else base;
        name = try std.mem.concat(x.arena, u8, &.{ stem, if (xdp) ".xdp" else ".xml" });
    }
    try x.send(.ok, "application/xml", bytes, &.{
        .{ .name = "cache-control", .value = "no-store" },
        .{ .name = "content-disposition", .value = try contentDisposition(x.arena, "attachment", name) },
    });
}

/// Keep an image the XFA form names by a relative path for this document
/// (the session's, not the PDF's bytes): `name` is the path as
/// `xfa.missing_images` lists it. Its pages are drawn with it (print,
/// render); the reply is the document info.
fn putImage(x: *Exchange, sess: *Session) !void {
    const gpa = x.gpa();
    const name = x.queryParam("name") orelse "";
    if (std.mem.trim(u8, name, " \t\r\n").len == 0) return x.sendError(.bad_request, "NoName", "give the image's path as the form's href writes it: ?name=");
    const path = (try pdf.xfapages.localImagePath(x.arena, name)) orelse
        return x.sendError(.bad_request, "BadName", "the name is not a relative path to a file: URLs and absolute paths are never read");
    // Refused while it is read when larger (a chunked body has no length).
    const body = x.readBodyMax(gpa, images.max_file_bytes) catch |err| return switch (err) {
        error.BodyTooLarge => x.sendError(.payload_too_large, "BodyTooLarge", "an image may have at most 16 MiB"),
        else => |e| e,
    };
    if (body.len == 0) {
        gpa.free(body);
        return x.sendError(.bad_request, "EmptyBody", "send the image file as the request body");
    }
    if (!images.isImage(body)) {
        gpa.free(body);
        return x.sendError(.unprocessable_entity, "NotAnImage", "not a PNG, JPEG, GIF, BMP or TIFF image");
    }
    const size = body.len;
    {
        sess.mutex.lockUncancelable(x.io());
        defer sess.mutex.unlock(x.io());
        if (!x.server.store.budget.fits(size)) {
            gpa.free(body);
            return x.sendError(.insufficient_storage, "DocumentMemoryFull", server.document_memory_full);
        }
        sess.images.put(gpa, x.io(), path, body) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.TooMany => x.sendError(.payload_too_large, "TooManyImages", "a document keeps at most 64 images"),
            error.TooLarge => x.sendError(.payload_too_large, "TooManyImages", "a document keeps at most 64 MiB of images"),
        };
        sess.countUploads(x.io());
    }
    server.logLine("image '{s}' for {s} ({d} bytes)", .{ server.logSafe(x.arena, path), sess.idSlice(), size });
    return sendInfo(x, sess, .ok, .{});
}

/// Keep a fragment file of the XFA template for this document (the
/// session's, not the PDF's bytes): `name` is the path as a usehref
/// writes it, as `xfa.missing_fragments` lists it. The reply is the
/// document info, read with the file.
fn putFragment(x: *Exchange, sess: *Session) !void {
    const gpa = x.gpa();
    const name = std.mem.trim(u8, x.queryParam("name") orelse "", " \t\r\n");
    if (name.len == 0) return x.sendError(.bad_request, "NoName", "give the fragment's path as the form's usehref writes it: ?name=");
    _ = pdf.xfaproto.resolvePath(x.arena, "", name) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Refused => x.sendError(.bad_request, "BadName", "the name is not a relative path to a file: URLs and absolute paths are never read"),
    };
    // Refused while it is read when larger (a chunked body has no length).
    const body = x.readBodyMax(gpa, session.max_fragment_bytes) catch |err| return switch (err) {
        error.BodyTooLarge => x.sendError(.payload_too_large, "BodyTooLarge", "a fragment file may have at most 8 MiB"),
        else => |e| e,
    };
    if (body.len == 0) {
        gpa.free(body);
        return x.sendError(.bad_request, "EmptyBody", "send the fragment file as the request body");
    }
    if (!try pdf.xfaproto.isFragment(x.arena, body)) {
        gpa.free(body);
        return x.sendError(.unprocessable_entity, "NotAFragment", "not an XFA template fragment: an XDP with a template, or a template (without entity declarations)");
    }
    const size = body.len;
    {
        sess.mutex.lockUncancelable(x.io());
        defer sess.mutex.unlock(x.io());
        if (!x.server.store.budget.fits(size)) {
            gpa.free(body);
            return x.sendError(.insufficient_storage, "DocumentMemoryFull", server.document_memory_full);
        }
        sess.fragments.put(gpa, name, body) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.TooMany => x.sendError(.payload_too_large, "TooManyFragments", "a document keeps at most 64 fragment files"),
            error.TooLarge => x.sendError(.payload_too_large, "TooManyFragments", "a document keeps at most 32 MiB of fragment files"),
        };
        sess.countUploads(x.io());
    }
    server.logLine("fragment '{s}' for {s} ({d} bytes)", .{ server.logSafe(x.arena, name), sess.idSlice(), size });
    return sendInfo(x, sess, .ok, .{});
}

fn getAttachment(x: *Exchange, sess: *Session, index: usize) !void {
    var data: []const u8 = undefined;
    var name: []const u8 = undefined;
    {
        sess.mutex.lockUncancelable(x.io());
        defer sess.mutex.unlock(x.io());
        const doc = sess.doc(x.gpa()) catch |err| return x.sendError(.internal_server_error, @errorName(err), "cannot parse document");
        const atts = pdf.attach.list(doc, x.arena) catch |err| {
            return x.sendError(.unprocessable_entity, @errorName(err), "cannot list attachments");
        };
        if (index >= atts.len) return x.sendError(.not_found, "NoSuchAttachment", "attachment index out of range");
        data = try x.arena.dupe(u8, atts[index].data);
        name = try x.arena.dupe(u8, atts[index].name);
    }
    try x.send(.ok, "application/octet-stream", data, &.{
        .{ .name = "cache-control", .value = "no-store" },
        .{ .name = "content-disposition", .value = try contentDisposition(x.arena, "attachment", baseName(name)) },
    });
}

fn putBlob(x: *Exchange) !void {
    const gpa = x.gpa();
    const name = x.queryParam("name") orelse "upload";
    const body = try x.readBody(gpa);
    const size = body.len;
    if (size == 0) {
        gpa.free(body);
        return x.sendError(.bad_request, "EmptyBody", "send the file as the request body");
    }
    const id = try x.server.store.putBlob(baseName(name), body);
    const o = try JsonOut.create(x.arena);
    try o.jw.write(.{ .id = @as([]const u8, &id), .size = size, .name = baseName(name) });
    try x.sendJson(.created, o.bytes());
}

// Edit operations

/// One edit operation; `op_docs` lists the fields each op uses.
const OpReq = struct {
    op: []const u8,
    pages: ?[]const u32 = null,
    order: ?[]const u32 = null,
    angle: ?i64 = null,
    to: ?u32 = null,
    at: ?u32 = null,
    blob: ?[]const u8 = null,
    data: ?[]const u8 = null,
    doc: ?[]const u8 = null,
    source_pages: ?[]const u32 = null,
    info: ?std.json.Value = null,
    values: ?std.json.Value = null,
    annot: ?annots.Spec = null,
    page: ?u32 = null,
    index: ?u32 = null,
    rect: ?[4]f64 = null,
    under: bool = false,
    keep_aspect: bool = true,
    mode: ?[]const u8 = null,
    multi: bool = false,
    name: ?[]const u8 = null,
    description: ?[]const u8 = null,
    /// [w, h] for insert_blank, a number (points) for content_set_text.
    size: ?std.json.Value = null,
    need_appearances: bool = false,
    flatten: bool = false,
    /// fill, xfa_import: run the form's scripts (XFA, else AcroForm
    /// JavaScript).
    scripts: bool = true,
    annotations: bool = false,
    to_page: ?u32 = null,
    field: ?FieldReq = null,
    set: ?std.json.Value = null,
    ids: ?[]const []const u8 = null,
    id: ?[]const u8 = null,
    matrix: ?[6]f64 = null,
    text: ?[]const u8 = null,
    color: ?[3]f64 = null,
    event: ?[]const u8 = null,
};

const FieldReq = struct {
    type: []const u8 = "text",
    page: ?u32 = null,
    rect: ?[4]f64 = null,
    group: ?[]const u8 = null,
    name: ?[]const u8 = null,
    tooltip: ?[]const u8 = null,
    required: ?bool = null,
    read_only: ?bool = null,
    multiline: ?bool = null,
    password: ?bool = null,
    comb: ?bool = null,
    max_len: ?u32 = null,
    multi_select: ?bool = null,
    editable: ?bool = null,
    options: ?std.json.Value = null,
    value: ?std.json.Value = null,
    default_value: ?[]const u8 = null,
    export_value: ?[]const u8 = null,
    font_size: ?f64 = null,
    alignment: ?[]const u8 = null,
    color: ?[3]f64 = null,
    /// [] = none.
    border_color: ?[]const f64 = null,
    background_color: ?[]const f64 = null,
    border_width: ?f64 = null,
};

const OpError = error{BadRequest};

/// State shared by the ops of one request. Everything that edited documents
/// may still reference (input bytes, source documents) lives until after the
/// result has been serialized.
const ApplyCtx = struct {
    x: *Exchange,
    doc: *pdf.Document,
    /// The edited session (locked).
    sess: *Session,
    /// Bytes of the other documents named by `doc` fields, copied before
    /// `sess` was locked.
    docs: std.StringHashMapUnmanaged([]const u8) = .empty,
    sources: std.ArrayList(*pdf.Document) = .empty,
    notes: std.ArrayList([]const u8) = .empty,
    select: ?annots.Location = null,
    requests: std.ArrayList(pdf.xfa.Request) = .empty,
    cancelled: bool = false,
    /// Ops that left the document as it was (xfa_open when the scripts
    /// changed nothing): when all did, no revision is made.
    unchanged: usize = 0,
    /// Reason for BadRequest.
    message: []const u8 = "",
    /// The form scripts' dialogs: a user answers them (the editor), and
    /// the answers so far.
    interactive: bool = false,
    answers: []const pdf.acrojs.Answer = &.{},
    answers_used: usize = 0,
    script: ScriptOut = .{},

    fn fail(c: *ApplyCtx, comptime fmt: []const u8, args: anytype) error{BadRequest} {
        c.message = std.fmt.allocPrint(c.x.arena, fmt, args) catch "invalid request";
        return error.BadRequest;
    }

    fn note(c: *ApplyCtx, comptime fmt: []const u8, args: anytype) void {
        const s = std.fmt.allocPrint(c.x.arena, fmt, args) catch return;
        c.notes.append(c.x.arena, s) catch {};
    }

    fn now(c: *ApplyCtx) i64 {
        return std.Io.Timestamp.now(c.x.io(), .real).toSeconds();
    }

    fn nonce(c: *ApplyCtx) u64 {
        var n: u64 = undefined;
        c.x.io().random(std.mem.asBytes(&n));
        return n;
    }

    fn deinit(c: *ApplyCtx) void {
        for (c.sources.items) |d| d.deinit();
    }

    /// Input bytes from `blob`, `data` (base64 or data: URL) or `doc` (another session).
    fn input(c: *ApplyCtx, op: OpReq, what: []const u8) ![]const u8 {
        const x = c.x;
        if (op.blob) |id| {
            return (try x.server.store.blobCopy(x.arena, id)) orelse c.fail("unknown or expired upload '{s}' for {s}", .{ id, what });
        }
        if (op.data) |d| {
            const b64 = if (std.mem.indexOf(u8, d, "base64,")) |i| d[i + 7 ..] else d;
            const dec = std.base64.standard.Decoder;
            const n = dec.calcSizeForSlice(b64) catch return c.fail("{s}: invalid base64 data", .{what});
            const out = try x.arena.alloc(u8, n);
            dec.decode(out, b64) catch return c.fail("{s}: invalid base64 data", .{what});
            return out;
        }
        if (op.doc) |id| {
            if (eql(id, &c.sess.id)) return try x.arena.dupe(u8, c.sess.bytes);
            return c.docs.get(id) orelse c.fail("unknown document '{s}'", .{id});
        }
        return c.fail("{s}: missing 'blob', 'data' or 'doc'", .{what});
    }

    fn sourceDoc(c: *ApplyCtx, op: OpReq) !*pdf.Document {
        const bytes = try c.input(op, op.op);
        const d = pdf.Document.open(c.x.gpa(), bytes, .{ .borrow = true }) catch |err|
            return c.fail("{s}: the source is not a usable PDF ({s})", .{ op.op, @errorName(err) });
        c.sources.append(c.x.arena, d) catch |err| {
            d.deinit();
            return err;
        };
        return d;
    }
};

/// Reference for every op, served at /api/ops for the docs page.
pub const OpDoc = struct { name: []const u8, label: []const u8, fields: []const u8 };

pub const op_docs = [_]OpDoc{
    .{ .name = "rotate", .label = "Rotate pages", .fields = "pages?, angle (90, 180, 270 or -90; default 90)" },
    .{ .name = "delete", .label = "Delete pages", .fields = "pages" },
    .{ .name = "reorder", .label = "Reorder pages", .fields = "order (the new page order; pages may be left out or repeated)" },
    .{ .name = "move", .label = "Move pages", .fields = "pages, to (insert before original page `to`; the page count appends)" },
    .{ .name = "duplicate", .label = "Duplicate pages", .fields = "pages (each copy goes right after its original)" },
    .{ .name = "insert", .label = "Insert pages", .fields = "blob | doc | data, source_pages?, at? (default: end)" },
    .{ .name = "merge", .label = "Append document", .fields = "blob | doc | data" },
    .{ .name = "insert_blank", .label = "Insert blank page", .fields = "at?, size? [w, h] (default: the size of the neighbouring page)" },
    .{ .name = "set_info", .label = "Edit properties", .fields = "info: {Key: \"value\" | null}" },
    .{ .name = "fill", .label = "Fill form", .fields = "values: {name: value} | [{name, value}] (a list of values selects several items of a list), need_appearances?, flatten?, scripts?; " ++
        "the form's scripts run: the AcroForm fields' keystroke, validate, calculate and format scripts, or an XFA form's fields' enter, change and exit events, then calculations, validations, preSave and postSave" },
    .{ .name = "xfa_click", .label = "Click form button", .fields = "name (an XFA field's SOM path, as info.xfa lists it): runs its click event and then the form's calculations, validations, preSave and postSave; a submit, execute or signData button runs preSubmit and postSubmit (preExecute, postExecute; preSign, postSign) and notes that it sent nothing" },
    .{ .name = "xfa_open", .label = "Form opened", .fields = "(none): runs the XFA form's scripts that run when a viewer opens it (initialize, calculate, ready, docReady), once a session; the changes they make are one revision, and none is made when they change nothing" },
    .{ .name = "xfa_event", .label = "Form event", .fields = "event: prePrint, postPrint, preSign or postSign: runs the XFA form's scripts for it, as a viewer does around printing and signing (docClose runs when the document is closed)" },
    .{ .name = "xfa_import", .label = "Import form data", .fields = "blob | data | doc: XML form data (a datasets packet, an XDP file or a data record), as pdftools xfa import; scripts? (default true)" },
    .{ .name = "flatten", .label = "Flatten form", .fields = "annotations? (also draw annotations, images and signatures into the page content)" },
    .{ .name = "add_field", .label = "Add form field", .fields = "field: {type (text, checkbox, radio, combo, list, signature), page, rect, name?, group? (radio group to join), " ++
        "tooltip?, required?, read_only?, multiline?, password?, comb?, max_len?, multi_select?, editable?, options? ([\"a\", ...] or [{value, label}]), " ++
        "value?, default_value?, export_value?, font_size? (0 = auto), alignment? (left, center, right), color?, border_color?, background_color? ([] = none), border_width?}" },
    .{ .name = "update_field", .label = "Edit form field", .fields = "name, set: {the add_field properties except type, page, rect and group}; page + index select the radio button whose export_value changes" },
    .{ .name = "add_annot", .label = "Add annotation", .fields = "annot: {page, type (text, freetext, square, circle, line, highlight, underline, strikeout, squiggly, ink), " ++
        "rect?, color?, fill?, opacity?, width?, contents?, author?, font_size?, quads?, paths?, line?}" },
    .{ .name = "update_annot", .label = "Edit annotation", .fields = "page, index, rect?, to_page?, set?: {color, fill, width, opacity, contents, font_size}" },
    .{ .name = "move_annot", .label = "Move or resize", .fields = "page, index, rect, to_page? (annotations and form widgets)" },
    .{ .name = "delete_annot", .label = "Delete annotation", .fields = "page, index (a widget takes its field along when it is the field's last one)" },
    .{ .name = "flatten_annots", .label = "Flatten annotations", .fields = "pages? or page + index (one annotation); widgets are left alone" },
    .{ .name = "image", .label = "Place image", .fields = "blob | data, page, rect, keep_aspect? (default true), description?, flatten? (draw into the page content), under? (behind the content)" },
    .{ .name = "stamp", .label = "Stamp", .fields = "blob | doc | data, mode (stamp | background), multi?, pages?" },
    .{ .name = "background", .label = "Add background", .fields = "as stamp, with mode background" },
    .{ .name = "attach", .label = "Attach file", .fields = "blob | data, name, description?, page?" },
    .{ .name = "content_delete", .label = "Delete page content", .fields = "page, ids (object and line ids from GET content, e.g. [\"o3\", \"l7\"]; text after a deleted line keeps its place)" },
    .{ .name = "content_transform", .label = "Move page content", .fields = "page, ids, matrix [a, b, c, d, e, f] in page space (x' = a x + c y + e, y' = b x + d y + f; [1, 0, 0, 1, dx, dy] moves)" },
    .{ .name = "content_set_text", .label = "Edit text", .fields = "page, id (a text line), text, size? (points), color? [r, g, b]; the line keeps its font when that has every character, else uses the closest standard font" },
};

fn opLabel(op: []const u8) []const u8 {
    for (op_docs) |d| if (eql(d.name, op)) return d.label;
    return op;
}

/// Largest POST ops request. Files (images, PDFs, form data) to use in
/// ops go through /api/blobs.
pub const max_ops_body = 16 * 1024 * 1024;
/// Largest POST events request (its texts have at most max_event_text).
pub const max_event_body = 8 * 1024 * 1024;
/// Most ops one request may carry (the editor sends one or two).
pub const max_ops = 1000;
/// Most values (objects, arrays, strings, numbers...) a JSON edit or event
/// may have: the tree it is parsed into takes up to `json_value_bytes` a
/// value (measured: 85 for numbers in an array, 140 for small objects),
/// which is counted with the request bodies in memory (server.body_budget).
pub const max_json_values = 500_000;
const json_value_bytes = 160;

/// The JSON object of a POST ops or events request (at most `max` bytes),
/// or null when it was refused. The values are counted before they are
/// parsed into a tree.
fn readJson(x: *Exchange, max: usize) !?std.json.Value {
    const arena = x.arena;
    const body = try x.readBodyMax(arena, max);
    const not_json = "request body must be a JSON object";
    const n = countJsonValues(arena, body, max_json_values) catch {
        try x.sendError(.bad_request, "InvalidJson", not_json);
        return null;
    };
    if (n > max_json_values) {
        try x.sendError(.payload_too_large, "TooManyValues", try std.fmt.allocPrint(arena, "the request has more than {d} JSON values", .{max_json_values}));
        return null;
    }
    try x.reserve(n * json_value_bytes);
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{}) catch null;
    if (root == null or root.? != .object) {
        try x.sendError(.bad_request, "InvalidJson", not_json);
        return null;
    }
    return root.?;
}

/// The values of the JSON text `body` (the keys of objects included), up
/// to just past `limit`; an error when it is not JSON.
fn countJsonValues(a: Allocator, body: []const u8, limit: usize) !usize {
    var scanner = std.json.Scanner.initCompleteInput(a, body);
    defer scanner.deinit();
    var n: usize = 0;
    while (n <= limit) switch (try scanner.next()) {
        .object_begin, .array_begin, .number, .string, .true, .false, .null => n += 1,
        .end_of_document => break,
        else => {},
    };
    return n;
}

fn applyOps(x: *Exchange, sess: *Session) !void {
    const arena = x.arena;
    const gpa = x.gpa();
    const root = (try readJson(x, max_ops_body)) orelse return;

    var ops: std.ArrayList(OpReq) = .empty;
    const popts: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    if (root.object.get("ops")) |list| {
        if (list != .array) return x.sendError(.bad_request, "InvalidJson", "'ops' must be an array");
        if (list.array.items.len > max_ops) {
            const msg = try std.fmt.allocPrint(arena, "at most {d} operations a request", .{max_ops});
            return x.sendError(.payload_too_large, "TooManyOps", msg);
        }
        try ops.ensureTotalCapacityPrecise(arena, list.array.items.len);
        for (list.array.items, 0..) |item, i| {
            const op = std.json.parseFromValueLeaky(OpReq, arena, item, popts) catch |err| {
                const msg = try std.fmt.allocPrint(arena, "ops[{d}]: invalid operation ({s})", .{ i, @errorName(err) });
                return x.sendError(.unprocessable_entity, "InvalidOp", msg);
            };
            try ops.append(arena, op);
        }
    } else {
        const op = std.json.parseFromValueLeaky(OpReq, arena, root, popts) catch |err| {
            const msg = try std.fmt.allocPrint(arena, "invalid operation ({s})", .{@errorName(err)});
            return x.sendError(.unprocessable_entity, "InvalidOp", msg);
        };
        try ops.append(arena, op);
    }
    if (ops.items.len == 0) return x.sendError(.bad_request, "NoOps", "no operations given");
    const expected: ?i64 = if (root.object.get("version")) |v| (if (v == .integer) v.integer else null) else null;
    const answers = (try parseAnswers(arena, root.object.get("answers"))) orelse
        return x.sendError(.bad_request, "InvalidJson", "'answers' must be an array of at most 64 numbers, strings or nulls");
    const interactive = if (root.object.get("interactive")) |v| (v == .bool and v.bool) else false;

    // Copy the other documents that ops read from before locking this one:
    // holding two document locks at once could deadlock.
    var docs: std.StringHashMapUnmanaged([]const u8) = .empty;
    for (ops.items) |op| if (op.doc) |id| {
        if (eql(id, &sess.id) or docs.contains(id)) continue;
        const store = &x.server.store;
        const other = store.acquire(id) orelse continue; // `ApplyCtx.input` reports it
        defer store.release(other);
        other.mutex.lockUncancelable(x.io());
        defer other.mutex.unlock(x.io());
        try docs.put(arena, id, try arena.dupe(u8, other.bytes));
    };

    {
        sess.mutex.lockUncancelable(x.io());
        defer sess.mutex.unlock(x.io());
        if (expected) |ev| if (ev != sess.version) {
            const msg = try std.fmt.allocPrint(arena, "the document changed (version {d}, expected {d}); reload and retry", .{ sess.version, ev });
            return x.sendError(.conflict, "VersionConflict", msg);
        };

        const doc = sess.openDoc(gpa, sess.bytes) catch |err|
            return x.sendError(.internal_server_error, @errorName(err), "cannot parse the current document");
        defer doc.deinit();
        // Edits of a signed document are appended as an incremental update,
        // so that its signatures stay valid for what they signed.
        const signed = pdf.signature.anySigned(doc) catch false;
        var c: ApplyCtx = .{ .x = x, .doc = doc, .sess = sess, .docs = docs, .interactive = interactive, .answers = answers };
        defer c.deinit();
        // The scripts' state the undo step keeps, and that a request which
        // keeps nothing goes back to.
        sess.beginScripts();
        defer sess.endScripts();
        defer scriptsDone(x, sess);

        for (ops.items, 0..) |op, i| {
            applyOne(&c, op) catch |err| {
                const lost = rollbackScripts(sess, arena);
                if (err == error.NeedsAnswer) {
                    // Nothing is kept: the editor asks, then sends the ops again.
                    try c.notes.appendSlice(arena, lost);
                    const o = try JsonOut.create(arena);
                    try writeInfo(x, &o.jw, sess, .{ .notes = c.notes.items, .script = &c.script });
                    return x.sendJson(.ok, o.bytes());
                }
                const where = if (ops.items.len > 1) try std.fmt.allocPrint(arena, "ops[{d}] ({s}): ", .{ i, op.op }) else try std.fmt.allocPrint(arena, "{s}: ", .{op.op});
                const status: Status, const msg: []const u8 = switch (err) {
                    error.BadRequest => .{ .unprocessable_entity, c.message },
                    error.UnsupportedEncryption => .{ .unprocessable_entity, "unsupported encryption method" },
                    error.OutOfMemory => .{ .service_unavailable, "out of memory" },
                    error.PageOutOfRange => .{ .unprocessable_entity, "page index out of range" },
                    error.AnnotationNotFound => .{ .not_found, "annotation not found (the document may have changed)" },
                    error.UnsupportedAnnotationType => .{ .unprocessable_entity, "unsupported annotation type" },
                    error.InvalidAnnotation => .{ .unprocessable_entity, "invalid annotation geometry, or nothing to flatten" },
                    error.InvalidFieldName => .{ .unprocessable_entity, "field names must be non-empty and may not contain a period" },
                    error.DuplicateFieldName => .{ .conflict, "a field with this name already exists" },
                    error.FieldNotFound => .{ .not_found, "no such form field" },
                    error.NotAWidget => .{ .unprocessable_entity, "not a form field widget of this field" },
                    error.NotARadioGroup => .{ .unprocessable_entity, "buttons can only be added to a radio group with separate widgets" },
                    error.InvalidRect => .{ .unprocessable_entity, "the rectangle is invalid or too small" },
                    error.InvalidExportValue => .{ .unprocessable_entity, "export values must be non-empty, unique in the group and not \"Off\"" },
                    error.UnsupportedImageFormat => .{ .unprocessable_entity, "only PNG and JPEG images can be placed" },
                    error.InvalidImage, error.ImageTooLarge => .{ .unprocessable_entity, "the image cannot be decoded" },
                    else => .{ .unprocessable_entity, @errorName(err) },
                };
                const full = try std.mem.concat(arena, u8, &.{ where, try withNotes(arena, msg, lost) });
                return x.sendError(status, if (err == error.BadRequest) "InvalidOp" else @errorName(err), full);
            };
        }

        if (c.unchanged == ops.items.len) {
            // Nothing changed: no revision.
            const o = try JsonOut.create(arena);
            try writeInfo(x, &o.jw, sess, .{ .notes = c.notes.items, .script = &c.script, .requests = c.requests.items });
            return x.sendJson(.ok, o.bytes());
        }
        var warnings: std.ArrayList([]const u8) = .empty;
        const out = saveEdited(doc, gpa, signed, &c.notes, &warnings, arena) catch |err| {
            const lost = rollbackScripts(sess, arena);
            return x.sendError(.internal_server_error, @errorName(err), try withNotes(arena, "cannot serialize the edited document", lost));
        };
        const rewrote = warnings.items.len > 0;
        if (signed and !rewrote) permissionWarnings(gpa, arena, sess.bytes, out, &warnings) catch |err| switch (err) {
            error.OutOfMemory => {
                gpa.free(out);
                _ = rollbackScripts(sess, arena);
                return error.OutOfMemory;
            },
            else => {},
        };
        const label = if (ops.items.len == 1) opLabel(ops.items[0].op) else blk: {
            const first = opLabel(ops.items[0].op);
            var same = true;
            for (ops.items) |op| same = same and eql(op.op, ops.items[0].op);
            break :blk if (same) first else "Multiple edits";
        };
        sess.commitEdit(gpa, out, label, rewrote) catch |err| {
            gpa.free(out);
            // Out of memory, or past the documents' budget: the reply is an
            // error either way.
            _ = rollbackScripts(sess, arena);
            return err;
        };
        // Written while the ApplyCtx (and the scripts' output) lives.
        const o = try JsonOut.create(arena);
        try writeInfo(x, &o.jw, sess, .{ .notes = c.notes.items, .warnings = warnings.items, .select = c.select, .script = &c.script, .requests = c.requests.items, .cancelled = c.cancelled });
        return x.sendJson(.ok, o.bytes());
    }
}

/// A warning for each signature that the edit from `before` to `after`
/// invalidates: a change its certification (DocMDP) or field lock
/// (FieldMDP) does not permit. The edit is made all the same.
fn permissionWarnings(gpa: Allocator, a: Allocator, before: []const u8, after: []const u8, warnings: *std.ArrayList([]const u8)) !void {
    const new_doc = try pdf.Document.open(gpa, after, .{ .borrow = true });
    defer new_doc.deinit();
    const old_doc = try pdf.Document.open(gpa, before, .{ .borrow = true });
    defer old_doc.deinit();
    // Signed fields the edit took out of the form (flattening it, say).
    var gone: std.ArrayList([]const u8) = .empty;
    const kept = try pdf.signature.collectFields(new_doc, a);
    for (try pdf.signature.collectFields(old_doc, a)) |f| {
        if (!f.dict.contains("V")) continue;
        const still = for (kept) |k| {
            if (eql(k.name, f.name) and k.dict.contains("V")) break true;
        } else false;
        if (!still) try gone.append(a, f.name);
    }
    if (gone.items.len > 0) try warnings.append(a, try std.fmt.allocPrint(a, "This edit removed the signed field(s) {s} from the form, so viewers no longer show those signatures. Undo restores them.", .{try std.mem.join(a, ", ", gone.items)}));
    const now = try pdf.signature.violations(new_doc, a, after);
    if (now.len == 0) return;
    const earlier = try pdf.signature.violations(old_doc, a, before);
    for (now) |v| {
        const prev: ?pdf.signature.Violation = for (earlier) |e| {
            if (eql(e.field, v.field)) break e;
        } else null;
        var fresh: std.ArrayList([]const u8) = .empty;
        for (v.not_permitted) |item| if (prev == null or !containsStr(prev.?.not_permitted, item)) try fresh.append(a, item);
        var locked: std.ArrayList([]const u8) = .empty;
        for (v.locked_fields) |item| if (prev == null or !containsStr(prev.?.locked_fields, item)) try locked.append(a, item);
        if (fresh.items.len == 0 and locked.items.len == 0) continue;
        const what = if (v.certification) |p|
            try std.fmt.allocPrint(a, "the certification '{s}' allows only {s}", .{ v.field, pdf.mdp.Level.permittedBy(p).text() })
        else
            try std.fmt.allocPrint(a, "the signature '{s}' does not permit it", .{v.field});
        const items = try std.mem.join(a, "; ", if (fresh.items.len > 0) fresh.items else locked.items);
        const changed = if (fresh.items.len > 0) items else try std.fmt.allocPrint(a, "it locks {s}", .{items});
        try warnings.append(a, try std.fmt.allocPrint(a, "This edit invalidates a signature: {s} ({s}). The edit was made; undo restores the signature.", .{ what, changed }));
    }
}

fn containsStr(list: []const []const u8, s: []const u8) bool {
    for (list) |item| if (eql(item, s)) return true;
    return false;
}

/// The edited document's bytes (owned by `gpa`): an incremental update
/// after the file's own bytes when it is `signed`, else a rewrite. A signed
/// file whose cross-reference data is damaged can only be rewritten, which
/// breaks its signatures: that adds a warning.
fn saveEdited(doc: *pdf.Document, gpa: Allocator, signed: bool, notes: *std.ArrayList([]const u8), warnings: *std.ArrayList([]const u8), a: Allocator) ![]u8 {
    if (signed) {
        if (pdf.writer.saveIncremental(doc, gpa)) |out| {
            try notes.append(a, "added as an incremental update: the signatures stay valid for what they signed");
            return out;
        } else |err| switch (err) {
            error.DamagedDocument => try warnings.append(a, "the document's cross-reference data is damaged, so the edit rewrote the file: " ++
                "its signatures no longer verify (undo restores them)"),
            else => |e| return e,
        }
    }
    return pdf.writer.saveToBytes(doc, gpa, .{});
}
/// An event of the editor for the form's AcroForm scripts:
///   {"event": Open | Keystroke | Focus | Blur | MouseEnter | MouseExit |
///             MouseDown | MouseUp | PageOpen | PageClose | WillSave |
///             DidSave | WillClose | WillPrint | DidPrint | Timer,
///    "field": name, "page": n, "index": n (the widget's annotation; the
///    page alone for PageOpen and PageClose), "value", "change",
///    "selStart", "selEnd" (a keystroke: the text before it, what is typed,
///    the part replaced, in UTF-16 code units), "changeEx" (an item picked
///    from a combo box's or list box's list: its export value, and
///    "change" its text), "timer": id,
///    "answers": [...] (see parseAnswers), "version"?}
/// The reply: {"event": {rc, value?, selStart, selEnd}, "script": {dialogs,
/// ask?, timers, cleared, focus?, page?}, "notes", "version", "changed",
/// and "info" (the document info) when the scripts changed the document,
/// which is then a new version. With `script.ask` nothing was kept: send
/// the event again with the answer added.
fn formEvent(x: *Exchange, sess: *Session) !void {
    const arena = x.arena;
    const gpa = x.gpa();
    const root = (try readJson(x, max_event_body)) orelse return;
    const req = std.json.parseFromValueLeaky(EventReq, arena, root, .{ .ignore_unknown_fields = true }) catch |err| {
        const msg = try std.fmt.allocPrint(arena, "invalid event ({s})", .{@errorName(err)});
        return x.sendError(.bad_request, "InvalidEvent", msg);
    };
    const kind = pdf.acrojs.eventKind(req.event) orelse
        return x.sendError(.bad_request, "InvalidEvent", "unknown event (Open, Keystroke, Focus, Blur, MouseEnter, MouseExit, MouseDown, MouseUp, PageOpen, PageClose, WillSave, DidSave, WillClose, WillPrint, DidPrint, Timer)");
    const answers = (try parseAnswers(arena, root.object.get("answers"))) orelse
        return x.sendError(.bad_request, "InvalidJson", "'answers' must be an array of at most 64 numbers, strings or nulls");
    // Texts, or for a list box that takes several items, arrays of them.
    var budget: usize = max_event_text + 1;
    const value = eventTexts(arena, req.value, &budget) catch
        return x.sendError(.bad_request, "InvalidEvent", "'value' must be a string or an array of strings");
    const change = eventTexts(arena, req.change, &budget) catch
        return x.sendError(.bad_request, "InvalidEvent", "'change' must be a string or an array of strings");
    const change_ex: ?EventTexts = if (req.changeEx) |c| eventTexts(arena, c, &budget) catch
        return x.sendError(.bad_request, "InvalidEvent", "'changeEx' must be a string or an array of strings") else null;
    if (budget == 0) return x.sendError(.bad_request, "InvalidEvent", "the value or change is too long");

    sess.mutex.lockUncancelable(x.io());
    defer sess.mutex.unlock(x.io());
    if (req.version) |v| if (v != sess.version) {
        const msg = try std.fmt.allocPrint(arena, "the document changed (version {d}, expected {d}); reload and retry", .{ sess.version, v });
        return x.sendError(.conflict, "VersionConflict", msg);
    };
    // The bytes a change replaces, freed after the document that borrows them.
    var replaced: ?[]u8 = null;
    defer if (replaced) |b| gpa.free(b);
    const doc = sess.openDoc(gpa, sess.bytes) catch |err|
        return x.sendError(.internal_server_error, @errorName(err), "cannot parse the current document");
    defer doc.deinit();
    const scripts = try sess.formScripts(gpa);
    sess.beginScripts();
    defer sess.endScripts();
    defer scriptsDone(x, sess);
    var ev: pdf.forms.FormEvent = .{
        .kind = kind,
        .field = req.field,
        .page = req.page orelse 0,
        .value = value.one(),
        .change = change.one(),
        .sel_start = req.selStart,
        .sel_end = req.selEnd,
        .change_ex = if (change_ex) |c| c.one() else null,
        .timer = req.timer,
    };
    if (value == .many or change == .many or (change_ex != null and change_ex.? == .many)) ev.picks = .{
        .before = try value.list(arena),
        .change = try change.list(arena),
        .change_ex = try (change_ex orelse change).list(arena),
    };
    if (req.page != null and req.index != null) ev.annot = .{ .page = req.page.?, .index = req.index.? };
    const res = pdf.forms.runEvent(doc, gpa, scripts, ev, .{
        .now = std.Io.Timestamp.now(x.io(), .real).toSeconds() * 1000,
        .interactive = true,
        .answers = answers,
    }) catch |err| return switch (err) {
        error.FieldNotFound => x.sendError(.not_found, "FieldNotFound", "no such form field (the document may have changed)"),
        error.OutOfMemory => x.sendError(.service_unavailable, "OutOfMemory", "out of memory"),
        else => x.sendError(.unprocessable_entity, @errorName(err), "the form's scripts could not run"),
    };
    var out: ScriptOut = .{};
    try out.add(arena, res);
    // The Open event of a session whose document's scripts ran already:
    // the timers they set, for a client that lost them.
    if (kind == .open and res.timers.len == 0) try out.timers.appendSlice(arena, try scripts.activeTimers(arena));

    var changed = false;
    var warnings: std.ArrayList([]const u8) = .empty;
    if (res.ask == null and res.mutated) {
        // As with ops: a signed document gets an incremental update, so
        // that its signatures stay valid for what they signed. The note
        // saying so is left out: events come often.
        const signed = pdf.signature.anySigned(doc) catch false;
        var save_notes: std.ArrayList([]const u8) = .empty;
        const bytes = saveEdited(doc, gpa, signed, &save_notes, &warnings, arena) catch |err| {
            const lost = rollbackScripts(sess, arena);
            return x.sendError(.internal_server_error, @errorName(err), try withNotes(arena, "cannot serialize the edited document", lost));
        };
        const rewrote = warnings.items.len > 0;
        if (signed and !rewrote) permissionWarnings(gpa, arena, sess.bytes, bytes, &warnings) catch |err| switch (err) {
            error.OutOfMemory => {
                gpa.free(bytes);
                _ = rollbackScripts(sess, arena);
                return error.OutOfMemory;
            },
            else => {},
        };
        replaced = sess.commitScripted(gpa, bytes, "Form scripts") catch |err| {
            gpa.free(bytes);
            // Out of memory, or past the documents' budget: the reply is an
            // error either way.
            _ = rollbackScripts(sess, arena);
            return err;
        };
        if (rewrote) sess.rewritten = true;
        changed = true;
    }
    var notes: std.ArrayList([]const u8) = .empty;
    for (res.notes) |n| try notes.append(arena, n.text);

    const o = try JsonOut.create(arena);
    const jw = &o.jw;
    try jw.beginObject();
    try jw.objectField("event");
    try jw.beginObject();
    try jw.objectField("rc");
    try jw.write(res.rc);
    if (res.value) |v| {
        try jw.objectField("value");
        try jw.write(v);
    }
    try jw.objectField("selStart");
    try jw.write(res.sel_start);
    try jw.objectField("selEnd");
    try jw.write(res.sel_end);
    try jw.endObject();
    try jw.objectField("script");
    try out.write(jw);
    try jw.objectField("notes");
    try jw.write(notes.items);
    try jw.objectField("version");
    try jw.write(sess.version);
    try jw.objectField("changed");
    try jw.write(changed);
    if (changed) {
        try jw.objectField("info");
        try writeInfo(x, jw, sess, .{ .notes = notes.items, .warnings = warnings.items });
    } else if (kind == .open) {
        // What the fields show, found out by their format scripts.
        if (pdf.forms.listFields(doc, arena)) |fields| try writeDisplay(jw, fields, scripts) else |_| {}
    }
    try jw.endObject();
    return x.sendJson(.ok, o.bytes());
}

/// Longest value or change an event may carry.
const max_event_text = 1 << 20;

const EventReq = struct {
    event: []const u8,
    field: ?[]const u8 = null,
    page: ?usize = null,
    index: ?usize = null,
    value: std.json.Value = .{ .string = "" },
    change: std.json.Value = .{ .string = "" },
    selStart: usize = 0,
    selEnd: usize = 0,
    changeEx: ?std.json.Value = null,
    timer: u32 = 0,
    version: ?i64 = null,
};

/// A text of an event, or the texts of a list box's items (several
/// selected).
const EventTexts = union(enum) {
    text: []const u8,
    many: []const []const u8,

    fn one(t: EventTexts) []const u8 {
        return switch (t) {
            .text => |s| s,
            .many => |l| if (l.len > 0) l[0] else "",
        };
    }

    fn list(t: EventTexts, a: Allocator) ![]const []const u8 {
        return switch (t) {
            .text => |s| if (s.len > 0) try a.dupe([]const u8, &.{s}) else &.{},
            .many => |l| l,
        };
    }
};

/// `v` as EventTexts; their length comes off `budget` (0 when too long).
fn eventTexts(a: Allocator, v: std.json.Value, budget: *usize) !EventTexts {
    switch (v) {
        .string => |s| {
            budget.* -|= s.len;
            return .{ .text = s };
        },
        .null => return .{ .text = "" },
        .array => |arr| {
            if (arr.items.len > max_event_items) return error.InvalidEvent;
            const out = try a.alloc([]const u8, arr.items.len);
            for (arr.items, out) |item, *o| {
                if (item != .string) return error.InvalidEvent;
                budget.* -|= item.string.len + 1;
                o.* = item.string;
            }
            return .{ .many = out };
        },
        else => return error.InvalidEvent,
    }
}

/// Most items an event's value or change may list.
const max_event_items = 10_000;

fn allPages(a: Allocator, n: usize) ![]u32 {
    const out = try a.alloc(u32, n);
    for (out, 0..) |*p, i| p.* = @intCast(i);
    return out;
}

fn checkPages(c: *ApplyCtx, pages: []const u32, count: usize) !void {
    for (pages) |p| if (p >= count) return c.fail("page index {d} out of range (document has {d} pages)", .{ p, count });
}

fn contains(list: []const u32, v: u32) bool {
    return std.mem.indexOfScalar(u32, list, v) != null;
}

fn applyOne(c: *ApplyCtx, op: OpReq) !void {
    const doc = c.doc;
    const arena = c.x.arena;
    const gpa = c.x.gpa();
    const count = try doc.pageCount();
    const name = op.op;

    if (eql(name, "rotate")) {
        const pages = op.pages orelse try allPages(arena, count);
        try checkPages(c, pages, count);
        const angle = @mod(op.angle orelse 90, 360);
        const rot: pdf.pagespec.Rotation = switch (angle) {
            0 => return,
            90 => .right,
            180 => .down,
            270 => .left,
            else => return c.fail("angle must be a multiple of 90", .{}),
        };
        try pdf.ops.rotatePages(doc, pages, rot);
    } else if (eql(name, "delete")) {
        const pages = op.pages orelse return c.fail("missing 'pages'", .{});
        try checkPages(c, pages, count);
        var keep: std.ArrayList(u32) = .empty;
        for (0..count) |i| if (!contains(pages, @intCast(i))) try keep.append(arena, @intCast(i));
        if (keep.items.len == 0) return c.fail("cannot delete every page", .{});
        try pdf.ops.selectPages(doc, keep.items);
    } else if (eql(name, "reorder")) {
        const order = op.order orelse return c.fail("missing 'order'", .{});
        if (order.len == 0) return c.fail("'order' is empty", .{});
        try checkPages(c, order, count);
        try pdf.ops.selectPages(doc, order);
    } else if (eql(name, "move")) {
        const pages = op.pages orelse return c.fail("missing 'pages'", .{});
        try checkPages(c, pages, count);
        const to = @min(op.to orelse return c.fail("missing 'to'", .{}), @as(u32, @intCast(count)));
        const moving = try arena.dupe(u32, pages);
        std.mem.sort(u32, moving, {}, std.sort.asc(u32));
        var order: std.ArrayList(u32) = .empty;
        var inserted = false;
        for (0..count) |i| {
            const idx: u32 = @intCast(i);
            if (!inserted and idx >= to) {
                try order.appendSlice(arena, moving);
                inserted = true;
            }
            if (!contains(moving, idx)) try order.append(arena, idx);
        }
        if (!inserted) try order.appendSlice(arena, moving);
        try pdf.ops.selectPages(doc, order.items);
    } else if (eql(name, "duplicate")) {
        const pages = op.pages orelse return c.fail("missing 'pages'", .{});
        try checkPages(c, pages, count);
        var order: std.ArrayList(u32) = .empty;
        for (0..count) |i| {
            try order.append(arena, @intCast(i));
            if (contains(pages, @intCast(i))) try order.append(arena, @intCast(i));
        }
        try pdf.ops.selectPages(doc, order.items);
    } else if (eql(name, "insert") or eql(name, "merge")) {
        const src = try c.sourceDoc(op);
        const src_count = try src.pageCount();
        const sp = op.source_pages orelse try allPages(arena, src_count);
        for (sp) |p| if (p >= src_count) return c.fail("source page {d} out of range (source has {d} pages)", .{ p, src_count });
        const at: usize = if (eql(name, "merge")) count else @min(op.at orelse count, count);
        try pdf.ops.insertPages(doc, src, sp, at);
        c.note("inserted {d} page(s)", .{sp.len});
    } else if (eql(name, "insert_blank")) {
        try insertBlank(c, op, count);
    } else if (eql(name, "set_info")) {
        const info = op.info orelse return c.fail("missing 'info' object", .{});
        if (info != .object) return c.fail("'info' must be an object", .{});
        var it = info.object.iterator();
        while (it.next()) |e| {
            const key = e.key_ptr.*;
            if (key.len == 0 or key.len > 127) return c.fail("invalid metadata key", .{});
            const value: ?[]const u8 = switch (e.value_ptr.*) {
                .string => |s| if (s.len == 0) null else s,
                .null => null,
                else => return c.fail("metadata values must be strings or null", .{}),
            };
            try pdf.meta.setInfo(doc, try doc.allocator().dupe(u8, key), if (value) |v| try doc.allocator().dupe(u8, v) else null);
        }
    } else if (eql(name, "fill")) {
        const values = try fieldValues(c, op.values orelse return c.fail("missing 'values'", .{}));
        const report = try pdf.forms.setValues(doc, gpa, values, .{
            .need_appearances = op.need_appearances,
            .flatten = op.flatten,
            .scripts = op.scripts,
            .now = c.now() * 1000,
            .session = try c.sess.formScripts(gpa),
            .file_name = c.sess.name,
            .interactive = c.interactive,
            .answers = c.answers[@min(c.answers_used, c.answers.len)..],
        });
        c.answers_used += report.script.answers_used;
        try c.script.add(arena, report.script);
        // The request is dropped until the question is answered.
        if (report.script.ask != null) return error.NeedsAnswer;
        if (report.xfa_error) |err| {
            // An XFA-only form has nothing else to fill.
            if (pdf.xfa.isXfaOnly(doc) catch false) return c.fail("{s}", .{pdf.xfa.describe(err)});
            c.note("the XFA form data was not updated: {s}", .{pdf.xfa.describe(err)});
        }
        c.note("filled {d} field(s)", .{report.filled});
        if (report.unknown.len > 0) c.note("unknown fields: {d}", .{report.unknown.len});
        for (report.notes) |n| c.note("{s}", .{n.text});
        try c.requests.appendSlice(arena, report.requests);
    } else if (eql(name, "xfa_click")) {
        const field = op.name orelse return c.fail("missing 'name'", .{});
        const res = pdf.xfa.click(doc, gpa, field, .{ .now = c.now() * 1000 }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return c.fail("{s}", .{pdf.xfa.describe(err)}),
        };
        if (!res.clicked) return c.fail("the XFA form has no field {s} with scripts to run", .{field});
        for (res.notes) |n| c.note("{s}", .{n.text});
        try c.requests.appendSlice(arena, res.requests);
    } else if (eql(name, "xfa_open")) {
        // Once a session: the scripts a viewer runs when it opens the form.
        if (c.sess.xfa_opened or !(pdf.xfa.hasXfa(doc) catch false)) {
            c.unchanged += 1;
            return;
        }
        c.sess.xfa_opened = true;
        const res = pdf.xfa.openForm(doc, gpa, .{ .now = c.now() * 1000 }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return c.fail("{s}", .{pdf.xfa.describe(err)}),
        };
        for (res.notes) |n| c.note("{s}", .{n.text});
        try c.requests.appendSlice(arena, res.requests);
        if (!res.modified) c.unchanged += 1;
    } else if (eql(name, "xfa_event")) {
        const which = op.event orelse return c.fail("missing 'event'", .{});
        const event = pdf.xfa.FormEvent.parse(which) orelse return c.fail("'event' must be prePrint, postPrint, preSign, postSign or docClose", .{});
        if (!(pdf.xfa.hasXfa(doc) catch false)) return c.fail("the document has no XFA form", .{});
        const res = pdf.xfa.formEvent(doc, gpa, event, .{ .now = c.now() * 1000 }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return c.fail("{s}", .{pdf.xfa.describe(err)}),
        };
        for (res.notes) |n| c.note("{s}", .{n.text});
        if (res.cancelled) {
            c.note("cancelled by the form's {s} script", .{which});
            c.cancelled = true;
        }
        try c.requests.appendSlice(arena, res.requests);
    } else if (eql(name, "xfa_import")) {
        const bytes = try c.input(op, "xfa_import");
        const res = pdf.xfa.importXml(doc, gpa, bytes, .{ .scripts = op.scripts, .now = c.now() * 1000 }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return c.fail("{s}", .{pdf.xfa.describe(err)}),
        };
        c.note("imported the form data", .{});
        if (res.synced > 0) c.note("set {d} AcroForm field(s)", .{res.synced});
        for (res.notes) |n| c.note("{s}", .{n.text});
        try c.requests.appendSlice(arena, res.requests);
    } else if (eql(name, "flatten")) {
        if (op.annotations) {
            const n = try annots.flatten(doc, .{});
            c.note("flattened {d} annotation(s)", .{n});
        }
        try pdf.forms.flatten(doc, gpa);
    } else if (eql(name, "flatten_annots")) {
        if (op.page) |page| {
            const index = op.index orelse return c.fail("missing 'index' (with 'page')", .{});
            _ = try annots.flatten(doc, .{ .only = .{ .page = page, .index = index } });
        } else {
            if (op.pages) |p| try checkPages(c, p, count);
            const n = try annots.flatten(doc, .{ .pages = op.pages });
            c.note("flattened {d} annotation(s)", .{n});
        }
    } else if (eql(name, "add_annot")) {
        var spec = op.annot orelse return c.fail("missing 'annot'", .{});
        const index = try annots.add(doc, spec, c.now(), c.nonce());
        spec.page = @min(spec.page, @as(u32, @intCast(count - 1)));
        c.select = .{ .page = spec.page, .index = index };
    } else if (eql(name, "update_annot") or eql(name, "move_annot")) {
        const page = op.page orelse return c.fail("missing 'page'", .{});
        const index = op.index orelse return c.fail("missing 'index'", .{});
        if (eql(name, "move_annot") and op.rect == null and op.to_page == null) return c.fail("missing 'rect'", .{});
        var style: annots.Style = .{};
        if (op.set) |v| style = std.json.parseFromValueLeaky(annots.Style, arena, v, .{ .ignore_unknown_fields = true }) catch
            return c.fail("'set' must be {{color, fill, width, opacity, contents, font_size}}", .{});
        c.select = try annots.update(doc, page, index, .{ .rect = op.rect, .to_page = if (op.to_page) |tp| tp else null, .style = style }, c.now());
    } else if (eql(name, "delete_annot")) {
        const page = op.page orelse return c.fail("missing 'page'", .{});
        const index = op.index orelse return c.fail("missing 'index'", .{});
        try annots.delete(doc, page, index);
    } else if (eql(name, "add_field")) {
        const f = op.field orelse return c.fail("missing 'field'", .{});
        const ftype = std.meta.stringToEnum(pdf.formedit.FieldType, f.type) orelse
            (if (eql(f.type, "multiline")) pdf.formedit.FieldType.text else return c.fail("unknown field type '{s}'", .{f.type}));
        const page = f.page orelse return c.fail("missing 'field.page'", .{});
        const rect = f.rect orelse return c.fail("missing 'field.rect'", .{});
        var props = try fieldProps(c, f);
        if (eql(f.type, "multiline")) props.multiline = true;
        const nm = try std.fmt.allocPrint(doc.allocator(), "pdftools-{x}", .{c.nonce()});
        const placed = try pdf.formedit.addField(doc, .{ .type = ftype, .page = page, .rect = rect, .group = f.group, .nm = nm, .props = props });
        c.select = .{ .page = placed.page, .index = placed.index };
        c.note("added field {s}", .{placed.name});
    } else if (eql(name, "update_field")) {
        const fname = op.name orelse return c.fail("missing 'name'", .{});
        const set = op.set orelse return c.fail("missing 'set'", .{});
        const f = std.json.parseFromValueLeaky(FieldReq, arena, set, .{ .ignore_unknown_fields = true }) catch |err|
            return c.fail("invalid 'set' ({s})", .{@errorName(err)});
        const at: ?annots.Location = if (op.page != null and op.index != null) .{ .page = op.page.?, .index = op.index.? } else null;
        const full = try pdf.formedit.updateField(doc, fname, try fieldProps(c, f), at);
        if (!eql(full, fname)) c.note("renamed {s} to {s}", .{ fname, full });
        if (at) |l| c.select = l;
    } else if (eql(name, "image")) {
        const bytes = try c.input(op, "image");
        const page = op.page orelse return c.fail("missing 'page'", .{});
        if (page >= count) return c.fail("page index {d} out of range", .{page});
        const rect = op.rect orelse return c.fail("missing 'rect'", .{});
        if (op.flatten or op.under) {
            try pdf.ops.placeImage(doc, bytes, .{ .page = page, .rect = rect, .under = op.under, .keep_aspect = op.keep_aspect });
        } else {
            const index = try annots.addImage(doc, page, rect, bytes, .{ .keep_aspect = op.keep_aspect, .contents = op.description }, c.now(), c.nonce());
            c.select = .{ .page = page, .index = index };
        }
    } else if (eql(name, "stamp") or eql(name, "background")) {
        const overlay = try c.sourceDoc(op);
        const mode_name = op.mode orelse name;
        const mode = std.meta.stringToEnum(pdf.ops.OverlayMode, mode_name) orelse return c.fail("mode must be 'stamp' or 'background'", .{});
        if (op.pages) |p| try checkPages(c, p, count);
        try pdf.ops.overlayPdf(doc, overlay, .{ .mode = mode, .multi = op.multi, .pages = op.pages });
    } else if (eql(name, "content_delete") or eql(name, "content_transform") or eql(name, "content_set_text")) {
        try contentOp(c, op, count);
    } else if (eql(name, "attach")) {
        const bytes = try c.input(op, "attach");
        const fname = op.name orelse return c.fail("missing 'name'", .{});
        if (op.page) |p| if (p >= count) return c.fail("page index {d} out of range", .{p});
        const a = doc.allocator();
        try pdf.attach.add(doc, try a.dupe(u8, baseName(fname)), try a.dupe(u8, bytes), .{
            .page = op.page,
            .description = try a.dupe(u8, op.description orelse ""),
        });
    } else {
        return c.fail("unknown operation '{s}'", .{name});
    }
}

fn fieldProps(c: *ApplyCtx, f: FieldReq) !pdf.formedit.Properties {
    const arena = c.x.arena;
    var p: pdf.formedit.Properties = .{
        .name = f.name,
        .tooltip = f.tooltip,
        .required = f.required,
        .read_only = f.read_only,
        .multiline = f.multiline,
        .password = f.password,
        .comb = f.comb,
        .max_len = f.max_len,
        .multi_select = f.multi_select,
        .editable = f.editable,
        .default_value = f.default_value,
        .export_value = f.export_value,
        .font_size = f.font_size,
        .text_color = f.color,
        .border_width = f.border_width,
    };
    if (f.value) |v| p.value = try scalarString(c, v);
    if (f.alignment) |al| p.alignment = std.meta.stringToEnum(pdf.formedit.Alignment, al) orelse
        return c.fail("alignment must be left, center or right", .{});
    if (f.border_color) |bc| p.border_color = try colorReq(c, bc);
    if (f.background_color) |bg| p.background_color = try colorReq(c, bg);
    if (f.options) |ov| {
        if (ov != .array) return c.fail("'options' must be an array", .{});
        var out: std.ArrayList(pdf.formedit.Option) = .empty;
        for (ov.array.items) |item| switch (item) {
            .string => |str| try out.append(arena, .{ .export_value = str, .display = str }),
            .object => |o| {
                const val = o.get("value") orelse return c.fail("option objects need a 'value'", .{});
                if (val != .string) return c.fail("option values must be strings", .{});
                const label = if (o.get("label")) |l| (if (l == .string) l.string else val.string) else val.string;
                try out.append(arena, .{ .export_value = val.string, .display = label });
            },
            .array => |pair| {
                if (pair.items.len != 2 or pair.items[0] != .string or pair.items[1] != .string) return c.fail("option pairs must be [value, label]", .{});
                try out.append(arena, .{ .export_value = pair.items[0].string, .display = pair.items[1].string });
            },
            else => return c.fail("options must be strings, [value, label] pairs or {{value, label}}", .{}),
        };
        p.options = out.items;
    }
    return p;
}

fn colorReq(c: *ApplyCtx, v: []const f64) !pdf.formedit.Color {
    if (v.len == 0) return .none;
    if (v.len != 3) return c.fail("colours are [r, g, b] with components 0..1, or [] for none", .{});
    return .{ .rgb = .{ v[0], v[1], v[2] } };
}

fn fieldValues(c: *ApplyCtx, v: std.json.Value) ![]pdf.forms.FieldValue {
    const arena = c.x.arena;
    var out: std.ArrayList(pdf.forms.FieldValue) = .empty;
    switch (v) {
        .object => |obj| {
            var it = obj.iterator();
            while (it.next()) |e| try out.append(arena, try fieldValue(c, e.key_ptr.*, e.value_ptr.*));
        },
        .array => |arr| for (arr.items) |item| {
            if (item != .object) return c.fail("'values' entries must be {{name, value}} objects", .{});
            const n = item.object.get("name") orelse return c.fail("'values' entry without 'name'", .{});
            if (n != .string) return c.fail("field names must be strings", .{});
            try out.append(arena, try fieldValue(c, n.string, item.object.get("value") orelse .null));
        },
        else => return c.fail("'values' must be an object or an array", .{}),
    }
    return out.toOwnedSlice(arena);
}

/// A field's value: a string, number or boolean, or for a list box that
/// takes several items, an array of them.
fn fieldValue(c: *ApplyCtx, name: []const u8, v: std.json.Value) !pdf.forms.FieldValue {
    if (v != .array) return .{ .name = name, .value = try scalarString(c, v) };
    const items = v.array.items;
    const vals = try c.x.arena.alloc([]const u8, items.len);
    for (items, vals) |item, *o| {
        if (item == .array or item == .object) return c.fail("the items of a field's value must be strings or numbers", .{});
        o.* = try scalarString(c, item);
    }
    return .{ .name = name, .value = if (vals.len > 0) vals[0] else "", .values = vals };
}

fn scalarString(c: *ApplyCtx, v: std.json.Value) ![]const u8 {
    return switch (v) {
        .string => |s| s,
        .bool => |b| if (b) "Yes" else "Off",
        .null => "",
        .integer => |i| try std.fmt.allocPrint(c.x.arena, "{d}", .{i}),
        .float => |f| try std.fmt.allocPrint(c.x.arena, "{d}", .{f}),
        .number_string => |s| s,
        else => c.fail("field values must be strings, numbers or booleans", .{}),
    };
}

fn jsonNumber(v: std.json.Value) ?f64 {
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| if (std.math.isFinite(f)) f else null,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch null,
        else => null,
    };
}

fn jsonPair(v: std.json.Value) ?[2]f64 {
    if (v != .array or v.array.items.len != 2) return null;
    return .{ jsonNumber(v.array.items[0]) orelse return null, jsonNumber(v.array.items[1]) orelse return null };
}

/// content_delete, content_transform and content_set_text: edits of what a
/// page's own content draws (pdf.pagecontent).
fn contentOp(c: *ApplyCtx, op: OpReq, count: usize) !void {
    const pc = pdf.pagecontent;
    const page = op.page orelse return c.fail("missing 'page'", .{});
    if (page >= count) return c.fail("page index {d} out of range (document has {d} pages)", .{ page, count });
    const p = pc.analyze(c.x.gpa(), c.doc, page) catch |err| switch (err) {
        error.TooComplex => return c.fail("page {d} is too complex to edit", .{page + 1}),
        else => return err,
    };
    defer p.deinit();
    const res: anyerror!void = if (eql(op.op, "content_set_text")) blk: {
        const id = op.id orelse return c.fail("missing 'id' (a line id)", .{});
        const txt = op.text orelse return c.fail("missing 'text'", .{});
        var opts: pc.SetTextOptions = .{ .color = op.color };
        if (op.size) |sv| opts.size = jsonNumber(sv) orelse return c.fail("size must be a number (points)", .{});
        if (opts.size) |s| if (!(s > 0 and s <= 1000)) return c.fail("size must be between 0 and 1000 points", .{});
        if (opts.color) |col| for (col) |v| if (!(v >= 0 and v <= 1)) return c.fail("color components must be between 0 and 1", .{});
        const r = pc.setText(p, id, txt, opts) catch |err| break :blk err;
        if (r.fallback) |f| c.note("the line's font lacks some of the new characters: it now uses {s}", .{f});
    } else blk: {
        const ids = op.ids orelse return c.fail("missing 'ids'", .{});
        if (eql(op.op, "content_delete")) break :blk pc.delete(p, ids);
        const m = op.matrix orelse return c.fail("missing 'matrix'", .{});
        break :blk pc.transform(p, ids, m);
    };
    res catch |err| switch (err) {
        error.Refused => return c.fail("{s}", .{p.message}),
        error.TooComplex => return c.fail("page {d} is too complex to edit", .{page + 1}),
        else => return err,
    };
}

/// A new empty page (core Document API: page object + page tree rebuild).
fn insertBlank(c: *ApplyCtx, op: OpReq, count: usize) !void {
    const doc = c.doc;
    const a = doc.allocator();
    const at = @min(op.at orelse count, count);
    var size: [2]f64 = .{ 612, 792 };
    if (op.size) |sv| {
        const s = jsonPair(sv) orelse return c.fail("size must be [width, height] in points", .{});
        if (!(s[0] >= 3 and s[1] >= 3 and s[0] <= 14400 and s[1] <= 14400)) return c.fail("page size must be between 3 and 14400 points", .{});
        size = s;
    } else if (count > 0) {
        const near = try doc.pageDict(if (at > 0) at - 1 else 0);
        const cb = try doc.pageCropBox(near);
        size = .{ cb[2] - cb[0], cb[3] - cb[1] };
    }
    const pd = try pdf.Dict.create(a);
    try pd.put(a, "Type", .{ .name = "Page" });
    try pd.put(a, "MediaBox", try pdf.Object.rect(a, .{ 0, 0, size[0], size[1] }));
    try pd.put(a, "Resources", try pdf.Object.newDict(a));
    const ref = try doc.add(.{ .dict = pd });
    const old = try doc.pages();
    var refs: std.ArrayList(pdf.Ref) = .empty;
    try refs.appendSlice(c.x.arena, old[0..at]);
    try refs.append(c.x.arena, ref);
    try refs.appendSlice(c.x.arena, old[at..]);
    try doc.setPages(refs.items);
}

test "writePlain skips document internals" {
    const T = struct {
        name: []const u8,
        rect: ?[4]f64 = null,
        kids: []const []const u8 = &.{},
        dict: ?*pdf.Dict = null,
        kind: enum { a, b } = .b,
    };
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    var jw: Stringify = .{ .writer = &aw.writer };
    const items = [_]T{.{ .name = "f", .rect = .{ 1, 2, 3, 4 }, .kids = &.{"k"} }};
    try writePlain(&jw, @as([]const T, &items), 0);
    try std.testing.expectEqualStrings("[{\"name\":\"f\",\"rect\":[1,2,3,4],\"kids\":[\"k\"],\"kind\":\"b\"}]", aw.written());
}

test isHttps {
    try std.testing.expect(isHttps("https://tsa.example/"));
    try std.testing.expect(isHttps("HTTPS://tsa.example/x"));
    try std.testing.expect(!isHttps("http://tsa.example/"));
    try std.testing.expect(!isHttps("tsa.example"));
    try std.testing.expect(!isHttps("ftp://tsa.example/"));
}

test contentDisposition {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const v = try contentDisposition(arena.allocator(), "attachment", "a\"b\r\nX-Evil: 1;\xc3\xa9.pdf");
    try std.testing.expectEqualStrings("attachment; filename=\"a_b__X-Evil: 1;__.pdf\"; " ++
        "filename*=UTF-8''a%22b%0D%0AX-Evil%3A%201%3B%C3%A9.pdf", v);
}

test withState {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const state: ReportState = .{ .version = 3, .edited = true, .rewritten = false, .decrypted = false };
    try std.testing.expectEqualStrings(
        "{\"version\":3,\"edited\":true,\"rewritten\":false,\"decrypted\":false,\"needs_password\":false,\"online\":false,\"signatures\":[]}",
        try withState(a, "{\"signatures\":[]}", state),
    );
    try std.testing.expectEqualStrings(
        "{\"version\":3,\"edited\":true,\"rewritten\":false,\"decrypted\":false,\"needs_password\":false,\"online\":false}",
        try withState(a, " { } ", state),
    );
    try std.testing.expectError(error.InvalidReport, withState(a, "[]", state));
}

fn base64Test(a: Allocator, bytes: []const u8) ![]const u8 {
    const enc = std.base64.standard.Encoder;
    return enc.encode(try a.alloc(u8, enc.calcSize(bytes.len)), bytes);
}

/// A sign request with the fixture files (null: the fixtures are missing).
fn fixtureRequest(a: Allocator, key: []const u8, cert: []const u8, base64: bool) !?SignReq {
    const k = pdf.keys.readFixture(a, key) orelse return null;
    const c = pdf.keys.readFixture(a, cert) orelse return null;
    if (!base64) return .{ .key = k, .cert = c };
    return .{ .key = try base64Test(a, k), .cert = try std.mem.concat(a, u8, &.{ "data:application/x-pem-file;base64,", try base64Test(a, c) }) };
}

test readCredentials {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var creds: Credentials = undefined;

    // PEM text, and base64 of the files (a data: URL too).
    for ([_]bool{ false, true }) |b64| {
        const req = (try fixtureRequest(a, "signer-rsa.key", "signer-rsa.pem", b64)) orelse return error.SkipZigTest;
        try t.expectEqual(@as(?Refusal, null), try readCredentials(a, a, req, &creds));
        try t.expectEqual(@as(usize, 1), creds.certs.len);
    }
    // A chain, and a key file holding its certificate.
    var req = (try fixtureRequest(a, "signer-ec.key", "signer-ec.pem", false)).?;
    req.chain = pdf.keys.readFixture(a, "intermediate.pem").?;
    try t.expectEqual(@as(?Refusal, null), try readCredentials(a, a, req, &creds));
    try t.expectEqual(@as(usize, 2), creds.certs.len);
    const both = try std.mem.concat(a, u8, &.{ req.key, req.cert });
    try t.expectEqual(@as(?Refusal, null), try readCredentials(a, a, .{ .key = both }, &creds));

    // Password-protected keys; a PKCS #12 file brings its chain.
    const p12 = try base64Test(a, pdf.keys.readFixture(a, "signer-ec.p12").?);
    try t.expectEqual(@as(?Refusal, null), try readCredentials(a, a, .{ .key = p12, .key_password = "secret" }, &creds));
    try t.expectEqual(@as(usize, 3), creds.certs.len);
    try t.expectEqual(@as(?Refusal, null), try readCredentials(a, a, .{ .key = pdf.keys.readFixture(a, "encrypted.key").?, .key_password = "secret", .cert = req.cert }, &creds));
    try t.expectEqual(@as(usize, 1), creds.certs.len);
    const damaged = pdf.keys.readFixture(a, "signer-ec.p12").?;
    damaged[damaged.len - 15] ^= 1;

    // Refused, with what to do.
    const Case = struct { req: SignReq, code: []const u8 };
    const cases = [_]Case{
        .{ .req = .{ .cert = req.cert }, .code = "MissingKey" },
        .{ .req = .{ .key = req.key }, .code = "MissingCertificate" },
        .{ .req = .{ .key = req.key, .cert = "%%%" }, .code = "InvalidCertificate" },
        .{ .req = .{ .key = "not a key!", .cert = req.cert }, .code = "InvalidKey" },
        .{ .req = .{ .key = pdf.keys.readFixture(a, "encrypted.key").?, .cert = req.cert }, .code = "KeyPasswordRequired" },
        .{ .req = .{ .key = pdf.keys.readFixture(a, "encrypted.key").?, .cert = req.cert, .key_password = "" }, .code = "KeyPasswordRequired" },
        .{ .req = .{ .key = p12, .key_password = "wrong" }, .code = "WrongKeyPassword" },
        .{ .req = .{ .key = try base64Test(a, damaged), .key_password = "secret" }, .code = "KeyFileDamaged" },
        .{ .req = .{ .key = req.key, .cert = req.key }, .code = "MissingCertificate" },
    };
    for (cases) |c| {
        errdefer std.debug.print("expected {s}\n", .{c.code});
        const r = (try readCredentials(a, a, c.req, &creds)) orelse return error.TestUnexpectedResult;
        try t.expectEqualStrings(c.code, r.code);
        try t.expect(r.msg.len > 0);
    }
}

test "edits a certification does not permit are flagged" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Certified with form filling allowed (P=2), then filled in.
    const before = pdf.keys.readFixture(a, "mdp-p2-fill.pdf") orelse return error.SkipZigTest;
    for ([_]bool{ false, true }) |rotate| {
        const doc = try pdf.Document.open(t.allocator, before, .{ .borrow = true });
        defer doc.deinit();
        if (rotate) try pdf.ops.rotatePages(doc, &.{0}, .right) else try pdf.meta.setInfo(doc, "Title", "Edited");
        var notes: std.ArrayList([]const u8) = .empty;
        var warnings: std.ArrayList([]const u8) = .empty;
        const out = try saveEdited(doc, t.allocator, true, &notes, &warnings, a);
        defer t.allocator.free(out);
        try permissionWarnings(t.allocator, a, before, out, &warnings);
        if (!rotate) {
            try t.expectEqual(@as(usize, 0), warnings.items.len);
            continue;
        }
        try t.expectEqual(@as(usize, 1), warnings.items.len);
        try t.expect(std.mem.indexOf(u8, warnings.items[0], "the certification 'Approval' allows only form filling and signing (page 1 rotated)") != null);
        // The same change again is not news.
        warnings.clearRetainingCapacity();
        try permissionWarnings(t.allocator, a, out, out, &warnings);
        try t.expectEqual(@as(usize, 0), warnings.items.len);
    }
}

test "edits of a signed document keep its signatures" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const unsigned = pdf.keys.readFixture(a, "unsigned.pdf") orelse return error.SkipZigTest;

    // Sign as the endpoint does, with credentials from a request.
    var creds: Credentials = undefined;
    const req = (try fixtureRequest(a, "signer-rsa.key", "signer-rsa.pem", true)).?;
    try t.expectEqual(@as(?Refusal, null), try readCredentials(a, a, req, &creds));
    const signed = blk: {
        const doc = try pdf.Document.open(t.allocator, unsigned, .{ .borrow = true });
        defer doc.deinit();
        try t.expectEqual(SignatureCounts{ .fields = 1 }, try signatureCounts(doc, a));
        const s = try pdf.sign.sign(doc, a, t.io, .{ .cert = creds.certs[0], .key = &creds.key, .time = 1_800_000_000, .reason = "Approved" });
        break :blk s.bytes;
    };

    // An edit: an incremental update, after which the signature verifies
    // and reports the change; a rewrite would break it.
    for ([_]bool{ true, false }) |incremental| {
        const doc = try pdf.Document.open(t.allocator, signed, .{ .borrow = true });
        defer doc.deinit();
        try t.expectEqual(SignatureCounts{ .fields = 1, .signed = 1 }, try signatureCounts(doc, a));
        try pdf.meta.setInfo(doc, "Title", "Edited");
        var notes: std.ArrayList([]const u8) = .empty;
        var warnings: std.ArrayList([]const u8) = .empty;
        const out = try saveEdited(doc, t.allocator, incremental, &notes, &warnings, a);
        defer t.allocator.free(out);
        try t.expectEqual(@as(usize, 0), warnings.items.len);
        try t.expectEqual(incremental, std.mem.startsWith(u8, out, signed));

        const edited = try pdf.Document.open(t.allocator, out, .{ .borrow = true });
        defer edited.deinit();
        const sigs = try pdf.signature.verify(edited, a, out, .{});
        try t.expectEqual(!incremental, sigs[0].broken());
        if (incremental) {
            try t.expectEqual(pdf.signature.Status.ok, sigs[0].integrity.status);
            try t.expectEqual(@as(usize, 1), sigs[0].coverage.later_updates);
            try t.expectEqualStrings("Approved", sigs[0].reason.?);
        }
    }
}
