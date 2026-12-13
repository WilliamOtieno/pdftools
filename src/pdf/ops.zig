//! High-level page operations (pdftk-style): assemble/merge, select,
//! rotate, insert, overlay (stamp/background), image placement, and
//! pdfjam-style imposition.

const std = @import("std");
const Allocator = std.mem.Allocator;
const obj = @import("object.zig");
const document = @import("document.zig");
const pagespec = @import("pagespec.zig");
const importer_mod = @import("importer.zig");
const nametree = @import("nametree.zig");
const image = @import("image.zig");
const Document = document.Document;
const Importer = importer_mod.Importer;
const Object = obj.Object;
const Dict = obj.Dict;
const Ref = obj.Ref;

pub const Error = document.Error || error{ NoInputPages, NotImplemented } || std.Io.Writer.Error;

// Geometry

/// Affine matrix [a b c d e f]; points are row vectors: p' = p · M.
pub const Matrix = struct {
    a: f64 = 1,
    b: f64 = 0,
    c: f64 = 0,
    d: f64 = 1,
    e: f64 = 0,
    f: f64 = 0,

    pub const identity: Matrix = .{};

    pub fn translate(x: f64, y: f64) Matrix {
        return .{ .e = x, .f = y };
    }

    pub fn scale(sx: f64, sy: f64) Matrix {
        return .{ .a = sx, .d = sy };
    }

    /// Clockwise rotation (as seen on screen with y pointing up) by a
    /// multiple of 90 degrees.
    pub fn rotateCw(deg: i64) Matrix {
        return switch (@mod(deg, 360)) {
            90 => .{ .a = 0, .b = -1, .c = 1, .d = 0 },
            180 => .{ .a = -1, .b = 0, .c = 0, .d = -1 },
            270 => .{ .a = 0, .b = 1, .c = -1, .d = 0 },
            else => .{},
        };
    }

    /// `m` followed by `n`.
    pub fn then(m: Matrix, n: Matrix) Matrix {
        return .{
            .a = m.a * n.a + m.b * n.c,
            .b = m.a * n.b + m.b * n.d,
            .c = m.c * n.a + m.d * n.c,
            .d = m.c * n.b + m.d * n.d,
            .e = m.e * n.a + m.f * n.c + n.e,
            .f = m.e * n.b + m.f * n.d + n.f,
        };
    }

    pub fn apply(m: Matrix, x: f64, y: f64) [2]f64 {
        return .{ x * m.a + y * m.c + m.e, x * m.b + y * m.d + m.f };
    }

    /// Bounding box of a transformed rectangle.
    pub fn transformRect(m: Matrix, r: [4]f64) [4]f64 {
        const pts = [_][2]f64{ m.apply(r[0], r[1]), m.apply(r[2], r[1]), m.apply(r[0], r[3]), m.apply(r[2], r[3]) };
        var out: [4]f64 = .{ pts[0][0], pts[0][1], pts[0][0], pts[0][1] };
        for (pts[1..]) |p| {
            out[0] = @min(out[0], p[0]);
            out[1] = @min(out[1], p[1]);
            out[2] = @max(out[2], p[0]);
            out[3] = @max(out[3], p[1]);
        }
        return out;
    }

    pub fn itextRounded(m: Matrix) Matrix {
        const r = obj.itextRound;
        return .{ .a = r(m.a), .b = r(m.b), .c = r(m.c), .d = r(m.d), .e = r(m.e), .f = r(m.f) };
    }

    pub fn write(m: Matrix, w: *std.Io.Writer) std.Io.Writer.Error!void {
        for ([_]f64{ m.a, m.b, m.c, m.d, m.e, m.f }) |v| {
            try obj.writeReal(w, v);
            try w.writeByte(' ');
        }
        try w.writeAll("cm");
    }
};

pub const FitMode = enum {
    /// Scale to fit preserving aspect ratio, centered.
    fit,
    /// Scale to fill the target exactly (aspect ratio not preserved).
    stretch,
    /// No scaling, centered.
    center,
};

/// Matrix mapping `src` (rotated clockwise by `rot` degrees) into `dst`.
pub fn fitMatrix(src: [4]f64, rot: i64, dst: [4]f64, mode: FitMode) Matrix {
    var m = Matrix.translate(-src[0], -src[1]).then(Matrix.rotateCw(rot));
    const rb = m.transformRect(src);
    m = m.then(Matrix.translate(-rb[0], -rb[1]));
    const w = rb[2] - rb[0];
    const h = rb[3] - rb[1];
    const dw = dst[2] - dst[0];
    const dh = dst[3] - dst[1];
    var sx: f64 = 1;
    var sy: f64 = 1;
    if (w > 0 and h > 0) switch (mode) {
        .fit => {
            sx = @min(dw / w, dh / h);
            sy = sx;
        },
        .stretch => {
            sx = dw / w;
            sy = dh / h;
        },
        .center => {},
    };
    m = m.then(Matrix.scale(sx, sy));
    return m.then(Matrix.translate(dst[0] + (dw - w * sx) / 2, dst[1] + (dh - h * sy) / 2));
}

// Page content helpers

pub const ContentPosition = enum { before, after };

/// Add a content stream to a page, before or after the existing content.
pub fn addContent(doc: *Document, page: *Dict, data: []const u8, pos: ContentPosition) Error!void {
    const a = doc.allocator();
    const new_ref = try doc.addStream(null, try a.dupe(u8, data));
    const arr = try a.create(obj.Array);
    arr.* = .empty;
    if (pos == .before) try arr.append(a, .{ .ref = new_ref });
    if (page.get("Contents")) |c| {
        const r = try doc.resolve(c);
        switch (r) {
            .array => |existing| try arr.appendSlice(a, existing.items),
            .stream => try arr.append(a, c),
            else => {},
        }
    }
    if (pos == .after) try arr.append(a, .{ .ref = new_ref });
    try page.put(a, "Contents", .{ .array = arr });
}

/// Wrap the existing page content in q ... Q so that content added after
/// it starts from the default graphics state.
pub fn isolateContent(doc: *Document, page: *Dict) Error!void {
    if (page.get("Contents") == null) return;
    try addContent(doc, page, "q\n", .before);
    try addContent(doc, page, "\nQ\n", .after);
}

/// Register an XObject in the page resources under a fresh name.
pub fn addXObject(doc: *Document, page: *Dict, xobj: Ref, prefix: []const u8) Error![]const u8 {
    const a = doc.allocator();
    try doc.materializeInherited(page);
    const res = (try doc.getDict(page, "Resources")) orelse blk: {
        const d = try Dict.create(a);
        try page.put(a, "Resources", .{ .dict = d });
        break :blk d;
    };
    const xo = (try doc.getDict(res, "XObject")) orelse blk: {
        const d = try Dict.create(a);
        try res.put(a, "XObject", .{ .dict = d });
        break :blk d;
    };
    var n: usize = 1;
    while (true) : (n += 1) {
        const name = try std.fmt.allocPrint(a, "{s}{d}", .{ prefix, n });
        if (!xo.contains(name)) {
            try xo.put(a, name, .{ .ref = xobj });
            return name;
        }
    }
}

/// `q <m> cm /name Do Q`
fn drawXObjectOps(alloc: Allocator, m: Matrix, name: []const u8) Error![]u8 {
    var aw: std.Io.Writer.Allocating = .init(alloc);
    try aw.writer.writeAll("q ");
    try m.write(&aw.writer);
    try aw.writer.writeAll(" ");
    try obj.writeName(&aw.writer, name);
    try aw.writer.writeAll(" Do Q\n");
    return aw.toOwnedSlice();
}

pub const PageForm = struct {
    ref: Ref,
    bbox: [4]f64,
    rotation: i64,
};

/// Turn a page of `src` into a Form XObject in `dst`. `im` must be an
/// importer from src to dst when they differ, and null when they are the
/// same document.
pub fn pageToForm(dst: *Document, src: *Document, im: ?*Importer, page_index: usize) Error!PageForm {
    const a = dst.allocator();
    const sp = try src.pageDict(page_index);
    const crop = try src.pageCropBox(sp);
    const rot = try src.pageRotation(sp);

    const fd = try Dict.create(a);
    try fd.put(a, "Type", .{ .name = "XObject" });
    try fd.put(a, "Subtype", .{ .name = "Form" });
    try fd.put(a, "BBox", try Object.rect(a, crop));
    if (try src.pageAttr(sp, "Resources")) |res| {
        try fd.put(a, "Resources", if (im) |i| try i.importObject(res) else res);
    }
    if (sp.get("Group")) |g| try fd.put(a, "Group", if (im) |i| try i.importObject(g) else g);

    var data: []const u8 = "";
    const contents = (try src.getObj(sp, "Contents"));
    if (contents) |c| switch (c) {
        .stream => |s| {
            // Reuse the encoded bytes and filters as they are.
            data = if (im != null) try a.dupe(u8, s.data) else s.data;
            for ([_][]const u8{ "Filter", "DecodeParms" }) |k| {
                if (s.dict.get(k)) |v| try fd.put(a, k, if (im) |i| try i.importObject(v) else v);
            }
        },
        else => data = try a.dupe(u8, try src.pageContents(sp)),
    };
    try fd.put(a, "Length", Object.int(data.len));
    const s = try a.create(obj.Stream);
    s.* = .{ .dict = fd, .data = data };
    return .{ .ref = try dst.add(.{ .stream = s }), .bbox = crop, .rotation = rot };
}

// Assemble (cat) / select / rotate / insert

pub const PageSel = struct {
    /// Index into the `inputs` slice.
    input: usize = 0,
    /// Zero-based page index in that input.
    page: u32,
    rotation: pagespec.Rotation = .none,
};

/// Build a new document from pages of `inputs` (pdftk `cat`). Keeps form
/// fields, outlines, named destinations and metadata of the inputs.
pub fn assemble(gpa: Allocator, inputs: []const *Document, items: []const PageSel) Error!*Document {
    if (items.len == 0) return error.NoInputPages;
    const out = try Document.create(gpa);
    errdefer out.deinit();
    const a = out.allocator();

    const importers = try gpa.alloc(?Importer, inputs.len);
    defer {
        for (importers) |*im| if (im.*) |*i| i.deinit();
        gpa.free(importers);
    }
    @memset(importers, null);

    // Declare all selected pages first, so links between them survive.
    for (items) |it| {
        if (it.input >= inputs.len) return error.PageOutOfRange;
        const src = inputs[it.input];
        if (importers[it.input] == null) importers[it.input] = try Importer.init(gpa, out, src);
        try importers[it.input].?.selectPage(try src.pageRef(it.page));
    }

    var refs: std.ArrayList(Ref) = .empty;
    defer refs.deinit(gpa);
    const per_input = try gpa.alloc(std.ArrayList(Ref), inputs.len);
    defer {
        for (per_input) |*l| l.deinit(gpa);
        gpa.free(per_input);
    }
    @memset(per_input, .empty);

    for (items) |it| {
        const src = inputs[it.input];
        const im = &importers[it.input].?;
        const nr = try im.importPage(try src.pageRef(it.page));
        if (it.rotation != .none) {
            const pd = (try out.resolveDict(.{ .ref = nr })).?;
            const cur = (try out.getInt(pd, "Rotate")) orelse 0;
            try pd.put(a, "Rotate", Object.int(it.rotation.apply(cur)));
        }
        try refs.append(gpa, nr);
        try per_input[it.input].append(gpa, nr);
    }
    try out.setPages(refs.items);

    // Document-level data from the first input used.
    const first = inputs[items[0].input];
    const first_im = &importers[items[0].input].?;
    if (try first.info()) |info| {
        const nd = try first_im.importDict(info, &.{});
        try out.trailer.put(a, "Info", .{ .ref = try out.add(.{ .dict = nd }) });
    }
    const fcat = try first.catalog();
    const ocat = try out.catalog();
    for ([_][]const u8{ "PageMode", "PageLayout", "ViewerPreferences", "Lang" }) |k| {
        if (fcat.get(k)) |v| try ocat.put(a, k, try first_im.importObject(v));
    }
    var version = out.version;
    for (inputs) |d| if (d.version.atLeast(version.major, version.minor)) {
        version = d.version;
    };
    out.version = version;

    // Outlines, named destinations and form fields from every input used.
    var outline_root: ?Ref = null;
    var outline_last: ?Ref = null;
    var outline_count: i64 = 0;
    var dests: std.ArrayList(nametree.NameEntry) = .empty;
    // Inputs in order of first use: that order numbers the form-field
    // groups of later inputs whose names collide (pdftk renames them "1.x").
    var use_order: std.ArrayList(usize) = .empty;
    defer use_order.deinit(gpa);
    for (items) |it| {
        if (std.mem.indexOfScalar(usize, use_order.items, it.input) == null) try use_order.append(gpa, it.input);
    }
    for (use_order.items, 0..) |k, doc_index| {
        const src = inputs[k];
        const im = &importers[k].?;
        try mergeOutline(out, src, im, &outline_root, &outline_last, &outline_count);
        try collectNamedDests(out, src, im, &dests);
        try mergeForms(out, src, im, per_input[k].items, doc_index);
    }
    if (outline_root) |r| {
        const rd = (try out.resolveDict(.{ .ref = r })).?;
        if (outline_last) |l| try rd.put(a, "Last", .{ .ref = l });
        try rd.put(a, "Count", Object.int(outline_count));
        try ocat.put(a, "Outlines", .{ .ref = r });
    }
    if (dests.items.len > 0) {
        const tree = try nametree.buildNames(out, dests.items);
        const names = try Dict.create(a);
        try names.put(a, "Dests", .{ .ref = try out.add(.{ .dict = tree }) });
        try ocat.put(a, "Names", .{ .dict = names });
    }
    try pruneAcroForm(out);
    return out;
}

fn mergeOutline(out: *Document, src: *Document, im: *Importer, root: *?Ref, last: *?Ref, count: *i64) Error!void {
    const a = out.allocator();
    const cat = try src.catalog();
    const ov = cat.get("Outlines") orelse return;
    if (ov != .ref) return;
    const od = (try src.resolveDict(ov)) orelse return;
    const first_v = od.get("First") orelse return;
    const last_v = od.get("Last") orelse return;
    if (first_v != .ref or last_v != .ref) return;
    if (im.map.contains(first_v.ref.num)) return; // already merged (input used twice)

    if (root.* == null) {
        const rd = try Dict.create(a);
        try rd.put(a, "Type", .{ .name = "Outlines" });
        root.* = try out.add(.{ .dict = rd });
    }
    const rr = root.*.?;
    try im.map.put(im.gpa, ov.ref.num, rr); // children's /Parent -> new root
    const saved = im.skip_keys;
    im.skip_keys = &.{"SE"};
    defer im.skip_keys = saved;
    const nf = (try im.importRef(first_v.ref)) orelse return;
    const nl = (try im.importRef(last_v.ref)) orelse return;

    const rd = (try out.resolveDict(.{ .ref = rr })).?;
    // /First and /Last of a damaged outline may not be dictionaries.
    const fd = (try out.resolveDict(.{ .ref = nf })) orelse return;
    if ((try out.resolveDict(.{ .ref = nl })) == null) return;
    if (last.*) |prev| {
        const pd = (try out.resolveDict(.{ .ref = prev })) orelse return;
        try pd.put(a, "Next", .{ .ref = nf });
        try fd.put(a, "Prev", .{ .ref = prev });
    } else try rd.put(a, "First", .{ .ref = nf });
    last.* = nl;
    const c = (try src.getInt(od, "Count")) orelse 0;
    count.* +|= if (c != 0) std.math.cast(i64, @abs(c)) orelse std.math.maxInt(i64) else 1;
}

fn collectNamedDests(out: *Document, src: *Document, im: *Importer, dests: *std.ArrayList(nametree.NameEntry)) Error!void {
    const a = out.allocator();
    const cat = try src.catalog();
    if (try src.getDict(cat, "Names")) |names| {
        if (try src.getDict(names, "Dests")) |tree| {
            var arena_state: std.heap.ArenaAllocator = .init(out.gpa);
            defer arena_state.deinit();
            for (try nametree.flattenNames(src, arena_state.allocator(), tree)) |e| {
                const v = try im.importObject(e.value);
                if (!try destUsable(out, v)) continue;
                try dests.append(a, .{ .key = try a.dupe(u8, e.key), .value = v });
            }
        }
    }
    // Old-style /Dests dictionary (name keys): convert to name-tree entries.
    if (try src.getDict(cat, "Dests")) |dd| {
        for (dd.entries.items) |e| {
            const v = try im.importObject(e.value);
            if (!try destUsable(out, v)) continue;
            try dests.append(a, .{ .key = try a.dupe(u8, e.key), .value = v });
        }
    }
}

/// A destination is usable if its page reference survived the import.
fn destUsable(doc: *Document, v: Object) Error!bool {
    var r = try doc.resolve(v);
    if (r.asDict()) |d| r = (try doc.getObj(d, "D")) orelse return false;
    const arr = r.asArray() orelse return false;
    if (arr.items.len == 0) return false;
    return arr.items[0] != .null;
}

/// Add the fields behind the widgets on `new_pages` (imported from `src`)
/// to the destination AcroForm, merging /DR, /DA and flags.
/// Root fields whose names collide with fields already in the output are
/// grouped under a new parent field named `doc_index` (so "Name" becomes
/// "1.Name"), as pdftk does when it concatenates several forms.
fn mergeForms(out: *Document, src: *Document, im: *Importer, new_pages: []const Ref, doc_index: usize) Error!void {
    const a = out.allocator();
    const scat = try src.catalog();
    const saf = (try src.getDict(scat, "AcroForm")) orelse return;
    const ocat = try out.catalog();
    const oaf = (try out.getDict(ocat, "AcroForm")) orelse blk: {
        const d = try Dict.create(a);
        try d.put(a, "Fields", try Object.newArray(a, &.{}));
        try ocat.put(a, "AcroForm", .{ .ref = try out.add(.{ .dict = d }) });
        break :blk d;
    };
    const fields = (try out.getArray(oaf, "Fields")) orelse blk: {
        const arr = try Object.newArray(a, &.{});
        try oaf.put(a, "Fields", arr);
        break :blk arr.array;
    };
    const gpa = out.gpa;
    var have: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer have.deinit(gpa);
    var names: std.StringHashMapUnmanaged(void) = .empty;
    defer names.deinit(gpa);
    for (fields.items) |f| {
        if (f == .ref) try have.put(gpa, f.ref.num, {});
        if (try out.resolveDict(f)) |fd| if (try out.getString(fd, "T")) |t| try names.put(gpa, t, {});
    }

    // Root fields behind the widgets on the new pages, in discovery order.
    var roots: std.ArrayList(Ref) = .empty;
    defer roots.deinit(gpa);
    var root_set: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer root_set.deinit(gpa);
    for (new_pages) |pr| {
        const pd = (try out.resolveDict(.{ .ref = pr })) orelse continue;
        const annots = (try out.getArray(pd, "Annots")) orelse continue;
        for (annots.items) |item| {
            if (item != .ref) continue;
            const ad = (try out.resolveDict(item)) orelse continue;
            if (!std.mem.eql(u8, ad.getName("Subtype") orelse "", "Widget")) continue;
            // Walk up to the root field.
            var root = item.ref;
            var cur = ad;
            var depth: usize = 0;
            while (depth < 32) : (depth += 1) {
                const pv = cur.get("Parent") orelse break;
                if (pv != .ref) break;
                const parent = (try out.resolveDict(pv)) orelse break;
                root = pv.ref;
                cur = parent;
            }
            if (have.contains(root.num)) continue;
            const gop = try root_set.getOrPut(gpa, root.num);
            if (!gop.found_existing) try roots.append(gpa, root);
        }
    }

    var group_kids: ?*obj.Array = null;
    var group_ref: Ref = undefined;
    // Added in widget discovery order (page order, then /Annots order), as
    // pdftk does.
    for (roots.items) |r| {
        try have.put(gpa, r.num, {});
        const rd = (try out.resolveDict(.{ .ref = r })) orelse continue;
        const name = try out.getString(rd, "T");
        if (doc_index > 0 and name != null and names.contains(name.?)) {
            if (group_kids == null) {
                const gd = try Dict.create(a);
                try gd.put(a, "T", .{ .string = .{ .bytes = try std.fmt.allocPrint(a, "{d}", .{doc_index}) } });
                const kids = try a.create(obj.Array);
                kids.* = .empty;
                try gd.put(a, "Kids", .{ .array = kids });
                group_ref = try out.add(.{ .dict = gd });
                try fields.append(a, .{ .ref = group_ref });
                group_kids = kids;
            }
            try rd.put(a, "Parent", .{ .ref = group_ref });
            try group_kids.?.append(a, .{ .ref = r });
        } else {
            try fields.append(a, .{ .ref = r });
            if (name) |n| try names.put(gpa, n, {});
        }
    }

    // Default resources: add entries that are not present yet.
    if (try src.getDict(saf, "DR")) |sdr| {
        const idr = try im.importDict(sdr, &.{});
        const odr = (try out.getDict(oaf, "DR")) orelse blk: {
            const d = try Dict.create(a);
            try oaf.put(a, "DR", .{ .dict = d });
            break :blk d;
        };
        for (idr.entries.items) |e| {
            const sub = (try out.resolve(e.value)).asDict();
            const existing = try out.getDict(odr, e.key);
            if (sub != null and existing != null) {
                for (sub.?.entries.items) |se| if (!existing.?.contains(se.key)) try existing.?.put(a, se.key, se.value);
            } else if (!odr.contains(e.key)) try odr.put(a, e.key, e.value);
        }
    }
    if (!oaf.contains("DA")) if (saf.get("DA")) |da| try oaf.put(a, "DA", try im.importObject(da));
    if ((try src.getBool(saf, "NeedAppearances")) orelse false) try oaf.put(a, "NeedAppearances", .{ .boolean = true });
    if (try src.getInt(saf, "SigFlags")) |sf| {
        const cur = (try out.getInt(oaf, "SigFlags")) orelse 0;
        try oaf.put(a, "SigFlags", Object.int(cur | sf));
    }
}

/// Remove form fields whose widgets are no longer on any page, and drop the
/// AcroForm entirely when no fields remain.
pub fn pruneAcroForm(doc: *Document) Error!void {
    const a = doc.allocator();
    const cat = try doc.catalog();
    const af = (try doc.getDict(cat, "AcroForm")) orelse return;
    const fields = (try doc.getArray(af, "Fields")) orelse return;

    var on_page: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer on_page.deinit(doc.gpa);
    for (try doc.pages(), 0..) |_, i| {
        const pd = try doc.pageDict(i);
        const annots = (try doc.getArray(pd, "Annots")) orelse continue;
        for (annots.items) |item| if (item == .ref) try on_page.put(doc.gpa, item.ref.num, {});
    }

    var memo: FieldMemo = .empty;
    defer memo.deinit(doc.gpa);
    var kept: std.ArrayList(Object) = .empty;
    for (fields.items) |f| {
        if (try keepField(doc, f, &on_page, &memo, 0)) try kept.append(a, f);
    }
    fields.items.len = 0;
    try fields.appendSlice(a, kept.items);
    if (fields.items.len == 0 and af.get("XFA") == null) _ = cat.remove("AcroForm");
}

/// Results per field dictionary: a hostile form can list the same kids
/// many times at every level (exponential time otherwise).
const FieldMemo = std.AutoHashMapUnmanaged(*const Dict, bool);

fn keepField(doc: *Document, f: Object, on_page: *const std.AutoHashMapUnmanaged(u32, void), memo: *FieldMemo, depth: usize) Error!bool {
    if (depth > 32) return true;
    const fd = (try doc.resolveDict(f)) orelse return false;
    if (memo.get(fd)) |keep| return keep;
    const keep = try keepFieldDict(doc, f, fd, on_page, memo, depth);
    try memo.put(doc.gpa, fd, keep);
    return keep;
}

fn keepFieldDict(doc: *Document, f: Object, fd: *Dict, on_page: *const std.AutoHashMapUnmanaged(u32, void), memo: *FieldMemo, depth: usize) Error!bool {
    const is_widget = std.mem.eql(u8, fd.getName("Subtype") orelse "", "Widget");
    if (try doc.getArray(fd, "Kids")) |kids| {
        var k: usize = 0;
        for (kids.items) |kid| {
            if (try keepField(doc, kid, on_page, memo, depth + 1)) {
                kids.items[k] = kid;
                k += 1;
            }
        }
        kids.items.len = k;
        if (k > 0) return true;
        if (!is_widget) return false;
    }
    if (is_widget) {
        if (f != .ref) return false;
        return on_page.contains(f.ref.num);
    }
    // A field without kids or widgets: keep only if it carries a value.
    return fd.contains("V");
}

/// Reorder / delete / duplicate pages of `doc` in place. `indices` are
/// zero-based and define the new page order.
pub fn selectPages(doc: *Document, indices: []const u32) Error!void {
    if (indices.len == 0) return error.NoInputPages;
    const gpa = doc.gpa;
    const cur = try gpa.dupe(Ref, try doc.pages());
    defer gpa.free(cur);
    var used: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer used.deinit(gpa);
    var out: std.ArrayList(Ref) = .empty;
    defer out.deinit(gpa);
    for (indices) |idx| {
        if (idx >= cur.len) return error.PageOutOfRange;
        var r = cur[idx];
        const gop = try used.getOrPut(gpa, r.num);
        if (gop.found_existing) r = try duplicatePage(doc, r);
        try out.append(gpa, r);
    }
    try doc.setPages(out.items);
    try pruneAcroForm(doc);
}

/// Shallow copy of a page as a new page object (content and resources are
/// shared; widgets are dropped; other annotations are copied).
fn duplicatePage(doc: *Document, r: Ref) Error!Ref {
    const a = doc.allocator();
    const src = (try doc.resolveDict(.{ .ref = r })) orelse return error.InvalidPageTree;
    try doc.materializeInherited(src);
    const nd = try Dict.create(a);
    for (src.entries.items) |e| {
        if (std.mem.eql(u8, e.key, "Annots") or std.mem.eql(u8, e.key, "Parent") or std.mem.eql(u8, e.key, "StructParents")) continue;
        try nd.put(a, e.key, e.value);
    }
    const nr = try doc.add(.{ .dict = nd });
    if (try doc.getArray(src, "Annots")) |annots| {
        const na = try a.create(obj.Array);
        na.* = .empty;
        for (annots.items) |item| {
            const ad = (try doc.resolveDict(item)) orelse continue;
            if (std.mem.eql(u8, ad.getName("Subtype") orelse "", "Widget")) continue;
            const cd = try obj.cloneDict(a, ad);
            _ = cd.remove("Popup");
            _ = cd.remove("Parent");
            try cd.put(a, "P", .{ .ref = nr });
            try na.append(a, .{ .ref = try doc.add(.{ .dict = cd }) });
        }
        if (na.items.len > 0) try nd.put(a, "Annots", .{ .array = na });
    }
    return nr;
}

pub fn rotatePages(doc: *Document, indices: []const u32, rotation: pagespec.Rotation) Error!void {
    const a = doc.allocator();
    const n = try doc.pageCount();
    for (indices) |i| {
        if (i >= n) return error.PageOutOfRange;
        const pd = try doc.pageDict(i);
        const cur = try doc.pageRotation(pd);
        try pd.put(a, "Rotate", Object.int(rotation.apply(cur)));
    }
}

/// Insert copies of `src` pages into `doc` before page index `at`.
pub fn insertPages(doc: *Document, src: *Document, src_indices: []const u32, at: usize) Error!void {
    const gpa = doc.gpa;
    const cur = try gpa.dupe(Ref, try doc.pages());
    defer gpa.free(cur);
    const pos = @min(at, cur.len);
    if (src == doc) {
        var idx: std.ArrayList(u32) = .empty;
        defer idx.deinit(gpa);
        for (0..pos) |i| try idx.append(gpa, @intCast(i));
        try idx.appendSlice(gpa, src_indices);
        for (pos..cur.len) |i| try idx.append(gpa, @intCast(i));
        return selectPages(doc, idx.items);
    }
    var im = try Importer.init(gpa, doc, src);
    defer im.deinit();
    for (src_indices) |i| try im.selectPage(try src.pageRef(i));
    var new_refs: std.ArrayList(Ref) = .empty;
    defer new_refs.deinit(gpa);
    for (src_indices) |i| try new_refs.append(gpa, try im.importPage(try src.pageRef(i)));
    var all: std.ArrayList(Ref) = .empty;
    defer all.deinit(gpa);
    try all.appendSlice(gpa, cur[0..pos]);
    try all.appendSlice(gpa, new_refs.items);
    try all.appendSlice(gpa, cur[pos..]);
    try doc.setPages(all.items);
    try mergeForms(doc, src, &im, new_refs.items, 1);
    try pruneAcroForm(doc);
}

// Overlay (stamp / background)

pub const OverlayMode = enum { stamp, background };

pub const OverlayOptions = struct {
    mode: OverlayMode = .stamp,
    /// pdftk multistamp/multibackground: overlay page i on page i (the last
    /// overlay page repeats when the overlay has fewer pages).
    multi: bool = false,
    /// Restrict to these zero-based pages (null = all).
    pages: ?[]const u32 = null,
    fit: FitMode = .fit,
};

/// Overlay pages of `overlay` onto `doc` (pdftk stamp/background). The
/// overlay page is scaled to fit each target page's crop box, centered,
/// and rotated to match the target's display orientation.
pub fn overlayPdf(doc: *Document, overlay: *Document, opts: OverlayOptions) Error!void {
    const gpa = doc.gpa;
    const same = doc == overlay;
    var im_store: ?Importer = if (!same) try Importer.init(gpa, doc, overlay) else null;
    defer if (im_store) |*i| i.deinit();
    const im: ?*Importer = if (im_store) |*i| i else null;

    const n = try doc.pageCount();
    const m = try overlay.pageCount();
    if (m == 0) return error.NoInputPages;
    var forms: std.AutoHashMapUnmanaged(u32, PageForm) = .empty;
    defer forms.deinit(gpa);

    var all: std.ArrayList(u32) = .empty;
    defer all.deinit(gpa);
    const targets = opts.pages orelse blk: {
        for (0..n) |i| try all.append(gpa, @intCast(i));
        break :blk all.items;
    };

    for (targets) |t| {
        if (t >= n) return error.PageOutOfRange;
        // pdftk repeats the final overlay page on any remaining pages.
        const oi: u32 = if (opts.multi) @intCast(@min(t, m - 1)) else 0;
        const form = forms.get(oi) orelse blk: {
            const f = try pageToForm(doc, overlay, im, oi);
            try forms.put(gpa, oi, f);
            break :blk f;
        };
        const page = try doc.pageDict(t);
        const crop = try doc.pageCropBox(page);
        const trot = try doc.pageRotation(page);
        // Rounded like pdftk writes it, so both place the overlay identically.
        const mtx = fitMatrix(form.bbox, form.rotation - trot, crop, opts.fit).itextRounded();
        const name = try addXObject(doc, page, form.ref, "PdftoolsOv");
        const ops = try drawXObjectOps(doc.allocator(), mtx, name);
        switch (opts.mode) {
            .stamp => {
                try isolateContent(doc, page);
                try addContent(doc, page, ops, .after);
            },
            .background => try addContent(doc, page, ops, .before),
        }
    }
}

// Images

pub const PlaceImageOptions = struct {
    /// Zero-based page index.
    page: u32,
    /// Target rectangle [x0 y0 x1 y1] in the page's default user space (points).
    rect: [4]f64,
    /// Draw behind existing content.
    under: bool = false,
    alpha_off: bool = false,
    /// Fit inside `rect` preserving the image aspect ratio (centered);
    /// otherwise stretch to fill it.
    keep_aspect: bool = true,
    /// Counter-rotate on rotated pages so the image appears upright.
    upright: bool = true,
};

/// Embed an image (PNG, JPEG, GIF, BMP, TIFF) and draw it on a page (e.g. a signature).
pub fn placeImage(doc: *Document, image_bytes: []const u8, opts: PlaceImageOptions) !void {
    const img = try image.embedImage(doc, image_bytes, .{ .alpha_off = opts.alpha_off });
    try drawImage(doc, img.ref, img.width, img.height, opts);
}

/// Draw an already embedded image XObject on a page.
pub fn drawImage(doc: *Document, xobj: Ref, width: u32, height: u32, opts: PlaceImageOptions) Error!void {
    const n = try doc.pageCount();
    if (opts.page >= n) return error.PageOutOfRange;
    const page = try doc.pageDict(opts.page);
    const r = opts.rect;
    const rect: [4]f64 = .{ @min(r[0], r[2]), @min(r[1], r[3]), @max(r[0], r[2]), @max(r[1], r[3]) };
    const rot: i64 = if (opts.upright) -(try doc.pageRotation(page)) else 0;
    const iw: f64 = @floatFromInt(@max(1, width));
    const ih: f64 = @floatFromInt(@max(1, height));
    // The image XObject occupies the unit square; map it to iw x ih first.
    const mtx = Matrix.scale(iw, ih).then(fitMatrix(.{ 0, 0, iw, ih }, rot, rect, if (opts.keep_aspect) .fit else .stretch));
    const name = try addXObject(doc, page, xobj, "PdftoolsIm");
    const ops = try drawXObjectOps(doc.allocator(), mtx, name);
    if (opts.under) {
        try addContent(doc, page, ops, .before);
    } else {
        try isolateContent(doc, page);
        try addContent(doc, page, ops, .after);
    }
}

// pdfjam-style imposition

pub const JamOptions = struct {
    /// Output paper size in points (width, height), before `landscape`.
    paper: [2]f64 = .{ 612, 792 },
    landscape: bool = false,
    /// Use each input page's own size as the paper size (pdfjam --fitpaper).
    fitpaper: bool = false,
    /// Extra scale factor applied after fitting (pdfjam --scale).
    scale: f64 = 1,
    /// Offset of the placed page from the centered position (points, +x right, +y up).
    offset: [2]f64 = .{ 0, 0 },
    /// Do not scale pages to fit the paper (pdfjam --noautoscale).
    noautoscale: bool = false,
    /// Pages per sheet, columns x rows (pdfjam --nup).
    nup: [2]u32 = .{ 1, 1 },
    /// Extra rotation of each placed page, counter-clockwise degrees (pdfjam --angle).
    angle: i64 = 0,
    /// Draw a frame around each placed page.
    frame: bool = false,
    /// Space between n-up cells (points). Default: 0, or minus the frame
    /// rule width with `frame` (adjacent frames overlap, as in pdfpages).
    delta: ?[2]f64 = null,
    /// Column-major n-up order (pdfjam --column).
    column: bool = false,
    /// Use pdfpages' TeX fixed-point arithmetic so output matches pdfjam.
    pdfjam_compat: bool = true,
};

/// A count of TeX scaled points, saturated at TeX's largest dimension
/// (pdfpages stops beyond it), so hostile page boxes cannot overflow.
fn texInt(sp: f64) i64 {
    if (std.math.isNan(sp)) return 0;
    return @intFromFloat(std.math.clamp(sp, -0x3FFFFFFF, 0x3FFFFFFF));
}

/// TeX scaled points for a length in PDF points (bp).
fn texSp(bp: f64) i64 {
    return texInt(@floor(bp * 7227.0 / 7200.0 * 65536.0 + 0.5));
}

/// The decimal TeX's print_scaled (and so \strip@pt) writes for `v` sp.
fn texPrintScaled(v: i64) f64 {
    const unity: i64 = 65536;
    const neg = v < 0;
    const av: i64 = @intCast(@abs(v));
    var digits: i64 = 0;
    var pow10: f64 = 1;
    var s = 10 * @mod(av, unity) + 5;
    var delta: i64 = 10;
    while (true) {
        if (delta > unity) s = s + 0x8000 - 50000; // round the last digit
        digits = digits * 10 + @divTrunc(s, unity);
        pow10 *= 10;
        s = 10 * @mod(s, unity);
        delta *= 10;
        if (s <= delta) break;
    }
    const result = @as(f64, @floatFromInt(@divTrunc(av, unity))) + @as(f64, @floatFromInt(digits)) / pow10;
    return if (neg) -result else result;
}

/// pdftex's size of an included PDF page box: (int)(bp * 65781.76), with
/// the floating-point truncation (400bp -> 26312703sp, not ...704).
fn texSpPage(bp: f64) i64 {
    return texInt(@trunc(bp * 65781.76));
}

/// pdfpages' auto-scale factor along one axis. calc evaluates the divisor
/// `nup * \real{size}` as an integer, i.e. floor(nup * size in TeX pt).
fn texFit(paper: f64, page: f64, nup: u32, rule: f64, delta: f64) ?i64 {
    const n: i64 = nup;
    const num = texSp(paper) - 2 * texSp(rule) * n - texSp(delta) * (n - 1);
    const den = @divTrunc(n * texSpPage(page), 65536);
    if (den <= 0) return null;
    return @divTrunc(num, den);
}

/// Lay out the selected pages of `src` onto new sheets like pdfjam/pdfpages:
/// every page is scaled by the factor that fits the first (template) page
/// into an n-up cell; the block of cells is centered on the sheet, and pages
/// of other sizes are shrunk to the template cell and centered in it.
pub fn jam(gpa: Allocator, src: *Document, pages: []const u32, opts: JamOptions) Error!*Document {
    if (pages.len == 0) return error.NoInputPages;
    const out = try Document.create(gpa);
    errdefer out.deinit();
    const a = out.allocator();
    var im = try Importer.init(gpa, out, src);
    defer im.deinit();

    const cols = @max(1, opts.nup[0]);
    const rows = @max(1, opts.nup[1]);
    const per_sheet: usize = cols * rows;
    var sheets: std.ArrayList(Ref) = .empty;
    defer sheets.deinit(gpa);
    var forms: std.AutoHashMapUnmanaged(u32, PageForm) = .empty;
    defer forms.deinit(gpa);

    const Placed = struct { form: PageForm, m: Matrix, w: f64, h: f64 };
    const getPlaced = struct {
        fn f(o: *Document, s: *Document, i: *Importer, fm: *std.AutoHashMapUnmanaged(u32, PageForm), g: Allocator, pi: u32, angle: i64) Error!Placed {
            const form = fm.get(pi) orelse blk: {
                const pf = try pageToForm(o, s, i, pi);
                try fm.put(g, pi, pf);
                break :blk pf;
            };
            // Page as displayed (its /Rotate applied), then the extra angle.
            var m = Matrix.translate(-form.bbox[0], -form.bbox[1]).then(Matrix.rotateCw(form.rotation - angle));
            const rb = m.transformRect(form.bbox);
            m = m.then(Matrix.translate(-rb[0], -rb[1]));
            return .{ .form = form, .m = m, .w = rb[2] - rb[0], .h = rb[3] - rb[1] };
        }
    }.f;

    const rule: f64 = if (opts.frame) 0.4 * 72.0 / 72.27 else 0;
    const delta = opts.delta orelse [2]f64{ -rule, -rule };
    const user_scale = if (opts.pdfjam_compat)
        texPrintScaled(texInt(@round(opts.scale * 65536.0)))
    else
        opts.scale;
    const template = try getPlaced(out, src, &im, &forms, gpa, pages[0], opts.angle);

    var i: usize = 0;
    while (i < pages.len) : (i += per_sheet) {
        const group = pages[i..@min(i + per_sheet, pages.len)];
        var paper = opts.paper;
        if (opts.fitpaper) {
            const first = try getPlaced(out, src, &im, &forms, gpa, group[0], opts.angle);
            paper = .{ first.w, first.h };
        }
        if (opts.landscape and paper[0] < paper[1]) std.mem.swap(f64, &paper[0], &paper[1]);

        // Fit factor of the template page.
        var fit: f64 = 1;
        if (!opts.noautoscale and template.w > 0 and template.h > 0) {
            if (opts.pdfjam_compat) {
                const fx = texFit(paper[0], template.w, cols, rule, delta[0]);
                const fy = texFit(paper[1], template.h, rows, rule, delta[1]);
                if (fx != null and fy != null) fit = texPrintScaled(if (fx.? < fy.?) fx.? else fy.?);
            } else {
                const cw = (paper[0] - delta[0] * @as(f64, @floatFromInt(cols - 1))) / @as(f64, @floatFromInt(cols)) - 2 * rule;
                const ch = (paper[1] - delta[1] * @as(f64, @floatFromInt(rows - 1))) / @as(f64, @floatFromInt(rows)) - 2 * rule;
                fit = @min(cw / template.w, ch / template.h);
            }
        }
        const s = fit * user_scale;
        const tw = template.w * s;
        const th = template.h * s;
        const fcols: f64 = @floatFromInt(cols);
        const frows: f64 = @floatFromInt(rows);
        const xmargin = (paper[0] - (tw + 2 * rule) * fcols - delta[0] * (fcols - 1)) / 2;
        const ymargin = (paper[1] - (th + 2 * rule) * frows - delta[1] * (frows - 1)) / 2;

        var content: std.Io.Writer.Allocating = .init(a);
        const page = try Dict.create(a);
        try page.put(a, "Type", .{ .name = "Page" });
        try page.put(a, "MediaBox", try Object.rect(a, .{ 0, 0, paper[0], paper[1] }));
        const res = try Dict.create(a);
        const xo = try Dict.create(a);
        try res.put(a, "XObject", .{ .dict = xo });
        try page.put(a, "Resources", .{ .dict = res });

        for (group, 0..) |pi, k| {
            const pl = try getPlaced(out, src, &im, &forms, gpa, pi, opts.angle);
            const col: f64 = @floatFromInt(if (opts.column) k / rows else k % cols);
            const row: f64 = @floatFromInt(if (opts.column) k % rows else k / cols);
            // Lower-left corner of the template cell.
            const cx = xmargin + opts.offset[0] + (tw + delta[0] + 2 * rule) * col + rule;
            const cy = paper[1] - ymargin - (th + delta[1] + 2 * rule) * row - rule - th + opts.offset[1];
            // Pages that differ from the template: center, shrinking if needed.
            var ls: f64 = 1;
            var lw = pl.w * s;
            var lh = pl.h * s;
            if (!opts.noautoscale and (lw > tw + 1e-9 or lh > th + 1e-9) and lw > 0 and lh > 0) {
                ls = @min(tw / lw, th / lh);
                lw *= ls;
                lh *= ls;
            }
            const xoff = if (opts.noautoscale) 0 else (tw - lw) / 2;
            const yoff = if (opts.noautoscale) 0 else (th - lh) / 2;
            const m = pl.m.then(Matrix.scale(s * ls, s * ls)).then(Matrix.translate(cx + xoff, cy + yoff));

            const name = try std.fmt.allocPrint(a, "Pg{d}", .{k + 1});
            try xo.put(a, name, .{ .ref = pl.form.ref });
            try content.writer.writeAll("q ");
            try m.write(&content.writer);
            try content.writer.print(" /{s} Do Q\n", .{name});
            if (opts.frame) {
                try content.writer.writeAll("q 0.4 w 0 G ");
                for ([_]f64{ cx + xoff - rule / 2, cy + yoff - rule / 2, lw + rule, lh + rule }) |v| {
                    try obj.writeReal(&content.writer, v);
                    try content.writer.writeByte(' ');
                }
                try content.writer.writeAll("re S Q\n");
            }
        }
        try page.put(a, "Contents", .{ .ref = try out.addStream(null, try content.toOwnedSlice()) });
        try sheets.append(gpa, try out.add(.{ .dict = page }));
    }
    try out.setPages(sheets.items);
    return out;
}

test "matrix fit" {
    // 200x100 into letter, no rotation: width-limited, centered vertically.
    const m = fitMatrix(.{ 0, 0, 200, 100 }, 0, .{ 0, 0, 612, 792 }, .fit);
    try std.testing.expectApproxEqAbs(@as(f64, 3.06), m.a, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, (792 - 306) / 2.0), m.f, 1e-9);
    // Rotating 90 cw swaps the dimensions.
    const r = fitMatrix(.{ 0, 0, 200, 100 }, 90, .{ 0, 0, 100, 200 }, .fit);
    const box = r.transformRect(.{ 0, 0, 200, 100 });
    try std.testing.expectApproxEqAbs(@as(f64, 0), box[0], 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 200), box[3], 1e-9);
}

test "assemble, select, rotate, overlay" {
    const gpa = std.testing.allocator;
    const writer = @import("writer.zig");
    const b1 = try document.buildTestPdf(gpa, 3);
    defer gpa.free(b1);
    const b2 = try document.buildTestPdf(gpa, 2);
    defer gpa.free(b2);
    const d1 = try Document.open(gpa, b1, .{});
    defer d1.deinit();
    const d2 = try Document.open(gpa, b2, .{});
    defer d2.deinit();

    const out = try assemble(gpa, &.{ d1, d2 }, &.{
        .{ .input = 0, .page = 2 },
        .{ .input = 1, .page = 0, .rotation = .east },
        .{ .input = 0, .page = 2 }, // duplicate
    });
    defer out.deinit();
    try std.testing.expectEqual(@as(usize, 3), try out.pageCount());
    try std.testing.expectEqual(@as(i64, 90), try out.pageRotation(try out.pageDict(1)));

    try selectPages(out, &.{ 2, 0 });
    try std.testing.expectEqual(@as(usize, 2), try out.pageCount());
    try rotatePages(out, &.{0}, .left);
    try std.testing.expectEqual(@as(i64, 270), try out.pageRotation(try out.pageDict(0)));

    try overlayPdf(out, d2, .{ .mode = .stamp });
    const content = try out.pageContents(try out.pageDict(0));
    try std.testing.expect(std.mem.indexOf(u8, content, "PdftoolsOv1 Do") != null);

    const bytes = try writer.saveToBytes(out, gpa, .{});
    defer gpa.free(bytes);
    const re = try Document.open(gpa, bytes, .{});
    defer re.deinit();
    try std.testing.expectEqual(@as(usize, 2), try re.pageCount());
    try std.testing.expect(!re.repaired);
}

test "jam pdfjam-compatible placement" {
    const gpa = std.testing.allocator;
    const b = try document.buildTestPdf(gpa, 1);
    defer gpa.free(b);
    const src = try Document.open(gpa, b, .{});
    defer src.deinit();
    // 200x100 page; expected values are from pdfjam 3.x output.
    try (try src.pageDict(0)).put(src.allocator(), "MediaBox", try Object.rect(src.allocator(), .{ 0, 0, 200, 100 }));
    const out = try jam(gpa, src, &.{0}, .{ .scale = 0.2, .offset = .{ 28.3465, 56.6929 } });
    defer out.deinit();
    const content = try out.pageContents(try out.pageDict(0));
    // pdfjam: 1 0 0 1 272.918 421.979 cm, then 3.07147 * 0.2 scale.
    try std.testing.expect(std.mem.startsWith(u8, content, "q 0.614294 0 0 0.614294 272.91"));
}

test "TeX arithmetic helpers" {
    try std.testing.expectEqual(@as(f64, 1.00047), texPrintScaled(texFit(612, 612, 1, 0, 0).?));
    try std.testing.expectEqual(@as(f64, 0.97313), texPrintScaled(texFit(595.276, 612, 1, 0, 0).?));
    try std.testing.expectEqual(@as(f64, 0.2), texPrintScaled(13107));
    // A hostile page box saturates instead of overflowing.
    _ = texFit(612, 1e300, 1, 0, 0);
    _ = texFit(std.math.inf(f64), std.math.nan(f64), 4, 0, -1e300);
}
