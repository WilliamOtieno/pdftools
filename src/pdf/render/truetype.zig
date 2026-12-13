//! TrueType and OpenType (sfnt) fonts for the renderer: the table
//! directory, glyph outlines from glyf/loca, advance widths from hmtx,
//! character maps (cmap) and PostScript glyph names (post).
//!
//! Fonts embedded in PDFs are often damaged subsets: tables go missing,
//! maxp miscounts the glyphs, loca is out of order, runs past the end of
//! glyf or uses the other offset format than head claims. Parsing is
//! lenient: every table is optional, every read is bounds-checked against
//! the untrusted data, and only a missing table directory fails
//! `Font.parse`. Composite glyphs are loaded with a depth limit, cycle
//! detection and a budget on points and components.
//!
//! Outlines are in em units (font units / unitsPerEm), y up, so 1.0 is the
//! font size. TrueType's quadratic splines become `quadTo` segments.
//! 'OTTO' fonts carry CFF outlines, which another module decodes from
//! `table("CFF ")`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const geom = @import("geom.zig");

pub const Error = error{InvalidFont} || Allocator.Error;

/// Nesting limit for composite glyphs (a component of a component ...).
const max_depth = 8;
/// Points one `glyphPath` call may load, all components included.
const max_points = 1 << 18;
/// Component glyphs one `glyphPath` call may load, all levels included.
const max_components = 2048;
/// Component records read from one composite glyph.
const max_records = 1024;

pub const Font = struct {
    gpa: Allocator,
    /// The font file; table slices point into it.
    data: []const u8,
    /// Font units per em; 1000 when head is missing or the value is
    /// outside 16..16384.
    units_per_em: u16 = 1000,
    /// maxp's numGlyphs, raised to the number of glyphs loca covers when
    /// that is larger; 0 when neither table says.
    num_glyphs: u32 = 0,

    tables: []const TableEntry = &.{},
    has_glyf: bool = false,
    glyf: []const u8 = &.{},
    loca: []const u8 = &.{},
    /// loca holds 32-bit offsets (after checking head's claim).
    loca_long: bool = false,
    /// Number of offsets in loca.
    loca_entries: u32 = 0,
    /// loca lacks the final offset: the last glyph runs to the end of glyf.
    loca_open_end: bool = false,
    hmtx: []const u8 = &.{},
    /// Number of full (advance, lsb) records in hmtx; 0 = no metrics.
    num_hmetrics: u32 = 0,
    cmap_ids: []const CmapId = &.{},
    subtables: []const Subtable = &.{},
    /// Indexes of `subtables` sorted by (platform, encoding), for lookups:
    /// a font may list thousands, and every glyph is looked up in several.
    sub_order: []const u32 = &.{},
    /// PostScript glyph name -> glyph id, from post (first glyph wins).
    names: std.StringHashMapUnmanaged(u32) = .empty,

    pub const CmapId = struct { platform: u16, encoding: u16 };

    /// Parse the font in `data` (an sfnt file or a 'ttcf' collection, of
    /// which the first font is used). Slices point into `data`, which must
    /// outlive the Font. Fails only when there is no usable table directory.
    pub fn parse(gpa: Allocator, data: []const u8) Error!Font {
        var f: Font = .{ .gpa = gpa, .data = data };
        f.tables = try readDirectory(gpa, data);
        errdefer f.deinit();

        var loca_long: ?bool = null;
        if (f.table("head")) |head| {
            const upem = rd16(head, 18);
            if (upem >= 16 and upem <= 16384) f.units_per_em = upem;
            if (head.len >= 52) {
                const format = rd16(head, 50);
                if (format <= 1) loca_long = format == 1;
            }
        }
        const maxp_glyphs: u32 = if (f.table("maxp")) |maxp| rd16(maxp, 4) else 0;
        f.num_glyphs = maxp_glyphs;

        const glyf_table = f.table("glyf");
        const loca_table = f.table("loca");
        if (glyf_table != null and loca_table != null) {
            const glyf = glyf_table.?;
            const loca = loca_table.?;
            f.has_glyf = true;
            f.glyf = glyf;
            f.loca = loca;
            f.loca_long = chooseLocaFormat(loca, glyf.len, maxp_glyphs, loca_long);
            const entries = loca.len / @as(usize, if (f.loca_long) 4 else 2);
            f.loca_entries = @intCast(@min(entries, std.math.maxInt(u32)));
            f.loca_open_end = f.loca_entries > 0 and f.loca_entries <= maxp_glyphs;
            const covered = if (f.loca_open_end) f.loca_entries else f.loca_entries -| 1;
            f.num_glyphs = @max(f.num_glyphs, covered);
        }

        if (f.table("hmtx")) |hmtx| {
            var n: u64 = 0;
            if (f.table("hhea")) |hhea| n = rd16(hhea, 34);
            if (n == 0) {
                // No usable hhea: hmtx is 4 bytes per full record and 2 per
                // trailing lsb, so its size gives the split when numGlyphs
                // is known.
                const g: u64 = f.num_glyphs;
                n = if (g > 0 and hmtx.len >= 2 * g + 4) (hmtx.len - 2 * g) / 2 else hmtx.len / 4;
            }
            f.hmtx = hmtx;
            f.num_hmetrics = @intCast(@min(n, hmtx.len / 4));
        }

        try f.readCmaps();
        try f.readNames();
        return f;
    }

    pub fn deinit(f: *Font) void {
        f.gpa.free(f.tables);
        f.gpa.free(f.cmap_ids);
        f.gpa.free(f.subtables);
        f.gpa.free(f.sub_order);
        f.names.deinit(f.gpa);
        f.* = undefined;
    }

    /// Raw table bytes, e.g. table("CFF "); clipped to the end of the data
    /// when the directory claims more.
    pub fn table(f: *const Font, tag: *const [4]u8) ?[]const u8 {
        for (f.tables) |t| {
            if (std.mem.eql(u8, &t.tag, tag)) return t.data;
        }
        return null;
    }

    /// True when glyf/loca outlines are available.
    pub fn hasGlyf(f: *const Font) bool {
        return f.has_glyf;
    }

    /// Append the outline of `gid` in em units, y up. Empty glyphs, glyph
    /// ids past the end and fonts without glyf append nothing. Damaged
    /// components of a composite glyph are skipped; a damaged simple glyph
    /// fails with InvalidFont and leaves `path` unchanged.
    pub fn glyphPath(f: *const Font, gid: u32, path: *geom.Path) Error!void {
        if (!f.has_glyf or gid >= f.num_glyphs) return;
        var ol: Outline = .{};
        defer ol.deinit(f.gpa);
        f.loadGlyph(&ol, gid, 0) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Truncated, error.TooComplex => error.InvalidFont,
        };
        try ol.emit(path, 1.0 / @as(f64, @floatFromInt(f.units_per_em)));
    }

    /// Advance width in em units from hmtx, null when unavailable. Glyphs
    /// past the last full hmtx record use its advance.
    pub fn advanceWidth(f: *const Font, gid: u32) ?f64 {
        if (f.num_hmetrics == 0) return null;
        const i: u64 = @min(gid, f.num_hmetrics - 1);
        const aw: f64 = @floatFromInt(rd16(f.hmtx, 4 * i));
        return aw / @as(f64, @floatFromInt(f.units_per_em));
    }

    /// The cmap subtables present (in a supported format), in file order.
    pub fn cmaps(f: *const Font) []const CmapId {
        return f.cmap_ids;
    }

    /// True when a subtable for (platform, encoding) is present in a
    /// supported format.
    pub fn hasCmap(f: *const Font, platform: u16, encoding: u16) bool {
        return f.subtable(platform, encoding) != null;
    }

    /// Glyph id for `code` in the given subtable; null when the subtable
    /// or the code is absent, the code maps to glyph 0 or past the glyph
    /// count.
    pub fn cmapLookup(f: *const Font, platform: u16, encoding: u16, code: u32) ?u32 {
        const st = f.subtable(platform, encoding) orelse return null;
        const gid = st.lookup(code);
        if (gid == 0) return null;
        if (f.num_glyphs > 0 and gid >= f.num_glyphs) return null;
        return gid;
    }

    /// Glyph id for a PostScript glyph name via the post table.
    pub fn glyphForName(f: *const Font, name: []const u8) ?u32 {
        return f.names.get(name);
    }

    fn subtable(f: *const Font, platform: u16, encoding: u16) ?*const Subtable {
        const key = cmapKey(.{ .platform = platform, .encoding = encoding });
        var lo: usize = 0;
        var hi: usize = f.sub_order.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const st = &f.subtables[f.sub_order[mid]];
            const k = cmapKey(st.id);
            if (k == key) return st;
            if (k < key) lo = mid + 1 else hi = mid;
        }
        return null;
    }

    fn cmapKey(id: CmapId) u32 {
        return (@as(u32, id.platform) << 16) | id.encoding;
    }

    fn readCmaps(f: *Font) Allocator.Error!void {
        const cmap = f.table("cmap") orelse return;
        const n = @min(rd16(cmap, 2), (cmap.len -| 4) / 8);
        var ids: std.ArrayList(CmapId) = .empty;
        defer ids.deinit(f.gpa);
        var subs: std.ArrayList(Subtable) = .empty;
        defer subs.deinit(f.gpa);
        var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
        defer seen.deinit(f.gpa);
        for (0..n) |i| {
            const rec = 4 + 8 * i;
            const id: CmapId = .{ .platform = rd16(cmap, rec), .encoding = rd16(cmap, rec + 2) };
            const off = rd32(cmap, rec + 4);
            if (off >= cmap.len) continue;
            // The first usable subtable for an id wins.
            const key = cmapKey(id);
            if (seen.contains(key)) continue;
            const st = Subtable.init(id, cmap[off..]) orelse continue;
            try seen.put(f.gpa, key, {});
            try ids.append(f.gpa, id);
            try subs.append(f.gpa, st);
        }
        // Font.parse frees what was set when this fails.
        const order = try f.gpa.alloc(u32, subs.items.len);
        for (order, 0..) |*o, i| o.* = @intCast(i);
        std.mem.sort(u32, order, subs.items, struct {
            fn lt(ss: []const Subtable, x: u32, y: u32) bool {
                return cmapKey(ss[x].id) < cmapKey(ss[y].id);
            }
        }.lt);
        f.sub_order = order;
        f.cmap_ids = try ids.toOwnedSlice(f.gpa);
        f.subtables = try subs.toOwnedSlice(f.gpa);
    }

    fn readNames(f: *Font) Allocator.Error!void {
        const post = f.table("post") orelse return;
        if (post.len < 32) return;
        const gpa = f.gpa;
        switch (rd32(post, 0)) {
            // The standard Macintosh glyph order.
            0x00010000 => {
                const n: u32 = if (f.num_glyphs > 0) @min(f.num_glyphs, mac_glyph_names.len) else mac_glyph_names.len;
                try f.names.ensureTotalCapacity(gpa, n);
                for (mac_glyph_names[0..n], 0..) |name, gid| {
                    const gop = f.names.getOrPutAssumeCapacity(name);
                    if (!gop.found_existing) gop.value_ptr.* = @intCast(gid);
                }
            },
            // Per-glyph indexes into the standard names, then Pascal strings.
            0x00020000 => {
                const n: u32 = @intCast(@min(rd16(post, 32), (post.len -| 34) / 2));
                var strings: std.ArrayList([]const u8) = .empty;
                defer strings.deinit(gpa);
                var pos: usize = 34 + 2 * @as(usize, n);
                while (pos < post.len) {
                    const len = post[pos];
                    if (post.len - pos - 1 < len) break;
                    try strings.append(gpa, post[pos + 1 ..][0..len]);
                    pos += 1 + @as(usize, len);
                }
                const named = if (f.num_glyphs > 0) @min(n, f.num_glyphs) else n;
                try f.names.ensureTotalCapacity(gpa, named);
                for (0..named) |gid| {
                    const idx = rd16(post, 34 + 2 * gid);
                    const name = if (idx < mac_glyph_names.len)
                        mac_glyph_names[idx]
                    else if (idx - mac_glyph_names.len < strings.items.len)
                        strings.items[idx - mac_glyph_names.len]
                    else
                        continue;
                    if (name.len == 0) continue;
                    const gop = f.names.getOrPutAssumeCapacity(name);
                    if (!gop.found_existing) gop.value_ptr.* = @intCast(gid);
                }
            },
            // Deprecated: signed offsets from the glyph id into the
            // standard order.
            0x00025000 => {
                var n: u32 = @intCast(@min(rd16(post, 32), post.len -| 34));
                if (f.num_glyphs > 0) n = @min(n, f.num_glyphs);
                try f.names.ensureTotalCapacity(gpa, n);
                for (0..n) |gid| {
                    const delta: i8 = @bitCast(post[34 + gid]);
                    const idx = @as(i64, @intCast(gid)) + delta;
                    if (idx < 0 or idx >= mac_glyph_names.len) continue;
                    const gop = f.names.getOrPutAssumeCapacity(mac_glyph_names[@intCast(idx)]);
                    if (!gop.found_existing) gop.value_ptr.* = @intCast(gid);
                }
            },
            else => {},
        }
    }

    fn locaAt(f: *const Font, i: u64) u64 {
        return if (f.loca_long) rd32(f.loca, 4 * i) else @as(u64, rd16(f.loca, 2 * i)) * 2;
    }

    const Range = struct { start: usize, end: usize };

    /// Byte range of a glyph in glyf; null for empty or missing glyphs.
    fn glyphRange(f: *const Font, gid: u32) ?Range {
        if (gid >= f.loca_entries) return null;
        const start = f.locaAt(gid);
        var end: u64 = if (@as(u64, gid) + 1 < f.loca_entries)
            f.locaAt(@as(u64, gid) + 1)
        else if (f.loca_open_end)
            f.glyf.len
        else
            return null;
        if (start >= f.glyf.len or end == start) return null;
        // Out of order or past the end: glyph data is self-delimiting, so
        // bound it by the end of glyf instead.
        if (end < start or end > f.glyf.len) end = f.glyf.len;
        return .{ .start = @intCast(start), .end = @intCast(end) };
    }

    fn loadGlyph(f: *const Font, ol: *Outline, gid: u32, depth: u32) LoadError!void {
        const r = f.glyphRange(gid) orelse return;
        ol.stack[depth] = gid;
        const p0 = ol.pts.items.len;
        const e0 = ol.ends.items.len;
        const whole = r.end == f.glyf.len;
        f.loadGlyphData(ol, f.glyf[r.start..r.end], depth, whole) catch |err| {
            if (err != error.Truncated or whole) return err;
            // loca gave too short a range: retry up to the end of glyf.
            ol.rollback(p0, e0);
            return f.loadGlyphData(ol, f.glyf[r.start..], depth, true);
        };
    }

    /// `whole`: `g` runs to the end of glyf, so a retry cannot find more.
    fn loadGlyphData(f: *const Font, ol: *Outline, g: []const u8, depth: u32, whole: bool) LoadError!void {
        if (g.len < 10) return error.Truncated;
        const n_contours: i16 = @bitCast(rd16(g, 0));
        if (n_contours >= 0) return ol.loadSimple(f.gpa, g, @intCast(n_contours));
        return f.loadComposite(ol, g, depth, whole);
    }

    fn loadComposite(f: *const Font, ol: *Outline, g: []const u8, depth: u32, whole: bool) LoadError!void {
        if (ol.components >= max_components) return;
        const glyph_base = ol.pts.items.len;
        const rec_base = ol.recs.items.len;
        defer ol.recs.shrinkRetainingCapacity(rec_base);
        var r: Reader = .{ .d = g, .pos = 10 };
        while (ol.recs.items.len - rec_base < max_records) {
            const rec = Component.read(&r) catch |err| {
                // Keep the complete records of a truncated glyph.
                if (whole) break;
                return err;
            };
            try ol.recs.append(f.gpa, rec);
            if (rec.flags & Component.more_components == 0) break;
        }
        var i = rec_base;
        while (i < ol.recs.items.len) : (i += 1) {
            const rec = ol.recs.items[i];
            if (ol.components >= max_components) break;
            ol.components += 1;
            if (depth + 1 >= max_depth) continue;
            if (std.mem.indexOfScalar(u32, ol.stack[0 .. depth + 1], rec.gid) != null) continue;
            const p0 = ol.pts.items.len;
            const e0 = ol.ends.items.len;
            f.loadGlyph(ol, rec.gid, depth + 1) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                // Skip a damaged component, keep the rest of the glyph.
                error.Truncated, error.TooComplex => {
                    ol.rollback(p0, e0);
                    continue;
                },
            };
            rec.place(ol.pts.items, glyph_base, p0);
        }
    }
};

const TableEntry = struct {
    tag: [4]u8,
    data: []const u8,
};

fn tagInt(comptime s: *const [4]u8) u32 {
    return std.mem.readInt(u32, s, .big);
}

fn readDirectory(gpa: Allocator, data: []const u8) Error![]const TableEntry {
    var dir: u64 = 0;
    var version = rd32(data, 0);
    if (version == tagInt("ttcf")) {
        if (rd32(data, 8) == 0) return error.InvalidFont;
        dir = rd32(data, 12);
        version = rd32(data, dir);
    }
    if (data.len < 12 or dir > data.len - 12) return error.InvalidFont;
    const fit = (data.len - dir - 12) / 16;
    const n = @min(rd16(data, dir + 4), fit);
    var list: std.ArrayList(TableEntry) = .empty;
    errdefer list.deinit(gpa);
    try list.ensureTotalCapacity(gpa, n);
    // The first record of a tag wins. A set, not a scan of the tables kept
    // so far: 65535 distinct tags took seconds per font.
    var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer seen.deinit(gpa);
    try seen.ensureTotalCapacity(gpa, n);
    var recognised = false;
    for (0..n) |i| {
        const rec: usize = @intCast(dir + 12 + 16 * i);
        const tag = data[rec..][0..4].*;
        const off = rd32(data, rec + 8);
        const len = rd32(data, rec + 12);
        if (off > data.len) continue;
        if (seen.getOrPutAssumeCapacity(std.mem.readInt(u32, &tag, .big)).found_existing) continue;
        const end = @min(@as(u64, off) + len, data.len);
        list.appendAssumeCapacity(.{ .tag = tag, .data = data[off..@intCast(end)] });
        inline for (.{ "head", "glyf", "loca", "cmap", "maxp", "hmtx", "hhea", "post", "CFF ", "name", "OS/2" }) |known| {
            if (std.mem.eql(u8, &tag, known)) recognised = true;
        }
    }
    const known_version = switch (version) {
        0x00010000, tagInt("true"), tagInt("OTTO"), tagInt("typ1") => true,
        else => false,
    };
    if (list.items.len == 0 or !(known_version or recognised)) return error.InvalidFont;
    return list.toOwnedSlice(gpa);
}

/// How well loca fits one offset format.
const LocaFit = struct {
    /// Offsets past the end of glyf or going backwards. Every entry is
    /// checked: long offsets read as short ones alternate between high and
    /// low halves.
    bad: u64 = 0,
    /// Entries missing for maxp's glyph count. A tie-breaker only: maxp
    /// itself is often wrong.
    missing: u64 = 0,

    fn of(loca: []const u8, long: bool, glyf_len: usize, maxp_glyphs: u32) LocaFit {
        const size: usize = if (long) 4 else 2;
        const entries = loca.len / size;
        var fit: LocaFit = .{};
        if (maxp_glyphs > 0) fit.missing = (@as(usize, maxp_glyphs) + 1) -| entries;
        var prev: u64 = 0;
        for (0..entries) |i| {
            const off: u64 = if (long) rd32(loca, 4 * i) else @as(u64, rd16(loca, 2 * i)) * 2;
            if (off > glyf_len) fit.bad += 1;
            if (off < prev) fit.bad += 1;
            prev = off;
        }
        return fit;
    }

    fn betterThan(a: LocaFit, b: LocaFit) bool {
        return a.bad < b.bad or (a.bad == b.bad and a.missing < b.missing);
    }
};

/// head's indexToLocFormat unless the other format fits loca better.
fn chooseLocaFormat(loca: []const u8, glyf_len: usize, maxp_glyphs: u32, declared: ?bool) bool {
    const short: LocaFit = .of(loca, false, glyf_len, maxp_glyphs);
    var long: LocaFit = .of(loca, true, glyf_len, maxp_glyphs);
    // Room for maxp's glyphs in the short format but not the long one is
    // evidence in itself. (When neither has room, maxp is the suspect.)
    if (short.missing == 0) long.bad += long.missing;
    if (declared) |is_long| {
        const mine = if (is_long) long else short;
        const other = if (is_long) short else long;
        return if (other.betterThan(mine)) !is_long else is_long;
    }
    if (long.betterThan(short)) return true;
    if (short.betterThan(long)) return false;
    return maxp_glyphs > 0 and loca.len == 4 * (@as(u64, maxp_glyphs) + 1);
}

// Bounds-checked big-endian reads: out-of-range reads give 0.

fn rd8(d: []const u8, off: u64) u8 {
    return if (off < d.len) d[@intCast(off)] else 0;
}

fn rd16(d: []const u8, off: u64) u16 {
    if (off >= d.len or d.len - off < 2) return 0;
    return std.mem.readInt(u16, d[@intCast(off)..][0..2], .big);
}

fn rd32(d: []const u8, off: u64) u32 {
    if (off >= d.len or d.len - off < 4) return 0;
    return std.mem.readInt(u32, d[@intCast(off)..][0..4], .big);
}

/// Sequential reader for glyph data; running out is an error.
const Reader = struct {
    d: []const u8,
    /// Invariant: pos <= d.len.
    pos: usize,

    fn byte(r: *Reader) error{Truncated}!u8 {
        if (r.pos >= r.d.len) return error.Truncated;
        r.pos += 1;
        return r.d[r.pos - 1];
    }

    fn int16(r: *Reader) error{Truncated}!u16 {
        if (r.d.len - r.pos < 2) return error.Truncated;
        r.pos += 2;
        return std.mem.readInt(u16, r.d[r.pos - 2 ..][0..2], .big);
    }

    fn sint16(r: *Reader) error{Truncated}!i16 {
        return @bitCast(try r.int16());
    }

    /// F2Dot14 fixed point.
    fn f2dot14(r: *Reader) error{Truncated}!f64 {
        return @as(f64, @floatFromInt(try r.sint16())) / 16384.0;
    }

    fn skip(r: *Reader, n: usize) error{Truncated}!void {
        if (r.d.len - r.pos < n) return error.Truncated;
        r.pos += n;
    }
};

const LoadError = error{ Truncated, TooComplex } || Allocator.Error;

/// A glyph point in font units; `flag` is the simple-glyph flag byte.
const Pt = struct {
    x: f64,
    y: f64,
    flag: u8,

    const on_curve = 0x01;
    const x_short = 0x02;
    const y_short = 0x04;
    const repeat = 0x08;
    /// With x_short: positive; without: same as the previous x.
    const x_same = 0x10;
    const y_same = 0x20;

    fn on(p: Pt) bool {
        return p.flag & on_curve != 0;
    }
};

/// One component record of a composite glyph.
const Component = struct {
    flags: u16,
    gid: u32,
    arg1: i32,
    arg2: i32,
    /// x' = a·x + c·y + dx, y' = b·x + d·y + dy.
    a: f64 = 1,
    b: f64 = 0,
    c: f64 = 0,
    d: f64 = 1,

    const arg_words = 0x0001;
    const args_xy = 0x0002;
    const have_scale = 0x0008;
    const more_components = 0x0020;
    const xy_scale = 0x0040;
    const two_by_two = 0x0080;
    const scaled_offset = 0x0800;
    const unscaled_offset = 0x1000;

    fn read(r: *Reader) error{Truncated}!Component {
        const flags = try r.int16();
        var c: Component = .{ .flags = flags, .gid = try r.int16(), .arg1 = 0, .arg2 = 0 };
        const xy = flags & args_xy != 0;
        if (flags & arg_words != 0) {
            c.arg1 = if (xy) try r.sint16() else try r.int16();
            c.arg2 = if (xy) try r.sint16() else try r.int16();
        } else {
            const b1 = try r.byte();
            const b2 = try r.byte();
            c.arg1 = if (xy) @as(i8, @bitCast(b1)) else b1;
            c.arg2 = if (xy) @as(i8, @bitCast(b2)) else b2;
        }
        if (flags & have_scale != 0) {
            c.a = try r.f2dot14();
            c.d = c.a;
        } else if (flags & xy_scale != 0) {
            c.a = try r.f2dot14();
            c.d = try r.f2dot14();
        } else if (flags & two_by_two != 0) {
            c.a = try r.f2dot14();
            c.b = try r.f2dot14();
            c.c = try r.f2dot14();
            c.d = try r.f2dot14();
        }
        return c;
    }

    /// Transform the component's points `pts[first..]` into the composite
    /// glyph whose own points start at `base`.
    fn place(c: Component, pts: []Pt, base: usize, first: usize) void {
        var dx: f64 = 0;
        var dy: f64 = 0;
        if (c.flags & args_xy != 0) {
            dx = @floatFromInt(c.arg1);
            dy = @floatFromInt(c.arg2);
            if (c.flags & scaled_offset != 0 and c.flags & unscaled_offset == 0) {
                dx *= std.math.hypot(c.a, c.c);
                dy *= std.math.hypot(c.b, c.d);
            }
        } else {
            // Point matching: move the component so its point arg2 lands
            // on the composite's point arg1. Out-of-range numbers (common
            // in broken subsets) leave the component unmoved.
            const pi = base + @as(usize, @intCast(c.arg1));
            const ci = first + @as(usize, @intCast(c.arg2));
            if (pi < first and ci < pts.len) {
                const q = pts[ci];
                dx = pts[pi].x - (c.a * q.x + c.c * q.y);
                dy = pts[pi].y - (c.b * q.x + c.d * q.y);
            }
        }
        const identity = c.a == 1 and c.b == 0 and c.c == 0 and c.d == 1;
        for (pts[first..]) |*p| {
            if (identity) {
                p.x += dx;
                p.y += dy;
            } else {
                const x = p.x;
                p.x = c.a * x + c.c * p.y + dx;
                p.y = c.b * x + c.d * p.y + dy;
            }
        }
    }
};

/// A glyph being assembled: points in font units and contour ends,
/// components already transformed into the top-level glyph's space.
const Outline = struct {
    pts: std.ArrayList(Pt) = .empty,
    /// Exclusive end index into `pts` of each contour, non-decreasing.
    ends: std.ArrayList(u32) = .empty,
    /// Component records of the composites being loaded (a stack).
    recs: std.ArrayList(Component) = .empty,
    /// Glyph ids being loaded at each depth, for cycle detection.
    stack: [max_depth]u32 = undefined,
    components: u32 = 0,

    fn deinit(ol: *Outline, gpa: Allocator) void {
        ol.pts.deinit(gpa);
        ol.ends.deinit(gpa);
        ol.recs.deinit(gpa);
    }

    fn rollback(ol: *Outline, n_pts: usize, n_ends: usize) void {
        ol.pts.shrinkRetainingCapacity(n_pts);
        ol.ends.shrinkRetainingCapacity(n_ends);
    }

    fn loadSimple(ol: *Outline, gpa: Allocator, g: []const u8, n_contours: u16) LoadError!void {
        if (n_contours == 0) return;
        var r: Reader = .{ .d = g, .pos = 10 };
        const base: u32 = @intCast(ol.pts.items.len);
        // The point count is the last end point plus one: check the budget
        // before reading the rest.
        if (g.len - 10 < 2 * @as(usize, n_contours)) return error.Truncated;
        const n_pts = @as(u32, rd16(g, 10 + 2 * @as(u64, n_contours - 1))) + 1;
        if (base + n_pts > max_points) return error.TooComplex;
        const e0 = ol.ends.items.len;
        try ol.ends.ensureUnusedCapacity(gpa, n_contours);
        for (0..n_contours) |_| ol.ends.appendAssumeCapacity(base + @as(u32, try r.int16()) + 1);
        // Keep the ends ordered and inside the glyph even when endPts is not.
        var prev = base;
        for (ol.ends.items[e0..]) |*e| {
            e.* = @max(prev, @min(e.*, base + n_pts));
            prev = e.*;
        }
        try r.skip(try r.int16()); // instructions

        try ol.pts.ensureUnusedCapacity(gpa, n_pts);
        while (ol.pts.items.len - base < n_pts) {
            const flag = try r.byte();
            ol.pts.appendAssumeCapacity(.{ .x = 0, .y = 0, .flag = flag });
            if (flag & Pt.repeat != 0) {
                const left = n_pts - (ol.pts.items.len - base);
                const count = @min(try r.byte(), left);
                ol.pts.appendNTimesAssumeCapacity(.{ .x = 0, .y = 0, .flag = flag }, count);
            }
        }
        const pts = ol.pts.items[base..];
        var x: i32 = 0;
        for (pts) |*p| {
            if (p.flag & Pt.x_short != 0) {
                const v: i32 = try r.byte();
                x +%= if (p.flag & Pt.x_same != 0) v else -v;
            } else if (p.flag & Pt.x_same == 0) {
                x +%= try r.sint16();
            }
            p.x = @floatFromInt(x);
        }
        var y: i32 = 0;
        for (pts) |*p| {
            if (p.flag & Pt.y_short != 0) {
                const v: i32 = try r.byte();
                y +%= if (p.flag & Pt.y_same != 0) v else -v;
            } else if (p.flag & Pt.y_same == 0) {
                y +%= try r.sint16();
            }
            p.y = @floatFromInt(y);
        }
    }

    /// Append the contours to `path`, scaled by `k`. On failure the path
    /// is left as it was.
    fn emit(ol: *const Outline, path: *geom.Path, k: f64) Allocator.Error!void {
        const verbs0 = path.verbs.items.len;
        const points0 = path.points.items.len;
        const start0 = path.start;
        const open0 = path.open;
        errdefer {
            path.verbs.shrinkRetainingCapacity(verbs0);
            path.points.shrinkRetainingCapacity(points0);
            path.start = start0;
            path.open = open0;
        }
        const pts = ol.pts.items;
        const n_contours = ol.ends.items.len;
        try path.verbs.ensureUnusedCapacity(path.gpa, pts.len + 3 * n_contours);
        try path.points.ensureUnusedCapacity(path.gpa, 2 * pts.len + 2 * n_contours);
        var s: usize = 0;
        for (ol.ends.items) |end| {
            const e = @min(end, pts.len);
            if (e < s + 2) {
                // Single points (anchors for point matching) draw nothing.
                s = @max(s, e);
                continue;
            }
            try emitContour(path, pts[s..e], k);
            s = e;
        }
    }
};

/// One closed quadratic contour. Consecutive off-curve points imply an
/// on-curve point midway; a contour may start off-curve or have no
/// on-curve points at all.
fn emitContour(path: *geom.Path, pts: []const Pt, k: f64) Allocator.Error!void {
    const n = pts.len;
    var start: geom.Point = undefined;
    var from: usize = 0;
    var to: usize = n;
    if (pts[0].on()) {
        start = .{ .x = pts[0].x, .y = pts[0].y };
        from = 1;
    } else if (pts[n - 1].on()) {
        start = .{ .x = pts[n - 1].x, .y = pts[n - 1].y };
        to = n - 1;
    } else {
        start = .{ .x = (pts[0].x + pts[n - 1].x) / 2, .y = (pts[0].y + pts[n - 1].y) / 2 };
    }
    try path.moveTo(start.x * k, start.y * k);
    var ctrl: ?geom.Point = null;
    for (pts[from..to]) |p| {
        if (p.on()) {
            if (ctrl) |c| {
                try path.quadTo(c.x * k, c.y * k, p.x * k, p.y * k);
            } else {
                try path.lineTo(p.x * k, p.y * k);
            }
            ctrl = null;
        } else {
            if (ctrl) |c| {
                try path.quadTo(c.x * k, c.y * k, (c.x + p.x) / 2 * k, (c.y + p.y) / 2 * k);
            }
            ctrl = .{ .x = p.x, .y = p.y };
        }
    }
    if (ctrl) |c| try path.quadTo(c.x * k, c.y * k, start.x * k, start.y * k);
    try path.close();
}

/// A cmap subtable in a supported format, checked enough for lookups to
/// stay in bounds.
const Subtable = struct {
    id: Font.CmapId,
    format: u16,
    /// From the subtable header to the end of the cmap table (the length
    /// fields are unreliable, e.g. 16-bit lengths of big format 4 tables).
    data: []const u8,
    /// segCount (4), entryCount (6), numChars (10), numGroups (12, 13).
    count: u32 = 0,
    /// firstCode (6), startCharCode (10).
    first: u32 = 0,
    /// Segments/groups ascending and disjoint, so binary search works.
    sorted: bool = true,

    fn init(id: Font.CmapId, d: []const u8) ?Subtable {
        const format = rd16(d, 0);
        var st: Subtable = .{ .id = id, .format = format, .data = d };
        switch (format) {
            0 => if (d.len < 7) return null,
            2 => if (d.len < 518 + 8) return null,
            4 => {
                if (d.len < 16) return null;
                st.count = rd16(d, 6) / 2;
                if (st.count == 0) return null;
                const starts = 16 + 2 * @as(u64, st.count);
                var prev_end: i64 = -1;
                for (0..st.count) |i| {
                    const end: i64 = rd16(d, 14 + 2 * i);
                    const start: i64 = rd16(d, starts + 2 * i);
                    if (end <= prev_end or start <= prev_end) {
                        st.sorted = false;
                        break;
                    }
                    prev_end = end;
                }
            },
            6 => {
                if (d.len < 10) return null;
                st.first = rd16(d, 6);
                st.count = rd16(d, 8);
            },
            10 => {
                if (d.len < 20) return null;
                st.first = rd32(d, 12);
                st.count = @intCast(@min(rd32(d, 16), (d.len - 20) / 2));
            },
            12, 13 => {
                if (d.len < 16) return null;
                st.count = @intCast(@min(rd32(d, 12), (d.len - 16) / 12));
                var prev_end: i64 = -1;
                for (0..st.count) |i| {
                    const start: i64 = rd32(d, 16 + 12 * i);
                    const end: i64 = rd32(d, 20 + 12 * i);
                    if (start <= prev_end) {
                        st.sorted = false;
                        break;
                    }
                    prev_end = @max(prev_end, end);
                }
            },
            else => return null,
        }
        return st;
    }

    /// Glyph id for `code`, 0 when unmapped.
    fn lookup(st: *const Subtable, code: u32) u32 {
        const d = st.data;
        return switch (st.format) {
            0 => if (code < 256) rd8(d, 6 + @as(u64, code)) else 0,
            2 => lookup2(d, code),
            4 => st.lookup4(code),
            6, 10 => {
                if (code < st.first or code - st.first >= st.count) return 0;
                const array: u64 = if (st.format == 6) 10 else 20;
                return rd16(d, array + 2 * @as(u64, code - st.first));
            },
            12, 13 => st.lookup12(code),
            else => 0,
        };
    }

    /// High-byte mapping (CJK multi-byte encodings).
    fn lookup2(d: []const u8, code: u32) u32 {
        if (code > 0xFFFF) return 0;
        const hi = code >> 8;
        var key: u32 = undefined;
        var byte: u32 = undefined;
        if (hi == 0) {
            // A single-byte code, unless that byte starts two-byte codes.
            if (rd16(d, 6 + 2 * @as(u64, code)) != 0) return 0;
            key = 0;
            byte = code;
        } else {
            key = rd16(d, 6 + 2 * @as(u64, hi));
            if (key == 0) return 0;
            byte = code & 0xFF;
        }
        const sh: u64 = 518 + @as(u64, key / 8) * 8;
        const first = rd16(d, sh);
        const count = rd16(d, sh + 2);
        const delta = rd16(d, sh + 4);
        const range_offset = rd16(d, sh + 6);
        if (byte < first or byte - first >= count) return 0;
        const g = rd16(d, sh + 6 + range_offset + 2 * @as(u64, byte - first));
        if (g == 0) return 0;
        return g +% delta;
    }

    /// Segment mapping to delta values (the usual BMP table).
    fn lookup4(st: *const Subtable, code: u32) u32 {
        if (code > 0xFFFF) return 0;
        const d = st.data;
        const n: u64 = st.count;
        const starts = 16 + 2 * n;
        const deltas = 16 + 4 * n;
        const offsets = 16 + 6 * n;
        var i: u64 = 0;
        if (st.sorted) {
            // First segment whose end is >= code.
            var hi: u64 = n;
            while (i < hi) {
                const mid = i + (hi - i) / 2;
                if (rd16(d, 14 + 2 * mid) < code) i = mid + 1 else hi = mid;
            }
            if (i == n or rd16(d, starts + 2 * i) > code) return 0;
        } else {
            while (i < n) : (i += 1) {
                if (rd16(d, starts + 2 * i) <= code and code <= rd16(d, 14 + 2 * i)) break;
            } else return 0;
        }
        const start = rd16(d, starts + 2 * i);
        const delta = rd16(d, deltas + 2 * i);
        const range_offset = rd16(d, offsets + 2 * i);
        if (range_offset == 0) return @as(u16, @truncate(code)) +% delta;
        const g = rd16(d, offsets + 2 * i + range_offset + 2 * @as(u64, code - start));
        if (g == 0) return 0;
        return g +% delta;
    }

    /// Segmented coverage (12) and many-to-one range mappings (13).
    fn lookup12(st: *const Subtable, code: u32) u32 {
        const d = st.data;
        const n: u64 = st.count;
        var i: u64 = 0;
        if (st.sorted) {
            // Last group whose start is <= code.
            var hi: u64 = n;
            while (i < hi) {
                const mid = i + (hi - i) / 2;
                if (rd32(d, 16 + 12 * mid) <= code) i = mid + 1 else hi = mid;
            }
            if (i == 0) return 0;
            i -= 1;
            if (code > rd32(d, 20 + 12 * i)) return 0;
        } else {
            while (i < n) : (i += 1) {
                if (rd32(d, 16 + 12 * i) <= code and code <= rd32(d, 20 + 12 * i)) break;
            } else return 0;
        }
        const start = rd32(d, 16 + 12 * i);
        const glyph: u64 = rd32(d, 24 + 12 * i);
        const gid = if (st.format == 12) glyph + (code - start) else glyph;
        return if (gid > std.math.maxInt(u32)) 0 else @intCast(gid);
    }
};

/// The 258 glyph names of the standard Macintosh order (post formats 1
/// and 2).
const mac_glyph_names = [258][]const u8{
    ".notdef",      ".null",         "nonmarkingreturn", "space",          "exclam",           "quotedbl",      "numbersign",    "dollar",
    "percent",      "ampersand",     "quotesingle",      "parenleft",      "parenright",       "asterisk",      "plus",          "comma",
    "hyphen",       "period",        "slash",            "zero",           "one",              "two",           "three",         "four",
    "five",         "six",           "seven",            "eight",          "nine",             "colon",         "semicolon",     "less",
    "equal",        "greater",       "question",         "at",             "A",                "B",             "C",             "D",
    "E",            "F",             "G",                "H",              "I",                "J",             "K",             "L",
    "M",            "N",             "O",                "P",              "Q",                "R",             "S",             "T",
    "U",            "V",             "W",                "X",              "Y",                "Z",             "bracketleft",   "backslash",
    "bracketright", "asciicircum",   "underscore",       "grave",          "a",                "b",             "c",             "d",
    "e",            "f",             "g",                "h",              "i",                "j",             "k",             "l",
    "m",            "n",             "o",                "p",              "q",                "r",             "s",             "t",
    "u",            "v",             "w",                "x",              "y",                "z",             "braceleft",     "bar",
    "braceright",   "asciitilde",    "Adieresis",        "Aring",          "Ccedilla",         "Eacute",        "Ntilde",        "Odieresis",
    "Udieresis",    "aacute",        "agrave",           "acircumflex",    "adieresis",        "atilde",        "aring",         "ccedilla",
    "eacute",       "egrave",        "ecircumflex",      "edieresis",      "iacute",           "igrave",        "icircumflex",   "idieresis",
    "ntilde",       "oacute",        "ograve",           "ocircumflex",    "odieresis",        "otilde",        "uacute",        "ugrave",
    "ucircumflex",  "udieresis",     "dagger",           "degree",         "cent",             "sterling",      "section",       "bullet",
    "paragraph",    "germandbls",    "registered",       "copyright",      "trademark",        "acute",         "dieresis",      "notequal",
    "AE",           "Oslash",        "infinity",         "plusminus",      "lessequal",        "greaterequal",  "yen",           "mu",
    "partialdiff",  "summation",     "product",          "pi",             "integral",         "ordfeminine",   "ordmasculine",  "Omega",
    "ae",           "oslash",        "questiondown",     "exclamdown",     "logicalnot",       "radical",       "florin",        "approxequal",
    "Delta",        "guillemotleft", "guillemotright",   "ellipsis",       "nonbreakingspace", "Agrave",        "Atilde",        "Otilde",
    "OE",           "oe",            "endash",           "emdash",         "quotedblleft",     "quotedblright", "quoteleft",     "quoteright",
    "divide",       "lozenge",       "ydieresis",        "Ydieresis",      "fraction",         "currency",      "guilsinglleft", "guilsinglright",
    "fi",           "fl",            "daggerdbl",        "periodcentered", "quotesinglbase",   "quotedblbase",  "perthousand",   "Acircumflex",
    "Ecircumflex",  "Aacute",        "Edieresis",        "Egrave",         "Iacute",           "Icircumflex",   "Idieresis",     "Igrave",
    "Oacute",       "Ocircumflex",   "apple",            "Ograve",         "Uacute",           "Ucircumflex",   "Ugrave",        "dotlessi",
    "circumflex",   "tilde",         "macron",           "breve",          "dotaccent",        "ring",          "cedilla",       "hungarumlaut",
    "ogonek",       "caron",         "Lslash",           "lslash",         "Scaron",           "scaron",        "Zcaron",        "zcaron",
    "brokenbar",    "Eth",           "eth",              "Yacute",         "yacute",           "Thorn",         "thorn",         "minus",
    "multiply",     "onesuperior",   "twosuperior",      "threesuperior",  "onehalf",          "onequarter",    "threequarters", "franc",
    "Gbreve",       "gbreve",        "Idotaccent",       "Scedilla",       "scedilla",         "Cacute",        "cacute",        "Ccaron",
    "ccaron",       "dcroat",
};

// Tests. Synthetic fonts are built with the helpers below; the Liberation
// fonts shipped for the web viewer are read at runtime when present.

const testing = std.testing;

/// Big-endian byte builder for synthetic fonts.
const TestBuf = struct {
    gpa: Allocator,
    bytes: std.ArrayList(u8) = .empty,

    fn init(gpa: Allocator) TestBuf {
        return .{ .gpa = gpa };
    }

    fn deinit(b: *TestBuf) void {
        b.bytes.deinit(b.gpa);
    }

    fn int(b: *TestBuf, comptime T: type, v: T) !void {
        var x: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &x, v, .big);
        try b.bytes.appendSlice(b.gpa, &x);
    }

    fn raw(b: *TestBuf, s: []const u8) !void {
        try b.bytes.appendSlice(b.gpa, s);
    }

    fn zeros(b: *TestBuf, n: usize) !void {
        try b.bytes.appendNTimes(b.gpa, 0, n);
    }

    fn toOwned(b: *TestBuf) ![]u8 {
        return b.bytes.toOwnedSlice(b.gpa);
    }
};

const TestTable = struct { tag: *const [4]u8, data: []const u8 };

fn testSfnt(gpa: Allocator, version: u32, tables: []const TestTable) ![]u8 {
    var b: TestBuf = .init(gpa);
    errdefer b.deinit();
    try b.int(u32, version);
    try b.int(u16, @intCast(tables.len));
    try b.zeros(6);
    var off: u32 = @intCast(12 + 16 * tables.len);
    for (tables) |t| {
        try b.raw(t.tag);
        try b.int(u32, 0);
        try b.int(u32, off);
        try b.int(u32, @intCast(t.data.len));
        off += @intCast(std.mem.alignForward(usize, t.data.len, 4));
    }
    for (tables) |t| {
        try b.raw(t.data);
        try b.zeros(std.mem.alignForward(usize, t.data.len, 4) - t.data.len);
    }
    return b.toOwned();
}

fn testHead(gpa: Allocator, upem: u16, loca_format: u16) ![]u8 {
    var b: TestBuf = .init(gpa);
    errdefer b.deinit();
    try b.int(u32, 0x00010000); // version
    try b.int(u32, 0x00010000); // fontRevision
    try b.int(u32, 0); // checkSumAdjustment
    try b.int(u32, 0x5F0F3CF5); // magicNumber
    try b.int(u16, 0); // flags
    try b.int(u16, upem);
    try b.zeros(30); // dates, bbox, macStyle, lowestRecPPEM, fontDirectionHint
    try b.int(u16, loca_format);
    try b.int(u16, 0); // glyphDataFormat
    return b.toOwned();
}

const TestPt = struct { x: i16, y: i16, on: bool = true };

/// A simple glyph with plain 16-bit coordinates.
fn testSimpleGlyph(gpa: Allocator, contours: []const []const TestPt) ![]u8 {
    var b: TestBuf = .init(gpa);
    errdefer b.deinit();
    try b.int(i16, @intCast(contours.len));
    try b.zeros(8); // bbox, unused by the parser
    var end: i32 = -1;
    for (contours) |c| {
        end += @intCast(c.len);
        try b.int(u16, @intCast(end));
    }
    try b.int(u16, 0); // no instructions
    for (contours) |c| for (c) |p| try b.int(u8, if (p.on) 1 else 0);
    var prev: i16 = 0;
    for (contours) |c| for (c) |p| {
        try b.int(i16, p.x - prev);
        prev = p.x;
    };
    prev = 0;
    for (contours) |c| for (c) |p| {
        try b.int(i16, p.y - prev);
        prev = p.y;
    };
    return b.toOwned();
}

const TestFontSpec = struct {
    glyphs: []const []const u8 = &.{},
    upem: u16 = 1000,
    head: bool = true,
    /// indexToLocFormat written to head; null: the format actually used.
    head_loca_format: ?u16 = null,
    long_loca: bool = false,
    /// Raw loca, replacing the one computed from `glyphs`.
    loca: ?[]const u8 = null,
    maxp: bool = true,
    /// numGlyphs in maxp; null: the number of glyphs.
    num_glyphs: ?u16 = null,
    advances: ?[]const u16 = null,
    num_hmetrics: ?u16 = null,
    hhea: bool = true,
    cmap: ?[]const u8 = null,
    post: ?[]const u8 = null,
    version: u32 = 0x00010000,
    glyf: bool = true,
    extra: ?TestTable = null,
};

fn testFont(gpa: Allocator, spec: TestFontSpec) ![]u8 {
    var glyf: TestBuf = .init(gpa);
    defer glyf.deinit();
    var loca: TestBuf = .init(gpa);
    defer loca.deinit();
    for (spec.glyphs) |g| {
        const off: u32 = @intCast(glyf.bytes.items.len);
        if (spec.long_loca) try loca.int(u32, off) else try loca.int(u16, @intCast(off / 2));
        try glyf.raw(g);
        try glyf.zeros(std.mem.alignForward(usize, g.len, 4) - g.len);
    }
    const end: u32 = @intCast(glyf.bytes.items.len);
    if (spec.long_loca) try loca.int(u32, end) else try loca.int(u16, @intCast(end / 2));

    var tables: std.ArrayList(TestTable) = .empty;
    defer tables.deinit(gpa);
    var owned: std.ArrayList([]u8) = .empty;
    defer {
        for (owned.items) |o| gpa.free(o);
        owned.deinit(gpa);
    }
    if (spec.head) {
        const h = try testHead(gpa, spec.upem, spec.head_loca_format orelse @intFromBool(spec.long_loca));
        try owned.append(gpa, h);
        try tables.append(gpa, .{ .tag = "head", .data = h });
    }
    if (spec.maxp) {
        var m: TestBuf = .init(gpa);
        errdefer m.deinit();
        try m.int(u32, 0x00005000);
        try m.int(u16, spec.num_glyphs orelse @intCast(spec.glyphs.len));
        try owned.append(gpa, try m.toOwned());
        try tables.append(gpa, .{ .tag = "maxp", .data = owned.getLast() });
    }
    if (spec.glyf) {
        try tables.append(gpa, .{ .tag = "glyf", .data = glyf.bytes.items });
        try tables.append(gpa, .{ .tag = "loca", .data = spec.loca orelse loca.bytes.items });
    }
    if (spec.advances) |adv| {
        const n_full: u16 = spec.num_hmetrics orelse @intCast(adv.len);
        if (spec.hhea) {
            var h: TestBuf = .init(gpa);
            errdefer h.deinit();
            try h.int(u32, 0x00010000);
            try h.zeros(30);
            try h.int(u16, n_full);
            try owned.append(gpa, try h.toOwned());
            try tables.append(gpa, .{ .tag = "hhea", .data = owned.getLast() });
        }
        var h: TestBuf = .init(gpa);
        errdefer h.deinit();
        for (adv, 0..) |a, i| {
            if (i < n_full) try h.int(u16, a);
            try h.int(i16, 0);
        }
        try owned.append(gpa, try h.toOwned());
        try tables.append(gpa, .{ .tag = "hmtx", .data = owned.getLast() });
    }
    if (spec.cmap) |c| try tables.append(gpa, .{ .tag = "cmap", .data = c });
    if (spec.post) |p| try tables.append(gpa, .{ .tag = "post", .data = p });
    if (spec.extra) |t| try tables.append(gpa, t);
    return testSfnt(gpa, spec.version, tables.items);
}

const TestSubtable = struct { platform: u16, encoding: u16, data: []const u8 };

fn testCmap(gpa: Allocator, subs: []const TestSubtable) ![]u8 {
    var b: TestBuf = .init(gpa);
    errdefer b.deinit();
    try b.int(u16, 0);
    try b.int(u16, @intCast(subs.len));
    var off: u32 = @intCast(4 + 8 * subs.len);
    for (subs) |s| {
        try b.int(u16, s.platform);
        try b.int(u16, s.encoding);
        try b.int(u32, off);
        off += @intCast(s.data.len);
    }
    for (subs) |s| try b.raw(s.data);
    return b.toOwned();
}

const TestSegment = struct { start: u16, end: u16, delta: u16 = 0, glyphs: ?[]const u16 = null };

/// A format 4 subtable; segments with `glyphs` use the idRangeOffset path.
fn testFormat4(gpa: Allocator, segs: []const TestSegment) ![]u8 {
    var b: TestBuf = .init(gpa);
    errdefer b.deinit();
    const n: u16 = @intCast(segs.len);
    try b.int(u16, 4);
    try b.int(u16, 0); // length, not trusted by the parser
    try b.int(u16, 0); // language
    try b.int(u16, 2 * n);
    try b.zeros(6); // searchRange, entrySelector, rangeShift
    for (segs) |s| try b.int(u16, s.end);
    try b.int(u16, 0);
    for (segs) |s| try b.int(u16, s.start);
    for (segs) |s| try b.int(u16, s.delta);
    var array_pos: u16 = 0;
    for (segs, 0..) |s, i| {
        if (s.glyphs) |g| {
            try b.int(u16, 2 * (n - @as(u16, @intCast(i))) + 2 * array_pos);
            array_pos += @intCast(g.len);
        } else try b.int(u16, 0);
    }
    for (segs) |s| if (s.glyphs) |g| for (g) |v| try b.int(u16, v);
    return b.toOwned();
}

const TestGroup = struct { start: u32, end: u32, glyph: u32 };

fn testFormat12(gpa: Allocator, format: u16, groups: []const TestGroup) ![]u8 {
    var b: TestBuf = .init(gpa);
    errdefer b.deinit();
    try b.int(u16, format);
    try b.int(u16, 0);
    try b.int(u32, @intCast(16 + 12 * groups.len));
    try b.int(u32, 0);
    try b.int(u32, @intCast(groups.len));
    for (groups) |g| {
        try b.int(u32, g.start);
        try b.int(u32, g.end);
        try b.int(u32, g.glyph);
    }
    return b.toOwned();
}

/// Verbs and points agree, the path starts with a move, and every
/// coordinate is finite.
fn testExpectConsistent(path: *const geom.Path) !void {
    var n: usize = 0;
    for (path.verbs.items, 0..) |v, i| {
        if (i == 0) try testing.expectEqual(geom.Verb.move, v);
        n += v.pointCount();
    }
    try testing.expectEqual(n, path.points.items.len);
    for (path.points.items) |p| try testing.expect(std.math.isFinite(p.x) and std.math.isFinite(p.y));
}

fn testCountMoves(path: *const geom.Path) usize {
    return std.mem.count(geom.Verb, path.verbs.items, &.{.move});
}

fn testExpectPoints(path: *const geom.Path, want: []const [2]f64) !void {
    try testing.expectEqual(want.len, path.points.items.len);
    for (want, path.points.items) |w, p| {
        try testing.expectApproxEqAbs(w[0], p.x, 1e-9);
        try testing.expectApproxEqAbs(w[1], p.y, 1e-9);
    }
}

const test_square = [_]TestPt{ .{ .x = 0, .y = 0 }, .{ .x = 100, .y = 0 }, .{ .x = 100, .y = 100 }, .{ .x = 0, .y = 100 } };
const test_triangle = [_]TestPt{ .{ .x = 0, .y = 0 }, .{ .x = 100, .y = 0 }, .{ .x = 50, .y = 80 } };

test "Liberation Sans: outlines, metrics, cmaps and glyph names" {
    const gpa = testing.allocator;
    const io = testing.io;
    var dir = std.Io.Dir.cwd().openDir(io, "src/server/assets/pdfjs/standard_fonts", .{}) catch return error.SkipZigTest;
    defer dir.close(io);
    const files = [_][]const u8{ "LiberationSans-Regular.ttf", "LiberationSans-Bold.ttf", "LiberationSans-Italic.ttf", "LiberationSans-BoldItalic.ttf" };
    for (files, 0..) |file, font_index| {
        const data = try dir.readFileAlloc(io, file, gpa, .unlimited);
        defer gpa.free(data);
        var f = try Font.parse(gpa, data);
        defer f.deinit();
        try testing.expectEqual(@as(u16, 2048), f.units_per_em);
        try testing.expectEqual(@as(u32, 681), f.num_glyphs);
        try testing.expect(f.hasGlyf());
        try testing.expect(f.table("CFF ") == null);
        try testing.expectEqual(font_index == 2, f.loca_long);

        var path: geom.Path = .init(gpa);
        defer path.deinit();
        var drawn: usize = 0;
        for (0..f.num_glyphs) |gid| {
            path.clear();
            try f.glyphPath(@intCast(gid), &path);
            try testExpectConsistent(&path);
            if (!path.isEmpty()) drawn += 1;
            try testing.expect(f.advanceWidth(@intCast(gid)) != null);
        }
        try testing.expect(drawn > 600);

        // 'A': straight lines only, so the point bounds are the glyph box.
        const a = f.cmapLookup(3, 1, 'A').?;
        try testing.expectEqual(@as(u32, 36), a);
        path.clear();
        try f.glyphPath(a, &path);
        try testing.expectEqual(@as(usize, 2), testCountMoves(&path));
        const box = path.bounds();
        try testing.expect(box.x0 > -0.1 and box.x0 < 0.1 and box.x1 > 0.5 and box.x1 < 0.8);
        try testing.expect(box.y0 > -0.01 and box.y0 < 0.01 and box.y1 > 0.65 and box.y1 < 0.72);
        if (font_index == 0) {
            try testing.expectEqual(@as(f64, 1366.0 / 2048.0), f.advanceWidth(a).?);
            try testing.expectApproxEqAbs(@as(f64, 4.0 / 2048.0), box.x0, 1e-12);
            try testing.expectApproxEqAbs(@as(f64, 1362.0 / 2048.0), box.x1, 1e-12);
            try testing.expectApproxEqAbs(@as(f64, 1409.0 / 2048.0), box.y1, 1e-12);
        }
        const a_points = try gpa.dupe(geom.Point, path.points.items);
        defer gpa.free(a_points);

        // 'O': outer and inner contours, quadratic curves.
        path.clear();
        try f.glyphPath(f.cmapLookup(3, 1, 'O').?, &path);
        try testing.expectEqual(@as(usize, 2), testCountMoves(&path));
        try testing.expect(std.mem.indexOfScalar(geom.Verb, path.verbs.items, .quad) != null);

        // Aacute is a composite: 'A' unmoved, then the accent above it.
        const aacute = f.cmapLookup(3, 1, 0xC1).?;
        const glyph = f.glyf[f.glyphRange(aacute).?.start..];
        try testing.expect(@as(i16, @bitCast(rd16(glyph, 0))) < 0);
        path.clear();
        try f.glyphPath(aacute, &path);
        try testing.expectEqual(@as(usize, 3), testCountMoves(&path));
        try testing.expect(path.bounds().y1 > box.y1 + 0.05);
        if (font_index == 0) {
            for (a_points, path.points.items[0..a_points.len]) |p, q| {
                try testing.expectEqual(p.x, q.x);
                try testing.expectEqual(p.y, q.y);
            }
        }

        // post format 2 names, standard and custom.
        try testing.expectEqual(a, f.glyphForName("A").?);
        try testing.expectEqual(aacute, f.glyphForName("Aacute").?);
        try testing.expectEqual(@as(u32, 0), f.glyphForName(".notdef").?);
        try testing.expect(f.glyphForName("no-such-glyph") == null);
        const named = [_]struct { []const u8, u32 }{
            .{ "exclam", 0x21 },     .{ "uni00A0", 0xA0 },   .{ "dcroat", 0x111 },    .{ "Idotaccent", 0x130 },
            .{ "lozenge", 0x25CA },  .{ "franc", 0x20A3 },   .{ "Omega", 0x3A9 },     .{ "perthousand", 0x2030 },
            .{ "Ydieresis", 0x178 }, .{ "onehalf", 0xBD },   .{ "minus", 0x2212 },    .{ "ccaron", 0x10D },
            .{ "Thorn", 0xDE },      .{ "brokenbar", 0xA6 }, .{ "germandbls", 0xDF }, .{ "quotesingle", 0x27 },
            .{ "Ograve", 0xD2 },     .{ "ogonek", 0x2DB },   .{ "Delta", 0x394 },     .{ "mu", 0x3BC },
        };
        for (named) |n| {
            const want = f.cmapLookup(3, 1, n[1]) orelse continue;
            const got = f.glyphForName(n[0]) orelse {
                std.debug.print("{s}: no glyph named {s}\n", .{ file, n[0] });
                return error.TestUnexpectedResult;
            };
            try testing.expectEqual(want, got);
        }

        // The subtables in file order; the Macintosh one maps Mac Roman.
        const ids = f.cmaps();
        try testing.expectEqual(@as(usize, 3), ids.len);
        try testing.expectEqual(Font.CmapId{ .platform = 0, .encoding = 3 }, ids[0]);
        try testing.expectEqual(Font.CmapId{ .platform = 1, .encoding = 0 }, ids[1]);
        try testing.expectEqual(Font.CmapId{ .platform = 3, .encoding = 1 }, ids[2]);
        try testing.expect(f.hasCmap(1, 0) and !f.hasCmap(3, 0));
        try testing.expectEqual(a, f.cmapLookup(1, 0, 0x41).?);
        try testing.expectEqual(aacute, f.cmapLookup(1, 0, 0xE7).?);
        try testing.expectEqual(a, f.cmapLookup(0, 3, 'A').?);
        try testing.expect(f.cmapLookup(3, 1, 0xFFFF) == null);
        try testing.expect(f.cmapLookup(3, 1, 0x10000) == null);
        try testing.expect(f.cmapLookup(3, 0, 'A') == null);

        // The bold fonts end hmtx with bare left side bearings: those
        // glyphs share the last advance.
        if (font_index == 1) try testing.expectEqual(@as(u32, 674), f.num_hmetrics);
        if (f.num_hmetrics < f.num_glyphs) {
            try testing.expectEqual(f.advanceWidth(f.num_hmetrics - 1).?, f.advanceWidth(f.num_glyphs - 1).?);
        }
    }
}

test "cmap formats 0, 2, 4, 6, 10, 12 and 13" {
    const gpa = testing.allocator;
    var subs: std.ArrayList(TestSubtable) = .empty;
    defer subs.deinit(gpa);
    var owned: std.ArrayList([]u8) = .empty;
    defer {
        for (owned.items) |o| gpa.free(o);
        owned.deinit(gpa);
    }

    // Format 0: bytes.
    var f0: TestBuf = .init(gpa);
    defer f0.deinit();
    try f0.int(u16, 0);
    try f0.int(u16, 262);
    try f0.int(u16, 0);
    for (0..256) |c| try f0.int(u8, if (c == 0x41) 9 else 0);
    try subs.append(gpa, .{ .platform = 1, .encoding = 0, .data = f0.bytes.items });

    // Format 4: delta segments, the glyph array path (with its delta) and
    // a segment running up to 0xFFFF, whose deltas wrap around.
    try owned.append(gpa, try testFormat4(gpa, &.{
        .{ .start = 0x20, .end = 0x22, .delta = 1 -% @as(u16, 0x20) },
        .{ .start = 0x41, .end = 0x43, .glyphs = &.{ 5, 0, 7 } },
        .{ .start = 0x100, .end = 0x100, .delta = 2, .glyphs = &.{3} },
        .{ .start = 0xFFF0, .end = 0xFFFF, .delta = 10 -% @as(u16, 0xFFF0) },
    }));
    try subs.append(gpa, .{ .platform = 3, .encoding = 1, .data = owned.getLast() });

    // Format 6: trimmed array.
    var f6: TestBuf = .init(gpa);
    defer f6.deinit();
    for ([_]u16{ 6, 18, 0, 0x30, 4, 1, 2, 0, 4 }) |v| try f6.int(u16, v);
    try subs.append(gpa, .{ .platform = 3, .encoding = 0, .data = f6.bytes.items });

    // Formats 12 and 13: groups; glyph 150 is past numGlyphs.
    try owned.append(gpa, try testFormat12(gpa, 12, &.{
        .{ .start = 0x20, .end = 0x25, .glyph = 30 },
        .{ .start = 0x30, .end = 0x30, .glyph = 150 },
        .{ .start = 0x1F600, .end = 0x1F602, .glyph = 40 },
    }));
    try subs.append(gpa, .{ .platform = 3, .encoding = 10, .data = owned.getLast() });
    try owned.append(gpa, try testFormat12(gpa, 13, &.{.{ .start = 0x100, .end = 0x1FF, .glyph = 50 }}));
    try subs.append(gpa, .{ .platform = 0, .encoding = 6, .data = owned.getLast() });

    // Format 10: trimmed 32-bit array.
    var f10: TestBuf = .init(gpa);
    defer f10.deinit();
    try f10.int(u16, 10);
    try f10.int(u16, 0);
    try f10.int(u32, 24);
    try f10.int(u32, 0);
    try f10.int(u32, 0x10000);
    try f10.int(u32, 2);
    try f10.int(u16, 11);
    try f10.int(u16, 12);
    try subs.append(gpa, .{ .platform = 0, .encoding = 4, .data = f10.bytes.items });

    // Format 2: single bytes through subHeader 0, two-byte codes led by
    // 0x81 through subHeader 1.
    var f2: TestBuf = .init(gpa);
    defer f2.deinit();
    try f2.int(u16, 2);
    try f2.int(u16, 1050);
    try f2.int(u16, 0);
    for (0..256) |hi| try f2.int(u16, if (hi == 0x81) 8 else 0);
    for ([_]u16{ 0, 256, 0, 10, 0x40, 2, 0, 514 }) |v| try f2.int(u16, v);
    for (0..256) |c| try f2.int(u16, if (c == 0x41) 9 else 0);
    try f2.int(u16, 60);
    try f2.int(u16, 61);
    try subs.append(gpa, .{ .platform = 3, .encoding = 2, .data = f2.bytes.items });

    // Unsorted segments and groups fall back to a linear search; the
    // closing 0xFFFF segment maps to glyph 0.
    try owned.append(gpa, try testFormat4(gpa, &.{
        .{ .start = 0x60, .end = 0x61 },
        .{ .start = 0x10, .end = 0x11, .delta = 2 },
        .{ .start = 0xFFFF, .end = 0xFFFF, .delta = 1 },
    }));
    try subs.append(gpa, .{ .platform = 3, .encoding = 3, .data = owned.getLast() });
    try owned.append(gpa, try testFormat12(gpa, 12, &.{
        .{ .start = 0x50, .end = 0x51, .glyph = 70 },
        .{ .start = 0x10, .end = 0x11, .glyph = 80 },
    }));
    try subs.append(gpa, .{ .platform = 3, .encoding = 4, .data = owned.getLast() });

    // A second (3,1) and an unsupported format: neither is used.
    try owned.append(gpa, try testFormat12(gpa, 12, &.{.{ .start = 0x20, .end = 0x22, .glyph = 90 }}));
    try subs.append(gpa, .{ .platform = 3, .encoding = 1, .data = owned.getLast() });
    try owned.append(gpa, try gpa.dupe(u8, &.{ 0, 14, 0, 0, 0, 10, 0, 0, 0, 0 }));
    try subs.append(gpa, .{ .platform = 0, .encoding = 5, .data = owned.getLast() });

    const cmap = try testCmap(gpa, subs.items);
    defer gpa.free(cmap);
    const data = try testFont(gpa, .{ .num_glyphs = 100, .cmap = cmap });
    defer gpa.free(data);
    var f = try Font.parse(gpa, data);
    defer f.deinit();
    try testing.expectEqual(@as(u32, 100), f.num_glyphs);
    try testing.expectEqual(@as(usize, 9), f.cmaps().len);
    try testing.expect(!f.hasCmap(0, 5));

    try testing.expectEqual(@as(?u32, 9), f.cmapLookup(1, 0, 0x41));
    try testing.expectEqual(@as(?u32, null), f.cmapLookup(1, 0, 0x42));
    try testing.expectEqual(@as(?u32, null), f.cmapLookup(1, 0, 0x141));

    try testing.expectEqual(@as(?u32, 1), f.cmapLookup(3, 1, 0x20));
    try testing.expectEqual(@as(?u32, 3), f.cmapLookup(3, 1, 0x22));
    try testing.expectEqual(@as(?u32, null), f.cmapLookup(3, 1, 0x23));
    try testing.expectEqual(@as(?u32, 5), f.cmapLookup(3, 1, 0x41));
    try testing.expectEqual(@as(?u32, null), f.cmapLookup(3, 1, 0x42));
    try testing.expectEqual(@as(?u32, 7), f.cmapLookup(3, 1, 0x43));
    try testing.expectEqual(@as(?u32, 5), f.cmapLookup(3, 1, 0x100));
    try testing.expectEqual(@as(?u32, 10), f.cmapLookup(3, 1, 0xFFF0));
    try testing.expectEqual(@as(?u32, 25), f.cmapLookup(3, 1, 0xFFFF));
    try testing.expectEqual(@as(?u32, null), f.cmapLookup(3, 1, 0x10000));
    try testing.expectEqual(@as(?u32, null), f.cmapLookup(3, 1, 0));

    try testing.expectEqual(@as(?u32, 1), f.cmapLookup(3, 0, 0x30));
    try testing.expectEqual(@as(?u32, 2), f.cmapLookup(3, 0, 0x31));
    try testing.expectEqual(@as(?u32, null), f.cmapLookup(3, 0, 0x32));
    try testing.expectEqual(@as(?u32, 4), f.cmapLookup(3, 0, 0x33));
    try testing.expectEqual(@as(?u32, null), f.cmapLookup(3, 0, 0x34));
    try testing.expectEqual(@as(?u32, null), f.cmapLookup(3, 0, 0x2F));

    try testing.expectEqual(@as(?u32, 30), f.cmapLookup(3, 10, 0x20));
    try testing.expectEqual(@as(?u32, 32), f.cmapLookup(3, 10, 0x22));
    try testing.expectEqual(@as(?u32, null), f.cmapLookup(3, 10, 0x26));
    try testing.expectEqual(@as(?u32, null), f.cmapLookup(3, 10, 0x30));
    try testing.expectEqual(@as(?u32, 41), f.cmapLookup(3, 10, 0x1F601));
    try testing.expectEqual(@as(?u32, null), f.cmapLookup(3, 10, 0x1F603));
    try testing.expectEqual(@as(?u32, null), f.cmapLookup(3, 10, 0x1F));
    try testing.expectEqual(@as(?u32, null), f.cmapLookup(3, 10, 0xFFFFFFFF));

    try testing.expectEqual(@as(?u32, 50), f.cmapLookup(0, 6, 0x100));
    try testing.expectEqual(@as(?u32, 50), f.cmapLookup(0, 6, 0x1FF));
    try testing.expectEqual(@as(?u32, null), f.cmapLookup(0, 6, 0x200));

    try testing.expectEqual(@as(?u32, 11), f.cmapLookup(0, 4, 0x10000));
    try testing.expectEqual(@as(?u32, 12), f.cmapLookup(0, 4, 0x10001));
    try testing.expectEqual(@as(?u32, null), f.cmapLookup(0, 4, 0x10002));
    try testing.expectEqual(@as(?u32, null), f.cmapLookup(0, 4, 0xFFFF));

    try testing.expectEqual(@as(?u32, 9), f.cmapLookup(3, 2, 0x41));
    try testing.expectEqual(@as(?u32, null), f.cmapLookup(3, 2, 0x42));
    try testing.expectEqual(@as(?u32, null), f.cmapLookup(3, 2, 0x81));
    try testing.expectEqual(@as(?u32, 60), f.cmapLookup(3, 2, 0x8140));
    try testing.expectEqual(@as(?u32, 61), f.cmapLookup(3, 2, 0x8141));
    try testing.expectEqual(@as(?u32, null), f.cmapLookup(3, 2, 0x8142));
    try testing.expectEqual(@as(?u32, null), f.cmapLookup(3, 2, 0x8240));

    try testing.expect(!f.subtable(3, 3).?.sorted);
    try testing.expectEqual(@as(?u32, 0x60), f.cmapLookup(3, 3, 0x60));
    try testing.expectEqual(@as(?u32, 0x13), f.cmapLookup(3, 3, 0x11));
    try testing.expectEqual(@as(?u32, null), f.cmapLookup(3, 3, 0x12));
    try testing.expectEqual(@as(?u32, null), f.cmapLookup(3, 3, 0xFFFF));
    try testing.expect(!f.subtable(3, 4).?.sorted);
    try testing.expectEqual(@as(?u32, 71), f.cmapLookup(3, 4, 0x51));
    try testing.expectEqual(@as(?u32, 80), f.cmapLookup(3, 4, 0x10));
    try testing.expectEqual(@as(?u32, null), f.cmapLookup(3, 4, 0x12));
}

/// A simple glyph using short, same and repeat flags and instructions:
/// a triangle (0,0) (100,0) (50,80) and a square (200,0)-(300,100).
const test_packed_glyph = [_]u8{
    0x00, 0x02, 0, 0, 0, 0, 0, 0, 0, 0, // 2 contours, bbox
    0x00, 0x02, 0x00, 0x06, // endPtsOfContours
    0x00, 0x02, 0xB0, 0x00, // 2 bytes of instructions
    0x31, 0x33, 0x27, 0x09, 0x03, // flags; the last repeats 3 times
    100, 50, 0x00, 0x96, 0x00, 0x64, 0x00, 0x00, 0xFF, 0x9C, // x
    80, 0xFF, 0xB0, 0x00, 0x00, 0x00, 0x64, 0x00, 0x00, // y
};

test "simple glyphs: flags, off-curve points and damaged data" {
    const gpa = testing.allocator;
    const off_curve = try testSimpleGlyph(gpa, &.{
        &.{ .{ .x = 0, .y = 0, .on = false }, .{ .x = 100, .y = 0 }, .{ .x = 100, .y = 100, .on = false }, .{ .x = 0, .y = 100 } },
        &.{ .{ .x = 200, .y = 0, .on = false }, .{ .x = 300, .y = 0, .on = false }, .{ .x = 300, .y = 100, .on = false }, .{ .x = 200, .y = 100, .on = false } },
        &.{.{ .x = 500, .y = 500 }},
    });
    defer gpa.free(off_curve);
    const implied = try testSimpleGlyph(gpa, &.{
        &.{ .{ .x = 0, .y = 0 }, .{ .x = 100, .y = 0, .on = false }, .{ .x = 100, .y = 100, .on = false }, .{ .x = 0, .y = 100 } },
    });
    defer gpa.free(implied);
    const no_contours: [10]u8 = @splat(0);
    const data = try testFont(gpa, .{
        .glyphs = &.{ "", &test_packed_glyph, off_curve, implied, &no_contours, test_packed_glyph[0..38] },
        .advances = &.{ 500, 600, 700 },
    });
    defer gpa.free(data);
    var f = try Font.parse(gpa, data);
    defer f.deinit();
    try testing.expectEqual(@as(u32, 6), f.num_glyphs);
    var path: geom.Path = .init(gpa);
    defer path.deinit();

    try f.glyphPath(0, &path);
    try testing.expect(path.isEmpty());

    try f.glyphPath(1, &path);
    try testing.expectEqualSlices(geom.Verb, &.{ .move, .line, .line, .close, .move, .line, .line, .line, .close }, path.verbs.items);
    try testExpectPoints(&path, &.{ .{ 0, 0 }, .{ 0.1, 0 }, .{ 0.05, 0.08 }, .{ 0.2, 0 }, .{ 0.3, 0 }, .{ 0.3, 0.1 }, .{ 0.2, 0.1 } });

    // A contour starting off-curve begins at its last (on-curve) point; an
    // all-off-curve contour begins midway between its first and last
    // points; a lone point draws nothing.
    path.clear();
    try f.glyphPath(2, &path);
    try testing.expectEqualSlices(geom.Verb, &.{ .move, .quad, .quad, .close, .move, .quad, .quad, .quad, .quad, .close }, path.verbs.items);
    try testExpectPoints(&path, &.{
        .{ 0, 0.1 },    .{ 0, 0 },      .{ 0.1, 0 },   .{ 0.1, 0.1 },  .{ 0, 0.1 },
        .{ 0.2, 0.05 }, .{ 0.2, 0 },    .{ 0.25, 0 },  .{ 0.3, 0 },    .{ 0.3, 0.05 },
        .{ 0.3, 0.1 },  .{ 0.25, 0.1 }, .{ 0.2, 0.1 }, .{ 0.2, 0.05 },
    });

    // Consecutive off-curve points imply an on-curve point between them.
    path.clear();
    try f.glyphPath(3, &path);
    try testing.expectEqualSlices(geom.Verb, &.{ .move, .quad, .quad, .close }, path.verbs.items);
    try testExpectPoints(&path, &.{ .{ 0, 0 }, .{ 0.1, 0 }, .{ 0.1, 0.05 }, .{ 0.1, 0.1 }, .{ 0, 0.1 } });

    // No contours: empty, not an error.
    path.clear();
    try f.glyphPath(4, &path);
    try testing.expect(path.isEmpty());

    // Truncated coordinates fail and leave the path alone.
    try path.moveTo(1, 2);
    try path.lineTo(3, 4);
    try testing.expectError(error.InvalidFont, f.glyphPath(5, &path));
    try testing.expectEqual(@as(usize, 2), path.verbs.items.len);
    try testing.expectEqual(@as(usize, 2), path.points.items.len);

    // Ids past the end are empty.
    path.clear();
    try f.glyphPath(6, &path);
    try f.glyphPath(std.math.maxInt(u32), &path);
    try testing.expect(path.isEmpty());

    // Metrics: the last full record covers the rest.
    try testing.expectEqual(@as(?f64, 0.5), f.advanceWidth(0));
    try testing.expectEqual(@as(?f64, 0.7), f.advanceWidth(2));
    try testing.expectEqual(@as(?f64, 0.7), f.advanceWidth(5));
    try testing.expectEqual(@as(?f64, 0.7), f.advanceWidth(std.math.maxInt(u32)));
}

const TestComp = struct {
    gid: u16,
    flags: u16 = Component.args_xy,
    arg1: i32 = 0,
    arg2: i32 = 0,
    /// F2Dot14 values matching the scale flags.
    scale: []const i16 = &.{},
};

/// A composite glyph; MORE_COMPONENTS and ARG_1_AND_2_ARE_WORDS are set
/// as needed.
fn testComposite(gpa: Allocator, comps: []const TestComp) ![]u8 {
    var b: TestBuf = .init(gpa);
    errdefer b.deinit();
    try b.int(i16, -1);
    try b.zeros(8);
    for (comps, 0..) |c, i| {
        var flags = c.flags;
        if (i + 1 < comps.len) flags |= Component.more_components;
        const xy = flags & Component.args_xy != 0;
        const fits = if (xy)
            c.arg1 >= -128 and c.arg1 <= 127 and c.arg2 >= -128 and c.arg2 <= 127
        else
            c.arg1 <= 255 and c.arg2 <= 255;
        if (!fits) flags |= Component.arg_words;
        try b.int(u16, flags);
        try b.int(u16, c.gid);
        if (flags & Component.arg_words != 0) {
            if (xy) {
                try b.int(i16, @intCast(c.arg1));
                try b.int(i16, @intCast(c.arg2));
            } else {
                try b.int(u16, @intCast(c.arg1));
                try b.int(u16, @intCast(c.arg2));
            }
        } else if (xy) {
            try b.int(i8, @intCast(c.arg1));
            try b.int(i8, @intCast(c.arg2));
        } else {
            try b.int(u8, @intCast(c.arg1));
            try b.int(u8, @intCast(c.arg2));
        }
        for (c.scale) |s| try b.int(i16, s);
    }
    return b.toOwned();
}

/// Glyphs for the composite tests (and the corruption test).
fn testCompositeFont(gpa: Allocator) ![]u8 {
    var glyphs: std.ArrayList([]u8) = .empty;
    defer {
        for (glyphs.items) |g| gpa.free(g);
        glyphs.deinit(gpa);
    }
    const C = Component;
    try glyphs.append(gpa, try gpa.dupe(u8, "")); // 0
    try glyphs.append(gpa, try testSimpleGlyph(gpa, &.{&test_square})); // 1
    // 2: half size, moved right; then a full square placed by matching its
    // point 0 to the composite's point 2.
    try glyphs.append(gpa, try testComposite(gpa, &.{
        .{ .gid = 1, .flags = C.args_xy | C.have_scale, .arg1 = 200, .scale = &.{0x2000} },
        .{ .gid = 1, .flags = 0, .arg1 = 2, .arg2 = 0 },
    }));
    // 3: itself (skipped), then rotated a quarter turn and moved.
    try glyphs.append(gpa, try testComposite(gpa, &.{
        .{ .gid = 3 },
        .{ .gid = 1, .flags = C.args_xy | C.two_by_two, .arg1 = 10, .scale = &.{ 0, 0x4000, -0x4000, 0 } },
    }));
    // 4: x/y scale with a scaled offset; unmatched point numbers (unmoved);
    // a missing glyph.
    try glyphs.append(gpa, try testComposite(gpa, &.{
        .{ .gid = 1, .flags = C.args_xy | C.xy_scale | C.scaled_offset, .arg1 = 10, .arg2 = 20, .scale = &.{ 0x6000, 0x2000 } },
        .{ .gid = 1, .flags = 0, .arg1 = 999, .arg2 = 0 },
        .{ .gid = 999 },
    }));
    // 5 and 6 refer to each other.
    try glyphs.append(gpa, try testComposite(gpa, &.{.{ .gid = 6 }}));
    try glyphs.append(gpa, try testComposite(gpa, &.{ .{ .gid = 5 }, .{ .gid = 1, .arg2 = 200 } }));
    // 7 -> 8 -> 9 -> 1, 64 times each: 262144 squares without a budget.
    for (7..10) |g| {
        var comps: [64]TestComp = undefined;
        for (&comps, 0..) |*c, i| c.* = .{ .gid = if (g == 9) 1 else @intCast(g + 1), .arg1 = @intCast(i) };
        try glyphs.append(gpa, try testComposite(gpa, &comps));
    }
    // 10 -> 11 -> ... -> 19 -> 1: deeper than the nesting limit from 10,
    // within it from 13.
    for (10..20) |g| try glyphs.append(gpa, try testComposite(gpa, &.{.{ .gid = if (g == 19) 1 else @intCast(g + 1) }}));
    // 20: the second record is cut short; the first still counts.
    var cut: TestBuf = .init(gpa);
    errdefer cut.deinit();
    try cut.int(i16, -1);
    try cut.zeros(8);
    for ([_]u16{ C.args_xy | C.more_components, 1, 0, C.args_xy }) |v| try cut.int(u16, v);
    try glyphs.append(gpa, try cut.toOwned());

    var list: [21][]const u8 = undefined;
    for (&list, glyphs.items) |*l, g| l.* = g;
    return testFont(gpa, .{ .glyphs = &list });
}

test "composite glyphs: offsets, scales, point matching, cycles and limits" {
    const gpa = testing.allocator;
    const data = try testCompositeFont(gpa);
    defer gpa.free(data);
    var f = try Font.parse(gpa, data);
    defer f.deinit();
    var path: geom.Path = .init(gpa);
    defer path.deinit();

    try f.glyphPath(2, &path);
    try testing.expectEqualSlices(geom.Verb, &.{ .move, .line, .line, .line, .close, .move, .line, .line, .line, .close }, path.verbs.items);
    try testExpectPoints(&path, &.{
        .{ 0.2, 0 },     .{ 0.25, 0 },    .{ 0.25, 0.05 }, .{ 0.2, 0.05 },
        .{ 0.25, 0.05 }, .{ 0.35, 0.05 }, .{ 0.35, 0.15 }, .{ 0.25, 0.15 },
    });

    path.clear();
    try f.glyphPath(3, &path);
    try testExpectPoints(&path, &.{ .{ 0.01, 0 }, .{ 0.01, 0.1 }, .{ -0.09, 0.1 }, .{ -0.09, 0 } });

    path.clear();
    try f.glyphPath(4, &path);
    try testExpectPoints(&path, &.{
        .{ 0.015, 0.01 }, .{ 0.165, 0.01 }, .{ 0.165, 0.06 }, .{ 0.015, 0.06 },
        .{ 0, 0 },        .{ 0.1, 0 },      .{ 0.1, 0.1 },    .{ 0, 0.1 },
    });

    for ([_]u32{ 5, 6 }) |gid| {
        path.clear();
        try f.glyphPath(gid, &path);
        try testExpectPoints(&path, &.{ .{ 0, 0.2 }, .{ 0.1, 0.2 }, .{ 0.1, 0.3 }, .{ 0, 0.3 } });
    }

    path.clear();
    try f.glyphPath(7, &path);
    try testExpectConsistent(&path);
    const squares = testCountMoves(&path);
    try testing.expect(squares > 1000 and squares <= max_components);

    path.clear();
    try f.glyphPath(10, &path);
    try testing.expect(path.isEmpty());
    try f.glyphPath(13, &path);
    try testing.expectEqual(@as(usize, 1), testCountMoves(&path));

    path.clear();
    try f.glyphPath(20, &path);
    try testExpectPoints(&path, &.{ .{ 0, 0 }, .{ 0.1, 0 }, .{ 0.1, 0.1 }, .{ 0, 0.1 } });
}

test "missing tables, implausible unitsPerEm and hmtx without hhea" {
    const gpa = testing.allocator;
    const square = try testSimpleGlyph(gpa, &.{&test_square});
    defer gpa.free(square);
    var path: geom.Path = .init(gpa);
    defer path.deinit();

    // glyf and loca alone.
    {
        const data = try testFont(gpa, .{ .glyphs = &.{ "", square }, .head = false, .maxp = false });
        defer gpa.free(data);
        var f = try Font.parse(gpa, data);
        defer f.deinit();
        try testing.expectEqual(@as(u16, 1000), f.units_per_em);
        try testing.expectEqual(@as(u32, 2), f.num_glyphs);
        try f.glyphPath(1, &path);
        try testExpectPoints(&path, &.{ .{ 0, 0 }, .{ 0.1, 0 }, .{ 0.1, 0.1 }, .{ 0, 0.1 } });
        try testing.expect(f.advanceWidth(1) == null);
        try testing.expectEqual(@as(usize, 0), f.cmaps().len);
        try testing.expect(!f.hasCmap(3, 1));
        try testing.expect(f.cmapLookup(3, 1, 'A') == null);
        try testing.expect(f.glyphForName("A") == null);
    }
    // unitsPerEm outside 16..16384 falls back to 1000.
    for ([_][2]u16{ .{ 5, 1000 }, .{ 20000, 1000 }, .{ 0, 1000 }, .{ 2048, 2048 }, .{ 16, 16 } }) |c| {
        const data = try testFont(gpa, .{ .glyphs = &.{ "", square }, .upem = c[0], .advances = &.{ 0, 512 } });
        defer gpa.free(data);
        var f = try Font.parse(gpa, data);
        defer f.deinit();
        try testing.expectEqual(c[1], f.units_per_em);
        try testing.expectEqual(512.0 / @as(f64, @floatFromInt(c[1])), f.advanceWidth(1).?);
    }
    // hmtx without hhea: the record count follows from its size.
    {
        const data = try testFont(gpa, .{ .glyphs = &.{ "", square, square }, .advances = &.{ 500, 600, 700 }, .num_hmetrics = 2, .hhea = false });
        defer gpa.free(data);
        var f = try Font.parse(gpa, data);
        defer f.deinit();
        try testing.expectEqual(@as(u32, 2), f.num_hmetrics);
        try testing.expectEqual(@as(?f64, 0.6), f.advanceWidth(2));
    }
}

test "loca: wrong format, out of order, past the end, too short" {
    const gpa = testing.allocator;
    const square = try testSimpleGlyph(gpa, &.{&test_square});
    defer gpa.free(square);
    const triangle = try testSimpleGlyph(gpa, &.{&test_triangle});
    defer gpa.free(triangle);
    const s: u16 = @intCast(std.mem.alignForward(usize, square.len, 4));
    const g: u16 = s + @as(u16, @intCast(std.mem.alignForward(usize, triangle.len, 4)));
    const square_pts = [_][2]f64{ .{ 0, 0 }, .{ 0.1, 0 }, .{ 0.1, 0.1 }, .{ 0, 0.1 } };
    const triangle_pts = [_][2]f64{ .{ 0, 0 }, .{ 0.1, 0 }, .{ 0.05, 0.08 } };
    var path: geom.Path = .init(gpa);
    defer path.deinit();

    const Case = struct {
        /// Short loca entries in bytes (halved when written).
        loca: []const u16,
        num_glyphs: u16,
        head_format: ?u16 = null,
        long: bool = false,
        /// Expected outline per glyph id: 's'quare, 't'riangle, 'e'mpty,
        /// '?' (anything, as long as nothing crashes).
        want: []const u8,
    };
    const cases = [_]Case{
        // head claims long offsets, loca is short; and the reverse.
        .{ .loca = &.{ 0, 0, s, g }, .num_glyphs = 3, .head_format = 1, .want = "est" },
        .{ .loca = &.{ 0, 0, s, g }, .num_glyphs = 3, .head_format = 0, .long = true, .want = "est" },
        // An unknown format value: decided by the data.
        .{ .loca = &.{ 0, 0, s, g }, .num_glyphs = 3, .head_format = 7, .long = true, .want = "est" },
        // Out of order: the triangle's range ends before it starts.
        .{ .loca = &.{ s, 0, g }, .num_glyphs = 2, .want = "ts" },
        // Past the end of glyf: clipped, or empty when the start is past.
        .{ .loca = &.{ 0, s, g + 400, g + 800 }, .num_glyphs = 3, .want = "ste" },
        // A range too short for the glyph: read on to the end of glyf.
        .{ .loca = &.{ 0, 12, g }, .num_glyphs = 2, .want = "s?" },
        // The final offset missing: the last glyph runs to the end of glyf.
        .{ .loca = &.{ 0, s }, .num_glyphs = 2, .want = "st" },
        // maxp counts too few glyphs: loca decides.
        .{ .loca = &.{ 0, s, g }, .num_glyphs = 1, .want = "st" },
    };
    for (cases) |c| {
        var loca: TestBuf = .init(gpa);
        defer loca.deinit();
        for (c.loca) |v| if (c.long) try loca.int(u32, v) else try loca.int(u16, v / 2);
        const data = try testFont(gpa, .{
            .glyphs = &.{ square, triangle },
            .loca = loca.bytes.items,
            .num_glyphs = c.num_glyphs,
            .head_loca_format = c.head_format orelse @intFromBool(c.long),
        });
        defer gpa.free(data);
        var f = try Font.parse(gpa, data);
        defer f.deinit();
        try testing.expectEqual(c.long, f.loca_long);
        try testing.expectEqual(@as(u32, @intCast(c.want.len)), f.num_glyphs);
        for (c.want, 0..) |w, gid| {
            path.clear();
            const r = f.glyphPath(@intCast(gid), &path);
            switch (w) {
                's' => {
                    try r;
                    try testExpectPoints(&path, &square_pts);
                },
                't' => {
                    try r;
                    try testExpectPoints(&path, &triangle_pts);
                },
                'e' => {
                    try r;
                    try testing.expect(path.isEmpty());
                },
                else => {
                    r catch {};
                    try testExpectConsistent(&path);
                },
            }
        }
    }

    // A wildly wrong maxp count does not overturn a consistent loca.
    var loca: TestBuf = .init(gpa);
    defer loca.deinit();
    for ([_]u32{ 0, 0, s, g }) |v| try loca.int(u32, v);
    const data = try testFont(gpa, .{ .glyphs = &.{ square, triangle }, .loca = loca.bytes.items, .num_glyphs = 60000, .long_loca = true });
    defer gpa.free(data);
    var f = try Font.parse(gpa, data);
    defer f.deinit();
    try testing.expect(f.loca_long);
    try testing.expectEqual(@as(u32, 60000), f.num_glyphs);
    path.clear();
    try f.glyphPath(1, &path);
    try testExpectPoints(&path, &square_pts);
    path.clear();
    try f.glyphPath(2, &path);
    try testExpectPoints(&path, &triangle_pts);
    path.clear();
    try f.glyphPath(3, &path);
    try f.glyphPath(59999, &path);
    try testing.expect(path.isEmpty());
}

test "post formats 1, 2, 2.5 and 3" {
    const gpa = testing.allocator;
    const header: [28]u8 = @splat(0);

    // Format 1: the standard order, for as many glyphs as maxp has.
    {
        var post: TestBuf = .init(gpa);
        defer post.deinit();
        try post.int(u32, 0x00010000);
        try post.raw(&header);
        const data = try testFont(gpa, .{ .num_glyphs = 258, .post = post.bytes.items, .glyf = false });
        defer gpa.free(data);
        var f = try Font.parse(gpa, data);
        defer f.deinit();
        try testing.expectEqual(@as(?u32, 0), f.glyphForName(".notdef"));
        try testing.expectEqual(@as(?u32, 36), f.glyphForName("A"));
        try testing.expectEqual(@as(?u32, 257), f.glyphForName("dcroat"));
        try testing.expectEqual(@as(?u32, null), f.glyphForName("uni0041"));
    }
    // Format 2: standard and custom names; the first glyph wins; bad
    // indexes and a string running past the table are ignored.
    {
        var post: TestBuf = .init(gpa);
        defer post.deinit();
        try post.int(u32, 0x00020000);
        try post.raw(&header);
        const idx = [_]u16{ 0, 36, 258, 259, 258, 300, 260 };
        try post.int(u16, idx.len);
        for (idx) |v| try post.int(u16, v);
        try post.raw("\x03foo\x03bar\x09trunc");
        const data = try testFont(gpa, .{ .num_glyphs = 7, .post = post.bytes.items, .glyf = false });
        defer gpa.free(data);
        var f = try Font.parse(gpa, data);
        defer f.deinit();
        try testing.expectEqual(@as(?u32, 1), f.glyphForName("A"));
        try testing.expectEqual(@as(?u32, 2), f.glyphForName("foo"));
        try testing.expectEqual(@as(?u32, 3), f.glyphForName("bar"));
        try testing.expectEqual(@as(?u32, null), f.glyphForName("trunc"));
        try testing.expectEqual(@as(?u32, null), f.glyphForName("B"));
    }
    // Format 2.5: offsets into the standard order.
    {
        var post: TestBuf = .init(gpa);
        defer post.deinit();
        try post.int(u32, 0x00025000);
        try post.raw(&header);
        try post.int(u16, 3);
        try post.raw(&.{ 0, 35, 1 });
        const data = try testFont(gpa, .{ .num_glyphs = 3, .post = post.bytes.items, .glyf = false });
        defer gpa.free(data);
        var f = try Font.parse(gpa, data);
        defer f.deinit();
        try testing.expectEqual(@as(?u32, 0), f.glyphForName(".notdef"));
        try testing.expectEqual(@as(?u32, 1), f.glyphForName("A"));
        try testing.expectEqual(@as(?u32, 2), f.glyphForName("space"));
    }
    // Format 3: no names.
    {
        var post: TestBuf = .init(gpa);
        defer post.deinit();
        try post.int(u32, 0x00030000);
        try post.raw(&header);
        const data = try testFont(gpa, .{ .num_glyphs = 3, .post = post.bytes.items, .glyf = false });
        defer gpa.free(data);
        var f = try Font.parse(gpa, data);
        defer f.deinit();
        try testing.expectEqual(@as(?u32, null), f.glyphForName(".notdef"));
    }
}

test "collections and CFF-flavoured OpenType" {
    const gpa = testing.allocator;
    const square = try testSimpleGlyph(gpa, &.{&test_square});
    defer gpa.free(square);
    const sub = try testFormat4(gpa, &.{ .{ .start = 'A', .end = 'A', .delta = 1 -% @as(u16, 'A') }, .{ .start = 0xFFFF, .end = 0xFFFF, .delta = 1 } });
    defer gpa.free(sub);
    const cmap = try testCmap(gpa, &.{.{ .platform = 3, .encoding = 1, .data = sub }});
    defer gpa.free(cmap);
    var path: geom.Path = .init(gpa);
    defer path.deinit();

    // A 'ttcf' header in front of the font; table offsets count from the
    // start of the collection.
    {
        const font = try testFont(gpa, .{ .glyphs = &.{ "", square }, .cmap = cmap });
        defer gpa.free(font);
        var ttc: TestBuf = .init(gpa);
        defer ttc.deinit();
        try ttc.raw("ttcf");
        try ttc.int(u32, 0x00010000);
        try ttc.int(u32, 1);
        try ttc.int(u32, 16);
        try ttc.raw(font);
        const n = rd16(font, 4);
        for (0..n) |i| {
            const at = 16 + 12 + 16 * i + 8;
            const off = std.mem.readInt(u32, ttc.bytes.items[at..][0..4], .big);
            std.mem.writeInt(u32, ttc.bytes.items[at..][0..4], off + 16, .big);
        }
        var f = try Font.parse(gpa, ttc.bytes.items);
        defer f.deinit();
        const gid = f.cmapLookup(3, 1, 'A').?;
        try testing.expectEqual(@as(u32, 1), gid);
        try f.glyphPath(gid, &path);
        try testExpectPoints(&path, &.{ .{ 0, 0 }, .{ 0.1, 0 }, .{ 0.1, 0.1 }, .{ 0, 0.1 } });
    }
    // 'OTTO': outlines live in the CFF table, handed out raw.
    {
        const cff = "\x01\x00\x04\x02cff-data";
        const data = try testFont(gpa, .{
            .version = tagInt("OTTO"),
            .glyf = false,
            .num_glyphs = 5,
            .cmap = cmap,
            .extra = .{ .tag = "CFF ", .data = cff },
        });
        defer gpa.free(data);
        var f = try Font.parse(gpa, data);
        defer f.deinit();
        try testing.expect(!f.hasGlyf());
        try testing.expectEqualStrings(cff, f.table("CFF ").?);
        try testing.expectEqual(@as(u32, 5), f.num_glyphs);
        try testing.expectEqual(@as(?u32, 1), f.cmapLookup(3, 1, 'A'));
        path.clear();
        try f.glyphPath(1, &path);
        try testing.expect(path.isEmpty());
    }
}

test "data without a usable table directory is rejected" {
    const gpa = testing.allocator;
    const bad = [_][]const u8{
        "",
        "\x00\x01\x00\x00",
        "\x00\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00", // no tables
        "\x00\x01\x00\x00\x00\x03\x00\x00\x00\x00\x00\x00head", // records cut off
        "ttcf\x00\x01\x00\x00\x00\x00\x00\x00", // no fonts
        "ttcf\x00\x01\x00\x00\x00\x00\x00\x01\x00\x00\x10\x00", // font past the end
        "%PDF-1.7\n1 0 obj\n<< /Type /Catalog >>\nendobj\n",
        // A table starting past the end of the data.
        "\x00\x01\x00\x00\x00\x01\x00\x00\x00\x00\x00\x00glyf\x00\x00\x00\x00\x00\x00\x10\x00\x00\x00\x00\x04",
        // Unknown version and unknown tables.
        "ABCD\x00\x01\x00\x00\x00\x00\x00\x00zzzz\x00\x00\x00\x00\x00\x00\x00\x1c\x00\x00\x00\x00",
    };
    for (bad) |data| try testing.expectError(error.InvalidFont, Font.parse(gpa, data));

    // An unknown version is fine when the tables look like a font.
    var f = try Font.parse(gpa, "ABCD\x00\x01\x00\x00\x00\x00\x00\x00cmap\x00\x00\x00\x00\x00\x00\x00\x1c\x00\x00\x00\x00");
    defer f.deinit();
    try testing.expectEqual(@as(usize, 0), f.cmaps().len);
}

test "table directories and cmaps with thousands of entries" {
    const gpa = testing.allocator;
    // 65535 table records, record 1 repeating the tag of record 0 (the
    // first one wins): checking each against the tables kept so far took
    // seconds per font.
    var b: TestBuf = .init(gpa);
    defer b.deinit();
    try b.int(u32, 0x00010000);
    try b.int(u16, 0xFFFF);
    try b.zeros(6);
    for (0..0xFFFF) |i| {
        try b.int(u32, if (i == 1) 0 else @as(u32, @intCast(i)));
        try b.int(u32, 0);
        try b.int(u32, if (i == 1) 4 else 0);
        try b.int(u32, 4);
    }
    var big = try Font.parse(gpa, b.bytes.items);
    defer big.deinit();
    try testing.expectEqual(@as(usize, 0xFFFE), big.tables.len);
    try testing.expectEqualSlices(u8, b.bytes.items[0..4], big.table("\x00\x00\x00\x00").?);

    // 3000 cmap subtables: each glyph lookup searched all of them.
    const sub_a = try testFormat4(gpa, &.{ .{ .start = 'A', .end = 'A', .delta = 5 -% @as(u16, 'A') }, .{ .start = 0xFFFF, .end = 0xFFFF, .delta = 1 } });
    defer gpa.free(sub_a);
    const sub_b = try testFormat4(gpa, &.{ .{ .start = 'A', .end = 'A', .delta = 6 -% @as(u16, 'A') }, .{ .start = 0xFFFF, .end = 0xFFFF, .delta = 1 } });
    defer gpa.free(sub_b);
    var subs: std.ArrayList(TestSubtable) = .empty;
    defer subs.deinit(gpa);
    for (0..3000) |i| try subs.append(gpa, .{ .platform = 7, .encoding = @intCast(3000 - i), .data = sub_b });
    try subs.append(gpa, .{ .platform = 3, .encoding = 1, .data = sub_a });
    try subs.append(gpa, .{ .platform = 3, .encoding = 1, .data = sub_b }); // ignored
    try subs.append(gpa, .{ .platform = 1, .encoding = 0, .data = sub_b });
    const cmap = try testCmap(gpa, subs.items);
    defer gpa.free(cmap);
    const data = try testFont(gpa, .{ .cmap = cmap });
    defer gpa.free(data);
    var f = try Font.parse(gpa, data);
    defer f.deinit();
    try testing.expectEqual(@as(usize, 3002), f.cmaps().len);
    try testing.expectEqual(Font.CmapId{ .platform = 7, .encoding = 3000 }, f.cmaps()[0]);
    try testing.expectEqual(@as(?u32, 5), f.cmapLookup(3, 1, 'A'));
    try testing.expectEqual(@as(?u32, 6), f.cmapLookup(1, 0, 'A'));
    try testing.expectEqual(@as(?u32, 6), f.cmapLookup(7, 1500, 'A'));
    try testing.expect(!f.hasCmap(7, 3001));
    try testing.expect(!f.hasCmap(2, 2));
    var sum: u64 = 0;
    for (0..200_000) |i| sum += f.cmapLookup(7, @intCast(1 + i % 3000), 'A') orelse 0;
    try testing.expectEqual(@as(u64, 6 * 200_000), sum);
}

/// Parse `data` and use everything: no crash, no hang, consistent paths.
fn testExercise(gpa: Allocator, data: []const u8, path: *geom.Path) !void {
    var f = Font.parse(gpa, data) catch |err| switch (err) {
        error.InvalidFont => return,
        error.OutOfMemory => return err,
    };
    defer f.deinit();
    const n = @min(f.num_glyphs +| 2, 1200);
    for (0..n) |gid| {
        path.clear();
        f.glyphPath(@intCast(gid), path) catch |err| switch (err) {
            error.InvalidFont => {},
            error.OutOfMemory => return err,
        };
        try testExpectConsistent(path);
        if (f.advanceWidth(@intCast(gid))) |w| try testing.expect(std.math.isFinite(w));
    }
    for (f.cmaps()) |id| {
        for (0..0x300) |code| _ = f.cmapLookup(id.platform, id.encoding, @intCast(code));
        for ([_]u32{ 0xF041, 0xFFFE, 0xFFFF, 0x10000, 0x1F600, 0x10FFFF, 0xFFFFFFFF }) |code| {
            _ = f.cmapLookup(id.platform, id.encoding, code);
        }
    }
    for ([_][]const u8{ ".notdef", "A", "Aacute", "uni00A0", "zzz", "" }) |name| _ = f.glyphForName(name);
    _ = f.table("CFF ");
}

fn testParseAndOutline(gpa: Allocator, data: []const u8) !void {
    var f = try Font.parse(gpa, data);
    defer f.deinit();
    var path: geom.Path = .init(gpa);
    defer path.deinit();
    for (0..f.num_glyphs) |gid| try f.glyphPath(@intCast(gid), &path);
    try testing.expect(f.cmapLookup(3, 1, 'A') != null);
    try testing.expect(f.glyphForName("foo") != null);
}

test "allocation failures are returned without leaks" {
    const gpa = testing.allocator;
    const square = try testSimpleGlyph(gpa, &.{&test_square});
    defer gpa.free(square);
    const composite = try testComposite(gpa, &.{
        .{ .gid = 1, .flags = Component.args_xy | Component.have_scale, .arg1 = 200, .scale = &.{0x2000} },
        .{ .gid = 1, .flags = 0, .arg1 = 2, .arg2 = 0 },
    });
    defer gpa.free(composite);
    const sub = try testFormat4(gpa, &.{ .{ .start = 'A', .end = 'B', .delta = 1 -% @as(u16, 'A') }, .{ .start = 0xFFFF, .end = 0xFFFF, .delta = 1 } });
    defer gpa.free(sub);
    const cmap = try testCmap(gpa, &.{ .{ .platform = 3, .encoding = 1, .data = sub }, .{ .platform = 0, .encoding = 3, .data = sub } });
    defer gpa.free(cmap);
    var post: TestBuf = .init(gpa);
    defer post.deinit();
    try post.int(u32, 0x00020000);
    try post.zeros(28);
    try post.int(u16, 3);
    for ([_]u16{ 0, 36, 258 }) |v| try post.int(u16, v);
    try post.raw("\x03foo");
    const data = try testFont(gpa, .{ .glyphs = &.{ "", square, composite }, .cmap = cmap, .post = post.bytes.items, .advances = &.{ 1, 2, 3 } });
    defer gpa.free(data);
    try testing.checkAllAllocationFailures(gpa, testParseAndOutline, .{data});
}

/// `testExercise`, mostly through an arena: the leak-checking allocator's
/// bookkeeping would dominate the run time. Every 16th run uses it.
fn testExerciseRun(gpa: Allocator, data: []const u8, path: *geom.Path, run: usize) !void {
    if (run % 16 == 0) return testExercise(gpa, data, path);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    return testExercise(arena.allocator(), data, path);
}

test "truncated and corrupted fonts never crash" {
    const gpa = testing.allocator;
    const io = testing.io;
    var path: geom.Path = .init(gpa);
    defer path.deinit();
    var prng: std.Random.DefaultPrng = .init(0x7472_7565_7479_7065);
    const random = prng.random();

    var fonts: std.ArrayList([]u8) = .empty;
    defer {
        for (fonts.items) |d| gpa.free(d);
        fonts.deinit(gpa);
    }
    try fonts.append(gpa, try testCompositeFont(gpa));
    if (std.Io.Dir.cwd().openDir(io, "src/server/assets/pdfjs/standard_fonts", .{})) |dir_| {
        var dir = dir_;
        defer dir.close(io);
        for ([_][]const u8{ "LiberationSans-Regular.ttf", "LiberationSans-Italic.ttf" }) |name| {
            try fonts.append(gpa, try dir.readFileAlloc(io, name, gpa, .unlimited));
        }
    } else |_| {}

    for (fonts.items, 0..) |original, font_index| {
        // Table boundaries, where truncation hurts most.
        var cuts: std.ArrayList(usize) = .empty;
        defer cuts.deinit(gpa);
        var f = try Font.parse(gpa, original);
        const ranges = try gpa.alloc([2]usize, f.tables.len);
        defer gpa.free(ranges);
        for (f.tables, ranges) |t, *r| {
            const start = @intFromPtr(t.data.ptr) - @intFromPtr(original.ptr);
            r.* = .{ start, start + t.data.len };
            for ([_]usize{ start, start + 1, start + t.data.len / 2, start + t.data.len -| 1 }) |c| try cuts.append(gpa, c);
        }
        f.deinit();
        const step = @max(1, original.len / 50);
        var c: usize = 0;
        while (c < original.len) : (c += step) try cuts.append(gpa, c);
        for (cuts.items, 0..) |cut, run| try testExerciseRun(gpa, original[0..@min(cut, original.len)], &path, run);

        // Random bytes overwritten: anywhere, inside one table, or in the
        // directory and the small header tables.
        const copy = try gpa.dupe(u8, original);
        defer gpa.free(copy);
        const iterations: usize = if (font_index == 0) 500 else 100;
        for (0..iterations) |iter| {
            @memcpy(copy, original);
            const hits = random.intRangeAtMost(usize, 1, 12);
            for (0..hits) |_| {
                const at = switch (iter % 3) {
                    0 => random.uintLessThan(usize, copy.len),
                    1 => blk: {
                        const r = ranges[random.uintLessThan(usize, ranges.len)];
                        if (r[1] <= r[0]) break :blk random.uintLessThan(usize, copy.len);
                        break :blk r[0] + random.uintLessThan(usize, r[1] - r[0]);
                    },
                    else => random.uintLessThan(usize, @min(copy.len, 12 + 16 * ranges.len + 64)),
                };
                copy[at] = switch (random.uintLessThan(u8, 4)) {
                    0 => 0,
                    1 => 0xFF,
                    else => random.int(u8),
                };
            }
            try testExerciseRun(gpa, copy, &path, iter);
        }
    }
}
