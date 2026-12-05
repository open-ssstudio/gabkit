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
    /// The flat ambient light the frame is lit with: black for a night.
    ambient: f32 = 1,

    fn init(a: std.mem.Allocator) !*Rig {
        var rgba: [2 * cell * cell * 4]u8 = undefined;
        for (0..cell) |y| for (0..2 * cell) |x| {
            const at = (y * 2 * cell + x) * 4;
            // Gamma 2.2 encoded, so 255 is white and 0 black: clip 0 is pure red, clip 1 pure green.
            rgba[at..][0..4].* = if (x < cell) .{ 255, 0, 0, 255 } else .{ 0, 255, 0, 255 };
        };
        return initWith(a, layout, &.{.{ .kind = .color, .data = &rgba, .encoded = false }});
    }

    fn initWith(a: std.mem.Allocator, set_layout: impostor.Layout, images: []const impostor.Image) !*Rig {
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
        r.ambient = 1;
        r.fx = try impostor.ImpostorEffect.init(&r.drawer, .{ .layout = set_layout, .images = images });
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
            .lighting = .{ .sun = null, .ambient = .{ .flat = .{ r.ambient, r.ambient, r.ambient } } },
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

// -- Switching by size, blending facings and the emission map ------------------------------------------------------------------------

const turn = std.math.tau / 4.0;

/// Four facings of one frame: red, green, blue and white cells, a flat normal and, if `glow` is set, an emission map that is green on the
/// first cell only. The albedo is a uniform grey (`base`) in the second set, so only the light and the glow can colour it.
const Four = struct {
    layout: impostor.Layout,
    textures: [3]impostor.Texture,
    color: [4 * cell * cell * 4]u8 = undefined,
    normal: [4 * cell * cell * 4]u8 = undefined,
    emission: [4 * cell * cell * 4]u8 = undefined,

    fn init(f: *Four, base: ?u8, glow: bool) void {
        f.textures = .{
            .{ .kind = .color, .file = "c.png" },
            .{ .kind = .normal, .file = "n.png" },
            .{ .kind = .emission, .file = "e.png" },
        };
        const palette = [4][3]u8{ .{ 255, 0, 0 }, .{ 0, 255, 0 }, .{ 0, 0, 255 }, .{ 255, 255, 255 } };
        for (0..cell) |y| for (0..4 * cell) |x| {
            const at = (y * 4 * cell + x) * 4;
            const col = if (base) |v| [3]u8{ v, v, v } else palette[x / cell];
            f.color[at..][0..4].* = .{ col[0], col[1], col[2], 255 };
            f.normal[at..][0..4].* = .{ 128, 128, 255, 255 };
            f.emission[at..][0..4].* = if (x < cell) .{ 0, 200, 0, 255 } else .{ 0, 0, 0, 255 };
        };
        f.layout = .{
            .directions = 4, .width = 4 * cell, .height = cell, .columns = 4, .cell = .{ cell, cell }, .half_width = 1, .bottom = 0, .top = 2,
            .light_height = 1, .pixels_per_metre = 4, .pitch = 0.6, .textures = f.textures[0..if (glow) 3 else 2], .clips = clips[0..1],
        };
    }

    fn images(f: *const Four) [3]impostor.Image {
        return .{
            .{ .kind = .color, .data = &f.color, .encoded = false },
            .{ .kind = .normal, .data = &f.normal, .encoded = false },
            .{ .kind = .emission, .data = &f.emission, .encoded = false },
        };
    }
};

test "a unit is a card below the threshold, with a dead zone so it does not flicker" {
    const s: impostor.CardSwitch = .{ .below_px = 48, .margin_px = 8 };
    // A model stays a model until it is clearly smaller; a card stays a card until it is clearly bigger.
    try testing.expect(!impostor.useCard(45, false, s));
    try testing.expect(impostor.useCard(39, false, s));
    try testing.expect(impostor.useCard(55, true, s));
    try testing.expect(!impostor.useCard(57, true, s));
    // Inside the zone both answers hold: the choice is the previous one.
    for ([_]f32{ 40, 44, 48, 52, 55.9 }) |px| {
        try testing.expect(!impostor.useCard(px, false, s));
        try testing.expect(impostor.useCard(px, true, s));
    }
    // Zooming in and out through the zone flips the answer once each way.
    var card = false;
    var flips: u32 = 0;
    var px: f32 = 70;
    while (px > 20) : (px -= 0.5) {
        const next = impostor.useCard(px, card, s);
        flips += @intFromBool(next != card);
        card = next;
    }
    while (px < 70) : (px += 0.5) {
        const next = impostor.useCard(px, card, s);
        flips += @intFromBool(next != card);
        card = next;
    }
    try testing.expectEqual(@as(u32, 2), flips);
}

test "the height on the screen follows the distance and the zoom" {
    // An orthographic camera 20 m tall over 1080 pixels: a 2 m unit standing upright is 2 * 54 * cos(pitch) pixels tall.
    var ortho = g3.Camera.ortho(20, 1.0, 1, 200, .metal);
    const pitch: f32 = 35.0 * std.math.pi / 180.0;
    ortho.lookAt(Vec3.init(0, @sin(pitch), @cos(pitch)).scale(100), Vec3.zero, Vec3.unit_y);
    const px = impostor.screenHeight(ortho, 1080, .{ 0, 0, 0 }, 2);
    try testing.expectApproxEqAbs(2 * 54 * @cos(pitch), px, 0.5);
    // Twice the height, twice the pixels; the same unit at the edge of the screen is the same height under an orthographic camera.
    try testing.expectApproxEqAbs(2 * px, impostor.screenHeight(ortho, 1080, .{ 0, 0, 0 }, 4), 0.5);
    try testing.expectApproxEqAbs(px, impostor.screenHeight(ortho, 1080, .{ 3, 0, 2 }, 2), 0.5);
    // A perspective camera: twice as far is half as tall.
    var persp = g3.Camera.perspective(0.8, 1.0, 0.1, 500, .metal);
    persp.lookAt(Vec3.init(0, 0, 10), Vec3.zero, Vec3.unit_y);
    const near_px = impostor.screenHeight(persp, 1000, .{ 0, 0, 0 }, 1);
    const far_px = impostor.screenHeight(persp, 1000, .{ 0, 0, -10 }, 1);
    try testing.expectApproxEqRel(near_px / 2, far_px, 0.05);
    // Behind the camera it is nothing.
    try testing.expectEqual(@as(f32, 0), impostor.screenHeight(persp, 1000, .{ 0, 0, 20 }, 1));
}

test "blending turns one facing into the next by how near the heading is to each" {
    const a = testing.allocator;
    var four: Four = undefined;
    four.init(null, false);
    const imgs = four.images();
    const rig = try Rig.initWith(a, four.layout, imgs[0..2]);
    defer rig.deinit(a);
    for ([2]bool{ false, true }) |normal_map| {
        var s = flat;
        s.normal_map = normal_map;
        var e = [_]impostor.Impostor{.{ .position = .{ 0, 0, 0 }, .heading = 0, .time = 0, .clip = 0 }};
        const red = try rig.shoot(&e, s, null);
        e[0].heading = turn;
        const green = try rig.shoot(&e, s, null);
        try testing.expect(red[0] > 150 and red[1] < 40 and green[1] > 150 and green[0] < 40);
        // Without blending the nearest facing shows: a quarter of the way is still red, three quarters is green.
        e[0].heading = 0.25 * turn;
        const snapped = try rig.shoot(&e, s, null);
        try testing.expect(near(snapped, red, 6));
        e[0].heading = 0.75 * turn;
        try testing.expect(near(try rig.shoot(&e, s, null), green, 6));
        s.blend_directions = true;
        // A quarter of the way: mostly red with some green. Half: both equally. Three quarters: mostly green.
        e[0].heading = 0.25 * turn;
        const q1 = try rig.shoot(&e, s, null);
        e[0].heading = 0.5 * turn;
        const q2 = try rig.shoot(&e, s, null);
        e[0].heading = 0.75 * turn;
        const q3 = try rig.shoot(&e, s, null);
        try testing.expect(q1[0] > q1[1] + 40 and q1[1] > 20);
        try testing.expect(@abs(@as(i16, q2[0]) - q2[1]) < 14 and q2[0] > 60);
        try testing.expect(q3[1] > q3[0] + 40 and q3[0] > 20);
        // On an exact facing the blend is that facing.
        e[0].heading = 0;
        try testing.expect(near(try rig.shoot(&e, s, null), red, 6));
        // The flat path mixes in the colour the texture holds: a quarter of green is a quarter of its value.
        if (!normal_map) {
            try testing.expect(@abs(@as(i16, q1[0]) - @as(i16, @intFromFloat(0.75 * @as(f32, @floatFromInt(red[0]))))) < 10);
            try testing.expect(@abs(@as(i16, q1[1]) - @as(i16, @intFromFloat(0.25 * @as(f32, @floatFromInt(green[1]))))) < 10);
        }
        // The last facing blends into the first: a turn of 3.5 facings shows the white and the red cells.
        e[0].heading = 3.5 * turn;
        const wrap = try rig.shoot(&e, s, null);
        try testing.expect(wrap[1] > 60 and wrap[2] > 60 and wrap[0] > wrap[1] + 40);
    }
}

test "the emission map glows at night, and the fog and the flash still cover it" {
    const a = testing.allocator;
    var e = [_]impostor.Impostor{.{ .position = .{ 0, 0, 0 }, .heading = 0, .time = 0, .clip = 0 }};
    // The same white set without a glow, at night and by day (one device at a time: lavapipe dislikes two).
    var dark: [2][3]u8 = undefined;
    var day: [2][3]u8 = undefined;
    {
        var plain_four: Four = undefined;
        plain_four.init(255, false);
        const imgs = plain_four.images();
        const plain = try Rig.initWith(a, plain_four.layout, imgs[0..2]);
        defer plain.deinit(a);
        for ([2]bool{ false, true }, 0..) |normal_map, k| {
            var s = flat;
            s.normal_map = normal_map;
            plain.ambient = 0;
            dark[k] = try plain.shoot(&e, s, null);
            plain.ambient = 1;
            day[k] = try plain.shoot(&e, s, null);
        }
    }
    var four: Four = undefined;
    four.init(255, true);
    const imgs = four.images();
    const glowing = try Rig.initWith(a, four.layout, imgs[0..3]);
    defer glowing.deinit(a);
    for ([2]bool{ false, true }, 0..) |normal_map, k| {
        var s = flat;
        s.normal_map = normal_map;
        // Night: a white albedo with no light is black, and the glow lights it green all the same.
        try testing.expect(dark[k][0] < 8 and dark[k][1] < 8 and dark[k][2] < 8);
        glowing.ambient = 0;
        const lit_glow = try glowing.shoot(&e, s, null);
        try testing.expect(lit_glow[1] > 170 and lit_glow[0] < 12 and lit_glow[2] < 12);
        // The facing without glow stays dark: the glow is baked per cell.
        e[0].heading = turn;
        const other = try glowing.shoot(&e, s, null);
        try testing.expect(other[0] < 8 and other[1] < 8);
        e[0].heading = 0;
        // Day: the glow adds to the lit albedo, so the frame is at least as bright as without it.
        glowing.ambient = 1;
        const day_glow = try glowing.shoot(&e, s, null);
        try testing.expect(day[k][0] > 150 and day_glow[1] >= day[k][1] and @as(u16, day_glow[0]) <= @as(u16, day[k][0]) + 2);
        // The fog and the flash come after the glow.
        glowing.ambient = 0;
        const fog: gpu.DistanceFog3d = .{ .color = .{ 0, 0, 1 }, .start = 1, .end = 2, .curve = .linear, .distance = .radial };
        const fogged = try glowing.shoot(&e, s, fog);
        try testing.expect(fogged[2] > 200 and fogged[1] < 40);
        e[0].flash = .{ 1, 0, 0, 1 };
        const flashed = try glowing.shoot(&e, s, null);
        try testing.expect(flashed[0] > 200 and flashed[1] < 40);
        e[0].flash = .{ 1, 1, 1, 0 };
    }
}

test "the glow adds in linear light on the flat path as on the normal-map path" {
    const a = testing.allocator;
    var four: Four = undefined;
    four.init(128, true);
    const imgs = four.images();
    const rig = try Rig.initWith(a, four.layout, imgs[0..3]);
    defer rig.deinit(a);
    var e = [_]impostor.Impostor{.{ .position = .{ 0, 0, 0 }, .heading = 0, .time = 0, .clip = 0 }};
    // A mid-grey albedo in half light with a glow: summing the glow in display space instead of linear light is far off the normal path.
    rig.ambient = 0.5;
    var s = flat;
    s.normal_map = false;
    const flat_px = try rig.shoot(&e, s, null);
    s.normal_map = true;
    const normal_px = try rig.shoot(&e, s, null);
    try testing.expect(normal_px[1] > normal_px[0] + 60);
    try testing.expect(near(flat_px, normal_px, 6));
}
