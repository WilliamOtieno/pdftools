//! PDF page rendering (rasterization to RGB(A) pixels).
//!
//!   var r = render.Renderer.init(gpa, doc, .{ .scale = 150.0 / 72.0 });
//!   defer r.deinit();
//!   var page = try r.renderPage(0);
//!   defer page.deinit(gpa);
//!   const png_bytes = try render.encodePng(gpa, &page, .{ .dpi = 150 });
//!
//! The renderer is pure Zig: an exact-area anti-aliasing rasterizer
//! (raster.zig), a stroker (stroke.zig), premultiplied compositing with the
//! PDF blend modes and the transparency group model (canvas.zig), in the
//! groups' blending colour spaces (blendspace.zig), and decoders for fonts
//! (Type 1, CFF, TrueType/OpenType, Type 3), images (all PDF filters, JPEG,
//! CCITT, JBIG2) and shadings, and ICC colour management (icc.zig):
//! ICCBased spaces, Default* spaces, output intents and rendering intents,
//! to sRGB.
//! Fonts that are not embedded are substituted by the PDF.js standard
//! fonts the caller passes in `Options.std_fonts`.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const geom = @import("geom.zig");
pub const raster = @import("raster.zig");
pub const stroke = @import("stroke.zig");
pub const canvas = @import("canvas.zig");
pub const blendspace = @import("blendspace.zig");
pub const png = @import("png.zig");
pub const function = @import("function.zig");
pub const color = @import("color.zig");
pub const icc = @import("icc.zig");
pub const shading = @import("shading.zig");
pub const imagedec = @import("imagedec.zig");
pub const jpeg = @import("jpeg.zig");
pub const ccitt = @import("ccitt.zig");
pub const jpx = @import("jpx.zig");
pub const jbig2 = @import("jbig2.zig");
pub const font = @import("font.zig");
pub const cmap = @import("cmap.zig");
pub const encnames = @import("encnames.zig");
pub const type1 = @import("type1.zig");
pub const cff = @import("cff.zig");
pub const truetype = @import("truetype.zig");
pub const interp = @import("interp.zig");

pub const Renderer = interp.Renderer;
pub const Options = interp.Options;
pub const Error = interp.Error;
pub const StdFonts = font.StdFonts;
pub const Bitmap = canvas.Bitmap;
pub const pageGeometry = interp.pageGeometry;

pub const PngOptions = struct {
    /// Written to the pHYs chunk.
    dpi: ?f64 = null,
    /// Single-channel gray output (ITU-R 601 luma).
    gray: bool = false,
    /// Keep the alpha channel (only meaningful without a background).
    alpha: bool = false,
    /// zlib level 0-9.
    level: u4 = 6,
};

/// Pixels of a rendered page in the requested layout: RGB, RGBA or gray,
/// rows top to bottom, alpha un-premultiplied. Caller frees.
pub fn pixels(gpa: Allocator, bm: *const Bitmap, gray: bool, alpha: bool) Allocator.Error![]u8 {
    const w: usize = bm.width();
    const h: usize = bm.height();
    const n: usize = if (gray) 1 else if (alpha) 4 else 3;
    const out = try gpa.alloc(u8, w * h * n);
    var o: usize = 0;
    for (0..w * h) |i| {
        const p = bm.data[i * 4 ..][0..4];
        var c: [3]u8 = .{ p[0], p[1], p[2] };
        const a = p[3];
        if (alpha and a != 0 and a != 255) {
            for (&c) |*v| v.* = @intCast(@min(255, (@as(u32, v.*) * 255 + a / 2) / a));
        } else if (!alpha and a != 255) {
            // Without an alpha channel, composite over white.
            for (&c) |*v| v.* = @intCast(@as(u32, v.*) + (255 - @as(u32, a)));
        }
        if (gray) {
            out[o] = @intCast((@as(u32, c[0]) * 299 + @as(u32, c[1]) * 587 + @as(u32, c[2]) * 114 + 500) / 1000);
            o += 1;
        } else {
            out[o] = c[0];
            out[o + 1] = c[1];
            out[o + 2] = c[2];
            o += 3;
            if (alpha) {
                out[o] = a;
                o += 1;
            }
        }
    }
    return out;
}

/// Encode a rendered page as PNG. Caller frees.
pub fn encodePng(gpa: Allocator, bm: *const Bitmap, opts: PngOptions) Allocator.Error![]u8 {
    const alpha = opts.alpha and !opts.gray;
    const px = try pixels(gpa, bm, opts.gray, alpha);
    defer gpa.free(px);
    const ct: png.ColorType = if (opts.gray) .gray else if (alpha) .rgba else .rgb;
    return png.encode(gpa, px, @intCast(bm.width()), @intCast(bm.height()), ct, .{ .dpi = opts.dpi, .level = opts.level });
}

test {
    _ = geom;
    _ = raster;
    _ = stroke;
    _ = canvas;
    _ = blendspace;
    _ = png;
    _ = function;
    _ = color;
    _ = icc;
    _ = shading;
    _ = imagedec;
    _ = jpeg;
    _ = ccitt;
    _ = jpx;
    _ = jbig2;
    _ = font;
    _ = cmap;
    _ = encnames;
    _ = type1;
    _ = cff;
    _ = truetype;
    _ = interp;
    _ = @import("tests.zig");
}
