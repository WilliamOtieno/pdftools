//! PDF page rendering (rasterization to RGB(A) pixels).
const std = @import("std");

pub const geom = @import("geom.zig");
pub const raster = @import("raster.zig");
pub const stroke = @import("stroke.zig");
pub const canvas = @import("canvas.zig");
pub const png = @import("png.zig");
pub const function = @import("function.zig");
pub const color = @import("color.zig");

test {
    _ = geom;
    _ = raster;
    _ = stroke;
    _ = canvas;
    _ = png;
    _ = function;
    _ = color;
}
