//! The content stream interpreter: graphics state, paths, clipping, text,
//! images, shadings, patterns, form XObjects, transparency groups, soft
//! masks, optional content and annotation appearances.
//!
//! Transparency (ISO 32000-2 11): the page is an isolated group, composited
//! over the background at the end. Groups blend in their colour space
//! (blendspace.zig): the page group's /CS when the page uses transparency
//! (as Ghostscript decides), an isolated group's /CS, the parent's space
//! for non-isolated groups. A group is painted offscreen only when that
//! changes the result: when it is composited with alpha, a blend mode or a
//! soft mask, is a knockout group or an element of one, blends in another
//! space than its parent, or blends its contents with something other than
//! a transparent backdrop. Non-isolated groups start from their backdrop,
//! which is removed again when they are composited. Text objects (/TK) and
//! paths both filled and stroked are knockout groups painted in place
//! (against a snapshot of what was below them) when transparency is in
//! effect.
//!
//! Errors in one operator (a bad image, a broken font, a malformed
//! operand) are reported as warnings and skip that operator; only running
//! out of memory aborts the page.
const std = @import("std");
const Allocator = std.mem.Allocator;
const document = @import("../document.zig");
const Document = document.Document;
const object = @import("../object.zig");
const Object = object.Object;
const Dict = object.Dict;
const Stream = object.Stream;
const content = @import("../content.zig");
const geom = @import("geom.zig");
const Matrix = geom.Matrix;
const raster = @import("raster.zig");
const IRect = raster.IRect;
const Mask = raster.Mask;
const FillRule = raster.FillRule;
const stroke_mod = @import("stroke.zig");
const canvas = @import("canvas.zig");
const Bitmap = canvas.Bitmap;
const Rgba = canvas.Rgba;
const BlendMode = canvas.BlendMode;
const color = @import("color.zig");
const ColorSpace = color.ColorSpace;
const blendspace = @import("blendspace.zig");
const Space = blendspace.Space;
const shading = @import("shading.zig");
const imagedec = @import("imagedec.zig");
const font_mod = @import("font.zig");
const Font = font_mod.Font;
const function = @import("function.zig");

/// Flattening tolerance in device pixels.
const tolerance = 0.2;
/// Thinnest stroke drawn, in device pixels.
const min_line_width = 1.0;
const max_depth = 24;
/// Per-page work limits. Forms, patterns, groups and Type 3 glyphs can draw
/// each other several times per level, which multiplies within max_depth: a
/// page stops drawing, with a warning, once it has run `Options.max_ops`
/// operators or interpreted this many bytes of content.
const max_content_bytes = 256 << 20;
/// Offscreen bitmaps of transparency groups and soft masks alive at once;
/// beyond it groups are drawn without their offscreen, with a warning.
const max_group_bytes = 1 << 30;
/// Drawing work one page may take, in units of about one pixel painted
/// (see Interp.spend): the larger of Options.max_work and work_per_pixel
/// times the page's pixels. Pages of real documents take a small fraction
/// of it (each pixel painted a few times over); one that runs out stops
/// drawing, with a warning. A unit is roughly 2 ns: 2^32 of them some 8
/// seconds.
const work_per_pixel = 64;
/// Work of one image pixel decoded, of one mesh triangle set up, of one
/// glyph outline point transformed and flattened (beside the pixels they
/// paint).
const image_pixel_work = 8;
const triangle_work = 256;
const glyph_point_work = 16;
/// Memory the mesh shadings of a page may take (each mesh loads once).
const max_mesh_bytes = 256 << 20;
/// Decoded images kept for drawing again on the same page.
const max_image_cache_bytes = 128 << 20;

const srgb_space: Space = .srgb_space;
/// Blending spaces with conversion grids, per document (device and ICC
/// spaces) and per page (CIE-based spaces); more blend in the parent's
/// space, with a warning.
const max_spaces = 32;

pub const Options = struct {
    /// Device pixels per PDF unit (dpi / 72).
    scale: f64 = 1,
    annotations: bool = true,
    /// Operators run on a page before drawing stops (see max_content_bytes).
    max_ops: usize = 1 << 24,
    /// Drawing work a page may take before drawing stops, at least (see
    /// work_per_pixel): about 8 seconds' worth. The editor may want less.
    max_work: u64 = 1 << 32,
    /// Set from another thread to stop drawing (the page is returned as
    /// drawn so far, with a warning): an editor can give up on a render
    /// that takes too long, or that nobody waits for any more.
    cancel: ?*const std.atomic.Value(bool) = null,
    /// Refuse pages larger than this many pixels.
    max_pixels: u64 = 100_000_000,
    /// Page background; null leaves it transparent.
    background: ?[3]u8 = .{ 255, 255, 255 },
    std_fonts: ?*const font_mod.StdFonts = null,
};

pub const Error = error{PageTooLarge} || document.Error;

pub const PageGeometry = struct {
    width: u32,
    height: u32,
    /// Default user space -> device pixels.
    base: Matrix,
};

/// Device size and base transformation of a page: CropBox, /Rotate and
/// /UserUnit applied.
pub fn pageGeometry(doc: *Document, page: *Dict, scale_in: f64) document.Error!PageGeometry {
    const crop = try doc.pageCropBox(page);
    const rot = try doc.pageRotation(page);
    var uu: f64 = 1;
    if (try doc.getNumber(page, "UserUnit")) |u| {
        if (u > 0 and u < 1000) uu = u;
    }
    const s = scale_in * uu;
    const x0 = crop[0];
    const y0 = crop[1];
    const x1 = crop[2];
    const y1 = crop[3];
    const w_pt = @max(x1 - x0, 1e-3);
    const h_pt = @max(y1 - y0, 1e-3);
    const sw = if (rot == 90 or rot == 270) h_pt else w_pt;
    const sh = if (rot == 90 or rot == 270) w_pt else h_pt;
    const wf = @max(1, @ceil(sw * s - 0.001));
    const hf = @max(1, @ceil(sh * s - 0.001));
    const base: Matrix = switch (rot) {
        90 => .{ .a = 0, .b = s, .c = s, .d = 0, .e = -y0 * s, .f = -x0 * s },
        180 => .{ .a = -s, .b = 0, .c = 0, .d = s, .e = x1 * s, .f = -y0 * s },
        270 => .{ .a = 0, .b = -s, .c = -s, .d = 0, .e = y1 * s, .f = x1 * s },
        else => .{ .a = s, .b = 0, .c = 0, .d = -s, .e = -x0 * s, .f = y1 * s },
    };
    return .{
        .width = @intFromFloat(@min(wf, 1 << 24)),
        .height = @intFromFloat(@min(hf, 1 << 24)),
        .base = base,
    };
}

/// Per-document rendering state: fonts and warnings persist across pages.
pub const Renderer = struct {
    gpa: Allocator,
    doc: *Document,
    opts: Options,
    /// Fonts, parsed programs, warnings: lives as long as the renderer.
    arena_state: std.heap.ArenaAllocator,
    fonts: std.AutoHashMapUnmanaged(usize, ?*Font) = .empty,
    loader: font_mod.Loader = undefined,
    raster: raster.Rasterizer,
    painter: canvas.Painter,
    warnings: std.ArrayList([]const u8) = .empty,
    oc_off: std.AutoHashMapUnmanaged(u32, void) = .empty,
    oc_loaded: bool = false,
    /// Decoded form, pattern, group and glyph streams, by address.
    decoded: std.AutoHashMapUnmanaged(usize, document.Error![]const u8) = .empty,
    /// ICC profiles, Default* spaces and the output intent (in the arena).
    cms: color.Cms = .{},
    /// What resource dictionaries use of transparency, by address.
    scans: std.AutoHashMapUnmanaged(usize, Scan) = .empty,
    /// Blending spaces of device and ICC colour spaces (which live as long
    /// as the renderer), with their conversion grids.
    spaces: std.AutoHashMapUnmanaged(usize, *Space) = .empty,
    /// Bytes of group and soft mask bitmaps alive (max_group_bytes).
    group_bytes: u64 = 0,
    /// What was done, for tests and diagnostics.
    stats: struct {
        images_decoded: usize = 0,
        shadings_loaded: usize = 0,
    } = .{},
    /// Tint transforms and shading functions, loaded once per document.
    funcs: function.Cache = .{ .arena = undefined },

    pub fn init(gpa: Allocator, doc: *Document, opts: Options) Renderer {
        return .{
            .gpa = gpa,
            .doc = doc,
            .opts = opts,
            .arena_state = .init(gpa),
            .raster = .init(gpa),
            .painter = .init(gpa),
        };
    }

    pub fn deinit(r: *Renderer) void {
        r.raster.deinit();
        r.painter.deinit();
        r.arena_state.deinit();
    }

    fn arena(r: *Renderer) Allocator {
        return r.arena_state.allocator();
    }

    fn warnCb(ctx: *anyopaque, msg: []const u8) void {
        const r: *Renderer = @ptrCast(@alignCast(ctx));
        r.warn("{s}", .{msg});
    }

    /// The content of a form, pattern, group or glyph stream, decoded once
    /// however often it is drawn.
    fn streamContent(r: *Renderer, s: *const Stream) document.Error![]const u8 {
        const gop = try r.decoded.getOrPut(r.arena(), @intFromPtr(s));
        if (!gop.found_existing) {
            const res = r.doc.decodeStream(s);
            if (res) |_| {} else |err| if (err == error.OutOfMemory) {
                r.decoded.removeByPtr(gop.key_ptr);
                return err;
            }
            gop.value_ptr.* = res;
        }
        return gop.value_ptr.*;
    }

    /// Record a warning once.
    pub fn warn(r: *Renderer, comptime fmt: []const u8, args: anytype) void {
        const msg = std.fmt.allocPrint(r.arena(), fmt, args) catch return;
        for (r.warnings.items) |w| if (std.mem.eql(u8, w, msg)) return;
        if (r.warnings.items.len >= 64) return;
        r.warnings.append(r.arena(), msg) catch {};
    }

    /// Render a page (zero-based) to a new bitmap, owned by the caller
    /// (free with `bitmap.deinit(gpa)`).
    pub fn renderPage(r: *Renderer, index: usize) Error!Bitmap {
        const doc = r.doc;
        const page = try doc.pageDict(index);
        const g = try pageGeometry(doc, page, r.opts.scale);
        if (@as(u64, g.width) * g.height > r.opts.max_pixels) return error.PageTooLarge;
        r.loader = .{ .doc = doc, .arena = r.arena(), .std_fonts = r.opts.std_fonts, .warn = .{ .ctx = r, .warnFn = warnCb } };
        r.funcs.arena = r.arena();
        try r.loadOptionalContent();
        try color.loadOutputIntent(.{ .doc = doc, .arena = r.arena(), .cms = &r.cms, .keep = r.arena() }, page);

        const rect: IRect = .{ .x0 = 0, .y0 = 0, .x1 = @intCast(g.width), .y1 = @intCast(g.height) };
        // The page group is isolated: its contents composite with a
        // transparent backdrop, and the result over the background.
        var bm = try Bitmap.init(r.gpa, rect);
        errdefer bm.deinit(r.gpa);

        var page_arena: std.heap.ArenaAllocator = .init(r.gpa);
        defer page_arena.deinit();
        var it: Interp = .{
            .r = r,
            .doc = doc,
            .arena = page_arena.allocator(),
            .target = &bm,
            .gs = .{ .ctm = g.base, .clip_rect = rect },
            .path = .init(r.gpa),
            .text_clip = .init(r.gpa),
            .pattern_base = g.base,
            .page_rect = rect,
            .work_left = @max(r.opts.max_work, @as(u64, g.width) * g.height * work_per_pixel),
        };
        defer it.deinit();
        const resources = (try doc.pageAttr(page, "Resources")) orelse Object.null;
        const res_dict = (try doc.resolve(resources)).asDict();
        // A page group in another space than sRGB.
        var group_bm: ?Bitmap = null;
        var group_bytes: u64 = 0;
        defer if (group_bm) |*b| {
            it.endTextKnockout();
            b.deinit(r.gpa);
            r.group_bytes -= group_bytes;
        };
        // A page /Group applies only to pages that use transparency, as in
        // Ghostscript. Only blend modes see the difference between the
        // background and the page group's transparent backdrop: other
        // pages are drawn on the background directly.
        const scan = it.pageScan(page, res_dict) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => Scan{ .blend = true, .transparency = true },
        };
        const page_space = if (!scan.transparency) null else it.pageGroupSpace(page, res_dict) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        };
        it.page_transparent = scan.blend or page_space != null;
        if (!it.page_transparent) if (r.opts.background) |bg| bm.fill(.{ bg[0], bg[1], bg[2], 255 });
        if (page_space) |sp| {
            group_bytes = Bitmap.bytesFor(rect, sp.n, 0);
            if (r.group_bytes + group_bytes <= max_group_bytes) {
                group_bm = try Bitmap.initSpace(r.gpa, rect, sp.n, sp.subtractive);
                r.group_bytes += group_bytes;
                it.target = &group_bm.?;
                it.space = sp;
            } else {
                group_bytes = 0;
                r.warn("the page group is too large to blend in its colour space; blended in sRGB", .{});
            }
        }
        const data = doc.pageContentsIn(page_arena.allocator(), page) catch |err| blk: {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            r.warn("page {d}: cannot decode the content stream ({s})", .{ index + 1, @errorName(err) });
            break :blk "";
        };
        try it.runContent(data, res_dict);
        it.resetState();
        if (r.opts.annotations) it.drawAnnotations(page, g.base) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => r.warn("page {d}: annotations: {s}", .{ index + 1, @errorName(err) }),
        };
        it.endTextKnockout();
        if (group_bm) |*pb| {
            const sp = it.space;
            var white: ?[4]f32 = null;
            if (r.opts.background) |bg| white = sp.fromSrgb(.{ @as(f32, @floatFromInt(bg[0])) / 255, @as(f32, @floatFromInt(bg[1])) / 255, @as(f32, @floatFromInt(bg[2])) / 255 });
            canvas.flatten(&bm, pb, white, .{ .ctx = sp, .func = toSrgbConv });
        } else if (it.page_transparent) if (r.opts.background) |bg| canvas.flattenRgb(&bm, bg);
        return bm;
    }

    fn loadOptionalContent(r: *Renderer) document.Error!void {
        if (r.oc_loaded) return;
        r.oc_loaded = true;
        const doc = r.doc;
        const cat = try doc.catalog();
        const ocp = (try doc.getDict(cat, "OCProperties")) orelse return;
        const d = (try doc.getDict(ocp, "D")) orelse return;
        const base_off = if (try doc.getName(d, "BaseState")) |b| std.mem.eql(u8, b, "OFF") else false;
        if (base_off) {
            // Everything is off except /ON entries.
            if (try doc.getArray(ocp, "OCGs")) |all| for (all.items) |o| {
                if (o.asRef()) |ref| try r.oc_off.put(r.arena(), ref.num, {});
            };
            if (try doc.getArray(d, "ON")) |on| for (on.items) |o| {
                if (o.asRef()) |ref| _ = r.oc_off.remove(ref.num);
            };
        }
        if (try doc.getArray(d, "OFF")) |off| for (off.items) |o| {
            if (o.asRef()) |ref| try r.oc_off.put(r.arena(), ref.num, {});
        };
    }

    fn getFont(r: *Renderer, o: Object) document.Error!?*Font {
        const d = (try r.doc.resolve(o)).asDict() orelse return null;
        const key = @intFromPtr(d);
        if (r.fonts.get(key)) |f| return f;
        const f: ?*Font = r.loader.load(d) catch |err| blk: {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            const name = (r.doc.getName(d, "BaseFont") catch null) orelse "?";
            r.warn("font '{s}' could not be loaded ({s}); its text is not drawn", .{ name, @errorName(err) });
            break :blk null;
        };
        try r.fonts.put(r.arena(), key, f);
        return f;
    }
};

/// What a resource dictionary (with the forms, patterns and Type 3 fonts it
/// refers to) uses of transparency.
const Scan = struct {
    /// Blend modes other than Normal.
    blend: bool = false,
    /// Anything transparent: constant alpha below 1, blend modes, soft
    /// masks, transparency groups, images with soft masks.
    transparency: bool = false,
};

fn toSrgbConv(ctx: *const anyopaque, in: [4]f32) [4]f32 {
    const sp: *const Space = @ptrCast(@alignCast(ctx));
    const rgb = sp.toSrgb(&in);
    return .{ rgb[0], rgb[1], rgb[2], 0 };
}

/// Converts colours between two blending spaces.
const SpaceConv = struct {
    from: *const Space,
    to: *const Space,

    fn func(ctx: *const anyopaque, in: [4]f32) [4]f32 {
        const c: *const SpaceConv = @ptrCast(@alignCast(ctx));
        return c.to.fromSpace(c.from, &in);
    }

    fn convert(c: *const SpaceConv) canvas.Convert {
        return .{ .ctx = c, .func = func };
    }
};

fn srgbToSpace(ctx: *const anyopaque, in: [4]f32) [4]f32 {
    const sp: *const Space = @ptrCast(@alignCast(ctx));
    return sp.fromSrgbFast(.{ in[0], in[1], in[2] });
}

fn spaceLuminosity(ctx: *const anyopaque, comps: []const f32) f32 {
    const sp: *const Space = @ptrCast(@alignCast(ctx));
    return sp.luminosity(comps);
}

fn nativeImage(ctx: *const anyopaque, cs: *const ColorSpace, comps: []const f32) [4]f32 {
    const sp: *const Space = @ptrCast(@alignCast(ctx));
    return sp.fromColorFast(cs, comps, .relative);
}

/// The parsed /Group of a form XObject or page.
const GroupInfo = struct {
    isolated: bool = false,
    knockout: bool = false,
    cs: ?*const ColorSpace = null,
};

// Graphics state

const RcMask = struct {
    refs: u32,
    mask: Mask,
};

const RcSoftMask = struct {
    refs: u32,
    sm: canvas.SoftMask,
};

const Pattern = struct {
    kind: enum { tiling, shading },
    dict: *Dict,
    stream: ?*Stream = null,
    matrix: Matrix,
    shading: ?*shading.Shading = null,
    paint_type: i64 = 1,
};

const Paint = struct {
    cs: *const ColorSpace = &ColorSpace.gray,
    comps: [color.max_components]f32 = @splat(0),
    rgb: [3]u8 = .{ 0, 0, 0 },
    pattern: ?*Pattern = null,
    intent: color.Intent = .relative,
    /// The colour in the blending space `native_space` (a cache).
    native: [4]f32 = .{ 0, 0, 0, 0 },
    native_space: ?*const Space = null,

    fn update(p: *Paint, intent: color.Intent) void {
        p.native_space = null;
        p.intent = intent;
        if (p.cs.family == .pattern and p.cs.base == null) return;
        const rgb = p.cs.toRgbIntent(p.comps[0..@max(p.cs.n, 1)], intent);
        p.rgb = .{ toByte(rgb[0]), toByte(rgb[1]), toByte(rgb[2]) };
    }

    /// The colour in a blending space.
    fn inSpace(p: *const Paint, sp: *const Space) [4]f32 {
        if (p.native_space == sp) return p.native;
        const c = sp.fromColor(p.cs, p.comps[0..@max(p.cs.n, 1)], p.intent);
        const mp: *Paint = @constCast(p);
        mp.native = c;
        mp.native_space = sp;
        return c;
    }

    /// The paint as a solid source for a bitmap blending in `sp`.
    fn source(p: *const Paint, sp: *const Space) canvas.Source {
        if (sp.srgb) return .{ .solid = .{ p.rgb[0], p.rgb[1], p.rgb[2], 255 } };
        return .{ .color = .{ .c = p.inSpace(sp) } };
    }
};

const GState = struct {
    ctm: Matrix,
    clip_rect: IRect,
    clip_mask: ?*RcMask = null,
    fill: Paint = .{},
    stroke: Paint = .{},
    line_width: f64 = 1,
    cap: stroke_mod.Cap = .butt,
    join: stroke_mod.Join = .miter,
    miter_limit: f64 = 10,
    dash: []const f64 = &.{},
    dash_phase: f64 = 0,
    char_spacing: f64 = 0,
    word_spacing: f64 = 0,
    hscale: f64 = 1,
    leading: f64 = 0,
    font: ?*Font = null,
    font_size: f64 = 0,
    render_mode: u8 = 0,
    rise: f64 = 0,
    fill_alpha: f64 = 1,
    stroke_alpha: f64 = 1,
    blend: BlendMode = .normal,
    soft_mask: ?*RcSoftMask = null,
    intent: color.Intent = .relative,
    /// The alpha source flag: soft mask and constant alpha are shape.
    ais: bool = false,
    /// The text knockout flag.
    text_knockout: bool = true,

    /// Whether painting with this state can show through or blend.
    fn transparent(gs: *const GState) bool {
        return gs.fill_alpha < 1 or gs.stroke_alpha < 1 or gs.blend != .normal or gs.soft_mask != null;
    }
};

/// Pixels in a rectangle.
fn pixels(r: IRect) u64 {
    if (r.isEmpty()) return 0;
    return @as(u64, @intCast(r.width())) * @as(u64, @intCast(r.height()));
}

fn cellIndex(v: f64) i64 {
    return @intFromFloat(std.math.clamp(v, -1e6, 1e6));
}

fn toByte(v: anytype) u8 {
    const f: f64 = @floatCast(v);
    if (!(f > 0)) return 0;
    return @intFromFloat(@min(255, f * 255 + 0.5));
}

const Interp = struct {
    r: *Renderer,
    doc: *Document,
    /// Page-lifetime allocations (parsed operands, colour spaces, ...).
    arena: Allocator,
    target: *Bitmap,
    /// The blending space of `target`.
    space: *const Space = &srgb_space,
    /// The page is drawn on a transparent backdrop and composited over the
    /// background at the end (it has blend modes, or a page group).
    page_transparent: bool = false,
    /// The target on which a text object's knockout group began (/TK),
    /// and the nesting depth of the content that began it.
    text_ko: ?*Bitmap = null,
    text_ko_depth: usize = 0,
    /// Axial and radial shading colours in blending spaces, by shading
    /// and space.
    shade_luts: std.AutoHashMapUnmanaged([2]usize, []const [4]f32) = .empty,
    /// Blending spaces of CIE-based colour spaces (see `spaceFor`).
    page_spaces: std.AutoHashMapUnmanaged(usize, *Space) = .empty,
    /// Parsed /Group dictionaries, by address.
    groups: std.AutoHashMapUnmanaged(usize, ?GroupInfo) = .empty,
    gs: GState,
    stack: std.ArrayList(GState) = .empty,
    path: geom.Path,
    pending_clip: ?FillRule = null,
    resources: ?*Dict = null,
    /// Pattern space -> device for patterns of the current content stream.
    pattern_base: Matrix,
    page_rect: IRect,
    // Text
    tm: Matrix = .identity,
    tlm: Matrix = .identity,
    text_clip: geom.Path,
    text_clip_pending: bool = false,
    // Marked content: hidden flags for optional content.
    mc_hidden: std.ArrayList(bool) = .empty,
    hidden_count: usize = 0,
    depth: usize = 0,
    /// Inside a Type 3 glyph declared with d1: colour operators are ignored.
    in_d1: bool = false,
    /// Operators run and content bytes left on this page (Options.max_ops,
    /// max_content_bytes); once either runs out, drawing stops.
    ops_seen: usize = 0,
    bytes_left: usize = max_content_bytes,
    over_budget: bool = false,
    /// Drawing work left on this page (see `spend`).
    work_left: u64,
    /// Shadings loaded on this page, by object, resources and intent: each
    /// `sh` or pattern colour would load them again.
    shadings: std.AutoHashMapUnmanaged([3]usize, ?*shading.Shading) = .empty,
    /// Memory mesh shadings may still take (max_mesh_bytes).
    mesh_bytes_left: usize = max_mesh_bytes,
    /// Images drawn more than once (see `drawImage`): decoded ones, and
    /// those seen once.
    images: std.AutoHashMapUnmanaged(ImageKey, imagedec.Image) = .empty,
    images_seen: std.AutoHashMapUnmanaged(ImageKey, void) = .empty,
    image_bytes: usize = 0,
    /// Whether optional content membership dictionaries and visibility
    /// expressions are off, by address: shared parts are evaluated once.
    /// (Per page: those of a content stream live as long as its page.)
    oc_memo: std.AutoHashMapUnmanaged(usize, bool) = .empty,

    fn deinit(it: *Interp) void {
        it.endTextKnockout();
        it.resetState();
        it.stack.deinit(it.r.gpa);
        it.path.deinit();
        it.text_clip.deinit();
        it.mc_hidden.deinit(it.r.gpa);
        var imgs = it.images.valueIterator();
        while (imgs.next()) |img| img.deinit(it.r.gpa);
        it.images.deinit(it.r.gpa);
        it.images_seen.deinit(it.r.gpa);
    }

    /// Release the masks of the current state and the saved states.
    fn resetState(it: *Interp) void {
        while (it.stack.items.len > 0) it.restore();
        it.releaseState(&it.gs);
        it.gs.clip_mask = null;
        it.gs.soft_mask = null;
    }

    fn gpa(it: *Interp) Allocator {
        return it.r.gpa;
    }

    fn hidden(it: *const Interp) bool {
        return it.hidden_count > 0;
    }

    // Reference counting of masks

    fn retainState(gs: *GState) void {
        if (gs.clip_mask) |m| m.refs += 1;
        if (gs.soft_mask) |m| m.refs += 1;
    }

    fn releaseState(it: *Interp, gs: *GState) void {
        if (gs.clip_mask) |m| it.releaseMask(m);
        if (gs.soft_mask) |m| it.releaseSoftMask(m);
    }

    fn releaseMask(it: *Interp, m: *RcMask) void {
        m.refs -= 1;
        if (m.refs == 0) {
            m.mask.deinit(it.gpa());
            it.gpa().destroy(m);
        }
    }

    fn releaseSoftMask(it: *Interp, m: *RcSoftMask) void {
        m.refs -= 1;
        if (m.refs == 0) {
            m.sm.mask.deinit(it.gpa());
            it.gpa().destroy(m);
        }
    }

    fn save(it: *Interp) Allocator.Error!void {
        if (it.stack.items.len >= 256) return; // ignore runaway q nesting
        retainState(&it.gs);
        try it.stack.append(it.gpa(), it.gs);
    }

    fn restore(it: *Interp) void {
        const prev = it.stack.pop() orelse return;
        it.releaseState(&it.gs);
        it.gs = prev;
    }

    fn paintState(it: *const Interp, alpha: f64) canvas.PaintState {
        return .{
            .alpha = toByte(alpha),
            .blend = it.gs.blend,
            .clip = if (it.gs.clip_mask) |m| &m.mask else null,
            .soft_mask = if (it.gs.soft_mask) |m| &m.sm else null,
            .ais = it.gs.ais,
        };
    }

    /// The blending space of a colour space (null if it can't be one), with
    /// its conversion grid. Device and ICC spaces are kept for the
    /// renderer's lifetime, others (CIE-based) for the page.
    fn spaceFor(it: *Interp, cs: *const ColorSpace) Allocator.Error!?*const Space {
        const r = it.r;
        const sp = Space.init(cs) orelse return null;
        if (sp.srgb) return &srgb_space;
        const key: ?usize = switch (cs.family) {
            .icc => @intFromPtr(cs.icc.?),
            .gray => if (cs == &ColorSpace.gray) 1 else null,
            .cmyk => if (cs == &ColorSpace.cmyk) 2 else null,
            else => null,
        };
        const map = if (key != null) &r.spaces else &it.page_spaces;
        const where = if (key != null) r.arena() else it.arena;
        const k = key orelse @intFromPtr(cs);
        if (map.get(k)) |c| return c;
        if (map.count() >= max_spaces) {
            r.warn("too many transparency group colour spaces; some groups blend in their parent's space", .{});
            return null;
        }
        const out = try where.create(Space);
        out.* = sp;
        try out.ensureGrid(where);
        if (cs.icc) |ic| out.table = try ic.table(&r.cms, r.arena(), .relative);
        try map.put(where, k, out);
        return out;
    }

    // Transparency

    /// What `res` and everything it refers to uses of transparency.
    fn scanResources(it: *Interp, res: ?*Dict) document.Error!Scan {
        return it.scanDepth(res, 0);
    }

    fn scanDepth(it: *Interp, res_in: ?*Dict, depth: usize) document.Error!Scan {
        const res = res_in orelse return .{};
        if (depth > 12) return .{};
        const r = it.r;
        const doc = it.doc;
        const key = @intFromPtr(res);
        if (r.scans.get(key)) |sc| return sc;
        // Provisional entry: cycles end here.
        try r.scans.put(r.arena(), key, .{});
        var sc: Scan = .{};
        if (try doc.getDict(res, "ExtGState")) |egs| for (egs.entries.items) |e| {
            const g = (try doc.resolve(e.value)).asDict() orelse continue;
            if (try doc.getNumber(g, "CA")) |v| if (v < 1) {
                sc.transparency = true;
            };
            if (try doc.getNumber(g, "ca")) |v| if (v < 1) {
                sc.transparency = true;
            };
            if (try doc.getObj(g, "BM")) |bm| {
                const bn: ?[]const u8 = switch (bm) {
                    .name => |n| n,
                    .array => |a| if (a.items.len > 0) (try doc.resolve(a.items[0])).asName() else null,
                    else => null,
                };
                if (bn) |n| if ((BlendMode.fromName(n) orelse .normal) != .normal) {
                    sc.blend = true;
                    sc.transparency = true;
                };
            }
            if (try doc.getDict(g, "SMask")) |_| sc.transparency = true;
        };
        if (try doc.getDict(res, "XObject")) |xd| for (xd.entries.items) |e| {
            const xs = (try doc.resolve(e.value)).asStream() orelse continue;
            const st = (try doc.getName(xs.dict, "Subtype")) orelse continue;
            if (eq(st, "Image")) {
                if (xs.dict.get("SMask") != null or xs.dict.get("SMaskInData") != null) sc.transparency = true;
            } else if (eq(st, "Form")) {
                if (try doc.getDict(xs.dict, "Group")) |_| sc.transparency = true;
                const sub = try it.scanDepth(try doc.getDict(xs.dict, "Resources"), depth + 1);
                sc.blend = sc.blend or sub.blend;
                sc.transparency = sc.transparency or sub.transparency;
            }
        };
        // Type 3 glyphs draw in the content that shows them; tiling
        // patterns are groups of their own, so only their transparency
        // counts.
        if (try doc.getDict(res, "Font")) |fd| for (fd.entries.items) |e| {
            const f = (try doc.resolve(e.value)).asDict() orelse continue;
            const sub = try it.scanDepth(try doc.getDict(f, "Resources"), depth + 1);
            sc.blend = sc.blend or sub.blend;
            sc.transparency = sc.transparency or sub.transparency;
        };
        if (try doc.getDict(res, "Pattern")) |pd| for (pd.entries.items) |e| {
            const pv = try doc.resolve(e.value);
            const pdict = pv.asDict() orelse continue;
            const sub = try it.scanDepth(try doc.getDict(pdict, "Resources"), depth + 1);
            sc.transparency = sc.transparency or sub.transparency;
        };
        try r.scans.put(r.arena(), key, sc);
        return sc;
    }

    /// The parsed /Group of a form or page; null unless it is a
    /// transparency group.
    fn groupInfo(it: *Interp, grp: *Dict) anyerror!?GroupInfo {
        if (it.groups.get(@intFromPtr(grp))) |gi| return gi;
        const gi = try it.parseGroup(grp);
        try it.groups.put(it.arena, @intFromPtr(grp), gi);
        return gi;
    }

    fn parseGroup(it: *Interp, grp: *Dict) anyerror!?GroupInfo {
        const doc = it.doc;
        const sn = (try doc.getName(grp, "S")) orelse return null;
        if (!eq(sn, "Transparency")) return null;
        var gi: GroupInfo = .{
            .isolated = (try doc.getBool(grp, "I")) orelse false,
            .knockout = (try doc.getBool(grp, "K")) orelse false,
        };
        if (grp.get("CS")) |cso| {
            gi.cs = color.loadCtx(it.colorCtx(), cso, it.resources) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => null,
            };
        }
        return gi;
    }

    /// The page group's blending space when it isn't sRGB. As in
    /// Ghostscript, the page's /Group applies only when the page uses
    /// transparency.
    /// What the page (with its annotations) uses of transparency.
    fn pageScan(it: *Interp, page: *Dict, res: ?*Dict) document.Error!Scan {
        var sc = try it.scanResources(res);
        if (!it.r.opts.annotations) return sc;
        const annots = (try it.doc.getArray(page, "Annots")) orelse return sc;
        for (annots.items) |ao| {
            const a = (try it.doc.resolve(ao)).asDict() orelse continue;
            if (try it.doc.getNumber(a, "CA")) |v| if (v < 1) {
                sc.transparency = true;
            };
            const ap = (try it.doc.getDict(a, "AP")) orelse continue;
            const n = (try it.doc.resolve(ap.get("N") orelse continue)).asStream() orelse continue;
            if (try it.doc.getDict(n.dict, "Group")) |_| sc.transparency = true;
            const sub = try it.scanResources(try it.doc.getDict(n.dict, "Resources"));
            sc.transparency = sc.transparency or sub.transparency;
            sc.blend = sc.blend or sub.blend;
        }
        return sc;
    }

    /// The page group's blending space when it isn't sRGB (for a page
    /// that uses transparency).
    fn pageGroupSpace(it: *Interp, page: *Dict, res: ?*Dict) anyerror!?*const Space {
        const grp = (try it.doc.getDict(page, "Group")) orelse return null;
        const saved = it.resources;
        it.resources = res;
        defer it.resources = saved;
        const gi = (try it.groupInfo(grp)) orelse return null;
        const sp = (try it.spaceFor(gi.cs orelse return null)) orelse return null;
        return if (sp.srgb) null else sp;
    }

    /// Begin a non-isolated knockout group painted in place on the target:
    /// until `endKnockout`, objects composite with the target as it is now
    /// rather than with each other. False if the target already knocks
    /// out.
    fn beginKnockout(it: *Interp) Allocator.Error!bool {
        if (it.target.knockout != null) return false;
        const snap = try it.gpa().create(canvas.Snapshot);
        errdefer it.gpa().destroy(snap);
        snap.* = try canvas.Snapshot.init(it.gpa(), it.target);
        it.target.knockout = .{ .snapshot = snap };
        return true;
    }

    fn endKnockout(it: *Interp, target: *Bitmap) void {
        const kb = target.knockout orelse return;
        if (kb != .snapshot) return;
        kb.snapshot.deinit();
        it.gpa().destroy(kb.snapshot);
        target.knockout = null;
    }

    fn endTextKnockout(it: *Interp) void {
        if (it.text_ko) |t| it.endKnockout(t);
        it.text_ko = null;
    }

    /// A text object is a knockout group (/TK, 9.3.8): it matters only
    /// once glyphs are painted with transparency.
    fn textKnockout(it: *Interp) Allocator.Error!void {
        if (it.text_ko != null or !it.gs.text_knockout or !it.gs.transparent()) return;
        if (try it.beginKnockout()) {
            it.text_ko = it.target;
            it.text_ko_depth = it.depth;
        }
    }

    // Content streams

    fn runContent(it: *Interp, data: []const u8, resources: ?*Dict) Allocator.Error!void {
        if (!it.charge(data.len)) return;
        const saved_res = it.resources;
        it.resources = resources;
        defer it.resources = saved_res;
        // Nested content (patterns, glyphs, forms, soft masks) gets its own
        // current path: a tiling pattern runs while the outer path is filled.
        const saved_path = it.path;
        const saved_clip = it.pending_clip;
        it.path = .init(it.gpa());
        it.pending_clip = null;
        defer {
            it.path.deinit();
            it.path = saved_path;
            it.pending_clip = saved_clip;
        }
        const base_stack = it.stack.items.len;
        const base_mc = it.mc_hidden.items.len;
        const base_hidden = it.hidden_count;
        // A text object left open ends with its content stream.
        const outer_ko = it.text_ko;
        defer if (outer_ko == null and it.text_ko != null) it.endTextKnockout();
        var ops = content.Iterator.init(it.arena, data);
        defer ops.deinit();
        while (!it.over_budget) {
            if (it.ops_seen >= it.r.opts.max_ops or it.cancelled()) {
                it.stopDrawing();
                break;
            }
            const op = ops.next() catch break orelse break;
            it.ops_seen += 1;
            it.execute(op) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.PageTooComplex => {}, // stopDrawing warned
                else => it.r.warn("error in operator {s}: {s}", .{ op.name, @errorName(err) }),
            };
        }
        // Unbalanced q/Q and marked content inside this stream end with it.
        while (it.stack.items.len > base_stack) it.restore();
        it.mc_hidden.shrinkRetainingCapacity(@min(base_mc, it.mc_hidden.items.len));
        it.hidden_count = base_hidden;
    }

    /// Count `n` bytes of content against the page's budget: false once it
    /// is spent.
    fn charge(it: *Interp, n: usize) bool {
        if (it.over_budget) return false;
        if (n > it.bytes_left) {
            it.stopDrawing();
            return false;
        }
        it.bytes_left -= n;
        return true;
    }

    fn stopDrawing(it: *Interp) void {
        if (it.over_budget) return;
        it.over_budget = true;
        if (it.cancelled()) {
            it.r.warn("drawing the page was cancelled after {d} operators", .{it.ops_seen});
        } else it.r.warn("the page is too complex to draw in full: stopped after {d} operators", .{it.ops_seen});
    }

    /// Count `units` of drawing work (about one per pixel painted: see
    /// Options.max_work) against the page's budget: false, and drawing stops, once
    /// it is spent.
    fn spend(it: *Interp, units: u64) bool {
        if (it.over_budget) return false;
        if (units > it.work_left or it.cancelled()) {
            it.work_left = 0;
            it.stopDrawing();
            return false;
        }
        it.work_left -= units;
        return true;
    }

    fn cancelled(it: *const Interp) bool {
        const c = it.r.opts.cancel orelse return false;
        return c.load(.monotonic);
    }

    /// `spend`, failing with PageTooComplex (which ends the operator
    /// quietly) once the budget is spent.
    fn spendOrStop(it: *Interp, units: u64) error{PageTooComplex}!void {
        if (!it.spend(units)) return error.PageTooComplex;
    }

    fn execute(it: *Interp, op: content.Op) anyerror!void {
        const n = op.name;
        if (n.len == 0) return;
        switch (n[0]) {
            'q' => if (eq(n, "q")) return it.save(),
            'Q' => if (eq(n, "Q")) return it.restore(),
            'c' => {
                if (eq(n, "cm")) {
                    const v = op.nums(6) orelse return;
                    const m = Matrix.fromArray(v);
                    if (!m.isFinite()) return;
                    it.gs.ctm = m.mul(it.gs.ctm);
                    return;
                }
                if (eq(n, "c")) {
                    const v = op.nums(6) orelse return;
                    return it.path.curveTo(v[0], v[1], v[2], v[3], v[4], v[5]);
                }
                if (eq(n, "cs")) return it.setColorSpace(op, false);
            },
            'C' => if (eq(n, "CS")) return it.setColorSpace(op, true),
            'm' => if (eq(n, "m")) {
                const v = op.nums(2) orelse return;
                return it.path.moveTo(v[0], v[1]);
            },
            'l' => if (eq(n, "l")) {
                const v = op.nums(2) orelse return;
                return it.path.lineTo(v[0], v[1]);
            },
            'v' => if (eq(n, "v")) {
                const v = op.nums(4) orelse return;
                const cur = it.path.current() orelse geom.Point{ .x = v[0], .y = v[1] };
                return it.path.curveTo(cur.x, cur.y, v[0], v[1], v[2], v[3]);
            },
            'y' => if (eq(n, "y")) {
                const v = op.nums(4) orelse return;
                return it.path.curveTo(v[0], v[1], v[2], v[3], v[2], v[3]);
            },
            'h' => if (eq(n, "h")) return it.path.close(),
            'r' => {
                if (eq(n, "re")) {
                    const v = op.nums(4) orelse return;
                    return it.path.rect(v[0], v[1], v[2], v[3]);
                }
                if (eq(n, "rg")) return it.setDeviceColor(op, false, .rgb);
                if (eq(n, "ri")) return it.setIntent(op);
            },
            'R' => if (eq(n, "RG")) return it.setDeviceColor(op, true, .rgb),
            'g' => {
                if (eq(n, "g")) return it.setDeviceColor(op, false, .gray);
                if (eq(n, "gs")) return it.setExtGState(op);
            },
            'G' => if (eq(n, "G")) return it.setDeviceColor(op, true, .gray),
            'k' => if (eq(n, "k")) return it.setDeviceColor(op, false, .cmyk),
            'K' => if (eq(n, "K")) return it.setDeviceColor(op, true, .cmyk),
            's' => {
                if (eq(n, "s")) {
                    try it.path.close();
                    return it.paintPath(false, true, .nonzero);
                }
                if (eq(n, "sc") or eq(n, "scn")) return it.setColor(op, false);
                if (eq(n, "sh")) return it.shadingOp(op);
            },
            'S' => {
                if (eq(n, "S")) return it.paintPath(false, true, .nonzero);
                if (eq(n, "SC") or eq(n, "SCN")) return it.setColor(op, true);
            },
            'f' => {
                if (eq(n, "f")) return it.paintPath(true, false, .nonzero);
                if (eq(n, "f*")) return it.paintPath(true, false, .evenodd);
            },
            'F' => if (eq(n, "F")) return it.paintPath(true, false, .nonzero),
            'B' => {
                if (eq(n, "B")) return it.paintPath(true, true, .nonzero);
                if (eq(n, "B*")) return it.paintPath(true, true, .evenodd);
                if (eq(n, "BT")) {
                    it.tm = .identity;
                    it.tlm = .identity;
                    return;
                }
                if (eq(n, "BI")) return it.inlineImage(op);
                if (eq(n, "BMC")) return it.beginMarked(null);
                if (eq(n, "BDC")) return it.beginMarked(op);
                if (eq(n, "BX")) return;
            },
            'b' => {
                if (eq(n, "b")) {
                    try it.path.close();
                    return it.paintPath(true, true, .nonzero);
                }
                if (eq(n, "b*")) {
                    try it.path.close();
                    return it.paintPath(true, true, .evenodd);
                }
            },
            'n' => if (eq(n, "n")) return it.paintPath(false, false, .nonzero),
            'W' => {
                if (eq(n, "W")) it.pending_clip = .nonzero;
                if (eq(n, "W*")) it.pending_clip = .evenodd;
                return;
            },
            'w' => if (eq(n, "w")) {
                if (op.operands.len > 0) {
                    const v = op.num(op.operands.len - 1);
                    if (v >= 0 and std.math.isFinite(v)) it.gs.line_width = v;
                }
                return;
            },
            'J' => if (eq(n, "J")) {
                it.gs.cap = switch (@as(i64, @intFromFloat(std.math.clamp(op.num(0), 0, 2)))) {
                    1 => .round,
                    2 => .square,
                    else => .butt,
                };
                return;
            },
            'j' => if (eq(n, "j")) {
                it.gs.join = switch (@as(i64, @intFromFloat(std.math.clamp(op.num(0), 0, 2)))) {
                    1 => .round,
                    2 => .bevel,
                    else => .miter,
                };
                return;
            },
            'M' => {
                if (eq(n, "M")) {
                    const v = op.num(0);
                    if (v >= 1 and std.math.isFinite(v)) it.gs.miter_limit = v;
                    return;
                }
                if (eq(n, "MP")) return;
            },
            'd' => {
                if (eq(n, "d")) return it.setDash(op);
                if (eq(n, "d0") or eq(n, "d1")) {
                    if (eq(n, "d1")) it.in_d1 = true;
                    return;
                }
            },
            'i' => if (eq(n, "i")) return,
            'D' => {
                if (eq(n, "Do")) return it.doXObject(op);
                if (eq(n, "DP")) return;
            },
            'E' => {
                if (eq(n, "ET")) return it.endText();
                if (eq(n, "EMC")) return it.endMarked();
                if (eq(n, "EX")) return;
            },
            'T' => return it.textOp(op),
            '\'' => {
                it.nextLine();
                if (op.operands.len > 0) try it.showText(op.operands[op.operands.len - 1]);
                return;
            },
            '"' => {
                if (op.operands.len >= 3) {
                    it.gs.word_spacing = op.num(0);
                    it.gs.char_spacing = op.num(1);
                    it.nextLine();
                    try it.showText(op.operands[2]);
                }
                return;
            },
            else => {},
        }
    }

    fn eq(a: []const u8, b: []const u8) bool {
        return std.mem.eql(u8, a, b);
    }

    // Colour

    fn colorCtx(it: *Interp) color.Ctx {
        return .{ .doc = it.doc, .arena = it.arena, .cms = &it.r.cms, .keep = it.r.arena(), .funcs = &it.r.funcs };
    }

    /// A shading, loaded once per page (for the current resources and
    /// rendering intent); null when it cannot be drawn (warned once).
    fn loadShading(it: *Interp, so: Object) anyerror!?*shading.Shading {
        const v = try it.doc.resolve(so);
        const addr: usize = switch (v) {
            .dict => |d| @intFromPtr(d),
            .stream => |st| @intFromPtr(st),
            else => return null,
        };
        const key: [3]usize = .{ addr, @intFromPtr(it.resources), @backingInt(it.gs.intent) };
        if (it.shadings.get(key)) |sh| return sh;
        const sh: ?*shading.Shading = shading.load(it.colorCtx(), v, it.resources, it.gs.intent, &it.mesh_bytes_left) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => null,
        };
        try it.shadings.put(it.arena, key, sh);
        it.r.stats.shadings_loaded += 1;
        const s = sh orelse return null;
        // Axial and radial shadings evaluate their function for a table.
        if (s.func) |f| if (s.kind == .axial or s.kind == .radial) try it.spendOrStop(shading.Shading.lut_entries * f.cost);
        return s;
    }

    fn setIntent(it: *Interp, op: content.Op) void {
        if (op.operands.len == 0) return;
        const name = op.operands[op.operands.len - 1].asName() orelse return;
        it.applyIntent(color.Intent.fromName(name));
    }

    fn applyIntent(it: *Interp, intent: color.Intent) void {
        if (intent == it.gs.intent) return;
        it.gs.intent = intent;
        it.gs.fill.update(intent);
        it.gs.stroke.update(intent);
    }

    fn setColorSpace(it: *Interp, op: content.Op, is_stroke: bool) anyerror!void {
        if (it.in_d1) return;
        if (op.operands.len == 0) return;
        const cs = color.loadCtx(it.colorCtx(), op.operands[op.operands.len - 1], it.resources) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => {
                it.r.warn("unsupported colour space", .{});
                return;
            },
        };
        const p = if (is_stroke) &it.gs.stroke else &it.gs.fill;
        p.cs = cs;
        p.pattern = null;
        cs.initialColor(&p.comps);
        p.update(it.gs.intent);
    }

    fn setDeviceColor(it: *Interp, op: content.Op, is_stroke: bool, family: color.Family) anyerror!void {
        if (it.in_d1) return;
        const cs = try color.device(it.colorCtx(), family, it.resources);
        const p = if (is_stroke) &it.gs.stroke else &it.gs.fill;
        p.cs = cs;
        p.pattern = null;
        const n = cs.n;
        const base = if (op.operands.len >= n) op.operands.len - n else 0;
        for (0..n) |k| p.comps[k] = @floatCast(op.num(base + k));
        p.update(it.gs.intent);
    }

    fn setColor(it: *Interp, op: content.Op, is_stroke: bool) anyerror!void {
        if (it.in_d1) return;
        const p = if (is_stroke) &it.gs.stroke else &it.gs.fill;
        var nums_count: usize = 0;
        for (op.operands) |o| {
            if (o.asNumber() == null) break;
            nums_count += 1;
        }
        const n = @min(nums_count, color.max_components);
        for (0..n) |k| p.comps[k] = @floatCast(op.num(k));
        if (p.cs.family == .pattern) {
            p.pattern = null;
            if (op.operands.len > 0) {
                if (op.operands[op.operands.len - 1].asName()) |name| {
                    p.pattern = try it.loadPattern(name);
                }
            }
        }
        p.update(it.gs.intent);
    }

    fn loadPattern(it: *Interp, name: []const u8) anyerror!?*Pattern {
        const res = it.resources orelse return null;
        const pd = (try it.doc.getDict(res, "Pattern")) orelse return null;
        const po = pd.get(name) orelse return null;
        const v = try it.doc.resolve(po);
        const d = v.asDict() orelse return null;
        const pt = (try it.doc.getInt(d, "PatternType")) orelse return null;
        var m: [6]f64 = .{ 1, 0, 0, 1, 0, 0 };
        if (try it.doc.getArray(d, "Matrix")) |arr| {
            if (arr.items.len >= 6) for (0..6) |i| {
                m[i] = (try it.doc.resolve(arr.items[i])).asNumber() orelse m[i];
            };
        }
        const p = try it.arena.create(Pattern);
        p.* = .{ .kind = if (pt == 2) .shading else .tiling, .dict = d, .stream = v.asStream(), .matrix = Matrix.fromArray(m) };
        if (pt == 2) {
            const so = d.get("Shading") orelse return null;
            p.shading = (try it.loadShading(so)) orelse {
                it.r.warn("unsupported shading pattern", .{});
                return null;
            };
        } else {
            p.paint_type = (try it.doc.getInt(d, "PaintType")) orelse 1;
            if (p.stream == null) return null;
        }
        return p;
    }

    fn setDash(it: *Interp, op: content.Op) anyerror!void {
        if (op.operands.len < 2) return;
        const arr = op.operands[0].asArray() orelse return;
        const dash = try it.arena.alloc(f64, arr.items.len);
        for (arr.items, 0..) |o, i| dash[i] = o.asNumber() orelse 0;
        it.gs.dash = dash;
        it.gs.dash_phase = op.operands[1].asNumber() orelse 0;
    }

    // ExtGState

    fn setExtGState(it: *Interp, op: content.Op) anyerror!void {
        if (op.operands.len == 0) return;
        const name = op.operands[op.operands.len - 1].asName() orelse return;
        const res = it.resources orelse return;
        const gsd = (try it.doc.getDict(res, "ExtGState")) orelse return;
        const d = (try it.doc.resolve(gsd.get(name) orelse return)).asDict() orelse return;
        const doc = it.doc;
        if (try doc.getNumber(d, "LW")) |v| if (v >= 0) {
            it.gs.line_width = v;
        };
        if (try doc.getInt(d, "LC")) |v| it.gs.cap = switch (v) {
            1 => .round,
            2 => .square,
            else => .butt,
        };
        if (try doc.getInt(d, "LJ")) |v| it.gs.join = switch (v) {
            1 => .round,
            2 => .bevel,
            else => .miter,
        };
        if (try doc.getNumber(d, "ML")) |v| if (v >= 1) {
            it.gs.miter_limit = v;
        };
        if (try doc.getArray(d, "D")) |da| {
            if (da.items.len >= 2) {
                if ((try doc.resolve(da.items[0])).asArray()) |arr| {
                    const dash = try it.arena.alloc(f64, arr.items.len);
                    for (arr.items, 0..) |o, i| dash[i] = (try doc.resolve(o)).asNumber() orelse 0;
                    it.gs.dash = dash;
                    it.gs.dash_phase = (try doc.resolve(da.items[1])).asNumber() orelse 0;
                }
            }
        }
        if (try doc.getName(d, "RI")) |v| it.applyIntent(color.Intent.fromName(v));
        if (try doc.getBool(d, "AIS")) |v| it.gs.ais = v;
        if (try doc.getBool(d, "TK")) |v| it.gs.text_knockout = v;
        if (try doc.getNumber(d, "CA")) |v| it.gs.stroke_alpha = std.math.clamp(v, 0, 1);
        if (try doc.getNumber(d, "ca")) |v| it.gs.fill_alpha = std.math.clamp(v, 0, 1);
        if (try doc.getObj(d, "BM")) |bm| {
            const bn: ?[]const u8 = switch (bm) {
                .name => |s| s,
                .array => |a| if (a.items.len > 0) (try doc.resolve(a.items[0])).asName() else null,
                else => null,
            };
            if (bn) |s| it.gs.blend = BlendMode.fromName(s) orelse .normal;
        }
        if (try doc.getObj(d, "Font")) |fo| {
            if (fo.asArray()) |fa| if (fa.items.len >= 2) {
                it.gs.font = try it.r.getFont(fa.items[0]);
                it.gs.font_size = (try doc.resolve(fa.items[1])).asNumber() orelse it.gs.font_size;
            };
        }
        if (d.get("SMask")) |smo| {
            const sm = try doc.resolve(smo);
            if (sm.asName()) |s| {
                if (std.mem.eql(u8, s, "None")) {
                    if (it.gs.soft_mask) |m| it.releaseSoftMask(m);
                    it.gs.soft_mask = null;
                }
            } else if (sm.asDict()) |smd| {
                try it.setSoftMask(smd);
            }
        }
    }

    fn setSoftMask(it: *Interp, smd: *Dict) anyerror!void {
        const doc = it.doc;
        if (it.depth >= max_depth) return;
        const g = (try doc.getStream(smd, "G")) orelse return;
        const s_name = (try doc.getName(smd, "S")) orelse "Luminosity";
        const use_alpha = eq(s_name, "Alpha");
        // The mask group blends in its /CS (the current space without one).
        var gi: GroupInfo = .{};
        if (try doc.getDict(g.dict, "Group")) |grp| gi = (try it.groupInfo(grp)) orelse .{};
        var sp = it.space;
        if (gi.cs) |cs| if (try it.spaceFor(cs)) |gsp| {
            sp = gsp;
        };
        // Luminosity masks: the group is composited over an opaque backdrop
        // of colour /BC (black by default) and its luminosity taken.
        var bc = sp.black();
        if (!use_alpha) if (try doc.getArray(smd, "BC")) |arr| if (arr.items.len >= sp.n) {
            for (0..sp.n) |i| bc[i] = @floatCast(std.math.clamp((try doc.resolve(arr.items[i])).asNumber() orelse 0, 0, 1));
        };
        // Render the group in the current coordinate system, over the
        // current clip bounds and the group's BBox (outside it the mask is
        // `outside` below).
        var bounds = it.gs.clip_rect;
        if (try doc.getRect(g.dict, "BBox")) |b| {
            const r = geom.Rect{ .x0 = b[0], .y0 = b[1], .x1 = b[2], .y1 = b[3] };
            bounds = bounds.intersect(IRect.fromRect(r.transform((try it.formMatrix(g.dict)).mul(it.gs.ctm))));
        }
        const bytes = Bitmap.bytesFor(bounds, sp.n, 0);
        if (it.r.group_bytes + bytes > max_group_bytes) {
            it.r.warn("a soft mask needs too much memory; ignored", .{});
            return;
        }
        try it.spendOrStop(pixels(bounds));
        var bm = try Bitmap.initSpace(it.gpa(), bounds, sp.n, sp.subtractive);
        it.r.group_bytes += bytes;
        defer {
            bm.deinit(it.gpa());
            it.r.group_bytes -= bytes;
        }
        const backdrop: canvas.Color = .{ .c = bc, .a = 1 };
        // A non-isolated luminosity group blends with its backdrop.
        const opaque_start = !use_alpha and !gi.isolated;
        if (opaque_start) bm.fillColor(backdrop);
        if (gi.knockout) bm.knockout = if (opaque_start) .{ .solid = backdrop } else .transparent;
        {
            const saved_space = it.space;
            it.space = sp;
            defer it.space = saved_space;
            try it.renderGroupInto(&bm, g, it.gs.ctm, true);
        }
        var mask = try canvas.maskFromGroup(it.gpa(), &bm, bc, if (use_alpha) null else .{ .ctx = sp, .func = spaceLuminosity });
        errdefer mask.deinit(it.gpa());
        // Outside the group: the backdrop's luminosity, or no alpha.
        var outside: u8 = if (use_alpha) 0 else toByte(sp.luminosity(&bc));
        // Transfer function.
        if (try doc.getObj(smd, "TR")) |tro| {
            if (!tro.isName("Identity")) {
                if (function.loadCached(doc, it.arena, smd.get("TR").?, &it.r.funcs)) |f| {
                    var lut: [256]u8 = undefined;
                    for (0..256) |i| {
                        var out: [color.max_components]f64 = @splat(0);
                        f.eval(&.{@as(f64, @floatFromInt(i)) / 255}, out[0..@max(1, f.n_out)]);
                        lut[i] = toByte(std.math.clamp(out[0], 0, 1));
                    }
                    for (mask.data) |*v| v.* = lut[v.*];
                    outside = lut[outside];
                } else |_| {}
            }
        }
        const rc = try it.gpa().create(RcSoftMask);
        rc.* = .{ .refs = 1, .sm = .{ .mask = mask, .outside = outside } };
        if (it.gs.soft_mask) |m| it.releaseSoftMask(m);
        it.gs.soft_mask = rc;
    }

    // Paths

    fn paintPath(it: *Interp, fill: bool, do_stroke: bool, rule: FillRule) anyerror!void {
        defer {
            it.path.clear();
            it.pending_clip = null;
        }
        if (!it.hidden() and !it.path.isEmpty()) {
            // Filled and stroked with transparency: a knockout group, so
            // the stroke doesn't show the fill through (11.7.4.4).
            const ko = fill and do_stroke and it.gs.transparent() and try it.beginKnockout();
            const target = it.target;
            defer if (ko) it.endKnockout(target);
            if (fill) try it.fillPath(&it.path, it.gs.ctm, rule, &it.gs.fill, it.gs.fill_alpha);
            if (do_stroke) try it.strokePath(&it.path);
        }
        if (it.pending_clip) |clip_rule| try it.clipPath(&it.path, it.gs.ctm, clip_rule);
    }

    /// Fill `path` (in the space of `m`) with a paint.
    fn fillPath(it: *Interp, path: *const geom.Path, m: Matrix, rule: FillRule, paint: *const Paint, alpha: f64) anyerror!void {
        if (it.gs.clip_rect.isEmpty()) return;
        if (paint.cs.family == .separation and paint.cs.none) return;
        const r = it.r;
        // Prepare the paint first: tiling patterns render their cell with
        // the rasterizer.
        var src: canvas.Source = paint.source(it.space);
        var shader_storage: ShaderStorage = undefined;
        var tile_bm: ?Bitmap = null;
        defer if (tile_bm) |*b| b.deinit(it.gpa());
        var mesh: ?*const shading.Shading = null;
        var mesh_m: Matrix = .identity;
        var cost: u64 = 1;
        if (paint.pattern) |pat| {
            switch (pat.kind) {
                .shading => {
                    const sh = pat.shading orelse return;
                    const pm = pat.matrix.mul(it.pattern_base);
                    const inv = pm.invert() orelse return;
                    if (sh.kind == .mesh) {
                        mesh = sh;
                        mesh_m = pm;
                    } else {
                        shader_storage = .{ .shade = try it.shadingShader(sh, inv, true) };
                        src = .{ .shader = shader_storage.shade.shader() };
                        cost = pixelCost(sh);
                    }
                },
                .tiling => {
                    const t = try it.renderTile(pat, paint) orelse return;
                    tile_bm = t.bitmap;
                    shader_storage = .{ .tile = t.shader };
                    shader_storage.tile.tile = &tile_bm.?;
                    src = .{ .shader = shader_storage.tile.shader() };
                },
            }
        } else if (paint.cs.family == .pattern) {
            return; // pattern colour space without a pattern
        }
        r.raster.reset(it.gs.clip_rect.intersect(it.target.rect));
        try r.raster.addPath(path, m, tolerance);
        // The edges' cells (the outline's length in pixels, clipped).
        try it.spendOrStop(r.raster.cells.items.len);
        // Mesh patterns: triangles limited to the fill coverage.
        if (mesh) |sh| return it.paintMeshInCoverage(sh, mesh_m, rule, alpha);
        var sink: PaintSink = .{ .it = it, .src = src, .st = it.paintState(alpha), .cost = cost };
        try r.raster.sweep(rule, &sink);
    }

    fn strokePath(it: *Interp, path: *const geom.Path) anyerror!void {
        const gs = &it.gs;
        if (gs.clip_rect.isEmpty()) return;
        if (gs.stroke.cs.family == .separation and gs.stroke.cs.none) return;
        const ctm = gs.ctm;
        const scale = ctm.meanScale();
        if (!(scale > 0)) return;
        var width = gs.line_width;
        if (width * scale < min_line_width) width = min_line_width / scale;
        var out = geom.Path.init(it.gpa());
        defer out.deinit();
        try stroke_mod.stroke(it.gpa(), path, .{
            .width = width,
            .cap = gs.cap,
            .join = gs.join,
            .miter_limit = gs.miter_limit,
            .dash = gs.dash,
            .dash_phase = gs.dash_phase,
        }, tolerance / scale, &out);
        try it.fillPath(&out, ctm, .nonzero, &gs.stroke, gs.stroke_alpha);
    }

    fn clipPath(it: *Interp, path: *const geom.Path, m: Matrix, rule: FillRule) Allocator.Error!void {
        // Axis-aligned rectangles in device space become integer clip boxes.
        var dev = geom.Path.init(it.gpa());
        defer dev.deinit();
        try dev.appendPath(path, m);
        if (dev.asRect()) |rc| {
            it.gs.clip_rect = it.gs.clip_rect.intersect(IRect.fromRectRounded(rc));
            return;
        }
        if (dev.isEmpty()) {
            it.gs.clip_rect = .empty;
            return;
        }
        const area = it.gs.clip_rect.intersect(IRect.fromRect(dev.bounds()));
        if (area.isEmpty()) {
            it.gs.clip_rect = .empty;
            return;
        }
        if (!it.spend(pixels(area))) {
            it.gs.clip_rect = .empty;
            return;
        }
        const r = it.r;
        r.raster.reset(area);
        try r.raster.addPath(&dev, .identity, tolerance);
        const rc = try it.gpa().create(RcMask);
        errdefer it.gpa().destroy(rc);
        rc.* = .{ .refs = 1, .mask = try Mask.init(it.gpa(), area) };
        var sink: raster.MaskSink = .{ .mask = &rc.mask, .base = if (it.gs.clip_mask) |old| &old.mask else null };
        try r.raster.sweep(rule, &sink);
        if (it.gs.clip_mask) |old| it.releaseMask(old);
        it.gs.clip_mask = rc;
        it.gs.clip_rect = area;
    }

    // Text

    fn textOp(it: *Interp, op: content.Op) anyerror!void {
        const n = op.name;
        if (eq(n, "Tf")) {
            if (op.operands.len < 2) return;
            it.gs.font_size = op.num(1);
            const name = op.operands[0].asName() orelse return;
            const res = it.resources orelse return;
            const fd = (try it.doc.getDict(res, "Font")) orelse return;
            const fo = fd.get(name) orelse {
                it.gs.font = null;
                return;
            };
            it.gs.font = try it.r.getFont(fo);
        } else if (eq(n, "Tj")) {
            if (op.operands.len > 0) try it.showText(op.operands[op.operands.len - 1]);
        } else if (eq(n, "TJ")) {
            if (op.operands.len > 0) try it.showText(op.operands[op.operands.len - 1]);
        } else if (eq(n, "Td")) {
            const v = op.nums(2) orelse return;
            it.tlm = Matrix.translate(v[0], v[1]).mul(it.tlm);
            it.tm = it.tlm;
        } else if (eq(n, "TD")) {
            const v = op.nums(2) orelse return;
            it.gs.leading = -v[1];
            it.tlm = Matrix.translate(v[0], v[1]).mul(it.tlm);
            it.tm = it.tlm;
        } else if (eq(n, "Tm")) {
            const v = op.nums(6) orelse return;
            const m = Matrix.fromArray(v);
            if (!m.isFinite()) return;
            it.tlm = m;
            it.tm = m;
        } else if (eq(n, "T*")) {
            it.nextLine();
        } else if (eq(n, "Tc")) {
            it.gs.char_spacing = op.num(0);
        } else if (eq(n, "Tw")) {
            it.gs.word_spacing = op.num(0);
        } else if (eq(n, "Tz")) {
            it.gs.hscale = op.num(0) / 100;
        } else if (eq(n, "TL")) {
            it.gs.leading = op.num(0);
        } else if (eq(n, "Tr")) {
            it.gs.render_mode = @intFromFloat(std.math.clamp(op.num(0), 0, 7));
        } else if (eq(n, "Ts")) {
            it.gs.rise = op.num(0);
        }
    }

    fn nextLine(it: *Interp) void {
        it.tlm = Matrix.translate(0, -it.gs.leading).mul(it.tlm);
        it.tm = it.tlm;
    }

    fn endText(it: *Interp) anyerror!void {
        if (it.text_ko != null and it.text_ko_depth == it.depth) it.endTextKnockout();
        if (it.text_clip_pending) {
            it.text_clip_pending = false;
            // Clip to the union of the glyphs of the clipping text modes
            // (an empty union clips everything away).
            if (it.text_clip.isEmpty()) {
                it.gs.clip_rect = .empty;
            } else {
                try it.clipPath(&it.text_clip, .identity, .nonzero);
            }
            it.text_clip.clear();
        }
    }

    fn showText(it: *Interp, o: Object) anyerror!void {
        const f = it.gs.font orelse return;
        switch (o) {
            .string => |s| try it.showString(f, s.bytes),
            .array => |arr| for (arr.items) |item| switch (item) {
                .string => |s| try it.showString(f, s.bytes),
                .integer, .real => {
                    const adj = item.asNumber() orelse 0;
                    const fs = it.gs.font_size;
                    if (f.vertical) {
                        it.tm = Matrix.translate(0, -adj / 1000 * fs).mul(it.tm);
                    } else {
                        it.tm = Matrix.translate(-adj / 1000 * fs * it.gs.hscale, 0).mul(it.tm);
                    }
                },
                else => {},
            },
            else => {},
        }
    }

    fn showString(it: *Interp, f: *Font, bytes: []const u8) anyerror!void {
        const gs = &it.gs;
        const fs = gs.font_size;
        const th = gs.hscale;
        const mode = gs.render_mode;
        if (mode >= 4) it.text_clip_pending = true;
        if (!it.hidden() and mode != 3 and mode != 7) try it.textKnockout();
        var pos: usize = 0;
        var count: usize = 0;
        while (f.nextCode(bytes, &pos)) |code| {
            count += 1;
            if (count > 1 << 20) break;
            const w = f.advance(code);
            const word = if (f.isWordSpace(code)) gs.word_spacing else 0;
            if (f.vertical) {
                const vm = f.verticalMetrics(code);
                // Glyph origin is displaced by the position vector (vx, vy).
                const trm = (Matrix{ .a = fs * th, .d = fs, .e = -vm[1] * fs * th, .f = -vm[2] * fs + gs.rise }).mul(it.tm);
                if (!it.hidden() and mode != 3) try it.drawGlyph(f, code, trm);
                const ty = vm[0] * fs + gs.char_spacing + word;
                it.tm = Matrix.translate(0, ty).mul(it.tm);
            } else {
                const trm = (Matrix{ .a = fs * th, .d = fs, .f = gs.rise }).mul(it.tm);
                if (!it.hidden() and (mode != 3 or f.kind == .type3)) try it.drawGlyph(f, code, trm);
                const tx = (w * fs + gs.char_spacing + word) * th;
                it.tm = Matrix.translate(tx, 0).mul(it.tm);
            }
        }
    }

    /// Draw one glyph; `trm` maps em space to user space.
    fn drawGlyph(it: *Interp, f: *Font, code: font_mod.Code, trm: Matrix) anyerror!void {
        if (f.kind == .type3) return it.drawType3Glyph(f, code, trm);
        const g = try f.glyph(code);
        const path = g.path orelse return;
        // Outlines are used again for every glyph drawn: their points cost
        // each time, wherever the glyph lands.
        try it.spendOrStop(path.points.items.len * glyph_point_work);
        const gm = (Matrix{ .a = g.hscale }).mul(trm);
        const mode = it.gs.render_mode;
        const do_fill = mode == 0 or mode == 2 or mode == 4 or mode == 6;
        const do_stroke = mode == 1 or mode == 2 or mode == 5 or mode == 6;
        const do_clip = mode >= 4;
        const dev = gm.mul(it.gs.ctm);
        const ko = do_fill and do_stroke and it.gs.transparent() and try it.beginKnockout();
        const target = it.target;
        defer if (ko) it.endKnockout(target);
        if (do_fill) {
            // Skip glyphs entirely outside the clip box.
            const bb = path.bounds().transform(dev);
            if (!IRect.fromRect(bb).intersect(it.gs.clip_rect).isEmpty()) {
                try it.fillPath(path, dev, .nonzero, &it.gs.fill, it.gs.fill_alpha);
            }
        }
        if (do_stroke) {
            var user = geom.Path.init(it.gpa());
            defer user.deinit();
            try user.appendPath(path, gm);
            try it.strokePath(&user);
        }
        if (do_clip) try it.text_clip.appendPath(path, dev);
    }

    fn drawType3Glyph(it: *Interp, f: *Font, code: font_mod.Code, trm: Matrix) anyerror!void {
        if (it.depth >= max_depth) return;
        const procs = f.char_procs orelse return;
        const name = f.names[@as(u8, @truncate(code.code))] orelse return;
        const s = (try it.doc.getStream(procs, name)) orelse return;
        const data = it.r.streamContent(s) catch return;
        try it.save();
        defer it.restore();
        // Font matrix maps glyph space to text space (em units here).
        it.gs.ctm = f.font_matrix.mul(trm).mul(it.gs.ctm);
        const saved_tm = it.tm;
        const saved_tlm = it.tlm;
        const saved_d1 = it.in_d1;
        const saved_base = it.pattern_base;
        const saved_mode = it.gs.render_mode;
        it.gs.render_mode = 0;
        defer {
            it.tm = saved_tm;
            it.tlm = saved_tlm;
            it.in_d1 = saved_d1;
            it.pattern_base = saved_base;
            it.gs.render_mode = saved_mode;
        }
        it.in_d1 = false;
        it.pattern_base = it.gs.ctm;
        it.depth += 1;
        defer it.depth -= 1;
        try it.runContent(data, f.resources orelse it.resources);
    }

    // Marked content and optional content

    fn beginMarked(it: *Interp, op: ?content.Op) anyerror!void {
        var hide = false;
        if (op) |o| {
            if (o.operands.len >= 2 and o.operands[0].isName("OC")) {
                const prop = o.operands[1];
                var target: ?Object = null;
                if (prop.asName()) |pn| {
                    if (it.resources) |res| {
                        if (try it.doc.getDict(res, "Properties")) |props| target = props.get(pn);
                    }
                } else target = prop;
                if (target) |t| hide = try it.ocHidden(t, 0);
            }
        }
        try it.mc_hidden.append(it.gpa(), hide);
        if (hide) it.hidden_count += 1;
    }

    fn endMarked(it: *Interp) void {
        const h = it.mc_hidden.pop() orelse return;
        if (h and it.hidden_count > 0) it.hidden_count -= 1;
    }

    /// Whether an optional content group or membership dictionary is off.
    fn ocHidden(it: *Interp, o: Object, depth: usize) document.Error!bool {
        if (depth > 8) return false;
        const ref = o.asRef();
        const d = (try it.doc.resolve(o)).asDict() orelse return false;
        if (d.isType("OCMD")) {
            if (it.oc_memo.get(@intFromPtr(d))) |h| return h;
            const h = try it.ocmdHidden(d, depth);
            try it.oc_memo.put(it.arena, @intFromPtr(d), h);
            return h;
        }
        if (ref) |rf| return it.r.oc_off.contains(rf.num);
        return false;
    }

    fn ocmdHidden(it: *Interp, d: *Dict, depth: usize) document.Error!bool {
        if (try it.doc.getArray(d, "VE")) |ve| return !(try it.visExpr(.{ .array = ve }, depth + 1));
        const ocgs = (try it.doc.getObj(d, "OCGs")) orelse return false;
        const policy = (try it.doc.getName(d, "P")) orelse "AnyOn";
        var any_on = false;
        var all_on = true;
        var any_off = false;
        var all_off = true;
        const list: []const Object = switch (ocgs) {
            .array => |a| a.items,
            else => &.{d.get("OCGs").?},
        };
        for (list) |g| {
            const off = try it.ocHidden(g, depth + 1);
            if (off) {
                any_off = true;
                all_on = false;
            } else {
                any_on = true;
                all_off = false;
            }
        }
        const visible = if (eq(policy, "AllOn")) all_on else if (eq(policy, "AnyOff")) any_off else if (eq(policy, "AllOff")) all_off else any_on;
        return !visible;
    }

    fn visExpr(it: *Interp, o: Object, depth: usize) document.Error!bool {
        if (depth > 16) return true;
        const v = try it.doc.resolve(o);
        const arr = v.asArray() orelse return !(try it.ocHidden(o, depth + 1));
        // Shared sub-expressions (arrays listed many times, at many levels)
        // are evaluated once: the memo has "hidden", hence the negations.
        if (it.oc_memo.get(@intFromPtr(arr))) |h| return !h;
        const vis = try it.visArray(arr, depth);
        try it.oc_memo.put(it.arena, @intFromPtr(arr), !vis);
        return vis;
    }

    fn visArray(it: *Interp, arr: *object.Array, depth: usize) document.Error!bool {
        if (arr.items.len == 0) return true;
        const op = (try it.doc.resolve(arr.items[0])).asName() orelse return true;
        if (eq(op, "Not")) return if (arr.items.len > 1) !(try it.visExpr(arr.items[1], depth + 1)) else true;
        const is_and = eq(op, "And");
        for (arr.items[1..]) |e| {
            const r = try it.visExpr(e, depth + 1);
            if (is_and and !r) return false;
            if (!is_and and r) return true;
        }
        return is_and;
    }

    // XObjects

    fn doXObject(it: *Interp, op: content.Op) anyerror!void {
        if (op.operands.len == 0) return;
        const name = op.operands[op.operands.len - 1].asName() orelse return;
        const res = it.resources orelse return;
        const xd = (try it.doc.getDict(res, "XObject")) orelse return;
        const xo = xd.get(name) orelse return;
        const s = (try it.doc.resolve(xo)).asStream() orelse return;
        if (s.dict.get("OC")) |oc| if (try it.ocHidden(oc, 0)) return;
        const subtype = (try it.doc.getName(s.dict, "Subtype")) orelse return;
        if (eq(subtype, "Image")) {
            if (it.hidden()) return;
            return it.drawImage(s.dict, s.data);
        }
        if (eq(subtype, "Form")) {
            if (it.hidden()) return;
            return it.drawForm(s);
        }
    }

    fn formMatrix(it: *Interp, d: *Dict) document.Error!Matrix {
        const arr = (try it.doc.getArray(d, "Matrix")) orelse return .identity;
        if (arr.items.len < 6) return .identity;
        var v: [6]f64 = undefined;
        for (0..6) |i| v[i] = (try it.doc.resolve(arr.items[i])).asNumber() orelse return .identity;
        const m = Matrix.fromArray(v);
        return if (m.isFinite()) m else .identity;
    }

    fn drawForm(it: *Interp, s: *Stream) anyerror!void {
        if (it.depth >= max_depth) return;
        const doc = it.doc;
        const data = it.r.streamContent(s) catch |err| {
            if (err == error.OutOfMemory) return err;
            it.r.warn("cannot decode a form XObject ({s})", .{@errorName(err)});
            return;
        };
        const m = try it.formMatrix(s.dict);
        const res = (try doc.getDict(s.dict, "Resources")) orelse it.resources;
        const bbox = try doc.getRect(s.dict, "BBox");
        if (try doc.getDict(s.dict, "Group")) |grp| {
            if (try it.groupInfo(grp)) |gi| {
                if (try it.groupSpace(gi, res)) |sp| {
                    if (try it.drawGroup(s, m.mul(it.gs.ctm), bbox, gi, sp, res)) return;
                }
            }
        }
        try it.save();
        defer it.restore();
        it.gs.ctm = m.mul(it.gs.ctm);
        if (bbox) |b| {
            var p = geom.Path.init(it.gpa());
            defer p.deinit();
            try p.rect(b[0], b[1], b[2] - b[0], b[3] - b[1]);
            try it.clipPath(&p, it.gs.ctm, .nonzero);
        }
        const saved_base = it.pattern_base;
        defer it.pattern_base = saved_base;
        it.pattern_base = it.gs.ctm;
        it.depth += 1;
        defer it.depth -= 1;
        try it.runContent(data, res);
    }

    /// The blending space of a transparency group that must be painted
    /// offscreen, or null when painting its objects directly onto the
    /// target gives the same result.
    fn groupSpace(it: *Interp, gi: GroupInfo, res: ?*Dict) anyerror!?*const Space {
        // Non-isolated groups blend in their parent's space (11.6.6).
        var sp = it.space;
        if (gi.isolated) if (gi.cs) |cs| if (try it.spaceFor(cs)) |gsp| {
            sp = gsp;
        };
        const gs = &it.gs;
        if (gs.fill_alpha < 1 or gs.blend != .normal or gs.soft_mask != null or gi.knockout or
            it.target.knockout != null or !sp.same(it.space)) return sp;
        // Blend modes inside an isolated group don't see what is below it.
        if (gi.isolated and (try it.scanResources(res)).blend) return sp;
        return null;
    }

    /// Render a transparency group offscreen in its blending space and
    /// composite it with the current alpha, blend mode and soft mask
    /// (11.4, 11.6.6). False when there isn't memory for it.
    fn drawGroup(it: *Interp, s: *Stream, ctm: Matrix, bbox: ?[4]f64, gi: GroupInfo, sp: *const Space, res: ?*Dict) anyerror!bool {
        var area = it.gs.clip_rect.intersect(it.target.rect);
        if (bbox) |b| {
            const r = geom.Rect{ .x0 = b[0], .y0 = b[1], .x1 = b[2], .y1 = b[3] };
            area = area.intersect(IRect.fromRect(r.transform(ctm)));
        }
        if (area.isEmpty()) return true;
        const parent = it.target;
        // A non-isolated group starts from its backdrop: the parent's
        // pixels, or in a knockout group the parent's own initial backdrop.
        // That only shows when its objects blend with something else than
        // Normal; otherwise it is painted as if isolated.
        var backdrop: ?canvas.Backdrop = null;
        if (!gi.isolated and (try it.scanResources(res)).blend) {
            backdrop = parent.knockout orelse .{ .bitmap = parent };
        }
        // An element of a knockout group knocks out by its shape, which
        // groups inside it contribute to.
        const track_shape = parent.knockout != null or parent.shape != null;
        const planes = @as(usize, @intFromBool(backdrop != null)) + @intFromBool(track_shape);
        const bytes = Bitmap.bytesFor(area, sp.n, planes);
        if (it.r.group_bytes + bytes > max_group_bytes) {
            it.r.warn("transparency groups need too much memory; some are drawn without their group", .{});
            return false;
        }
        // Painted offscreen, then composited.
        try it.spendOrStop(2 * pixels(area));
        var bm = try Bitmap.initSpace(it.gpa(), area, sp.n, sp.subtractive);
        it.r.group_bytes += bytes;
        defer {
            bm.deinit(it.gpa());
            it.r.group_bytes -= bytes;
        }
        if (backdrop) |bd| {
            try bm.addPlane(it.gpa(), .alpha_g);
            canvas.fillBackdrop(&bm, bd);
        }
        if (track_shape) try bm.addPlane(it.gpa(), .shape);
        if (gi.knockout) bm.knockout = backdrop orelse .transparent;
        const parent_space = it.space;
        {
            it.space = sp;
            defer it.space = parent_space;
            try it.renderGroupInto(&bm, s, ctm, false);
        }
        bm.knockout = null;
        const conv: SpaceConv = .{ .from = sp, .to = parent_space };
        try canvas.compositeGroup(it.gpa(), parent, &bm, it.paintState(it.gs.fill_alpha), .{
            .backdrop = backdrop,
            .convert = if (sp.same(parent_space)) null else conv.convert(),
        });
        return true;
    }

    /// Run a form's content into `bm` with a fresh graphics state (no
    /// alpha, blend mode or soft mask; clipped to the bitmap and the BBox).
    fn renderGroupInto(it: *Interp, bm: *Bitmap, s: *Stream, ctm_in: Matrix, apply_matrix: bool) anyerror!void {
        if (it.depth >= max_depth) return;
        const doc = it.doc;
        const data = it.r.streamContent(s) catch return;
        const ctm = if (apply_matrix) (try it.formMatrix(s.dict)).mul(ctm_in) else ctm_in;
        const res = (try doc.getDict(s.dict, "Resources")) orelse it.resources;
        const saved_target = it.target;
        const saved_base = it.pattern_base;
        const saved_tm = it.tm;
        const saved_tlm = it.tlm;
        try it.save();
        defer {
            it.restore();
            it.target = saved_target;
            it.pattern_base = saved_base;
            it.tm = saved_tm;
            it.tlm = saved_tlm;
        }
        it.target = bm;
        // Fresh transparency state inside the group.
        if (it.gs.soft_mask) |m| it.releaseSoftMask(m);
        it.gs.soft_mask = null;
        if (it.gs.clip_mask) |m| it.releaseMask(m);
        it.gs.clip_mask = null;
        it.gs.clip_rect = bm.rect;
        it.gs.fill_alpha = 1;
        it.gs.stroke_alpha = 1;
        it.gs.blend = .normal;
        it.gs.ctm = ctm;
        if (try doc.getRect(s.dict, "BBox")) |b| {
            var p = geom.Path.init(it.gpa());
            defer p.deinit();
            try p.rect(b[0], b[1], b[2] - b[0], b[3] - b[1]);
            try it.clipPath(&p, ctm, .nonzero);
        }
        it.pattern_base = ctm;
        it.depth += 1;
        defer it.depth -= 1;
        try it.runContent(data, res);
    }

    // Images

    fn inlineImage(it: *Interp, op: content.Op) anyerror!void {
        if (it.hidden()) return;
        const img = op.inline_image orelse return;
        try it.drawImage(img.dict, img.data);
    }

    fn drawImage(it: *Interp, d: *Dict, raw: []const u8) anyerror!void {
        const ctm = it.gs.ctm;
        if (it.gs.clip_rect.isEmpty()) return;
        // Device extent of the image axes, for downsampling.
        const ux = ctm.applyVec(1, 0);
        const uy = ctm.applyVec(0, 1);
        const target: [2]f64 = .{ @sqrt(ux.x * ux.x + ux.y * ux.y), @sqrt(uy.x * uy.x + uy.y * uy.y) };
        const ctx: imagedec.Ctx = .{
            .doc = it.doc,
            .gpa = it.gpa(),
            .arena = it.arena,
            .resources = it.resources,
            .max_pixels = 1 << 27,
            .cms = &it.r.cms,
            .keep = it.r.arena(),
            .intent = it.gs.intent,
            .native = if (it.space.srgb) null else .{ .ctx = it.space, .convert = nativeImage },
        };
        // The same image drawn again the same way is decoded once.
        const key: ImageKey = .{
            .dict = @intFromPtr(d),
            .data = @intFromPtr(raw.ptr),
            .len = raw.len,
            .target = .{ @bitCast(target[0]), @bitCast(target[1]) },
            .resources = @intFromPtr(it.resources),
            .native = if (it.space.srgb) 0 else @intFromPtr(it.space),
            .intent = @backingInt(it.gs.intent),
        };
        var owned: ?imagedec.Image = null;
        defer if (owned) |*o| o.deinit(it.gpa());
        const img: *const imagedec.Image = if (it.images.getPtr(key)) |cached| cached else blk: {
            try it.spendOrStop(try it.imagePixels(d) *| image_pixel_work);
            it.r.stats.images_decoded += 1;
            var dec = imagedec.decode(ctx, d, raw, target) catch |err| switch (err) {
                error.OutOfMemory => return err,
                error.UnsupportedImage => {
                    const codec = imagedec.codecOf(it.doc, d);
                    const what = switch (codec) {
                        .jbig2 => "JBIG2Decode",
                        else => "this image encoding",
                    };
                    it.r.warn("{s} images are not supported yet; drawn as a gray box", .{what});
                    return it.grayBox(ctm);
                },
                else => {
                    it.r.warn("an image could not be decoded ({s}); skipped", .{@errorName(err)});
                    return;
                },
            };
            // Kept once drawn a second time (most images are drawn once),
            // while the cache has room.
            const bytes = dec.pixels.len * @sizeOf(imagedec.Rgba) + if (dec.native) |n| n.len * @sizeOf([4]u8) else 0;
            const seen = (it.images_seen.getOrPut(it.gpa(), key) catch |err| {
                dec.deinit(it.gpa());
                return err;
            }).found_existing;
            if (seen and it.image_bytes + bytes <= max_image_cache_bytes) {
                it.images.put(it.gpa(), key, dec) catch |err| {
                    dec.deinit(it.gpa());
                    return err;
                };
                it.image_bytes += bytes;
                break :blk it.images.getPtr(key).?;
            }
            owned = dec;
            break :blk &owned.?;
        };
        // Unit square -> device; image pixel space has y down.
        const to_img = Matrix{ .a = @floatFromInt(img.width), .d = -@as(f64, @floatFromInt(img.height)), .f = @floatFromInt(img.height) };
        const inv_ctm = ctm.invert() orelse return;
        const inv = inv_ctm.mul(to_img);
        // Nearest neighbour for strong upscaling unless /Interpolate.
        const sx = target[0] / @as(f64, @floatFromInt(img.width));
        const sy = target[1] / @as(f64, @floatFromInt(img.height));
        const smooth = img.interpolate or (sx < 4 and sy < 4);
        var sh: ImageShader = .{ .img = img, .inv = inv, .smooth = smooth };
        if (!it.space.srgb) sh.space = it.space;
        if (img.stencil) {
            if (it.gs.fill.cs.family == .separation and it.gs.fill.cs.none) return;
            sh.stencil = .{ it.gs.fill.rgb[0], it.gs.fill.rgb[1], it.gs.fill.rgb[2], 255 };
            if (sh.space) |sp| sh.stencil_native = it.gs.fill.inSpace(sp);
        }
        var p = geom.Path.init(it.gpa());
        defer p.deinit();
        try p.rect(0, 0, 1, 1);
        const r = it.r;
        r.raster.reset(it.gs.clip_rect.intersect(it.target.rect));
        try r.raster.addPath(&p, ctm, tolerance);
        // Soft mask values are opacity unless the alpha source flag says
        // shape (11.6.4.3).
        var shd = sh.shader();
        shd.alpha_is_shape = !img.soft or it.gs.ais;
        var sink: PaintSink = .{ .it = it, .src = .{ .shader = shd }, .st = it.paintState(it.gs.fill_alpha) };
        try r.raster.sweep(.nonzero, &sink);
    }

    /// Pixels of an image (its /Width times /Height), for the work of
    /// decoding it.
    fn imagePixels(it: *Interp, d: *Dict) document.Error!u64 {
        const w = (try it.doc.resolve(d.get("Width") orelse d.get("W") orelse .null)).asInt() orelse 0;
        const h = (try it.doc.resolve(d.get("Height") orelse d.get("H") orelse .null)).asInt() orelse 0;
        if (w <= 0 or h <= 0) return 0;
        return @as(u64, @intCast(@min(w, 1 << 20))) * @as(u64, @intCast(@min(h, 1 << 20)));
    }

    fn grayBox(it: *Interp, m: Matrix) anyerror!void {
        var p = geom.Path.init(it.gpa());
        defer p.deinit();
        try p.rect(0, 0, 1, 1);
        var paint: Paint = .{ .rgb = .{ 192, 192, 192 } };
        paint.comps[0] = 192.0 / 255.0;
        try it.fillPath(&p, m, .nonzero, &paint, 1);
    }

    // Shadings

    fn shadingOp(it: *Interp, op: content.Op) anyerror!void {
        if (it.hidden() or op.operands.len == 0) return;
        const name = op.operands[op.operands.len - 1].asName() orelse return;
        const res = it.resources orelse return;
        const sd = (try it.doc.getDict(res, "Shading")) orelse return;
        const so = sd.get(name) orelse return;
        const sh = (try it.loadShading(so)) orelse {
            it.r.warn("unsupported shading", .{});
            return;
        };
        const ctm = it.gs.ctm;
        const inv = ctm.invert() orelse return;
        var area = it.gs.clip_rect.intersect(it.target.rect);
        if (area.isEmpty()) return;
        if (sh.kind == .mesh) {
            return it.paintMesh(sh, ctm, null, it.gs.fill_alpha);
        }
        var p = geom.Path.init(it.gpa());
        defer p.deinit();
        if (sh.bbox) |b| {
            try p.rect(b.x0, b.y0, b.x1 - b.x0, b.y1 - b.y0);
        } else {
            const ax0: f64 = @floatFromInt(area.x0);
            const ay0: f64 = @floatFromInt(area.y0);
            const ax1: f64 = @floatFromInt(area.x1);
            const ay1: f64 = @floatFromInt(area.y1);
            // Clip box in user space (device rect mapped back).
            try p.moveTo(ax0, ay0);
            try p.lineTo(ax1, ay0);
            try p.lineTo(ax1, ay1);
            try p.lineTo(ax0, ay1);
            try p.close();
            p.transform(inv);
        }
        const r = it.r;
        r.raster.reset(area);
        try r.raster.addPath(&p, ctm, tolerance);
        const ss = try it.shadingShader(sh, inv, false);
        var sink: PaintSink = .{ .it = it, .src = .{ .shader = ss.shader() }, .st = it.paintState(it.gs.fill_alpha), .cost = pixelCost(sh) };
        try r.raster.sweep(.nonzero, &sink);
    }

    /// Work of one pixel of a shading: function-based shadings evaluate
    /// their function for each.
    fn pixelCost(sh: *const shading.Shading) u64 {
        const f = sh.func orelse return 1;
        return if (sh.kind == .axial or sh.kind == .radial) 1 else 1 + f.cost;
    }

    /// A shader for an axial, radial or function-based shading, producing
    /// colours of the target's blending space.
    fn shadingShader(it: *Interp, sh: *const shading.Shading, inv: Matrix, use_background: bool) Allocator.Error!ShadingShader {
        var ss: ShadingShader = .{ .sh = sh, .inv = inv, .use_background = use_background };
        if (it.space.srgb) return ss;
        const sp = it.space;
        ss.space = sp;
        if (sh.kind == .axial or sh.kind == .radial) {
            const gop = try it.shade_luts.getOrPut(it.arena, .{ @intFromPtr(sh), @intFromPtr(sp) });
            if (!gop.found_existing) {
                const lut = try it.arena.alloc([4]f32, shading.Shading.lut_entries);
                for (lut, 0..) |*e, i| {
                    var comps: [color.max_components]f32 = @splat(0);
                    sh.components(&.{sh.lutParam(i)}, &comps);
                    e.* = sp.fromColorFast(sh.cs, comps[0..sh.cs.n], sh.intent);
                }
                gop.value_ptr.* = lut;
            }
            ss.lut = gop.value_ptr.*;
        }
        if (sh.background_comps) |bc| ss.background = sp.fromColor(sh.cs, bc[0..sh.cs.n], sh.intent);
        return ss;
    }

    /// Paint mesh triangles (shading space -> device via `m`), optionally
    /// limited to a coverage mask.
    fn paintMesh(it: *Interp, sh: *const shading.Shading, m: Matrix, limit: ?*const Mask, alpha: f64) anyerror!void {
        const r = it.r;
        const area = it.gs.clip_rect.intersect(it.target.rect);
        if (area.isEmpty()) return;
        var p = geom.Path.init(it.gpa());
        defer p.deinit();
        var st = it.paintState(alpha);
        // Combine the clip mask and the fill coverage limit.
        var combined: ?Mask = null;
        defer if (combined) |*c| c.deinit(it.gpa());
        if (limit) |lm| {
            try it.spendOrStop(pixels(lm.rect));
            const c = try Mask.init(it.gpa(), lm.rect);
            for (c.data, 0..) |*v, i| {
                const x = lm.rect.x0 + @as(i32, @intCast(i % lm.rect.width()));
                const y = lm.rect.y0 + @as(i32, @intCast(i / lm.rect.width()));
                var a: u32 = lm.data[i];
                if (st.clip) |cm| a = raster.mul255(a, cm.at(x, y));
                v.* = @intCast(a);
            }
            combined = c;
            st.clip = &combined.?;
        }
        // A function is evaluated for each vertex, and each pixel.
        const fcost: u64 = if (sh.func) |f| f.cost else 0;
        for (sh.triangles) |*t| {
            try it.spendOrStop(triangle_work + 3 * fcost);
            const d0 = m.apply(t.p[0].x, t.p[0].y);
            const d1 = m.apply(t.p[1].x, t.p[1].y);
            const d2 = m.apply(t.p[2].x, t.p[2].y);
            p.clear();
            try p.moveTo(d0.x, d0.y);
            try p.lineTo(d1.x, d1.y);
            try p.lineTo(d2.x, d2.y);
            try p.close();
            r.raster.reset(area);
            try r.raster.addPath(&p, .identity, tolerance);
            var ts: TriangleShader = .{ .sh = sh, .p = .{ d0, d1, d2 }, .c = undefined };
            if (sh.func != null) ts.tv = .{ sh.vertex(t, 0)[0], sh.vertex(t, 1)[0], sh.vertex(t, 2)[0] };
            if (it.space.srgb) {
                ts.c = .{ sh.vertexColor(sh.vertex(t, 0)), sh.vertexColor(sh.vertex(t, 1)), sh.vertexColor(sh.vertex(t, 2)) };
            } else {
                ts.space = it.space;
                if (sh.func == null) for (0..3) |k| {
                    ts.nc[k] = it.space.fromColorFast(sh.cs, sh.vertex(t, k), sh.intent);
                };
            }
            ts.prepare();
            var sink: PaintSink = .{ .it = it, .src = .{ .shader = ts.shader() }, .st = st, .binary = true, .cost = 1 + fcost };
            try r.raster.sweep(.nonzero, &sink);
        }
    }

    fn paintMeshInCoverage(it: *Interp, sh: *const shading.Shading, m: Matrix, rule: FillRule, alpha: f64) anyerror!void {
        const r = it.r;
        const b = r.raster.bounds().intersect(it.gs.clip_rect);
        if (b.isEmpty()) return;
        try it.spendOrStop(pixels(b));
        var mask = try Mask.init(it.gpa(), b);
        defer mask.deinit(it.gpa());
        var ms: raster.MaskSink = .{ .mask = &mask };
        try r.raster.sweep(rule, &ms);
        try it.paintMesh(sh, m, &mask, alpha);
    }

    // Tiling patterns

    const Tile = struct { bitmap: Bitmap, shader: TileShader };

    fn renderTile(it: *Interp, pat: *Pattern, paint: *const Paint) anyerror!?Tile {
        if (it.depth >= max_depth) return null;
        const doc = it.doc;
        const s = pat.stream orelse return null;
        const d = pat.dict;
        const bbox = (try doc.getRect(d, "BBox")) orelse return null;
        var xstep = @abs((try doc.getNumber(d, "XStep")) orelse (bbox[2] - bbox[0]));
        var ystep = @abs((try doc.getNumber(d, "YStep")) orelse (bbox[3] - bbox[1]));
        if (!(xstep > 0) or !(ystep > 0) or !std.math.isFinite(xstep + ystep)) return null;
        const m = pat.matrix.mul(it.pattern_base);
        const inv = m.invert() orelse return null;
        // Tile resolution: device pixels per pattern unit along each axis.
        const ax = m.applyVec(1, 0);
        const ay = m.applyVec(0, 1);
        const kx = @sqrt(ax.x * ax.x + ax.y * ax.y);
        const ky = @sqrt(ay.x * ay.x + ay.y * ay.y);
        var tw = @max(1, @round(xstep * kx));
        var th = @max(1, @round(ystep * ky));
        // Bound the tile size.
        const max_side: f64 = 4096;
        if (tw > max_side) tw = max_side;
        if (th > max_side) th = max_side;
        if (tw * th > 4 * 1024 * 1024) {
            const f = @sqrt(4 * 1024 * 1024 / (tw * th));
            tw = @max(1, @floor(tw * f));
            th = @max(1, @floor(th * f));
        }
        // Very small cells repeat many times per pixel: average instead of
        // aliasing by rendering a few cells per tile.
        var reps_x: f64 = 1;
        var reps_y: f64 = 1;
        if (tw < 8) reps_x = @ceil(8 / tw);
        if (th < 8) reps_y = @ceil(8 / th);
        const tile_w: i32 = @intFromFloat(tw * reps_x);
        const tile_h: i32 = @intFromFloat(th * reps_y);
        xstep *= 1;
        ystep *= 1;
        // Cells are drawn in the target's blending space.
        try it.spendOrStop(@as(u64, @intCast(tile_w)) * @as(u64, @intCast(tile_h)));
        var bm = try Bitmap.initSpace(it.gpa(), .{ .x0 = 0, .y0 = 0, .x1 = tile_w, .y1 = tile_h }, it.space.n, it.space.subtractive);
        errdefer bm.deinit(it.gpa());
        const to_tile = Matrix{ .a = tw / xstep, .d = th / ystep };
        const data = it.r.streamContent(s) catch return null;
        const res = (try doc.getDict(d, "Resources")) orelse it.resources;
        // Draw the cell content at every offset that overlaps the tile.
        const cell_w = xstep * reps_x;
        const cell_h = ystep * reps_y;
        const ia = cellIndex(@floor((0 - bbox[2]) / xstep));
        const ib = cellIndex(@ceil((cell_w - bbox[0]) / xstep));
        const ja = cellIndex(@floor((0 - bbox[3]) / ystep));
        const jb = cellIndex(@ceil((cell_h - bbox[1]) / ystep));
        if ((ib - ia) * (jb - ja) > 256) return null;
        const saved_target = it.target;
        const saved_base = it.pattern_base;
        defer {
            it.target = saved_target;
            it.pattern_base = saved_base;
        }
        it.target = &bm;
        var i = ia;
        while (i <= ib) : (i += 1) {
            var j = ja;
            while (j <= jb) : (j += 1) {
                const off = Matrix.translate(@as(f64, @floatFromInt(i)) * xstep, @as(f64, @floatFromInt(j)) * ystep).mul(to_tile);
                try it.save();
                defer it.restore();
                if (it.gs.soft_mask) |sm| it.releaseSoftMask(sm);
                it.gs.soft_mask = null;
                if (it.gs.clip_mask) |cm| it.releaseMask(cm);
                it.gs.clip_mask = null;
                it.gs.clip_rect = bm.rect;
                it.gs.fill_alpha = 1;
                it.gs.stroke_alpha = 1;
                it.gs.blend = .normal;
                it.gs.ctm = off;
                if (pat.paint_type == 2) {
                    // Uncoloured: shapes only; colour comes from the paint.
                    it.gs.fill = .{};
                    it.gs.stroke = .{};
                }
                var p = geom.Path.init(it.gpa());
                defer p.deinit();
                try p.rect(bbox[0], bbox[1], bbox[2] - bbox[0], bbox[3] - bbox[1]);
                try it.clipPath(&p, off, .nonzero);
                it.pattern_base = off;
                it.depth += 1;
                defer it.depth -= 1;
                const saved_d1 = it.in_d1;
                it.in_d1 = pat.paint_type == 2;
                defer it.in_d1 = saved_d1;
                try it.runContent(data, res);
            }
        }
        var uncolored: ?Rgba = null;
        var uncolored_native: [4]f32 = .{ 0, 0, 0, 0 };
        if (pat.paint_type == 2) {
            var rgb = paint.rgb;
            if (paint.cs.base) |b| {
                const c = b.toRgbIntent(paint.comps[0..@max(1, b.n)], it.gs.intent);
                rgb = .{ toByte(c[0]), toByte(c[1]), toByte(c[2]) };
            }
            uncolored = .{ rgb[0], rgb[1], rgb[2], 255 };
            if (!it.space.srgb) uncolored_native = paint.inSpace(it.space);
        }
        return .{
            .bitmap = bm,
            .shader = .{
                .tile = undefined,
                .inv = inv.mul(to_tile),
                .w = @floatFromInt(tile_w),
                .h = @floatFromInt(tile_h),
                .uncolored = uncolored,
                .uncolored_native = uncolored_native,
                .native = !it.space.srgb,
            },
        };
    }

    // Annotations

    fn drawAnnotations(it: *Interp, page: *Dict, base: Matrix) anyerror!void {
        const doc = it.doc;
        const annots = (try doc.getArray(page, "Annots")) orelse return;
        for (annots.items) |ao| {
            const a = (try doc.resolve(ao)).asDict() orelse continue;
            it.drawAnnotation(a, base) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => it.r.warn("an annotation could not be drawn ({s})", .{@errorName(err)}),
            };
        }
    }

    fn drawAnnotation(it: *Interp, a: *Dict, base: Matrix) anyerror!void {
        const doc = it.doc;
        const flags = (try doc.getInt(a, "F")) orelse 0;
        if (flags & 2 != 0 or flags & 32 != 0) return; // Hidden, NoView
        if (try doc.getName(a, "Subtype")) |st| if (eq(st, "Popup")) return;
        if (a.get("OC")) |oc| if (try it.ocHidden(oc, 0)) return;
        const ap = (try doc.getDict(a, "AP")) orelse return;
        const n = (try doc.getObj(ap, "N")) orelse return;
        var s: *Stream = undefined;
        if (n.asStream()) |st| {
            s = st;
        } else if (n.asDict()) |states| {
            const as = (try doc.getName(a, "AS")) orelse return;
            s = (try doc.getStream(states, as)) orelse return;
        } else return;
        const rect = (try doc.getRect(a, "Rect")) orelse return;
        const bbox = (try doc.getRect(s.dict, "BBox")) orelse return;
        const m = try it.formMatrix(s.dict);
        // Map the transformed BBox onto the annotation rectangle.
        const tb = (geom.Rect{ .x0 = bbox[0], .y0 = bbox[1], .x1 = bbox[2], .y1 = bbox[3] }).transform(m);
        const bw = tb.x1 - tb.x0;
        const bh = tb.y1 - tb.y0;
        if (!(bw > 0 and bh > 0)) return;
        const sx = (rect[2] - rect[0]) / bw;
        const sy = (rect[3] - rect[1]) / bh;
        const fit = Matrix{ .a = sx, .d = sy, .e = rect[0] - tb.x0 * sx, .f = rect[1] - tb.y0 * sy };
        it.gs = .{ .ctm = fit.mul(base), .clip_rect = it.page_rect };
        it.pattern_base = base;
        try it.drawForm(s);
        it.resetState();
        it.gs = .{ .ctm = base, .clip_rect = it.page_rect };
    }
};

// Paint sinks and shaders

/// What decoding an image depends on (see Interp.drawImage).
const ImageKey = struct {
    dict: usize,
    data: usize,
    len: usize,
    target: [2]u64,
    resources: usize,
    native: usize,
    intent: u8,
};

const PaintSink = struct {
    it: *Interp,
    src: canvas.Source,
    st: canvas.PaintState,
    /// Threshold coverage (mesh triangles, to avoid seams).
    binary: bool = false,
    /// Work of each pixel (see Interp.spend).
    cost: u64 = 1,

    pub fn row(s: *PaintSink, y: i32, x0: i32, cov: []const u8) !void {
        try s.it.spendOrStop(cov.len *| s.cost);
        if (s.binary) {
            const tmp = try s.it.gpa().alloc(u8, cov.len);
            defer s.it.gpa().free(tmp);
            for (tmp, cov) |*t, c| t.* = if (c >= 128) 255 else 0;
            return s.it.r.painter.paintRow(s.it.target, y, x0, tmp, s.src, s.st);
        }
        try s.it.r.painter.paintRow(s.it.target, y, x0, cov, s.src, s.st);
    }
};

const ShaderStorage = union {
    shade: ShadingShader,
    tile: TileShader,
};

const ShadingShader = struct {
    sh: *const shading.Shading,
    /// Device -> shading space.
    inv: Matrix,
    use_background: bool = true,
    /// A blending space other than sRGB: colours from `lut` (axial,
    /// radial) or converted per pixel (function-based).
    space: ?*const Space = null,
    lut: []const [4]f32 = &.{},
    background: [4]f32 = .{ 0, 0, 0, 0 },

    fn shader(s: *const ShadingShader) canvas.Shader {
        if (s.space != null) return .{ .ctx = s, .colorFn = shadeColor };
        return .{ .ctx = s, .shadeFn = shade };
    }

    fn shade(ctx: *const anyopaque, y: i32, x0: i32, out: []Rgba) void {
        const s: *const ShadingShader = @ptrCast(@alignCast(ctx));
        const fy = @as(f64, @floatFromInt(y)) + 0.5;
        for (out, 0..) |*o, i| {
            const fx = @as(f64, @floatFromInt(x0 + @as(i32, @intCast(i)))) + 0.5;
            const p = s.inv.apply(fx, fy);
            if (s.sh.colorAt(p.x, p.y)) |c| {
                o.* = .{ toByte(c[0]), toByte(c[1]), toByte(c[2]), 255 };
            } else if (s.use_background and s.sh.background != null) {
                const c = s.sh.background.?;
                o.* = .{ toByte(c[0]), toByte(c[1]), toByte(c[2]), 255 };
            } else {
                o.* = .{ 0, 0, 0, 0 };
            }
        }
    }

    fn shadeColor(ctx: *const anyopaque, y: i32, x0: i32, out: []canvas.Color) void {
        const s: *const ShadingShader = @ptrCast(@alignCast(ctx));
        const sh = s.sh;
        const sp = s.space.?;
        const fy = @as(f64, @floatFromInt(y)) + 0.5;
        for (out, 0..) |*o, i| {
            const fx = @as(f64, @floatFromInt(x0 + @as(i32, @intCast(i)))) + 0.5;
            const p = s.inv.apply(fx, fy);
            switch (sh.kind) {
                .axial, .radial => if (sh.paramAt(p.x, p.y)) |t| {
                    o.* = .{ .c = s.lut[shading.Shading.lutIndex(t)] };
                    continue;
                },
                .function => {
                    var comps: [color.max_components]f32 = @splat(0);
                    if (sh.functionAt(p.x, p.y, &comps)) {
                        o.* = .{ .c = sp.fromColorFast(sh.cs, comps[0..sh.cs.n], sh.intent) };
                        continue;
                    }
                },
                .mesh => {},
            }
            o.* = if (s.use_background and sh.background_comps != null) .{ .c = s.background } else .{ .a = 0 };
        }
    }
};

const TriangleShader = struct {
    sh: *const shading.Shading,
    p: [3]geom.Point,
    c: [3][3]f32,
    /// With a function: the vertices' parametric values.
    tv: [3]f32 = .{ 0, 0, 0 },
    /// Barycentric setup.
    det: f64 = 0,
    /// A blending space other than sRGB, and the vertex colours in it
    /// (without a function).
    space: ?*const Space = null,
    nc: [3][4]f32 = undefined,

    fn shader(t: *const TriangleShader) canvas.Shader {
        if (t.space != null) return .{ .ctx = t, .colorFn = shadeColor };
        return .{ .ctx = t, .shadeFn = shade };
    }

    fn prepare(t: *TriangleShader) void {
        const p = t.p;
        t.det = (p[1].y - p[2].y) * (p[0].x - p[2].x) + (p[2].x - p[1].x) * (p[0].y - p[2].y);
    }

    /// Barycentric coordinates of the centre of a pixel.
    fn weights(t: *const TriangleShader, fx: f64, fy: f64) [3]f64 {
        const p = t.p;
        var l0: f64 = 1.0 / 3.0;
        var l1: f64 = 1.0 / 3.0;
        if (t.det != 0) {
            l0 = ((p[1].y - p[2].y) * (fx - p[2].x) + (p[2].x - p[1].x) * (fy - p[2].y)) / t.det;
            l1 = ((p[2].y - p[0].y) * (fx - p[2].x) + (p[0].x - p[2].x) * (fy - p[2].y)) / t.det;
        }
        l0 = std.math.clamp(l0, 0, 1);
        l1 = std.math.clamp(l1, 0, 1 - l0);
        return .{ l0, l1, 1 - l0 - l1 };
    }

    fn shade(ctx: *const anyopaque, y: i32, x0: i32, out: []Rgba) void {
        const t: *const TriangleShader = @ptrCast(@alignCast(ctx));
        const fy = @as(f64, @floatFromInt(y)) + 0.5;
        const use_func = t.sh.func != null;
        for (out, 0..) |*o, i| {
            const fx = @as(f64, @floatFromInt(x0 + @as(i32, @intCast(i)))) + 0.5;
            const l = t.weights(fx, fy);
            if (use_func) {
                // Interpolate the parametric value, then apply the function.
                const v: f32 = @floatCast(l[0] * t.tv[0] + l[1] * t.tv[1] + l[2] * t.tv[2]);
                const c = t.sh.vertexColor(&.{v});
                o.* = .{ toByte(c[0]), toByte(c[1]), toByte(c[2]), 255 };
            } else {
                var c: [3]f64 = undefined;
                for (0..3) |k| c[k] = l[0] * t.c[0][k] + l[1] * t.c[1][k] + l[2] * t.c[2][k];
                o.* = .{ toByte(c[0]), toByte(c[1]), toByte(c[2]), 255 };
            }
        }
    }

    fn shadeColor(ctx: *const anyopaque, y: i32, x0: i32, out: []canvas.Color) void {
        const t: *const TriangleShader = @ptrCast(@alignCast(ctx));
        const sh = t.sh;
        const sp = t.space.?;
        const fy = @as(f64, @floatFromInt(y)) + 0.5;
        for (out, 0..) |*o, i| {
            const fx = @as(f64, @floatFromInt(x0 + @as(i32, @intCast(i)))) + 0.5;
            const l = t.weights(fx, fy);
            if (sh.func != null) {
                const v: f32 = @floatCast(l[0] * t.tv[0] + l[1] * t.tv[1] + l[2] * t.tv[2]);
                var comps: [color.max_components]f32 = @splat(0);
                sh.components(&.{v}, &comps);
                o.* = .{ .c = sp.fromColorFast(sh.cs, comps[0..sh.cs.n], sh.intent) };
            } else {
                var c: [4]f32 = undefined;
                for (0..4) |k| c[k] = @floatCast(l[0] * t.nc[0][k] + l[1] * t.nc[1][k] + l[2] * t.nc[2][k]);
                o.* = .{ .c = c };
            }
        }
    }
};

const TileShader = struct {
    tile: *const Bitmap,
    /// Device -> tile pixel space.
    inv: Matrix,
    w: f64,
    h: f64,
    uncolored: ?Rgba,
    /// The tile is in a blending space other than sRGB.
    native: bool = false,
    uncolored_native: [4]f32 = .{ 0, 0, 0, 0 },

    fn shader(t: *const TileShader) canvas.Shader {
        if (t.native) return .{ .ctx = t, .colorFn = shadeColor };
        return .{ .ctx = t, .shadeFn = shade };
    }

    /// Tile pixel index for a device pixel.
    fn at(t: *const TileShader, x: i32, fy: f64) usize {
        const tw: usize = t.tile.width();
        const th: usize = t.tile.height();
        const fx = @as(f64, @floatFromInt(x)) + 0.5;
        const p = t.inv.apply(fx, fy);
        const u = @mod(p.x, t.w);
        const v = @mod(p.y, t.h);
        const ui: usize = @min(tw - 1, @as(usize, @intFromFloat(@max(0, u))));
        const vi: usize = @min(th - 1, @as(usize, @intFromFloat(@max(0, v))));
        return vi * tw + ui;
    }

    fn shade(ctx: *const anyopaque, y: i32, x0: i32, out: []Rgba) void {
        const t: *const TileShader = @ptrCast(@alignCast(ctx));
        const fy = @as(f64, @floatFromInt(y)) + 0.5;
        for (out, 0..) |*o, i| {
            const px = t.tile.data[t.at(x0 + @as(i32, @intCast(i)), fy) * 4 ..][0..4];
            if (t.uncolored) |c| {
                o.* = .{ c[0], c[1], c[2], px[3] };
            } else if (px[3] == 0) {
                o.* = .{ 0, 0, 0, 0 };
            } else {
                const a: u32 = px[3];
                o.* = .{
                    @intCast(@min(255, (@as(u32, px[0]) * 255 + a / 2) / a)),
                    @intCast(@min(255, (@as(u32, px[1]) * 255 + a / 2) / a)),
                    @intCast(@min(255, (@as(u32, px[2]) * 255 + a / 2) / a)),
                    px[3],
                };
            }
        }
    }

    fn shadeColor(ctx: *const anyopaque, y: i32, x0: i32, out: []canvas.Color) void {
        const t: *const TileShader = @ptrCast(@alignCast(ctx));
        const fy = @as(f64, @floatFromInt(y)) + 0.5;
        const nc = t.tile.nc;
        const st = t.tile.stride();
        for (out, 0..) |*o, i| {
            const px = t.tile.data[t.at(x0 + @as(i32, @intCast(i)), fy) * st ..][0..st];
            const a: f32 = @as(f32, @floatFromInt(px[nc])) / 255;
            if (t.uncolored != null) {
                o.* = .{ .c = t.uncolored_native, .a = a };
            } else if (px[nc] == 0) {
                o.* = .{ .a = 0 };
            } else {
                var c: [4]f32 = .{ 0, 0, 0, 0 };
                for (0..nc) |k| c[k] = @min(1, @as(f32, @floatFromInt(px[k])) / 255 / a);
                o.* = .{ .c = c, .a = a };
            }
        }
    }
};

const ImageShader = struct {
    img: *const imagedec.Image,
    /// Device -> image pixel space.
    inv: Matrix,
    smooth: bool,
    stencil: ?Rgba = null,
    /// A blending space other than sRGB: colours from `img.native` (or
    /// converted from sRGB), stencil masks in `stencil_native`.
    space: ?*const Space = null,
    stencil_native: [4]f32 = .{ 0, 0, 0, 0 },

    fn shader(s: *const ImageShader) canvas.Shader {
        if (s.space != null) return .{ .ctx = s, .colorFn = shadeColor };
        return .{ .ctx = s, .shadeFn = shade };
    }

    /// Up to four source pixels and their weights for a device pixel.
    const Taps = struct { idx: [4]usize, w: [4]f32, n: usize };

    fn taps(s: *const ImageShader, x: i32, fy: f64) Taps {
        const img = s.img;
        const w: i64 = img.width;
        const h: i64 = img.height;
        const wf: f64 = @floatFromInt(w);
        const hf: f64 = @floatFromInt(h);
        const fx = @as(f64, @floatFromInt(x)) + 0.5;
        const p = s.inv.apply(fx, fy);
        if (!s.smooth) {
            const ix: i64 = @intFromFloat(std.math.clamp(@floor(p.x), 0, wf - 1));
            const iy: i64 = @intFromFloat(std.math.clamp(@floor(p.y), 0, hf - 1));
            return .{ .idx = .{ @intCast(iy * w + ix), 0, 0, 0 }, .w = .{ 1, 0, 0, 0 }, .n = 1 };
        }
        const u = std.math.clamp(p.x - 0.5, 0, wf - 1);
        const v = std.math.clamp(p.y - 0.5, 0, hf - 1);
        const ix0: i64 = @intFromFloat(@floor(u));
        const iy0: i64 = @intFromFloat(@floor(v));
        const ix1 = @min(ix0 + 1, w - 1);
        const iy1 = @min(iy0 + 1, h - 1);
        const fu: f32 = @floatCast(u - @floor(u));
        const fv: f32 = @floatCast(v - @floor(v));
        return .{
            .idx = .{ @intCast(iy0 * w + ix0), @intCast(iy0 * w + ix1), @intCast(iy1 * w + ix0), @intCast(iy1 * w + ix1) },
            .w = .{ (1 - fu) * (1 - fv), fu * (1 - fv), (1 - fu) * fv, fu * fv },
            .n = 4,
        };
    }

    fn shade(ctx: *const anyopaque, y: i32, x0: i32, out: []Rgba) void {
        const s: *const ImageShader = @ptrCast(@alignCast(ctx));
        const img = s.img;
        const fy = @as(f64, @floatFromInt(y)) + 0.5;
        for (out, 0..) |*o, i| {
            const tp = s.taps(x0 + @as(i32, @intCast(i)), fy);
            var c: Rgba = undefined;
            if (tp.n == 1) {
                c = img.pixels[tp.idx[0]];
            } else {
                // Interpolate premultiplied values so transparency doesn't bleed.
                var acc: [4]f32 = .{ 0, 0, 0, 0 };
                for (tp.idx, tp.w) |pi, wgt| {
                    const pp = img.pixels[pi];
                    const a: f32 = @floatFromInt(pp[3]);
                    acc[0] += wgt * @as(f32, @floatFromInt(pp[0])) * a;
                    acc[1] += wgt * @as(f32, @floatFromInt(pp[1])) * a;
                    acc[2] += wgt * @as(f32, @floatFromInt(pp[2])) * a;
                    acc[3] += wgt * a;
                }
                if (acc[3] <= 0) {
                    c = .{ 0, 0, 0, 0 };
                } else {
                    c = .{
                        @intFromFloat(std.math.clamp(acc[0] / acc[3] + 0.5, 0, 255)),
                        @intFromFloat(std.math.clamp(acc[1] / acc[3] + 0.5, 0, 255)),
                        @intFromFloat(std.math.clamp(acc[2] / acc[3] + 0.5, 0, 255)),
                        @intFromFloat(std.math.clamp(acc[3] + 0.5, 0, 255)),
                    };
                }
            }
            if (s.stencil) |sc| {
                o.* = .{ sc[0], sc[1], sc[2], c[3] };
            } else {
                o.* = c;
            }
        }
    }

    fn shadeColor(ctx: *const anyopaque, y: i32, x0: i32, out: []canvas.Color) void {
        const s: *const ImageShader = @ptrCast(@alignCast(ctx));
        const img = s.img;
        const sp = s.space.?;
        const fy = @as(f64, @floatFromInt(y)) + 0.5;
        var last_rgb: [3]f32 = .{ -1, -1, -1 };
        var last: [4]f32 = undefined;
        for (out, 0..) |*o, i| {
            const tp = s.taps(x0 + @as(i32, @intCast(i)), fy);
            var acc: [4]f32 = .{ 0, 0, 0, 0 };
            var rgb: [3]f32 = .{ 0, 0, 0 };
            var alpha: f32 = 0;
            for (tp.idx[0..tp.n], tp.w[0..tp.n]) |pi, wgt| {
                const pp = img.pixels[pi];
                const a = wgt * @as(f32, @floatFromInt(pp[3])) / 255;
                alpha += a;
                if (img.native) |nat| {
                    for (0..4) |k| acc[k] += a * @as(f32, @floatFromInt(nat[pi][k])) / 255;
                } else {
                    for (0..3) |k| rgb[k] += a * @as(f32, @floatFromInt(pp[k])) / 255;
                }
            }
            if (s.stencil != null) {
                o.* = .{ .c = s.stencil_native, .a = alpha };
                continue;
            }
            if (alpha <= 0) {
                o.* = .{ .a = 0 };
                continue;
            }
            if (img.native != null) {
                for (&acc) |*v| v.* /= alpha;
                o.* = .{ .c = acc, .a = alpha };
                continue;
            }
            for (&rgb) |*v| v.* /= alpha;
            if (!std.mem.eql(f32, &rgb, &last_rgb)) {
                last_rgb = rgb;
                last = sp.fromSrgbFast(rgb);
            }
            o.* = .{ .c = last, .a = alpha };
        }
    }
};
