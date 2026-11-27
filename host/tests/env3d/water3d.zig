const std = @import("std");
const host = @import("gk_host");
const water = @import("../../src/env3d/water.zig");
const gpu = host.gpu;
const sdl = host.sdl;
const g3 = host.scene3d;
const testing = std.testing;
const base = @import("rig.zig");

test "water sanitises each scalar and colour limit and preserves in-range values" {
    const nan = std.math.nan(f32);
    const defaults: water.Water3d = .{};
    inline for (.{
        .{ "reflection", 0.0, 1.0, 0.45 },
        .{ "max_height", 0.1, 16.0, 8.0 },
        .{ "surface_epsilon", 0.001, 0.1, 0.035 },
        .{ "hit_tolerance", 0.015, 0.5, 0.15 },
        .{ "ripple_strength", 0.0, 8.0, 3.0 },
        .{ "stretch", 0.0, 0.8, 0.32 },
        .{ "time", -1e6, 1e6, 12.0 },
        .{ "shore_width", 0.0, 4.0, 1.5 },
        .{ "foam_gain", 0.0, 1.0, 0.75 },
    }) |case| {
        const field = case[0];
        const lo: f32 = case[1];
        const hi: f32 = case[2];
        const valid: f32 = case[3];
        const values = [_]f32{ lo - 1, hi + 1, nan, valid };
        const expected = [_]f32{ lo, hi, @field(defaults, field), valid };
        for (values, expected) |value, result| {
            var look = defaults;
            @field(look, field) = value;
            try testing.expectEqual(result, @field(look.sanitized(), field));
        }
    }
    inline for (.{
        .{ "surface_color", 1.0 },
        .{ "reflection_tint", 2.0 },
        .{ "foam_color", 4.0 },
        .{ "ambient", 4.0 },
    }) |case| {
        const field = case[0];
        const hi: f32 = case[1];
        const fallback = @field(defaults, field);
        const valid = [3]f32{ hi * 0.25, hi * 0.5, hi * 0.75 };
        const values = [_][3]f32{ @splat(-1), @splat(hi + 1), @splat(nan), valid };
        const expected = [_][3]f32{ @splat(0), @splat(hi), fallback, valid };
        for (values, expected) |value, result| {
            var look = defaults;
            @field(look, field) = value;
            try testing.expectEqual(result, @field(look.sanitized(), field));
        }
    }
}

test "water sanitises either fog field and lets finite overrides replace the slab cover" {
    const nan = std.math.nan(f32);
    const ground = @import("../../src/env3d/ground_fog.zig");
    const tex: gpu.Texture = .{ .handle = @ptrFromInt(16), .width = 256, .height = 256 };
    const bad_tex: gpu.Texture = .{ .handle = tex.handle, .width = 256, .height = 256, .layers = 2 };
    const valid: ground.GroundFogField = .{ .texture = tex, .rect = .{ -4, -6, 4, 6 } };
    const fields = [_]ground.GroundFogField{
        .{ .texture = tex, .rect = .{ nan, -6, 4, 6 } },
        .{ .texture = tex, .rect = .{ -4, -6, -4, 6 } },
        .{ .texture = tex, .rect = .{ -5000, -6, 5000, 6 } },
        .{ .texture = bad_tex, .rect = valid.rect },
        valid,
    };
    for (fields, 0..) |field, index| {
        const look = (water.Water3d{ .fog_field = field, .ground_fog = .{ .field = field } }).sanitized();
        const expected: ?ground.GroundFogField = if (index + 1 == fields.len) valid else null;
        try testing.expectEqual(expected, look.fog_field);
        try testing.expectEqual(expected, look.ground_fog.?.field);
    }

    const overrides = [_]?f32{ -1, 2, nan, 0.61, null };
    const results = [_]?f32{ 0, 1, null, 0.61, null };
    for (overrides, results) |cover, result| {
        try testing.expectEqual(result, (water.Water3d{ .fog_cover = cover }).sanitized().fog_cover);
    }

    const slabs = [_]ground.GroundFog3d{
        .{ .density = -1, .fog_height = 200 },
        .{ .density = nan, .fog_height = nan },
        .{ .density = 3, .fog_height = 1.4 },
    };
    const defaults: ground.GroundFog3d = .{};
    for (slabs, [_][2]f32{ .{ 0, 100 }, .{ defaults.density, defaults.fog_height }, .{ 3, 1.4 } }) |slab, result| {
        const actual = (water.Water3d{ .ground_fog = slab }).sanitized().ground_fog.?;
        try testing.expectEqual(result, [2]f32{ actual.density, actual.fog_height });
    }

    // The light list is borrowed. Validation of individual entries belongs to reflection acceptance.
    const lights = [_]gpu.Light3d{.{ .position = .{ 0, 1, 0 }, .intensity = 1, .range = 2 }};
    const look = (water.Water3d{ .lights = &lights }).sanitized();
    try testing.expectEqualSlices(gpu.Light3d, &lights, look.lights);
    try testing.expect(look.lights.ptr == &lights);
}

test "setMap copies inputs and rejected changes leave its mask and level intact" {
    var counts = testing.FailingAllocator.init(testing.allocator, .{});
    const a = counts.allocator();
    var w = try water.WaterEffect.init(a);
    defer w.deinit();
    const mask = try a.alloc(u8, water.map_side * water.map_side);
    defer a.free(mask);
    @memset(mask, 1);
    const rect: [4]f32 = .{ -4, -6, 4, 6 };
    const allocations = counts.allocations;
    try w.setMap(rect, 0.125, mask);
    try testing.expectEqual(allocations, counts.allocations);
    @memset(mask, 0);
    try testing.expect(w.contains(.{ 0, 0 }));
    try testing.expect(!w.contains(.{ 4, 0 }));
    try testing.expect(!w.contains(.{ std.math.nan(f32), 0 }));
    try testing.expectError(error.InvalidWaterMap, w.setMap(rect, 1, mask[1..]));
    try testing.expectError(error.InvalidWaterMap, w.setMap(.{ 0, 0, 0, 2 }, 1, mask));
    try testing.expectError(error.InvalidWaterMap, w.setMap(rect, std.math.inf(f32), mask));
    try testing.expect(w.contains(.{ 0, 0 }));
    try testing.expectEqual(@as(f32, 0.125), w.level);
}

test "water prewarms both variants, skips without scene depth, and allocates nothing once warm" {
    var counts = testing.FailingAllocator.init(testing.allocator, .{});
    const a = counts.allocator();
    const rig = try base.Rig.init(a);
    defer rig.deinit(a);
    var w = try water.WaterEffect.init(a);
    defer w.deinit();
    defer rig.drawer.wait() catch {};
    try rig.drawer.enablePost(.{ .quality = .medium, .hdr = false });
    const mask = try a.alloc(u8, water.map_side * water.map_side);
    defer a.free(mask);
    @memset(mask, 255);
    try w.setMap(.{ -5, -5, 5, 5 }, 0.2, mask);
    var cam = g3.Camera.ortho(10, 1, 0.1, 30, .metal);
    cam.lookAt(g3.Vec3.init(4, 7, 8), g3.Vec3.zero, g3.Vec3.unit_y);
    const look: water.Water3d = .{};
    var layers = [_]gpu.Layer{
        w.layer(),
        .post_world,
        .{ .scene3d = .{
            .camera = cam,
            .instances = &.{.{ .mesh = rig.cube }},
        } },
        .{ .post = .{} },
    };
    const frame: gpu.Frame = .{ .layers = &layers };
    // Reserve the renderer's normal geometry buffers in all frame slots without water.
    for (0..gpu.Drawer.frame_slot_count) |_| try rig.render(.{ .layers = layers[1..] });
    const baseline = rig.pixels;
    try w.prepare(&rig.drawer, .{ .drawable = .{ base.size, base.size } });
    try w.listenFormats();
    const before_pipes = w.pipelineCount();
    layers[3].post.effects = &.{w.reflect(&look)};
    try rig.render(frame);
    try testing.expectEqualSlices(u8, &baseline, &rig.pixels);
    try testing.expectEqual(@as(u64, 1), w.stats().missing_depth);
    try testing.expectEqual(@as(u64, 0), w.stats().surface_draws);
    try testing.expectEqual(@as(u64, 1), w.stats().misses);

    layers[2].scene3d.effects = &.{w.surface(&look)};
    const counters = gpu.gpu_counters.*;
    w.begin(-1.0 / 60.0, 0);
    w.begin(0, 0);
    w.addRing(.{ 0, 1 }, 0.5);
    try rig.render(frame);
    try testing.expectEqual(@as(u64, 1), w.stats().surface_draws);
    try testing.expectEqual(@as(u64, 1), w.stats().reflection_draws);
    try testing.expectEqual(@as(u64, 1), w.stats().ripple_steps);
    try testing.expectEqual(before_pipes, w.pipelineCount());
    try testing.expectEqual(counters.textures_created, gpu.gpu_counters.textures_created);
    try testing.expectEqual(counters.buffers_created, gpu.gpu_counters.buffers_created);

    for (0..4) |_| try rig.render(frame);
    const allocations = counts.allocations;
    const resizes = counts.resize_index;
    for (0..8) |i| {
        w.begin(@as(f32, @floatFromInt(i)) / 60, 1);
        w.addRing(.{ 0, 1 }, 0.5);
        try rig.render(frame);
    }
    try testing.expectEqual(allocations, counts.allocations);
    try testing.expectEqual(resizes, counts.resize_index);

    const swap = gpu.hook.slot_swapchain;
    const bgra: sdl.SDL_GPUTextureFormat = sdl.SDL_GPU_TEXTUREFORMAT_B8G8R8A8_UNORM;
    try rig.drawer.warm(.{ .target = rig.target, .swapchain_format = bgra });
    try testing.expect(w.hasFormat(swap, bgra));
    try testing.expect(w.pipelineCount() > before_pipes);
}

test "water skips a second readable scene and counts a missing external layer" {
    const a = testing.allocator;
    const rig = try base.Rig.init(a);
    defer rig.deinit(a);
    var w = try water.WaterEffect.init(a);
    defer w.deinit();
    defer rig.drawer.wait() catch {};
    try rig.drawer.enablePost(.{ .quality = .medium, .hdr = false });
    try w.prepare(&rig.drawer, .{ .drawable = .{ base.size, base.size } });
    const mask = try a.alloc(u8, water.map_side * water.map_side);
    defer a.free(mask);
    @memset(mask, 1);
    try w.setMap(.{ -5, -5, 5, 5 }, 0.2, mask);
    var cam = g3.Camera.ortho(10, 1, 0.1, 30, .metal);
    cam.lookAt(g3.Vec3.init(4, 7, 8), g3.Vec3.zero, g3.Vec3.unit_y);
    const look: water.Water3d = .{};
    const surface = [_]gpu.SceneEffect3d{w.surface(&look)};
    const mirror = [_]gpu.PostEffect{w.reflect(&look)};
    const instances = [_]gpu.Instance3d{.{ .mesh = rig.cube }};
    var layers = [_]gpu.Layer{
        w.layer(),
        .post_world,
        .{ .scene3d = .{ .camera = cam, .instances = &instances, .effects = &surface } },
        .{ .scene3d = .{ .camera = cam, .instances = &instances, .soft_particles = true } },
        .{ .post = .{} },
    };
    try rig.render(.{ .layers = &layers });
    const baseline = rig.pixels;
    const before = w.stats();
    layers[3].scene3d.effects = &surface;
    layers[4].post.effects = &mirror;
    try rig.render(.{ .layers = &layers });
    try testing.expectEqualSlices(u8, &baseline, &rig.pixels);
    try testing.expectEqual(before.surface_rejections + 1, w.stats().surface_rejections);
    try testing.expectEqual(before.misses + 1, w.stats().misses);
    try testing.expectEqual(before.reflection_draws, w.stats().reflection_draws);

    const absent = [_]gpu.Layer{ layers[1], layers[2], layers[4] };
    try rig.render(.{ .layers = &absent });
    try testing.expectEqual(@as(u64, 1), w.stats().missing_layer);
    try testing.expectEqual(before.misses + 2, w.stats().misses);
    try testing.expectEqual(before.reflection_draws, w.stats().reflection_draws);
}

test "rendered water ripple ticks are 60 per second at 144 and 30 Hz" {
    const a = testing.allocator;
    const rig = try base.Rig.init(a);
    defer rig.deinit(a);
    var w = try water.WaterEffect.init(a);
    defer w.deinit();
    defer rig.drawer.wait() catch {};
    try rig.drawer.enablePost(.{ .quality = .medium, .hdr = false });
    try w.prepare(&rig.drawer, .{ .drawable = .{ base.size, base.size } });
    const mask = try a.alloc(u8, water.map_side * water.map_side);
    defer a.free(mask);
    @memset(mask, 1);
    try w.setMap(.{ -5, -5, 5, 5 }, 0, mask);
    const layers = [_]gpu.Layer{w.layer()};
    for ([_]u32{ 144, 30 }) |hz| {
        w.reset();
        const before = w.stats().ripple_steps;
        for (0..hz + 1) |frame| {
            w.begin(@as(f32, @floatFromInt(frame)) / @as(f32, @floatFromInt(hz)), 0.75);
            _ = try rig.drawer.render(rig.target, .{ .layers = &layers });
        }
        const ticks = w.stats().ripple_steps - before;
        try testing.expectEqual(@as(u64, 60), ticks);
        std.debug.print("water ripple clock: {d} steps at {d} Hz\n", .{ ticks, hz });
    }
    for (0..2049) |_| w.addRing(.{ 0, 0 }, 0.5);
    try testing.expectEqual(@as(u64, 1), w.stats().dropped_sources);
}

test "water draws over a floor at exactly its level" {
    const a = testing.allocator;
    const rig = try base.Rig.init(a);
    defer rig.deinit(a);
    var w = try water.WaterEffect.init(a);
    defer w.deinit();
    defer rig.drawer.wait() catch {};
    try rig.drawer.enablePost(.{ .quality = .medium, .hdr = false });
    try w.prepare(&rig.drawer, .{ .drawable = .{ base.size, base.size } });
    const mask = try a.alloc(u8, water.map_side * water.map_side);
    defer a.free(mask);
    @memset(mask, 1);
    try w.setMap(.{ -4, -4, 4, 4 }, 0, mask);
    const bytes = try host.shapes.plane(a, 10, 1, .{ .base_color = .{ 0, 0, 0, 1 } }, &.{});
    defer a.free(bytes);
    const plane = try rig.drawer.loadMesh(bytes, null);
    defer rig.drawer.unloadMesh(plane);
    defer rig.drawer.wait() catch {};
    var cam = g3.Camera.ortho(10, 1, 0.1, 30, .metal);
    cam.lookAt(g3.Vec3.init(4, 7, 8), g3.Vec3.zero, g3.Vec3.unit_y);
    const look: water.Water3d = .{ .surface_color = .{ 0.06, 0.7, 0.1 } };
    var layers = [_]gpu.Layer{
        w.layer(),
        .post_world,
        .{ .scene3d = .{ .camera = cam, .instances = &.{.{ .mesh = plane }} } },
        .{ .post = .{} },
    };
    try rig.render(.{ .layers = &layers });
    const before = rig.px(base.size / 2, base.size / 2)[1];
    layers[2].scene3d.effects = &.{w.surface(&look)};
    try rig.render(.{ .layers = &layers });
    const after = rig.px(base.size / 2, base.size / 2)[1];
    try testing.expect(@as(u16, after) > @as(u16, before) + 50);
}

test "warm replays one ripple output and a cancelled frame preserves its reset" {
    const a = testing.allocator;
    const rig = try base.Rig.init(a);
    defer rig.deinit(a);
    var w = try water.WaterEffect.init(a);
    defer w.deinit();
    defer rig.drawer.wait() catch {};
    try rig.drawer.enablePost(.{ .quality = .medium, .hdr = false });
    try w.prepare(&rig.drawer, .{ .drawable = .{ base.size, base.size } });
    const mask = try a.alloc(u8, water.map_side * water.map_side);
    defer a.free(mask);
    @memset(mask, 1);
    try w.setMap(.{ -5, -5, 5, 5 }, 0, mask);
    const layers = [_]gpu.Layer{w.layer()};
    const frame: gpu.Frame = .{ .layers = &layers };
    _ = try rig.drawer.render(rig.target, frame);

    const r = &w.ripples.?;
    const warmed_texture = r.state[r.history.scratch[0]];
    w.begin(0, 0);
    w.begin(1.0 / 60.0, 0);
    try rig.drawer.warm(.{ .target = rig.target, .frame = frame });
    try testing.expectEqual(@as(u64, 1), w.stats().ripple_steps);
    try testing.expectEqual(warmed_texture, w.rippleTexture().?);
    try testing.expect(!r.history.reset_pending);

    w.reset();
    w.begin(1, 0);
    w.begin(1 + 1.0 / 60.0, 0);
    const previous = r.history.previous;
    const current = r.history.current;
    gpu.Health.quiet = true;
    defer gpu.Health.quiet = false;
    gpu.Health.inject_command_failures = 1;
    defer gpu.Health.inject_command_failures = 0;
    try testing.expectError(error.GpuCommand, rig.drawer.render(rig.target, frame));
    try testing.expectEqual(previous, r.history.previous);
    try testing.expectEqual(current, r.history.current);
    try testing.expectEqual(@as(u64, 1), w.stats().ripple_steps);
    try testing.expect(r.history.reset_pending);

    const reset_texture = r.state[r.history.scratch[0]];
    w.begin(1 + 1.0 / 60.0, 0);
    _ = try rig.drawer.render(rig.target, frame);
    try testing.expectEqual(reset_texture, w.rippleTexture().?);
    try testing.expectEqual(@as(u64, 2), w.stats().ripple_steps);
    try testing.expect(!r.history.reset_pending);
}
