//! Static files of the web UI, embedded into the binary.

const std = @import("std");

pub const Asset = struct {
    path: []const u8,
    mime: []const u8,
    data: []const u8,
    /// Versioned third-party files that may be cached by the browser.
    immutable: bool = false,
};

const js = "text/javascript; charset=utf-8";

const ui_files = [_]struct { []const u8, []const u8 }{
    .{ "index.html", "text/html; charset=utf-8" },
    .{ "docs.html", "text/html; charset=utf-8" },
    .{ "app.css", "text/css; charset=utf-8" },
    .{ "docs.css", "text/css; charset=utf-8" },
    .{ "favicon.svg", "image/svg+xml" },
    .{ "js/app.js", js },
    .{ "js/api.js", js },
    .{ "js/util.js", js },
    .{ "js/viewer.js", js },
    .{ "js/thumbs.js", js },
    .{ "js/tools.js", js },
    .{ "js/content.js", js },
    .{ "js/panels.js", js },
    .{ "js/signatures.js", js },
    .{ "js/sigreport.js", js },
    .{ "js/dialogs.js", js },
    .{ "js/formevents.js", js },
    .{ "js/docs.js", js },
    .{ "js/theme.js", js },
    .{ "js/theme-boot.js", js },
    .{ "js/viewerevents.js", js },
    .{ "js/xfaevents.js", js },
    .{ "js/xfaview.js", js },
};

const pdfjs_files = [_]struct { []const u8, []const u8 }{
    .{ "pdf.min.mjs", js },
    .{ "pdf.worker.min.mjs", js },
    .{ "LICENSE", "text/plain; charset=utf-8" },
};

const std_fonts = [_][]const u8{
    "FoxitDingbats.pfb",         "FoxitFixed.pfb",             "FoxitFixedBold.pfb",      "FoxitFixedBoldItalic.pfb",
    "FoxitFixedItalic.pfb",      "FoxitSerif.pfb",             "FoxitSerifBold.pfb",      "FoxitSerifBoldItalic.pfb",
    "FoxitSerifItalic.pfb",      "FoxitSymbol.pfb",            "LiberationSans-Bold.ttf", "LiberationSans-BoldItalic.ttf",
    "LiberationSans-Italic.ttf", "LiberationSans-Regular.ttf", "LICENSE_FOXIT",           "LICENSE_LIBERATION",
};

fn fontMime(name: []const u8) []const u8 {
    if (std.mem.endsWith(u8, name, ".ttf")) return "font/ttf";
    if (std.mem.endsWith(u8, name, ".pfb")) return "application/octet-stream";
    return "text/plain; charset=utf-8";
}

pub const all: [ui_files.len + pdfjs_files.len + std_fonts.len]Asset = blk: {
    var out: [ui_files.len + pdfjs_files.len + std_fonts.len]Asset = undefined;
    var i: usize = 0;
    for (ui_files) |f| {
        out[i] = .{ .path = "/" ++ f[0], .mime = f[1], .data = @embedFile("assets/" ++ f[0]) };
        i += 1;
    }
    for (pdfjs_files) |f| {
        out[i] = .{ .path = "/pdfjs/" ++ f[0], .mime = f[1], .data = @embedFile("assets/pdfjs/" ++ f[0]), .immutable = true };
        i += 1;
    }
    for (std_fonts) |name| {
        out[i] = .{
            .path = "/pdfjs/standard_fonts/" ++ name,
            .mime = fontMime(name),
            .data = @embedFile("assets/pdfjs/standard_fonts/" ++ name),
            .immutable = true,
        };
        i += 1;
    }
    break :blk out;
};

pub fn find(path: []const u8) ?*const Asset {
    const p = if (std.mem.eql(u8, path, "/"))
        "/index.html"
    else if (std.mem.eql(u8, path, "/docs") or std.mem.eql(u8, path, "/docs/"))
        "/docs.html"
    else
        path;
    for (&all) |*a| {
        if (std.mem.eql(u8, a.path, p)) return a;
    }
    return null;
}

test find {
    try std.testing.expect(find("/") != null);
    try std.testing.expectEqualStrings("/docs.html", find("/docs").?.path);
    try std.testing.expect(find("/pdfjs/pdf.min.mjs") != null);
    try std.testing.expect(find("/nope") == null);
}

/// The PDF.js standard fonts, used by the renderer in place of fonts a PDF
/// does not embed.
pub fn renderFonts() @import("pdf").render.StdFonts {
    // Called at comptime: each lookup compares every asset path.
    @setEvalBranchQuota(100_000);
    const f = struct {
        fn get(comptime name: []const u8) []const u8 {
            @setEvalBranchQuota(20_000);
            return (find("/pdfjs/standard_fonts/" ++ name) orelse return "").data;
        }
    }.get;
    return .{
        .serif = .{ f("FoxitSerif.pfb"), f("FoxitSerifBold.pfb"), f("FoxitSerifItalic.pfb"), f("FoxitSerifBoldItalic.pfb") },
        .fixed = .{ f("FoxitFixed.pfb"), f("FoxitFixedBold.pfb"), f("FoxitFixedItalic.pfb"), f("FoxitFixedBoldItalic.pfb") },
        .sans = .{ f("LiberationSans-Regular.ttf"), f("LiberationSans-Bold.ttf"), f("LiberationSans-Italic.ttf"), f("LiberationSans-BoldItalic.ttf") },
        .symbol = f("FoxitSymbol.pfb"),
        .dingbats = f("FoxitDingbats.pfb"),
    };
}
