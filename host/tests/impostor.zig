//! The impostor module on the GPU (lavapipe in CI): the card shows the cell of its clip, the flash and the distance fog mix over it, shadows
//! and records reach the shader through the renderer's effect storage buffer (the frame draws two instanced draws
//! however many enemies it holds). The atlas is two flat cells, red for clip 0 and green for clip 1, so every pixel is predictable.
const std = @import("std");
const host = @import("gk_host");
const impostor = @import("../impostor.zig");
const gpu = host.gpu;
const sdl = host.sdl;
const g3 = host.scene3d;
const Vec3 = g3.Vec3;
const testing = std.testing;
const size = 128;

const cell = 8;
const clips = [_]impostor.Clip{
    .{ .name = "walk", .first_frame = 0, .frames = 1, .fps = 1, .loop = true },
    .{ .name = "hit", .first_frame = 1, .frames = 1, .fps = 1, .loop = false },
};
const textures = [_]impostor.Texture{.{ .kind = .color, .file = "flat.png" }};
const layout: impostor.Layout = .{
    .directions = 1,
    .width = 2 * cell,
    .height = cell,
    .columns = 2,
    .cell = .{ cell, cell },
    .half_width = 1,
    .bottom = 0,
    .top = 2,
    .light_height = 1,
    .pixels_per_metre = 4,
    .pitch = 0.6,
    .textures = &textures,
    .clips = &clips,
};

const Rig = struct {
    device: gpu.Device,
    drawer: gpu.Drawer,
    target: gpu.Offscreen,
    fx: impostor.ImpostorEffect,
    /// A speck far behind the enemies: a scene with nothing of its own draws no pass, and so no effect.
    speck: gpu.MeshId,
    pixels: [size * size * 4]u8 = undefined,

    fn init(a: std.mem.Allocator) !*Rig {
        sdl.SDL_SetMainReady();
        try testing.expect(sdl.SDL_SetHintWithPriority(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER, sdl.SDL_HINT_OVERRIDE));
        try testing.expect(sdl.SDL_Init(sdl.SDL_INIT_VIDEO));
        var device = gpu.Device.init() catch {
            sdl.SDL_Quit();
            return error.SkipZigTest;
        };
        errdefer sdl.SDL_Quit();
        errdefer device.deinit();
        const r = try a.create(Rig);
        errdefer a.destroy(r);
        r.device = device;
        r.drawer = try gpu.Drawer.init(a, device, .{ .max_quads = 16 });
        errdefer r.drawer.deinit();
        r.target = try gpu.Offscreen.init(device, size, size);
        errdefer r.target.deinit();
        const bytes = try host.shapes.cube(a, 1, .{ .metallic = 0, .roughness = 1 }, &.{});
        defer a.free(bytes);
        r.speck = try r.drawer.loadMesh(bytes, null);
        var rgba: [2 * cell * cell * 4]u8 = undefined;
        for (0..cell) |y| for (0..2 * cell) |x| {
            const at = (y * 2 * cell + x) * 4;
            // Gamma 2.2 encoded, so 255 is white and 0 black: clip 0 is pure red, clip 1 pure green.
            rgba[at..][0..4].* = if (x < cell) .{ 255, 0, 0, 255 } else .{ 0, 255, 0, 255 };
        };
        r.fx = try impostor.ImpostorEffect.init(&r.drawer, .{ .layout = layout, .images = &.{.{ .kind = .color, .data = &rgba, .encoded = false }} });
        errdefer r.fx.deinit();
        try r.fx.prepare();
        return r;
    }

    fn deinit(r: *Rig, a: std.mem.Allocator) void {
        r.drawer.wait() catch {};
        r.fx.deinit();
        r.target.deinit();
        r.drawer.deinit();
        r.device.deinit();
        sdl.SDL_Quit();
        a.destroy(r);
    }

    /// One frame of the enemies in a flat white ambient, seen from the front at the height of their middle.
    fn shoot(r: *Rig, list: []const impostor.Impostor, settings: impostor.Impostors3d, fog: ?gpu.DistanceFog3d) ![3]u8 {
        var s = settings;
        s.instances = list;
        const effects = [_]gpu.SceneEffect3d{r.fx.effect(&s)};
        var cam = g3.Camera.perspective(0.5, 1.0, 0.1, 100, .metal);
        cam.lookAt(Vec3.init(0, 1, 8), Vec3.init(0, 1, 0), Vec3.unit_y);
        const layers = [_]gpu.Layer{.{ .scene3d = .{
            .camera = cam,
            .clear = .{ .color_depth = .{ .r = 0, .g = 0, .b = 0, .a = 255 } },
            .lighting = .{ .sun = null, .ambient = .{ .flat = .{ 1, 1, 1 } } },
            .distance_fog = fog,
            .instances = &.{.{ .mesh = r.speck, .world = g3.Mat4.fromTrs(.{ .translation = Vec3.init(3, 0, -60) }) }},
            .effects = &effects,
        } }};
        _ = try r.drawer.render(r.target, .{ .layers = &layers });
        try r.target.readRgba(&r.pixels);
        return r.pixels[(size / 2 * size + size / 2) * 4 ..][0..3].*;
    }
};

fn near(got: [3]u8, want: [3]u8, tol: u8) bool {
    for (got, want) |g, w| if (@abs(@as(i16, g) - @as(i16, w)) > tol) return false;
    return true;
}

const flat: impostor.Impostors3d = .{ .instances = &.{}, .normal_map = false, .shadow = false, .flat_gain = 1 };

test "an enemy shows the cell of its clip" {
    const rig = try Rig.init(testing.allocator);
    defer rig.deinit(testing.allocator);
    const walk = [_]impostor.Impostor{.{ .position = .{ 0, 0, 0 }, .heading = 0, .time = 0, .clip = 0 }};
    const hit = [_]impostor.Impostor{.{ .position = .{ 0, 0, 0 }, .heading = 0, .time = 0, .clip = 1 }};
    const red = try rig.shoot(&walk, flat, null);
    try testing.expect(red[0] > 150 and red[1] < 40 and red[2] < 40);
    const green = try rig.shoot(&hit, flat, null);
    try testing.expect(green[1] > 150 and green[0] < 40 and green[2] < 40);
    // Nothing drawn at the edge: the clear colour.
    try testing.expect(near(rig.pixels[0..3].*, .{ 0, 0, 0 }, 2));
}

test "the flash and the distance fog mix over the lit enemy" {
    const rig = try Rig.init(testing.allocator);
    defer rig.deinit(testing.allocator);
    var e = [_]impostor.Impostor{.{ .position = .{ 0, 0, 0 }, .heading = 0, .time = 0, .clip = 0 }};
    const plain = try rig.shoot(&e, flat, null);
    e[0].flash = .{ 0, 0, 1, 1 };
    const flashed = try rig.shoot(&e, flat, null);
    try testing.expect(flashed[2] > 200 and flashed[0] < 40);
    // Half a flash lies between the two.
    e[0].flash = .{ 0, 0, 1, 0.5 };
    const half = try rig.shoot(&e, flat, null);
    try testing.expect(half[2] > plain[2] / 2 and half[0] < plain[0] and half[0] > 40);
    // A fog that is complete at the enemy's distance paints it the fog colour.
    e[0].flash = .{ 0, 0, 0, 0 };
    const fog: gpu.DistanceFog3d = .{ .color = .{ 0, 0, 1 }, .start = 1, .end = 2, .curve = .linear, .distance = .radial };
    const fogged = try rig.shoot(&e, flat, fog);
    try testing.expect(fogged[2] > 200 and fogged[0] < 40 and fogged[1] < 40);
}

test "a crowd is two draws however many enemies it holds" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    var crowd: [300]impostor.Impostor = undefined;
    for (&crowd, 0..) |*e, i| e.* = .{ .position = .{ @as(f32, @floatFromInt(i % 20)) * 0.05 - 0.5, 0, -@as(f32, @floatFromInt(i / 20)) * 0.01 }, .heading = 0, .time = 0, .clip = @intCast(i % 2) };
    var s = flat;
    s.shadow = true;
    _ = try rig.shoot(&crowd, s, null);
    const st = rig.fx.stats(&rig.drawer);
    try testing.expectEqual(@as(u32, 300), st.drawn);
    try testing.expectEqual(@as(u32, 2), st.draws);
}

test "a large card whose centre is off screen is drawn, a small one that far away is not" {
    const rig = try Rig.init(testing.allocator);
    defer rig.deinit(testing.allocator);
    // The camera sees about 2 m either side of the middle at the card's distance. The big card is 20 m wide and its middle is 6 m to the side:
    // the old fixed margin dropped it, but it still covers the middle of the screen.
    const big = [_]impostor.Impostor{.{ .position = .{ 6, 0, 0 }, .heading = 0, .time = 0, .clip = 0, .scale = 10 }};
    const red = try rig.shoot(&big, flat, null);
    try testing.expect(rig.fx.stats(&rig.drawer).drawn == 1);
    try testing.expect(red[0] > 150 and red[1] < 40);
    const far = [_]impostor.Impostor{.{ .position = .{ 60, 0, 0 }, .heading = 0, .time = 0, .clip = 0 }};
    _ = try rig.shoot(&far, flat, null);
    try testing.expectEqual(@as(u32, 0), rig.fx.stats(&rig.drawer).drawn);
}
