//! Rain as an environment effect (docs/3d.md "Rain (G3-5b)"): the CPU half on a `HeadlessDrawer` (the settings, the counters, the occlusion request, how
//! the effect and `Scene3d.wet` share one map) and, on the GPU (lavapipe in CI), the drops, the map the effect asks for, a pre-warmed first frame's
//! creation freedom and the steady state's allocation freedom. The wet surfaces and the map's own schedule are the host's (`tests/wet3d.zig`).
const std = @import("std");
const host = @import("gk_host");
const env = @import("../../src/env3d/rain.zig");
const gpu = host.gpu;
const sdl = host.sdl;
const g3 = host.scene3d;
const Vec3 = g3.Vec3;
const Mat4 = g3.Mat4;
const base = @import("rig.zig");
const size = base.size;

const testing = std.testing;

fn camera() g3.Camera {
    var cam = g3.Camera.perspective(0.9, 1.0, 0.1, 100, .metal);
    cam.lookAt(Vec3.init(0, 6, 10), Vec3.zero, Vec3.unit_y);
    return cam;
}

/// A ground, a roof slab marked as an occluder, a sun and an ambient: the scene the host's wet tests use.
const Headless = struct {
    h: gpu.HeadlessDrawer,
    list: [2]gpu.Instance3d,
    fx: env.RainEffect = env.RainEffect.init(),

    fn init(a: std.mem.Allocator) !*Headless {
        const r = try a.create(Headless);
        errdefer a.destroy(r);
        r.fx = env.RainEffect.init();
        r.h = try gpu.HeadlessDrawer.init(a, .{ .max_quads = 16 });
        errdefer r.h.deinit();
        const bytes = try host.shapes.cube(a, 1, .{}, &.{});
        defer a.free(bytes);
        const mesh = try r.h.loadMesh(bytes, null);
        r.list[0] = .{ .mesh = mesh, .world = Mat4.fromTrs(.{ .translation = Vec3.init(0, -0.1, 0), .scale = Vec3.init(40, 0.2, 40) }) };
        r.list[1] = .{ .mesh = mesh, .world = Mat4.fromTrs(.{ .translation = Vec3.init(0, 3, 0), .scale = Vec3.init(4, 0.2, 4) }), .occluder = true };
        return r;
    }

    fn deinit(r: *Headless, a: std.mem.Allocator) void {
        r.h.deinit();
        a.destroy(r);
    }

    fn scene(r: *Headless, wet: ?gpu.Wet3d, fx: []const gpu.SceneEffect3d) gpu.Scene3d {
        return .{
            .camera = camera(),
            .lighting = .{ .sun = .{ .direction = .{ 0.2, -1, -0.3 }, .intensity = 2 }, .ambient = .{ .flat = .{ 0.2, 0.2, 0.2 } } },
            .instances = &r.list,
            .shadows = .{},
            .wet = wet,
            .effects = fx,
        };
    }

    /// One frame of `sc` (or of the layers) and the effect's counters of it.
    fn prepare(r: *Headless, sc: gpu.Scene3d) !void {
        const layers = [_]gpu.Layer{.{ .scene3d = sc }};
        _ = try r.h.prepare(128, 128, .{ .layers = &layers });
    }
};

test "no rain counts nothing and a rain scene counts its parts" {
    const a = testing.allocator;
    const r = try Headless.init(a);
    defer r.deinit(a);
    try r.prepare(r.scene(null, &.{}));
    try testing.expectEqual(@as(u32, 0), r.fx.stats(&r.h.inner).scenes);
    const rain: env.Rain3d = .{ .intensity = 1 };
    try r.prepare(r.scene(rain.wetFor(.{}), &.{r.fx.effect(&rain)}));
    try testing.expectEqual(@as(u32, 1), r.fx.stats(&r.h.inner).scenes);
    try testing.expect(r.fx.stats(&r.h.inner).streaks > 100);
    try testing.expect(r.fx.stats(&r.h.inner).splashes > 10);
    // The effect asked for the map: only the marked slab is a caster, not the ground.
    const st = r.h.scene3dStats();
    try testing.expectEqual(@as(u32, 1), st.occlusion_scenes);
    try testing.expectEqual(@as(u32, 1), st.occlusion_casters);
    try testing.expect(st.occlusion_bytes > 0);
}

test "streak and splash counts scale with intensity; zero intensity draws none but still asks for the map" {
    const a = testing.allocator;
    const r = try Headless.init(a);
    defer r.deinit(a);
    var rain: env.Rain3d = .{ .intensity = 0.5 };
    try r.prepare(r.scene(null, &.{r.fx.effect(&rain)}));
    const half = r.fx.stats(&r.h.inner);
    rain.intensity = 1;
    try r.prepare(r.scene(null, &.{r.fx.effect(&rain)}));
    const full = r.fx.stats(&r.h.inner);
    try testing.expect(full.streaks > half.streaks);
    try testing.expect(full.splashes >= half.splashes);
    // Drying out: no drops, but what is under a roof stays dry, so the map is still wanted.
    rain.intensity = 0;
    try r.prepare(r.scene(null, &.{r.fx.effect(&rain)}));
    try testing.expectEqual(@as(u32, 0), r.fx.stats(&r.h.inner).streaks + r.fx.stats(&r.h.inner).splashes);
    try testing.expectEqual(@as(u32, 1), r.h.scene3dStats().occlusion_scenes);
    // Without a map request and without drops the effect is not accepted at all.
    rain.occlusion = null;
    try r.prepare(r.scene(null, &.{r.fx.effect(&rain)}));
    try testing.expectEqual(@as(u32, 0), r.h.scene3dStats().occlusion_scenes);
}

test "the effect's map, the wet settings' own request and a second rain scene" {
    const a = testing.allocator;
    const r = try Headless.init(a);
    defer r.deinit(a);
    const rain: env.Rain3d = .{};
    // A second scene that asks for the map in the frame is refused; the module counts it when it draws, so here the renderer does.
    const s = r.scene(rain.wetFor(.{}), &.{r.fx.effect(&rain)});
    const layers = [_]gpu.Layer{ .{ .scene3d = s }, .{ .scene3d = s } };
    _ = try r.h.prepare(128, 128, .{ .layers = &layers });
    var st = r.h.scene3dStats();
    try testing.expectEqual(@as(u32, 2), r.fx.stats(&r.h.inner).scenes);
    try testing.expectEqual(@as(u32, 1), st.occlusion_scenes);
    try testing.expectEqual(@as(u32, 1), st.occlusion_refused);
    // The wet settings' own request decides the map when both ask: a window of its own reach, not the effect's.
    var wet = rain.wetFor(.{});
    wet.occlusion = .{ .resolution = 256, .reach = 10 };
    try r.prepare(r.scene(wet, &.{r.fx.effect(&rain)}));
    st = r.h.scene3dStats();
    try testing.expectEqual(@as(u32, 1), st.occlusion_scenes);
    try testing.expectEqual(@as(u64, 256 * 256 * 4), st.occlusion_bytes);
}

test "non-finite rain values are sanitized, not propagated" {
    const a = testing.allocator;
    const r = try Headless.init(a);
    defer r.deinit(a);
    const nan = std.math.nan(f32);
    const inf = std.math.inf(f32);
    const rain: env.Rain3d = .{
        .intensity = nan,
        .time = nan,
        .volume = .{ .half_extent = .{ nan, -1 }, .height = inf, .floor = nan, .center = .{ inf, nan } },
        .occlusion = .{ .resolution = 3 },
        .drops = .{ .wind = .{ nan, inf }, .fall_speed = nan, .drop_length = -1, .drop_width = inf, .opacity = nan, .seed = 5 },
    };
    try r.prepare(r.scene(null, &.{r.fx.effect(&rain)}));
    try testing.expectEqual(@as(u32, 1), r.fx.stats(&r.h.inner).scenes);
    const st = r.h.scene3dStats();
    try testing.expect(st.occlusion_bytes > 0 and st.occlusion_bytes <= 4096 * 4096 * 4);
    const clean = env.sanitized(rain);
    try testing.expectEqual(@as(f32, 0.7), clean.intensity);
    try testing.expectEqual(@as(f32, 0), clean.time);
    try testing.expect(clean.volume.center == null);
    try testing.expectEqual(@as(f32, 512), env.mapRange(clean));
    // `wetFor` follows the rain.
    const w = (env.Rain3d{ .intensity = 0.25, .time = 3, .volume = .{ .floor = 2 } }).wetFor(.{ .wetness = 0.5 });
    try testing.expectEqual(@as(f32, 0.25), w.intensity);
    try testing.expectEqual(@as(f32, 3), w.time);
    try testing.expectEqual(@as(f32, 2), w.floor);
    try testing.expectEqual(@as(f32, 0.5), w.wetness);
    // The effect's request decides the map: a base's own `occlusion` is cleared.
    const owned = (env.Rain3d{}).wetFor(.{ .occlusion = .{ .resolution = 256, .reach = 10 } });
    try testing.expect(owned.occlusion == null);
}

// -- the GPU half (lavapipe in CI) ------------------------------------------------------------------------------------------

fn gpuScene(rig: *const base.Rig, list: *[2]gpu.Instance3d, wet: ?gpu.Wet3d, fx: []const gpu.SceneEffect3d) gpu.Scene3d {
    list[0] = .{ .mesh = rig.cube, .world = Mat4.fromTrs(.{ .translation = Vec3.init(0, -0.1, 0), .scale = Vec3.init(40, 0.2, 40) }) };
    list[1] = .{ .mesh = rig.cube, .world = Mat4.fromTrs(.{ .translation = Vec3.init(0, 3, 0), .scale = Vec3.init(4, 0.2, 4) }), .occluder = true };
    return .{
        .camera = camera(),
        .clear = .{ .color_depth = .{ .r = 0, .g = 0, .b = 0, .a = 255 } },
        .lighting = .{ .sun = .{ .direction = .{ 0.2, -1, -0.3 }, .intensity = 2 }, .ambient = .{ .flat = .{ 0.2, 0.2, 0.2 } } },
        .instances = list,
        .shadows = .{},
        .wet = wet,
        .effects = fx,
    };
}

fn shoot(rig: *base.Rig, scene: gpu.Scene3d) !void {
    const layers = [_]gpu.Layer{.{ .scene3d = scene }};
    try rig.render(.{ .layers = &layers });
}

fn total(rig: *const base.Rig) u64 {
    var sum: u64 = 0;
    var i: usize = 0;
    while (i < rig.pixels.len) : (i += 4) sum += @as(u64, rig.pixels[i]) + rig.pixels[i + 1] + rig.pixels[i + 2];
    return sum;
}

test "the drops are drawn over the scene, in its pass, and the effect's map is served" {
    const a = testing.allocator;
    const rig = try base.Rig.init(a);
    defer rig.deinit(a);
    var list: [2]gpu.Instance3d = undefined;
    var rain: env.Rain3d = .{ .intensity = 1, .drops = .{ .opacity = 1, .glow = 1 } };
    var dry = rain;
    dry.intensity = 0;
    // The same scene, wet and without the effect, to see what the drops add.
    try shoot(rig, gpuScene(rig, &list, rain.wetFor(.{}), &.{}));
    if (rig.drawer.scene3dStats().wet_scenes == 0) return error.SkipZigTest; // no lit variants on this device
    const without = total(rig);
    try shoot(rig, gpuScene(rig, &list, rain.wetFor(.{}), &.{rig.rain.effect(&rain)}));
    const st = rig.rain.stats(&rig.drawer);
    try testing.expectEqual(@as(u32, 1), st.scenes);
    try testing.expectEqual(@as(u32, 0), st.occlusion_refused);
    try testing.expect(total(rig) > without);
    // Intensity 0 draws no drops: the frame is the wet scene's, byte for byte (the wet settings ask for the same map the effect does).
    var dry_wet = dry.wetFor(.{});
    dry_wet.occlusion = .{ .resolution = 1024, .reach = 36, .range = 512 };
    try shoot(rig, gpuScene(rig, &list, dry_wet, &.{}));
    const dry_pixels = rig.pixels;
    try shoot(rig, gpuScene(rig, &list, dry.wetFor(.{}), &.{rig.rain.effect(&dry)}));
    try testing.expectEqualSlices(u8, &dry_pixels, &rig.pixels);
    // A second scene in the frame that asks for the map draws its drops without one, and the module counts it.
    const layers = [_]gpu.Layer{ .{ .scene3d = gpuScene(rig, &list, rain.wetFor(.{}), &.{rig.rain.effect(&rain)}) }, .{ .scene3d = gpuScene(rig, &list, rain.wetFor(.{}), &.{rig.rain.effect(&rain)}) } };
    try rig.render(.{ .layers = &layers });
    const two = rig.rain.stats(&rig.drawer);
    try testing.expectEqual(@as(u32, 2), two.scenes);
    try testing.expectEqual(@as(u32, 1), two.occlusion_refused);
}

test "a pre-warmed first rain frame creates nothing, and rain frames allocate nothing once warm" {
    var device = try base.gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var counter = std.testing.FailingAllocator.init(testing.allocator, .{});
    var drawer = try gpu.Drawer.init(counter.allocator(), device, .{ .max_quads = 16 });
    defer drawer.deinit();
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    var fx = env.RainEffect.init();
    defer fx.deinit();
    const bytes = try host.shapes.cube(testing.allocator, 1, .{}, &.{});
    defer testing.allocator.free(bytes);
    const mesh = try drawer.loadMesh(bytes, null);
    var list: [2]gpu.Instance3d = .{
        .{ .mesh = mesh, .world = Mat4.fromTrs(.{ .translation = Vec3.init(0, -0.1, 0), .scale = Vec3.init(40, 0.2, 40) }) },
        .{ .mesh = mesh, .world = Mat4.fromTrs(.{ .translation = Vec3.init(0, 3, 0), .scale = Vec3.init(4, 0.2, 4) }), .occluder = true },
    };
    const rain: env.Rain3d = .{ .occlusion = .{ .refresh = .{ .every = 2 } } };
    const effects = [_]gpu.SceneEffect3d{fx.effect(&rain)};
    const scene: gpu.Scene3d = .{
        .camera = camera(),
        .lighting = .{ .sun = .{ .direction = .{ 0.2, -1, -0.3 }, .intensity = 2 }, .ambient = .{ .flat = .{ 0.2, 0.2, 0.2 } } },
        .instances = &list,
        .shadows = .{},
        .wet = rain.wetFor(.{}),
        .effects = &effects,
    };
    try drawer.prepareLights(.{});
    try fx.prepare(&drawer, .{});
    // `prepare` built the pipelines (a frame that built them itself would have to be caught below, so see them here) and the map.
    const pipelines = fx.pipelineCount();
    try testing.expect(pipelines > 0);
    var plain = scene;
    plain.wet = null;
    plain.effects = &.{};
    // A frame without rain first builds the targets that are not the rain's (the depth of this size).
    {
        const layers = [_]gpu.Layer{.{ .scene3d = plain }};
        gpu.Guard.compose_open = true;
        defer gpu.Guard.compose_open = false;
        _ = try drawer.render(target, .{ .layers = &layers });
    }
    try drawer.wait();
    const counters = gpu.gpu_counters;
    const before = counters.*;
    for (0..2) |_| {
        const layers = [_]gpu.Layer{.{ .scene3d = scene }};
        {
            gpu.Guard.compose_open = true;
            defer gpu.Guard.compose_open = false;
            _ = try drawer.render(target, .{ .layers = &layers });
        }
    }
    try drawer.wait();
    if (fx.stats(&drawer).scenes == 0) return error.SkipZigTest;
    try testing.expectEqual(@as(u64, 0), counters.violations - before.violations);
    try testing.expectEqual(before.textures_created, counters.textures_created);
    // Steady state: no allocation, a refresh frame (every second) included.
    const allocations = counter.allocations;
    const resizes = counter.resize_index;
    for (0..12) |_| {
        const layers = [_]gpu.Layer{.{ .scene3d = scene }};
        {
            gpu.Guard.compose_open = true;
            defer gpu.Guard.compose_open = false;
            _ = try drawer.render(target, .{ .layers = &layers });
        }
    }
    try drawer.wait();
    try testing.expectEqual(allocations, counter.allocations);
    try testing.expectEqual(resizes, counter.resize_index);
    try testing.expectEqual(@as(u64, 0), counters.violations - before.violations);
    try testing.expectEqual(pipelines, fx.pipelineCount());
    // Rain on, off, on again (the game's weather changing): the off frames are the plain scene, the on frames come back to the same map
    // and pipelines, and nothing is allocated or created on the way.
    const toggled_allocations = counter.allocations;
    const toggled_resizes = counter.resize_index;
    const toggled = counters.*;
    for (0..12) |i| {
        const on = (i / 3) % 2 == 0;
        const layers = [_]gpu.Layer{.{ .scene3d = if (on) scene else plain }};
        {
            gpu.Guard.compose_open = true;
            defer gpu.Guard.compose_open = false;
            _ = try drawer.render(target, .{ .layers = &layers });
        }
        try drawer.wait();
        try testing.expectEqual(@as(u32, @intFromBool(on)), fx.stats(&drawer).scenes);
    }
    try testing.expectEqual(toggled_allocations, counter.allocations);
    try testing.expectEqual(toggled_resizes, counter.resize_index);
    try testing.expectEqual(toggled.violations, counters.violations);
    try testing.expectEqual(toggled.textures_created, counters.textures_created);
    try testing.expectEqual(pipelines, fx.pipelineCount());
}
