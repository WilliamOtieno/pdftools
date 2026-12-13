//! Prototypes of an XFA template (XFA 3.3, "Prototypes"): an element with
//! `use` or `usehref` takes what it does not say itself from another
//! element of the same class, its prototype.
//!
//!   use="#id"                  the element with that id
//!   use="som"                  a SOM expression ($template.form1.#proto.x,
//!                              or a name found from the element's
//!                              ancestors)
//!   usehref="#id", ".#id"      the element with that id
//!   usehref="#som(expr)"       a SOM expression, as for use
//!   usehref=".#som(expr)"
//!   usehref="lib.xdp#id"       the element with that id in fragment file
//!   usehref="lib.xdp#som(expr)" lib.xdp, or a SOM expression from its
//!                              template ($template.#subform.Address)
//!
//! The element gets the prototype's attributes it lacks, and its
//! children: a property it lacks (font, border, caption ...) is copied, a
//! property it has inherits from the prototype's in turn, and repeating
//! children (fields, draws, subforms, events, edges, items ...) are added
//! after its own, as PDF.js does. A prototype may itself use another; a
//! cycle stops the chain, and a prototype that holds the element using
//! it is left out.
//!
//! Fragment files are local files only, never URLs, read through the
//! `Fragments` the caller gives (pdf.Document.xfa_fragments): the CLI and
//! the editor read them under a directory, the fragment root (the PDF's
//! own directory, or --fragments DIR), and the editor also takes uploaded
//! ones. `resolvePath` turns the path a usehref writes into a path under
//! the root: relative to the directory of the file that holds the
//! reference (the form's, `Fragments.base`, or the fragment file's own),
//! percent-decoded, with `.` and `..` resolved; URIs (http:, file:,
//! //host), absolute paths, drives, shares and empty paths are refused,
//! and a path that leaves the root reaches only uploaded files. `readFile`
//! also checks the real path of the file it opens (links followed), so a
//! link under the root to a file outside it is refused (`link_outside`). A
//! fragment file is an XDP with a template, or a bare template; its
//! elements are found by id or by a SOM expression from its template, and
//! its own prototypes, in that file or in others, are applied there
//! first. At most `max_files` files of `max_file_bytes` each and
//! `max_total_bytes` in all are read, each once; a file that declares XML
//! entities is refused, by design (entities could grow it without bound
//! or reach other files). A reference to a file that cannot be used is
//! left out (the element keeps only what it says itself), and the file
//! is listed in `Result.missing`.
//!
//! `expand` works on a copy of the template, which the form's packets
//! never see (they are saved as they were).

const std = @import("std");
const xml = @import("xml.zig");

const Allocator = std.mem.Allocator;
const Node = xml.Node;

pub const Error = error{TooComplex} || Allocator.Error;

/// Most elements copied from prototypes in one template, beyond its own.
pub const max_copied = 200_000;
/// Most bytes of text and attributes (names and values) those copies and
/// the attributes inherited hold. Copies share the prototype's text in
/// memory, but a template written out again (xfa.inlineFragments) or
/// laid out holds each in full: 200,000 copies of an element with 60 KB
/// of text would be 12 GB written out. Real forms copy far less.
pub const max_copied_bytes: usize = 64 << 20;
const max_chain = 32;
const max_depth = 256;
/// Most nested applications of prototypes at once (each a prototype of an
/// element inside the last), and most attributes and children looked at
/// (also by SOM lookups, which look at the children of each ancestor).
const max_nesting = 512;
const max_work = 4_000_000;

/// What the caller's allocator has handed out, and the most it may: the
/// expansion stops with error.TooComplex past it (xfa.zig's form meter).
pub const Budget = struct {
    used: *const usize,
    max: usize,
};

// Fragment files.

/// Most fragment files one expansion reads.
pub const max_files = 64;
/// Most bytes of one fragment file, and of all the files one expansion
/// reads.
pub const max_file_bytes: usize = 8 << 20;
pub const max_total_bytes: usize = 32 << 20;
/// Most missing files listed.
pub const max_missing = 32;
/// Longest file path a usehref may give.
pub const max_path = 1024;
/// Most prototypes from other files being applied inside one another.
const max_file_nesting = 16;

/// Why a fragment file could not be used.
pub const Why = enum {
    /// Not a relative path to a file: a URI, an absolute path, a drive,
    /// a share, an empty path, a device name.
    refused,
    /// No such file under the fragment root, or no root.
    not_found,
    /// The path leaves the fragment root (and no file of that name was
    /// uploaded).
    outside,
    /// Larger than max_file_bytes, or than what is left of
    /// max_total_bytes.
    too_large,
    /// Not XML, not an XDP with a template nor a template, or it declares
    /// entities.
    invalid,
    /// The form uses more than max_files files.
    too_many,
    /// The file is a link (or under one) inside the fragment root that
    /// points outside it.
    link_outside,
};

/// `Outside`: the file's real path (links followed) is not under the
/// fragment root's.
pub const ReadError = error{ NotFound, TooLarge, Outside, OutOfMemory };

/// A fragment file asked of `Fragments.readFn`.
pub const File = struct {
    /// Its path under the fragment root (from `resolvePath`): checked and
    /// normalised, '/'-separated, without `.`, `..` or empty segments.
    /// null when the reference does not name a file under the root (its
    /// path leaves the root, or the file that holds it has no directory):
    /// only files kept by name (uploaded ones) can supply it.
    path: ?[]const u8,
    /// The path as the usehref writes it (trimmed): the name of the file
    /// for messages and for uploaded files.
    written: []const u8,
    /// Most bytes to return (error.TooLarge beyond).
    limit: usize,
};

/// Where the fragment files of a form come from.
pub const Fragments = struct {
    ctx: *anyopaque,
    /// The directory of the form under the fragment root ('/'-separated,
    /// "" for the root itself); null: the form has no directory (it was
    /// not opened from a file), so its relative paths reach only files
    /// kept by name.
    base: ?[]const u8 = "",
    /// The bytes of `file`, allocated from `a`.
    readFn: *const fn (ctx: *anyopaque, a: Allocator, file: File) ReadError![]const u8,
    /// Told of each file that cannot be used, once an expansion.
    missingFn: ?*const fn (ctx: *anyopaque, written: []const u8, why: Why) void = null,
};

/// An expanded template, and the fragment files it lacks (as written in
/// usehref, at most max_missing).
pub const Result = struct {
    template: *const Node,
    missing: []const []const u8 = &.{},
    /// Fragment files read and used.
    read: usize = 0,
};

/// `template` (the `<template>` element) with its prototypes applied: a
/// copy when it has any, else itself. Memory comes from `a`. Fragments in
/// other files are left out.
pub fn expand(a: Allocator, template: *const Node) Error!*const Node {
    return (try expandWith(a, template, null, null)).template;
}

/// `expand`, with fragment files from `fragments`, within `budget` (what
/// `a` hands out) when one is given.
pub fn expandWith(a: Allocator, template: *const Node, fragments: ?*const Fragments, budget: ?Budget) Error!Result {
    return expandAs(a, template, fragments, false, budget);
}

/// `expandWith`, for a viewer that reads only the template it is given
/// and measures nothing it need not (PDF.js's XFA layer fails on a field
/// it has to measure in a form that names no typeface): a field or draw
/// whose prototype is in a fragment file that cannot be read (or at a
/// URL) gets a fixed size where it has none, and its caption a reserve,
/// so that the rest of the form is laid out. (pdftools' own layout uses
/// `expandWith` and measures them.)
pub fn expandForView(a: Allocator, template: *const Node, fragments: ?*const Fragments) Error!Result {
    return expandAs(a, template, fragments, true, null);
}

fn expandAs(a: Allocator, template: *const Node, fragments: ?*const Fragments, for_view: bool, budget: ?Budget) Error!Result {
    if (!usesAny(template, 0)) return .{ .template = template };
    var x: Expander = .{ .a = a, .fragments = fragments, .for_view = for_view, .budget = budget };
    const copy = try x.clone(template, null, 0);
    const form = try a.create(Loaded);
    form.* = .{ .key = "", .dir = if (fragments) |f| f.base else null, .top = copy, .root = copy };
    try x.trees.append(a, form);
    try x.index(form, copy, 0);
    try x.walk(copy, 0);
    return .{ .template = copy, .missing = x.missing.items, .read = x.used };
}

fn usesAny(n: *const Node, depth: usize) bool {
    if (depth > max_depth or n.kind != .element) return false;
    if (refOf(n) != null) return true;
    for (n.children.items) |c| if (usesAny(c, depth + 1)) return true;
    return false;
}

/// A file prototypes come from: the form's template, or a fragment file.
const Loaded = struct {
    /// Its path under the root, or "\x00" and the written path for a file
    /// found by name only; "" for the form.
    key: []const u8,
    /// Its directory under the root; null when it has none.
    dir: ?[]const u8,
    /// The top of its tree (the template copy, or the XML document node).
    top: ?*const Node = null,
    /// Its template element.
    root: ?*Node = null,
    ids: std.StringHashMapUnmanaged(*Node) = .empty,
    /// The files its references name, by the path as written (trimmed):
    /// resolved and looked up once each.
    refs: std.StringHashMapUnmanaged(?*Loaded) = .empty,
    /// The file could not be used.
    failed: bool = false,
};

const Expander = struct {
    a: Allocator,
    fragments: ?*const Fragments = null,
    /// expandForView.
    for_view: bool = false,
    /// The caller's memory limit.
    budget: ?Budget = null,
    /// Elements whose prototypes are applied (or being applied).
    done: std.AutoHashMapUnmanaged(*const Node, void) = .empty,
    active: std.AutoHashMapUnmanaged(*const Node, void) = .empty,
    copied: usize = 0,
    /// Bytes of text and attributes copied or inherited (max_copied_bytes).
    copied_bytes: usize = 0,
    nesting: usize = 0,
    work: usize = 0,
    /// The form, then the fragment files read; and every file asked for
    /// by key (failed ones too).
    trees: std.ArrayList(*Loaded) = .empty,
    files: std.StringHashMapUnmanaged(*Loaded) = .empty,
    /// Files read, and their bytes.
    reads: usize = 0,
    /// Files read and used.
    used: usize = 0,
    total: usize = 0,
    /// Prototypes from other files whose elements get their own
    /// prototypes (true once they have), and how many are being expanded.
    expanded: std.AutoHashMapUnmanaged(*const Node, bool) = .empty,
    file_nesting: usize = 0,
    missing: std.ArrayList([]const u8) = .empty,
    missed: std.StringHashMapUnmanaged(void) = .empty,

    fn clone(x: *Expander, n: *const Node, parent: ?*Node, depth: usize) Error!*Node {
        if (depth > max_depth) return error.TooComplex;
        const c = try x.a.create(Node);
        c.* = n.*;
        c.parent = parent;
        c.attrs = .empty;
        try c.attrs.appendSlice(x.a, n.attrs.items);
        c.children = .empty;
        try c.children.ensureTotalCapacity(x.a, n.children.items.len);
        for (n.children.items) |ch| c.children.appendAssumeCapacity(try x.clone(ch, c, depth + 1));
        return c;
    }

    /// Note the ids of `file` under `n`.
    fn index(x: *Expander, file: *Loaded, n: *Node, depth: usize) Error!void {
        if (depth > max_depth) return error.TooComplex;
        if (n.kind != .element) return;
        if (n.attr("id")) |id| if (id.len > 0) {
            const gop = try file.ids.getOrPut(x.a, id);
            if (!gop.found_existing) gop.value_ptr.* = n;
        };
        for (n.children.items) |c| try x.index(file, c, depth + 1);
    }

    fn walk(x: *Expander, n: *Node, depth: usize) Error!void {
        if (depth > max_depth) return error.TooComplex;
        if (n.kind != .element) return;
        try x.apply(n, 0);
        // Children copied in are walked too (their own `use`).
        var i: usize = 0;
        while (i < n.children.items.len) : (i += 1) try x.walk(n.children.items[i], depth + 1);
    }

    /// Apply the prototype chain of `n`. Its use and usehref are then
    /// dropped, so that copies of it do not apply them again.
    fn apply(x: *Expander, n: *Node, chain: usize) Error!void {
        if (x.done.contains(n)) return;
        const ref = refOf(n) orelse return;
        if (chain > max_chain or x.active.contains(n)) return;
        x.nesting += 1;
        defer x.nesting -= 1;
        if (x.nesting > max_nesting) return error.TooComplex;
        try x.checkBudget();
        try x.active.put(x.a, n, {});
        defer _ = x.active.remove(n);
        defer dropRefs(n);
        try x.done.put(x.a, n, {});
        const proto = (try x.resolve(n, ref)) orelse {
            // Sized before it is copied anywhere, so that copies are too.
            if (x.for_view and (ref == .file or ref == .external)) try x.giveSize(n);
            return;
        };
        // A prototype that holds the element would hold its copies, and
        // theirs: left out.
        if (proto == n or !std.mem.eql(u8, proto.localName(), n.localName()) or holds(proto, n)) return;
        // The prototype first gets its own prototypes.
        try x.apply(proto, chain + 1);
        // One from another file: its elements too, in that file, before
        // they are copied here.
        if (x.fileOf(proto) != x.fileOf(n)) {
            const ready = try x.expandIn(proto);
            if (!ready) return;
        }
        try x.inherit(n, proto, 0);
    }

    /// Apply the prototypes of the elements under `proto`, a prototype
    /// from another file, in its file; false when that nests too deeply,
    /// or `proto` is being expanded already (a cycle across files).
    fn expandIn(x: *Expander, proto: *Node) Error!bool {
        if (x.expanded.get(proto)) |finished| return finished;
        if (x.file_nesting >= max_file_nesting) return false;
        try x.expanded.put(x.a, proto, false);
        x.file_nesting += 1;
        defer x.file_nesting -= 1;
        var i: usize = 0;
        while (i < proto.children.items.len) : (i += 1) try x.walk(proto.children.items[i], 1);
        try x.expanded.put(x.a, proto, true);
        return true;
    }

    /// For expandForView: a size where field or draw `n` has none, and
    /// room for its caption.
    fn giveSize(x: *Expander, n: *Node) Error!void {
        const local = n.localName();
        if (!std.mem.eql(u8, local, "field") and !std.mem.eql(u8, local, "draw")) return;
        if (n.attr("w") == null) try n.setAttr(x.a, "w", "50mm");
        if (n.attr("h") == null) try n.setAttr(x.a, "h", "9mm");
        for (n.children.items) |c| if (c.kind == .element and std.mem.eql(u8, c.localName(), "caption") and c.attr("reserve") == null) {
            const placement = c.attr("placement") orelse "left";
            const across = std.mem.eql(u8, placement, "top") or std.mem.eql(u8, placement, "bottom");
            try c.setAttr(x.a, "reserve", if (across) "5mm" else "20mm");
        };
    }

    /// Give `n` what it lacks of `proto`.
    fn inherit(x: *Expander, n: *Node, proto: *const Node, depth: usize) Error!void {
        if (depth > max_depth) return error.TooComplex;
        try x.spend(proto.attrs.items.len * (n.attrs.items.len + 1) + proto.children.items.len * (n.children.items.len + 1));
        n.raw = null;
        for (proto.attrs.items) |at| {
            const local = localPart(at.name);
            if (std.mem.eql(u8, local, "id") or std.mem.eql(u8, local, "use") or std.mem.eql(u8, local, "usehref")) continue;
            if (n.attr(at.name) == null) {
                try x.copiedBytes(at.name.len + at.value.len);
                try n.attrs.append(x.a, .{ .name = at.name, .value = at.value });
            }
        }
        // Text: an element that has none takes the prototype's.
        if (!hasContent(n) and hasContent(proto)) {
            for (proto.children.items) |c| if (c.kind == .text or c.kind == .cdata) {
                try n.children.append(x.a, try x.copy(c, n));
            };
        }
        const own_count = n.children.items.len;
        for (proto.children.items) |pc| {
            if (pc.kind != .element) continue;
            const local = pc.localName();
            if (repeats(local)) {
                try n.children.append(x.a, try x.copy(pc, n));
                continue;
            }
            // A property: inherited by the element's own, else copied,
            // unless the element has another of the same choice.
            var own: ?*Node = null;
            for (n.children.items[0..own_count]) |c| if (c.kind == .element and std.mem.eql(u8, c.localName(), local)) {
                own = c;
                break;
            };
            if (own) |o| {
                if (refOf(o) != null) try x.apply(o, 0);
                try x.inherit(o, pc, depth + 1);
            } else if (!hasChoice(n.children.items[0..own_count], n.localName(), local)) {
                try n.children.append(x.a, try x.copy(pc, n));
            }
        }
    }

    fn copy(x: *Expander, n: *const Node, parent: *Node) Error!*Node {
        const size = measure(n, 0);
        x.copied += size.nodes;
        if (x.copied > max_copied) return error.TooComplex;
        try x.copiedBytes(size.bytes);
        try x.checkBudget();
        return x.clone(n, parent, 0);
    }

    fn copiedBytes(x: *Expander, n: usize) Error!void {
        x.copied_bytes +|= n;
        if (x.copied_bytes > max_copied_bytes) return error.TooComplex;
    }

    /// Against max_work: attributes and children looked at.
    fn spend(x: *Expander, n: usize) Error!void {
        x.work +|= n;
        if (x.work > max_work) return error.TooComplex;
    }

    /// The caller's memory limit.
    fn checkBudget(x: *const Expander) Error!void {
        if (x.budget) |b| if (b.used.* > b.max) return error.TooComplex;
    }

    /// The file `n` is in: the form, or a fragment file.
    fn fileOf(x: *Expander, n: *const Node) *Loaded {
        var top = n;
        while (top.parent) |p| top = p;
        for (x.trees.items) |f| if (f.top) |t| if (t == top) return f;
        return x.trees.items[0];
    }

    fn resolve(x: *Expander, n: *const Node, ref: Ref) Error!?*Node {
        const file = x.fileOf(n);
        return switch (ref) {
            .id => |id| file.ids.get(id),
            .som => |expr| try x.som(file, n, expr),
            .file => |r| {
                const f = (try x.load(file, r.file)) orelse return null;
                return switch (r.target) {
                    .id => |id| f.ids.get(id),
                    .som => |expr| try x.fromRoot(f.root.?, expr),
                };
            },
            .external => null,
        };
    }

    /// A template SOM expression: absolute ($template...., xfa.template....)
    /// or found from the ancestors of `n`.
    fn som(x: *Expander, file: *const Loaded, n: *const Node, expr0: []const u8) Error!?*Node {
        var expr = std.mem.trim(u8, expr0, " \t\r\n");
        if (stripTemplate(&expr)) return x.path(file.root.?, expr);
        // From the nearest ancestor where the first step names a child.
        var up = n.parent;
        while (up) |u| : (up = u.parent) if (try x.path(u, expr)) |hit| return hit;
        return null;
    }

    /// Follow a SOM expression from the template of a fragment file:
    /// `$template.` or `xfa.template.` may come first.
    fn fromRoot(x: *Expander, root: *Node, expr0: []const u8) Error!?*Node {
        var expr = std.mem.trim(u8, expr0, " \t\r\n");
        _ = stripTemplate(&expr);
        if (expr.len == 0) return null;
        return x.path(root, expr);
    }

    /// Follow the steps of `expr` down from `from`; the children looked
    /// at count against max_work (siblings that each look a name up
    /// among all of them would otherwise take quadratic time).
    fn path(x: *Expander, from: *Node, expr: []const u8) Error!?*Node {
        var cur = from;
        var it = std.mem.splitScalar(u8, expr, '.');
        var steps: usize = 0;
        while (it.next()) |step0| {
            steps += 1;
            if (steps > max_depth) return null;
            var step = step0;
            var want: usize = 0;
            if (std.mem.indexOfScalar(u8, step, '[')) |b| {
                const e = std.mem.indexOfScalarPos(u8, step, b, ']') orelse return null;
                want = std.fmt.parseInt(usize, std.mem.trim(u8, step[b + 1 .. e], " "), 10) catch return null;
                step = step[0..b];
            }
            if (step.len == 0) return null;
            var seen: usize = 0;
            var next: ?*Node = null;
            var looked: usize = 0;
            for (cur.children.items) |c| {
                looked += 1;
                if (c.kind != .element) continue;
                const hit = if (step[0] == '#') std.mem.eql(u8, c.localName(), step[1..]) else std.mem.eql(u8, c.attr("name") orelse "", step);
                if (!hit) continue;
                if (seen == want) {
                    next = c;
                    break;
                }
                seen += 1;
            }
            try x.spend(looked + 1);
            cur = next orelse return null;
        }
        return if (cur == from) null else cur;
    }

    /// The fragment file `written` names from `from`, read and parsed
    /// once; null (and noted as missing) when it cannot be used. Each
    /// path a file writes is resolved once (copies of an element share
    /// its usehref).
    fn load(x: *Expander, from: *Loaded, written0: []const u8) Error!?*Loaded {
        const written = std.mem.trim(u8, written0, " \t\r\n");
        if (written.len == 0 or written.len > max_path) {
            try x.miss(written, .refused);
            return null;
        }
        if (from.refs.get(written)) |known| return known;
        try x.checkBudget();
        const f = try x.loadNew(from, written);
        try from.refs.put(x.a, written, f);
        return f;
    }

    fn loadNew(x: *Expander, from: *const Loaded, written: []const u8) Error!?*Loaded {
        const where = resolvePath(x.a, from.dir, written) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Refused => {
                try x.miss(written, .refused);
                return null;
            },
        };
        const key = where orelse try std.mem.concat(x.a, u8, &.{ "\x00", written });
        const gop = try x.files.getOrPut(x.a, key);
        if (gop.found_existing) return if (gop.value_ptr.*.failed) null else gop.value_ptr.*;
        const f = try x.a.create(Loaded);
        f.* = .{ .key = key, .dir = if (where) |p| dirOf(p) else null, .failed = true };
        gop.value_ptr.* = f;
        const frags = x.fragments orelse {
            try x.miss(written, .not_found);
            return null;
        };
        if (x.reads >= max_files) {
            try x.miss(written, .too_many);
            return null;
        }
        x.reads += 1;
        const limit = @min(max_file_bytes, max_total_bytes - x.total);
        const bytes = frags.readFn(frags.ctx, x.a, .{ .path = where, .written = written, .limit = limit }) catch |err| {
            try x.miss(written, switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.NotFound => if (where == null and from.dir != null) .outside else .not_found,
                error.TooLarge => .too_large,
                error.Outside => .link_outside,
            });
            return null;
        };
        if (bytes.len > limit) {
            try x.miss(written, .too_large);
            return null;
        }
        x.total += bytes.len;
        const parsed = (try parseFragment(x.a, bytes)) orelse {
            try x.miss(written, .invalid);
            return null;
        };
        f.top = parsed.top;
        f.root = parsed.root;
        f.failed = false;
        x.used += 1;
        try indexAll(x.a, f, parsed.element, 0);
        try x.trees.append(x.a, f);
        return f;
    }

    /// Note a file that cannot be used (once).
    fn miss(x: *Expander, written: []const u8, why: Why) Error!void {
        if (x.missing.items.len >= max_missing) return;
        const name = try printable(x.a, written);
        const gop = try x.missed.getOrPut(x.a, name);
        if (gop.found_existing) return;
        try x.missing.append(x.a, name);
        if (x.fragments) |f| if (f.missingFn) |tell| tell(f.ctx, name, why);
    }
};

/// `written` as a name to show: valid UTF-8 (other bytes become '?'), at
/// most max_path bytes.
fn printable(a: Allocator, written: []const u8) Allocator.Error![]const u8 {
    var end = @min(written.len, max_path);
    while (end > 0 and end < written.len and written[end] & 0xC0 == 0x80) end -= 1;
    const name = written[0..end];
    if (std.unicode.utf8ValidateSlice(name)) return name;
    const out = try a.dupe(u8, name);
    for (out) |*c| if (c.* >= 0x80) {
        c.* = '?';
    };
    return out;
}

/// Whether `n` is inside `p`.
fn holds(p: *const Node, n: *const Node) bool {
    var up = n.parent;
    while (up) |u| : (up = u.parent) if (u == p) return true;
    return false;
}

/// Note the ids of a fragment file (any element), not deeper than
/// max_depth.
fn indexAll(a: Allocator, file: *Loaded, n: *Node, depth: usize) Allocator.Error!void {
    if (depth > max_depth or n.kind != .element) return;
    if (n.attr("id")) |id| if (id.len > 0) {
        const gop = try file.ids.getOrPut(a, id);
        if (!gop.found_existing) gop.value_ptr.* = n;
    };
    for (n.children.items) |c| try indexAll(a, file, c, depth + 1);
}

const Parsed = struct {
    /// The document node, its first element, and the template.
    top: *const Node,
    element: *Node,
    root: *Node,
};

/// A fragment file: an XDP with a template, or a template; null when it
/// is not one (or declares entities, whose expansion is not bounded by
/// its size).
fn parseFragment(a: Allocator, bytes: []const u8) Allocator.Error!?Parsed {
    const entity = "<!ENTITY";
    const le = "<\x00!\x00E\x00N\x00T\x00I\x00T\x00Y\x00";
    const be = "\x00<\x00!\x00E\x00N\x00T\x00I\x00T\x00Y";
    for ([_][]const u8{ entity, le, be }) |p| if (std.mem.indexOf(u8, bytes, p) != null) return null;
    const d = xml.parse(a, bytes) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
    const el = d.root() orelse return null;
    const root = if (std.mem.eql(u8, el.localName(), "template"))
        el
    else if (std.mem.eql(u8, el.localName(), "xdp"))
        el.child("template") orelse return null
    else
        return null;
    return .{ .top = d.node, .element = el, .root = root };
}

/// Whether `bytes` can be a fragment file (an XDP with a template, or a
/// template, without entity declarations). `a` should be an arena.
pub fn isFragment(a: Allocator, bytes: []const u8) Allocator.Error!bool {
    return (try parseFragment(a, bytes)) != null;
}

/// Take `$template` or `xfa.template` (and the dot after it) off the
/// front of `expr`; whether there was one.
fn stripTemplate(expr: *[]const u8) bool {
    for ([_][]const u8{ "$template", "xfa.template" }) |p| if (std.mem.startsWith(u8, expr.*, p)) {
        expr.* = expr.*[p.len..];
        if (expr.len > 0 and expr.*[0] == '.') expr.* = expr.*[1..];
        return true;
    };
    return false;
}

pub const PathError = error{ Refused, OutOfMemory };

/// The path under the fragment root of the file a usehref names
/// (`written`, the part before '#'), from a file in directory `dir` under
/// the root ('/'-separated; "" for the root; null when it has none).
/// Percent escapes are decoded, backslashes are separators, `.` and `..`
/// are resolved. null when the path leaves the root, or `dir` is null.
/// error.Refused when it is not a relative path to a file: empty or
/// longer than max_path, a URI (`http:`, `file:`, `//host`), absolute, a
/// drive (`C:`), a share (`\\host`), a directory, control characters or
/// characters Windows does not allow in names (`<>:"|?*`), a name ending
/// in a dot or a space, or a device name (NUL, COM1 ...).
pub fn resolvePath(a: Allocator, dir: ?[]const u8, written: []const u8) PathError!?[]const u8 {
    const w = std.mem.trim(u8, written, " \t\r\n");
    if (w.len == 0 or w.len > max_path) return error.Refused;
    const buf = try a.alloc(u8, w.len);
    var n: usize = 0;
    var i: usize = 0;
    while (i < w.len) : (i += 1) {
        var c = w[i];
        if (c == '%') {
            if (i + 2 >= w.len) return error.Refused;
            const hi = std.fmt.charToDigit(w[i + 1], 16) catch return error.Refused;
            const lo = std.fmt.charToDigit(w[i + 2], 16) catch return error.Refused;
            c = hi * 16 + lo;
            i += 2;
        }
        if (c == '\\') c = '/';
        if (c < 0x20 or c == 0x7f or std.mem.indexOfScalar(u8, "<>:\"|?*", c) != null) return error.Refused;
        buf[n] = c;
        n += 1;
    }
    const p = buf[0..n];
    if (!std.unicode.utf8ValidateSlice(p)) return error.Refused;
    // Absolute, `//host` or a share; or a directory.
    if (p[0] == '/' or p[p.len - 1] == '/') return error.Refused;
    var segs: std.ArrayList([]const u8) = .empty;
    if (dir) |d| {
        var it = std.mem.splitScalar(u8, d, '/');
        while (it.next()) |s| if (s.len > 0) try segs.append(a, s);
    }
    var leaves = false;
    var it = std.mem.splitScalar(u8, p, '/');
    while (it.next()) |s| {
        if (s.len == 0 or std.mem.eql(u8, s, ".")) continue;
        if (std.mem.eql(u8, s, "..")) {
            if (segs.items.len == 0) leaves = true else _ = segs.pop();
            continue;
        }
        if (!nameAllowed(s)) return error.Refused;
        try segs.append(a, s);
    }
    if (!leaves and segs.items.len == 0) return error.Refused;
    if (leaves or dir == null) return null;
    return try std.mem.join(a, "/", segs.items);
}

/// A file or directory name every platform reads as itself: Windows drops
/// a trailing dot or space, and opens devices by name in any directory.
fn nameAllowed(s: []const u8) bool {
    const last = s[s.len - 1];
    if (last == '.' or last == ' ') return false;
    const stem = std.mem.trimEnd(u8, s[0 .. std.mem.indexOfScalar(u8, s, '.') orelse s.len], " ");
    for ([_][]const u8{ "CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$" }) |d| if (std.ascii.eqlIgnoreCase(stem, d)) return false;
    if (stem.len >= 4 and (std.ascii.startsWithIgnoreCase(stem, "COM") or std.ascii.startsWithIgnoreCase(stem, "LPT"))) {
        const rest = stem[3..];
        if (rest.len == 1 and std.ascii.isDigit(rest[0])) return false;
        for ([_][]const u8{ "\u{b9}", "\u{b2}", "\u{b3}" }) |sup| if (std.mem.eql(u8, rest, sup)) return false;
    }
    return true;
}

fn dirOf(p: []const u8) []const u8 {
    return if (std.mem.lastIndexOfScalar(u8, p, '/')) |i| p[0..i] else "";
}

/// Read fragment file `sub_path` (from resolvePath) under directory
/// `root`, at most `limit` bytes: a `Fragments.readFn` over a directory,
/// by readUnder.
pub fn readFile(io: std.Io, root: []const u8, sub_path: []const u8, a: Allocator, limit: usize) ReadError![]const u8 {
    var d = std.Io.Dir.cwd().openDir(io, if (root.len == 0) "." else root, .{}) catch return error.NotFound;
    defer d.close(io);
    return readUnder(io, d, sub_path, a, limit);
}

/// Read file `sub_path` (a relative path, as resolvePath gives it) under
/// directory `dir`, at most `limit` bytes. The one way local files named
/// by a form are read (template fragments here, images in xfapages.zig):
/// only regular files, and only when their real path (links followed, as
/// the opened file has it) is under the directory's real path. A link
/// inside the directory that points outside it gives error.Outside, as
/// does a system that cannot tell the real path.
pub fn readUnder(io: std.Io, dir: std.Io.Dir, sub_path: []const u8, a: Allocator, limit: usize) ReadError![]u8 {
    var file = try openUnder(io, dir, sub_path, a, limit);
    defer file.close(io);
    var rbuf: [4096]u8 = undefined;
    var r = file.reader(io, &rbuf);
    return r.interface.allocRemaining(a, .limited(limit + 1)) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.StreamTooLong => error.TooLarge,
        else => error.NotFound,
    };
}

/// The file readUnder would read, opened (the caller closes it). What is
/// checked is the file opened, never the path before: a regular file
/// (opened without waiting, so a FIFO put in its place cannot hang the
/// open), with one name only (a hard link's real path is the name it was
/// opened by, whatever other names it has, so a file linked from outside
/// the directory gives error.Outside), under the directory.
pub fn openUnder(io: std.Io, dir: std.Io.Dir, sub_path: []const u8, a: Allocator, limit: usize) ReadError!std.Io.File {
    var file = try openRegular(io, dir, sub_path);
    errdefer file.close(io);
    const fst = file.stat(io) catch return error.NotFound;
    if (fst.kind != .file) return error.NotFound;
    if (fst.nlink != 1) return error.Outside;
    if (fst.size > limit) return error.TooLarge;
    // Containment on the real paths, of the file opened (no race with a
    // link changed in between).
    const max = std.Io.Dir.max_path_bytes;
    const buf = try a.alloc(u8, 2 * max);
    defer a.free(buf);
    const dir_real = buf[0 .. dir.realPath(io, buf[0..max]) catch return error.Outside];
    const file_real = buf[max..][0 .. file.realPath(io, buf[max..]) catch return error.Outside];
    if (!within(dir_real, file_real)) return error.Outside;
    return file;
}

/// Open `sub_path` under `dir` for reading without blocking on what is
/// not a regular file: on POSIX systems with O_NONBLOCK (a FIFO opens at
/// once instead of waiting for a writer), refused when it is not a
/// regular file, then the flag is cleared. Links are followed (openUnder
/// checks where they lead). Windows has no FIFOs in directories (named
/// pipes are not files of a directory); there, and on WASI, the file is
/// opened as usual and openUnder checks its kind.
fn openRegular(io: std.Io, dir: std.Io.Dir, sub_path: []const u8) ReadError!std.Io.File {
    const os = @import("builtin").os.tag;
    if (os == .windows or os == .wasi) return dir.openFile(io, sub_path, .{}) catch error.NotFound;
    const posix = std.posix;
    var flags: posix.O = .{ .ACCMODE = .RDONLY, .NONBLOCK = true };
    if (@hasField(posix.O, "CLOEXEC")) flags.CLOEXEC = true;
    if (@hasField(posix.O, "NOCTTY")) flags.NOCTTY = true;
    if (@hasField(posix.O, "LARGEFILE")) flags.LARGEFILE = true;
    const fd = posix.openat(dir.handle, sub_path, flags, 0) catch return error.NotFound;
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    errdefer file.close(io);
    const st = file.stat(io) catch return error.NotFound;
    if (st.kind != .file) return error.NotFound;
    // Reads of a regular file never wait; cleared all the same, as the
    // file's flags say.
    const got = posix.system.fcntl(fd, posix.F.GETFL, @as(u32, 0));
    if (posix.errno(got) != .SUCCESS) return error.NotFound;
    const fl: usize = @intCast(got);
    const nonblock: usize = 1 << @bitOffsetOf(posix.O, "NONBLOCK");
    if (posix.errno(posix.system.fcntl(fd, posix.F.SETFL, fl & ~nonblock)) != .SUCCESS) return error.NotFound;
    return file;
}

/// Is real path `p` under directory `dir` (both absolute, as the system
/// gives them; case-insensitive on Windows)?
pub fn within(dir: []const u8, p: []const u8) bool {
    const windows = @import("builtin").os.tag == .windows;
    if (p.len <= dir.len) return false;
    const head = p[0..dir.len];
    if (!(if (windows) std.ascii.eqlIgnoreCase(head, dir) else std.mem.eql(u8, head, dir))) return false;
    const sep = struct {
        fn is(c: u8) bool {
            return c == '/' or (windows and c == '\\');
        }
    }.is;
    // "/r" holds "/r/x" but not "/rx"; a root of "/" holds everything.
    return (dir.len > 0 and sep(dir[dir.len - 1])) or sep(p[dir.len]);
}

/// An element named by id or by a SOM expression.
const Target = union(enum) { id: []const u8, som: []const u8 };

/// A prototype: in the same file (id, som), in another file, or one that
/// cannot be found (a usehref without an element).
const Ref = union(enum) {
    id: []const u8,
    som: []const u8,
    file: struct { file: []const u8, target: Target },
    external,
};

/// What `n` names as its prototype (usehref before use).
fn refOf(n: *const Node) ?Ref {
    if (n.attr("usehref")) |h0| {
        const h = std.mem.trim(u8, h0, " \t\r\n");
        if (h.len > 0) {
            const hash = std.mem.indexOfScalar(u8, h, '#') orelse return .external;
            const file = std.mem.trim(u8, h[0..hash], " \t\r\n");
            const frag = h[hash + 1 ..];
            const target: Target = if (std.mem.startsWith(u8, frag, "som(") and std.mem.endsWith(u8, frag, ")"))
                .{ .som = frag[4 .. frag.len - 1] }
            else if (frag.len == 0)
                return .external
            else
                .{ .id = frag };
            if (file.len == 0 or std.mem.eql(u8, file, ".")) return switch (target) {
                .id => |id| .{ .id = id },
                .som => |expr| .{ .som = expr },
            };
            return .{ .file = .{ .file = file, .target = target } };
        }
    }
    if (n.attr("use")) |use0| {
        const u = std.mem.trim(u8, use0, " \t\r\n");
        if (u.len == 0) return null;
        if (u[0] == '#') return .{ .id = u[1..] };
        return .{ .som = u };
    }
    return null;
}

fn dropRefs(n: *Node) void {
    var i: usize = 0;
    while (i < n.attrs.items.len) {
        const local = localPart(n.attrs.items[i].name);
        if (std.mem.eql(u8, local, "use") or std.mem.eql(u8, local, "usehref")) {
            _ = n.attrs.orderedRemove(i);
            // The start tag as written still has it.
            n.raw = null;
        } else i += 1;
    }
}

fn localPart(name: []const u8) []const u8 {
    return if (std.mem.indexOfScalar(u8, name, ':')) |i| name[i + 1 ..] else name;
}

fn hasContent(n: *const Node) bool {
    for (n.children.items) |c| if ((c.kind == .text or c.kind == .cdata) and std.mem.trim(u8, c.text, " \t\r\n").len > 0) return true;
    return false;
}

/// The elements (and other nodes) of a subtree, and the bytes of its
/// names, attributes and text.
const Size = struct { nodes: usize = 0, bytes: usize = 0 };

fn measure(n: *const Node, depth: usize) Size {
    var size: Size = .{ .nodes = 1, .bytes = if (n.kind == .element) n.name.len else n.text.len };
    if (depth > max_depth) return size;
    for (n.attrs.items) |at| size.bytes +|= at.name.len + at.value.len;
    for (n.children.items) |c| {
        const s = measure(c, depth + 1);
        size.nodes +|= s.nodes;
        size.bytes +|= s.bytes;
    }
    return size;
}

/// Children an element may have many of: containers, content, events,
/// edges, corners, list items.
fn repeats(local: []const u8) bool {
    const names = [_][]const u8{
        "area",        "draw",  "exclGroup", "field",       "subform",     "subformSet", "pageArea", "pageSet",
        "contentArea", "event", "proto",     "setProperty", "breakBefore", "breakAfter", "connect",  "bindItems",
        "items",       "edge",  "corner",    "script",      "traverse",
    };
    for (names) |s| if (std.mem.eql(u8, local, s)) return true;
    return false;
}

/// Children of which an element has one of a kind: a value's content, a
/// ui's widget, a fill's pattern, an event's action.
fn hasChoice(own: []const *Node, parent: []const u8, local: []const u8) bool {
    const groups = [_]struct { []const u8, []const []const u8 }{
        .{ "value", &.{ "arc", "boolean", "date", "dateTime", "decimal", "exData", "float", "image", "integer", "line", "rectangle", "text", "time" } },
        .{ "ui", &.{ "barcode", "button", "checkButton", "choiceList", "dateTimeEdit", "defaultUi", "imageEdit", "numericEdit", "passwordEdit", "signature", "textEdit" } },
        .{ "fill", &.{ "linear", "pattern", "radial", "solid", "stipple" } },
        .{ "event", &.{ "execute", "script", "signData", "submit" } },
        .{ "items", &.{ "boolean", "date", "dateTime", "decimal", "exData", "float", "image", "integer", "text", "time" } },
    };
    for (groups) |g| {
        if (!std.mem.eql(u8, parent, g[0])) continue;
        var member = false;
        for (g[1]) |m| member = member or std.mem.eql(u8, m, local);
        if (!member) return false;
        for (own) |c| if (c.kind == .element) for (g[1]) |m| if (std.mem.eql(u8, c.localName(), m)) return true;
        return false;
    }
    return false;
}

test "prototypes: attributes, properties, children, chains and cycles" {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try xml.parse(a,
        \\<template><subform name="form1">
        \\ <proto>
        \\  <field id="base" w="40mm" h="9mm"><font typeface="Arial" size="10pt"/><ui><textEdit/></ui>
        \\   <caption reserve="20mm"><value><text>Base</text></value></caption></field>
        \\  <field id="money" use="#base"><ui><numericEdit/></ui><value><decimal/></value></field>
        \\  <font id="big" size="14pt"/>
        \\  <subform id="row" layout="lr-tb"><field name="P"/><field name="Q"/></subform>
        \\  <field id="loopA" use="#loopB" x="1"/><field id="loopB" use="#loopA" y="2"/>
        \\ </proto>
        \\ <field name="Amount" usehref="#money" w="50mm"><caption><value><text>Amount</text></value></caption></field>
        \\ <field name="Named" use="$template.form1.#proto.#field[0]"/>
        \\ <field name="Big"><font use="#big" typeface="Courier"/></field>
        \\ <subform name="Line" usehref=".#som($template.form1.#proto.#subform[0])"><field name="R"/></subform>
        \\ <field name="Ext" usehref="lib.xdp#base"/>
        \\ <field name="L" use="#loopA"/>
        \\</subform></template>
    );
    const t: *Node = @constCast(try expand(a, doc.root().?));
    const form1 = t.child("subform").?;
    // The original is untouched.
    try testing.expect(doc.root().?.child("subform").?.children.items.len == form1.children.items.len);
    const find = struct {
        fn f(p: *Node, name: []const u8) *Node {
            for (p.children.items) |c| if (c.kind == .element and std.mem.eql(u8, c.attr("name") orelse "", name)) return c;
            unreachable;
        }
    }.f;
    const amount = find(form1, "Amount");
    try testing.expectEqualStrings("50mm", amount.attr("w").?);
    try testing.expectEqualStrings("9mm", amount.attr("h").?);
    try testing.expectEqualStrings("Arial", amount.child("font").?.attr("typeface").?);
    try testing.expect(amount.child("ui").?.child("numericEdit") != null);
    try testing.expect(amount.child("ui").?.child("textEdit") == null);
    try testing.expect(amount.child("value").?.child("decimal") != null);
    try testing.expectEqualStrings("20mm", amount.child("caption").?.attr("reserve").?);
    try testing.expectEqualStrings("Amount", try amount.child("caption").?.child("value").?.child("text").?.textContent(a));
    try testing.expectEqualStrings("40mm", find(form1, "Named").attr("w").?);
    const big = find(form1, "Big").child("font").?;
    try testing.expectEqualStrings("Courier", big.attr("typeface").?);
    try testing.expectEqualStrings("14pt", big.attr("size").?);
    const line = find(form1, "Line");
    try testing.expectEqualStrings("lr-tb", line.attr("layout").?);
    var names: std.ArrayList(u8) = .empty;
    for (line.children.items) |c| if (c.kind == .element) try names.appendSlice(a, c.attr("name") orelse "?");
    try testing.expectEqualStrings("RPQ", names.items);
    try testing.expect(find(form1, "Ext").attr("w") == null);
    const l = find(form1, "L");
    try testing.expectEqualStrings("1", l.attr("x").?);
    try testing.expectEqualStrings("2", l.attr("y").?);
}

test "prototypes that multiply stop" {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var src: std.ArrayList(u8) = .empty;
    try src.appendSlice(a, "<template><subform name=\"form1\"><proto><subform id=\"p0\"><draw/></subform>");
    for (1..40) |i| try src.print(a, "<subform id=\"p{d}\"><subform use=\"#p{d}\"/><subform use=\"#p{d}\"/></subform>", .{ i, i - 1, i - 1 });
    try src.appendSlice(a, "</proto><subform use=\"#p39\"/></subform></template>");
    const doc = try xml.parse(a, src.items);
    try testing.expectError(error.TooComplex, expand(a, doc.root().?));
}

/// Fragment files in memory, by path under the root, for the tests: what
/// was read and what was missing.
const TestFiles = struct {
    a: Allocator,
    files: []const [2][]const u8,
    reads: std.StringHashMapUnmanaged(usize) = .empty,
    limits: std.ArrayList(usize) = .empty,
    missed: std.ArrayList([]const u8) = .empty,
    whys: std.ArrayList(Why) = .empty,

    fn read(ctx: *anyopaque, a: Allocator, file: File) ReadError![]const u8 {
        const t: *TestFiles = @ptrCast(@alignCast(ctx));
        try t.limits.append(t.a, file.limit);
        const p = file.path orelse return error.NotFound;
        const gop = try t.reads.getOrPut(t.a, try t.a.dupe(u8, p));
        if (!gop.found_existing) gop.value_ptr.* = 0;
        gop.value_ptr.* += 1;
        for (t.files) |f| if (std.mem.eql(u8, f[0], p)) {
            if (f[1].len > file.limit) return error.TooLarge;
            return try a.dupe(u8, f[1]);
        };
        return error.NotFound;
    }

    fn missing(ctx: *anyopaque, written: []const u8, why: Why) void {
        const t: *TestFiles = @ptrCast(@alignCast(ctx));
        t.missed.append(t.a, t.a.dupe(u8, written) catch return) catch return;
        t.whys.append(t.a, why) catch return;
    }

    fn fragments(t: *TestFiles, base: ?[]const u8) Fragments {
        return .{ .ctx = t, .base = base, .readFn = read, .missingFn = missing };
    }
};

fn testChild(p: *Node, name: []const u8) ?*Node {
    for (p.children.items) |c| if (c.kind == .element and std.mem.eql(u8, c.attr("name") orelse "", name)) return c;
    return null;
}

test "fragment paths: relative to the file, inside the root, no URIs" {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ok = [_][3][]const u8{
        .{ "", "lib.xdp", "lib.xdp" },
        .{ "", " Fragments/lib.xdp ", "Fragments/lib.xdp" },
        .{ "app", "../Fragments/lib.xdp", "Fragments/lib.xdp" },
        .{ "a/b", "./c/../d.xdp", "a/b/d.xdp" },
        .{ "a/b", "../../x.xdp", "x.xdp" },
        .{ "", "a//b.xdp", "a/b.xdp" },
        .{ "", "my%20lib.xdp", "my lib.xdp" },
        .{ "", "a\\b.xdp", "a/b.xdp" },
        .{ "", "caf%C3%A9.xdp", "caf\u{e9}.xdp" },
        .{ "", "com10.xdp", "com10.xdp" },
        .{ "", ".hidden.xdp", ".hidden.xdp" },
    };
    for (ok) |c| {
        const got = try resolvePath(a, c[0], c[1]);
        try testing.expectEqualStrings(c[2], got orelse return error.TestUnexpectedResult);
    }
    // Leaving the root: no path (only uploaded files by name).
    const outside = [_][2][]const u8{
        .{ "", "../lib.xdp" },     .{ "app", "../../lib.xdp" }, .{ "", "%2e%2e/x.xdp" },
        .{ "", "%2E%2E%2Fx.xdp" }, .{ "x", "..\\..\\y.xdp" },   .{ "", "a%5c..%5c..%5cx.xdp" },
        .{ "", "../app/lib.xdp" }, .{ "", ".." },               .{ "a", "b/../../../a/x.xdp" },
    };
    for (outside) |c| try testing.expectEqual(@as(?[]const u8, null), try resolvePath(a, c[0], c[1]));
    try testing.expectEqual(@as(?[]const u8, null), try resolvePath(a, null, "lib.xdp"));
    // Not a relative path to a file.
    var long: [max_path + 1]u8 = undefined;
    @memset(&long, 'a');
    const refused = [_][]const u8{
        "",                         "  ",                         "/etc/passwd",        "//host/lib.xdp",
        "\\\\host\\share\\lib.xdp", "\\lib.xdp",                  "C:\\lib.xdp",        "C:lib.xdp",
        "c:/lib.xdp",               "http://example.com/lib.xdp", "https://x/lib.xdp",  "ftp://x/lib.xdp",
        "file:///etc/passwd",       "file:lib.xdp",               "HTTP:lib.xdp",       "lib.xdp/",
        ".",                        "a/..",                       "NUL",                "con.xdp",
        "x/aux/y.xdp",              "COM1.txt",                   "lpt9",               "conin$.xdp",
        "COM\u{b9}.xdp",            "lib.",                       "lib.xdp%20",         "a%00b.xdp",
        "a\x01b.xdp",               "%zz.xdp",                    "x%2",                "a|b.xdp",
        "a?b.xdp",                  "a*b.xdp",                    "a<b>.xdp",           "a\"b.xdp",
        "\xff.xdp",                 "%2f%2fhost/x.xdp",           "%5c%5chost%5cx.xdp", "lib.xdp:stream",
        &long,
    };
    for (refused) |w| {
        if (resolvePath(a, "", w)) |got| {
            std.debug.print("not refused: '{s}' -> {?s}\n", .{ w, got });
            return error.TestUnexpectedResult;
        } else |err| try testing.expectEqual(error.Refused, err);
    }
    try testing.expectError(error.Refused, resolvePath(a, null, "http://x/lib.xdp"));
}

test "fragments: ids and SOM in other files, nested files, missing files" {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var files: TestFiles = .{ .a = a, .files = &.{
        .{
            "frag/lib.xdp",
            \\<?xml version="1.0"?><xdp:xdp xmlns:xdp="http://ns.adobe.com/xdp/"><config/><template><subform name="Lib">
            \\ <proto><field id="Base" w="40mm"><font typeface="Arial"/></field></proto>
            \\ <subform name="Address" layout="tb"><field name="Street" usehref="#Base"/>
            \\  <subform name="Contact" usehref="parts/contact.xdp#som($template.#subform.#subform[0])"/></subform>
            \\</subform></template></xdp:xdp>
        },
        .{
            "frag/parts/contact.xdp",
            \\<template><subform><subform id="C" layout="lr-tb"><field name="Phone" usehref="../lib.xdp#Base" h="9mm"/></subform></subform></template>
        },
        .{ "outside.xdp", "<template><subform><field id=\"X\" w=\"1in\"/></subform></template>" },
        .{ "frag/bad.xdp", "<notatemplate/>" },
        .{ "frag/broken.xdp", "<template><subform>" },
    } };
    const fr = files.fragments("app");
    const doc = try xml.parse(a,
        \\<template><subform name="form1">
        \\ <field name="A" usehref="../frag/lib.xdp#Base" h="5mm"/>
        \\ <subform name="Home" usehref="../frag/lib.xdp#som($template.#subform.Address)"/>
        \\ <field name="Gone" usehref="missing.xdp#X" w="1mm"/>
        \\ <field name="Far" usehref="../../outside.xdp#X"/>
        \\ <field name="Url" usehref="http://example.com/lib.xdp#Base"/>
        \\ <field name="Bad" usehref="../frag/bad.xdp#X"/><field name="Broken" usehref="../frag/broken.xdp#X"/>
        \\ <field name="B" usehref=" ../frag/lib.xdp #Base"/>
        \\ <field name="NoSuchId" usehref="../frag/lib.xdp#Nope"/>
        \\</subform></template>
    );
    const res = try expandWith(a, doc.root().?, &fr, null);
    const t: *Node = @constCast(res.template);
    const form1 = t.child("subform").?;
    const field_a = testChild(form1, "A").?;
    try testing.expectEqualStrings("40mm", field_a.attr("w").?);
    try testing.expectEqualStrings("5mm", field_a.attr("h").?);
    try testing.expectEqualStrings("Arial", field_a.child("font").?.attr("typeface").?);
    try testing.expectEqualStrings("40mm", testChild(form1, "B").?.attr("w").?);
    const home = testChild(form1, "Home").?;
    try testing.expectEqualStrings("tb", home.attr("layout").?);
    try testing.expectEqualStrings("40mm", testChild(home, "Street").?.attr("w").?);
    const contact = testChild(home, "Contact").?;
    try testing.expectEqualStrings("lr-tb", contact.attr("layout").?);
    const phone = testChild(contact, "Phone").?;
    try testing.expectEqualStrings("40mm", phone.attr("w").?);
    try testing.expectEqualStrings("9mm", phone.attr("h").?);
    try testing.expect(phone.attr("usehref") == null);
    // What cannot be read is left out.
    try testing.expectEqual(@as(usize, 2), testChild(form1, "Gone").?.attrs.items.len);
    try testing.expect(testChild(form1, "Far").?.attr("w") == null);
    try testing.expect(testChild(form1, "NoSuchId").?.attr("w") == null);
    // Each file is read once.
    try testing.expectEqual(@as(usize, 1), files.reads.get("frag/lib.xdp").?);
    try testing.expectEqual(@as(usize, 1), files.reads.get("frag/parts/contact.xdp").?);
    const want = [_][]const u8{ "missing.xdp", "../../outside.xdp", "http://example.com/lib.xdp", "../frag/bad.xdp", "../frag/broken.xdp" };
    try testing.expectEqual(want.len, res.missing.len);
    for (want, res.missing, files.missed.items) |w, m, told| {
        try testing.expectEqualStrings(w, m);
        try testing.expectEqualStrings(w, told);
    }
    try testing.expectEqualSlices(Why, &.{ .not_found, .outside, .refused, .invalid, .invalid }, files.whys.items);
    // The original is untouched.
    try testing.expect(testChild(doc.root().?.child("subform").?, "A").?.attr("w") == null);

    // Without fragments, file references are left out and listed.
    const plain = try expandWith(a, doc.root().?, null, null);
    try testing.expect(testChild(@constCast(plain.template).child("subform").?, "A").?.attr("w") == null);
    try testing.expectEqual(@as(usize, 6), plain.missing.len);
}

test "expandForView: a field whose prototype cannot be read gets a size" {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try xml.parse(a,
        \\<template><subform name="f">
        \\<field name="A" usehref="lib.xdp#X"><caption><value><text>A</text></value></caption></field>
        \\<field name="B" w="1in" usehref="lib.xdp#X"><caption placement="top"/></field>
        \\<field name="C"><caption/></field>
        \\<subform name="S" usehref="lib.xdp#Y"/>
        \\</subform></template>
    );
    const view = (try expandForView(a, doc.root().?, null)).template;
    const f = view.child("subform").?;
    const fa = f.children.items[1];
    try testing.expectEqualStrings("50mm", fa.attr("w").?);
    try testing.expectEqualStrings("9mm", fa.attr("h").?);
    try testing.expectEqualStrings("20mm", fa.child("caption").?.attr("reserve").?);
    const fb = f.children.items[3];
    try testing.expectEqualStrings("1in", fb.attr("w").?);
    try testing.expectEqualStrings("5mm", fb.child("caption").?.attr("reserve").?);
    // Not a field whose prototype was not missing, nor a subform.
    try testing.expect(f.children.items[5].attr("w") == null);
    try testing.expect(f.children.items[7].attr("w") == null);
    // pdftools' own expansion leaves them to be measured.
    const own = (try expandWith(a, doc.root().?, null, null)).template;
    try testing.expect(own.child("subform").?.children.items[1].attr("w") == null);
}

test "fragments: cycles across files stop" {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var files: TestFiles = .{ .a = a, .files = &.{
        .{ "a.xdp", "<template><subform><field id=\"A\" usehref=\"b.xdp#B\" x=\"1\"/><subform id=\"S\"><subform name=\"Inner\" usehref=\"b.xdp#T\"/></subform></subform></template>" },
        .{ "b.xdp", "<template><subform><field id=\"B\" usehref=\"a.xdp#A\" y=\"2\"/><subform id=\"T\"><subform name=\"Back\" usehref=\"a.xdp#S\"/></subform></subform></template>" },
        .{ "self.xdp", "<template><subform><subform id=\"R\" layout=\"tb\"><subform name=\"Again\" usehref=\"self.xdp#R\"/></subform></subform></template>" },
    } };
    const fr = files.fragments("");
    const doc = try xml.parse(a,
        \\<template><subform name="form1">
        \\ <field name="F" usehref="a.xdp#A"/>
        \\ <subform name="Top" usehref="a.xdp#S"/>
        \\ <subform name="Rec" usehref="self.xdp#R"/>
        \\</subform></template>
    );
    const res = try expandWith(a, doc.root().?, &fr, null);
    const form1 = @constCast(res.template).child("subform").?;
    const f = testChild(form1, "F").?;
    try testing.expectEqualStrings("1", f.attr("x").?);
    try testing.expectEqualStrings("2", f.attr("y").?);
    const inner = testChild(testChild(form1, "Top").?, "Inner").?;
    try testing.expect(testChild(inner, "Back") != null);
    // A prototype holding the element that uses it.
    const rec = testChild(form1, "Rec").?;
    try testing.expectEqualStrings("tb", rec.attr("layout").?);
    try testing.expect(testChild(rec, "Again").?.attr("layout") == null);
    try testing.expectEqual(@as(usize, 0), res.missing.len);
    try testing.expectEqual(@as(usize, 1), files.reads.get("a.xdp").?);
    try testing.expectEqual(@as(usize, 1), files.reads.get("b.xdp").?);
}

test "fragments: bounds on files" {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const small = "<template><subform><field id=\"X\" w=\"1in\"/></subform></template>";
    // More files than max_files.
    {
        var list: std.ArrayList([2][]const u8) = .empty;
        var src: std.ArrayList(u8) = .empty;
        try src.appendSlice(a, "<template><subform name=\"form1\">");
        for (0..max_files + 6) |i| {
            const name = try std.fmt.allocPrint(a, "f{d}.xdp", .{i});
            try list.append(a, .{ name, small });
            try src.print(a, "<field name=\"F{d}\" usehref=\"{s}#X\"/>", .{ i, name });
        }
        try src.appendSlice(a, "</subform></template>");
        var files: TestFiles = .{ .a = a, .files = list.items };
        const fr = files.fragments("");
        const doc = try xml.parse(a, src.items);
        const res = try expandWith(a, doc.root().?, &fr, null);
        const form1 = @constCast(res.template).child("subform").?;
        try testing.expectEqualStrings("1in", testChild(form1, "F63").?.attr("w").?);
        try testing.expect(testChild(form1, "F64").?.attr("w") == null);
        try testing.expectEqual(@as(usize, max_files), files.reads.count());
        try testing.expectEqual(@as(usize, 6), res.missing.len);
        for (files.whys.items) |w| try testing.expectEqual(Why.too_many, w);
    }
    // Sizes: 8 MiB a file, 32 MiB in all; entity declarations.
    {
        const big = try a.alloc(u8, 7 << 20);
        @memset(big, ' ');
        @memcpy(big[0..small.len], small);
        const huge = try a.alloc(u8, max_file_bytes + 1);
        @memset(huge, ' ');
        var files: TestFiles = .{ .a = a, .files = &.{
            .{ "huge.xdp", huge },
            .{ "b0.xdp", big },
            .{ "b1.xdp", big },
            .{ "b2.xdp", big },
            .{ "b3.xdp", big },
            .{ "b4.xdp", big },
            .{ "ent.xdp", "<!DOCTYPE template [<!ENTITY e \"x\">]><template><subform><field id=\"X\" w=\"&e;\"/></subform></template>" },
            .{ "ok.xdp", small },
        } };
        const fr = files.fragments("");
        const doc = try xml.parse(a,
            \\<template><subform name="form1"><field name="H" usehref="huge.xdp#X"/>
            \\<field name="B0" usehref="b0.xdp#X"/><field name="B1" usehref="b1.xdp#X"/><field name="B2" usehref="b2.xdp#X"/>
            \\<field name="B3" usehref="b3.xdp#X"/><field name="B4" usehref="b4.xdp#X"/><field name="E" usehref="ent.xdp#X"/>
            \\<field name="OK" usehref="ok.xdp#X"/></subform></template>
        );
        const res = try expandWith(a, doc.root().?, &fr, null);
        const form1 = @constCast(res.template).child("subform").?;
        for ([_][]const u8{ "B0", "B1", "B2", "B3", "OK" }) |n| try testing.expectEqualStrings("1in", testChild(form1, n).?.attr("w").?);
        for ([_][]const u8{ "H", "B4", "E" }) |n| try testing.expect(testChild(form1, n).?.attr("w") == null);
        for (files.limits.items) |l| try testing.expect(l <= max_file_bytes);
        try testing.expectEqualSlices(Why, &.{ .too_large, .too_large, .invalid }, files.whys.items);
    }
}

test "fragments: read from a directory" {
    const testing = std.testing;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "sub/dir.xdp");
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/lib.xdp", .data = "<template/>" });
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    try testing.expectEqualStrings("<template/>", try readFile(io, root, "sub/lib.xdp", a, 100));
    try testing.expectError(error.TooLarge, readFile(io, root, "sub/lib.xdp", a, 5));
    try testing.expectError(error.NotFound, readFile(io, root, "sub/dir.xdp", a, 100));
    try testing.expectError(error.NotFound, readFile(io, root, "sub/none.xdp", a, 100));
    try testing.expectError(error.NotFound, readFile(io, "no/such/root", "sub/lib.xdp", a, 100));
    // Containment is on real paths: a link inside the root to a file
    // outside it is refused; a link that stays inside is read. (Windows
    // may not let a test make links: skipped there.)
    const sub = try std.fs.path.join(a, &.{ root, "sub" });
    try tmp.dir.writeFile(io, .{ .sub_path = "secret.xdp", .data = "<template/>" });
    try tmp.dir.createDirPath(io, "outside");
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/x.xdp", .data = "<template/>" });
    try tmp.dir.createDirPath(io, "sub/in");
    if (tmp.dir.symLink(io, "../../secret.xdp", "sub/in/out.xdp", .{})) {
        try testing.expectError(error.Outside, readFile(io, sub, "in/out.xdp", a, 100));
        try tmp.dir.symLink(io, "../lib.xdp", "sub/in/ok.xdp", .{});
        try testing.expectEqualStrings("<template/>", try readFile(io, sub, "in/ok.xdp", a, 100));
        // A directory link out of the root.
        try tmp.dir.symLink(io, "../../outside", "sub/in/far", .{ .is_directory = true });
        try testing.expectError(error.Outside, readFile(io, sub, "in/far/x.xdp", a, 100));
        // From the directory above, the same file is inside.
        try testing.expectEqualStrings("<template/>", try readFile(io, root, "sub/in/out.xdp", a, 100));
    } else |err| if (@import("builtin").os.tag != .windows) return err;
    try testing.expect(within("/r", "/r/x"));
    try testing.expect(!within("/r", "/rx"));
    try testing.expect(!within("/r", "/r"));
    try testing.expect(within("/", "/x"));
}

test "fragments: hard links, FIFOs and other files that are not plain files are not read" {
    const testing = std.testing;
    const io = testing.io;
    const builtin = @import("builtin");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.createDirPath(io, "root");
    try tmp.dir.writeFile(io, .{ .sub_path = "secret.xdp", .data = "<template/>" });
    try tmp.dir.writeFile(io, .{ .sub_path = "root/ok.xdp", .data = "<template/>" });
    const root = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path, "root" });
    try testing.expectEqualStrings("<template/>", try readFile(io, root, "ok.xdp", a, 100));
    // A hard link under the root to a file outside it: its real path is
    // the name under the root, so a file with other names is refused.
    if (tmp.dir.hardLink("secret.xdp", tmp.dir, "root/hard.xdp", io, .{})) {
        try testing.expectError(error.Outside, readFile(io, root, "hard.xdp", a, 100));
        // Once it has one name again, it is read.
        try tmp.dir.deleteFile(io, "secret.xdp");
        try testing.expectEqualStrings("<template/>", try readFile(io, root, "hard.xdp", a, 100));
    } else |err| if (builtin.os.tag != .windows) return err;
    // A FIFO opens at once (no writer is waited for) and is refused.
    const made = switch (builtin.os.tag) {
        .linux => blk: {
            const linux = std.os.linux;
            break :blk linux.errno(linux.mknodat(tmp.dir.handle, "root/fifo.xdp", linux.S.IFIFO | 0o600, 0)) == .SUCCESS;
        },
        .macos => blk: {
            const mkfifo = struct {
                extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;
            }.mkfifo;
            var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const real = buf[0..try tmp.dir.realPath(io, &buf)];
            const p = try std.fmt.allocPrintSentinel(a, "{s}/root/fifo.xdp", .{real}, 0);
            break :blk mkfifo(p, 0o600) == 0;
        },
        else => false,
    };
    if (made) {
        try testing.expectError(error.NotFound, readFile(io, root, "fifo.xdp", a, 100));
        var dir = try tmp.dir.openDir(io, "root", .{});
        defer dir.close(io);
        try testing.expectError(error.NotFound, openUnder(io, dir, "fifo.xdp", a, 100));
    }
    // A directory.
    try tmp.dir.createDirPath(io, "root/dir.xdp");
    try testing.expectError(error.NotFound, readFile(io, root, "dir.xdp", a, 100));
}

test "prototypes: copies bounded by their bytes, SOM lookups by the work, the caller's budget" {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // 20,000 copies of a draw with 4 KB of text: 80 MB written out.
    {
        var src: std.ArrayList(u8) = .empty;
        try src.appendSlice(a, "<template><subform name=\"form1\"><proto><draw id=\"T\" w=\"1in\"><value><text>");
        try src.appendNTimes(a, 'x', 4096);
        try src.appendSlice(a, "</text></value></draw></proto>");
        for (0..20_000) |_| try src.appendSlice(a, "<draw use=\"#T\"/>");
        try src.appendSlice(a, "</subform></template>");
        const doc = try xml.parse(a, src.items);
        try testing.expectError(error.TooComplex, expand(a, doc.root().?));
        // Under the bound: copied.
        var few: std.ArrayList(u8) = .empty;
        try few.appendSlice(a, "<template><subform name=\"form1\"><proto><draw id=\"T\" w=\"1in\"><value><text>");
        try few.appendNTimes(a, 'x', 4096);
        try few.appendSlice(a, "</text></value></draw></proto>");
        for (0..100) |_| try few.appendSlice(a, "<draw use=\"#T\"/>");
        try few.appendSlice(a, "</subform></template>");
        const t = try expand(a, (try xml.parse(a, few.items)).root().?);
        const last = t.child("subform").?.children.items[100];
        try testing.expectEqual(@as(usize, 4096), (try last.child("value").?.child("text").?.textContent(a)).len);
    }
    // 100,000 fields that each look a name up among all of them.
    {
        var src: std.ArrayList(u8) = .empty;
        try src.appendSlice(a, "<template><subform name=\"form1\">");
        for (0..100_000) |_| try src.appendSlice(a, "<field use=\"nomatch.x\"/>");
        try src.appendSlice(a, "</subform></template>");
        const doc = try xml.parse(a, src.items);
        try testing.expectError(error.TooComplex, expand(a, doc.root().?));
    }
    // The caller's memory limit stops it too.
    {
        const doc = try xml.parse(a, "<template><subform name=\"form1\"><proto><field id=\"P\" w=\"1in\"/></proto><field use=\"#P\"/></subform></template>");
        var used: usize = 10;
        try testing.expectError(error.TooComplex, expandWith(a, doc.root().?, null, .{ .used = &used, .max = 5 }));
        used = 0;
        const res = try expandWith(a, doc.root().?, null, .{ .used = &used, .max = 5 });
        try testing.expectEqualStrings("1in", res.template.child("subform").?.children.items[1].attr("w").?);
    }
}

test "fragments: a path written many times is resolved once" {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var counting: CountingAllocator = .{ .child = arena.allocator() };
    const a = counting.allocator();
    var files: TestFiles = .{ .a = arena.allocator(), .files = &.{.{ "lib.xdp", "<template><subform><field id=\"X\" w=\"1in\"/></subform></template>" }} };
    const fr = files.fragments("");
    // 2,000 fields naming the file by a path of 1,000 bytes.
    var src: std.ArrayList(u8) = .empty;
    var long: std.ArrayList(u8) = .empty;
    for (0..499) |_| try long.appendSlice(arena.allocator(), "d/");
    try long.appendSlice(arena.allocator(), "x.xdp");
    try src.appendSlice(arena.allocator(), "<template><subform name=\"form1\">");
    for (0..2000) |_| try src.print(arena.allocator(), "<field usehref=\"{s}#X\"/>", .{long.items});
    try src.appendSlice(arena.allocator(), "</subform></template>");
    const doc = try xml.parse(arena.allocator(), src.items);
    const res = try expandWith(a, doc.root().?, &fr, null);
    try testing.expectEqual(@as(usize, 1), res.missing.len);
    // Each resolution would take some 3 KB.
    try testing.expect(counting.bytes < 2000 * 1000);
}

/// Counts what an allocator hands out, for the tests.
const CountingAllocator = struct {
    child: Allocator,
    bytes: usize = 0,

    fn allocator(c: *CountingAllocator) Allocator {
        return .{ .ptr = c, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
        const c: *CountingAllocator = @ptrCast(@alignCast(ctx));
        c.bytes += len;
        return c.child.rawAlloc(len, alignment, ret);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret: usize) bool {
        const c: *CountingAllocator = @ptrCast(@alignCast(ctx));
        if (!c.child.rawResize(memory, alignment, new_len, ret)) return false;
        c.bytes += new_len -| memory.len;
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret: usize) ?[*]u8 {
        const c: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const p = c.child.rawRemap(memory, alignment, new_len, ret) orelse return null;
        c.bytes += new_len -| memory.len;
        return p;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret: usize) void {
        const c: *CountingAllocator = @ptrCast(@alignCast(ctx));
        c.child.rawFree(memory, alignment, ret);
    }
};
