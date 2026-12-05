//! The camera scene (GKIT-115.6): a 960 x 1600 world of checkered tiles seen through a 480 x 800 canvas, fitted and covered in
//! three window sizes. Red marks the world's top left tile and blue its bottom right one. The camera sits mid-world with a
//! punch and a shake offset, or against the top left corner where it must stop. The black bars stand where the window has no canvas.
const std = @import("std");
const host = @import("gk_host");
const gpu = host.gpu;
const Rig = @import("rig.zig").Rig;
const Color = @import("rig.zig").Color;

pub const name = "camera";

const canvas: [2]f32 = .{ 480, 800 };
const world_size: [2]f32 = .{ 960, 1600 };
const tile: f32 = 40;
const clear: Color = .{ .r = 40, .g = 0, .b = 60, .a = 255 };
const bar_colour: Color = .{ .r = 10, .g = 10, .b = 14, .a = 255 };
const marker_colour: Color = .{ .r = 255, .g = 235, .b = 40, .a = 255 };
const hero_orange: Color = .{ .r = 240, .g = 160, .b = 40, .a = 255 };
const hero_at: [2]f32 = .{ 440, 760 };
const hero_size: f32 = 32;

const State = enum {
    /// Mid-world, punched and shaken a little: the picture is not at rest.
    mid,
    /// Panned past the top left corner: the camera must stop with the world's corner at the canvas corner.
    corner,
};

const Case = struct { name: []const u8, size: [2]u32, mode: host.view2d.Mode, state: State };

const cases = [_]Case{
    .{ .name = "camera-720x1600-fit-mid", .size = .{ 720, 1600 }, .mode = .fit, .state = .mid },
    .{ .name = "camera-720x1600-fit-corner", .size = .{ 720, 1600 }, .mode = .fit, .state = .corner },
    .{ .name = "camera-1080x1920-fit-mid", .size = .{ 1080, 1920 }, .mode = .fit, .state = .mid },
    .{ .name = "camera-1600x900-fit-mid", .size = .{ 1600, 900 }, .mode = .fit, .state = .mid },
    .{ .name = "camera-1600x900-cover-mid", .size = .{ 1600, 900 }, .mode = .cover, .state = .mid },
    .{ .name = "camera-1600x900-cover-corner", .size = .{ 1600, 900 }, .mode = .cover, .state = .corner },
};

fn tileColour(tx: i32, ty: i32) Color {
    if (tx == 0 and ty == 0) return .{ .r = 200, .g = 60, .b = 60, .a = 255 };
    if (tx == 23 and ty == 39) return .{ .r = 60, .g = 90, .b = 200, .a = 255 };
    return if (@mod(tx + ty, 2) == 0) .{ .r = 88, .g = 140, .b = 86, .a = 255 } else .{ .r = 70, .g = 118, .b = 72, .a = 255 };
}

/// A 16 x 16 hero: an orange body with a dark outline.
fn heroPixels() [16 * 16 * 4]u8 {
    var out: [16 * 16 * 4]u8 = undefined;
    for (0..16) |y| for (0..16) |x| {
        const edge = x == 0 or y == 0 or x == 15 or y == 15;
        const px: [4]u8 = if (edge) .{ 40, 24, 16, 255 } else .{ hero_orange.r, hero_orange.g, hero_orange.b, 255 };
        out[(y * 16 + x) * 4 ..][0..4].* = px;
    };
    return out;
}

pub fn run(rig: *const Rig) !void {
    const hero_pixels = heroPixels();
    const hero = try rig.drawer.loadRgba(&hero_pixels, 16, 16, 16 * 4);
    defer rig.drawer.releaseTexture(hero);
    for (cases) |c| try one(rig, c, hero);
}

fn one(rig: *const Rig, c: Case, hero: gpu.Texture) !void {
    const pixels_f: [2]f32 = .{ @floatFromInt(c.size[0]), @floatFromInt(c.size[1]) };
    const screen = host.view2d.View2d.make(c.mode, pixels_f, canvas, .{});
    var cam: host.Camera2d = .init(canvas, 7);
    cam.bounds = .{ .x = 0, .y = 0, .w = world_size[0], .h = world_size[1] };
    // The camera learns how much of the world the window shows from its first view, as it does in a running game.
    _ = cam.view(screen);
    switch (c.state) {
        .mid => {
            cam.lookAt(.{ 390, 500 });
            cam.offset = .{ 5, -3 };
            cam.punch(0.1);
        },
        .corner => cam.move(.{ -5000, -5000 }),
    }
    const v = cam.view(screen);

    const a = rig.a;
    var world: std.ArrayList(gpu.World) = .empty;
    defer world.deinit(a);
    const columns: i32 = @intFromFloat(world_size[0] / tile);
    const rows: i32 = @intFromFloat(world_size[1] / tile);
    var ty: i32 = 0;
    while (ty < rows) : (ty += 1) {
        var tx: i32 = 0;
        while (tx < columns) : (tx += 1) {
            const dst = v.rect(.{ .x = @as(f32, @floatFromInt(tx)) * tile, .y = @as(f32, @floatFromInt(ty)) * tile, .w = tile, .h = tile });
            try world.append(a, .{ .solid = .{ .dst = dst, .tint = tileColour(tx, ty) } });
        }
    }
    try world.append(a, v.sprite(.{
        .texture = hero,
        .src = .{ .x = 0, .y = 0, .w = 16, .h = 16 },
        .dst = .{ .x = hero_at[0], .y = hero_at[1], .w = hero_size, .h = hero_size },
        .tint = .{ .r = 255, .g = 255, .b = 255, .a = 255 },
        .filter = .point,
        .snap = true,
    }));
    // A tap a little off the middle of the canvas, mapped to the world and drawn back where the finger was.
    const tap: [2]f32 = .{ screen.area.x + screen.area.w * 0.5 + 40, screen.area.y + screen.area.h * 0.5 + 60 };
    const at = v.toWorld(tap);
    try world.append(a, .{ .solid = .{ .dst = v.rect(.{ .x = at[0] - 3, .y = at[1] - 3, .w = 6, .h = 6 }), .tint = marker_colour } });
    const bars = screen.bars();
    for (bars.slice()) |r| try world.append(a, .{ .solid = .{ .dst = r, .tint = bar_colour } });

    const pixels = try a.alloc(u8, c.size[0] * c.size[1] * 4);
    defer a.free(pixels);
    try rig.render(c.name, c.size, clear, world.items, pixels);
    if (rig.check_only) try verify(c, screen, v, pixels, tap);
}

fn verify(c: Case, screen: host.View2d, v: host.View2d, pixels: []const u8, tap: [2]f32) !void {
    const w = c.size[0];
    const fail = struct {
        fn at(case: Case, what: []const u8) error{CheckFailed} {
            std.debug.print("world2d-demo: {s}: {s}\n", .{ case.name, what });
            return error.CheckFailed;
        }
    }.at;

    // The tap lands on its marker, so a pixel maps to the world and back through the drawer.
    if (!Rig.near(Rig.pixelAt(pixels, w, @intFromFloat(tap[0]), @intFromFloat(tap[1])), marker_colour)) return fail(c, "tap marker");

    // Every bar is the bar colour and nothing of the world shows through.
    const bars = screen.bars();
    for (bars.slice()) |r| {
        const x: usize = @intFromFloat(r.x + r.w / 2);
        const y: usize = @intFromFloat(r.y + r.h / 2);
        if (!Rig.near(Rig.pixelAt(pixels, w, x, y), bar_colour)) return fail(c, "bar colour");
    }
    if ((c.mode == .cover) != (bars.len == 0)) return fail(c, "bars in this mode");

    const tap_at = v.toWorld(tap);
    // A grid of pixels inside the canvas shows the tile the view says is there.
    var checked: usize = 0;
    for (0..13) |j| for (0..13) |i| {
        const p: [2]f32 = .{ screen.area.x + screen.area.w * (@as(f32, @floatFromInt(i)) + 0.5) / 13, screen.area.y + screen.area.h * (@as(f32, @floatFromInt(j)) + 0.5) / 13 };
        const at = v.toWorld(p);
        if (at[0] < 0 or at[1] < 0 or at[0] >= world_size[0] or at[1] >= world_size[1]) continue;
        const fx = at[0] / tile - @floor(at[0] / tile);
        const fy = at[1] / tile - @floor(at[1] / tile);
        if (fx < 0.2 or fx > 0.8 or fy < 0.2 or fy > 0.8) continue;
        if (@abs(at[0] - tap_at[0]) < 20 and @abs(at[1] - tap_at[1]) < 20) continue;
        if (at[0] > hero_at[0] - 8 and at[0] < hero_at[0] + hero_size + 8 and at[1] > hero_at[1] - 8 and at[1] < hero_at[1] + hero_size + 8) continue;
        const want = tileColour(@intFromFloat(@floor(at[0] / tile)), @intFromFloat(@floor(at[1] / tile)));
        if (!Rig.near(Rig.pixelAt(pixels, w, @intFromFloat(p[0]), @intFromFloat(p[1])), want)) return fail(c, "tile colour");
        checked += 1;
    };
    if (checked < 5) return fail(c, "too few tiles checked");

    // The hero's middle is orange wherever it is on the canvas.
    const hero_px = v.toScreen(.{ hero_at[0] + hero_size / 2, hero_at[1] + hero_size / 2 });
    if (screen.inside(hero_px) and !Rig.near(Rig.pixelAt(pixels, w, @intFromFloat(hero_px[0]), @intFromFloat(hero_px[1])), hero_orange)) return fail(c, "hero");

    if (c.state == .corner) {
        // The camera stopped at the corner: the world's top left is at the top left of what the window shows, in both modes.
        const corner = v.toScreen(.{ 0, 0 });
        if (@abs(corner[0] - screen.area.x) > 0.01 or @abs(corner[1] - screen.area.y) > 0.01) return fail(c, "corner position");
        const x: usize = @intFromFloat(screen.area.x + 2);
        const y: usize = @intFromFloat(screen.area.y + 2);
        if (!Rig.near(Rig.pixelAt(pixels, w, x, y), tileColour(0, 0))) return fail(c, "corner tile");
    }
}
