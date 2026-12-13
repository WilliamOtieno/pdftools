//! In-memory document sessions for the web editor.
//!
//! A session holds the current serialized PDF plus undo/redo snapshots. Every
//! edit opens a fresh `pdf.Document` over the current bytes, applies the
//! operation(s), re-serializes with `pdf.writer.saveToBytes` and commits the
//! result as a new version; a failed edit leaves the session untouched.
//!
//! Locking: the store mutex protects the session/blob maps and reference
//! counts; each session has its own mutex for its state (edits are serialized
//! per document, different documents proceed in parallel).

const std = @import("std");
const pdf = @import("pdf");
const images = @import("images.zig");
const secret = @import("secret.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// Undo depth per session.
pub const max_undo = 20;
/// Upper bound for the bytes kept in undo + redo snapshots of one session.
pub const max_history_bytes: usize = 768 * 1024 * 1024;
/// Open documents at once (each may take up to `max_history_bytes` besides
/// its current bytes).
pub const max_docs = 256;
/// Bytes of decoded streams after which a session's parsed document is
/// parsed again (see Session.doc), well within any document's decode
/// budget (pdf.Document.decodeBudget).
pub const max_cached_decoded: u64 = 64 << 20;

/// Memory all open documents may take together (Store.budget): their
/// bytes, the snapshots undo and redo keep, and the images and fragment
/// files uploaded for them. Past it, opening a document or uploading a file
/// for one is refused (DocumentMemoryFull), and an edit first drops the
/// oldest undo steps of its own document, and is refused when that is not
/// enough. Blobs (max_blob_bytes) and form scripts (scripts_total) have
/// totals of their own.
pub const default_docs_budget: usize = 2 * 1024 * 1024 * 1024;

/// A total of memory that several sessions draw from (Store.budget). It
/// is a soft limit: requests that run at the same time may each find room
/// for themselves and together go past it a little.
pub const Budget = struct {
    limit: usize = default_docs_budget,
    used: std.atomic.Value(usize) = .init(0),

    /// Whether `extra` more bytes fit.
    pub fn fits(b: *const Budget, extra: usize) bool {
        return b.used.load(.monotonic) +| extra <= b.limit;
    }
};
/// Uploaded resources (images, PDFs to insert/stamp) kept for later ops.
pub const max_blobs = 32;
pub const max_blob_bytes: usize = 512 * 1024 * 1024;
/// Memory of a document's script context (made again when it fills up).
pub const script_memory: usize = 32 * 1024 * 1024;
/// Fragment files uploaded for a document's XFA form: as many as one form
/// reads, and as large.
pub const max_fragment_files = pdf.xfaproto.max_files;
pub const max_fragment_bytes = pdf.xfaproto.max_file_bytes;
pub const max_fragments_total = pdf.xfaproto.max_total_bytes;

/// The template fragments of a session's XFA form (`usehref="lib.xdp#..."`):
/// files under a directory (the document's own, or serve --fragments), and
/// files uploaded for it, which come first. An uploaded file is named as
/// a usehref of the form writes it, and also answers for the path that
/// name has from the document's directory: a document opened without one
/// has a root with no files, so that the relative paths of uploaded
/// fragments to each other work. The document's bytes stay as they are.
pub const Fragments = struct {
    io: Io = undefined,
    /// The fragment root (null: none, only uploaded files), and the
    /// document's directory under it (null: the root).
    root: ?[]u8 = null,
    base: ?[]u8 = null,
    /// Guards `uploads` (read while documents are rendered unlocked).
    mutex: Io.Mutex = .init,
    uploads: std.ArrayList(Upload) = .empty,
    /// What pdf.Document.xfa_fragments points to.
    iface: pdf.xfaproto.Fragments = undefined,

    pub const Upload = struct {
        name: []u8,
        /// The path `name` has from the document's directory (null when
        /// it leaves the root).
        path: ?[]const u8,
        bytes: []u8,
    };
    pub const PutError = error{ TooMany, TooLarge, OutOfMemory };

    /// Where files are read (before the session is shared and has
    /// uploads).
    pub fn setPlace(f: *Fragments, gpa: Allocator, io: Io, root: ?[]const u8, base: []const u8) Allocator.Error!void {
        const new_root = if (root) |r| try gpa.dupe(u8, r) else null;
        errdefer if (new_root) |r| gpa.free(r);
        const new_base = try gpa.dupe(u8, base);
        if (f.root) |r| gpa.free(r);
        if (f.base) |b| gpa.free(b);
        f.io = io;
        f.root = new_root;
        f.base = new_base;
        f.iface = .{ .ctx = f, .base = new_base, .readFn = read };
    }

    /// Keep `bytes` (owned by gpa, also on error) as fragment file `name`,
    /// in place of one of that name.
    pub fn put(f: *Fragments, gpa: Allocator, name: []const u8, bytes: []u8) PutError!void {
        errdefer gpa.free(bytes);
        f.mutex.lockUncancelable(f.io);
        defer f.mutex.unlock(f.io);
        var total = bytes.len;
        var same: ?usize = null;
        for (f.uploads.items, 0..) |u, i| {
            if (std.mem.eql(u8, u.name, name)) same = i else total += u.bytes.len;
        }
        if (bytes.len > max_fragment_bytes or total > max_fragments_total) return error.TooLarge;
        if (same) |i| {
            gpa.free(f.uploads.items[i].bytes);
            f.uploads.items[i].bytes = bytes;
            return;
        }
        if (f.uploads.items.len >= max_fragment_files) return error.TooMany;
        const owned = try gpa.dupe(u8, name);
        errdefer gpa.free(owned);
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const where = pdf.xfaproto.resolvePath(arena.allocator(), f.base orelse "", name) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Refused => null,
        };
        const path = if (where) |w| try gpa.dupe(u8, w) else null;
        errdefer if (path) |w| gpa.free(w);
        try f.uploads.append(gpa, .{ .name = owned, .path = path, .bytes = bytes });
    }

    fn read(ctx: *anyopaque, a: Allocator, file: pdf.xfaproto.File) pdf.xfaproto.ReadError![]const u8 {
        const f: *Fragments = @ptrCast(@alignCast(ctx));
        {
            f.mutex.lockUncancelable(f.io);
            defer f.mutex.unlock(f.io);
            // By path, then by name.
            var found: ?Upload = null;
            if (file.path) |p| for (f.uploads.items) |u| if (u.path) |up| if (std.mem.eql(u8, up, p)) {
                found = u;
                break;
            };
            if (found == null) for (f.uploads.items) |u| if (std.mem.eql(u8, u.name, file.written)) {
                found = u;
                break;
            };
            if (found) |u| {
                if (u.bytes.len > file.limit) return error.TooLarge;
                return try a.dupe(u8, u.bytes);
            }
        }
        const root = f.root orelse return error.NotFound;
        return pdf.xfaproto.readFile(f.io, root, file.path orelse return error.NotFound, a, file.limit);
    }

    fn deinit(f: *Fragments, gpa: Allocator) void {
        for (f.uploads.items) |u| {
            gpa.free(u.name);
            if (u.path) |p| gpa.free(p);
            gpa.free(u.bytes);
        }
        f.uploads.deinit(gpa);
        if (f.root) |r| gpa.free(r);
        if (f.base) |b| gpa.free(b);
    }
};

/// Memory the form scripts of all documents may take at once (Store
/// scripts_total): their contexts and the states undo keeps. Past it, the
/// oldest states kept with undo steps are dropped first, then the contexts
/// of the documents whose scripts ran least recently (made again when they
/// are needed).
pub const default_scripts_total: usize = 256 * 1024 * 1024;

/// Counts the requests that ran form scripts (Session.script_used).
var script_clock: std.atomic.Value(u64) = .init(0);

pub const Snapshot = struct {
    bytes: []u8,
    /// Label of the edit that leads away from this snapshot.
    label: []const u8,
    /// The snapshot holds the document as it was opened.
    pristine: bool = false,
    /// The form scripts' state when the document was this (their
    /// variables and timers): undo and redo take them back to it.
    scripts: ?*pdf.acrojs.State = null,
    /// `scripts` was dropped to keep the scripts' memory within the total.
    scripts_dropped: bool = false,
    /// See `Session.rewritten`.
    rewritten: bool = false,

    fn free(snap: Snapshot, gpa: Allocator) void {
        gpa.free(snap.bytes);
        if (snap.scripts) |st| st.release();
    }
};

pub const Session = struct {
    id: [12]u8,
    name: []u8,
    mutex: Io.Mutex = .init,
    bytes: []u8,
    version: u32 = 1,
    undo: std.ArrayList(Snapshot) = .empty,
    redo: std.ArrayList(Snapshot) = .empty,
    /// Lazily parsed view of `bytes` for read-only requests (borrows `bytes`).
    cached: ?*pdf.Document = null,
    /// `bytes` is the document as it was opened (no edit, or all undone).
    pristine: bool = true,
    /// An edit leading to `bytes` rewrote a signed document in full (its
    /// cross-reference data was damaged, so it could not be updated
    /// incrementally): signatures that verified before no longer do.
    rewritten: bool = false,
    /// Images its XFA form names by relative paths: under the directory
    /// of a file serve opened, and uploaded ones.
    images: images.Images = .{},
    /// Signature report (JSON) of an encrypted file as opened: the session
    /// keeps a decrypted rewrite, on which the signatures no longer verify.
    opened_signatures: ?[]u8 = null,
    /// The encrypted file as opened, kept while the session lives when it
    /// is signed, so that its signatures can be checked online later. It is
    /// cleared and freed with the session.
    opened_original: ?[]u8 = null,
    /// Opening `opened_original` needs a password (the user password is not
    /// empty). The password itself is never kept: an online check asks
    /// for it again.
    opened_needs_password: bool = false,
    /// The JavaScript context of the form's scripts (made when they first
    /// run): the document's scripts run once, and what they define stays
    /// for the events and fills that follow.
    scripts: ?*pdf.acrojs.Session = null,
    /// The last change was made by the form's scripts (an event), and the
    /// next one they make joins its undo step.
    scripted: bool = false,
    /// The XFA form's open scripts ran (op xfa_open): once a session.
    xfa_opened: bool = false,
    /// Where the XFA form's template fragments come from.
    fragments: Fragments = .{},
    /// What the session counts against the store's budget (`settle`),
    /// and its uploaded images and fragment files (`countUploads`); guarded
    /// by `mutex`.
    budget: ?*Budget = null,
    held: usize = 0,
    uploaded: usize = 0,
    /// What the list of documents shows of it (GET /api/docs), for when
    /// another request holds `mutex`: read without it.
    listed_version: std.atomic.Value(u32) = .init(1),
    listed_size: std.atomic.Value(usize) = .init(0),
    listed_pages: std.atomic.Value(usize) = .init(0),
    /// The form scripts' state before a request ran them (beginScripts):
    /// the undo step a commit makes keeps it.
    before: ?*pdf.acrojs.State = null,
    /// After undoStep or redoStep: the form scripts' state of the
    /// revision now current, for the caller to restore (restoreScripts),
    /// or that it was dropped.
    moved: ?*pdf.acrojs.State = null,
    moved_dropped: bool = false,
    /// The memory of the form scripts (their context and the states
    /// kept), when they last ran (script_clock), and the serial of the
    /// oldest state undo keeps (0: none): for the store's total, read
    /// without `mutex`.
    script_bytes: std.atomic.Value(usize) = .init(0),
    script_used: std.atomic.Value(u64) = .init(0),
    oldest_state: std.atomic.Value(u64) = .init(0),
    // Guarded by the store mutex:
    refs: u32 = 1,
    removed: bool = false,

    pub fn idSlice(s: *const Session) []const u8 {
        return &s.id;
    }

    /// The parsed current document (read-only use; caller holds `mutex`).
    /// The document is good until the next call or until `mutex` is
    /// released.
    pub fn doc(s: *Session, gpa: Allocator) !*pdf.Document {
        if (s.cached) |d| {
            if (d.decoded_bytes < max_cached_decoded) return d;
            // What it decoded stays in its arena and counts against its
            // decode budget: start again with a fresh one.
            s.dropCache();
        }
        const d = try s.openDoc(gpa, s.bytes);
        s.cached = d;
        return d;
    }

    /// Parse `bytes` (borrowed) as a document of this session: its XFA
    /// form reads the session's fragment files.
    pub fn openDoc(s: *Session, gpa: Allocator, bytes: []const u8) !*pdf.Document {
        const d = try pdf.Document.open(gpa, bytes, .{ .borrow = true });
        d.xfa_fragments = &s.fragments.iface;
        return d;
    }

    /// The form scripts' context (caller holds `mutex`).
    pub fn formScripts(s: *Session, gpa: Allocator) !*pdf.acrojs.Session {
        if (s.scripts) |x| return x;
        s.scripts = try pdf.acrojs.Session.create(gpa, .{ .file_name = s.name, .limits = .{ .run_memory = script_memory } });
        return s.scripts.?;
    }

    /// The form's scripts ran in a request (caller holds `mutex`): their
    /// memory and the time, for Store.trimScripts.
    pub fn scriptsRan(s: *Session) void {
        if (s.scripts == null) return;
        s.countScripts();
        s.script_used.store(script_clock.fetchAdd(1, .monotonic) + 1, .monotonic);
    }

    /// Count the form scripts' memory again: the context, and each state
    /// kept once (caller holds `mutex`).
    fn countScripts(s: *Session) void {
        var seen: [2 * max_undo + 8]*const pdf.acrojs.State = undefined;
        var n: usize = 0;
        var total: usize = if (s.scripts) |x| x.memory() else 0;
        var oldest: u64 = 0;
        const Count = struct {
            fn add(list: []*const pdf.acrojs.State, len: *usize, sum: *usize, st: *const pdf.acrojs.State) bool {
                for (list[0..len.*]) |x| if (x == st) return false;
                if (len.* < list.len) {
                    list[len.*] = st;
                    len.* += 1;
                }
                sum.* += st.bytes;
                return true;
            }
        };
        if (s.scripts) |x| if (x.state) |st| {
            _ = Count.add(&seen, &n, &total, st);
        };
        if (s.before) |st| _ = Count.add(&seen, &n, &total, st);
        if (s.moved) |st| _ = Count.add(&seen, &n, &total, st);
        // What may be dropped: the states only undo steps keep.
        for ([_][]Snapshot{ s.undo.items, s.redo.items }) |list| for (list) |snap| if (snap.scripts) |st| {
            if (Count.add(&seen, &n, &total, st) and (oldest == 0 or st.serial < oldest)) oldest = st.serial;
        };
        s.script_bytes.store(total, .monotonic);
        s.oldest_state.store(oldest, .monotonic);
    }

    /// Drop the oldest form scripts' state undo keeps (not one the
    /// scripts or a request use now): the steps that kept it say so when
    /// they are undone or redone. False when there is none (caller holds
    /// `mutex`).
    pub fn dropOldestState(s: *Session) bool {
        var oldest: ?*pdf.acrojs.State = null;
        for ([_][]Snapshot{ s.undo.items, s.redo.items }) |list| for (list) |snap| if (snap.scripts) |st| {
            if (s.inUse(st)) continue;
            if (oldest == null or st.serial < oldest.?.serial) oldest = st;
        };
        const st = oldest orelse return false;
        for ([_][]Snapshot{ s.undo.items, s.redo.items }) |list| for (list) |*snap| if (snap.scripts == st) {
            snap.scripts = null;
            snap.scripts_dropped = true;
            st.release();
        };
        s.countScripts();
        return true;
    }

    fn inUse(s: *const Session, st: *const pdf.acrojs.State) bool {
        if (s.scripts) |x| if (x.state == st) return true;
        return s.before == st or s.moved == st;
    }

    /// A request is to run the form's scripts: their state now is what the
    /// document's undo step keeps if the request changes it.
    pub fn beginScripts(s: *Session) void {
        s.endScripts();
        if (s.scripts) |x| s.before = x.current();
    }

    /// The request is done (whether it committed or not).
    pub fn endScripts(s: *Session) void {
        if (s.before) |st| st.release();
        s.before = null;
    }

    /// The scripts' state for an undo step of the document as it is now.
    fn takeScripts(s: *Session) ?*pdf.acrojs.State {
        if (s.before) |st| {
            s.before = null;
            return st;
        }
        return if (s.scripts) |x| x.current() else null;
    }

    /// After an undo or redo, take the form scripts back to the state of
    /// the revision now current: the timers to set and clear, in `a`.
    pub fn restoreScripts(s: *Session, a: Allocator) !pdf.acrojs.Restored {
        if (s.moved_dropped) {
            s.moved_dropped = false;
            if (s.scripts != null) return .{ .notes = try a.dupe([]const u8, &.{"the form scripts' state of this step was dropped to keep their memory within --script-memory: their variables and timers were left as they are"}) };
        }
        const st = s.moved orelse return .{};
        defer {
            st.release();
            s.moved = null;
        }
        const x = s.scripts orelse return .{};
        return x.restore(st, a);
    }

    fn dropCache(s: *Session) void {
        if (s.cached) |d| d.deinit();
        s.cached = null;
    }

    /// Install `new_bytes` (owned by gpa) as the current state; the previous
    /// state becomes an undo step. Clears redo. Caller holds `mutex`.
    pub fn commit(s: *Session, gpa: Allocator, new_bytes: []u8, label: []const u8) !void {
        return s.commitEdit(gpa, new_bytes, label, false);
    }

    /// `commit`, where `rewrote_signed` tells that `new_bytes` is a full
    /// rewrite of a signed document (see `rewritten`).
    pub fn commitEdit(s: *Session, gpa: Allocator, new_bytes: []u8, label: []const u8, rewrote_signed: bool) !void {
        // Even without any undo step the new bytes would not fit.
        if (s.budget) |b| {
            const least = b.used.load(.monotonic) -| (s.bytes.len + s.historyBytes()) +| new_bytes.len;
            if (least > b.limit) return error.DocumentMemoryFull;
        }
        try s.undo.ensureUnusedCapacity(gpa, 1);
        s.dropCache();
        s.undo.appendAssumeCapacity(.{ .bytes = s.bytes, .label = label, .pristine = s.pristine, .scripts = s.takeScripts(), .rewritten = s.rewritten });
        s.bytes = new_bytes;
        s.pristine = false;
        s.rewritten = s.rewritten or rewrote_signed;
        s.version += 1;
        for (s.redo.items) |snap| snap.free(gpa);
        s.redo.clearRetainingCapacity();
        s.trimHistory(gpa);
        s.scripted = false;
        s.settle();
    }

    /// Install `new_bytes` made by the form's scripts in an event: one
    /// undo step for the changes scripts make one after the other (focus,
    /// clicks, timers), so that they do not push the user's edits out of
    /// the history. Returns the bytes replaced when they are no longer
    /// kept, for the caller to free once nothing borrows them.
    pub fn commitScripted(s: *Session, gpa: Allocator, new_bytes: []u8, label: []const u8) !?[]u8 {
        if (!s.scripted or s.undo.items.len == 0) {
            try s.commit(gpa, new_bytes, label);
            s.scripted = true;
            return null;
        }
        if (s.budget) |b| {
            const least = b.used.load(.monotonic) -| (s.bytes.len + s.historyBytes()) +| new_bytes.len;
            if (least > b.limit) return error.DocumentMemoryFull;
        }
        s.dropCache();
        const old = s.bytes;
        s.bytes = new_bytes;
        s.version += 1;
        for (s.redo.items) |snap| snap.free(gpa);
        s.redo.clearRetainingCapacity();
        s.trimHistory(gpa);
        s.settle();
        return old;
    }

    pub fn undoStep(s: *Session, gpa: Allocator) !bool {
        if (s.undo.items.len == 0) return false;
        try s.redo.ensureUnusedCapacity(gpa, 1);
        const snap = s.undo.pop().?;
        s.dropCache();
        s.scripted = false;
        s.redo.appendAssumeCapacity(.{ .bytes = s.bytes, .label = snap.label, .pristine = s.pristine, .scripts = if (s.scripts) |x| x.current() else null, .rewritten = s.rewritten });
        s.bytes = snap.bytes;
        s.pristine = snap.pristine;
        s.rewritten = snap.rewritten;
        s.version += 1;
        s.setMoved(snap.scripts);
        s.moved_dropped = snap.scripts_dropped;
        s.publish();
        return true;
    }

    pub fn redoStep(s: *Session, gpa: Allocator) !bool {
        if (s.redo.items.len == 0) return false;
        try s.undo.ensureUnusedCapacity(gpa, 1);
        const snap = s.redo.pop().?;
        s.dropCache();
        s.scripted = false;
        s.undo.appendAssumeCapacity(.{ .bytes = s.bytes, .label = snap.label, .pristine = s.pristine, .scripts = if (s.scripts) |x| x.current() else null, .rewritten = s.rewritten });
        s.bytes = snap.bytes;
        s.pristine = snap.pristine;
        s.rewritten = snap.rewritten;
        s.version += 1;
        s.setMoved(snap.scripts);
        s.moved_dropped = snap.scripts_dropped;
        s.publish();
        return true;
    }

    fn setMoved(s: *Session, st: ?*pdf.acrojs.State) void {
        if (s.moved) |old| old.release();
        s.moved = st;
    }

    pub fn undoLabel(s: *const Session) ?[]const u8 {
        if (s.undo.items.len == 0) return null;
        return s.undo.items[s.undo.items.len - 1].label;
    }

    pub fn redoLabel(s: *const Session) ?[]const u8 {
        if (s.redo.items.len == 0) return null;
        return s.redo.items[s.redo.items.len - 1].label;
    }

    fn historyBytes(s: *const Session) usize {
        var n: usize = 0;
        for (s.undo.items) |snap| n += snap.bytes.len;
        for (s.redo.items) |snap| n += snap.bytes.len;
        return n;
    }

    /// Drop the oldest undo steps past max_undo and max_history_bytes, and
    /// while the store's budget is exceeded.
    fn trimHistory(s: *Session, gpa: Allocator) void {
        while (s.undo.items.len > 0 and (s.undo.items.len > max_undo or s.historyBytes() > max_history_bytes or s.overBudget())) {
            const old = s.undo.orderedRemove(0);
            old.free(gpa);
        }
    }

    /// What the session holds: its bytes, the snapshots undo and redo
    /// keep, the encrypted file as opened, and the uploads (as last
    /// counted).
    fn memory(s: *const Session) usize {
        return s.bytes.len + s.historyBytes() + (if (s.opened_original) |o| o.len else 0) + s.uploaded;
    }

    fn overBudget(s: *const Session) bool {
        const b = s.budget orelse return false;
        return b.used.load(.monotonic) -| s.held +| s.memory() > b.limit;
    }

    /// Count what the session holds against the store's budget again
    /// (caller holds `mutex`, or the session is not shared yet).
    pub fn settle(s: *Session) void {
        s.publish();
        const b = s.budget orelse return;
        const now = s.memory();
        if (now > s.held) _ = b.used.fetchAdd(now - s.held, .monotonic) else _ = b.used.fetchSub(s.held - now, .monotonic);
        s.held = now;
    }

    /// Count the images and fragment files uploaded for the session again,
    /// and settle (caller holds `mutex`).
    pub fn countUploads(s: *Session, io: Io) void {
        var n: usize = 0;
        {
            s.images.mutex.lockUncancelable(io);
            defer s.images.mutex.unlock(io);
            for (s.images.uploads.items) |u| n += u.bytes.len;
        }
        {
            s.fragments.mutex.lockUncancelable(io);
            defer s.fragments.mutex.unlock(io);
            for (s.fragments.uploads.items) |u| n += u.bytes.len;
        }
        s.uploaded = n;
        s.settle();
    }

    /// What the list of documents shows, for when `mutex` is held by
    /// another request (caller holds `mutex`).
    fn publish(s: *Session) void {
        s.listed_version.store(s.version, .monotonic);
        s.listed_size.store(s.bytes.len, .monotonic);
    }

    fn destroy(s: *Session, gpa: Allocator) void {
        if (s.budget) |b| _ = b.used.fetchSub(s.held, .monotonic);
        s.dropCache();
        s.images.deinit(gpa);
        for (s.undo.items) |snap| snap.free(gpa);
        for (s.redo.items) |snap| snap.free(gpa);
        s.endScripts();
        s.setMoved(null);
        s.undo.deinit(gpa);
        s.redo.deinit(gpa);
        gpa.free(s.bytes);
        if (s.opened_signatures) |j| gpa.free(j);
        if (s.opened_original) |o| {
            std.crypto.secureZero(u8, o);
            gpa.free(o);
        }
        if (s.scripts) |x| x.destroy();
        s.fragments.deinit(gpa);
        gpa.free(s.name);
        gpa.destroy(s);
    }
};

pub const Blob = struct {
    id: [12]u8,
    name: []u8,
    bytes: []u8,
};

pub const Store = struct {
    gpa: Allocator,
    io: Io,
    mutex: Io.Mutex = .init,
    /// Insertion-ordered: listing shows documents in the order they were opened.
    sessions: std.ArrayList(*Session) = .empty,
    blobs: std.ArrayList(*Blob) = .empty,
    /// Memory the form scripts of all documents may take at once.
    scripts_total: usize = default_scripts_total,
    /// Memory all documents may take together.
    budget: Budget = .{},
    /// Trusted roots for signature reports, loaded on first use.
    roots: ?pdf.signature.Roots = null,
    /// serve --fragments DIR: where the XFA forms of uploaded documents
    /// read their template fragments.
    fragments_root: ?[]const u8 = null,
    /// serve --online-private: online checks and time-stamping authorities
    /// may use hosts that are not public, and other ports.
    online_private: bool = false,
    roots_mutex: Io.Mutex = .init,

    pub fn init(gpa: Allocator, io: Io) Store {
        return .{ .gpa = gpa, .io = io };
    }

    pub fn deinit(st: *Store) void {
        for (st.sessions.items) |s| s.destroy(st.gpa);
        st.sessions.deinit(st.gpa);
        for (st.blobs.items) |b| freeBlob(st.gpa, b);
        st.blobs.deinit(st.gpa);
        if (st.roots) |*r| r.deinit(st.gpa);
    }

    /// The system's trusted root certificates.
    pub fn trustRoots(st: *Store) *const pdf.signature.Roots {
        st.roots_mutex.lockUncancelable(st.io);
        defer st.roots_mutex.unlock(st.io);
        if (st.roots == null) {
            var unused: []const u8 = "";
            st.roots = pdf.signature.Roots.load(st.gpa, st.io, true, &.{}, &unused) catch
                .{ .problem = "the system's trusted certificates could not be read" };
        }
        return &st.roots.?;
    }

    /// The signature report (JSON, owned by `alloc`) of `doc`, which was
    /// opened from `file`. With `online`, revocation is also checked with
    /// the CAs (network requests).
    pub fn signatureReport(st: *Store, alloc: Allocator, doc: *pdf.Document, file: []const u8, note: ?[]const u8, online: ?*pdf.revocation.Online) ![]u8 {
        var arena: std.heap.ArenaAllocator = .init(st.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var opts = st.trustRoots().options();
        opts.now = std.Io.Timestamp.now(st.io, .real).toSeconds();
        opts.online = online;
        const sigs = try pdf.signature.verify(doc, a, file, opts);
        var out: std.Io.Writer.Allocating = .init(alloc);
        errdefer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try pdf.signature.writeJson(&jw, a, sigs, note);
        return out.toOwnedSlice();
    }

    fn newId(st: *Store) [12]u8 {
        var raw: [6]u8 = undefined;
        st.io.random(&raw);
        return std.fmt.bytesToHex(raw, .lower);
    }

    pub const OpenError = error{ IncorrectPassword, UnsupportedEncryption, NotAPdf, InvalidPdf, OutOfMemory, TooManyDocuments, DocumentMemoryFull };

    /// Validate `bytes` as a PDF and register a new session. Always takes
    /// ownership of `bytes` (gpa), also on error. Encrypted input is decrypted
    /// with `password` and stored unencrypted (the browser never needs it).
    /// The caller holds a reference to the new session: `release` it (another
    /// request may close the document as soon as it is listed). A document
    /// opened with a password is decrypted in memory that is cleared when
    /// it is freed (its keys are derived from the password). `name` is
    /// made valid UTF-8.
    pub fn open(st: *Store, name: []const u8, bytes: []u8, password: []const u8) OpenError!*Session {
        const gpa = st.gpa;
        if (!st.budget.fits(bytes.len)) {
            gpa.free(bytes);
            return error.DocumentMemoryFull;
        }
        var zeroing: secret.ZeroingAllocator = .{ .parent = gpa };
        const doc_alloc = if (password.len > 0) zeroing.allocator() else gpa;
        var owned = bytes;
        errdefer gpa.free(owned);
        var opened_signatures: ?[]u8 = null;
        errdefer if (opened_signatures) |j| gpa.free(j);
        var original: ?[]u8 = null;
        errdefer if (original) |o| gpa.free(o);
        var needs_password = false;
        var pages: usize = 0;
        {
            const d = pdf.Document.open(doc_alloc, owned, .{ .borrow = true, .password = password }) catch |err| return switch (err) {
                error.IncorrectPassword => error.IncorrectPassword,
                error.UnsupportedEncryption => error.UnsupportedEncryption,
                error.NotAPdf => error.NotAPdf,
                error.OutOfMemory => error.OutOfMemory,
                else => error.InvalidPdf,
            };
            defer d.deinit();
            pages = d.pageCount() catch return error.InvalidPdf;
            if (d.isEncrypted()) {
                if (pdf.signature.anySigned(d) catch false) {
                    opened_signatures = st.signatureReport(gpa, d, owned, "checked on the encrypted file as opened; " ++
                        "the editor works on a decrypted copy, which is not signed", null) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => null,
                    };
                }
                const plain = pdf.writer.saveToBytes(d, gpa, .{}) catch |err| return switch (err) {
                    error.OutOfMemory => error.OutOfMemory,
                    else => error.InvalidPdf,
                };
                if (opened_signatures != null) {
                    // Kept for online checks of the signatures as opened.
                    original = owned;
                    needs_password = password.len > 0 and !opensWithoutPassword(gpa, owned);
                } else gpa.free(owned);
                owned = plain;
            }
        }

        const s = try gpa.create(Session);
        errdefer gpa.destroy(s);
        const name_copy = try validUtf8(gpa, if (name.len == 0) "document.pdf" else name);
        errdefer gpa.free(name_copy);
        // The store's reference and the caller's.
        s.* = .{
            .id = st.newId(),
            .name = name_copy,
            .bytes = owned,
            .refs = 2,
            .opened_signatures = opened_signatures,
            .opened_original = original,
            .opened_needs_password = needs_password,
        };
        errdefer s.fragments.deinit(gpa);
        try s.fragments.setPlace(gpa, st.io, st.fragments_root, "");
        s.listed_pages.store(pages, .monotonic);

        st.mutex.lockUncancelable(st.io);
        defer st.mutex.unlock(st.io);
        if (st.sessions.items.len >= max_docs) return error.TooManyDocuments;
        if (!st.budget.fits(s.memory())) return error.DocumentMemoryFull;
        try st.sessions.append(gpa, s);
        s.budget = &st.budget;
        s.settle();
        return s;
    }

    /// Keep the memory of all documents' form scripts within
    /// scripts_total: first drop the oldest states undo keeps (of any
    /// document; the steps that kept them say so when undone), then the
    /// contexts of the documents whose scripts ran least recently (never
    /// `keep`'s, nor one in use: the other sessions' locks are only
    /// tried). A context is made again when its document needs it, with
    /// its scripts' state, and its reply says so. Caller holds
    /// `keep.mutex` (sessions are locked after the store, never waited
    /// for).
    pub fn trimScripts(st: *Store, keep: *Session) void {
        st.mutex.lockUncancelable(st.io);
        defer st.mutex.unlock(st.io);
        var total: usize = 0;
        for (st.sessions.items) |s| total += s.script_bytes.load(.monotonic);
        if (total <= st.scripts_total) return;
        // The oldest states first, whichever document keeps them.
        var busy: [max_docs]bool = @splat(false);
        while (total > st.scripts_total) {
            var pick: ?usize = null;
            for (st.sessions.items, 0..) |s, n| {
                const o = s.oldest_state.load(.monotonic);
                if (o == 0 or n >= busy.len or busy[n]) continue;
                if (pick == null or o < st.sessions.items[pick.?].oldest_state.load(.monotonic)) pick = n;
            }
            const n = pick orelse break;
            const s = st.sessions.items[n];
            if (s != keep and !s.mutex.tryLock()) {
                busy[n] = true;
                continue;
            }
            defer if (s != keep) s.mutex.unlock(st.io);
            const before = s.script_bytes.load(.monotonic);
            if (!s.dropOldestState()) {
                busy[n] = true;
                continue;
            }
            total = total - @min(total, before) + s.script_bytes.load(.monotonic);
        }
        if (total <= st.scripts_total) return;
        var others: [max_docs]*Session = undefined;
        var n: usize = 0;
        for (st.sessions.items) |s| {
            if (s == keep or s.script_bytes.load(.monotonic) == 0 or n == others.len) continue;
            others[n] = s;
            n += 1;
        }
        std.mem.sort(*Session, others[0..n], {}, struct {
            fn lt(_: void, x: *Session, y: *Session) bool {
                return x.script_used.load(.monotonic) < y.script_used.load(.monotonic);
            }
        }.lt);
        for (others[0..n]) |s| {
            if (total <= st.scripts_total) break;
            if (!s.mutex.tryLock()) continue;
            defer s.mutex.unlock(st.io);
            if (s.scripts == null) continue;
            total -|= s.script_bytes.load(.monotonic);
            s.scripts.?.evict();
            s.countScripts();
            total += s.script_bytes.load(.monotonic);
        }
    }

    fn opensWithoutPassword(gpa: Allocator, bytes: []const u8) bool {
        const d = pdf.Document.open(gpa, bytes, .{ .borrow = true, .password = "" }) catch return false;
        d.deinit();
        return true;
    }

    /// Look up a session and take a reference; pair with `release`.
    pub fn acquire(st: *Store, id: []const u8) ?*Session {
        st.mutex.lockUncancelable(st.io);
        defer st.mutex.unlock(st.io);
        for (st.sessions.items) |s| {
            if (std.mem.eql(u8, &s.id, id)) {
                s.refs += 1;
                return s;
            }
        }
        return null;
    }

    pub fn release(st: *Store, s: *Session) void {
        st.mutex.lockUncancelable(st.io);
        s.refs -= 1;
        const dead = s.refs == 0;
        st.mutex.unlock(st.io);
        if (dead) s.destroy(st.gpa);
    }

    /// Remove a session from the store; it is freed once the last user releases it.
    pub fn remove(st: *Store, id: []const u8) bool {
        st.mutex.lockUncancelable(st.io);
        var found: ?*Session = null;
        for (st.sessions.items, 0..) |s, i| {
            if (std.mem.eql(u8, &s.id, id)) {
                found = s;
                _ = st.sessions.orderedRemove(i);
                break;
            }
        }
        st.mutex.unlock(st.io);
        const s = found orelse return false;
        st.release(s); // the store's own reference
        return true;
    }

    /// Snapshot of the live sessions (each acquired; release them all).
    pub fn list(st: *Store, alloc: Allocator) ![]*Session {
        st.mutex.lockUncancelable(st.io);
        defer st.mutex.unlock(st.io);
        const out = try alloc.dupe(*Session, st.sessions.items);
        for (out) |s| s.refs += 1;
        return out;
    }

    /// Keep an uploaded resource. Always takes ownership of `bytes` (gpa).
    /// Returns the blob id.
    pub fn putBlob(st: *Store, name: []const u8, bytes: []u8) ![12]u8 {
        const gpa = st.gpa;
        errdefer gpa.free(bytes);
        const b = try gpa.create(Blob);
        errdefer gpa.destroy(b);
        b.* = .{ .id = st.newId(), .name = try gpa.dupe(u8, name), .bytes = bytes };
        errdefer gpa.free(b.name);
        const id = b.id;

        st.mutex.lockUncancelable(st.io);
        defer st.mutex.unlock(st.io);
        try st.blobs.append(gpa, b);
        var total: usize = 0;
        for (st.blobs.items) |x| total += x.bytes.len;
        while (st.blobs.items.len > 1 and (st.blobs.items.len > max_blobs or total > max_blob_bytes)) {
            const old = st.blobs.orderedRemove(0);
            total -= old.bytes.len;
            freeBlob(gpa, old);
        }
        return id;
    }

    /// Copy of a blob's bytes (allocated with `alloc`), or null if unknown/evicted.
    pub fn blobCopy(st: *Store, alloc: Allocator, id: []const u8) !?[]u8 {
        st.mutex.lockUncancelable(st.io);
        defer st.mutex.unlock(st.io);
        for (st.blobs.items) |b| {
            if (std.mem.eql(u8, &b.id, id)) return try alloc.dupe(u8, b.bytes);
        }
        return null;
    }

    fn freeBlob(gpa: Allocator, b: *Blob) void {
        gpa.free(b.bytes);
        gpa.free(b.name);
        gpa.destroy(b);
    }
};

/// `s` as valid UTF-8 (owned by `a`): each byte that does not start a
/// valid sequence becomes U+FFFD. Names from requests and file names are
/// written into JSON replies, where std.json writes invalid UTF-8 as an
/// array of numbers.
pub fn validUtf8(a: Allocator, s: []const u8) Allocator.Error![]u8 {
    if (std.unicode.utf8ValidateSlice(s)) return a.dupe(u8, s);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    while (i < s.len) {
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 0;
        if (n > 0 and i + n <= s.len and std.unicode.utf8ValidateSlice(s[i .. i + n])) {
            try out.appendSlice(a, s[i .. i + n]);
            i += n;
        } else {
            try out.appendSlice(a, "\u{FFFD}");
            i += 1;
        }
    }
    return out.toOwnedSlice(a);
}

test validUtf8 {
    const a = std.testing.allocator;
    for ([_][2][]const u8{
        .{ "plain é.pdf", "plain é.pdf" },
        .{ "a\xffb.pdf", "a\u{FFFD}b.pdf" },
        .{ "\xc3", "\u{FFFD}" },
        .{ "\xed\xa0\x80x", "\u{FFFD}\u{FFFD}\u{FFFD}x" },
        .{ "\xe2\x82\xac\xe2\x82", "€\u{FFFD}\u{FFFD}" },
    }) |c| {
        const v = try validUtf8(a, c[0]);
        defer a.free(v);
        try std.testing.expectEqualStrings(c[1], v);
        try std.testing.expect(std.unicode.utf8ValidateSlice(v));
    }
}

test "session undo/redo bookkeeping" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var st: Store = .init(gpa, threaded.io());
    defer st.deinit();

    const bytes = try pdf.document.buildTestPdf(gpa, 2);
    const s = try st.open("t.pdf", bytes, "");
    defer st.release(s);
    try std.testing.expectEqual(@as(u32, 1), s.version);
    try s.commit(gpa, try gpa.dupe(u8, "v2"), "edit");
    try std.testing.expectEqualStrings("v2", s.bytes);
    try std.testing.expect(try s.undoStep(gpa));
    try std.testing.expect(std.mem.startsWith(u8, s.bytes, "%PDF-"));
    try std.testing.expectEqualStrings("edit", s.redoLabel().?);
    try std.testing.expect(try s.redoStep(gpa));
    try std.testing.expectEqualStrings("v2", s.bytes);
    try std.testing.expectEqual(@as(u32, 4), s.version);
    for (0..max_undo + 5) |_| try s.commit(gpa, try gpa.dupe(u8, "x"), "e");
    try std.testing.expectEqual(@as(usize, max_undo), s.undo.items.len);
}

test "the documents' budget drops undo steps, then refuses" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var st: Store = .init(gpa, threaded.io());
    defer st.deinit();

    const bytes = try pdf.document.buildTestPdf(gpa, 1);
    const size = bytes.len;
    st.budget.limit = 4 * size;
    const s = try st.open("t.pdf", bytes, "");
    try std.testing.expectEqual(size, st.budget.used.load(.monotonic));
    // Each edit keeps the previous state for undo, until the budget is
    // reached: then the oldest steps go.
    for (0..6) |_| {
        const next = try gpa.alloc(u8, size);
        @memset(next, 'x');
        try s.commit(gpa, next, "e");
        try std.testing.expect(st.budget.used.load(.monotonic) <= st.budget.limit);
    }
    try std.testing.expectEqual(@as(usize, 3), s.undo.items.len);
    // A state larger than the budget is refused, and the document is left
    // as it was.
    const huge = try gpa.alloc(u8, 5 * size);
    defer gpa.free(huge);
    try std.testing.expectError(error.DocumentMemoryFull, s.commit(gpa, huge, "big"));
    try std.testing.expectEqual(size, s.bytes.len);
    try std.testing.expectEqual(4 * size, st.budget.used.load(.monotonic));
    // Opening another document that does not fit is refused.
    try std.testing.expectError(error.DocumentMemoryFull, st.open("u.pdf", try pdf.document.buildTestPdf(gpa, 1), ""));
    // Closing gives the memory back.
    try std.testing.expect(st.remove(s.idSlice()));
    st.release(s);
    try std.testing.expectEqual(@as(usize, 0), st.budget.used.load(.monotonic));
}

test "the rewritten flag follows undo and redo" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var st: Store = .init(gpa, threaded.io());
    defer st.deinit();

    const s = try st.open("t.pdf", try pdf.document.buildTestPdf(gpa, 1), "");
    defer st.release(s);
    try s.commitEdit(gpa, try gpa.dupe(u8, "v2"), "a", true);
    try std.testing.expect(s.rewritten and !s.pristine);
    // A later incremental edit keeps it: the signatures stay broken.
    try s.commit(gpa, try gpa.dupe(u8, "v3"), "b");
    try std.testing.expect(s.rewritten);
    try std.testing.expect(try s.undoStep(gpa));
    try std.testing.expect(try s.undoStep(gpa));
    try std.testing.expect(!s.rewritten and s.pristine);
    try std.testing.expect(try s.redoStep(gpa));
    try std.testing.expect(s.rewritten and !s.pristine);
}

test "the changes of form scripts make one undo step, and their context goes with the session" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var st: Store = .init(gpa, threaded.io());
    defer st.deinit();

    const bytes = try pdf.document.buildTestPdf(gpa, 1);
    const s = try st.open("dir/t.pdf", bytes, "");
    defer st.release(s);
    _ = try s.formScripts(gpa);
    try s.commit(gpa, try gpa.dupe(u8, "edit"), "edit");
    try std.testing.expectEqual(@as(?[]u8, null), try s.commitScripted(gpa, try gpa.dupe(u8, "focus"), "Form scripts"));
    gpa.free((try s.commitScripted(gpa, try gpa.dupe(u8, "click"), "Form scripts")).?);
    try std.testing.expectEqual(@as(usize, 2), s.undo.items.len);
    try std.testing.expectEqualStrings("click", s.bytes);
    try std.testing.expect(try s.undoStep(gpa));
    try std.testing.expectEqualStrings("edit", s.bytes);
    // After an undo, scripts start a step of their own.
    try std.testing.expectEqual(@as(?[]u8, null), try s.commitScripted(gpa, try gpa.dupe(u8, "timer"), "Form scripts"));
    try std.testing.expectEqual(@as(usize, 2), s.undo.items.len);
}

test "the states undo keeps count towards the scripts' memory; the oldest are dropped first, and say so" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var st: Store = .init(gpa, threaded.io());
    defer st.deinit();
    st.scripts_total = 2500;

    const s = try st.open("t.pdf", try pdf.document.buildTestPdf(gpa, 1), "");
    defer st.release(s);
    _ = try s.formScripts(gpa);
    // Three edits, each kept with a state of 1000 bytes.
    for (0..3) |n| {
        const state = try gpa.create(pdf.acrojs.State);
        state.* = .{ .gpa = gpa, .arena = .init(gpa), .saved = .{ .complete = true }, .bytes = 1000, .serial = 100 + n };
        s.before = state;
        try s.commit(gpa, try gpa.dupe(u8, "edit"), "edit");
    }
    s.scriptsRan();
    try std.testing.expectEqual(@as(usize, 3000), s.script_bytes.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 100), s.oldest_state.load(.monotonic));
    st.trimScripts(s);
    try std.testing.expectEqual(@as(usize, 2000), s.script_bytes.load(.monotonic));
    try std.testing.expect(s.undo.items[0].scripts == null and s.undo.items[0].scripts_dropped);
    try std.testing.expect(s.undo.items[1].scripts != null);
    // Undone back to the first edit: the step that lost its state says so.
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    for (0..2) |_| {
        _ = try s.undoStep(gpa);
        try std.testing.expectEqual(@as(usize, 0), (try s.restoreScripts(arena.allocator())).notes.len);
    }
    _ = try s.undoStep(gpa);
    const r = try s.restoreScripts(arena.allocator());
    try std.testing.expectEqual(@as(usize, 1), r.notes.len);
    try std.testing.expect(std.mem.indexOf(u8, r.notes[0], "dropped") != null);
}

test "undoing a page content edit restores the original bytes" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var st: Store = .init(gpa, threaded.io());
    defer st.deinit();

    const s = try st.open("t.pdf", try pdf.document.buildTestPdf(gpa, 2), "");
    defer st.release(s);
    const original = try gpa.dupe(u8, s.bytes);
    defer gpa.free(original);

    const doc = try s.doc(gpa);
    {
        const p = try pdf.pagecontent.analyze(gpa, doc, 0);
        defer p.deinit();
        _ = try pdf.pagecontent.setText(p, "l0", "Edited", .{});
    }
    {
        const p = try pdf.pagecontent.analyze(gpa, doc, 1);
        defer p.deinit();
        try pdf.pagecontent.delete(p, &.{"o0"});
    }
    try s.commit(gpa, try pdf.writer.saveToBytes(doc, gpa, .{}), "Edit text");
    const edited = try gpa.dupe(u8, s.bytes);
    defer gpa.free(edited);
    {
        const p = try pdf.pagecontent.analyze(gpa, try s.doc(gpa), 0);
        defer p.deinit();
        try std.testing.expectEqualStrings("Edited", p.lines[0].text);
        const q = try pdf.pagecontent.analyze(gpa, try s.doc(gpa), 1);
        defer q.deinit();
        try std.testing.expectEqual(@as(usize, 0), q.objects.len);
    }

    try std.testing.expect(try s.undoStep(gpa));
    try std.testing.expectEqualSlices(u8, original, s.bytes);
    try std.testing.expect(try s.redoStep(gpa));
    try std.testing.expectEqualSlices(u8, edited, s.bytes);
}

test "open documents are limited" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var st: Store = .init(gpa, threaded.io());
    defer st.deinit();

    for (0..max_docs) |_| st.release(try st.open("t.pdf", try pdf.document.buildTestPdf(gpa, 1), ""));
    try std.testing.expectError(error.TooManyDocuments, st.open("t.pdf", try pdf.document.buildTestPdf(gpa, 1), ""));
    const id = st.sessions.items[0].id;
    try std.testing.expect(st.remove(&id));
    st.release(try st.open("t.pdf", try pdf.document.buildTestPdf(gpa, 1), ""));
}

test "uploaded fragment files: by path from the document, then by name; bounded" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var st: Store = .init(gpa, threaded.io());
    defer st.deinit();
    const s = try st.open("t.pdf", try pdf.document.buildTestPdf(gpa, 1), "");
    defer st.release(s);
    const f = &s.fragments;
    try f.put(gpa, "fragments/lib.xdp", try gpa.dupe(u8, "lib"));
    try f.put(gpa, "../up.xdp", try gpa.dupe(u8, "up"));
    try f.put(gpa, "fragments/lib.xdp", try gpa.dupe(u8, "lib2"));
    try std.testing.expectEqual(@as(usize, 2), f.uploads.items.len);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const read = f.iface.readFn;
    // A nested reference (from fragments/parts/x.xdp) by its path, one
    // that leaves the root by name.
    try std.testing.expectEqualStrings("lib2", try read(f, a, .{ .path = "fragments/lib.xdp", .written = "../lib.xdp", .limit = 100 }));
    try std.testing.expectEqualStrings("up", try read(f, a, .{ .path = null, .written = "../up.xdp", .limit = 100 }));
    try std.testing.expectError(error.TooLarge, read(f, a, .{ .path = null, .written = "../up.xdp", .limit = 1 }));
    try std.testing.expectError(error.NotFound, read(f, a, .{ .path = "other.xdp", .written = "other.xdp", .limit = 100 }));
    try std.testing.expectError(error.TooLarge, f.put(gpa, "big.xdp", try gpa.alloc(u8, max_fragment_bytes + 1)));
    for (2..max_fragment_files) |i| try f.put(gpa, try std.fmt.allocPrint(a, "f{d}.xdp", .{i}), try gpa.dupe(u8, "x"));
    try std.testing.expectError(error.TooMany, f.put(gpa, "one-more.xdp", try gpa.dupe(u8, "x")));
}

test "the parsed document is parsed again once it has decoded a lot" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var st: Store = .init(gpa, threaded.io());
    defer st.deinit();
    const s = try st.open("t.pdf", try pdf.document.buildTestPdf(gpa, 2), "");
    defer st.release(s);

    const d = try s.doc(gpa);
    d.decoded_bytes = max_cached_decoded - 1;
    try std.testing.expectEqual(d, try s.doc(gpa));
    d.decoded_bytes = max_cached_decoded;
    const again = try s.doc(gpa);
    try std.testing.expectEqual(@as(u64, 0), again.decoded_bytes);
    try std.testing.expectEqual(@as(usize, 2), try again.pageCount());
}
