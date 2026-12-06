//! The beams scene (GKIT-116.3): beams, lightning bolts, aim lines and polylines from `gpu.beam2d`, one per row, smooth on
//! the left of the picture and with `pixel` on the right. Rows, top to bottom:
//!
//!   0 orange beam, 1 cyan beam with pulses, 2 thin beam, 3 slanted wide beam, 4 bolt, 5 the same bolt one step later,
//!   6 tapered fine bolt, 7 aim line with a ring, 8 dotted aim line, 9 round polyline, 10 mitred polyline with a gradient
//!   and a taper, 11 two hairpin turns that fall back to round corners and one mild turn that stays mitred.
const std = @import("std");
const host = @import("gk_host");
const gpu = host.gpu;
const Rig = @import("rig.zig").Rig;
const Color = @import("rig.zig").Color;

pub const name = "beams";

const sizes = [_][2]u32{ .{ 720, 1600 }, .{ 1080, 1920 } };
const units = [_]f32{ 1, 2.5 };
const clear: Color = .{ .r = 10, .g = 12, .b = 22, .a = 255 };
const rows = 12;

const Canvas = struct {
    worlds: []gpu.World,
    len: usize = 0,

    fn add(c: *Canvas, shapes: []const gpu.Shape) void {
        for (shapes) |s| {
            std.debug.assert(c.len < c.worlds.len);
            c.worlds[c.len] = .{ .shape = s };
            c.len += 1;
        }
    }
};

const Look = struct { x: f32, w: f32, unit: f32, pixel: bool };

fn rgba(r: u8, g: u8, b: u8, a: u8) Color {
    return .{ .r = r, .g = g, .b = b, .a = a };
}

pub fn run(rig: *const Rig) !void {
    try rig.drawer.enableShapes();
    const worlds = try rig.a.alloc(gpu.World, 4096);
    defer rig.a.free(worlds);
    for (sizes, 0..) |size, size_index| for (units) |unit| {
        if (rig.check_only and size_index != 0) continue;
        try one(rig, worlds, size, unit);
    };
}

fn one(rig: *const Rig, worlds: []gpu.World, size: [2]u32, unit: f32) !void {
    var canvas: Canvas = .{ .worlds = worlds };
    const width: f32 = @floatFromInt(size[0]);
    const looks = [2]Look{
        .{ .x = 0, .w = width / 2, .unit = unit, .pixel = false },
        .{ .x = width / 2, .w = width / 2, .unit = unit, .pixel = true },
    };
    for (looks) |look| draw(&canvas, look);
    const pixels = try rig.a.alloc(u8, @as(usize, size[0]) * size[1] * 4);
    defer rig.a.free(pixels);
    const picture = try std.fmt.allocPrint(rig.a, "beams-{d}x{d}-{d}x", .{ size[0], size[1], unit });
    defer rig.a.free(picture);
    try rig.render(picture, size, clear, canvas.worlds[0..canvas.len], pixels);
    if (rig.check_only) for (looks) |look| check(pixels, size[0], look) catch |failure| {
        std.debug.print("world2d-demo: {s}: beams check failed\n", .{picture});
        return failure;
    };
}

fn rowY(look: Look, row: usize) f32 {
    return (@as(f32, @floatFromInt(row)) + 0.5) * 48 * look.unit;
}

fn draw(c: *Canvas, look: Look) void {
    const u = look.unit;
    const art: f32 = if (look.pixel) u else 0;
    const left = look.x + look.w * 0.12;
    const right = look.x + look.w * 0.88;
    var buf: [gpu.Bolt.max_shapes]gpu.Shape = undefined;
    const orange = rgba(255, 120, 30, 255);
    const cyan = rgba(60, 220, 255, 255);

    c.add((gpu.Beam{ .from = .{ left, rowY(look, 0) }, .to = .{ right, rowY(look, 0) }, .width = 4 * u, .core = rgba(255, 245, 220, 255), .glow = orange, .pixel = art }).emit(&buf));
    c.add((gpu.Beam{ .from = .{ left, rowY(look, 1) }, .to = .{ right, rowY(look, 1) }, .width = 3 * u, .core = rgba(220, 255, 255, 255), .glow = cyan, .pixel = art, .time = 0.3, .scroll = .{ .color = .white, .on = 6 * u, .off = 10 * u, .speed = 40 * u } }).emit(&buf));
    c.add((gpu.Beam{ .from = .{ left, rowY(look, 2) }, .to = .{ right, rowY(look, 2) }, .width = 1.2 * u, .core = .white, .glow = rgba(255, 70, 90, 255), .glow_scale = 5, .pixel = art }).emit(&buf));
    c.add((gpu.Beam{ .from = .{ left, rowY(look, 3) + 14 * u }, .to = .{ right, rowY(look, 3) - 14 * u }, .width = 7 * u, .core = rgba(255, 255, 230, 255), .glow = rgba(120, 255, 120, 255), .pixel = art }).emit(&buf));

    const bolt: gpu.Bolt = .{ .from = .{ left, rowY(look, 4) }, .to = .{ right, rowY(look, 4) }, .width = 3 * u, .core = .white, .glow = rgba(110, 150, 255, 255), .seed = 11, .time = 0, .detail = 4, .pixel = art };
    c.add(bolt.emit(&buf));
    var next = bolt;
    next.from[1] = rowY(look, 5);
    next.to[1] = rowY(look, 5);
    next.time = 0.05;
    c.add(next.emit(&buf));
    c.add((gpu.Bolt{ .from = .{ left, rowY(look, 6) }, .to = .{ right, rowY(look, 6) }, .width = 4 * u, .core = rgba(255, 235, 255, 255), .glow = rgba(190, 90, 255, 255), .seed = 3, .detail = 5, .jitter = 0.07, .taper = 0.25, .pixel = art }).emit(&buf));

    c.add((gpu.AimLine{ .from = .{ left, rowY(look, 7) }, .to = .{ right, rowY(look, 7) }, .width = 3 * u, .color = rgba(255, 80, 70, 255), .on = 8 * u, .off = 8 * u, .speed = 26 * u, .time = 0.4, .start_gap = 12 * u, .end_gap = 22 * u, .target_radius = 16 * u, .pixel = art }).emit(&buf));
    c.add((gpu.AimLine{ .from = .{ left, rowY(look, 8) }, .to = .{ right, rowY(look, 8) }, .width = 3 * u, .color = rgba(255, 230, 120, 255), .on = 0, .off = 9 * u, .dots = true, .pixel = art }).emit(&buf));

    const zig = [_][2]f32{
        .{ left, rowY(look, 9) },
        .{ left + look.w * 0.2, rowY(look, 9) - 16 * u },
        .{ left + look.w * 0.4, rowY(look, 9) + 14 * u },
        .{ left + look.w * 0.58, rowY(look, 9) - 12 * u },
        .{ right, rowY(look, 9) + 4 * u },
    };
    c.add((gpu.Polyline{ .points = &zig, .width = 6 * u, .color = rgba(250, 200, 60, 255), .pixel = art }).emit(&buf));
    var mitred = zig;
    for (&mitred) |*p| p[1] += 48 * u;
    c.add((gpu.Polyline{ .points = &mitred, .width = 8 * u, .width_end = 2 * u, .color = rgba(60, 230, 160, 255), .color_end = rgba(60, 120, 255, 255), .join = .miter, .round_caps = false, .pixel = art }).emit(&buf));
    // Two turns of about 160 degrees (past the miter limit, so round) and a mild one (mitred).
    const sharp = [_][2]f32{
        .{ left, rowY(look, 11) - 16 * u },
        .{ left + look.w * 0.6, rowY(look, 11) - 4 * u },
        .{ left + look.w * 0.15, rowY(look, 11) + 6 * u },
        .{ left + look.w * 0.7, rowY(look, 11) + 16 * u },
        .{ right, rowY(look, 11) + 6 * u },
    };
    c.add((gpu.Polyline{ .points = &sharp, .width = 6 * u, .color = rgba(230, 90, 200, 255), .join = .miter, .round_caps = false, .pixel = art }).emit(&buf));
}

/// Every row drew something around its middle line, and the first beam's core has its colour.
fn check(pixels: []const u8, width: u32, look: Look) !void {
    const height = pixels.len / 4 / width;
    for (0..rows) |row| {
        const y0: usize = @intFromFloat(@max(0, rowY(look, row) - 20 * look.unit));
        const y1: usize = @min(height, @as(usize, @intFromFloat(rowY(look, row) + 20 * look.unit)));
        const x0: usize = @intFromFloat(look.x);
        const x1: usize = @intFromFloat(look.x + look.w);
        var drawn: usize = 0;
        for (y0..y1) |y| for (x0..x1) |x| {
            if (!Rig.near(Rig.pixelAt(pixels, width, x, y), clear)) drawn += 1;
        };
        if (drawn < 200) {
            std.debug.print("beams scene: row {d} drew {d} pixels ({s})\n", .{ row, drawn, if (look.pixel) "pixel" else "smooth" });
            return error.CheckFailed;
        }
    }
    // The first beam's core, in the middle of the panel.
    const mid_x: usize = @intFromFloat(look.x + look.w * 0.5);
    const mid_y: usize = @intFromFloat(rowY(look, 0));
    const core = Rig.pixelAt(pixels, width, mid_x, mid_y);
    if (!Rig.near(core, rgba(255, 245, 220, 255))) {
        std.debug.print("beams scene: core is {any}\n", .{core});
        return error.CheckFailed;
    }
}
