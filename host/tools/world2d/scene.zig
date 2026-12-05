//! What a scene of the 2D world demo (`world2d-demo.zig`) provides. One file per feature in `tools/world2d/`, listed in
//! `scenes` in the demo; a scene needs only this contract, so features added later do not touch each other's files.
const std = @import("std");
const host = @import("gk_host");
const gpu = host.gpu;
const draw = host.ui.draw;

pub const Color = draw.Color;
pub const Rect = draw.Rect;

/// The world commands of a scene, filled by `Scene.draw`.
pub const Canvas = struct {
    worlds: []gpu.World,
    len: usize = 0,

    pub fn add(c: *Canvas, command: gpu.World) void {
        std.debug.assert(c.len < c.worlds.len);
        c.worlds[c.len] = command;
        c.len += 1;
    }

    pub fn shape(c: *Canvas, s: gpu.Shape) void {
        c.add(.{ .shape = s });
    }

    pub fn solid(c: *Canvas, dst: Rect, tint: Color) void {
        c.add(.{ .solid = .{ .dst = dst, .tint = tint } });
    }
};

/// One panel of the picture: where it is, and how big one art pixel is. The demo draws each scene twice, smooth then pixel.
pub const Look = struct {
    area: Rect,
    /// Target pixels per art pixel (1 or 2.5). A scene sizes everything in multiples of it.
    unit: f32,
    /// The pixel look: shapes get `pixel = unit`. Smooth otherwise.
    pixel: bool,
};

/// The rendered target, read back.
pub const Image = struct {
    rgba: []const u8,
    width: usize,

    pub fn at(image: Image, x: usize, y: usize) [4]u8 {
        return image.rgba[(y * image.width + x) * 4 ..][0..4].*;
    }
};

pub const Scene = struct {
    name: []const u8,
    /// Opts the drawer in to what the scene draws (`Drawer.enableShapes`).
    enable: *const fn (*gpu.Drawer) anyerror!void,
    draw: *const fn (*Canvas, Look) void,
    /// Asserts the pixels of one panel of a rendered picture. Reports a failure by returning an error.
    check: *const fn (Image, Look) anyerror!void,
};
