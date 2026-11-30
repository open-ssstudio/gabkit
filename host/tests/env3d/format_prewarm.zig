//! The two environment effects use the active format listener to pre-warm their sticky per-slot caches.
const std = @import("std");
const host = @import("gk_host");
const ground = @import("../../src/env3d/ground_fog.zig");
const rain = @import("../../src/env3d/rain.zig");
const testing = std.testing;
const base = @import("rig.zig");
const Rig = base.Rig;
const size = base.size;
const gpu = host.gpu;
const sdl = host.sdl;
const Vec3 = host.scene3d.Vec3;

const off: gpu.PostConfig = .{ .quality = .off };
const hdr: gpu.PostConfig = .{ .quality = .medium, .hdr = true };
const bgra: sdl.SDL_GPUTextureFormat = sdl.SDL_GPU_TEXTUREFORMAT_B8G8R8A8_UNORM;
const srgb: sdl.SDL_GPUTextureFormat = sdl.SDL_GPU_TEXTUREFORMAT_B8G8R8A8_UNORM_SRGB;
const fog_hint: ground.GroundFogHint = .{ .shadows = true, .fx = true, .resolutions = &.{32}, .viewport = .{ size, size } };
const rain_hint: rain.Hint = .{ .resolution = 0, .fog = true };

test "registering env3d prewarms late-built slots immediately and registers each effect once" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    try rig.drawer.enablePost(off);
    const before = rig.drawer.format_listener_count;
    {
        var fog = ground.GroundFogEffect.init(a);
        defer fog.deinit();
        var drops = rain.RainEffect.init();
        defer drops.deinit();
        defer rig.drawer.wait() catch {};
        try fog.prepare(&rig.drawer, fog_hint);
        try drops.prepare(&rig.drawer, rain_hint);
        try rig.drawer.setPostConfig(hdr);
        if (!rig.drawer.hdr_ready) return error.SkipZigTest;
        try rig.drawer.warm(.{ .target = rig.target, .swapchain_format = bgra });
        try testing.expectEqual(@as(u32, 4), fog.pipelineCount());
        try testing.expectEqual(@as(u32, 4), drops.pipelineCount());
        {
            gpu.Guard.compose_open = true;
            defer gpu.Guard.compose_open = false;
            try testing.expectError(error.FormatListenerWhileComposing, fog.listenFormats());
            try testing.expectError(error.FormatListenerWhileComposing, drops.listenFormats());
        }
        const Reentrant = struct {
            fog: *ground.GroundFogEffect,
            drops: *rain.RainEffect,
            checked: bool = false,

            fn notify(owner: *anyopaque, _: *const gpu.hook.FormatChange) gpu.hook.Error!void {
                const self: *@This() = @ptrCast(@alignCast(owner));
                testing.expectError(error.FormatListenerWhileNotifying, self.fog.listenFormats()) catch @panic("fog listened while notifying");
                testing.expectError(error.FormatListenerWhileNotifying, self.drops.listenFormats()) catch @panic("rain listened while notifying");
                self.checked = true;
            }
        };
        var reentrant: Reentrant = .{ .fog = &fog, .drops = &drops };
        try rig.drawer.addFormatListener(.{ .owner = &reentrant, .notify = Reentrant.notify });
        rig.drawer.removeFormatListener(&reentrant);
        try testing.expect(reentrant.checked);
        try fog.listenFormats();
        try drops.listenFormats();
        const formats = [_]sdl.SDL_GPUTextureFormat{ gpu.hooks3d.rgba, bgra, sdl.SDL_GPU_TEXTUREFORMAT_R16G16B16A16_FLOAT };
        for (fog.sets, drops.sets, formats) |fog_set, rain_set, format| {
            try testing.expectEqual(format, fog_set.format);
            try testing.expectEqual(format, rain_set.format);
        }
        try testing.expectEqual(@as(u32, 12), fog.pipelineCount());
        try testing.expectEqual(@as(u32, 12), drops.pipelineCount());
        try fog.listenFormats();
        try drops.listenFormats();
        try testing.expectEqual(before + 2, rig.drawer.format_listener_count);

        // Warm without a scene leaves ensure's scene3d swapchain slot INVALID. The offscreen frame must keep both cached sets.
        const swap = gpu.hook.slot_swapchain;
        const fog_pipes = fog.sets[swap].pipes;
        const rain_streak = drops.sets[swap].streak;
        const rain_splash = drops.sets[swap].splash;
        const fog_settings = try movingFog(rig);
        const rain_settings: rain.Rain3d = .{ .occlusion = null };
        try drawFrame(rig, fog.effect(&fog_settings), drops.effect(&rain_settings));
        try testing.expectEqual(@as(u32, 12), fog.pipelineCount());
        try testing.expectEqual(@as(u32, 12), drops.pipelineCount());
        try testing.expectEqual(fog_pipes, fog.sets[swap].pipes);
        try testing.expectEqual(rain_streak, drops.sets[swap].streak);
        try testing.expectEqual(rain_splash, drops.sets[swap].splash);

        // A real swapchain-slot format change replaces the old variants for both effects.
        try rig.drawer.warm(.{ .target = rig.target, .swapchain_format = srgb });
        try rig.drawer.wait();
        try testing.expectEqual(srgb, fog.sets[gpu.hook.slot_swapchain].format);
        try testing.expectEqual(srgb, drops.sets[gpu.hook.slot_swapchain].format);
        try testing.expectEqual(@as(u32, 12), fog.pipelineCount());
        try testing.expectEqual(@as(u32, 12), drops.pipelineCount());

        fog.unlistenFormats();
        fog.unlistenFormats();
        try testing.expectEqual(before + 1, rig.drawer.format_listener_count);
        try testing.expectEqual(@as(u32, 12), fog.pipelineCount());
        try fog.listenFormats();
    }
    try testing.expectEqual(before, rig.drawer.format_listener_count);
}

fn movingFog(rig: *Rig) !ground.GroundFog3d {
    const pixels: [4][4]u8 = @splat(.{ 0, 160, 100, 255 });
    const velocity = try rig.drawer.loadRgba(std.mem.sliceAsBytes(&pixels), 2, 2, 8);
    return .{
        .resolution = 32,
        .shadows = false,
        .flow = 1,
        .field = .{ .texture = velocity, .rect = .{ -20, -20, 20, 20 } },
    };
}

fn drawFrame(rig: *Rig, fog: gpu.SceneEffect3d, drops: gpu.SceneEffect3d) !void {
    var camera = host.scene3d.Camera.perspective(0.9, 0.5, 0.1, 80, .metal);
    camera.lookAt(Vec3.init(0, 3, 6), Vec3.zero, Vec3.unit_y);
    const geometry = [_]gpu.Instance3d{.{ .mesh = rig.cube }};
    const fog_scene: gpu.Scene3d = .{
        .viewport = .{ .x = 0, .y = 0, .width = size / 2, .height = size },
        .camera = camera,
        .instances = &geometry,
        .effects = &.{fog},
    };
    var rain_scene = fog_scene;
    rain_scene.viewport.?.x = size / 2;
    rain_scene.effects = &.{drops};
    const layers = [_]gpu.Layer{ .post_world, .{ .scene3d = fog_scene }, .{ .scene3d = rain_scene }, .{ .post = .{} } };
    gpu.Guard.compose_open = true;
    defer gpu.Guard.compose_open = false;
    _ = try rig.drawer.render(rig.target, .{ .layers = &layers });
}

test "env3d listener prewarms the first HDR frame and keeps the pipelines through HDR toggles" {
    for ([_]bool{ false, true }) |listening| {
        var counter = testing.FailingAllocator.init(testing.allocator, .{});
        const a = counter.allocator();
        const rig = try Rig.init(a);
        defer rig.deinit(a);
        try rig.drawer.enablePost(off);
        try rig.fx.prepare(&rig.drawer, fog_hint);
        try rig.rain.prepare(&rig.drawer, rain_hint);
        if (listening) {
            try rig.fx.listenFormats();
            try rig.rain.listenFormats();
        }
        const fog = try movingFog(rig);
        const drops: rain.Rain3d = .{ .occlusion = null };
        const violations = gpu.gpu_counters.violations;
        for (0..3) |_| try drawFrame(rig, rig.fx.effect(&fog), rig.rain.effect(&drops));
        try testing.expectEqual(@as(u32, 4), rig.fx.pipelineCount());
        try testing.expectEqual(@as(u32, 4), rig.rain.pipelineCount());

        try rig.drawer.setPostConfig(hdr);
        if (!rig.drawer.hdr_ready) return error.SkipZigTest;
        const before_fog = rig.fx.pipelineCount();
        const before_rain = rig.rain.pipelineCount();
        const slot = gpu.hook.slot_hdr;
        const fog_prewarmed = rig.fx.sets[slot].pipes;
        const rain_streak_prewarmed = rig.rain.sets[slot].streak;
        const rain_splash_prewarmed = rig.rain.sets[slot].splash;
        try drawFrame(rig, rig.fx.effect(&fog), rig.rain.effect(&drops));
        try testing.expect(rig.drawer.hdrActive());
        if (listening) {
            try testing.expectEqual(fog_prewarmed, rig.fx.sets[slot].pipes);
            try testing.expectEqual(rain_streak_prewarmed, rig.rain.sets[slot].streak);
            try testing.expectEqual(rain_splash_prewarmed, rig.rain.sets[slot].splash);
        }
        const fog_created = rig.fx.pipelineCount() - before_fog;
        const rain_created = rig.rain.pipelineCount() - before_rain;
        std.debug.print("env3d first HDR frame (listener {}): ensure created {d} fog / {d} rain pipelines\n", .{ listening, fog_created, rain_created });
        const expected: u32 = if (listening) 0 else 4;
        try testing.expectEqual(expected, fog_created);
        try testing.expectEqual(expected, rain_created);
        try testing.expectEqual(@as(u32, 1), rig.fx.stats(&rig.drawer).fx_scenes);
        try testing.expect(rig.rain.stats(&rig.drawer).streaks > 0);
        for (0..3) |_| try drawFrame(rig, rig.fx.effect(&fog), rig.rain.effect(&drops));

        const fog_pipes = rig.fx.sets[slot].pipes;
        const rain_streak = rig.rain.sets[slot].streak;
        const rain_splash = rig.rain.sets[slot].splash;
        for ([_]gpu.PostConfig{ off, hdr, off, hdr }) |config| {
            const allocations = counter.allocations;
            const resizes = counter.resize_index;
            try rig.drawer.setPostConfig(config);
            try drawFrame(rig, rig.fx.effect(&fog), rig.rain.effect(&drops));
            try testing.expectEqual(config.hdr, rig.drawer.hdrActive());
            try testing.expectEqual(fog_pipes, rig.fx.sets[slot].pipes);
            try testing.expectEqual(rain_streak, rig.rain.sets[slot].streak);
            try testing.expectEqual(rain_splash, rig.rain.sets[slot].splash);
            try testing.expectEqual(allocations, counter.allocations);
            try testing.expectEqual(resizes, counter.resize_index);
        }
        try testing.expectEqual(violations, gpu.gpu_counters.violations);
    }
}

test "format notification FX failures fall back and retry only when that slot changes format" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    try rig.drawer.enablePost(off);
    try rig.fx.prepare(&rig.drawer, .{ .shadows = false, .fx = true, .resolutions = &.{32}, .viewport = .{ size, size } });
    try rig.rain.prepare(&rig.drawer, rain_hint);
    try rig.fx.listenFormats();

    rig.fx.inject_fx_failures = 1;
    try rig.drawer.setPostConfig(hdr);
    if (!rig.drawer.hdr_ready) return error.SkipZigTest;
    try testing.expectEqual(@as(u32, 1), rig.fx.stats(&rig.drawer).fx_prepare_failures);
    const fog = try movingFog(rig);
    var plain = fog;
    plain.flow = 0;
    const drops: rain.Rain3d = .{ .occlusion = null };
    try drawFrame(rig, rig.fx.effect(&plain), rig.rain.effect(&drops));
    try rig.target.readRgba(&rig.pixels);
    const reference = rig.pixels;
    for (0..3) |_| {
        try drawFrame(rig, rig.fx.effect(&fog), rig.rain.effect(&drops));
        try rig.target.readRgba(&rig.pixels);
        try testing.expectEqualSlices(u8, &reference, &rig.pixels);
        const st = rig.fx.stats(&rig.drawer);
        try testing.expectEqual(@as(u32, 1), st.fx_fallbacks);
        try testing.expectEqual(@as(u32, 0), st.fx_scenes);
        try testing.expectEqual(@as(u32, 1), st.fx_prepare_failures);
    }
    try rig.drawer.setPostConfig(off);
    try rig.drawer.setPostConfig(hdr);
    try drawFrame(rig, rig.fx.effect(&fog), rig.rain.effect(&drops));
    try testing.expectEqual(@as(u32, 1), rig.fx.stats(&rig.drawer).fx_fallbacks);
    try testing.expectEqual(@as(u32, 1), rig.fx.stats(&rig.drawer).fx_prepare_failures);

    // Unlike HDR off/on, these are two different valid formats in a single slot.
    rig.fx.inject_fx_failures = 1;
    try rig.drawer.warm(.{ .target = rig.target, .swapchain_format = bgra });
    const slot = gpu.hook.slot_swapchain;
    try testing.expectEqual(bgra, rig.fx.sets[slot].format);
    try testing.expect(rig.fx.sets[slot].pipes[2] == null and rig.fx.sets[slot].failed_fx != 0);
    try testing.expectEqual(@as(u32, 2), rig.fx.stats(&rig.drawer).fx_prepare_failures);
    try rig.drawer.warm(.{ .target = rig.target, .swapchain_format = srgb });
    try testing.expectEqual(srgb, rig.fx.sets[slot].format);
    try testing.expect(rig.fx.sets[slot].pipes[2] != null and rig.fx.sets[slot].failed_fx == 0);
    try testing.expectEqual(@as(u32, 2), rig.fx.stats(&rig.drawer).fx_prepare_failures);
}
