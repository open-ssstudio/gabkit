//! 2D lighting (docs/host.md, "2D lighting"): pixels against CPU references, the light target's lifecycle, tier pass counts,
//! the off-by-default path and the layer's validation.
const std = @import("std");
const host = @import("../root.zig");
const gpu = host.gpu;
const ui = host.ui;
const sdl = host.sdl;
const light = @import("../src/gpu/light.zig");
const builtin_shaders = @import("../src/gpu/builtin_shaders.zig");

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
        // Light pass and the primary pass: with post off the lit world draws straight to the output, with no world target and no composite.
        try std.testing.expectEqual(@as(usize, 2), stats.passes);
        try std.testing.expectEqual(@as(usize, 1), stats.light_passes);
        try std.testing.expectEqual(@as(usize, 0), stats.lights);
    }
}

test "a swapchain format other than RGBA8 gets the light multiply, whichever of lighting and the format came first" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    const bgra = sdl.SDL_GPU_TEXTUREFORMAT_B8G8R8A8_UNORM;
    // A lit frame with post off draws into the primary pass, so that pass's pipelines need the multiply (a lit bracket used to draw into
    // the RGBA8 world target).
    var first = try newDrawer(device, exact);
    defer first.deinit();
    try first.warm(.{ .target = target, .swapchain_format = bgra });
    try std.testing.expect(first.swapchain_pipelines.light.apply != null);
    var second = try gpu.Drawer.init(std.testing.allocator, device, .{ .max_quads = 64 });
    defer second.deinit();
    try second.warm(.{ .target = target, .swapchain_format = bgra });
    try second.enableLighting(exact);
    try std.testing.expect(second.swapchain_pipelines.light.apply != null);
}

test "a lit frame with post off makes no world target; a frame that needs one makes it once and alternating frames keep it" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const counters = gpu.gpu_counters;
    var drawer = try newDrawer(device, exact);
    defer drawer.deinit();
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    var side = try gpu.Offscreen.init(device, 32, 32);
    defer side.deinit();
    const patch = [_]gpu.World{solid(0, 0, 8, 8, rgb(255, 0, 0))};
    const lights = [_]gpu.PointLight{.{ .pos = .{ 32, 32 }, .radius = 40 }};
    const layer: gpu.LightLayer = .{ .ambient = rgb(40, 40, 40), .point = &lights };
    var storage: [8]gpu.Layer = undefined;
    const bracket = litLayers(&storage, &full_world, layer, .{}, &.{});
    var direct_pixels: [size * size * 4]u8 = undefined;
    var other: [size * size * 4]u8 = undefined;

    const first = try composed(&drawer, target, .{ .clear = black, .layers = bracket });
    try target.readRgba(&direct_pixels);
    try std.testing.expect(drawer.post.world == null);
    try std.testing.expect(drawer.light.target != null);
    // The light pass and the primary pass.
    try std.testing.expectEqual(@as(usize, 2), first.passes);

    // Something drew to the output before the bracket, so the bracket keeps its world pass and the composite: the earlier layer's pass, the light
    // pass, the world pass and the composite's pass.
    var early: [8]gpu.Layer = undefined;
    early[0] = .{ .world = &patch };
    @memcpy(early[1..5], bracket);
    const before_world = try composed(&drawer, target, .{ .clear = black, .layers = early[0..5] });
    try std.testing.expectEqual(@as(usize, 4), before_world.passes);
    try std.testing.expect(drawer.post.world != null);

    // The same after an offscreen pass and a `.main` that resumed the primary target: the primary target has started, so no direct draw.
    var resumed: [8]gpu.Layer = undefined;
    resumed[0] = .{ .world = &patch };
    resumed[1] = .{ .offscreen = .{ .target = side, .clear = black } };
    resumed[2] = .{ .world = &patch };
    resumed[3] = .main;
    @memcpy(resumed[4..8], bracket);
    const after_main = try composed(&drawer, target, .{ .clear = black, .layers = &resumed });
    try std.testing.expectEqual(@as(usize, 5), after_main.passes);

    // Frames that alternate keep the world target: nothing is created or released, and the direct frame draws the same pixels.
    const made = drawer.post.created;
    const before = counters.*;
    for (0..4) |_| {
        const direct = try composed(&drawer, target, .{ .clear = black, .layers = bracket });
        try target.readRgba(&other);
        try std.testing.expectEqual(@as(usize, 2), direct.passes);
        try std.testing.expectEqualSlices(u8, &direct_pixels, &other);
        _ = try composed(&drawer, target, .{ .clear = black, .layers = early[0..5] });
    }
    try std.testing.expectEqual(made, drawer.post.created);
    try std.testing.expectEqual(@as(u64, 0), counters.textures_created - before.textures_created);
    try std.testing.expectEqual(@as(u64, 0), counters.violations - before.violations);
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
        .{ .quality = .low, .passes = 2, .light_passes = 1, .lights = 32, .edge = 16 },
        .{ .quality = .medium, .passes = 2, .light_passes = 1, .lights = 64, .edge = 32 },
        .{ .quality = .high, .passes = 2, .light_passes = 1, .lights = 128, .edge = 32 },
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
    // The light target only: a lit frame with post off draws straight to the output and makes no world target.
    try std.testing.expectEqual(@as(u64, 1), counters.textures_created - before.textures_created);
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
    // World solid, the multiply, all lights in one run: three draws (post is off, so there is no composite).
    try std.testing.expectEqual(@as(usize, 3), stats.draws);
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

const hl = gpu.hooklight;
const Shadow2d = gpu.shadow2d.Shadow2d;

const LightProbe = struct {
    formats: [hl.slot_count]sdl.SDL_GPUTextureFormat = @splat(sdl.SDL_GPU_TEXTUREFORMAT_INVALID),
    ensures: usize = 0,
    events: [8]u8 = undefined,
    event_count: usize = 0,
    geometry: hl.Geometry = undefined,
    format: sdl.SDL_GPUTextureFormat = sdl.SDL_GPU_TEXTUREFORMAT_INVALID,
    point: gpu.PointLight = undefined,
    target: ?*sdl.SDL_GPUTexture = null,
    fail_hdr: bool = false,
    fail_prepare: bool = false,

    pub const Settings = struct { fail_accept: bool = false, fail_draw: bool = false };

    fn event(p: *LightProbe, id: u8) void {
        p.events[p.event_count] = id;
        p.event_count += 1;
    }

    pub fn accept(self: *LightProbe, settings: *const Settings, p: *const hl.AcceptParams, out: hl.PayloadWriter) hl.AcceptError!bool {
        self.event(1);
        self.geometry = p.geometry;
        self.point = p.point[0];
        if (settings.fail_accept) return error.OutOfMemory;
        try out.put(@as(u32, @intFromBool(settings.fail_draw)));
        return true;
    }

    pub fn ensure(self: *LightProbe, p: *const hl.EnsureParams) hl.Error!void {
        self.formats = p.formats;
        self.ensures += 1;
        if (self.fail_prepare) return error.EffectFailed;
        if (self.fail_hdr and p.formats[hl.slot_hdr] != sdl.SDL_GPU_TEXTUREFORMAT_INVALID) return error.TextureCreation;
    }

    pub fn resize(self: *LightProbe, p: *const hl.ResizeParams) hl.Error!void {
        self.event(2);
        self.format = p.format;
    }

    pub fn preLight(self: *LightProbe, settings: *const Settings, payload: hl.Payload, p: *const hl.PreLightParams) ?hl.PreLightResult {
        _ = settings;
        _ = payload;
        self.event(3);
        self.target = p.target;
        return .{};
    }

    pub fn draw(self: *LightProbe, payload: hl.Payload, p: *const hl.PassParams) ?u32 {
        self.event(4);
        if (self.target != p.target or self.format != p.light.format or hl.payloadAs(u32, payload).* != 0) return null;
        return 0;
    }
};

test "empty light contributor list preserves lit pixels, passes and digest" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var drawer = try newDrawer(device, exact);
    defer drawer.deinit();
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    const points = [_]gpu.PointLight{.{ .pos = .{ 15, 32 }, .radius = 48 }};
    const layer: gpu.LightLayer = .{ .ambient = rgb(24, 24, 24), .point = &points };
    var before: [size * size * 4]u8 = undefined;
    var after: [size * size * 4]u8 = undefined;
    const a = try renderLit(&drawer, &target, &full_world, layer, .{}, &.{}, &before);
    const digest = drawer.frameDigest();
    // Recorded from the same fixture before the hook existed (668d62b: 0x8569e8bff14bf3d4), then again when a lit frame with post off
    // stopped building a world pass and a composite (the passes are part of the digest).
    try std.testing.expectEqual(@as(u64, 13822744334148910961), digest);
    try std.testing.expectEqual(@as(usize, 3), a.draws);
    try std.testing.expectEqual(@as(usize, 2), a.passes);
    var probe: LightProbe = .{};
    try drawer.prepareLightContributor(hl.contributor(LightProbe, &probe, &.{}, 0), .{});
    defer drawer.releaseLightContributor(&probe);
    var explicit = layer;
    explicit.contributors = &.{};
    const b = try renderLit(&drawer, &target, &full_world, explicit, .{}, &.{}, &after);
    try std.testing.expectEqualSlices(u8, &before, &after);
    try std.testing.expectEqual(a.draws, b.draws);
    try std.testing.expectEqual(a.passes, b.passes);
    try std.testing.expectEqual(@as(usize, 0), probe.event_count);
    try std.testing.expectEqual(digest, drawer.frameDigest());
}

test "light contributor callbacks receive the target, camera, points and HDR format" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var drawer = try newDrawer(device, .{ .quality = .medium });
    defer drawer.deinit();
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    var probe: LightProbe = .{};
    const points = [_]gpu.PointLight{.{ .pos = .{ 15, 32 }, .radius = 48 }};
    const contributor = hl.contributor(LightProbe, &probe, &.{}, 0);
    const layer: gpu.LightLayer = .{ .point = &points, .contributors = &.{contributor}, .origin = .{ 5, -7 }, .scale = 2 };
    try drawer.prepareLightContributor(contributor, .{});
    defer drawer.releaseLightContributor(&probe);
    var pixels: [size * size * 4]u8 = undefined;
    const stats = try renderLit(&drawer, &target, &full_world, layer, .{}, &.{}, &pixels);
    try std.testing.expectEqual(@as(usize, 0), stats.light_contributors_skipped);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4 }, probe.events[0..probe.event_count]);
    try std.testing.expectEqual([2]u32{ 32, 32 }, probe.geometry.size);
    try std.testing.expectEqual([2]f32{ 0.5, 0.5 }, probe.geometry.target_scale);
    try std.testing.expectEqual(layer.origin, probe.geometry.origin);
    try std.testing.expectEqual(layer.scale, probe.geometry.scale);
    try std.testing.expectEqual(gpu.LightQuality.medium, probe.geometry.quality);
    try std.testing.expectEqual(points[0], probe.point);
    try std.testing.expect(probe.target != null);
    try std.testing.expectEqual(@as(sdl.SDL_GPUTextureFormat, sdl.SDL_GPU_TEXTUREFORMAT_R8G8B8A8_UNORM), probe.format);

    try drawer.enablePost(.{ .quality = .medium, .hdr = true });
    if (drawer.postWorldFormat() != sdl.SDL_GPU_TEXTUREFORMAT_R16G16B16A16_FLOAT) return error.SkipZigTest;
    probe.event_count = 0;
    const hdr = try renderLit(&drawer, &target, &full_world, layer, .{}, &.{}, &pixels);
    try std.testing.expectEqual(@as(usize, 0), hdr.light_contributors_skipped);
    try std.testing.expectEqual(@as(usize, 2), probe.ensures);
    try std.testing.expectEqual(@as(sdl.SDL_GPUTextureFormat, sdl.SDL_GPU_TEXTUREFORMAT_R16G16B16A16_FLOAT), probe.formats[hl.slot_hdr]);
    try std.testing.expectEqual(probe.formats[hl.slot_hdr], probe.format);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4 }, probe.events[0..probe.event_count]);

    probe.fail_hdr = true; // A redundant ensure would now also refuse the contribution.
    for ([_]bool{ false, true, false }) |on| {
        try drawer.setPostConfig(.{ .quality = if (on) .medium else .off, .hdr = on });
        probe.event_count = 0;
        const toggled = try renderLit(&drawer, &target, &full_world, layer, .{}, &.{}, &pixels);
        try std.testing.expectEqual(@as(usize, 2), probe.ensures);
        try std.testing.expectEqual(@as(usize, 0), toggled.light_contributors_skipped);
        try std.testing.expectEqual(probe.formats[if (on) hl.slot_hdr else hl.slot_rgba8], probe.format);
        try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4 }, probe.events[0..probe.event_count]);
    }
}

test "unprepared and failing light contributors are skipped and counted" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var drawer = try newDrawer(device, exact);
    defer drawer.deinit();
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    var unprepared: LightProbe = .{};
    var failing: LightProbe = .{};
    var draw_failure: LightProbe = .{};
    const failed_accept = hl.contributor(LightProbe, &failing, &.{ .fail_accept = true }, 0);
    const failed_draw = hl.contributor(LightProbe, &draw_failure, &.{ .fail_draw = true }, 0);
    try drawer.prepareLightContributor(failed_accept, .{});
    defer drawer.releaseLightContributor(&failing);
    try drawer.prepareLightContributor(failed_draw, .{});
    defer drawer.releaseLightContributor(&draw_failure);
    const points = [_]gpu.PointLight{.{ .pos = .{ 15, 32 }, .radius = 48 }};
    const layer: gpu.LightLayer = .{ .point = &points };
    var pixels: [size * size * 4]u8 = undefined;
    var baseline: [size * size * 4]u8 = undefined;
    _ = try renderLit(&drawer, &target, &full_world, layer, .{}, &.{}, &baseline);
    var with_hooks = layer;
    with_hooks.contributors = &.{ hl.contributor(LightProbe, &unprepared, &.{}, 0), failed_accept, failed_draw };
    const stats = try renderLit(&drawer, &target, &full_world, with_hooks, .{}, &.{}, &pixels);
    try std.testing.expectEqual(@as(usize, 3), stats.light_contributors_skipped);
    try std.testing.expectEqual(@as(usize, 0), unprepared.event_count);
    try std.testing.expectEqualSlices(u8, &.{1}, failing.events[0..failing.event_count]);
    try std.testing.expectEqualSlices(u8, &baseline, &pixels);
}

fn redAt(pixels: []const u8, x: usize, y: usize) u8 {
    return pixels[(y * size + x) * 4];
}

test "a shader reload rebuilds the occluded point pipeline and the shadows draw the same" {
    if (comptime !builtin_shaders.live) return error.SkipZigTest;
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{ .max_quads = 64 });
    defer drawer.deinit();
    try drawer.enableLighting(exact);
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    var shadows: Shadow2d = .{};
    defer shadows.deinit(device);
    var walls = [_]gpu.Occluder2d{.{ .shape = .{ .box = .{ .min = .{ 25, 12 }, .max = .{ 29, 52 } } } }};
    const contributor = shadows.contributor(&.{ .occluders = &walls });
    try drawer.prepareLightContributor(contributor, Shadow2d.hint);
    defer drawer.releaseLightContributor(&shadows);
    var points = [_]gpu.PointLight{.{ .pos = .{ 14.5, 32.5 }, .radius = 48, .falloff = 1 }};
    const layer: gpu.LightLayer = .{ .ambient = rgb(24, 24, 24), .point = &points, .contributors = &.{contributor} };
    var first: [size * size * 4]u8 = undefined;
    var second: [size * size * 4]u8 = undefined;
    _ = try renderLit(&drawer, &target, &full_world, layer, .{}, &.{}, &first);
    const old = drawer.light_hooks.occluded[0] orelse drawer.light_hooks.occluded[1] orelse return error.NoOccludedPipeline;
    // A built-in shader changed (the override table's epoch moves): the pipeline is made again.
    builtin_shaders.overrides.epoch +%= 1;
    builtin_shaders.reloads +%= 1;
    _ = try renderLit(&drawer, &target, &full_world, layer, .{}, &.{}, &second);
    const now = drawer.light_hooks.occluded[0] orelse drawer.light_hooks.occluded[1];
    try std.testing.expect(now != null and now.? != old);
    try std.testing.expectEqualSlices(u8, &first, &second);
}

test "point shadows preserve front light and ambient, seal a box, and repeat exactly" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var drawer = try gpu.Drawer.init(counter.allocator(), device, .{ .max_quads = 64 });
    defer drawer.deinit();
    try drawer.enableLighting(exact);
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    var shadows: Shadow2d = .{};
    defer shadows.deinit(device);
    var walls = [_]gpu.Occluder2d{
        .{ .shape = .{ .box = .{ .min = .{ 25, 12 }, .max = .{ 29, 52 } } } },
        .{ .shape = .{ .box = .{ .min = .{ 28, 27 }, .max = .{ 28.5, 37 } } }, .opacity = 0 },
    };
    const contributor = shadows.contributor(&.{ .occluders = &walls });
    try drawer.prepareLightContributor(contributor, Shadow2d.hint);
    defer drawer.releaseLightContributor(&shadows);

    var points = [_]gpu.PointLight{.{ .pos = .{ 14.5, 32.5 }, .radius = 48, .falloff = 1 }};
    var layer: gpu.LightLayer = .{ .ambient = rgb(24, 24, 24), .point = &points };
    var bare: [size * size * 4]u8 = undefined;
    var shaded: [size * size * 4]u8 = undefined;
    var again: [size * size * 4]u8 = undefined;
    _ = try renderLit(&drawer, &target, &full_world, layer, .{}, &.{}, &bare);
    layer.contributors = &.{contributor};
    const stats = try renderLit(&drawer, &target, &full_world, layer, .{}, &.{}, &shaded);
    const digest = drawer.frameDigest();
    try std.testing.expectEqual(@as(usize, 0), stats.light_contributors_skipped);
    try std.testing.expect(@as(u16, redAt(&shaded, 40, 32)) + 50 < redAt(&bare, 40, 32));
    try expectNear("front light", &.{redAt(&shaded, 20, 32)}, &.{redAt(&bare, 20, 32)}, 1);
    try expectNear("ambient in shadow", &.{redAt(&shaded, 40, 32)}, &.{19}, 1);
    _ = try renderLit(&drawer, &target, &full_world, layer, .{}, &.{}, &again);
    try std.testing.expectEqualSlices(u8, &shaded, &again);
    try std.testing.expectEqual(digest, drawer.frameDigest());

    points[0].pos = .{ 27, 32 };
    // The enclosing blocker must survive a closer translucent screen.
    walls[1].opacity = 0.5;
    _ = try renderLit(&drawer, &target, &full_world, layer, .{}, &.{}, &shaded);
    try std.testing.expect(redAt(&shaded, 27, 32) > 100);
    for (0..size) |y| for (0..size) |x| {
        if (x >= 25 and x < 29 and y >= 12 and y < 52) continue;
        try expectNear("light outside closed box", &.{redAt(&shaded, x, y)}, &.{19}, 1);
    };

    var storage: [4]gpu.Layer = undefined;
    const frame: gpu.Frame = .{ .clear = black, .layers = litLayers(&storage, &full_world, layer, .{}, &.{}) };
    try drawer.warm(.{ .target = target, .frame = frame });
    const allocations = counter.allocations;
    const resizes = counter.resize_index;
    const gpu_before = gpu.gpu_counters.*;
    for (0..64) |_| {
        const warm_stats = try composed(&drawer, target, frame);
        try std.testing.expectEqual(@as(usize, 0), warm_stats.light_contributors_skipped);
        try std.testing.expectEqual(@as(usize, 2), warm_stats.passes);
        try std.testing.expectEqual(@as(usize, 3), warm_stats.draws);
    }
    try drawer.wait();
    try std.testing.expectEqual(allocations, counter.allocations);
    try std.testing.expectEqual(resizes, counter.resize_index);
    try std.testing.expectEqual(gpu_before.violations, gpu.gpu_counters.violations);
    try std.testing.expectEqual(gpu_before.pipelines_created, gpu.gpu_counters.pipelines_created);
    try std.testing.expectEqual(gpu_before.textures_created, gpu.gpu_counters.textures_created);
    try std.testing.expectEqual(gpu_before.buffers_created, gpu.gpu_counters.buffers_created);
}

test "point lights beyond the shadow budget stay lit" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var drawer = try newDrawer(device, exact);
    defer drawer.deinit();
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    var shadows: Shadow2d = .{};
    defer shadows.deinit(device);
    const wall = [_]gpu.Occluder2d{.{ .shape = .{ .box = .{ .min = .{ 25, 12 }, .max = .{ 29, 52 } } } }};
    const contributor = shadows.contributor(&.{ .occluders = &wall });
    try drawer.prepareLightContributor(contributor, Shadow2d.hint);
    defer drawer.releaseLightContributor(&shadows);
    var points: [Shadow2d.max_lights + 1]gpu.PointLight = @splat(.{ .pos = .{ 14.5, 32.5 }, .radius = 48, .falloff = 1, .intensity = 0 });
    points[Shadow2d.max_lights].intensity = 1;
    var pixels: [size * size * 4]u8 = undefined;
    const stats = try renderLit(&drawer, &target, &full_world, .{ .point = &points, .contributors = &.{contributor} }, .{}, &.{}, &pixels);
    try std.testing.expectEqual(@as(usize, points.len), stats.lights);
    try std.testing.expectEqual(@as(usize, 1), stats.shadow_lights_dropped);
    try std.testing.expectEqual(@as(usize, 4), stats.draws); // One extra draw switches to the base point pipeline.
    try std.testing.expect(redAt(&pixels, 40, 32) > 70);
}

const BlendLight = struct {
    pipes: hl.FullscreenPipes,
    source: gpu.Texture,

    pub const Settings = struct {};

    pub fn accept(_: *BlendLight, _: *const Settings, _: *const hl.AcceptParams, _: hl.PayloadWriter) hl.AcceptError!bool {
        return true;
    }

    pub fn ensure(self: *BlendLight, p: *const hl.EnsureParams) hl.Error!void {
        try self.pipes.ensure(p, host.shaders.post_copy, 1, 0, &.{ hl.slot_rgba8, hl.slot_hdr });
    }

    pub fn draw(self: *BlendLight, _: hl.Payload, p: *const hl.PassParams) ?u32 {
        const pipe = self.pipes.pipeline(p.light.format_slot) orelse return null;
        sdl.SDL_BindGPUGraphicsPipeline(p.render, pipe);
        sdl.SDL_BindGPUFragmentSamplers(p.render, 0, &.{ .texture = self.source.handle, .sampler = p.nearest }, 1);
        sdl.SDL_DrawGPUPrimitives(p.render, 3, 1, 0, 0);
        return 1;
    }
};

test "light contributors draw after point lights in stable order with their own blend" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var drawer = try newDrawer(device, exact);
    defer drawer.deinit();
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    const red = try drawer.loadRgba(&.{ 64, 0, 0, 0 }, 1, 1, 4);
    defer drawer.releaseTexture(red);
    const half = try drawer.loadRgba(&.{ 128, 128, 128, 255 }, 1, 1, 4);
    defer drawer.releaseTexture(half);
    var add: BlendLight = .{ .source = red, .pipes = .{ .blend = hl.additive_blend } };
    defer add.pipes.deinit(device);
    var multiply: BlendLight = .{ .source = half, .pipes = .{ .blend = .{
        .enable_blend = true,
        .src_color_blendfactor = sdl.SDL_GPU_BLENDFACTOR_DST_COLOR,
        .dst_color_blendfactor = sdl.SDL_GPU_BLENDFACTOR_ZERO,
        .color_blend_op = sdl.SDL_GPU_BLENDOP_ADD,
        .src_alpha_blendfactor = sdl.SDL_GPU_BLENDFACTOR_ZERO,
        .dst_alpha_blendfactor = sdl.SDL_GPU_BLENDFACTOR_ONE,
        .alpha_blend_op = sdl.SDL_GPU_BLENDOP_ADD,
    } } };
    defer multiply.pipes.deinit(device);
    const contributors = [_]gpu.LightContributor{
        hl.contributor(BlendLight, &multiply, &.{}, 5),
        hl.contributor(BlendLight, &add, &.{}, -5),
    };
    for (contributors) |c| try drawer.prepareLightContributor(c, .{});
    defer for (contributors) |c| drawer.releaseLightContributor(c.owner);
    const points = [_]gpu.PointLight{.{ .pos = .{ 32, 32 }, .radius = 32, .intensity = 0.25, .falloff = 0 }};
    var pixels: [size * size * 4]u8 = undefined;
    const stats = try renderLit(&drawer, &target, &full_world, .{ .point = &points, .contributors = &contributors }, .{}, &.{}, &pixels);
    const at = (32 * size + 32) * 4;
    try expectNear("add and multiply the built-in point light", pixels[at..][0..3], &.{ 50, 20, 15 }, 1);
    try std.testing.expectEqual(@as(usize, 5), stats.draws);
    try std.testing.expectEqual(@as(usize, 2), stats.passes);
    try std.testing.expectEqual(@as(usize, 0), stats.light_contributors_skipped);
}

test "polygon shadows respect winding, opacity, self casting and invalid inputs" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var drawer = try newDrawer(device, exact);
    defer drawer.deinit();
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    var shadows: Shadow2d = .{};
    defer shadows.deinit(device);
    const cw: [4][2]f32 = .{ .{ 25, 12 }, .{ 29, 12 }, .{ 29, 52 }, .{ 25, 52 } };
    const ccw: [4][2]f32 = .{ cw[3], cw[2], cw[1], cw[0] };
    const nan = std.math.nan(f32);
    var occluders = [_]gpu.Occluder2d{
        .{ .shape = .{ .polygon = &cw }, .opacity = 0.5, .casts_onto_itself = false },
        .{ .shape = .{ .polygon = &.{ .{ 16, 8 }, .{ nan, 52 }, .{ 16, 52 } } } },
        .{ .shape = .{ .box = .{ .min = .{ 16, 8 }, .max = .{ 18, 52 } } }, .opacity = nan },
    };
    const contributor = shadows.contributor(&.{ .occluders = &occluders });
    try drawer.prepareLightContributor(contributor, Shadow2d.hint);
    defer drawer.releaseLightContributor(&shadows);
    const points = [_]gpu.PointLight{.{ .pos = .{ 14.5, 32.5 }, .radius = 48, .falloff = 0, .intensity = 0.75 }};
    const layer: gpu.LightLayer = .{ .ambient = rgb(24, 24, 24), .point = &points, .contributors = &.{contributor} };
    var clockwise: [size * size * 4]u8 = undefined;
    var counterclockwise: [size * size * 4]u8 = undefined;
    const stats = try renderLit(&drawer, &target, &full_world, layer, .{}, &.{}, &clockwise);
    try std.testing.expectEqual(@as(usize, 0), stats.light_contributors_skipped);
    try expectNear("lit polygon face", &.{redAt(&clockwise, 26, 32)}, &.{169}, 1);
    try expectNear("half opacity", &.{redAt(&clockwise, 40, 32)}, &.{93}, 1);

    occluders[0].shape = .{ .polygon = &ccw };
    _ = try renderLit(&drawer, &target, &full_world, layer, .{}, &.{}, &counterclockwise);
    try std.testing.expectEqualSlices(u8, &clockwise, &counterclockwise);
    occluders[0].casts_onto_itself = true;
    _ = try renderLit(&drawer, &target, &full_world, layer, .{}, &.{}, &counterclockwise);
    try expectNear("shadowed polygon face", &.{redAt(&counterclockwise, 26, 32)}, &.{93}, 1);
}

test "an ensure failure during initial prepare leaves registry capacity available" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var drawer = try newDrawer(device, exact);
    defer drawer.deinit();
    var failed: LightProbe = .{ .fail_prepare = true };
    try std.testing.expectError(error.EffectFailed, drawer.prepareLightContributor(hl.contributor(LightProbe, &failed, &.{}, 0), .{}));
    var probes: [gpu.Drawer.light_contributor_capacity]LightProbe = @splat(.{});
    for (&probes) |*probe| try drawer.prepareLightContributor(hl.contributor(LightProbe, probe, &.{}, 0), .{});
    for (&probes) |*probe| drawer.releaseLightContributor(probe);
}

test "depth-aware PCF keeps light inside a room made of separate thin walls" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var drawer = try newDrawer(device, .{ .quality = .high, .scale = 1 });
    defer drawer.deinit();
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    var shadows: Shadow2d = .{};
    defer shadows.deinit(device);
    const walls = [_]gpu.Occluder2d{
        .{ .shape = .{ .box = .{ .min = .{ 4.4, 5.4 }, .max = .{ 59.4, 6.4 } } } },
        .{ .shape = .{ .box = .{ .min = .{ 4.4, 58.4 }, .max = .{ 59.4, 59.4 } } } },
        .{ .shape = .{ .box = .{ .min = .{ 4.4, 6.4 }, .max = .{ 5.4, 58.4 } } } },
        .{ .shape = .{ .box = .{ .min = .{ 58.4, 6.4 }, .max = .{ 59.4, 58.4 } } } },
    };
    const item = shadows.contributor(&.{ .occluders = &walls });
    try drawer.prepareLightContributor(item, Shadow2d.hint);
    defer drawer.releaseLightContributor(&shadows);
    const points = [_]gpu.PointLight{.{ .pos = .{ 48.4, 28.5 }, .radius = 64, .falloff = 0 }};
    var layer: gpu.LightLayer = .{ .ambient = black, .point = &points };
    var bare: [size * size * 4]u8 = undefined;
    var shaded: [size * size * 4]u8 = undefined;
    _ = try renderLit(&drawer, &target, &full_world, layer, .{}, &.{}, &bare);
    layer.contributors = &.{item};
    _ = try renderLit(&drawer, &target, &full_world, layer, .{}, &.{}, &shaded);
    try std.testing.expect(redAt(&shaded, 48, 28) > 100);
    var worst: f32 = 0;
    for (0..size) |y| for (0..size) |x| {
        if (x >= 4 and x < 59 and y >= 5 and y < 59) continue;
        const lit = redAt(&bare, x, y);
        const shadowed = redAt(&shaded, x, y);
        if (lit == 0) {
            try std.testing.expectEqual(@as(u8, 0), shadowed);
            continue;
        }
        const ratio = @as(f32, @floatFromInt(shadowed)) / @as(f32, @floatFromInt(lit));
        worst = @max(worst, ratio);
    };
    // Every pixel centre outside the outer edges gets at most 2% of the bare point light.
    if (worst > 0.02) std.debug.print("Thin-room light transmission {d:.1}% exceeds 2%\n", .{worst * 100});
    try std.testing.expect(worst <= 0.02);
}

test "point shadow crosses the negative-X angular seam" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var drawer = try newDrawer(device, exact);
    defer drawer.deinit();
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    var shadows: Shadow2d = .{};
    defer shadows.deinit(device);
    const walls = [_]gpu.Occluder2d{.{ .shape = .{ .box = .{ .min = .{ 25, 12 }, .max = .{ 29, 52 } } } }};
    const item = shadows.contributor(&.{ .occluders = &walls });
    try drawer.prepareLightContributor(item, Shadow2d.hint);
    defer drawer.releaseLightContributor(&shadows);
    const points = [_]gpu.PointLight{.{ .pos = .{ 40.5, 32.5 }, .radius = 48, .falloff = 0 }};
    const layer: gpu.LightLayer = .{ .ambient = black, .point = &points, .contributors = &.{item} };
    var pixels: [size * size * 4]u8 = undefined;
    _ = try renderLit(&drawer, &target, &full_world, layer, .{}, &.{}, &pixels);
    try std.testing.expect(redAt(&pixels, 34, 32) > 100);
    try expectNear("both sides of the negative-X seam", &.{ redAt(&pixels, 20, 31), redAt(&pixels, 20, 32), redAt(&pixels, 20, 33) }, &.{ 0, 0, 0 }, 1);
}

test "shadow stats count truncated shapes and whole polygons over the segment budget" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var drawer = try newDrawer(device, exact);
    defer drawer.deinit();
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    var shadows: Shadow2d = .{};
    defer shadows.deinit(device);
    var walls: [Shadow2d.max_occluders + 2]gpu.Occluder2d = @splat(.{ .shape = .{ .box = .{ .min = .{ 25, 12 }, .max = .{ 29, 52 } } } });
    // The first 127 boxes leave room for four edges. Drop the whole pentagon.
    walls[Shadow2d.max_occluders - 1].shape = .{ .polygon = &.{ .{ 32, 12 }, .{ 36, 12 }, .{ 38, 15 }, .{ 36, 18 }, .{ 32, 18 } } };
    var settings: Shadow2d.Settings = .{ .occluders = &walls };
    const item = shadows.contributor(&settings);
    try drawer.prepareLightContributor(item, Shadow2d.hint);
    defer drawer.releaseLightContributor(&shadows);
    const points = [_]gpu.PointLight{.{ .pos = .{ 14.5, 32.5 }, .radius = 48 }};
    const layer: gpu.LightLayer = .{ .point = &points, .contributors = &.{item} };
    var pixels: [size * size * 4]u8 = undefined;
    for (0..2) |_| {
        const stats = try renderLit(&drawer, &target, &full_world, layer, .{}, &.{}, &pixels);
        try std.testing.expectEqual(@as(usize, 2), stats.shadow_occluders_dropped);
        try std.testing.expectEqual(@as(usize, 5), stats.shadow_segments_dropped);
        try std.testing.expectEqual(@as(usize, 0), stats.light_contributors_skipped);
    }
    settings.occluders = walls[0..1];
    const clean = try renderLit(&drawer, &target, &full_world, layer, .{}, &.{}, &pixels);
    try std.testing.expectEqual(@as(usize, 0), clean.shadow_occluders_dropped);
    try std.testing.expectEqual(@as(usize, 0), clean.shadow_segments_dropped);
}

test "shadow atlas skips empty and cached rows, and updates just the changed row" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var drawer = try newDrawer(device, exact);
    defer drawer.deinit();
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    var shadows: Shadow2d = .{};
    defer shadows.deinit(device);
    var walls = [_]gpu.Occluder2d{.{ .shape = .{ .box = .{ .min = .{ 25, 12 }, .max = .{ 29, 52 } } } }};
    const item = shadows.contributor(&.{ .occluders = &walls });
    try drawer.prepareLightContributor(item, Shadow2d.hint);
    defer drawer.releaseLightContributor(&shadows);
    var points = [_]gpu.PointLight{
        .{ .pos = .{ 58.5, 32.5 }, .radius = 8, .falloff = 0 },
        .{ .pos = .{ 14.5, 32.5 }, .radius = 48, .falloff = 0 },
    };
    var layer: gpu.LightLayer = .{ .ambient = black, .point = &points, .contributors = &.{item} };
    var pixels: [size * size * 4]u8 = undefined;
    const row_bytes = Shadow2d.columns * 4;
    const first = try renderLit(&drawer, &target, &full_world, layer, .{}, &.{}, &pixels);
    try std.testing.expectEqual(@as(usize, 1), first.uploads);
    try std.testing.expectEqual(@as(u64, row_bytes), first.upload_bytes - first.vertex_upload_bytes);
    try std.testing.expect(redAt(&pixels, 58, 32) > 100);
    try std.testing.expectEqual(@as(u8, 0), redAt(&pixels, 40, 32));
    const cached = try renderLit(&drawer, &target, &full_world, layer, .{}, &.{}, &pixels);
    try std.testing.expectEqual(@as(usize, 0), cached.uploads);

    walls[0].shape.box.min[1] = 40;
    const changed_wall = try renderLit(&drawer, &target, &full_world, layer, .{}, &.{}, &pixels);
    try std.testing.expectEqual(@as(u64, row_bytes), changed_wall.upload_bytes - changed_wall.vertex_upload_bytes);
    try std.testing.expect(redAt(&pixels, 40, 32) > 100);
    walls[0].shape.box.min[1] = 12;
    _ = try renderLit(&drawer, &target, &full_world, layer, .{}, &.{}, &pixels);

    points[0].radius = 40;
    points[1].intensity = 0; // Falloff and intensity do not change a row's depths.
    const moved = try renderLit(&drawer, &target, &full_world, layer, .{}, &.{}, &pixels);
    try std.testing.expectEqual(@as(usize, 1), moved.uploads);
    try std.testing.expectEqual(@as(u64, row_bytes), moved.upload_bytes - moved.vertex_upload_bytes);
    try std.testing.expectEqual(@as(u8, 0), redAt(&pixels, 20, 32));
    try std.testing.expect(redAt(&pixels, 50, 32) > 100);

    // The atlas row contains blockers now. Returning to empty must not read those texels.
    points[0].pos = .{ 49.5, 56.5 };
    points[0].radius = 2.25;
    const empty = try renderLit(&drawer, &target, &full_world, layer, .{}, &.{}, &pixels);
    try std.testing.expectEqual(@as(usize, 0), empty.uploads);
    try std.testing.expect(redAt(&pixels, 47, 56) > 100);

    layer.origin = .{ 400, 400 };
    const inactive = try renderLit(&drawer, &target, &full_world, layer, .{}, &.{}, &pixels);
    try std.testing.expectEqual(@as(usize, 0), inactive.lights);
    try std.testing.expectEqual(@as(usize, 0), inactive.light_contributors_skipped);
}

test "shadow atlas uploads separated dirty rows as one span and keeps the clean row between them" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var drawer = try newDrawer(device, exact);
    defer drawer.deinit();
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    var shadows: Shadow2d = .{};
    defer shadows.deinit(device);
    const walls = [_]gpu.Occluder2d{.{ .shape = .{ .box = .{ .min = .{ 25, 12 }, .max = .{ 29, 52 } } } }};
    const item = shadows.contributor(&.{ .occluders = &walls });
    try drawer.prepareLightContributor(item, Shadow2d.hint);
    defer drawer.releaseLightContributor(&shadows);
    // All three lights reach the wall from the right, so every row holds blockers.
    var points = [_]gpu.PointLight{
        .{ .pos = .{ 40.5, 20.5 }, .radius = 30, .falloff = 0 },
        .{ .pos = .{ 58.5, 32.5 }, .radius = 40, .falloff = 0 },
        .{ .pos = .{ 40.5, 44.5 }, .radius = 30, .falloff = 0 },
    };
    const layer: gpu.LightLayer = .{ .ambient = black, .point = &points, .contributors = &.{item} };
    var pixels: [size * size * 4]u8 = undefined;
    const row_bytes = Shadow2d.columns * 4;
    const first = try renderLit(&drawer, &target, &full_world, layer, .{}, &.{}, &pixels);
    try std.testing.expectEqual(@as(usize, 1), first.uploads);
    try std.testing.expectEqual(@as(u64, 3 * row_bytes), first.upload_bytes - first.vertex_upload_bytes);
    try std.testing.expect(redAt(&pixels, 35, 32) > 100);
    try std.testing.expectEqual(@as(u8, 0), redAt(&pixels, 20, 32));

    // Rows 0 and 2 change and row 1 stays cached: one copy covers rows 0..2, and row 1's
    // CPU mirror still matches the GPU, so the middle light stays blocked by the wall.
    points[0].radius = 28;
    points[2].radius = 28;
    const split = try renderLit(&drawer, &target, &full_world, layer, .{}, &.{}, &pixels);
    try std.testing.expectEqual(@as(usize, 1), split.uploads);
    try std.testing.expectEqual(@as(u64, 3 * row_bytes), split.upload_bytes - split.vertex_upload_bytes);
    try std.testing.expect(redAt(&pixels, 35, 32) > 100);
    try std.testing.expectEqual(@as(u8, 0), redAt(&pixels, 20, 32));

    const cached = try renderLit(&drawer, &target, &full_world, layer, .{}, &.{}, &pixels);
    try std.testing.expectEqual(@as(usize, 0), cached.uploads);
}

/// Downloads the whole shadow atlas (columns x max_lights RGBA8) into `out`.
fn readAtlas(device: gpu.Device, atlas: *sdl.SDL_GPUTexture, out: *[Shadow2d.max_lights][Shadow2d.columns][4]u8) !void {
    const bytes = @sizeOf(@TypeOf(out.*));
    const transfer = try device.transfer(sdl.SDL_GPU_TRANSFERBUFFERUSAGE_DOWNLOAD, bytes);
    defer sdl.SDL_ReleaseGPUTransferBuffer(device.handle, transfer);
    const cmd = try device.command();
    const copy = sdl.SDL_BeginGPUCopyPass(cmd) orelse return error.CopyPass;
    sdl.SDL_DownloadFromGPUTexture(copy, &.{ .texture = atlas, .w = Shadow2d.columns, .h = Shadow2d.max_lights, .d = 1 }, &.{ .transfer_buffer = transfer });
    sdl.SDL_EndGPUCopyPass(copy);
    const fence = device.submitFenced(cmd) orelse return error.GpuSubmit;
    defer sdl.SDL_ReleaseGPUFence(device.handle, fence);
    if (!device.waitFence(fence)) return error.GpuWait;
    const raw: [*]const u8 = @ptrCast(sdl.SDL_MapGPUTransferBuffer(device.handle, transfer, false) orelse return error.TransferMap);
    defer sdl.SDL_UnmapGPUTransferBuffer(device.handle, transfer);
    @memcpy(std.mem.asBytes(out), raw[0..bytes]);
}

test "shadow atlas span upload rewrites empty rows inside the span with the CPU mirror and matches a full upload" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var drawer = try newDrawer(device, exact);
    defer drawer.deinit();
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    var shadows: Shadow2d = .{};
    defer shadows.deinit(device);
    const walls = [_]gpu.Occluder2d{.{ .shape = .{ .box = .{ .min = .{ 25, 12 }, .max = .{ 29, 52 } } } }};
    const item = shadows.contributor(&.{ .occluders = &walls });
    try drawer.prepareLightContributor(item, Shadow2d.hint);
    defer drawer.releaseLightContributor(&shadows);
    // Ten lights to the right of the wall: every row holds blockers.
    var points: [10]gpu.PointLight = undefined;
    for (&points, 0..) |*pt, i| pt.* = .{ .pos = .{ 40.5, 14.5 + 4 * @as(f32, @floatFromInt(i)) }, .radius = 30, .falloff = 0 };
    const layer: gpu.LightLayer = .{ .ambient = black, .point = &points, .contributors = &.{item} };
    var pixels: [size * size * 4]u8 = undefined;
    const row_bytes = Shadow2d.columns * 4;
    const first = try renderLit(&drawer, &target, &full_world, layer, .{}, &.{}, &pixels);
    try std.testing.expectEqual(@as(u64, 10 * row_bytes), first.upload_bytes - first.vertex_upload_bytes);

    // Rows 3..8 move far from the wall and become empty: nothing is uploaded, so the GPU rows keep the stale blockers.
    for (points[3..9]) |*pt| pt.* = .{ .pos = .{ 58.5, 56.5 }, .radius = 2.25, .falloff = 0 };
    const emptied = try renderLit(&drawer, &target, &full_world, layer, .{}, &.{}, &pixels);
    try std.testing.expectEqual(@as(usize, 0), emptied.uploads);
    try std.testing.expectEqual(@as(u32, 0b1_1111_1000), shadows.empty_rows & 0x3FF);
    var gpu_rows: [Shadow2d.max_lights][Shadow2d.columns][4]u8 = undefined;
    try readAtlas(device, shadows.atlas.?, &gpu_rows);
    try std.testing.expect(!std.mem.eql(u8, std.mem.asBytes(&gpu_rows[4]), std.mem.asBytes(&shadows.pixels[4])));

    // Rows 2 and 9 change, rows 3..8 stay empty: one copy covers rows 2..9 and rewrites the empty rows.
    points[2].radius = 28;
    points[9].radius = 28;
    const span = try renderLit(&drawer, &target, &full_world, layer, .{}, &.{}, &pixels);
    try std.testing.expectEqual(@as(usize, 1), span.uploads);
    try std.testing.expectEqual(@as(u64, 8 * row_bytes), span.upload_bytes - span.vertex_upload_bytes);
    try readAtlas(device, shadows.atlas.?, &gpu_rows);
    for (2..10) |r| try std.testing.expectEqualSlices(u8, std.mem.asBytes(&shadows.pixels[r]), std.mem.asBytes(&gpu_rows[r]));
    // Rows 0 and 1 were not in the span and still match their earlier upload; empty rows hold the no-blocker texel.
    for (0..2) |r| try std.testing.expectEqualSlices(u8, std.mem.asBytes(&shadows.pixels[r]), std.mem.asBytes(&gpu_rows[r]));
    for (3..9) |r| for (gpu_rows[r]) |texel| try std.testing.expectEqual([4]u8{ 127, 255, 255, 0 }, texel);
    // The empty lights draw without blockers and the wall still shades the others.
    try std.testing.expect(redAt(&pixels, 57, 56) > 100);
    try std.testing.expect(redAt(&pixels, 35, 14) > 100);
    try std.testing.expectEqual(@as(u8, 0), redAt(&pixels, 20, 32));

    // A fresh instance uploading the same lights in one full upload gives the same texels in rows 0..9.
    var fresh: Shadow2d = .{};
    defer fresh.deinit(device);
    const fresh_item = fresh.contributor(&.{ .occluders = &walls });
    try drawer.prepareLightContributor(fresh_item, Shadow2d.hint);
    defer drawer.releaseLightContributor(&fresh);
    const fresh_layer: gpu.LightLayer = .{ .ambient = black, .point = &points, .contributors = &.{fresh_item} };
    _ = try renderLit(&drawer, &target, &full_world, fresh_layer, .{}, &.{}, &pixels);
    var full_rows: [Shadow2d.max_lights][Shadow2d.columns][4]u8 = undefined;
    try readAtlas(device, fresh.atlas.?, &full_rows);
    for (0..10) |r| try std.testing.expectEqualSlices(u8, std.mem.asBytes(&full_rows[r]), std.mem.asBytes(&gpu_rows[r]));
}

const AngularBinProbe = struct {
    pub const Settings = struct {};
    const texels = blk: {
        var pixels: [Shadow2d.columns][4]u8 = undefined;
        for (&pixels, 0..) |*entry, i| entry.* = if ((i / 2) % 2 == 0) .{ 0, 0, 255, 0 } else .{ 127, 255, 255, 0 };
        break :blk pixels;
    };
    atlas: *sdl.SDL_GPUTexture,

    pub fn ensure(_: *AngularBinProbe, _: *const hl.EnsureParams) hl.Error!void {}

    pub fn accept(_: *AngularBinProbe, _: *const Settings, _: *const hl.AcceptParams, _: hl.PayloadWriter) hl.AcceptError!bool {
        return true;
    }

    pub fn preLight(p: *AngularBinProbe, _: *const Settings, _: hl.Payload, ctx: *const hl.PreLightParams) ?hl.PreLightResult {
        ctx.scratch.uploadRgba8(.{ .texture = p.atlas, .w = Shadow2d.columns, .h = 1, .d = 1 }, std.mem.sliceAsBytes(&texels)) catch return null;
        return .{ .point_occlusion = .{ .texture = p.atlas, .columns = Shadow2d.columns, .rows = 1 } };
    }

    pub fn draw(_: *AngularBinProbe, _: hl.Payload, _: *const hl.PassParams) ?u32 {
        return 0;
    }
};

test "point shader selects the CPU diamond bins across all quadrants" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var drawer = try newDrawer(device, exact);
    defer drawer.deinit();
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    var probe: AngularBinProbe = .{ .atlas = try device.image(Shadow2d.columns, 1, 1, sdl.SDL_GPU_TEXTUREFORMAT_R8G8B8A8_UNORM, sdl.SDL_GPU_TEXTUREUSAGE_SAMPLER, false) };
    defer sdl.SDL_ReleaseGPUTexture(device.handle, probe.atlas);
    const item = hl.contributor(AngularBinProbe, &probe, &.{}, 0);
    try drawer.prepareLightContributor(item, .{ .scratch_bytes = @sizeOf(@TypeOf(AngularBinProbe.texels)) });
    defer drawer.releaseLightContributor(&probe);
    const points = [_]gpu.PointLight{.{ .pos = .{ 32, 32 }, .radius = 32, .falloff = 0 }};
    var pixels: [size * size * 4]u8 = undefined;
    _ = try renderLit(&drawer, &target, &full_world, .{ .ambient = black, .point = &points, .contributors = &.{item} }, .{}, &.{}, &pixels);
    var checked: usize = 0;
    for (0..size) |y| for (0..size) |x| {
        const dx = @as(f64, @floatFromInt(x)) - 31.5;
        const dy = @as(f64, @floatFromInt(y)) - 31.5;
        if (dx * dx + dy * dy >= 31 * 31) continue;
        const u = @abs(dy) / (@abs(dx) + @abs(dy));
        const quarter = if (dy > 0) (if (dx > 0) u else 2 - u) else (if (dx > 0) 4 - u else 2 + u);
        const column = quarter * (Shadow2d.columns / 4);
        // True mediump devices may round to a neighbouring bin very close to an edge.
        if (@abs(column - @round(column)) < 0.25) continue;
        const index: usize = @intFromFloat(@floor(column));
        try std.testing.expectEqual(AngularBinProbe.texels[index][0] != 0, redAt(&pixels, x, y) > 100);
        checked += 1;
    };
    try std.testing.expect(checked >= 1000);
}

fn splitTexel(pixels: []const u8, width: usize, x: usize, y: usize) [3]u8 {
    const at = (y * width + x) * 4;
    return .{ pixels[at], pixels[at + 1], pixels[at + 2] };
}

fn expectColor(label: []const u8, actual: [3]u8, expected: [3]u8, tolerance: u8) !void {
    for (actual, expected) |a, e| {
        if ((if (a > e) a - e else e - a) > tolerance) {
            std.debug.print("{s}: got {any}, expected {any}\n", .{ label, actual, expected });
            return error.PixelMismatch;
        }
    }
}

// Android surface scale (docs/host.md "Surface scale"): the frame is laid out in the window's 100 x 100 pixels and the swapchain
// texture is 80 x 80 (scale 0.8). Everything must land where the layout says, scaled, and the whole layout must be on the texture.
test "a frame laid out in window pixels fills a smaller target through post, world and light, uncropped and aligned" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var drawer = try newDrawer(device, exact);
    defer drawer.deinit();
    try drawer.enablePost(.{ .quality = .medium, .bloom_mips = 0 });
    const layout = [2]u32{ 100, 100 };
    const tex = 80;
    var target = try gpu.Offscreen.init(device, tex, tex);
    defer target.deinit();
    try drawer.warm(.{ .target = target });
    var pixels: [tex * tex * 4]u8 = undefined;

    // The world: blue everywhere, red over the lower right quarter of the layout (50..100).
    const red = rgb(255, 0, 0);
    const blue = rgb(0, 0, 255);
    const scene = [_]gpu.World{ solid(0, 0, 100, 100, blue), solid(50, 50, 50, 50, red) };
    {
        const layers = [_]gpu.Layer{ .post_world, .{ .world = &scene }, .{ .post = .{ .tonemap = .none } } };
        gpu.Guard.compose_open = true;
        defer gpu.Guard.compose_open = false;
        _ = try drawer.renderLaidOut(target, layout, .{ .clear = black, .layers = &layers });
    }
    try target.readRgba(&pixels);
    try expectColor("top left", splitTexel(&pixels, tex, 0, 0), .{ 0, 0, 255 }, 2);
    try expectColor("blue before the red edge, x", splitTexel(&pixels, tex, 37, 60), .{ 0, 0, 255 }, 2);
    try expectColor("red after the edge, x", splitTexel(&pixels, tex, 43, 60), .{ 255, 0, 0 }, 2);
    try expectColor("blue before the red edge, y", splitTexel(&pixels, tex, 60, 37), .{ 0, 0, 255 }, 2);
    try expectColor("red after the edge, y", splitTexel(&pixels, tex, 60, 43), .{ 255, 0, 0 }, 2);
    try expectColor("bottom right corner", splitTexel(&pixels, tex, tex - 1, tex - 1), .{ 255, 0, 0 }, 2);
    try expectColor("top right corner", splitTexel(&pixels, tex, tex - 1, 0), .{ 0, 0, 255 }, 2);

    // The lit world: ambient 64 and a point light at layout (75, 75), radius 40, so at texel (60, 60), radius 32.
    const lit_world = [_]gpu.World{solid(0, 0, 100, 100, world_color)};
    const points = [_]gpu.PointLight{.{ .pos = .{ 75, 75 }, .radius = 40, .falloff = 1 }};
    {
        const layers = [_]gpu.Layer{ .post_world, .{ .world = &lit_world }, .{ .lights = .{ .ambient = rgb(64, 64, 64), .point = &points } }, .{ .post = .{ .tonemap = .none } } };
        gpu.Guard.compose_open = true;
        defer gpu.Guard.compose_open = false;
        _ = try drawer.renderLaidOut(target, layout, .{ .clear = black, .layers = &layers });
    }
    try target.readRgba(&pixels);
    const centre = splitTexel(&pixels, tex, 60, 60);
    const left = splitTexel(&pixels, tex, 42, 60);
    const right = splitTexel(&pixels, tex, 78, 60);
    const up = splitTexel(&pixels, tex, 60, 42);
    const down = splitTexel(&pixels, tex, 60, 78);
    // Brightest at the light, the same at equal distances (a shifted or stretched light target breaks this), dark far from it.
    try expectColor("light centre", centre, .{ world_color.r, world_color.g, world_color.b }, 12);
    try expectColor("light, left and right", left, right, 6);
    try expectColor("light, up and down", up, down, 6);
    try expectColor("light, horizontal and vertical", left, up, 6);
    try std.testing.expect(left[0] < centre[0] - 4);
    const far = splitTexel(&pixels, tex, 4, 4);
    try expectColor("ambient only", far, .{ world_color.r / 4, world_color.g / 4, world_color.b / 4 }, 4);
    // The light target must not stop short of the right and bottom edges: the corner beyond the radius is ambient, not black.
    try expectColor("ambient at the lower left", splitTexel(&pixels, tex, 4, tex - 5), .{ world_color.r / 4, world_color.g / 4, world_color.b / 4 }, 4);
    try expectColor("ambient at the upper right", splitTexel(&pixels, tex, tex - 5, 4), .{ world_color.r / 4, world_color.g / 4, world_color.b / 4 }, 4);
}
