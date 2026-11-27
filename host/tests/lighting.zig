//! 2D lighting (docs/host.md, "2D lighting"): pixels against CPU references, the light target's lifecycle, tier pass counts,
//! the off-by-default path and the layer's validation.
const std = @import("std");
const host = @import("../root.zig");
const gpu = host.gpu;
const ui = host.ui;
const sdl = host.sdl;
const light = @import("../src/gpu/light.zig");

const Color = ui.draw.Color;

fn gpuDevice() !gpu.Device {
    sdl.SDL_SetMainReady();
    try std.testing.expect(sdl.SDL_SetHintWithPriority(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER, sdl.SDL_HINT_OVERRIDE));
    try std.testing.expect(sdl.SDL_Init(sdl.SDL_INIT_VIDEO));
    return gpu.Device.init() catch {
        sdl.SDL_Quit();
        return error.SkipZigTest;
    };
}

fn rgb(r: u8, g: u8, b: u8) Color {
    return .{ .r = r, .g = g, .b = b, .a = 255 };
}

fn solid(x: f32, y: f32, w: f32, h: f32, c: Color) gpu.World {
    return .{ .solid = .{ .dst = .{ .x = x, .y = y, .w = w, .h = h }, .tint = c } };
}

fn composed(drawer: *gpu.Drawer, target: gpu.Offscreen, frame: gpu.Frame) !gpu.Stats {
    gpu.Guard.compose_open = true;
    defer gpu.Guard.compose_open = false;
    return drawer.render(target, frame);
}

fn expectNear(label: []const u8, actual: []const u8, expected: []const u8, tolerance: u8) !void {
    try std.testing.expectEqual(expected.len, actual.len);
    var worst: u8 = 0;
    var at: usize = 0;
    for (expected, actual, 0..) |e, a, i| {
        const d = if (e > a) e - a else a - e;
        if (d > worst) {
            worst = d;
            at = i;
        }
    }
    if (worst > tolerance) {
        std.debug.print("{s}: differs from the reference by up to {d} at byte {d} (expected {d}, got {d}), tolerance {d}\n", .{ label, worst, at, expected[at], actual[at], tolerance });
        return error.PixelMismatch;
    }
}

const size = 64;
const world_color = rgb(200, 160, 120);
const black = rgb(0, 0, 0);
/// The tier the pixel tests use: the light target at the world's size, so a light-target texel is a world pixel.
const exact: gpu.LightConfig = .{ .quality = .medium, .scale = 1 };

fn byte(c: u8) f32 {
    return @as(f32, @floatFromInt(c)) / 255;
}

fn toByte(v: f32) u8 {
    return @intFromFloat(@round(std.math.clamp(v, 0, 1) * 255));
}

/// post_world, the world, the lights, post, then `tail`.
fn litLayers(storage: []gpu.Layer, scene: []const gpu.World, lights: gpu.LightLayer, params: gpu.PostParams, tail: []const gpu.Layer) []const gpu.Layer {
    storage[0] = .post_world;
    storage[1] = .{ .world = scene };
    storage[2] = .{ .lights = lights };
    storage[3] = .{ .post = params };
    for (tail, 0..) |layer, i| storage[4 + i] = layer;
    return storage[0 .. 4 + tail.len];
}

fn renderLit(drawer: *gpu.Drawer, target: *gpu.Offscreen, scene: []const gpu.World, lights: gpu.LightLayer, params: gpu.PostParams, tail: []const gpu.Layer, pixels: []u8) !gpu.Stats {
    var storage: [8]gpu.Layer = undefined;
    const layers = litLayers(&storage, scene, lights, params, tail);
    const stats = try composed(drawer, target.*, .{ .clear = black, .layers = layers });
    try target.readRgba(pixels);
    return stats;
}

/// The light a point light adds at the centre of pixel (x, y), the shader's formula.
fn pointAt(l: gpu.PointLight, x: usize, y: usize) [3]f32 {
    const dx = @as(f32, @floatFromInt(x)) + 0.5 - l.pos[0];
    const dy = @as(f32, @floatFromInt(y)) + 0.5 - l.pos[1];
    const d = @sqrt(dx * dx + dy * dy) / l.radius;
    if (d >= 1) return .{ 0, 0, 0 };
    const a = std.math.pow(f32, 1 - d, l.falloff) * l.intensity;
    return .{ byte(l.color.r) * a, byte(l.color.g) * a, byte(l.color.b) * a };
}

/// The frame the lit world gives for a uniform `world_color`: world * clamp(ambient + sum of lights).
fn reference(pixels: []u8, ambient: Color, points: []const gpu.PointLight) void {
    for (0..size) |y| for (0..size) |x| {
        var sum = [3]f32{ byte(ambient.r), byte(ambient.g), byte(ambient.b) };
        for (points) |l| {
            const p = pointAt(l, x, y);
            for (&sum, p) |*s, v| s.* += v;
        }
        const world = [3]u8{ world_color.r, world_color.g, world_color.b };
        for (0..3) |c| pixels[(y * size + x) * 4 + c] = toByte(byte(world[c]) * std.math.clamp(sum[c], 0, 1));
        pixels[(y * size + x) * 4 + 3] = 255;
    };
}

const full_world = [_]gpu.World{solid(0, 0, size, size, world_color)};

fn newDrawer(device: gpu.Device, config: gpu.LightConfig) !gpu.Drawer {
    var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{ .max_quads = 64 });
    errdefer drawer.deinit();
    try drawer.enableLighting(config);
    return drawer;
}

test "ambient light alone multiplies the world, with post off" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var drawer = try newDrawer(device, exact);
    defer drawer.deinit();
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    try drawer.warm(.{ .target = target });
    var pixels: [size * size * 4]u8 = undefined;
    var expected: [size * size * 4]u8 = undefined;
    for ([_]Color{ rgb(128, 64, 255), rgb(0, 0, 0), rgb(255, 255, 255), rgb(30, 200, 90) }) |ambient| {
        const stats = try renderLit(&drawer, &target, &full_world, .{ .ambient = ambient }, .{}, &.{}, &pixels);
        reference(&expected, ambient, &.{});
        try expectNear("ambient multiply", &pixels, &expected, 1);
        // Light pass, world pass, and the primary pass of the composite (which runs no effect).
        try std.testing.expectEqual(@as(usize, 3), stats.passes);
        try std.testing.expectEqual(@as(usize, 1), stats.light_passes);
        try std.testing.expectEqual(@as(usize, 0), stats.lights);
    }
}

test "a point light at its centre, half radius, radius and outside matches the reference" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var drawer = try newDrawer(device, exact);
    defer drawer.deinit();
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    try drawer.warm(.{ .target = target });
    var pixels: [size * size * 4]u8 = undefined;
    var expected: [size * size * 4]u8 = undefined;
    const lights = [_]gpu.PointLight{.{ .pos = .{ 32, 32 }, .radius = 24 }};
    const stats = try renderLit(&drawer, &target, &full_world, .{ .ambient = rgb(20, 20, 40), .point = &lights }, .{}, &.{}, &pixels);
    reference(&expected, rgb(20, 20, 40), &lights);
    try expectNear("point light", &pixels, &expected, 3);
    try std.testing.expectEqual(@as(usize, 1), stats.lights);
    // The four sample points the spec names, against the formula: bright centre, a quarter at half radius, the ambient
    // at the radius, the ambient outside.
    const at = struct {
        fn px(p: []const u8, x: usize, y: usize) u8 {
            return p[(y * size + x) * 4];
        }
    }.px;
    const centre = at(&pixels, 32, 32);
    const half = at(&pixels, 32 + 12, 32);
    const edge = at(&pixels, 32 + 23, 32);
    const outside = at(&pixels, 32 + 30, 32);
    try std.testing.expect(centre > half and half > edge and edge >= outside);
    try std.testing.expectEqual(toByte(byte(world_color.r) * byte(20)), outside);
    // Half a radius out (a little more, at the pixel's centre) the light adds (1 - d)^2 to the ambient.
    const d: f32 = 12.5 / 24.0;
    try std.testing.expectApproxEqAbs(@as(f32, @floatFromInt(toByte(byte(world_color.r) * (byte(20) + (1 - d) * (1 - d))))), @as(f32, @floatFromInt(half)), 3);
}

test "two overlapping lights add, and the sum clamps" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var drawer = try newDrawer(device, exact);
    defer drawer.deinit();
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    try drawer.warm(.{ .target = target });
    var pixels: [size * size * 4]u8 = undefined;
    var expected: [size * size * 4]u8 = undefined;
    const lights = [_]gpu.PointLight{
        .{ .pos = .{ 24, 32 }, .radius = 24, .color = rgb(255, 120, 40), .falloff = 1 },
        .{ .pos = .{ 40, 32 }, .radius = 20, .color = rgb(60, 140, 255), .intensity = 0.8 },
        .{ .pos = .{ 32, 32 }, .radius = 30, .intensity = 3, .falloff = 0.5 },
    };
    _ = try renderLit(&drawer, &target, &full_world, .{ .ambient = rgb(10, 10, 10), .point = &lights }, .{}, &.{}, &pixels);
    reference(&expected, rgb(10, 10, 10), &lights);
    try expectNear("overlapping lights", &pixels, &expected, 4);
}

test "a sprite light is a cookie added into the light target" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var drawer = try newDrawer(device, exact);
    defer drawer.deinit();
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    // Four texels: red, green, blue, white (a 2 x 2 cookie drawn at 32 x 32 with point sampling).
    const texels = [_]u8{ 255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 255, 255, 255, 255 };
    const cookie = try drawer.loadRgba(&texels, 2, 2, 8);
    defer drawer.releaseTexture(cookie);
    try drawer.warm(.{ .target = target });
    var pixels: [size * size * 4]u8 = undefined;
    const sprites = [_]gpu.SpriteLight{.{ .texture = cookie, .src = .{ .x = 0, .y = 0, .w = 2, .h = 2 }, .pos = .{ 32, 32 }, .size = .{ 32, 32 }, .intensity = 0.5 }};
    const stats = try renderLit(&drawer, &target, &full_world, .{ .ambient = rgb(40, 40, 40), .sprites = &sprites }, .{}, &.{}, &pixels);
    try std.testing.expectEqual(@as(usize, 1), stats.lights);
    const expect_px = struct {
        fn at(p: []const u8, x: usize, y: usize, light_rgb: [3]u8) !void {
            // light = ambient + texel * 0.5; world * light.
            const world = [3]u8{ world_color.r, world_color.g, world_color.b };
            var want: [3]u8 = undefined;
            for (0..3) |c| want[c] = toByte(byte(world[c]) * std.math.clamp(byte(40) + byte(light_rgb[c]) * 0.5, 0, 1));
            try expectNear("cookie", p[(y * size + x) * 4 ..][0..3], &want, 2);
        }
    }.at;
    try expect_px(&pixels, 24, 24, .{ 255, 0, 0 });
    try expect_px(&pixels, 40, 24, .{ 0, 255, 0 });
    try expect_px(&pixels, 24, 40, .{ 0, 0, 255 });
    try expect_px(&pixels, 40, 40, .{ 255, 255, 255 });
    // Outside the cookie: ambient only.
    try expect_px(&pixels, 4, 4, .{ 0, 0, 0 });
}

test "lights follow the layer's camera" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var drawer = try newDrawer(device, exact);
    defer drawer.deinit();
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    try drawer.warm(.{ .target = target });
    var camera: [size * size * 4]u8 = undefined;
    var manual: [size * size * 4]u8 = undefined;
    // World position (10, 5) at scale 2 and origin (8, 12) is pixel (28, 22); radius 6 is 12 pixels.
    const in_world = [_]gpu.PointLight{.{ .pos = .{ 10, 5 }, .radius = 6, .color = rgb(255, 200, 100) }};
    const in_pixels = [_]gpu.PointLight{.{ .pos = .{ 28, 22 }, .radius = 12, .color = rgb(255, 200, 100) }};
    _ = try renderLit(&drawer, &target, &full_world, .{ .point = &in_world, .origin = .{ 8, 12 }, .scale = 2 }, .{}, &.{}, &camera);
    _ = try renderLit(&drawer, &target, &full_world, .{ .point = &in_pixels }, .{}, &.{}, &manual);
    try expectNear("camera", &camera, &manual, 1);
    var expected: [size * size * 4]u8 = undefined;
    reference(&expected, black, &in_pixels);
    try expectNear("camera reference", &camera, &expected, 3);
}

test "UI after post is not lit, and lit bloom sees the lit image" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var drawer = try newDrawer(device, exact);
    defer drawer.deinit();
    try drawer.enablePost(.{ .quality = .high });
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    try drawer.warm(.{ .target = target });
    var pixels: [size * size * 4]u8 = undefined;
    const bright = [_]gpu.World{solid(0, 0, size, size, rgb(255, 255, 255))};
    const ui_box = [_]gpu.World{solid(4, 4, 8, 8, rgb(12, 34, 56))};
    const params: gpu.PostParams = .{ .bloom = .{ .threshold = 0.1, .intensity = 1 } };
    // Full darkness: the lit image is black, and bloom of black adds nothing; bloom of the unlit white would.
    _ = try renderLit(&drawer, &target, &bright, .{ .ambient = black }, params, &.{.{ .world = &ui_box }}, &pixels);
    for (0..size) |y| for (0..size) |x| {
        const p = pixels[(y * size + x) * 4 ..][0..3];
        if (x >= 4 and x < 12 and y >= 4 and y < 12) {
            try std.testing.expectEqualSlices(u8, &.{ 12, 34, 56 }, p);
        } else {
            try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0 }, p);
        }
    };
    // Lit: a light's disc blooms, so the world beside it is brighter than the lit disc alone would make it.
    const lights = [_]gpu.PointLight{.{ .pos = .{ 40, 40 }, .radius = 16 }};
    _ = try renderLit(&drawer, &target, &bright, .{ .ambient = black, .point = &lights }, params, &.{}, &pixels);
    var plain: [size * size * 4]u8 = undefined;
    _ = try renderLit(&drawer, &target, &bright, .{ .ambient = black, .point = &lights }, .{}, &.{}, &plain);
    var brighter = false;
    for (0..size * size) |i| {
        if (@as(u16, pixels[i * 4]) > @as(u16, plain[i * 4]) + 2) brighter = true;
        try std.testing.expect(@as(u16, pixels[i * 4]) + 1 >= plain[i * 4]);
    }
    try std.testing.expect(brighter);
}

test "an R2 material draws inside the lit world and is lit" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var drawer = try newDrawer(device, exact);
    defer drawer.deinit();
    try drawer.enableMaterials();
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    const texels: [16]u8 = @splat(255);
    const tex = try drawer.loadRgba(&texels, 2, 2, 8);
    defer drawer.releaseTexture(tex);
    try drawer.warm(.{ .target = target });
    const material: gpu.Material = .tint(rgb(255, 0, 0), .multiply);
    const scene = [_]gpu.World{.{ .sprite = .{
        .texture = tex,
        .src = .{ .x = 0, .y = 0, .w = 2, .h = 2 },
        .dst = .{ .x = 0, .y = 0, .w = size, .h = size },
        .tint = rgb(255, 255, 255),
        .material = &material,
    } }};
    var pixels: [size * size * 4]u8 = undefined;
    _ = try renderLit(&drawer, &target, &scene, .{ .ambient = rgb(128, 128, 128) }, .{}, &.{}, &pixels);
    // The tinted red sprite, halved by the ambient light.
    try expectNear("lit material", pixels[(10 * size + 10) * 4 ..][0..3], &.{ 128, 0, 0 }, 2);
}

test "lighting off is the frame without lights: no pass, no target, the same pixels" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const counters = gpu.gpu_counters;
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    var plain_drawer = try gpu.Drawer.init(std.testing.allocator, device, .{ .max_quads = 64 });
    defer plain_drawer.deinit();
    try plain_drawer.warm(.{ .target = target });
    var plain: [size * size * 4]u8 = undefined;
    _ = try composed(&plain_drawer, target, .{ .clear = black, .layers = &.{.{ .world = &full_world }} });
    try target.readRgba(&plain);
    const plain_digest = plain_drawer.frameDigest();

    const lights = [_]gpu.PointLight{.{ .pos = .{ 32, 32 }, .radius = 20 }};
    var pixels: [size * size * 4]u8 = undefined;
    // Never enabled: `lights` does nothing, and the bracket is not a post bracket either.
    var never = try gpu.Drawer.init(std.testing.allocator, device, .{ .max_quads = 64 });
    defer never.deinit();
    try never.warm(.{ .target = target });
    var before = counters.*;
    var stats = try renderLit(&never, &target, &full_world, .{ .point = &lights }, .{}, &.{}, &pixels);
    try std.testing.expectEqual(@as(u64, 0), counters.textures_created - before.textures_created);
    try std.testing.expectEqual(@as(u64, 0), counters.violations - before.violations);
    try std.testing.expectEqual(@as(usize, 1), stats.passes);
    try std.testing.expectEqual(@as(usize, 0), stats.light_passes);
    try std.testing.expectEqual(@as(usize, 0), stats.post_passes);
    try std.testing.expectEqualSlices(u8, &plain, &pixels);
    try std.testing.expectEqual(plain_digest, never.frameDigest());
    try std.testing.expect(never.light.target == null and never.post.world == null);

    // Enabled at the off tier: the same.
    var off = try newDrawer(device, .{ .quality = .off });
    defer off.deinit();
    try off.warm(.{ .target = target });
    before = counters.*;
    stats = try renderLit(&off, &target, &full_world, .{ .point = &lights }, .{}, &.{}, &pixels);
    try std.testing.expectEqual(@as(u64, 0), counters.textures_created - before.textures_created);
    try std.testing.expectEqual(@as(usize, 1), stats.passes);
    try std.testing.expectEqual(@as(usize, 0), stats.light_passes);
    try std.testing.expectEqualSlices(u8, &plain, &pixels);
    try std.testing.expectEqual(plain_digest, off.frameDigest());
    try std.testing.expect(off.light.target == null and off.post.world == null);
}

test "tiers: pass counts, target sizes, light caps and resident memory" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    var drawer = try newDrawer(device, .{ .quality = .off });
    defer drawer.deinit();
    try drawer.warm(.{ .target = target });
    var headless = try gpu.HeadlessDrawer.init(std.testing.allocator, .{ .max_quads = 64 });
    defer headless.deinit();
    try headless.enableLighting(.{ .quality = .off });
    var many: [200]gpu.PointLight = undefined;
    for (&many, 0..) |*l, i| l.* = .{ .pos = .{ @floatFromInt(i % size), @floatFromInt(i / 4 % size) }, .radius = 8 };
    var pixels: [size * size * 4]u8 = undefined;
    const Row = struct { quality: gpu.LightQuality, passes: usize, light_passes: usize, lights: usize, edge: u32 };
    const rows = [_]Row{
        .{ .quality = .off, .passes = 1, .light_passes = 0, .lights = 0, .edge = 0 },
        .{ .quality = .low, .passes = 3, .light_passes = 1, .lights = 32, .edge = 16 },
        .{ .quality = .medium, .passes = 3, .light_passes = 1, .lights = 64, .edge = 32 },
        .{ .quality = .high, .passes = 3, .light_passes = 1, .lights = 128, .edge = 32 },
    };
    for (rows) |row| {
        try drawer.setLightConfig(.{ .quality = row.quality });
        const stats = try renderLit(&drawer, &target, &full_world, .{ .point = &many }, .{}, &.{}, &pixels);
        try std.testing.expectEqual(row.passes, stats.passes);
        try std.testing.expectEqual(row.light_passes, stats.light_passes);
        try std.testing.expectEqual(row.lights, stats.lights);
        try std.testing.expectEqual(if (row.quality == .off) 0 else many.len - row.lights, stats.lights_dropped);
        const sized = drawer.lightTargetSize();
        try std.testing.expectEqual(row.edge, sized[0]);
        try std.testing.expectEqual(row.edge, sized[1]);
        try std.testing.expectEqual(row.edge == 0, drawer.light.bytes() == 0);
        try std.testing.expectEqual(@as(u64, row.edge * row.edge * 4), drawer.light.bytes());
        // The headless path counts the same.
        try headless.setLightConfig(.{ .quality = row.quality });
        var storage: [4]gpu.Layer = undefined;
        const layers = litLayers(&storage, &full_world, .{ .point = &many }, .{}, &.{});
        const dry = try headless.prepare(size, size, .{ .clear = black, .layers = layers });
        try std.testing.expectEqual(row.passes, dry.passes);
        try std.testing.expectEqual(row.light_passes, dry.light_passes);
        try std.testing.expectEqual(row.lights, dry.lights);
        try std.testing.expectEqual(drawer.frameDigest(), headless.digest());
    }
    // Overrides: the cap and the scale are the tier's unless the game says otherwise.
    try drawer.setLightConfig(.{ .quality = .medium, .scale = 0.25, .max_lights = 5 });
    const stats = try renderLit(&drawer, &target, &full_world, .{ .point = &many }, .{}, &.{}, &pixels);
    try std.testing.expectEqual(@as(usize, 5), stats.lights);
    try std.testing.expectEqual(many.len - 5, stats.lights_dropped);
    try std.testing.expectEqual(@as(u32, 16), drawer.lightTargetSize()[0]);
    // Dropping to the off tier gives the target back at the next frame.
    const resident = drawer.residentBytes();
    try drawer.setLightConfig(.{ .quality = .off });
    _ = try renderLit(&drawer, &target, &full_world, .{ .point = &many }, .{}, &.{}, &pixels);
    try std.testing.expect(drawer.light.target == null);
    try std.testing.expect(drawer.residentBytes() < resident);
}

test "the light target is created and resized only at the frame boundary, including on the first lit frame" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const counters = gpu.gpu_counters;
    var drawer = try newDrawer(device, .{ .quality = .high, .scale = 0.5 });
    defer drawer.deinit();
    var small = try gpu.Offscreen.init(device, 64, 64);
    defer small.deinit();
    var wide = try gpu.Offscreen.init(device, 96, 80);
    defer wide.deinit();
    const lights = [_]gpu.PointLight{.{ .pos = .{ 20, 20 }, .radius = 10 }};
    var pixels: [96 * 80 * 4]u8 = undefined;
    var storage: [4]gpu.Layer = undefined;
    const layers = litLayers(&storage, &full_world, .{ .point = &lights }, .{}, &.{});
    // No warm with a lit frame: the first lit frame creates the targets itself, at the boundary.
    var before = counters.*;
    _ = try composed(&drawer, small, .{ .clear = black, .layers = layers });
    try std.testing.expectEqual(@as(u64, 0), counters.violations - before.violations);
    // The world target and the light target.
    try std.testing.expectEqual(@as(u64, 2), counters.textures_created - before.textures_created);
    try std.testing.expectEqual(@as(u32, 1), drawer.light.created);
    try std.testing.expectEqual([2]u32{ 32, 32 }, drawer.lightTargetSize());
    // Same size: nothing is created.
    before = counters.*;
    _ = try composed(&drawer, small, .{ .clear = black, .layers = layers });
    try std.testing.expectEqual(@as(u64, 0), counters.textures_created - before.textures_created);
    // A resize: recreated at the boundary, no violation.
    before = counters.*;
    _ = try composed(&drawer, wide, .{ .clear = black, .layers = layers });
    try wide.readRgba(&pixels);
    try std.testing.expectEqual(@as(u64, 0), counters.violations - before.violations);
    try std.testing.expectEqual([2]u32{ 48, 40 }, drawer.lightTargetSize());
    try std.testing.expectEqual(@as(u32, 2), drawer.light.created);
    // A tier change inside the compose window only records the config; the target follows at the next boundary.
    before = counters.*;
    gpu.Guard.compose_open = true;
    try drawer.setLightConfig(.{ .quality = .low });
    gpu.Guard.compose_open = false;
    try std.testing.expectEqual(@as(u64, 0), counters.textures_created - before.textures_created);
    _ = try composed(&drawer, wide, .{ .clear = black, .layers = layers });
    try std.testing.expectEqual(@as(u64, 0), counters.violations - before.violations);
    try std.testing.expectEqual([2]u32{ 24, 20 }, drawer.lightTargetSize());
    // Enabling inside the compose window is refused: pipelines are not built mid-frame.
    var late = try gpu.Drawer.init(std.testing.allocator, device, .{ .max_quads = 16 });
    defer late.deinit();
    gpu.Guard.compose_open = true;
    defer gpu.Guard.compose_open = false;
    try std.testing.expectError(error.LightingEnabledWhileComposing, late.enableLighting(.{}));
}

test "lights add to the digest: ambient, position and count" {
    var headless = try gpu.HeadlessDrawer.init(std.testing.allocator, .{ .max_quads = 64 });
    defer headless.deinit();
    try headless.enableLighting(.{ .quality = .medium });
    const a = [_]gpu.PointLight{.{ .pos = .{ 10, 10 }, .radius = 8 }};
    const b = [_]gpu.PointLight{.{ .pos = .{ 11, 10 }, .radius = 8 }};
    var storage: [4]gpu.Layer = undefined;
    var seen: [4]u64 = undefined;
    const variants = [_]gpu.LightLayer{
        .{ .point = &a },
        .{ .point = &b },
        .{ .point = &a, .ambient = rgb(1, 0, 0) },
        .{ .point = &(a ++ b) },
    };
    for (variants, &seen) |layer, *digest| {
        const layers = litLayers(&storage, &full_world, layer, .{}, &.{});
        _ = try headless.prepare(size, size, .{ .layers = layers });
        digest.* = headless.digest();
    }
    for (0..seen.len) |i| for (i + 1..seen.len) |j| try std.testing.expect(seen[i] != seen[j]);
    // The same frame again: the same digest.
    const layers = litLayers(&storage, &full_world, variants[0], .{}, &.{});
    _ = try headless.prepare(size, size, .{ .layers = layers });
    try std.testing.expectEqual(seen[0], headless.digest());
}

test "the lights layer is validated in every tier" {
    var headless = try gpu.HeadlessDrawer.init(std.testing.allocator, .{ .max_quads = 64 });
    defer headless.deinit();
    const point = [_]gpu.PointLight{.{ .pos = .{ 10, 10 }, .radius = 8 }};
    for ([_]gpu.LightQuality{ .off, .medium }) |quality| {
        try headless.enableLighting(.{ .quality = quality });
        const lit: gpu.LightLayer = .{ .point = &point };
        // Outside a bracket.
        try std.testing.expectError(error.LightsNotInPost, headless.prepare(size, size, .{ .layers = &.{.{ .lights = lit }} }));
        // Twice in a frame, also in two brackets.
        const twice = [_]gpu.Layer{ .post_world, .{ .lights = lit }, .{ .lights = lit }, .{ .post = .{} } };
        try std.testing.expectError(error.LightsRepeated, headless.prepare(size, size, .{ .layers = &twice }));
        const two_brackets = [_]gpu.Layer{ .post_world, .{ .lights = lit }, .{ .post = .{} }, .post_world, .{ .lights = lit }, .{ .post = .{} } };
        try std.testing.expectError(error.LightsRepeated, headless.prepare(size, size, .{ .layers = &two_brackets }));
        // Layers after the lights (emissive content, drawn unlit) and lights before the world are both fine.
        const late = [_]gpu.Layer{ .post_world, .{ .lights = lit }, .{ .world = &full_world }, .{ .post = .{} } };
        _ = try headless.prepare(size, size, .{ .layers = &late });
        // Bad values, at every tier once lighting is enabled.
        {
            const bad = [_]gpu.PointLight{.{ .pos = .{ 10, 10 }, .radius = 0 }};
            const nan = [_]gpu.PointLight{.{ .pos = .{ std.math.nan(f32), 10 }, .radius = 4 }};
            for ([_]gpu.LightLayer{ .{ .point = &bad }, .{ .point = &nan } }) |layer| {
                const layers = [_]gpu.Layer{ .post_world, .{ .lights = layer }, .{ .post = .{} } };
                try std.testing.expectError(error.InvalidLight, headless.prepare(size, size, .{ .layers = &layers }));
            }
            const layers = [_]gpu.Layer{ .post_world, .{ .lights = .{ .scale = 0 } }, .{ .post = .{} } };
            try std.testing.expectError(error.InvalidLightLayer, headless.prepare(size, size, .{ .layers = &layers }));
        }
        // A valid frame still works after the failures.
        const ok = [_]gpu.Layer{ .post_world, .{ .world = &full_world }, .{ .lights = lit }, .{ .post = .{} } };
        _ = try headless.prepare(size, size, .{ .layers = &ok });
        // Layers after the bracket (the UI) are fine at every tier, including `off` where the bracket is skipped.
        const after = [_]gpu.Layer{ .post_world, .{ .world = &full_world }, .{ .lights = lit }, .{ .post = .{} }, .{ .world = &full_world } };
        _ = try headless.prepare(size, size, .{ .layers = &after });
    }
}

test "light cap overflow drops the rest and counts them" {
    var headless = try gpu.HeadlessDrawer.init(std.testing.allocator, .{ .max_quads = 256 });
    defer headless.deinit();
    try headless.enableLighting(.{ .quality = .medium, .max_lights = 10 });
    var many: [25]gpu.PointLight = undefined;
    for (&many, 0..) |*l, i| l.* = .{ .pos = .{ @floatFromInt(i), 10 }, .radius = 8 };
    var storage: [4]gpu.Layer = undefined;
    const layers = litLayers(&storage, &full_world, .{ .point = &many }, .{}, &.{});
    const stats = try headless.prepare(size, size, .{ .layers = layers });
    try std.testing.expectEqual(@as(usize, 10), stats.lights);
    try std.testing.expectEqual(@as(usize, 15), stats.lights_dropped);
    // Finite inputs whose products overflow are culled, not sent to the GPU.
    const huge = [_]gpu.PointLight{.{ .pos = .{ 1e30, 1e30 }, .radius = 3e38 }};
    const huge_layers = litLayers(&storage, &full_world, .{ .point = &huge, .scale = 1e30 }, .{}, &.{});
    const overflow = try headless.prepare(size, size, .{ .layers = huge_layers });
    try std.testing.expectEqual(@as(usize, 0), overflow.lights);
    // Lights wholly off screen are culled before the cap.
    var far: [30]gpu.PointLight = undefined;
    for (&far) |*l| l.* = .{ .pos = .{ 500, 500 }, .radius = 8 };
    const culled_layers = litLayers(&storage, &full_world, .{ .point = &far }, .{}, &.{});
    const culled = try headless.prepare(size, size, .{ .layers = culled_layers });
    try std.testing.expectEqual(@as(usize, 0), culled.lights);
    try std.testing.expectEqual(@as(usize, 0), culled.lights_dropped);
}

test "many lights are one draw, and a lit frame is steady-state allocation free once warm" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var drawer = try gpu.Drawer.init(counter.allocator(), device, .{ .max_quads = 256 });
    defer drawer.deinit();
    try drawer.enableLighting(.{ .quality = .medium });
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    var many: [60]gpu.PointLight = undefined;
    for (&many, 0..) |*l, i| l.* = .{ .pos = .{ @floatFromInt(i), @floatFromInt(i) }, .radius = 10, .color = rgb(255, @intCast(i * 4), 90) };
    var storage: [4]gpu.Layer = undefined;
    const layers = litLayers(&storage, &full_world, .{ .point = &many, .ambient = rgb(30, 30, 60) }, .{}, &.{});
    try drawer.warm(.{ .target = target, .frame = .{ .clear = black, .layers = layers } });
    const stats = try composed(&drawer, target, .{ .clear = black, .layers = layers });
    // World solid, the multiply, all lights in one run, the composite: four draws.
    try std.testing.expectEqual(@as(usize, 4), stats.draws);
    try std.testing.expectEqual(@as(usize, 60), stats.lights);
    const allocations = counter.allocations;
    const resizes = counter.resize_index;
    for (0..8) |_| _ = try composed(&drawer, target, .{ .clear = black, .layers = layers });
    try drawer.wait();
    try std.testing.expectEqual(allocations, counter.allocations);
    try std.testing.expectEqual(resizes, counter.resize_index);
}

test "the normal-mapped material lights a bumpy sprite and leaves a flat one alone" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var drawer = try newDrawer(device, .{ .quality = .high, .scale = 1 });
    defer drawer.deinit();
    try std.testing.expect(drawer.normalMapsOn());
    const id = try drawer.registerMaterial(.{
        .name = "lit-normal",
        .fragment = host.shaders.lit_normal,
        .fragment_array = host.shaders.lit_normal_array,
        .fragment_straight = host.shaders.lit_normal_straight,
        .fragment_straight_array = host.shaders.lit_normal_straight_array,
        .abi = gpu.material_abi,
        .samplers = 2,
    });
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    // The albedo is mid grey (white would saturate when the material brightens it); the normal map is tilted toward +x (the light's side) on its left half and flat on its right half.
    var albedo: [4 * 4 * 4]u8 = undefined;
    for (0..16) |i| albedo[i * 4 ..][0..4].* = .{ 128, 128, 128, 255 };
    var normals: [4 * 4 * 4]u8 = undefined;
    for (0..4) |y| for (0..4) |x| {
        const at = (y * 4 + x) * 4;
        normals[at..][0..4].* = if (x < 2) .{ 255, 128, 128, 255 } else .{ 128, 128, 255, 255 };
    };
    const tex = try drawer.loadRgba(&albedo, 4, 4, 16);
    defer drawer.releaseTexture(tex);
    const normal_map = try drawer.loadRgba(&normals, 4, 4, 16);
    defer drawer.releaseTexture(normal_map);
    try drawer.warm(.{ .target = target });
    // A light to the right of the sprite, at the sprite's height.
    const lights = [_]gpu.PointLight{.{ .pos = .{ 60, 32 }, .radius = 60, .falloff = 1 }};
    const block = gpu.nearestLights(.{ .ambient = rgb(50, 50, 50), .point = &lights }, .{ 32, 32 }, 1);
    const material = gpu.normalMaterial(id, block, normal_map);
    const sprite = [_]gpu.World{.{ .sprite = .{
        .texture = tex,
        .src = .{ .x = 0, .y = 0, .w = 4, .h = 4 },
        .dst = .{ .x = 0, .y = 0, .w = size, .h = size },
        .tint = rgb(255, 255, 255),
        .material = &material,
    } }};
    var pixels: [size * size * 4]u8 = undefined;
    _ = try renderLit(&drawer, &target, &sprite, .{ .ambient = rgb(50, 50, 50), .point = &lights }, .{}, &.{}, &pixels);
    // The same sprite with a flat-normal map (the material's shading is the identity there).
    var flat_normals: [4 * 4 * 4]u8 = undefined;
    for (0..16) |i| flat_normals[i * 4 ..][0..4].* = .{ 128, 128, 255, 255 };
    const flat_map = try drawer.loadRgba(&flat_normals, 4, 4, 16);
    defer drawer.releaseTexture(flat_map);
    const flat_material = gpu.normalMaterial(id, block, flat_map);
    const flat_sprite = [_]gpu.World{.{ .sprite = .{
        .texture = tex,
        .src = .{ .x = 0, .y = 0, .w = 4, .h = 4 },
        .dst = .{ .x = 0, .y = 0, .w = size, .h = size },
        .tint = rgb(255, 255, 255),
        .material = &flat_material,
    } }};
    var flat: [size * size * 4]u8 = undefined;
    _ = try renderLit(&drawer, &target, &flat_sprite, .{ .ambient = rgb(50, 50, 50), .point = &lights }, .{}, &.{}, &flat);
    // A flat normal gets exactly the flat multiply (the material shades by the ratio to flat lighting). Far from the light,
    // at a low angle, a normal tilted toward it catches more light than a flat one.
    const tilted_px = pixels[(32 * size + 8) * 4];
    const flat_px = flat[(32 * size + 8) * 4];
    try std.testing.expect(tilted_px > flat_px + 8);
    try expectNear("a flat normal is unchanged", pixels[(32 * size + 48) * 4 ..][0..3], flat[(32 * size + 48) * 4 ..][0..3], 1);
}

test "normal maps follow the tier" {
    var headless = try gpu.HeadlessDrawer.init(std.testing.allocator, .{ .max_quads = 16 });
    defer headless.deinit();
    const inner = &headless.inner;
    try std.testing.expect(!inner.normalMapsOn());
    try headless.enableLighting(.{ .quality = .low });
    try std.testing.expect(!inner.normalMapsOn());
    try headless.setLightConfig(.{ .quality = .high });
    try std.testing.expect(inner.normalMapsOn());
    try headless.setLightConfig(.{ .quality = .high, .normal_maps = false });
    try std.testing.expect(!inner.normalMapsOn());
    try headless.setLightConfig(.{ .quality = .off, .normal_maps = true });
    try std.testing.expect(!inner.normalMapsOn());
}

test "layers after the lights draw unlit and still bloom; layers before are lit" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var drawer = try newDrawer(device, exact);
    defer drawer.deinit();
    try drawer.enablePost(.{ .quality = .high });
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    try drawer.warm(.{ .target = target });
    var pixels: [size * size * 4]u8 = undefined;
    const lit_world = [_]gpu.World{solid(0, 0, size, size, rgb(255, 255, 255))};
    const spark = [_]gpu.World{solid(28, 28, 8, 8, rgb(255, 255, 255))};
    const dim = rgb(40, 40, 40);
    // The world is lit by the dim ambient; the spark after the lights keeps its colour (the ambient does not touch it).
    for ([_]gpu.PostParams{ .{}, .{ .bloom = .{ .threshold = 0.5, .intensity = 1 } } }, 0..) |params, round| {
        const layers = [_]gpu.Layer{ .post_world, .{ .world = &lit_world }, .{ .lights = .{ .ambient = dim } }, .{ .world = &spark }, .{ .post = params } };
        _ = try composed(&drawer, target, .{ .clear = black, .layers = &layers });
        try target.readRgba(&pixels);
        try std.testing.expectEqualSlices(u8, &.{ 255, 255, 255 }, pixels[(31 * size + 31) * 4 ..][0..3]);
        const far = pixels[(4 * size + 4) * 4 ..][0..3];
        if (round == 0) {
            try expectNear("the world before the lights is lit by the ambient", far, &.{ 40, 40, 40 }, 1);
        }
        // Next to the spark the bloom adds light; with no bloom the lit world is the ambient there.
        const beside = pixels[(31 * size + 40) * 4];
        if (round == 0) {
            try std.testing.expect(beside <= 41);
        } else {
            try std.testing.expect(beside > 44);
        }
    }
}

test "a layer's camera moves the normal material's lights with it" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var drawer = try newDrawer(device, .{ .quality = .high, .scale = 1 });
    defer drawer.deinit();
    const id = try drawer.registerMaterial(.{
        .name = "lit-normal",
        .fragment = host.shaders.lit_normal,
        .fragment_array = host.shaders.lit_normal_array,
        .fragment_straight = host.shaders.lit_normal_straight,
        .fragment_straight_array = host.shaders.lit_normal_straight_array,
        .abi = gpu.material_abi,
        .samplers = 2,
    });
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    var albedo: [4 * 4 * 4]u8 = undefined;
    for (0..16) |i| albedo[i * 4 ..][0..4].* = .{ 128, 128, 128, 255 };
    var normals: [4 * 4 * 4]u8 = undefined;
    for (0..4) |y| for (0..4) |x| {
        const at = (y * 4 + x) * 4;
        normals[at..][0..4].* = if (x < 2) .{ 255, 128, 128, 255 } else .{ 128, 128, 255, 255 };
    };
    const tex = try drawer.loadRgba(&albedo, 4, 4, 16);
    defer drawer.releaseTexture(tex);
    const normal_map = try drawer.loadRgba(&normals, 4, 4, 16);
    defer drawer.releaseTexture(normal_map);
    try drawer.warm(.{ .target = target });
    const ambient = rgb(50, 50, 50);
    // The same scene in two spaces: target pixels, and a layer whose units are half pixels shifted by an origin.
    const origin = [2]f32{ 10, -6 };
    const scale: f32 = 2;
    const px = [_]gpu.PointLight{ .{ .pos = .{ 60, 32 }, .radius = 60, .falloff = 1 }, .{ .pos = .{ 20, 50 }, .radius = 40, .falloff = 3 } };
    var moved: [2]gpu.PointLight = undefined;
    for (&moved, px) |*m, l| m.* = .{ .pos = .{ (l.pos[0] - origin[0]) / scale, (l.pos[1] - origin[1]) / scale }, .radius = l.radius / scale, .falloff = l.falloff };
    var shots: [2][size * size * 4]u8 = undefined;
    const layers = [2]gpu.LightLayer{ .{ .ambient = ambient, .point = &px }, .{ .ambient = ambient, .point = &moved, .origin = origin, .scale = scale } };
    for (layers, &shots) |layer, *shot| {
        const at: [2]f32 = .{ (32 - layer.origin[0]) / layer.scale, (32 - layer.origin[1]) / layer.scale };
        const block = gpu.nearestLights(layer, at, 1);
        const material = gpu.normalMaterial(id, block, normal_map);
        const sprite = [_]gpu.World{.{ .sprite = .{
            .texture = tex,
            .src = .{ .x = 0, .y = 0, .w = 4, .h = 4 },
            .dst = .{ .x = 0, .y = 0, .w = size, .h = size },
            .tint = rgb(255, 255, 255),
            .material = &material,
        } }};
        _ = try renderLit(&drawer, &target, &sprite, layer, .{}, &.{}, shot);
    }
    try expectNear("a camera on the lights changes nothing", &shots[1], &shots[0], 2);
    // And the shading is not the flat multiply: the bumpy half differs from the flat half.
    try std.testing.expect(shots[0][(32 * size + 8) * 4] != shots[0][(32 * size + 48) * 4]);
}
