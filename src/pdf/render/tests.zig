//! End-to-end rendering tests on small hand-written PDFs.
const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const Document = @import("../document.zig").Document;
const interp = @import("interp.zig");
const canvas = @import("canvas.zig");

const Page = struct {
    media: []const u8 = "[0 0 100 100]",
    content: []const u8,
    resources: []const u8 = "<<>>",
    extra: []const u8 = "",
};

/// A one-page PDF. Objects 5, 6, ... are `objs`.
fn makePdf(gpa: Allocator, page: Page, objs: []const []const u8) !*Document {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try buf.appendSlice(gpa, "%PDF-1.7\n");
    var offsets: std.ArrayList(usize) = .empty;
    defer offsets.deinit(gpa);
    const page_obj = try std.fmt.allocPrint(gpa, "<</Type/Page/Parent 2 0 R/MediaBox{s}/Contents 4 0 R/Resources {s}{s}>>", .{ page.media, page.resources, page.extra });
    defer gpa.free(page_obj);
    const content_obj = try std.fmt.allocPrint(gpa, "<</Length {d}>>\nstream\n{s}\nendstream", .{ page.content.len + 1, page.content });
    defer gpa.free(content_obj);
    const base = [_][]const u8{ "<</Type/Catalog/Pages 2 0 R>>", "<</Type/Pages/Kids[3 0 R]/Count 1>>", page_obj, content_obj };
    var n: usize = 1;
    for (base) |o| {
        try offsets.append(gpa, buf.items.len);
        try buf.print(gpa, "{d} 0 obj\n{s}\nendobj\n", .{ n, o });
        n += 1;
    }
    for (objs) |o| {
        try offsets.append(gpa, buf.items.len);
        // "/Length L" stands for the length of the stream data.
        if (std.mem.indexOf(u8, o, "/Length L>>\nstream\n")) |at| {
            const data_start = at + "/Length L>>\nstream\n".len;
            const data_end = std.mem.lastIndexOf(u8, o, "\nendstream").?;
            try buf.print(gpa, "{d} 0 obj\n{s}/Length {d}{s}\nendobj\n", .{ n, o[0..at], data_end - data_start, o[at + "/Length L".len ..] });
        } else {
            try buf.print(gpa, "{d} 0 obj\n{s}\nendobj\n", .{ n, o });
        }
        n += 1;
    }
    const xref = buf.items.len;
    try buf.print(gpa, "xref\n0 {d}\n0000000000 65535 f \n", .{n});
    for (offsets.items) |o| try buf.print(gpa, "{d:0>10} 00000 n \n", .{o});
    try buf.print(gpa, "trailer\n<</Size {d}/Root 1 0 R>>\nstartxref\n{d}\n%%EOF\n", .{ n, xref });
    return Document.open(gpa, buf.items, .{});
}

const Rendered = struct {
    bm: canvas.Bitmap,
    warnings: usize,

    fn px(r: *const Rendered, x: usize, y: usize) [3]u8 {
        const p = r.bm.data[(y * r.bm.width() + x) * 4 ..][0..3];
        return p.*;
    }

    fn deinit(r: *Rendered) void {
        r.bm.deinit(testing.allocator);
    }
};

fn renderPdf(page: Page, objs: []const []const u8, opts: interp.Options) !Rendered {
    const gpa = testing.allocator;
    const doc = try makePdf(gpa, page, objs);
    defer doc.deinit();
    var r = interp.Renderer.init(gpa, doc, opts);
    defer r.deinit();
    const bm = try r.renderPage(0);
    return .{ .bm = bm, .warnings = r.warnings.items.len };
}

fn expectColor(want: [3]u8, got: [3]u8, tol: u8) !void {
    for (0..3) |k| {
        const d = @as(i32, want[k]) - @as(i32, got[k]);
        if (@abs(d) > tol) {
            std.debug.print("expected {any}, got {any}\n", .{ want, got });
            return error.TestExpectedEqual;
        }
    }
}

const white = [3]u8{ 255, 255, 255 };
const black = [3]u8{ 0, 0, 0 };
const red = [3]u8{ 255, 0, 0 };
const blue = [3]u8{ 0, 0, 255 };

test "fill, page geometry and y flip" {
    var r = try renderPdf(.{ .content = "1 0 0 rg 10 10 50 30 re f" }, &.{}, .{});
    defer r.deinit();
    try testing.expectEqual(@as(usize, 100), r.bm.width());
    try testing.expectEqual(@as(usize, 100), r.bm.height());
    try expectColor(red, r.px(30, 75), 0); // y = 100 - 25
    try expectColor(white, r.px(30, 30), 0);
    try expectColor(white, r.px(5, 95), 0);
}

test "scale, rotation and crop box" {
    var r = try renderPdf(.{ .media = "[0 0 200 100]", .content = "0 0 1 rg 0 0 20 20 re f", .extra = "/Rotate 90/CropBox[0 0 100 100]" }, &.{}, .{ .scale = 2 });
    defer r.deinit();
    try testing.expectEqual(@as(usize, 200), r.bm.width());
    try testing.expectEqual(@as(usize, 200), r.bm.height());
    // Rotated 90 degrees clockwise: the bottom-left corner of the page
    // ends up at the top left.
    try expectColor(blue, r.px(10, 10), 0);
    try expectColor(white, r.px(10, 190), 0);
    try expectColor(white, r.px(190, 10), 0);
}

test "clipping and graphics state" {
    var r = try renderPdf(.{ .content = "q 0 0 20 20 re W n 0 0 1 rg 0 0 100 100 re f Q 1 0 0 rg 80 80 10 10 re f" }, &.{}, .{});
    defer r.deinit();
    try expectColor(blue, r.px(10, 90), 0);
    try expectColor(white, r.px(50, 50), 0);
    try expectColor(red, r.px(85, 15), 0);
}

test "non-rectangular clip and even-odd fill" {
    var r = try renderPdf(.{ .content = "0 g 10 10 80 80 re 30 30 40 40 re f*" }, &.{}, .{});
    defer r.deinit();
    try expectColor(black, r.px(20, 50), 0);
    try expectColor(white, r.px(50, 50), 0);
}

test "stroke width and anti-aliasing" {
    // A 2-unit vertical line centred on x = 50.5: columns 49.5..51.5.
    var r = try renderPdf(.{ .content = "2 w 0 G 50.5 10 m 50.5 90 l S" }, &.{}, .{});
    defer r.deinit();
    try expectColor(black, r.px(50, 50), 0);
    try expectColor(.{ 128, 128, 128 }, r.px(49, 50), 2);
    try expectColor(.{ 128, 128, 128 }, r.px(51, 50), 2);
    try expectColor(white, r.px(53, 50), 0);
}

test "constant alpha and blend mode" {
    var r = try renderPdf(.{
        .content = "0 0 1 rg 0 0 50 100 re f /A gs 1 0 0 rg 0 0 100 100 re f",
        .resources = "<</ExtGState<</A<</ca 0.5/BM/Multiply>>>>>>",
    }, &.{}, .{});
    defer r.deinit();
    // Multiply red over blue = black, half alpha -> (0, 0, 128).
    try expectColor(.{ 0, 0, 128 }, r.px(25, 50), 1);
    // Over white: (255, 128, 128).
    try expectColor(.{ 255, 128, 128 }, r.px(75, 50), 1);
}

test "inline image, nearest-neighbour upscaling" {
    var r = try renderPdf(.{ .content = "q 100 0 0 100 0 0 cm BI /W 2 /H 1 /CS /RGB /BPC 8 ID \xff\x00\x00\x00\x00\xff EI Q" }, &.{}, .{});
    defer r.deinit();
    try expectColor(red, r.px(10, 50), 0);
    try expectColor(blue, r.px(90, 50), 0);
}

test "image XObject with decode array, gray 1-bit and stencil mask" {
    var r = try renderPdf(.{
        .content = "q 100 0 0 50 0 50 cm /Im1 Do Q q 0 1 0 rg 100 0 0 50 0 0 cm /Im2 Do Q",
        .resources = "<</XObject<</Im1 5 0 R/Im2 6 0 R>>>>",
    }, &.{
        // 2x1 gray 1-bit: 10 -> white, black; Decode [1 0] inverts.
        "<</Type/XObject/Subtype/Image/Width 2/Height 1/ColorSpace/DeviceGray/BitsPerComponent 1/Decode[1 0]/Length L>>\nstream\n\x80\nendstream",
        // Stencil 2x1: sample 0 paints (left half).
        "<</Type/XObject/Subtype/Image/Width 2/Height 1/ImageMask true/Length L>>\nstream\n\x40\nendstream",
    }, .{});
    defer r.deinit();
    try expectColor(black, r.px(10, 25), 0);
    try expectColor(white, r.px(90, 25), 0);
    try expectColor(.{ 0, 255, 0 }, r.px(10, 75), 0);
    try expectColor(white, r.px(90, 75), 0);
}

/// A zlib stream holding `data` in a stored (uncompressed) block.
fn zlibStored(comptime data: []const u8) []const u8 {
    comptime {
        var a: u32 = 1;
        var b: u32 = 0;
        for (data) |c| {
            a = (a + c) % 65521;
            b = (b + a) % 65521;
        }
        const n: u16 = data.len;
        const adler = (b << 16) | a;
        const out = "\x78\x01\x01" ++ [_]u8{ n & 0xFF, n >> 8, ~n & 0xFF, ~n >> 8 } ++ data ++
            [_]u8{ adler >> 24, (adler >> 16) & 0xFF, (adler >> 8) & 0xFF, adler & 0xFF };
        return out;
    }
}

// An 8x2 JBIG2 page: a page information segment and an immediate generic
// region, MMR coded (horizontal mode white 3 black 2, V0; V0 V0 V0), whose
// rows are 00011000 with 1 = black.
const jbig2_page_info = "\x00\x00\x00\x00\x30\x00\x01\x00\x00\x00\x13" ++ "\x00\x00\x00\x08\x00\x00\x00\x02" ++ "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00";
const jbig2_region = "\x00\x00\x00\x01\x26\x00\x01\x00\x00\x00\x14" ++ "\x00\x00\x00\x08\x00\x00\x00\x02" ++ "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x01\x31\xF8";

test "JBIG2 images: black is 1, /Decode, image masks, filter chains and globals" {
    const im = "<</Type/XObject/Subtype/Image/Width 8/Height 2";
    var r = try renderPdf(.{
        .content = "q 80 0 0 16 10 2 cm /Im1 Do Q q 80 0 0 16 10 22 cm /Im2 Do Q q 0 0 1 rg 80 0 0 16 10 42 cm /Im3 Do Q " ++
            "q 80 0 0 16 10 62 cm /Im4 Do Q q 80 0 0 16 10 82 cm /Im5 Do Q",
        .resources = "<</XObject<</Im1 5 0 R/Im2 6 0 R/Im3 7 0 R/Im4 8 0 R/Im5 9 0 R>>>>",
    }, &.{
        im ++ "/ColorSpace/DeviceGray/BitsPerComponent 1/Filter/JBIG2Decode/Length L>>\nstream\n" ++ jbig2_page_info ++ jbig2_region ++ "\nendstream",
        im ++ "/ColorSpace/DeviceGray/BitsPerComponent 1/Decode[1 0]/Filter/JBIG2Decode/Length L>>\nstream\n" ++ jbig2_page_info ++ jbig2_region ++ "\nendstream",
        im ++ "/ImageMask true/Filter/JBIG2Decode/Length L>>\nstream\n" ++ jbig2_page_info ++ jbig2_region ++ "\nendstream",
        im ++ "/ColorSpace/DeviceGray/BitsPerComponent 1/Filter[/FlateDecode/JBIG2Decode]/Length L>>\nstream\n" ++ comptime zlibStored(jbig2_page_info ++ jbig2_region) ++ "\nendstream",
        im ++ "/ColorSpace/DeviceGray/BitsPerComponent 1/Filter/JBIG2Decode/DecodeParms<</JBIG2Globals 10 0 R>>/Length L>>\nstream\n" ++ jbig2_region ++ "\nendstream",
        "<</Length L>>\nstream\n" ++ jbig2_page_info ++ "\nendstream",
    }, .{});
    defer r.deinit();
    try testing.expectEqual(@as(usize, 0), r.warnings);
    // Column 3 of the image (x = 45) is black in JBIG2, column 0 (x = 15)
    // white.
    try expectColor(black, r.px(45, 90), 0);
    try expectColor(white, r.px(15, 90), 0);
    try expectColor(white, r.px(45, 70), 0);
    try expectColor(black, r.px(15, 70), 0);
    try expectColor(blue, r.px(45, 50), 0);
    try expectColor(white, r.px(15, 50), 0);
    try expectColor(black, r.px(45, 30), 0);
    try expectColor(white, r.px(15, 30), 0);
    try expectColor(black, r.px(45, 10), 0);
    try expectColor(white, r.px(15, 10), 0);
}

test "JBIG2 images: no page information, a page smaller than the image, garbage" {
    const im = "<</Type/XObject/Subtype/Image/ColorSpace/DeviceGray/BitsPerComponent 1/Filter/JBIG2Decode";
    var r = try renderPdf(.{
        .content = "q 80 0 0 16 10 2 cm /Im1 Do Q q 80 0 0 16 10 22 cm /Im2 Do Q 1 0 0 rg 0 42 100 16 re f q 80 0 0 16 10 42 cm /Im3 Do Q",
        .resources = "<</XObject<</Im1 5 0 R/Im2 6 0 R/Im3 7 0 R>>>>",
    }, &.{
        // The region alone: the page is the image's size.
        im ++ "/Width 8/Height 2/Length L>>\nstream\n" ++ jbig2_region ++ "\nendstream",
        // A 16x4 image of an 8x2 page: the rest is white.
        im ++ "/Width 16/Height 4/Length L>>\nstream\n" ++ jbig2_page_info ++ jbig2_region ++ "\nendstream",
        // No segments at all: not drawn.
        im ++ "/Width 8/Height 2/Length L>>\nstream\nnot JBIG2\nendstream",
    }, .{});
    defer r.deinit();
    try expectColor(black, r.px(45, 90), 0);
    try expectColor(white, r.px(15, 90), 0);
    // 16x4 drawn 80x16: image column 3 is x 25-30, row 0 is y 66-70.
    try expectColor(black, r.px(27, 67), 0);
    try expectColor(white, r.px(27, 74), 0);
    try expectColor(white, r.px(60, 67), 0);
    try expectColor(red, r.px(45, 50), 0);
}

fn readJbig2Fixture(name: []const u8) ![]u8 {
    var dir = std.Io.Dir.cwd().openDir(testing.io, "tests/fixtures/images/jbig2", .{}) catch return error.SkipZigTest;
    defer dir.close(testing.io);
    return dir.readFileAlloc(testing.io, name, testing.allocator, .unlimited);
}

test "JBIG2 images: the extended template and coloured regions, one bit per pixel" {
    // T.88's colour extension does not reach PDF: JBIG2Decode gives one
    // bit per pixel, /ColorSpace or the fill colour of a mask colours it.
    const gpa = testing.allocator;
    for ([_][]const u8{ "generic-ext", "colour" }) |name| {
        var buf: [64]u8 = undefined;
        const jb2 = try readJbig2Fixture(try std.fmt.bufPrint(&buf, "{s}.jb2", .{name}));
        defer gpa.free(jb2);
        const pbm = try readJbig2Fixture(try std.fmt.bufPrint(&buf, "{s}.pbm", .{name}));
        defer gpa.free(pbm);
        // P4, width, height, one white space, then the rows.
        var it = std.mem.tokenizeAny(u8, pbm, " \n");
        try testing.expectEqualStrings("P4", it.next().?);
        const w = try std.fmt.parseInt(usize, it.next().?, 10);
        const h = try std.fmt.parseInt(usize, it.next().?, 10);
        const stride = (w + 7) / 8;
        const bits = pbm[pbm.len - stride * h ..];
        const im = "<</Type/XObject/Subtype/Image/Width {d}/Height {d}/Filter/JBIG2Decode{s}/Length L>>\nstream\n{s}\nendstream";
        const gray = try std.fmt.allocPrint(gpa, im, .{ w, h, "/ColorSpace/DeviceGray/BitsPerComponent 1", jb2 });
        defer gpa.free(gray);
        const mask = try std.fmt.allocPrint(gpa, im, .{ w, h, "/ImageMask true", jb2 });
        defer gpa.free(mask);
        const media = try std.fmt.allocPrint(gpa, "[0 0 {d} {d}]", .{ 2 * w, h });
        defer gpa.free(media);
        const content = try std.fmt.allocPrint(gpa, "q {d} 0 0 {d} 0 0 cm /Im1 Do Q 0 0 1 rg {d} 0 {d} {d} re f 1 0 0 rg q {d} 0 0 {d} {d} 0 cm /Im2 Do Q", .{ w, h, w, w, h, w, h, w });
        defer gpa.free(content);
        var r = try renderPdf(.{ .media = media, .content = content, .resources = "<</XObject<</Im1 5 0 R/Im2 6 0 R>>>>" }, &.{ gray, mask }, .{});
        defer r.deinit();
        try testing.expectEqual(0, r.warnings);
        for (0..h) |y| for (0..w) |x| {
            const one = bits[y * stride + x / 8] & (@as(u8, 0x80) >> @intCast(x % 8)) != 0;
            errdefer std.debug.print("{s}: pixel {d},{d}\n", .{ name, x, y });
            try expectColor(if (one) black else white, r.px(x, y), 0);
            try expectColor(if (one) red else blue, r.px(w + x, y), 0);
        };
    }
}

fn readJpxFixture(name: []const u8) ![]u8 {
    var dir = std.Io.Dir.cwd().openDir(testing.io, "tests/fixtures/images/jpx", .{}) catch return error.SkipZigTest;
    defer dir.close(testing.io);
    return dir.readFileAlloc(testing.io, name, testing.allocator, .unlimited);
}

fn jpxObject(dict: []const u8, data: []const u8) ![]u8 {
    return std.fmt.allocPrint(testing.allocator, "<</Type/XObject/Subtype/Image/Filter/JPXDecode{s}/Length L>>\nstream\n{s}\nendstream", .{ dict, data });
}

test "JPXDecode: opacity with /SMaskInData, /Indexed over palette indices" {
    const gpa = testing.allocator;
    const rgba = try readJpxFixture("rgba.jp2");
    defer gpa.free(rgba);
    const pal = try readJpxFixture("palette.jp2");
    defer gpa.free(pal);
    const im1 = try jpxObject("/Width 37/Height 30/SMaskInData 1", rgba);
    defer gpa.free(im1);
    const im2 = try jpxObject("/Width 37/Height 30", rgba);
    defer gpa.free(im2);
    // Index 0 blue, every other index red.
    var cs: std.ArrayList(u8) = .empty;
    defer cs.deinit(gpa);
    try cs.appendSlice(gpa, "/Width 37/Height 30/ColorSpace[/Indexed/DeviceRGB 63<0000FF");
    for (0..63) |_| try cs.appendSlice(gpa, "FF0000");
    try cs.appendSlice(gpa, ">]");
    const im3 = try jpxObject(cs.items, pal);
    defer gpa.free(im3);
    var r = try renderPdf(.{
        .media = "[0 0 111 90]",
        .content = "0 1 0 rg 0 0 111 90 re f q 37 0 0 30 0 60 cm /Im1 Do Q q 37 0 0 30 37 60 cm /Im2 Do Q q 37 0 0 30 0 0 cm /Im3 Do Q",
        .resources = "<</XObject<</Im1 5 0 R/Im2 6 0 R/Im3 7 0 R>>>>",
    }, &.{ im1, im2, im3 }, .{});
    defer r.deinit();
    try testing.expectEqual(0, r.warnings);
    // The opaque black corner, the clear hole showing the green page, and
    // the same hole drawn without /SMaskInData.
    try expectColor(black, r.px(1, 1), 8);
    try expectColor(.{ 0, 255, 0 }, r.px(11, 15), 8);
    try testing.expect(r.px(48, 15)[1] < 200);
    // Indices: (x * 3 / 4 + y / 2) % 40, so 0 at the top left.
    try expectColor(blue, r.px(0, 60), 0);
    try expectColor(red, r.px(20, 70), 0);
}

test "JPXDecode: a palette mapping that loses a channel" {
    const gpa = testing.allocator;
    const pal = try readJpxFixture("palette.jp2");
    defer gpa.free(pal);
    // The second of three channels names a component that does not exist,
    // leaving two channels in an sRGB image.
    const cmap = std.mem.indexOf(u8, pal, "cmap").? + 4;
    pal[cmap + 4] = 1;
    const im = try jpxObject("/Width 37/Height 30", pal);
    defer gpa.free(im);
    var r = try renderPdf(.{ .content = "q 100 0 0 100 0 0 cm /Im Do Q", .resources = "<</XObject<</Im 5 0 R>>>>" }, &.{im}, .{});
    defer r.deinit();
    try testing.expectEqual(0, r.warnings);
}

test "JPXDecode: the JP2 file's ICC profile is applied" {
    const gpa = testing.allocator;
    const orig = try readJpxFixture("icc.jp2");
    defer gpa.free(orig);
    // The same image with the profile's tone curves made linear (gamma 1
    // instead of 2.2): colour managed, its midtones come out lighter.
    const linear = try gpa.dupe(u8, orig);
    defer gpa.free(linear);
    const curve = "curv\x00\x00\x00\x00\x00\x00\x00\x01\x02\x33";
    var patched: usize = 0;
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, linear, at, curve)) |i| : (at = i + curve.len) {
        linear[i + curve.len - 2] = 1;
        linear[i + curve.len - 1] = 0;
        patched += 1;
    }
    try testing.expectEqual(3, patched);
    const im1 = try jpxObject("/Width 37/Height 30", orig);
    defer gpa.free(im1);
    const im2 = try jpxObject("/Width 37/Height 30", linear);
    defer gpa.free(im2);
    var r = try renderPdf(.{
        .media = "[0 0 128 48]",
        .content = "q 64 0 0 48 0 0 cm /Im1 Do Q q 64 0 0 48 64 0 cm /Im2 Do Q",
        .resources = "<</XObject<</Im1 5 0 R/Im2 6 0 R>>>>",
    }, &.{ im1, im2 }, .{});
    defer r.deinit();
    try testing.expectEqual(0, r.warnings);
    var sums = [2]u64{ 0, 0 };
    for (0..48) |y| for (0..64) |x| for (0..2) |k| {
        for (r.px(x + 64 * k, y)) |v| sums[k] += v;
    };
    try testing.expect(sums[1] > sums[0] + sums[0] / 10);
}

test "JPXDecode: JPX opacity boxes, compositing layers and cross-references" {
    const gpa = testing.allocator;
    const key = try readJpxFixture("key.jpx");
    defer gpa.free(key);
    const layer = try readJpxFixture("layer.jpx");
    defer gpa.free(layer);
    const cref = try readJpxFixture("cref.jpx");
    defer gpa.free(cref);
    const im1 = try jpxObject("/Width 17/Height 13/SMaskInData 1", key);
    defer gpa.free(im1);
    const im2 = try jpxObject("/Width 17/Height 13/SMaskInData 1", layer);
    defer gpa.free(im2);
    const im3 = try jpxObject("/Width 17/Height 13", cref);
    defer gpa.free(im3);
    var r = try renderPdf(.{
        .media = "[0 0 204 52]",
        .content = "0 1 0 rg 0 0 204 52 re f q 68 0 0 52 0 0 cm /Im1 Do Q q 68 0 0 52 68 0 cm /Im2 Do Q q 68 0 0 52 136 0 cm /Im3 Do Q",
        .resources = "<</XObject<</Im1 5 0 R/Im2 6 0 R/Im3 7 0 R>>>>",
    }, &.{ im1, im2, im3 }, .{});
    defer r.deinit();
    try testing.expectEqual(0, r.warnings);
    // Four pixels a sample. PDF ignores chroma keys (ISO 32000-2 7.4.9):
    // sample (0, 0) keeps the key colour, and (3, 0) is dark.
    try expectColor(.{ 10, 200, 30 }, r.px(1, 1), 8);
    try testing.expect(r.px(14, 2)[1] < 100);
    // Only the first compositing layer is drawn, with the first codestream:
    // its opacity channel clears (0, 0) and its palette (from that
    // codestream's header) makes index 0 blue.
    try expectColor(.{ 0, 255, 0 }, r.px(69, 1), 8);
    try expectColor(blue, r.px(74, 2), 40);
    // The palette and the ICC profile come from fragments elsewhere in the
    // file: index 0 is blue there too.
    try expectColor(blue, r.px(137, 1), 40);
}

test "JPXDecode: Part 2 codestreams and JPX colour spaces" {
    const gpa = testing.allocator;
    const files = [_][]const u8{ "p2_mct.j2k", "p2_many.j2k", "p2_deep38.j2k", "ycck.jpx", "lab.jpx", "esrgb.jpx" };
    var objs: [files.len][]u8 = undefined;
    var n: usize = 0;
    defer for (objs[0..n]) |o| gpa.free(o);
    for (files) |f| {
        const data = try readJpxFixture(f);
        defer gpa.free(data);
        objs[n] = try jpxObject("/Width 9/Height 7", data);
        n += 1;
    }
    var r = try renderPdf(.{
        .media = "[0 0 120 20]",
        .content = "1 0 0 rg 0 0 120 20 re f q 20 0 0 20 0 0 cm /Im1 Do Q q 20 0 0 20 20 0 cm /Im2 Do Q q 20 0 0 20 40 0 cm /Im3 Do Q " ++
            "q 20 0 0 20 60 0 cm /Im4 Do Q q 20 0 0 20 80 0 cm /Im5 Do Q q 20 0 0 20 100 0 cm /Im6 Do Q",
        .resources = "<</XObject<</Im1 5 0 R/Im2 6 0 R/Im3 7 0 R/Im4 8 0 R/Im5 9 0 R/Im6 10 0 R>>>>",
    }, &.{ objs[0], objs[1], objs[2], objs[3], objs[4], objs[5] }, .{});
    defer r.deinit();
    try testing.expectEqual(0, r.warnings);
    // Every image is drawn over the red background.
    for (0..6) |i| try testing.expect(!std.mem.eql(u8, &r.px(20 * i + 10, 10), &red));
}

test "JPXDecode: JPX colour spaces render like their source picture" {
    const gpa = testing.allocator;
    // Each file is the source picture encoded in a colour space; drawn at
    // one pixel a sample beside one that decodes to the source exactly
    // (h273_gbr.jpx; for the 5-component wavelet transform, p2_mct.j2k).
    const Pair = struct { file: []const u8, ref: []const u8 = "h273_gbr.jpx", w: u32 = 17, h: u32 = 13 };
    const pairs = [_]Pair{
        .{ .file = "ycc601.jpx" },        .{ .file = "ycc601v.jpx" },  .{ .file = "ycc1.jpx" },
        .{ .file = "ypbpr709.jpx" },      .{ .file = "ypbpr50.jpx" },  .{ .file = "cicp709.jpx" },
        .{ .file = "photoycc.jpx" },      .{ .file = "lab_ep.jpx" },   .{ .file = "lab_ct.jpx" },
        .{ .file = "jab.jpx" },           .{ .file = "romm.jpx" },     .{ .file = "esrgb.jpx" },
        .{ .file = "esycc.jpx" },         .{ .file = "scrgb.jpx" },    .{ .file = "h273_ycgco.jpx" },
        .{ .file = "h273_ycgco_re.jpx" }, .{ .file = "h273_cl.jpx" },  .{ .file = "h273_ictcp.jpx" },
        .{ .file = "h273_hlg.jpx" },      .{ .file = "h273_ipt.jpx" }, .{ .file = "h273_p3.jpx" },
        .{ .file = "h273_ydzdx.jpx" },    .{ .file = "cmy.jpx" },      .{ .file = "p2_wmct.j2k", .ref = "p2_mct.j2k", .w = 23, .h = 19 },
    };
    for (pairs) |pr| {
        errdefer std.debug.print("{s}\n", .{pr.file});
        const a = try readJpxFixture(pr.file);
        defer gpa.free(a);
        const b = try readJpxFixture(pr.ref);
        defer gpa.free(b);
        const dict = try std.fmt.allocPrint(gpa, "/Width {d}/Height {d}", .{ pr.w, pr.h });
        defer gpa.free(dict);
        const im1 = try jpxObject(dict, a);
        defer gpa.free(im1);
        const im2 = try jpxObject(dict, b);
        defer gpa.free(im2);
        const media = try std.fmt.allocPrint(gpa, "[0 0 {d} {d}]", .{ 2 * pr.w, pr.h });
        defer gpa.free(media);
        const content = try std.fmt.allocPrint(gpa, "q {d} 0 0 {d} 0 0 cm /Im1 Do Q q {d} 0 0 {d} {d} 0 cm /Im2 Do Q", .{ pr.w, pr.h, pr.w, pr.h, pr.w });
        defer gpa.free(content);
        var r = try renderPdf(.{ .media = media, .content = content, .resources = "<</XObject<</Im1 5 0 R/Im2 6 0 R>>>>" }, &.{ im1, im2 }, .{});
        defer r.deinit();
        try testing.expectEqual(0, r.warnings);
        var max: u32 = 0;
        var sum: u64 = 0;
        for (0..pr.h) |y| for (0..pr.w) |x| {
            const got = r.px(x, y);
            const want = r.px(x + pr.w, y);
            for (0..3) |k| {
                const diff = @abs(@as(i32, got[k]) - want[k]);
                max = @max(max, diff);
                sum += diff;
            }
        };
        // Quantisation in the colour space, magnified where a channel is
        // near 0 and the others bright (see make_jpx_fixtures.py).
        if (max > 24 or sum * 2 > 3 * pr.w * pr.h * 3) {
            std.debug.print("max {d}, total {d}\n", .{ max, sum });
            return error.TestUnexpectedResult;
        }
    }
}

test "axial shading" {
    var r = try renderPdf(.{
        .content = "/S sh",
        .resources = "<</Shading<</S 5 0 R>>>>",
    }, &.{"<</ShadingType 2/ColorSpace/DeviceGray/Coords[0 0 100 0]/Function<</FunctionType 2/Domain[0 1]/C0[0]/C1[1]/N 1>>>>"}, .{});
    defer r.deinit();
    try expectColor(.{ 128, 128, 128 }, r.px(50, 50), 3);
    try expectColor(.{ 5, 5, 5 }, r.px(1, 50), 5);
    try expectColor(.{ 250, 250, 250 }, r.px(98, 50), 5);
}

test "form XObject with matrix and bbox" {
    var r = try renderPdf(.{
        .content = "/F Do",
        .resources = "<</XObject<</F 5 0 R>>>>",
    }, &.{"<</Type/XObject/Subtype/Form/BBox[0 0 10 10]/Matrix[2 0 0 2 10 10]/Length L>>\nstream\n1 0 0 rg 0 0 50 50 re f\nendstream"}, .{});
    defer r.deinit();
    // BBox clips the 50x50 square to 10x10 form units = 20x20 at (10,10).
    try expectColor(red, r.px(20, 80), 0);
    try expectColor(white, r.px(40, 80), 0);
    try expectColor(white, r.px(20, 60), 0);
}

test "type 3 font text" {
    var r = try renderPdf(.{
        .content = "BT /F1 20 Tf 10 10 Td (ab) Tj ET",
        .resources = "<</Font<</F1 5 0 R>>>>",
    }, &.{
        "<</Type/Font/Subtype/Type3/FontBBox[0 0 1000 1000]/FontMatrix[0.001 0 0 0.001 0 0]/CharProcs<</sq 6 0 R>>/Encoding<</Type/Encoding/Differences[97/sq/sq]>>/FirstChar 97/LastChar 98/Widths[1500 1500]>>",
        "<</Length L>>\nstream\n1000 0 0 0 1000 1000 d1 0 0 1000 1000 re f\nendstream",
    }, .{});
    defer r.deinit();
    // First glyph: 20x20 at (10, 10); advance 1.5 em = 30 -> second at x 40.
    try expectColor(black, r.px(20, 80), 0);
    try expectColor(white, r.px(35, 80), 0);
    try expectColor(black, r.px(50, 80), 0);
}

test "optional content hidden when off" {
    var r = try renderPdf(.{
        .content = "/OC /oc1 BDC 1 0 0 rg 0 0 50 50 re f EMC 0 0 1 rg 50 50 50 50 re f",
        .resources = "<</Properties<</oc1 5 0 R>>>>",
    }, &.{"<</Type/OCG/Name(Layer)>>"}, .{});
    defer r.deinit();
    // Not listed in /OCProperties: visible.
    try expectColor(red, r.px(25, 75), 0);
    try expectColor(blue, r.px(75, 25), 0);
}

test "annotation appearance and hidden flag" {
    const objs = [_][]const u8{
        "<</Type/Annot/Subtype/Square/Rect[10 10 30 30]/AP<</N 6 0 R>>>>",
        "<</Type/XObject/Subtype/Form/BBox[0 0 1 1]/Length L>>\nstream\n0 0 1 rg 0 0 1 1 re f\nendstream",
        "<</Type/Annot/Subtype/Square/F 2/Rect[60 60 90 90]/AP<</N 6 0 R>>>>",
    };
    var r = try renderPdf(.{ .content = "", .extra = "/Annots[5 0 R 7 0 R]" }, &objs, .{});
    defer r.deinit();
    try expectColor(blue, r.px(20, 80), 0);
    try expectColor(white, r.px(75, 25), 0);
    var r2 = try renderPdf(.{ .content = "", .extra = "/Annots[5 0 R 7 0 R]" }, &objs, .{ .annotations = false });
    defer r2.deinit();
    try expectColor(white, r2.px(20, 80), 0);
}

test "tiling pattern" {
    var r = try renderPdf(.{
        .content = "/Pattern cs /P scn 0 0 100 100 re f",
        .resources = "<</Pattern<</P 5 0 R>>>>",
    }, &.{"<</PatternType 1/PaintType 1/TilingType 1/BBox[0 0 20 20]/XStep 20/YStep 20/Resources<<>>/Length L>>\nstream\n1 0 0 rg 0 0 10 10 re f\nendstream"}, .{});
    defer r.deinit();
    // Red squares at the bottom-left of each 20x20 cell.
    try expectColor(red, r.px(5, 95), 0);
    try expectColor(white, r.px(15, 95), 0);
    try expectColor(red, r.px(25, 95), 0);
    try expectColor(red, r.px(45, 55), 0);
    try expectColor(white, r.px(45, 45), 0);
}

test "soft mask from luminosity group" {
    var r = try renderPdf(.{
        .content = "/M gs 1 0 0 rg 0 0 100 100 re f",
        .resources = "<</ExtGState<</M<</SMask<</S/Luminosity/G 5 0 R>>>>>>>>",
    }, &.{"<</Type/XObject/Subtype/Form/BBox[0 0 100 100]/Group<</S/Transparency/CS/DeviceGray>>/Length L>>\nstream\n1 g 0 0 50 100 re f\nendstream"}, .{});
    defer r.deinit();
    try expectColor(red, r.px(25, 50), 0);
    try expectColor(white, r.px(75, 50), 0);
}

test "broken content does not crash" {
    const junk = "q q 1 0 0 cm ] >> /X Do BT /Nope 12 Tf (abc) Tj ET 0 0 m 1e308 1e308 l S Q Q Q 3 0 obj BI /W 99999 /H 1 ID x EI f* W n";
    var r = try renderPdf(.{ .content = junk }, &.{}, .{});
    defer r.deinit();
    try expectColor(white, r.px(50, 50), 0);
}

test "forms that draw each other stop at the page's work limit" {
    // The form draws itself 8 times per level: 8^24 runs within the depth
    // limit, each form decoded again every time, before the work limit.
    var r = try renderPdf(.{
        .content = "1 0 0 rg 0 0 50 50 re f /X Do",
        .resources = "<</XObject<</X 5 0 R>>>>",
    }, &.{"<</Type/XObject/Subtype/Form/BBox[0 0 100 100]/Resources<</XObject<</X 5 0 R>>>>/Length L>>\nstream\n0 0 1 rg 60 60 1 1 re f /X Do /X Do /X Do /X Do /X Do /X Do /X Do /X Do\nendstream"}, .{ .max_ops = 20_000 });
    defer r.deinit();
    try testing.expectEqual(@as(usize, 1), r.warnings);
    try expectColor(red, r.px(20, 80), 0);
    try expectColor(blue, r.px(60, 39), 0);
}

test "dash patterns too fine or too long to draw are stroked solid" {
    // A pattern of 0.02 units is far below a pixel at 72 dpi.
    var fine = try renderPdf(.{ .content = "4 w [0.01 0.01] 0 d 10 50 m 90 50 l S" }, &.{}, .{});
    defer fine.deinit();
    try expectColor(black, fine.px(51, 49), 0);
    // Ten million dashes along the path: drawn solid instead, so x = 51,
    // in the gap of the first pattern after x = 50, is painted too.
    var long = try renderPdf(.{ .content = "4 w [1 1] 0 d 10 50 m 10000000 50 l S" }, &.{}, .{});
    defer long.deinit();
    try expectColor(black, long.px(51, 49), 0);
    // An ordinary pattern is still dashed.
    var dashed = try renderPdf(.{ .content = "4 w [10 10] 0 d 10 50 m 90 50 l S" }, &.{}, .{});
    defer dashed.deinit();
    try expectColor(black, dashed.px(15, 49), 0);
    try expectColor(white, dashed.px(25, 49), 0);
}

test "page too large" {
    const gpa = testing.allocator;
    const doc = try makePdf(gpa, .{ .media = "[0 0 14400 14400]", .content = "" }, &.{});
    defer doc.deinit();
    var r = interp.Renderer.init(gpa, doc, .{ .scale = 10 });
    defer r.deinit();
    try testing.expectError(error.PageTooLarge, r.renderPage(0));
}

// ICC colour management

/// A version 2 gray display profile whose kTRC is `curve` (a curv or para
/// element), as a PDF stream object with dictionary entries `dict`.
fn grayProfile(gpa: Allocator, curve: []const u8, dict: []const u8) ![]u8 {
    var p: std.ArrayList(u8) = .empty;
    defer p.deinit(gpa);
    try p.appendNTimes(gpa, 0, 144);
    try p.appendSlice(gpa, curve);
    while (p.items.len % 4 != 0) try p.append(gpa, 0);
    const b = p.items;
    std.mem.writeInt(u32, b[0..4], @intCast(b.len), .big);
    b[8] = 2;
    @memcpy(b[12..24], "mntrGRAYXYZ ");
    @memcpy(b[36..40], "acsp");
    std.mem.writeInt(u32, b[128..132], 1, .big);
    @memcpy(b[132..136], "kTRC");
    std.mem.writeInt(u32, b[136..140], 144, .big);
    std.mem.writeInt(u32, b[140..144], @intCast(curve.len), .big);
    return std.fmt.allocPrint(gpa, "<<{s}/Length L>>\nstream\n{s}\nendstream", .{ dict, b });
}

/// curv gamma 1.8 (u8Fixed8 0x01CD): 0.5 -> Y 0.2865 -> sRGB 146.
const gamma18 = "curv\x00\x00\x00\x00\x00\x00\x00\x01\x01\xcd\x00\x00";
/// para type 2, Y = (X + 0.00024)^1 + 0.04 (a raised black): relative
/// colorimetric with black point compensation draws 0 as black, absolute
/// as Y 0.04 (57).
const raised_black = "para\x00\x00\x00\x00\x00\x02\x00\x00\x00\x01\x00\x00\x00\x01\x00\x00\x00\x00\x00\x10\x00\x00\x0a\x3d";

test "ICCBased colour, broken profile falls back to /Alternate" {
    const gpa = testing.allocator;
    const prof = try grayProfile(gpa, gamma18, "/N 1");
    defer gpa.free(prof);
    var r = try renderPdf(.{
        .content = "/P cs 0.5 sc 0 0 50 100 re f /B cs 1 0 0 sc 50 0 50 100 re f",
        .resources = "<</ColorSpace<</P[/ICCBased 5 0 R]/B[/ICCBased 6 0 R]>>>>",
    }, &.{ prof, "<</N 3/Alternate/DeviceRGB/Length L>>\nstream\nnot a profile\nendstream" }, .{});
    defer r.deinit();
    try expectColor(.{ 146, 146, 146 }, r.px(25, 50), 1);
    try expectColor(red, r.px(75, 50), 0);
}

test "DefaultGray applies to device gray, also in images" {
    const gpa = testing.allocator;
    const prof = try grayProfile(gpa, gamma18, "/N 1");
    defer gpa.free(prof);
    var r = try renderPdf(.{
        .content = "0.5 g 0 0 50 50 re f q 50 0 0 50 50 0 cm BI /W 1 /H 1 /CS /G /BPC 8 ID \x80 EI Q /F Do",
        .resources = "<</ColorSpace<</DefaultGray[/ICCBased 5 0 R]>>/XObject<</F 6 0 R>>>>",
    }, &.{
        prof,
        // A form with resources of its own: its DeviceGray stays plain.
        "<</Type/XObject/Subtype/Form/BBox[0 0 100 100]/Resources<<>>/Length L>>\nstream\n0.5 g 0 50 100 50 re f\nendstream",
    }, .{});
    defer r.deinit();
    try expectColor(.{ 146, 146, 146 }, r.px(25, 75), 1);
    try expectColor(.{ 146, 146, 146 }, r.px(75, 75), 1);
    try expectColor(.{ 128, 128, 128 }, r.px(50, 25), 1);
}

test "output intent profile converts the matching device space" {
    const gpa = testing.allocator;
    const prof = try grayProfile(gpa, gamma18, "/N 1");
    defer gpa.free(prof);
    var r = try renderPdf(.{
        .content = "0.5 g 0 0 50 100 re f 0.5 0.5 0.5 rg 50 0 50 100 re f",
        .extra = "/OutputIntents[<</Type/OutputIntent/S/GTS_PDFA1/DestOutputProfile 5 0 R>>]",
    }, &.{prof}, .{});
    defer r.deinit();
    try expectColor(.{ 146, 146, 146 }, r.px(25, 50), 1);
    try expectColor(.{ 128, 128, 128 }, r.px(75, 50), 0);
}

test "rendering intent from ri, ExtGState /RI and image /Intent" {
    const gpa = testing.allocator;
    const prof = try grayProfile(gpa, raised_black, "/N 1");
    defer gpa.free(prof);
    var r = try renderPdf(.{
        .content = "/P cs 0 sc 0 0 25 50 re f /AbsoluteColorimetric ri 25 0 25 50 re f /R gs 50 0 25 50 re f " ++
            "/A gs 75 0 25 50 re f /RelativeColorimetric ri q 50 0 0 50 0 50 cm /I1 Do Q q 50 0 0 50 50 50 cm /I2 Do Q",
        .resources = "<</ColorSpace<</P[/ICCBased 5 0 R]>>/ExtGState<</R<</RI/RelativeColorimetric>>/A<</RI/AbsoluteColorimetric>>>>/XObject<</I1 6 0 R/I2 7 0 R>>>>",
    }, &.{
        prof,
        "<</Type/XObject/Subtype/Image/Width 1/Height 1/ColorSpace[/ICCBased 5 0 R]/BitsPerComponent 8/Intent/AbsoluteColorimetric/Length L>>\nstream\n\x00\nendstream",
        "<</Type/XObject/Subtype/Image/Width 1/Height 1/ColorSpace[/ICCBased 5 0 R]/BitsPerComponent 8/Length L>>\nstream\n\x00\nendstream",
    }, .{});
    defer r.deinit();
    try expectColor(black, r.px(12, 75), 1);
    try expectColor(.{ 57, 57, 57 }, r.px(37, 75), 1);
    try expectColor(black, r.px(62, 75), 1);
    try expectColor(.{ 57, 57, 57 }, r.px(87, 75), 1);
    try expectColor(.{ 57, 57, 57 }, r.px(25, 25), 1);
    try expectColor(black, r.px(75, 25), 1);
}

// Transparency groups (ISO 32000-2 11)

test "an isolated DeviceCMYK group blends inks" {
    // Multiply of 50% cyan and 50% magenta in a CMYK group is the ink
    // mixture, drawn on the right for comparison; in RGB it is darker.
    var r = try renderPdf(.{
        .content = "/G Do 0.5 0.5 0 0 k 50 0 50 50 re f",
        .resources = "<</XObject<</G 5 0 R>>>>",
    }, &.{"<</Type/XObject/Subtype/Form/BBox[0 0 50 100]/Group<</S/Transparency/CS/DeviceCMYK/I true>>/Resources<</ExtGState<</M<</BM/Multiply>>>>>>/Length L>>\nstream\n0.5 0 0 0 k 0 0 50 100 re f /M gs 0 0.5 0 0 k 0 0 50 100 re f\nendstream"}, .{});
    defer r.deinit();
    try expectColor(r.px(75, 75), r.px(25, 75), 2);
}

test "non-isolated groups blend with the page and ignore their /CS" {
    const group = "/Resources<</ExtGState<</M<</BM/Multiply>>>>>>/Length L>>\nstream\n/M gs 1 0 0 rg 0 0 100 100 re f\nendstream";
    var r = try renderPdf(.{
        .content = "0 0 1 rg 0 0 100 100 re f /N Do /I Do",
        .resources = "<</XObject<</N 5 0 R/I 6 0 R>>>>",
    }, &.{
        "<</Type/XObject/Subtype/Form/BBox[0 0 50 100]/Group<</S/Transparency/CS/DeviceCMYK>>" ++ group,
        "<</Type/XObject/Subtype/Form/BBox[50 0 100 100]/Group<</S/Transparency/I true>>" ++ group,
    }, .{});
    defer r.deinit();
    // Red multiplied with the blue page is black; isolated, red stays red.
    try expectColor(black, r.px(25, 50), 1);
    try expectColor(red, r.px(75, 50), 1);
}

test "a non-isolated group drawn with alpha loses its backdrop" {
    // Multiply inside, ca 0.5 outside: half of red-times-blue (black) over
    // the blue page.
    var r = try renderPdf(.{
        .content = "0 0 1 rg 0 0 100 100 re f /A gs /N Do",
        .resources = "<</XObject<</N 5 0 R>>/ExtGState<</A<</ca 0.5>>>>>>",
    }, &.{"<</Type/XObject/Subtype/Form/BBox[0 0 100 100]/Group<</S/Transparency>>/Resources<</ExtGState<</M<</BM/Multiply>>>>>>/Length L>>\nstream\n/M gs 1 0 0 rg 0 0 100 100 re f\nendstream"}, .{});
    defer r.deinit();
    try expectColor(.{ 0, 0, 128 }, r.px(50, 50), 1);
}

test "knockout groups, the alpha source flag and fill-and-stroke knockout" {
    var r = try renderPdf(.{
        .content = "/K Do /S Do /A gs 1 0 0 rg 0 0 1 RG 10 w 10 60 30 30 re B",
        .resources = "<</XObject<</K 5 0 R/S 6 0 R>>/ExtGState<</A<</ca 0.5/CA 0.5>>>>>>",
    }, &.{
        // Two red-then-blue fills at ca 0.5: the blue knocks the red out.
        "<</Type/XObject/Subtype/Form/BBox[0 0 50 50]/Group<</S/Transparency/K true>>/Resources<</ExtGState<</A<</ca 0.5>>>>>>/Length L>>\nstream\n/A gs 1 0 0 rg 0 0 50 50 re f 0 0 1 rg 0 0 50 50 re f\nendstream",
        // AIS: the 50% constant is shape: half of the red is knocked out
        // and the blue is opaque where it lands.
        "<</Type/XObject/Subtype/Form/BBox[50 0 100 50]/Group<</S/Transparency/K true>>/Resources<</ExtGState<</S<</ca 0.5/AIS true>>>>>>/Length L>>\nstream\n1 0 0 rg 50 0 50 50 re f /S gs 0 0 1 rg 50 0 50 50 re f\nendstream",
    }, .{});
    defer r.deinit();
    try expectColor(.{ 127, 127, 255 }, r.px(25, 75), 1);
    try expectColor(.{ 127, 0, 128 }, r.px(75, 75), 1);
    // B with ca/CA 0.5: the fill inside, and where the stroke covers the
    // fill blue alone.
    try expectColor(.{ 255, 127, 127 }, r.px(25, 25), 1);
    try expectColor(.{ 127, 127, 255 }, r.px(25, 10), 1);
}

test "text objects are knockout groups unless /TK is false" {
    const font = "<</Type/Font/Subtype/Type3/FontBBox[0 0 1000 1000]/FontMatrix[0.001 0 0 0.001 0 0]/CharProcs<</sq 6 0 R>>/Encoding<</Type/Encoding/Differences[97/sq]>>/FirstChar 97/LastChar 97/Widths[1000]>>";
    var r = try renderPdf(.{
        // Two overlapping squares (advance 10 of 20) at ca 0.5.
        .content = "/On gs 0 0 1 rg BT /F1 20 Tf -10 Tc 10 60 Td (aa) Tj ET /Off gs BT /F1 20 Tf -10 Tc 10 10 Td (aa) Tj ET",
        .resources = "<</Font<</F1 5 0 R>>/ExtGState<</On<</ca 0.5>>/Off<</ca 0.5/TK false>>>>>>",
    }, &.{ font, "<</Length L>>\nstream\n1000 0 0 0 1000 1000 d1 0 0 1000 1000 re f\nendstream" }, .{});
    defer r.deinit();
    try expectColor(.{ 127, 127, 255 }, r.px(25, 30), 1);
    try expectColor(.{ 63, 63, 255 }, r.px(25, 80), 1);
}

test "a DeviceCMYK page group composites in CMYK" {
    // ca 0.5 of CMYK red over the page: half the ink, as drawn on the
    // right (the page uses transparency, so its /Group applies).
    var r = try renderPdf(.{
        .content = "/A gs 0 1 1 0 k 0 0 50 100 re f /O gs 0 0.5 0.5 0 k 50 0 50 100 re f",
        .resources = "<</ExtGState<</A<</ca 0.5>>/O<</ca 1>>>>>>",
        .extra = "/Group<</S/Transparency/CS/DeviceCMYK>>",
    }, &.{}, .{});
    defer r.deinit();
    try expectColor(r.px(75, 50), r.px(25, 50), 2);
}

test "the page group is isolated: blend modes over the empty page" {
    var r = try renderPdf(.{
        .content = "/D gs 1 1 1 rg 0 0 100 100 re f",
        .resources = "<</ExtGState<</D<</BM/Difference>>>>>>",
    }, &.{}, .{});
    defer r.deinit();
    try expectColor(white, r.px(50, 50), 0);
}

test "soft masks: luminosity in the group's space, /BC and /TR outside the group" {
    var r = try renderPdf(.{
        .content = "/M gs 1 0 0 rg 0 0 100 100 re f /T gs 0 0 1 rg 0 0 100 100 re f",
        .resources = "<</ExtGState<</M<</SMask<</S/Luminosity/G 5 0 R/BC[0 0 0 0]>>>>/T<</SMask<</S/Luminosity/G 6 0 R/TR 7 0 R>>>>>>>>",
    }, &.{
        // 50% black ink in a CMYK group: luminosity 0.5; outside the
        // group's box BC (no ink) gives 1.
        "<</Type/XObject/Subtype/Form/BBox[0 50 50 100]/Group<</S/Transparency/CS/DeviceCMYK>>/Length L>>\nstream\n0 0 0 0.5 k 0 50 50 50 re f\nendstream",
        // A gray group, transfer function 1 - x: inside 1 - 1 = 0, outside
        // the default black backdrop gives 1 - 0 = 1.
        "<</Type/XObject/Subtype/Form/BBox[50 0 100 50]/Group<</S/Transparency/CS/DeviceGray>>/Length L>>\nstream\n1 g 50 0 50 50 re f\nendstream",
        "<</FunctionType 2/Domain[0 1]/C0[1]/C1[0]/N 1>>",
    }, .{});
    defer r.deinit();
    // Top left: red at 0.5 over white, then blue at full (outside the
    // second group's box).
    try expectColor(blue, r.px(25, 25), 1);
    // Bottom right: red outside the first group (BC: 1), blue masked out.
    try expectColor(red, r.px(75, 75), 1);
}

test "luminosity of a DeviceCMYK mask group with ink" {
    var r = try renderPdf(.{
        .content = "/M gs 0 0 0 rg 0 0 100 100 re f",
        .resources = "<</ExtGState<</M<</SMask<</S/Luminosity/G 5 0 R/BC[0 0 0 0]>>>>>>>>",
    }, &.{"<</Type/XObject/Subtype/Form/BBox[0 0 100 100]/Group<</S/Transparency/CS/DeviceCMYK>>/Length L>>\nstream\n0 0 0 0.5 k 0 0 100 100 re f\nendstream"}, .{});
    defer r.deinit();
    try expectColor(.{ 127, 127, 127 }, r.px(50, 50), 1);
}

test "a page stops drawing once its drawing work is spent" {
    // Full-page fills, each a page of pixels: the budget (at least 64
    // units per page pixel) runs out after some 64 of them.
    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(testing.allocator);
    for (0..100) |_| try content.appendSlice(testing.allocator, "0 0 100 100 re f\n");
    try content.appendSlice(testing.allocator, "1 0 0 rg 0 0 100 100 re f\n");
    var r = try renderPdf(.{ .content = content.items }, &.{}, .{ .max_work = 1 });
    defer r.deinit();
    try testing.expectEqual(@as(usize, 1), r.warnings);
    try expectColor(black, r.px(50, 50), 0);
    // The default budget draws it all.
    var full = try renderPdf(.{ .content = content.items }, &.{}, .{});
    defer full.deinit();
    try testing.expectEqual(@as(usize, 0), full.warnings);
    try expectColor(red, full.px(50, 50), 0);
    // A render cancelled (here before it starts) draws nothing more.
    var cancel: std.atomic.Value(bool) = .init(true);
    var none = try renderPdf(.{ .content = content.items }, &.{}, .{ .cancel = &cancel });
    defer none.deinit();
    try testing.expectEqual(@as(usize, 1), none.warnings);
    try expectColor(white, none.px(50, 50), 0);
}

test "a function-based shading pays for its function at every pixel" {
    // A PostScript function of some 20000 instructions, over 10000 pixels.
    var prog: std.ArrayList(u8) = .empty;
    defer prog.deinit(testing.allocator);
    try prog.appendSlice(testing.allocator, "{ pop ");
    for (0..10_000) |_| try prog.appendSlice(testing.allocator, "0 add ");
    try prog.appendSlice(testing.allocator, "}");
    const func = try std.fmt.allocPrint(testing.allocator, "<</FunctionType 4/Domain[0 100 0 100]/Range[0 1]/Length L>>\nstream\n{s}\nendstream", .{prog.items});
    defer testing.allocator.free(func);
    var r = try renderPdf(.{
        .content = "/Sh sh",
        .resources = "<</Shading<</Sh 5 0 R>>>>",
    }, &.{ "<</ShadingType 1/ColorSpace/DeviceGray/Domain[0 100 0 100]/Function 6 0 R>>", func }, .{ .max_work = 1 });
    defer r.deinit();
    try testing.expectEqual(@as(usize, 1), r.warnings);
    // Rows are painted from the top: the bottom of the page is not.
    try expectColor(white, r.px(50, 99), 0);
}

test "optional content expressions shared at many levels are evaluated once" {
    // Fifteen levels of [/And next next next next next next]: 6^15
    // evaluations without remembering shared arrays.
    const gpa = testing.allocator;
    var objs: std.ArrayList([]const u8) = .empty;
    defer {
        for (objs.items[1..]) |o| gpa.free(o);
        objs.deinit(gpa);
    }
    try objs.append(gpa, "<</Type/OCMD/VE 6 0 R>>");
    for (0..15) |lvl| {
        var o: std.ArrayList(u8) = .empty;
        try o.appendSlice(gpa, "[/And");
        for (0..6) |_| {
            if (lvl == 14) try o.appendSlice(gpa, " [/And]") else try o.print(gpa, " {d} 0 R", .{7 + lvl});
        }
        try o.appendSlice(gpa, "]");
        try objs.append(gpa, try o.toOwnedSlice(gpa));
    }
    var r = try renderPdf(.{
        .content = "/OC /P1 BDC 0 0 100 100 re f EMC",
        .resources = "<</Properties<</P1 5 0 R>>>>",
    }, objs.items, .{});
    defer r.deinit();
    try expectColor(black, r.px(50, 50), 0);
}

test "shadings, sampled functions and images used again are loaded once" {
    const gpa = testing.allocator;
    const doc = try makePdf(gpa, .{
        .content = "/Sh sh /Sh sh /Sh sh q 50 0 0 50 0 0 cm /Im Do /Im Do /Im Do /Im Do Q",
        .resources = "<</Shading<</Sh 5 0 R>>/XObject<</Im 7 0 R>>>>",
    }, &.{
        "<</ShadingType 2/ColorSpace/DeviceGray/Coords[0 0 100 0]/Function 6 0 R>>",
        "<</FunctionType 0/Domain[0 1]/Range[0 1]/Size[2]/BitsPerSample 8/Length L>>\nstream\n\x00\xff\nendstream",
        "<</Type/XObject/Subtype/Image/Width 2/Height 2/ColorSpace/DeviceGray/BitsPerComponent 8/Length L>>\nstream\n\x00\x40\x80\xc0\nendstream",
    });
    defer doc.deinit();
    var r = interp.Renderer.init(gpa, doc, .{});
    defer r.deinit();
    var bm = try r.renderPage(0);
    defer bm.deinit(gpa);
    try testing.expectEqual(@as(usize, 1), r.stats.shadings_loaded);
    // Decoded a second time before it is kept.
    try testing.expectEqual(@as(usize, 2), r.stats.images_decoded);
    try testing.expectEqual(@as(usize, 1), r.funcs.map.count());
}
