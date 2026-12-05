//! What every scene of the world 2D demo shares: the drawer, where pictures go and how a scene renders one.
const std = @import("std");
const host = @import("gk_host");
const gpu = host.gpu;
const ui = host.ui;

pub const Color = ui.draw.Color;

pub const Rig = struct {
    a: std.mem.Allocator,
    device: gpu.Device,
    drawer: *gpu.Drawer,
    out_dir: []const u8,
    io: std.Io,
    /// Render and assert, write no pictures.
    check_only: bool,

    /// Draws `world` into a `size` target, reads the pixels into `pixels` (`size[0] * size[1] * 4` bytes, RGBA) and, unless
    /// only checking, writes `NAME.png` into the output folder.
    pub fn render(r: Rig, name: []const u8, size: [2]u32, clear: Color, world: []const gpu.World, pixels: []u8) !void {
        var target = try gpu.Offscreen.init(r.device, size[0], size[1]);
        defer target.deinit();
        _ = try r.drawer.render(target, .{ .clear = clear, .layers = &.{.{ .world = world }} });
        try target.readRgba(pixels);
        if (r.check_only) return;
        try std.Io.Dir.cwd().createDirPath(r.io, r.out_dir);
        const path = try std.fmt.allocPrintSentinel(r.a, "{s}/{s}.png", .{ r.out_dir, name }, 0);
        defer r.a.free(path);
        try target.writePng(r.a, path);
        std.debug.print("world2d-demo: {s}\n", .{path});
    }

    /// The pixel at (`x`, `y`) of an RGBA buffer `width` pixels wide.
    pub fn pixelAt(pixels: []const u8, width: u32, x: usize, y: usize) [3]u8 {
        return pixels[(y * width + x) * 4 ..][0..3].*;
    }

    /// Whether a pixel is within a couple of levels of a colour.
    pub fn near(got: [3]u8, want: Color) bool {
        const w = [3]u8{ want.r, want.g, want.b };
        for (got, w) |g, e| if (@abs(@as(i16, g) - @as(i16, e)) > 2) return false;
        return true;
    }
};
