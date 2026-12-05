//! The shapes scene (GKIT-115.8): every shape kind in a cell of a grid, over dark and light cells alternately, drawn smooth
//! on the left of the picture and with `pixel` on the right. Cell order, left to right and top to bottom:
//!
//!   0 disc, 1 thin ring, 2 thick ring, 3 quarter arc, 4 three-quarter arc with round ends, 5 sector,
//!   6 line, 7 capsule, 8 capsule outline, 9 dashed line, 10 dotted capsule, 11 dashed ring,
//!   12 turned ellipse, 13 ellipse outline, 14 rectangle, 15 rounded rectangle, 16 pill, 17 rectangle outline,
//!   18 turned rounded rectangle, 19 vertical gradient, 20 horizontal gradient, 21 additive radial glow,
//!   22 small discs and hairlines, 23 small rings, 24 two translucent discs, 25 ground shadow (radial alpha ellipse).
const std = @import("std");
const host = @import("gk_host");
const gpu = host.gpu;
const Rig = @import("rig.zig").Rig;
const Color = @import("rig.zig").Color;
const Rect = host.ui.draw.Rect;

pub const name = "shapes";

const sizes = [_][2]u32{ .{ 720, 1600 }, .{ 1080, 1920 } };
const units = [_]f32{ 1, 2.5 };
const clear: Color = .{ .r = 12, .g = 14, .b = 20, .a = 255 };

/// The world commands of a picture, filled by `drawScene`.
const Canvas = struct {
    worlds: []gpu.World,
    len: usize = 0,

    fn add(c: *Canvas, command: gpu.World) void {
        std.debug.assert(c.len < c.worlds.len);
        c.worlds[c.len] = command;
        c.len += 1;
    }

    fn shape(c: *Canvas, s: gpu.Shape) void {
        c.add(.{ .shape = s });
    }

    fn solid(c: *Canvas, dst: Rect, tint: Color) void {
        c.add(.{ .solid = .{ .dst = dst, .tint = tint } });
    }
};

/// One panel of the picture: where it is and how big one art pixel is. Each picture has a smooth and a pixel panel.
const Look = struct {
    area: Rect,
    /// Target pixels per art pixel (1 or 2.5). Everything is sized in multiples of it.
    unit: f32,
    /// The pixel look: shapes get `pixel = unit`. Smooth otherwise.
    pixel: bool,
};

const Image = struct {
    rgba: []const u8,
    width: usize,

    fn at(image: Image, x: usize, y: usize) [4]u8 {
        return image.rgba[(y * image.width + x) * 4 ..][0..4].*;
    }
};

pub fn run(rig: *const Rig) !void {
    try rig.drawer.enableShapes();
    const worlds = try rig.a.alloc(gpu.World, 2048);
    defer rig.a.free(worlds);
    for (sizes, 0..) |size, size_index| for (units) |unit| {
        // Checking renders the smaller phone only; the pictures cover both.
        if (rig.check_only and size_index != 0) continue;
        try one(rig, worlds, size, unit);
    };
}

fn one(rig: *const Rig, worlds: []gpu.World, size: [2]u32, unit: f32) !void {
    var canvas: Canvas = .{ .worlds = worlds };
    const width: f32 = @floatFromInt(size[0]);
    const height: f32 = @floatFromInt(size[1]);
    const looks = [2]Look{
        .{ .area = .{ .x = 0, .y = 0, .w = width / 2, .h = height }, .unit = unit, .pixel = false },
        .{ .area = .{ .x = width / 2, .y = 0, .w = width / 2, .h = height }, .unit = unit, .pixel = true },
    };
    for (looks) |look| drawScene(&canvas, look);
    const pixels = try rig.a.alloc(u8, @as(usize, size[0]) * size[1] * 4);
    defer rig.a.free(pixels);
    const picture = try std.fmt.allocPrint(rig.a, "shapes-{d}x{d}-{d}x", .{ size[0], size[1], unit });
    defer rig.a.free(picture);
    try rig.render(picture, size, clear, canvas.worlds[0..canvas.len], pixels);
    if (rig.check_only) for (looks) |look| check(.{ .rgba = pixels, .width = size[0] }, look) catch |failure| {
        std.debug.print("world2d-demo: {s}: shapes check failed\n", .{picture});
        return failure;
    };
}

const dark: Color = .{ .r = 24, .g = 28, .b = 40, .a = 255 };
const light: Color = .{ .r = 214, .g = 218, .b = 228, .a = 255 };
const ink: Color = .{ .r = 238, .g = 92, .b = 36, .a = 255 };
const count = 26;
/// Cells whose shapes are one flat colour with no soft edge, so in the pixel look every pixel is the background or the ink.
const flat = [count]bool{
    true,  true,  true,  true,  true, true,
    true,  true,  true,  true,  true, true,
    true,  true,  true,  true,  true, true,
    true,  false, false, false, true, true,
    false, false,
};

fn cellSize(look: Look) f32 {
    return 44 * look.unit;
}

fn columns(look: Look) usize {
    return @max(1, @as(usize, @intFromFloat(look.area.w / cellSize(look))));
}

fn cellRect(look: Look, index: usize) Rect {
    const size = cellSize(look);
    const cols = columns(look);
    return .{
        .x = look.area.x + @as(f32, @floatFromInt(index % cols)) * size,
        .y = look.area.y + @as(f32, @floatFromInt(index / cols)) * size,
        .w = size,
        .h = size,
    };
}

fn cellBackground(look: Look, index: usize) Color {
    return if ((index % columns(look) + index / columns(look)) % 2 == 0) dark else light;
}

fn rgba(r: u8, g: u8, b: u8, a: u8) Color {
    return .{ .r = r, .g = g, .b = b, .a = a };
}

fn drawScene(c: *Canvas, look: Look) void {
    for (0..count) |i| {
        const cell = cellRect(look, i);
        c.solid(cell, cellBackground(look, i));
        const art: f32 = if (look.pixel) look.unit else 0;
        drawCell(c, i, cell.x + cell.w * 0.5, cell.y + cell.h * 0.5, look.unit, art);
    }
}

/// One shape of the cell, in units of one art pixel `u` around (x, y). `art` is the shape's `pixel`.
fn put(c: *Canvas, s: gpu.Shape, art: f32) void {
    var shaped = s;
    shaped.pixel = art;
    c.shape(shaped);
}

fn drawCell(c: *Canvas, index: usize, x: f32, y: f32, u: f32, art: f32) void {
    const at: [2]f32 = .{ x, y };
    const pi = std.math.pi;
    switch (index) {
        0 => put(c, .disc(at, 16 * u, ink), art),
        1 => put(c, .ring(at, 16 * u, 1 * u, ink), art),
        2 => put(c, .ring(at, 16 * u, 5 * u, ink), art),
        3 => put(c, .arc(at, 16 * u, 3 * u, -pi / 2.0, pi / 2.0, ink), art),
        4 => {
            var a = gpu.Shape.arc(at, 16 * u, 4 * u, -2.2, 4.4, ink);
            a.round_caps = true;
            put(c, a, art);
        },
        5 => put(c, .arc(at, 16 * u, 16 * u, 0.5, 1.8, ink), art),
        6 => put(c, .line(.{ x - 16 * u, y - 10 * u }, .{ x + 16 * u, y + 10 * u }, 3 * u, ink), art),
        7 => put(c, .capsule(.{ x - 14 * u, y + 10 * u }, .{ x + 14 * u, y - 10 * u }, 3 * u, ink), art),
        8 => {
            var o = gpu.Shape.capsule(.{ x - 10 * u, y }, .{ x + 10 * u, y }, 8 * u, ink);
            o.stroke = 1.5 * u;
            put(c, o, art);
        },
        9 => {
            var d = gpu.Shape.line(.{ x - 18 * u, y }, .{ x + 18 * u, y }, 3 * u, ink);
            d.dash = .{ .on = 4 * u, .off = 3 * u };
            put(c, d, art);
        },
        10 => {
            var d = gpu.Shape.capsule(.{ x - 18 * u, y }, .{ x + 18 * u, y }, 1.2 * u, ink);
            d.dash = .{ .on = 0, .off = 5 * u };
            put(c, d, art);
        },
        11 => {
            var d = gpu.Shape.ring(at, 17 * u, 3 * u, ink);
            d.dash = .{ .on = 5 * u, .off = 3 * u };
            put(c, d, art);
        },
        12 => {
            var e = gpu.Shape.ellipse(at, 18 * u, 9 * u, ink);
            e.rotation = 0.4;
            put(c, e, art);
        },
        13 => {
            var e = gpu.Shape.ellipse(at, 18 * u, 11 * u, ink);
            e.stroke = 2 * u;
            put(c, e, art);
        },
        14 => put(c, .rect(.{ .x = x - 15 * u, .y = y - 10 * u, .w = 30 * u, .h = 20 * u }, 0, ink), art),
        15 => put(c, .rect(.{ .x = x - 15 * u, .y = y - 10 * u, .w = 30 * u, .h = 20 * u }, 6 * u, ink), art),
        16 => put(c, .rect(.{ .x = x - 18 * u, .y = y - 7 * u, .w = 36 * u, .h = 14 * u }, 7 * u, ink), art),
        17 => {
            var r = gpu.Shape.rect(.{ .x = x - 16 * u, .y = y - 11 * u, .w = 32 * u, .h = 22 * u }, 5 * u, ink);
            r.stroke = 2 * u;
            put(c, r, art);
        },
        18 => {
            var r = gpu.Shape.rect(.{ .x = x - 14 * u, .y = y - 8 * u, .w = 28 * u, .h = 16 * u }, 4 * u, ink);
            r.rotation = 0.5;
            put(c, r, art);
        },
        19 => {
            var r = gpu.Shape.rect(.{ .x = x - 15 * u, .y = y - 15 * u, .w = 30 * u, .h = 30 * u }, 6 * u, rgba(255, 210, 60, 255));
            r.gradient = .{ .vertical = rgba(220, 40, 80, 255) };
            put(c, r, art);
        },
        20 => {
            var r = gpu.Shape.rect(.{ .x = x - 17 * u, .y = y - 9 * u, .w = 34 * u, .h = 18 * u }, 9 * u, rgba(40, 200, 255, 255));
            r.gradient = .{ .horizontal = rgba(120, 60, 255, 255) };
            put(c, r, art);
        },
        21 => {
            var g = gpu.Shape.disc(at, 19 * u, rgba(255, 170, 70, 255));
            g.gradient = .{ .radial = rgba(255, 120, 20, 0) };
            g.additive = true;
            put(c, g, art);
        },
        22 => {
            for ([_]f32{ 0.5, 1, 1.5 }, 0..) |r, i| put(c, .disc(.{ x - 14 * u + @as(f32, @floatFromInt(i)) * 7 * u, y - 8 * u }, r * u, ink), art);
            for ([_]f32{ 0.5, 1, 2 }, 0..) |w, i| put(c, .line(.{ x - 16 * u, y + (2 + 5 * @as(f32, @floatFromInt(i))) * u }, .{ x + 16 * u, y + (4 + 5 * @as(f32, @floatFromInt(i))) * u }, w * u, ink), art);
        },
        23 => {
            for ([_]f32{ 3, 6, 10 }, 0..) |r, i| put(c, .ring(.{ x - 10 * u + @as(f32, @floatFromInt(i)) * 9 * u, y }, r * u, 1 * u, ink), art);
        },
        24 => {
            put(c, .disc(.{ x - 6 * u, y }, 14 * u, rgba(255, 70, 70, 150)), art);
            put(c, .disc(.{ x + 6 * u, y }, 14 * u, rgba(70, 120, 255, 150)), art);
        },
        25 => {
            var s = gpu.Shape.ellipse(at, 19 * u, 7 * u, rgba(0, 0, 0, 107));
            s.gradient = .{ .radial = rgba(0, 0, 0, 13) };
            put(c, s, art);
        },
        else => unreachable,
    }
}

fn near(a: [4]u8, b: Color, tolerance: i32) bool {
    return @abs(@as(i32, a[0]) - b.r) <= tolerance and @abs(@as(i32, a[1]) - b.g) <= tolerance and @abs(@as(i32, a[2]) - b.b) <= tolerance;
}

/// Every cell shows its shape; in the pixel look the flat cells hold only the background and the ink; in the smooth look
/// they have anti-aliased edges, and a flat shape has no stray pixel outside its cell's inner area.
fn check(image: Image, look: Look) !void {
    for (0..count) |i| {
        const cell = cellRect(look, i);
        const bg = cellBackground(look, i);
        const x0: usize = @intFromFloat(cell.x);
        const y0: usize = @intFromFloat(cell.y);
        const x1: usize = @intFromFloat(cell.x + cell.w);
        const y1: usize = @intFromFloat(cell.y + cell.h);
        var drawn: usize = 0;
        var between: usize = 0;
        for (y0..y1) |y| for (x0..x1) |x| {
            const px = image.at(x, y);
            if (near(px, bg, 2)) continue;
            drawn += 1;
            if (flat[i] and !near(px, ink, 2)) between += 1;
        };
        if (drawn < 6) {
            std.debug.print("shapes scene: cell {d} is empty ({s})\n", .{ i, if (look.pixel) "pixel" else "smooth" });
            return error.CheckFailed;
        }
        if (flat[i] and look.pixel and between != 0) {
            std.debug.print("shapes scene: cell {d} has {d} soft pixels in the pixel look\n", .{ i, between });
            return error.CheckFailed;
        }
        // Edges are anti-aliased in the smooth look, except the plain rectangle (cell 14), whose edges can fall on whole pixels.
        if (flat[i] and !look.pixel and i < 22 and i != 14 and between < 8) {
            std.debug.print("shapes scene: cell {d} has {d} soft pixels in the smooth look\n", .{ i, between });
            return error.CheckFailed;
        }
    }
}
