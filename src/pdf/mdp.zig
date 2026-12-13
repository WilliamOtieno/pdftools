//! What the incremental updates after a signature changed, judged against
//! the signature's permissions: the DocMDP transform of a certification
//! signature (ISO 32000-2 12.8.2.2: P=1 no changes, P=2 form filling,
//! instantiating page templates and signing, P=3 also annotations) and
//! FieldMDP locks (12.7.5.5 and 12.8.2.4: the locked fields must not
//! change; a PDF 2.0 lock dictionary may also carry DocMDP-like /P).
//!
//! The signed revision and the current document are compared object by
//! object, the way pyHanko's difference analysis does (its behaviour is
//! the reference here). Each change gets a level:
//!
//!   lta           permitted whatever the permissions: validation data (the
//!                 DSS, PAdES, ETSI EN 319 142-1 5.4, and ISO 32000-2
//!                 12.8.4.3), document time stamps (12.8.5) with their
//!                 invisible fields, the document information dictionary
//!                 and the document's XMP metadata, and /Extensions and
//!                 /Version in the catalog
//!   form_filling  P=2: field values and their appearances, XFA form data,
//!                 signing empty signature fields and adding signature
//!                 fields
//!   annotations   P=3: adding, changing and deleting annotations
//!   other         never: page content, rotation, size or resources, the
//!                 page tree, the structure of form fields, the catalog,
//!                 changed signature values, deleted objects, ...
//!
//! Every object number of either revision is compared, resolved the way
//! each revision reads it (objects in object streams included), as are
//! the trailer's /Root, /Encrypt and /Info: what the cross-reference
//! sections list does not matter, only what a viewer would show.
//!
//! A changed object counts as explained only where the analysis expects
//! it: an existing object reached from an explained one is not explained
//! by that (a new appearance stream may not "explain" an edited font that
//! the page content uses too); new objects are. What is left unexplained
//! is "other". Instantiating page templates is not recognised (other).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Document = @import("document.zig").Document;
const obj = @import("object.zig");
const Object = obj.Object;
const Dict = obj.Dict;
const Array = obj.Array;
const forms = @import("forms.zig");

pub const Level = enum(u8) {
    none,
    lta,
    form_filling,
    annotations,
    other,

    /// The most a DocMDP P value permits.
    pub fn permittedBy(p: i64) Level {
        return switch (p) {
            1 => .lta,
            2 => .form_filling,
            else => .annotations,
        };
    }

    /// What a level permits, for messages.
    pub fn text(l: Level) []const u8 {
        return switch (l) {
            .none, .lta => "no changes",
            .form_filling => "form filling and signing",
            .annotations => "form filling, signing and annotations",
            .other => "any change",
        };
    }

    pub fn name(l: Level) []const u8 {
        return switch (l) {
            .none => "none",
            .lta => "validationData",
            .form_filling => "formFilling",
            .annotations => "annotations",
            .other => "other",
        };
    }
};

pub const Lock = struct {
    action: Action,
    fields: []const []const u8 = &.{},
    /// DocMDP permissions that apply once the field is signed (PDF 2.0).
    p: ?i64 = null,

    pub const Action = enum { all, include, exclude };

    /// Whether the field `field` (fully qualified) is locked. A listed
    /// field locks its descendants too.
    pub fn covers(l: Lock, field: []const u8) bool {
        if (l.action == .all) return true;
        var listed = false;
        for (l.fields) |f| {
            if (std.mem.eql(u8, f, field) or (field.len > f.len and std.mem.startsWith(u8, field, f) and field[f.len] == '.')) {
                listed = true;
                break;
            }
        }
        return if (l.action == .include) listed else !listed;
    }
};

pub const Change = struct {
    level: Level,
    text: []const u8,
    count: usize = 1,

    pub fn describe(c: Change, a: Allocator) ![]const u8 {
        return if (c.count > 1) std.fmt.allocPrint(a, "{s} ({d} times)", .{ c.text, c.count }) else c.text;
    }
};

pub const Result = struct {
    /// What changed, grouped by description, in the order found.
    changes: []const Change = &.{},
    /// Fields the lock given covers that changed.
    locked: []const []const u8 = &.{},
    /// The objects that are new or changed (not cross-reference or object
    /// streams), for a summary.
    objects: []const u32 = &.{},

    pub fn level(r: Result) Level {
        var l: Level = .none;
        for (r.changes) |c| {
            if (@backingInt(c.level) > @backingInt(l)) l = c.level;
        }
        return l;
    }

    /// Descriptions of the changes above `permitted`.
    pub fn beyond(r: Result, a: Allocator, permitted: Level) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        for (r.changes) |c| {
            if (@backingInt(c.level) <= @backingInt(permitted)) continue;
            try out.append(a, try c.describe(a));
        }
        return out.items;
    }
};

/// The lock of a signature: the FieldMDP transform of its signature
/// dictionary, else the /Lock dictionary of its field.
pub fn lockOf(doc: *Document, a: Allocator, field: ?*const Dict, sig: *const Dict) !?Lock {
    if (try doc.getArray(sig, "Reference")) |refs| for (refs.items) |r| {
        const rd = (try doc.resolveDict(r)) orelse continue;
        const tm = (try doc.getName(rd, "TransformMethod")) orelse continue;
        if (!std.mem.eql(u8, tm, "FieldMDP")) continue;
        if (try doc.getDict(rd, "TransformParams")) |params| if (try parseLock(doc, a, params)) |l| return l;
    };
    const f = field orelse return null;
    const l = (try doc.getDict(f, "Lock")) orelse return null;
    return parseLock(doc, a, l);
}

fn parseLock(doc: *Document, a: Allocator, d: *const Dict) !?Lock {
    const p = try doc.getInt(d, "P");
    const action_name = (try doc.getName(d, "Action")) orelse
        return if (p != null) Lock{ .action = .include, .p = p } else null;
    const action: Lock.Action = if (std.mem.eql(u8, action_name, "All"))
        .all
    else if (std.mem.eql(u8, action_name, "Include"))
        .include
    else if (std.mem.eql(u8, action_name, "Exclude"))
        .exclude
    else
        return null;
    var names: std.ArrayList([]const u8) = .empty;
    if (try doc.getArray(d, "Fields")) |arr| for (arr.items) |item| {
        const s = (try doc.resolve(item)).asString() orelse continue;
        if (names.items.len >= 1024) break;
        try names.append(a, try forms.decodeText(a, s));
    };
    return .{ .action = action, .fields = names.items, .p = p };
}

/// More changed objects than this are not analysed one by one.
const max_objects = 100_000;
/// Objects visited when following references, per analysis.
const max_visits = 200_000;

/// Compare the signed revision `old` with `new`, the current document,
/// object by object. Also lists the fields that `lock` covers that
/// changed. Everything is allocated in `a`.
pub fn analyze(a: Allocator, old: *Document, new: *Document, lock: ?Lock) !Result {
    var st: State = .{ .a = a, .old = old, .new = new, .lock = lock };
    const count = @max(old.slots.items.len, new.slots.items.len);
    var n: u32 = 1;
    while (n < count) : (n += 1) {
        const ov = try old.get(.{ .num = n });
        const nv = try new.get(.{ .num = n });
        if (ov == .null and nv == .null) continue;
        if (isStructural(nv) and (ov == .null or isStructural(ov))) continue;
        if (nv == .null) {
            if (!isStructural(ov) and st.deleted.count() < max_objects) try st.deleted.put(a, n, {});
            continue;
        }
        if (ov != .null and same(ov, nv, 0)) continue;
        if (st.changed.count() == max_objects) {
            try st.add(.other, "more than {d} objects were written", .{max_objects});
            return st.result();
        }
        try st.changed.put(a, n, ov == .null);
    }
    try st.filledReferences();
    const trailer_same = try st.trailer();
    if (st.changed.count() == 0 and st.deleted.count() == 0 and trailer_same) return st.result();
    try st.catalog();
    try st.fields();
    try st.acroForm();
    try st.pages();
    try st.info();
    try st.leftovers();
    return st.result();
}

/// The keys whose values differ between `a` and `b`, references compared
/// by number.
pub fn changedKeys(alloc: Allocator, a: *const Dict, b: *const Dict) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    try diffKeys(alloc, a, b, &out);
    return out.items;
}

fn isStructural(o: Object) bool {
    const d = o.asDict() orelse return false;
    return o == .stream and (d.isType("XRef") or d.isType("ObjStm"));
}

const FieldRec = struct {
    name: []const u8,
    ft: ?[]const u8,
    num: ?u32,
    dict: *Dict,
    widgets: []const u32,
};

const NumSet = std.AutoHashMapUnmanaged(u32, void);

const State = struct {
    a: Allocator,
    old: *Document,
    new: *Document,
    lock: ?Lock,
    /// Changed objects; the value says whether the object is new.
    changed: std.AutoArrayHashMapUnmanaged(u32, bool) = .empty,
    /// Objects of the signed revision that are gone.
    deleted: std.AutoArrayHashMapUnmanaged(u32, void) = .empty,
    /// Changed or deleted objects explained so far.
    handled: NumSet = .empty,
    /// Widget annotations of fields.
    widgets: NumSet = .empty,
    changes: std.ArrayList(Change) = .empty,
    locked: std.ArrayList([]const u8) = .empty,
    visits_left: usize = max_visits,

    fn result(st: *State) Result {
        return .{ .changes = st.changes.items, .locked = st.locked.items, .objects = st.changed.keys() };
    }

    /// New objects that the signed revision already referred to: filling
    /// in a dangling reference changes what the signed revision shows as
    /// much as editing an object does, so they count as changed, not new.
    fn filledReferences(st: *State) !void {
        var created: NumSet = .empty;
        defer created.deinit(st.a);
        for (st.changed.keys(), st.changed.values()) |n, is_new| if (is_new) try created.put(st.a, n, {});
        if (created.count() == 0) return;
        // Every object of the signed revision was loaded above.
        var n: u32 = 1;
        while (n < st.old.slots.items.len) : (n += 1) {
            if (st.old.loaded(n)) |v| try st.refsInto(v, &created, 0);
        }
        for (st.old.trailer.entries.items) |e| try st.refsInto(e.value, &created, 0);
    }

    fn refsInto(st: *State, o: Object, set: *const NumSet, depth: usize) Allocator.Error!void {
        if (depth > 32) return;
        switch (o) {
            .ref => |r| if (set.contains(r.num)) try st.changed.put(st.a, r.num, false),
            .array => |arr| for (arr.items) |item| try st.refsInto(item, set, depth + 1),
            .dict => |d| for (d.entries.items) |e| try st.refsInto(e.value, set, depth + 1),
            .stream => |sm| for (sm.dict.entries.items) |e| try st.refsInto(e.value, set, depth + 1),
            else => {},
        }
    }

    /// The trailer entries that say what the document is: a catalog
    /// swapped for another object, or encryption added, removed or
    /// pointed elsewhere, changes what every object reads as. Whether
    /// they are all the same.
    fn trailer(st: *State) !bool {
        const t_old = st.old.trailer;
        const t_new = st.new.trailer;
        var all_same = true;
        if (!same(t_old.get("Root") orelse .null, t_new.get("Root") orelse .null, 0)) {
            all_same = false;
            try st.add(.other, "the document catalog was replaced (the trailer's /Root)", .{});
        }
        if (!same(t_old.get("Encrypt") orelse .null, t_new.get("Encrypt") orelse .null, 0)) {
            all_same = false;
            try st.add(.other, "the encryption dictionary changed (the trailer's /Encrypt)", .{});
        }
        if (!same(t_old.get("Info") orelse .null, t_new.get("Info") orelse .null, 0)) all_same = false;
        return all_same;
    }

    fn add(st: *State, level: Level, comptime fmt: []const u8, args: anytype) !void {
        const msg = try std.fmt.allocPrint(st.a, fmt, args);
        for (st.changes.items) |*c| if (std.mem.eql(u8, c.text, msg)) {
            c.count += 1;
            if (@backingInt(level) > @backingInt(c.level)) c.level = level;
            return;
        };
        if (st.changes.items.len >= 256) {
            const last = &st.changes.items[st.changes.items.len - 1];
            if (@backingInt(level) > @backingInt(last.level)) last.level = level;
            return;
        }
        try st.changes.append(st.a, .{ .level = level, .text = msg });
    }

    fn lockField(st: *State, field: []const u8) !void {
        const l = st.lock orelse return;
        if (!l.covers(field)) return;
        for (st.locked.items) |n| if (std.mem.eql(u8, n, field)) return;
        if (st.locked.items.len < 256) try st.locked.append(st.a, field);
    }

    fn isChanged(st: *State, o: Object) bool {
        return o == .ref and st.changed.contains(o.ref.num);
    }

    fn isNew(st: *State, n: u32) bool {
        return st.changed.get(n) orelse false;
    }

    /// Explain the changed object `n` itself.
    fn handle(st: *State, n: u32) !void {
        if (st.changed.contains(n)) try st.handled.put(st.a, n, {});
    }

    /// Explain the new objects `o` reaches (through new objects only).
    fn markNew(st: *State, o: Object) Allocator.Error!void {
        return st.markNewDepth(o, 0);
    }

    fn markNewDepth(st: *State, o: Object, depth: usize) Allocator.Error!void {
        if (depth > 32 or st.visits_left == 0) return;
        st.visits_left -= 1;
        switch (o) {
            .ref => |r| {
                if (!st.isNew(r.num)) return;
                if ((try st.handled.getOrPut(st.a, r.num)).found_existing) return;
                const v = st.new.get(r) catch return;
                try st.markNewDepth(v, depth + 1);
            },
            .array => |arr| for (arr.items) |item| try st.markNewDepth(item, depth + 1),
            .dict => |d| for (d.entries.items) |e| try st.markNewDepth(e.value, depth + 1),
            .stream => |s| for (s.dict.entries.items) |e| try st.markNewDepth(e.value, depth + 1),
            else => {},
        }
    }

    /// Explain what `new_root` reaches within `max_refs` references: new
    /// objects, and changed ones that `old_root` reached as well in the
    /// signed revision (the same role).
    fn markRole(st: *State, new_root: Object, old_root: Object, max_refs: usize) !void {
        var before: NumSet = .empty;
        defer before.deinit(st.a);
        try st.reach(st.old, old_root, max_refs, &before, 0);
        var seen: NumSet = .empty;
        defer seen.deinit(st.a);
        try st.roleWalk(new_root, max_refs, &before, &seen, 0);
    }

    fn reach(st: *State, doc: *Document, o: Object, refs_left: usize, out: *NumSet, depth: usize) Allocator.Error!void {
        if (depth > 32 or st.visits_left == 0) return;
        st.visits_left -= 1;
        switch (o) {
            .ref => |r| {
                if ((try out.getOrPut(st.a, r.num)).found_existing) return;
                if (refs_left == 0) return;
                const v = doc.get(r) catch return;
                try st.reach(doc, v, refs_left - 1, out, depth + 1);
            },
            .array => |arr| for (arr.items) |item| try st.reach(doc, item, refs_left, out, depth + 1),
            .dict => |d| for (d.entries.items) |e| try st.reach(doc, e.value, refs_left, out, depth + 1),
            .stream => |s| for (s.dict.entries.items) |e| try st.reach(doc, e.value, refs_left, out, depth + 1),
            else => {},
        }
    }

    fn roleWalk(st: *State, o: Object, refs_left: usize, before: *const NumSet, seen: *NumSet, depth: usize) Allocator.Error!void {
        if (depth > 32 or st.visits_left == 0) return;
        st.visits_left -= 1;
        switch (o) {
            .ref => |r| {
                if (st.isNew(r.num)) return st.markNew(o);
                if ((try seen.getOrPut(st.a, r.num)).found_existing) return;
                if (!before.contains(r.num)) return;
                try st.handle(r.num);
                if (refs_left == 0) return;
                const v = st.new.get(r) catch return;
                try st.roleWalk(v, refs_left - 1, before, seen, depth + 1);
            },
            .array => |arr| for (arr.items) |item| try st.roleWalk(item, refs_left, before, seen, depth + 1),
            .dict => |d| for (d.entries.items) |e| try st.roleWalk(e.value, refs_left, before, seen, depth + 1),
            .stream => |s| for (s.dict.entries.items) |e| try st.roleWalk(e.value, refs_left, before, seen, depth + 1),
            else => {},
        }
    }

    fn catalog(st: *State) !void {
        const nc = st.new.catalog() catch return;
        const oc = st.old.catalog() catch return;
        if (st.new.trailer.get("Root")) |r| if (r == .ref) try st.handle(r.ref.num);
        var keys = try keyUnion(st.a, oc, nc);
        defer keys.deinit(st.a);
        var version = false;
        for (keys.keys()) |k| {
            const ov = oc.get(k) orelse Object.null;
            const nv = nc.get(k) orelse Object.null;
            if (eql(k, "AcroForm")) continue;
            if (eql(k, "DSS")) {
                if (same(ov, nv, 0) and !st.reachesChanged(nv, 6)) continue;
                try st.markRole(nv, ov, 6);
                try st.add(.lta, "validation data (DSS) added", .{});
            } else if (eql(k, "Metadata")) {
                if (same(ov, nv, 0) and !st.isChanged(nv)) continue;
                try st.markRole(nv, ov, 1);
                try st.add(.lta, "XMP metadata", .{});
            } else if (eql(k, "Extensions") or eql(k, "Version")) {
                if (same(ov, nv, 0) and !st.reachesChanged(nv, 2)) continue;
                try st.markRole(nv, ov, 2);
                if (!version) try st.add(.lta, "the PDF version or extensions", .{});
                version = true;
            } else if (eql(k, "Pages")) {
                if (same(ov, nv, 0)) continue;
                try st.add(.other, "the page tree was replaced", .{});
            } else {
                if (same(ov, nv, 0)) continue;
                try st.markNew(nv);
                try st.add(.other, "document catalog: /{s} changed", .{k});
            }
        }
    }

    fn collect(st: *State, doc: *Document) !std.StringArrayHashMapUnmanaged(FieldRec) {
        var out: std.StringArrayHashMapUnmanaged(FieldRec) = .empty;
        const cat = doc.catalog() catch return out;
        const af = (doc.getDict(cat, "AcroForm") catch null) orelse return out;
        const fields_arr = (doc.getArray(af, "Fields") catch null) orelse return out;
        var seen: std.AutoHashMapUnmanaged(usize, void) = .empty;
        defer seen.deinit(st.a);
        for (fields_arr.items) |item| try st.visit(doc, item, "", null, &out, &seen, 0);
        return out;
    }

    fn visit(st: *State, doc: *Document, item: Object, prefix: []const u8, ft_in: ?[]const u8, out: *std.StringArrayHashMapUnmanaged(FieldRec), seen: *std.AutoHashMapUnmanaged(usize, void), depth: usize) !void {
        if (depth > 32 or out.count() >= 10_000 or st.visits_left == 0) return;
        st.visits_left -= 1;
        const d = (doc.resolveDict(item) catch null) orelse return;
        if ((try seen.getOrPut(st.a, @intFromPtr(d))).found_existing) return;
        const num: ?u32 = if (item == .ref) item.ref.num else null;
        const name = if (doc.getString(d, "T") catch null) |t| blk: {
            const part = try forms.decodeText(st.a, t);
            break :blk if (prefix.len > 0) try std.fmt.allocPrint(st.a, "{s}.{s}", .{ prefix, part }) else part;
        } else prefix;
        const ft = (doc.getName(d, "FT") catch null) orelse ft_in;
        var widgets: std.ArrayList(u32) = .empty;
        if (num) |n| if (isWidget(d)) try widgets.append(st.a, n);
        if (doc.getArray(d, "Kids") catch null) |kids| {
            if ((try seen.getOrPut(st.a, @intFromPtr(kids))).found_existing) return;
            for (kids.items) |k| {
                const kd = (doc.resolveDict(k) catch null) orelse continue;
                if (kd.contains("T")) {
                    try st.visit(doc, k, name, ft, out, seen, depth + 1);
                } else if (k == .ref and widgets.items.len < 1024) try widgets.append(st.a, k.ref.num);
            }
        }
        if (name.len == 0) return;
        const gop = try out.getOrPut(st.a, name);
        if (gop.found_existing) return;
        gop.value_ptr.* = .{ .name = name, .ft = ft, .num = num, .dict = d, .widgets = widgets.items };
    }

    fn fields(st: *State) !void {
        const olds = try st.collect(st.old);
        const news = try st.collect(st.new);
        // The field tree's own dictionaries and Kids arrays.
        for (news.values()) |nf| {
            const of = olds.get(nf.name);
            if (nf.num) |n| if (st.isNew(n) or (of != null and of.?.num == n)) try st.handle(n);
            const kids = nf.dict.get("Kids") orelse continue;
            const old_kids = if (of) |f| f.dict.get("Kids") orelse Object.null else Object.null;
            if (kids == .ref and (st.isNew(kids.ref.num) or same(kids, old_kids, 0))) try st.handle(kids.ref.num);
        }
        for (news.values()) |nf| {
            const of = olds.get(nf.name) orelse {
                try st.addedField(nf);
                continue;
            };
            try st.changedField(of, nf);
        }
        for (olds.values()) |of| {
            if (news.contains(of.name)) continue;
            try st.lockField(of.name);
            try st.add(.other, "form field {s} removed", .{of.name});
        }
    }

    fn addedField(st: *State, nf: FieldRec) !void {
        const is_sig = if (nf.ft) |f| eql(f, "Sig") else false;
        const v = st.new.resolveDict(nf.dict.get("V") orelse .null) catch null;
        if (!is_sig) {
            try st.add(.other, "form field {s} added", .{nf.name});
        } else if (v != null and v.?.isType("DocTimeStamp")) {
            try st.add(.lta, "document time stamp added", .{});
        } else if (v != null) {
            try st.add(.form_filling, "signature field {s} added and signed", .{nf.name});
        } else {
            try st.add(if (try st.anyVisible(nf.widgets)) .form_filling else .lta, "empty signature field {s} added", .{nf.name});
        }
        try st.markNew(.{ .dict = nf.dict });
        for (nf.widgets) |w| {
            try st.widgets.put(st.a, w, {});
            try st.markNew(.{ .ref = .{ .num = w } });
        }
    }

    fn changedField(st: *State, of: FieldRec, nf: FieldRec) !void {
        const is_sig = if (nf.ft) |f| eql(f, "Sig") else false;
        // Which keys of the field and its widgets changed.
        var keys: std.ArrayList([]const u8) = .empty;
        try diffKeys(st.a, of.dict, nf.dict, &keys);
        for (nf.widgets) |w| {
            try st.widgets.put(st.a, w, {});
            if (nf.num != null and w == nf.num.?) continue;
            if (std.mem.indexOfScalar(u32, of.widgets, w) == null) {
                try keys.append(st.a, "Kids");
                continue;
            }
            if (!st.changed.contains(w)) continue;
            const nw = (st.new.resolveDict(.{ .ref = .{ .num = w } }) catch null) orelse continue;
            const ow = (st.old.resolveDict(.{ .ref = .{ .num = w } }) catch null) orelse continue;
            try diffKeys(st.a, ow, nw, &keys);
            try st.handle(w);
        }
        if (nf.widgets.len != of.widgets.len) try keys.append(st.a, "Kids");
        const ov = of.dict.get("V") orelse Object.null;
        const nv = nf.dict.get("V") orelse Object.null;
        // A signature value edited in place.
        const sig_rewritten = is_sig and nv == .ref and ov == .ref and nv.ref.num == ov.ref.num and st.changed.contains(nv.ref.num);
        var ap_changed = false;
        for (nf.widgets) |w| {
            const nw = (st.new.resolveDict(.{ .ref = .{ .num = w } }) catch null) orelse continue;
            const ow = (st.old.resolveDict(.{ .ref = .{ .num = w } }) catch null) orelse continue;
            const nap = nw.get("AP") orelse Object.null;
            if (st.reachesChanged(nap, 3)) {
                ap_changed = true;
                try st.markRole(nap, ow.get("AP") orelse .null, 2);
            }
        }
        if (keys.items.len == 0 and !sig_rewritten and !ap_changed and !st.isChanged(nv)) return;
        try st.lockField(nf.name);
        var structural: ?[]const u8 = null;
        for (keys.items) |k| {
            if (!eql(k, "V") and !eql(k, "AS") and !eql(k, "AP")) structural = k;
        }
        if (sig_rewritten or (is_sig and ov != .null and !same(ov, nv, 0))) {
            if (nv == .ref) try st.handle(nv.ref.num);
            try st.add(.other, "the signature value of {s} changed", .{nf.name});
        } else if (structural) |k| {
            try st.add(.other, "form field {s}: /{s} changed", .{ nf.name, k });
        } else if (is_sig and ov == .null and nv != .null) {
            const v = st.new.resolveDict(nv) catch null;
            if (v != null and v.?.isType("DocTimeStamp")) try st.add(.lta, "document time stamp added", .{}) else try st.add(.form_filling, "signature field {s} signed", .{nf.name});
        } else {
            try st.add(.form_filling, "form field {s} filled in", .{nf.name});
        }
        try st.markNew(nv);
        // A value stream (rich text) edited in place.
        if (!is_sig and st.isChanged(nv)) try st.handle(nv.ref.num);
    }

    /// Whether `o` reaches a changed object within `max_refs` references.
    fn reachesChanged(st: *State, o: Object, max_refs: usize) bool {
        return st.reachesDepth(o, max_refs, 0);
    }

    fn reachesDepth(st: *State, o: Object, refs_left: usize, depth: usize) bool {
        if (depth > 16 or st.visits_left == 0) return false;
        st.visits_left -= 1;
        switch (o) {
            .ref => |r| {
                if (st.changed.contains(r.num)) return true;
                if (refs_left == 0) return false;
                const v = st.new.get(r) catch return false;
                return st.reachesDepth(v, refs_left - 1, depth + 1);
            },
            .array => |arr| {
                for (arr.items) |item| if (st.reachesDepth(item, refs_left, depth + 1)) return true;
            },
            .dict => |d| {
                for (d.entries.items) |e| if (st.reachesDepth(e.value, refs_left, depth + 1)) return true;
            },
            .stream => |s| {
                for (s.dict.entries.items) |e| if (st.reachesDepth(e.value, refs_left, depth + 1)) return true;
            },
            else => {},
        }
        return false;
    }

    fn anyVisible(st: *State, widgets: []const u32) !bool {
        for (widgets) |w| {
            const wd = (st.new.resolveDict(.{ .ref = .{ .num = w } }) catch null) orelse continue;
            const r = (st.new.getArray(wd, "Rect") catch null) orelse continue;
            if (r.items.len != 4) continue;
            const x0 = r.items[0].asNumber() orelse 0;
            const y0 = r.items[1].asNumber() orelse 0;
            const x1 = r.items[2].asNumber() orelse 0;
            const y1 = r.items[3].asNumber() orelse 0;
            if (@abs(x1 - x0) >= 1 and @abs(y1 - y0) >= 1) return true;
        }
        return false;
    }

    fn acroForm(st: *State) !void {
        const nc = st.new.catalog() catch return;
        const oc = st.old.catalog() catch return;
        const naf_obj = nc.get("AcroForm") orelse return;
        const oaf_obj = oc.get("AcroForm") orelse Object.null;
        if (naf_obj == .ref and (st.isNew(naf_obj.ref.num) or (oaf_obj == .ref and oaf_obj.ref.num == naf_obj.ref.num))) try st.handle(naf_obj.ref.num);
        const naf = (st.new.resolveDict(naf_obj) catch null) orelse return;
        if (naf.get("Fields")) |f| if (f == .ref) try st.handle(f.ref.num);
        const oaf = (st.old.resolveDict(oaf_obj) catch null) orelse {
            // A form added since: its fields are reported one by one.
            try st.markNew(naf.get("DR") orelse .null);
            return;
        };
        var keys = try keyUnion(st.a, oaf, naf);
        defer keys.deinit(st.a);
        for (keys.keys()) |k| {
            const ov = oaf.get(k) orelse Object.null;
            const nv = naf.get(k) orelse Object.null;
            if (eql(k, "Fields")) continue;
            if (same(ov, nv, 0) and !st.reachesChanged(nv, 2)) continue;
            if (eql(k, "SigFlags")) {
                try st.add(.lta, "the form's signature flags", .{});
            } else if (eql(k, "XFA")) {
                try st.xfa(ov, nv);
            } else if (eql(k, "NeedAppearances") or eql(k, "DR") or eql(k, "DA")) {
                try st.markRole(nv, ov, 2);
                try st.add(.form_filling, "form defaults (/{s})", .{k});
            } else {
                try st.markNew(nv);
                try st.add(.other, "form dictionary: /{s} changed", .{k});
            }
        }
    }

    /// An XFA form's packets: new form data (the datasets packet) is
    /// form filling; any other packet changed is not.
    fn xfa(st: *State, ov: Object, nv: Object) !void {
        const oa = (st.old.resolve(ov) catch @as(Object, .null)).asArray();
        const na = (st.new.resolve(nv) catch @as(Object, .null)).asArray();
        if (oa == null or na == null or oa.?.items.len != na.?.items.len or na.?.items.len % 2 != 0) {
            try st.markNew(nv);
            try st.add(.other, "the XFA form changed", .{});
            return;
        }
        if (nv == .ref and same(ov, nv, 0)) try st.handle(nv.ref.num);
        var i: usize = 0;
        while (i < na.?.items.len) : (i += 2) {
            const packet = (st.new.resolve(na.?.items[i]) catch @as(Object, .null)).asString() orelse "";
            const old_packet = (st.old.resolve(oa.?.items[i]) catch @as(Object, .null)).asString() orelse "";
            const o = oa.?.items[i + 1];
            const n = na.?.items[i + 1];
            if (same(o, n, 0) and !st.isChanged(n)) continue;
            if (eql(packet, "datasets") and eql(old_packet, "datasets") and n == .ref and (st.isNew(n.ref.num) or same(o, n, 0))) {
                try st.handle(n.ref.num);
                try st.markNew(n);
                try st.add(.form_filling, "XFA form data", .{});
            } else {
                try st.markNew(n);
                try st.add(.other, "the XFA form changed ({s})", .{if (packet.len > 0 and packet.len <= 32) packet else "a packet"});
            }
        }
    }

    fn pages(st: *State) !void {
        const np = st.new.pages() catch return;
        const op = st.old.pages() catch return;
        var old_set: NumSet = .empty;
        defer old_set.deinit(st.a);
        for (op) |r| try old_set.put(st.a, r.num, {});
        var same_tree = np.len == op.len;
        if (same_tree) for (np, op) |x, y| {
            if (x.num != y.num) same_tree = false;
        };
        if (!same_tree) {
            if (np.len != op.len) {
                try st.add(.other, "pages added or removed ({d} pages, {d} when signed)", .{ np.len, op.len });
            } else try st.add(.other, "pages reordered or replaced", .{});
        }
        // Page tree nodes.
        for (st.changed.keys(), st.changed.values()) |n, created| {
            if (created) continue;
            const d = (st.new.resolveDict(.{ .ref = .{ .num = n } }) catch null) orelse continue;
            if (!d.isType("Pages")) continue;
            const od = (st.old.resolveDict(.{ .ref = .{ .num = n } }) catch null) orelse continue;
            if (!od.isType("Pages")) continue;
            try st.handle(n);
            var keys: std.ArrayList([]const u8) = .empty;
            try diffKeys(st.a, od, d, &keys);
            for (keys.items) |k| {
                // Kids and Count change with the pages, reported above.
                if (eql(k, "Kids") or eql(k, "Count")) {
                    if (d.get(k)) |kv| try st.markNew(kv);
                    continue;
                }
                try st.add(.other, "page tree: /{s} changed (inherited by its pages)", .{k});
            }
            if (d.get("Kids")) |kv| if (kv == .ref) try st.handle(kv.ref.num);
        }
        for (np, 0..) |ref, i| {
            if (!old_set.contains(ref.num)) {
                try st.markNew(.{ .ref = ref });
                continue;
            }
            const nd = (st.new.resolveDict(.{ .ref = ref }) catch null) orelse continue;
            var annots_changed = st.isChanged(nd.get("Annots") orelse .null);
            // Most pages of a long document are untouched.
            if (!annots_changed and !st.changed.contains(ref.num)) {
                const annots = (st.new.getArray(nd, "Annots") catch null) orelse continue;
                const touched = for (annots.items) |item| {
                    if (st.isChanged(item)) break true;
                } else false;
                if (!touched) continue;
            }
            const od = (st.old.resolveDict(.{ .ref = ref }) catch null) orelse continue;
            if (st.changed.contains(ref.num)) {
                try st.handle(ref.num);
                var keys: std.ArrayList([]const u8) = .empty;
                try diffKeys(st.a, od, nd, &keys);
                for (keys.items) |k| {
                    if (eql(k, "Annots")) {
                        annots_changed = true;
                    } else if (eql(k, "Contents")) {
                        try st.add(.other, "page {d}: content changed", .{i + 1});
                    } else if (eql(k, "Rotate")) {
                        try st.add(.other, "page {d} rotated", .{i + 1});
                    } else if (isBox(k)) {
                        try st.add(.other, "page {d} resized (/{s})", .{ i + 1, k });
                    } else if (eql(k, "Resources")) {
                        try st.add(.other, "page {d}: resources changed", .{i + 1});
                    } else {
                        try st.add(.other, "page {d}: /{s} changed", .{ i + 1, k });
                    }
                }
            }
            if (annots_changed) try st.annotations(i, od, nd);
            // Annotations edited in place.
            const annots = (st.new.getArray(nd, "Annots") catch null) orelse continue;
            for (annots.items) |item| {
                if (item != .ref or st.isNew(item.ref.num) or !st.changed.contains(item.ref.num)) continue;
                if (st.widgets.contains(item.ref.num) or st.handled.contains(item.ref.num)) continue;
                const ad = (st.new.resolveDict(item) catch null) orelse continue;
                const old_ad = (st.old.resolveDict(item) catch null) orelse continue;
                try st.handle(item.ref.num);
                if (isWidget(ad) or isWidget(old_ad)) {
                    try st.add(.other, "page {d}: a form field widget changed", .{i + 1});
                } else {
                    try st.markRole(ad.get("AP") orelse .null, old_ad.get("AP") orelse .null, 2);
                    try st.markNew(.{ .dict = ad });
                    try st.add(.annotations, "page {d}: {s} changed", .{ i + 1, annotKind(ad) });
                }
            }
        }
    }

    fn annotations(st: *State, page: usize, od: *Dict, nd: *Dict) !void {
        const no_annots: Array = .empty;
        const oa = (st.old.getArray(od, "Annots") catch null) orelse &no_annots;
        const na = (st.new.getArray(nd, "Annots") catch null) orelse &no_annots;
        if (nd.get("Annots")) |v| if (v == .ref) try st.handle(v.ref.num);
        var before: NumSet = .empty;
        defer before.deinit(st.a);
        var after: NumSet = .empty;
        defer after.deinit(st.a);
        for (oa.items) |item| if (item == .ref) try before.put(st.a, item.ref.num, {});
        for (na.items) |item| if (item == .ref) try after.put(st.a, item.ref.num, {});
        for (na.items) |item| {
            if (item != .ref) {
                if (item == .dict and !containsDict(oa, item.dict)) try st.add(.annotations, "page {d}: {s} added", .{ page + 1, annotKind(item.dict) });
                continue;
            }
            if (before.contains(item.ref.num)) continue;
            const ad = (st.new.resolveDict(item) catch null) orelse continue;
            if (st.widgets.contains(item.ref.num)) continue;
            if (isWidget(ad)) {
                try st.add(.other, "page {d}: a form field widget added", .{page + 1});
            } else if (st.isNew(item.ref.num)) {
                try st.markNew(item);
                try st.add(.annotations, "page {d}: {s} added", .{ page + 1, annotKind(ad) });
            } else {
                // An existing object made an annotation of this page.
                try st.add(.other, "page {d}: {s} moved here", .{ page + 1, annotKind(ad) });
            }
        }
        for (oa.items) |item| {
            if (item != .ref or after.contains(item.ref.num)) continue;
            const ad = (st.old.resolveDict(item) catch null) orelse continue;
            if (isWidget(ad)) {
                try st.add(.other, "page {d}: a form field widget removed", .{page + 1});
            } else {
                // Freed along with it, if it was.
                try st.handled.put(st.a, item.ref.num, {});
                if (ad.get("Popup")) |p| if (p == .ref) try st.handled.put(st.a, p.ref.num, {});
                try st.add(.annotations, "page {d}: {s} removed", .{ page + 1, annotKind(ad) });
            }
        }
    }

    fn info(st: *State) !void {
        const nv = st.new.trailer.get("Info") orelse return;
        const ov = st.old.trailer.get("Info") orelse Object.null;
        if (same(ov, nv, 0) and !st.isChanged(nv)) return;
        try st.markRole(nv, ov, 1);
        try st.add(.lta, "document information (title, author, ...)", .{});
    }

    fn leftovers(st: *State) !void {
        const unexplained = for (st.changed.keys(), st.changed.values()) |n, created| {
            if (!created and !st.handled.contains(n)) break true;
        } else false;
        // Content streams of the signed revision's pages, by number.
        var content: std.AutoHashMapUnmanaged(u32, usize) = .empty;
        defer content.deinit(st.a);
        const op = if (unexplained) st.old.pages() catch &.{} else &.{};
        for (op, 0..) |ref, i| {
            const pd = (st.old.resolveDict(.{ .ref = ref }) catch null) orelse continue;
            const c = pd.get("Contents") orelse continue;
            switch (c) {
                .ref => |r| {
                    try content.put(st.a, r.num, i);
                    // An indirect array of streams.
                    const cv = st.old.get(r) catch continue;
                    if (cv.asArray()) |arr| for (arr.items) |item| if (item == .ref) try content.put(st.a, item.ref.num, i);
                },
                .array => |arr| for (arr.items) |item| if (item == .ref) try content.put(st.a, item.ref.num, i),
                else => {},
            }
        }
        for (st.changed.keys(), st.changed.values()) |n, created| {
            // New objects are used only through existing objects, which
            // are reported when they change.
            if (created or st.handled.contains(n)) continue;
            const o = st.new.get(.{ .num = n }) catch continue;
            if (content.get(n)) |i| {
                try st.add(.other, "page {d}: content changed", .{i + 1});
                continue;
            }
            const d = o.asDict();
            if (d != null and (d.?.isType("Sig") or d.?.isType("DocTimeStamp"))) {
                try st.add(.other, "a signature value changed", .{});
            } else if (o == .dict and isAnnotation(d.?)) {
                try st.add(.annotations, "{s} changed", .{annotKind(d.?)});
            } else {
                try st.add(.other, "{s} changed", .{kindOf(o)});
            }
        }
        var freed: usize = 0;
        for (st.deleted.keys()) |n| {
            if (!st.handled.contains(n)) freed += 1;
        }
        if (freed > 0) try st.add(.other, "{d} object(s) deleted", .{freed});
    }
};

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn containsDict(arr: *const Array, d: *Dict) bool {
    for (arr.items) |item| if (item == .dict and item.dict == d) return true;
    return false;
}

fn isWidget(d: *const Dict) bool {
    const st = d.getName("Subtype") orelse return false;
    return eql(st, "Widget");
}

fn isAnnotation(d: *const Dict) bool {
    if (!d.contains("Rect")) return false;
    const st = d.getName("Subtype") orelse return false;
    return !eql(st, "Widget") and !eql(st, "Form") and !eql(st, "Image") and !eql(st, "PS");
}

fn isBox(k: []const u8) bool {
    for ([_][]const u8{ "MediaBox", "CropBox", "BleedBox", "TrimBox", "ArtBox", "UserUnit" }) |b| if (eql(k, b)) return true;
    return false;
}

fn annotKind(d: *const Dict) []const u8 {
    const st = d.getName("Subtype") orelse return "an annotation";
    const table = [_][2][]const u8{
        .{ "Text", "a comment" },               .{ "FreeText", "a text box" },   .{ "Highlight", "a highlight" },
        .{ "Underline", "an underline" },       .{ "StrikeOut", "a strikeout" }, .{ "Squiggly", "a squiggly underline" },
        .{ "Ink", "a drawing" },                .{ "Square", "a rectangle" },    .{ "Circle", "an ellipse" },
        .{ "Stamp", "a stamp" },                .{ "Link", "a link" },           .{ "Popup", "a pop-up note" },
        .{ "Line", "a line" },                  .{ "Polygon", "a polygon" },     .{ "PolyLine", "a polyline" },
        .{ "FileAttachment", "an attachment" },
    };
    for (table) |e| if (eql(st, e[0])) return e[1];
    return "an annotation";
}

fn kindOf(o: Object) []const u8 {
    const d = o.asDict() orelse return "an object";
    if (d.isType("Font") or d.isType("FontDescriptor")) return "a font";
    if (d.isType("Page")) return "a page";
    if (d.isType("Annot")) return "an annotation";
    if (d.getName("Subtype")) |st| {
        if (eql(st, "Image")) return "an image";
        if (eql(st, "Form")) return "a form XObject";
    }
    if (o == .stream) return "a stream";
    return "an object";
}

/// Keys of `a` and `b` together, in order of appearance.
fn keyUnion(alloc: Allocator, a: *const Dict, b: *const Dict) !std.StringArrayHashMapUnmanaged(void) {
    var keys: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (a.entries.items) |e| try keys.put(alloc, e.key, {});
    for (b.entries.items) |e| try keys.put(alloc, e.key, {});
    return keys;
}

/// Append the keys whose values differ between `a` and `b`.
fn diffKeys(alloc: Allocator, a: *const Dict, b: *const Dict, out: *std.ArrayList([]const u8)) !void {
    var keys = try keyUnion(alloc, a, b);
    defer keys.deinit(alloc);
    for (keys.keys()) |k| {
        if (!same(a.get(k) orelse .null, b.get(k) orelse .null, 0)) try out.append(alloc, k);
    }
}

/// Whether two objects are equal, references compared by number.
pub fn same(a: Object, b: Object, depth: usize) bool {
    if (depth > 64) return false;
    switch (a) {
        .null => return b == .null,
        .boolean => |x| return b == .boolean and b.boolean == x,
        .integer, .real => {
            if (b != .integer and b != .real) return false;
            return a.asNumber().? == b.asNumber().?;
        },
        .string => |s| return b == .string and eql(s.bytes, b.string.bytes),
        .name => |n| return b == .name and eql(n, b.name),
        .ref => |r| return b == .ref and b.ref.num == r.num,
        .array => |x| {
            if (b != .array or b.array.items.len != x.items.len) return false;
            for (x.items, b.array.items) |p, q| if (!same(p, q, depth + 1)) return false;
            return true;
        },
        .dict => |x| return b == .dict and sameDict(x, b.dict, depth),
        .stream => |s| return b == .stream and eql(s.data, b.stream.data) and sameDict(s.dict, b.stream.dict, depth),
    }
}

fn sameDict(a: *const Dict, b: *const Dict, depth: usize) bool {
    if (a.count() != b.count()) return false;
    for (a.entries.items) |e| {
        const v = b.get(e.key) orelse return false;
        if (!same(e.value, v, depth + 1)) return false;
    }
    return true;
}

test "locks" {
    const t = std.testing;
    const include: Lock = .{ .action = .include, .fields = &.{ "Name", "addr" } };
    try t.expect(include.covers("Name"));
    try t.expect(include.covers("addr.street"));
    try t.expect(!include.covers("Names"));
    try t.expect(!include.covers("Other"));
    const exclude: Lock = .{ .action = .exclude, .fields = &.{"Name"} };
    try t.expect(!exclude.covers("Name"));
    try t.expect(exclude.covers("Other"));
    try t.expect((Lock{ .action = .all }).covers("Anything"));
    try t.expectEqual(Level.lta, Level.permittedBy(1));
    try t.expectEqual(Level.form_filling, Level.permittedBy(2));
    try t.expectEqual(Level.annotations, Level.permittedBy(3));
}

test same {
    const t = std.testing;
    try t.expect(same(.{ .integer = 2 }, .{ .real = 2.0 }, 0));
    try t.expect(!same(.{ .integer = 2 }, .{ .name = "2" }, 0));
    try t.expect(same(.{ .ref = .{ .num = 4, .gen = 0 } }, .{ .ref = .{ .num = 4, .gen = 1 } }, 0));
    try t.expect(!same(.null, .{ .boolean = false }, 0));
}
