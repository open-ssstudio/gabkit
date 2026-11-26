//! Rain, wetness and lightning (docs/3d.md "Rain (G3-5b)"): the CPU half on a `HeadlessDrawer` (acceptance, refusal, refresh
//! schedule of the occlusion map, counters, sanitizing, porosity) and the 3D no-cost guarantee (`rain = null` counts nothing).
const std = @import("std");
const host = @import("../root.zig");
const gpu = host.gpu;
const sdl = host.sdl;
const g3 = host.scene3d;
const Vec3 = g3.Vec3;
const Mat4 = g3.Mat4;

const testing = std.testing;

fn camera() g3.Camera {
    var cam = g3.Camera.perspective(0.9, 1.0, 0.1, 100, .metal);
    cam.lookAt(Vec3.init(0, 6, 10), Vec3.zero, Vec3.unit_y);
    return cam;
}

const Rig = struct {
    h: gpu.HeadlessDrawer,
    list: [2]gpu.Instance3d,

    fn init(a: std.mem.Allocator) !*Rig {
        const r = try a.create(Rig);
        errdefer a.destroy(r);
        r.h = try gpu.HeadlessDrawer.init(a, .{ .max_quads = 16 });
        errdefer r.h.deinit();
        const bytes = try host.shapes.cube(a, 1, .{}, &.{});
        defer a.free(bytes);
        const mesh = try r.h.loadMesh(bytes, null);
        r.list[0] = .{ .mesh = mesh, .world = Mat4.fromTrs(.{ .translation = Vec3.init(0, -0.1, 0), .scale = Vec3.init(40, 0.2, 40) }) };
        r.list[1] = .{ .mesh = mesh, .world = Mat4.fromTrs(.{ .translation = Vec3.init(0, 3, 0), .scale = Vec3.init(4, 0.2, 4) }), .rain_occluder = true };
        return r;
    }

    fn deinit(r: *Rig, a: std.mem.Allocator) void {
        r.h.deinit();
        a.destroy(r);
    }

    fn prepare(r: *Rig, sc: gpu.Scene3d) !void {
        const layers = [_]gpu.Layer{.{ .scene3d = sc }};
        _ = try r.h.prepare(128, 128, .{ .layers = &layers });
    }

    fn scene(r: *Rig, rain: ?gpu.Rain3d) gpu.Scene3d {
        return .{
            .camera = camera(),
            .lighting = .{ .sun = .{ .direction = .{ 0.2, -1, -0.3 }, .intensity = 2 }, .ambient = .{ .flat = .{ 0.2, 0.2, 0.2 } } },
            .instances = &r.list,
            .rain = rain,
            .rain_fx = if (rain != null) .{} else null,
        };
    }
};

test "no rain counts nothing and a rain scene counts its parts" {
    const a = testing.allocator;
    const r = try Rig.init(a);
    defer r.deinit(a);
    try r.prepare(r.scene(null));
    var st = r.h.scene3dStats();
    try testing.expectEqual(@as(u32, 0), st.rain_scenes + st.rain_refused + st.rain_streaks + st.rain_splashes + st.rain_map_casters + st.rain_map_draws);
    try testing.expectEqual(@as(u64, 0), st.rain_bytes);
    try r.prepare(r.scene(.{ .intensity = 1, .wetness = 1 }));
    st = r.h.scene3dStats();
    try testing.expectEqual(@as(u32, 1), st.rain_scenes);
    try testing.expect(st.rain_streaks > 100);
    try testing.expect(st.rain_splashes > 10);
    // Only the marked slab is a caster of the map, not the ground.
    try testing.expectEqual(@as(u32, 1), st.rain_map_casters);
    try testing.expect(st.rain_bytes > 0);
}

test "streak and splash counts scale with intensity; zero intensity draws none" {
    const a = testing.allocator;
    const r = try Rig.init(a);
    defer r.deinit(a);
    try r.prepare(r.scene(.{ .intensity = 0.5 }));
    const half = r.h.scene3dStats();
    try r.prepare(r.scene(.{ .intensity = 1 }));
    const full = r.h.scene3dStats();
    try testing.expect(full.rain_streaks > half.rain_streaks);
    try testing.expect(full.rain_splashes >= half.rain_splashes);
    try r.prepare(r.scene(.{ .intensity = 0 }));
    const none = r.h.scene3dStats();
    try testing.expectEqual(@as(u32, 0), none.rain_streaks);
    try testing.expectEqual(@as(u32, 0), none.rain_splashes);
}

test "a second rain scene in the frame is refused" {
    const a = testing.allocator;
    const r = try Rig.init(a);
    defer r.deinit(a);
    const s = r.scene(.{});
    const layers = [_]gpu.Layer{ .{ .scene3d = s }, .{ .scene3d = s } };
    _ = try r.h.prepare(128, 128, .{ .layers = &layers });
    const st = r.h.scene3dStats();
    try testing.expectEqual(@as(u32, 1), st.rain_scenes);
    try testing.expectEqual(@as(u32, 1), st.rain_refused);
}

test "non-finite rain values are sanitized, not propagated" {
    const a = testing.allocator;
    const r = try Rig.init(a);
    defer r.deinit(a);
    const nan = std.math.nan(f32);
    const inf = std.math.inf(f32);
    var s = r.scene(.{
        .intensity = nan,
        .wetness = inf,
        .time = nan,
        .volume = .{ .half_extent = .{ nan, -1 }, .height = inf, .floor = nan, .center = .{ inf, nan } },
        .puddles = .{ .cover = nan, .scale = 0, .reflect = inf },
        .ripples = nan,
        .occlusion = .{ .resolution = 3 },
    });
    s.rain_fx = .{ .wind = .{ nan, inf }, .fall_speed = nan, .drop_length = -1, .drop_width = inf, .opacity = nan, .seed = 5 };
    try r.prepare(s);
    const st = r.h.scene3dStats();
    try testing.expectEqual(@as(u32, 1), st.rain_scenes);
    try testing.expect(st.rain_bytes > 0 and st.rain_bytes <= 4096 * 4096 * 4);
}

test "the first frame draws the occlusion map whatever the schedule says (the schedule itself is wet3d.refreshDue's, tested there)" {
    const a = testing.allocator;
    const r = try Rig.init(a);
    defer r.deinit(a);
    for ([_]gpu.Rain3d{
        .{ .occlusion = .{ .refresh = .every_frame } },
        .{ .occlusion = .{ .refresh = .{ .every = 5 } } },
        .{ .occlusion = .{ .refresh = .on_demand } },
    }) |rain| {
        // A headless drawer records no frame, so the map never counts as built: each prepare asks for it.
        try r.prepare(r.scene(rain));
        try testing.expectEqual(@as(u32, 1), r.h.scene3dStats().rain_map_casters);
    }
}

test "porosity is clamped, unknown meshes are ignored, and the rain's uniforms stay finite" {
    const a = testing.allocator;
    const r = try Rig.init(a);
    defer r.deinit(a);
    const mesh = r.list[0].mesh;
    // The mesh's porosity is its primitives' `wet[0]`.
    const prims = r.h.inner.scene.meshRec(mesh).?.prims;
    r.h.setMeshPorosity(mesh, 0.25);
    try testing.expectEqual(@as(f32, 0.25), prims[0].material.wet[0]);
    r.h.setMeshPorosity(mesh, std.math.nan(f32));
    try testing.expectEqual(@as(f32, 1), prims[0].material.wet[0]);
    r.h.setMeshPorosity(mesh, -4);
    try testing.expectEqual(@as(f32, 0), prims[0].material.wet[0]);
    r.h.setMeshPorosity(mesh, 9);
    try testing.expectEqual(@as(f32, 1), prims[0].material.wet[0]);
    r.h.setMeshPorosity(@as(gpu.MeshId, @fromBackingInt(@intCast(9999))), 0.5);
    try testing.expectEqual(@as(f32, 1), prims[0].material.wet[0]);
    // Hostile input: what the shaders would read is finite (checked on the recorded scene's uniform).
    const nan = std.math.nan(f32);
    const inf = std.math.inf(f32);
    const stamps = [_]gpu.RainStamp3d{ .{ .position = .{ nan, 0 } }, .{ .position = .{ 1, 2 }, .age = inf, .strength = 1 }, .{ .position = .{ 3, 4 }, .age = 0.5, .strength = 99 } };
    const pools = [_]gpu.RainPool3d{ .{ .position = .{ inf, 0 } }, .{ .position = .{ 1, 1 }, .radius = nan }, .{ .position = .{ 2, 2 }, .radius = -1 }, .{ .position = .{ 5, 5 }, .radius = 1e9 } };
    try r.prepare(r.scene(.{ .intensity = nan, .wetness = nan, .time = inf, .puddles = .{ .cover = nan, .scale = inf, .reflect = nan }, .ripples = inf, .light_size = nan, .stamps = &stamps, .pools = &pools }));
    const rd = r.h.inner.scene.scenes.items[0].rain.?;
    const u = r.h.inner.scene.wetUniform(&rd);
    for ([_][4]f32{ u.wet, u.wet2, u.map, u.map2 }) |v| for (v) |c| try testing.expect(std.math.isFinite(c));
    for (u.stamps) |v| for (v) |c| try testing.expect(std.math.isFinite(c));
    for (u.pools) |v| for (v) |c| try testing.expect(std.math.isFinite(c));
    // One stamp survives (the third), clamped; one pool survives (the last), clamped.
    try testing.expectEqual(@as(f32, 1), u.map2[2]);
    try testing.expectEqual(@as(f32, 4), u.stamps[0][3]);
    try testing.expectEqual(@as(f32, 1), u.map2[3]);
    try testing.expectEqual(@as(f32, 100), u.pools[0][2]);
}

// -- the GPU half (lavapipe in CI) ------------------------------------------------------------------------------------------

const size = base.size;
const base = @import("scene3d.zig");

fn gpuScene(rig: *const base.Rig, list: *[2]gpu.Instance3d, rain: ?gpu.Rain3d) gpu.Scene3d {
    list[0] = .{ .mesh = rig.cube, .world = Mat4.fromTrs(.{ .translation = Vec3.init(0, -0.1, 0), .scale = Vec3.init(40, 0.2, 40) }) };
    list[1] = .{ .mesh = rig.cube, .world = Mat4.fromTrs(.{ .translation = Vec3.init(0, 3, 0), .scale = Vec3.init(4, 0.2, 4) }), .rain_occluder = true };
    return .{
        .camera = camera(),
        .clear = .{ .color_depth = .{ .r = 0, .g = 0, .b = 0, .a = 255 } },
        .lighting = .{ .sun = .{ .direction = .{ 0.2, -1, -0.3 }, .intensity = 2 }, .ambient = .{ .flat = .{ 0.2, 0.2, 0.2 } } },
        .instances = list,
        .rain = rain,
    };
}

fn shoot(rig: *base.Rig, scene: gpu.Scene3d) !void {
    const layers = [_]gpu.Layer{.{ .scene3d = scene }};
    try rig.render(.{ .layers = &layers });
}

fn skipIfNoRain(rig: *const base.Rig) !void {
    // A device without what the lit variants need draws no rain scene; the counters say so.
    if (rig.drawer.scene3dStats().rain_scenes == 0) return error.SkipZigTest;
}

test "the occlusion map refreshes on its schedule, on demand, when the camera moves out, and after a frame without rain" {
    const a = testing.allocator;
    const rig = try base.Rig.init(a);
    defer rig.deinit(a);
    var list: [2]gpu.Instance3d = undefined;
    const draws = struct {
        fn of(r: *base.Rig) u32 {
            return r.drawer.scene3dStats().rain_map_draws;
        }
    }.of;
    // Every 4 frames: the first frame draws it, the next three do not, the fifth does.
    var every4: [8]bool = undefined;
    for (&every4) |*d| {
        try shoot(rig, gpuScene(rig, &list, .{ .occlusion = .{ .refresh = .{ .every = 4 } } }));
        try skipIfNoRain(rig);
        d.* = draws(rig) > 0;
    }
    try testing.expectEqualSlices(bool, &.{ true, false, false, false, true, false, false, false }, &every4);
    // On demand: never again until asked.
    var again = false;
    for (0..4) |_| {
        try shoot(rig, gpuScene(rig, &list, .{ .occlusion = .{ .refresh = .on_demand } }));
        again = again or draws(rig) > 0;
    }
    try testing.expect(!again);
    try shoot(rig, gpuScene(rig, &list, .{ .occlusion = .{ .refresh = .on_demand, .refresh_now = true } }));
    try testing.expect(draws(rig) > 0);
    // The volume's centre moves out of the window's margin: drawn again by itself, and not for a small step.
    try shoot(rig, gpuScene(rig, &list, .{ .occlusion = .{ .refresh = .on_demand }, .volume = .{ .center = .{ 0.5, 0 } } }));
    try testing.expectEqual(@as(u32, 0), draws(rig));
    try shoot(rig, gpuScene(rig, &list, .{ .occlusion = .{ .refresh = .on_demand }, .volume = .{ .center = .{ 30, 0 } } }));
    try testing.expect(draws(rig) > 0);
    // A frame without rain (or with a different scene) leaves the map stale: the next rain frame draws it, whatever the schedule.
    try shoot(rig, gpuScene(rig, &list, null));
    try testing.expectEqual(@as(u32, 0), rig.drawer.scene3dStats().rain_scenes);
    try shoot(rig, gpuScene(rig, &list, .{ .occlusion = .{ .refresh = .on_demand }, .volume = .{ .center = .{ 30, 0 } } }));
    try testing.expect(draws(rig) > 0);
    try shoot(rig, gpuScene(rig, &list, .{ .occlusion = .{ .refresh = .on_demand }, .volume = .{ .center = .{ 30, 0 } } }));
    try testing.expectEqual(@as(u32, 0), draws(rig));
}

fn sum(p: [3]u8) u32 {
    return @as(u32, p[0]) + p[1] + p[2];
}

test "a roof out of the map is rained on: the map reflects what changed when it refreshes" {
    const a = testing.allocator;
    const rig = try base.Rig.init(a);
    defer rig.deinit(a);
    var list: [2]gpu.Instance3d = undefined;
    // The ground under the roof seen from beside it, at the centre of the frame: dry while the roof is in the map.
    var cam = g3.Camera.perspective(0.9, 1.0, 0.1, 100, .metal);
    cam.lookAt(Vec3.init(0, 1.5, 8), Vec3.init(0, 0, 0), Vec3.unit_y);
    var scene = gpuScene(rig, &list, .{ .occlusion = .{ .refresh = .on_demand }, .puddles = .{ .cover = 0 } });
    scene.camera = cam;
    // Dim, so that the ground does not saturate and the wet darkening shows.
    scene.lighting = .{ .sun = .{ .direction = .{ 0.2, -1, -0.3 }, .intensity = 0.4 }, .ambient = .{ .flat = .{ 0.1, 0.1, 0.1 } } };
    try shoot(rig, scene);
    try skipIfNoRain(rig);
    const with_roof = rig.px(size / 2, size / 2);
    // The roof leaves the map; the map is still the old one until it refreshes.
    list[1].rain_occluder = false;
    try shoot(rig, scene);
    try testing.expectEqualSlices(u8, &with_roof, &rig.px(size / 2, size / 2));
    scene.rain.?.occlusion.refresh_now = true;
    try shoot(rig, scene);
    // Drawn again with no caster: the ground is rained on and darker.
    try testing.expect(sum(rig.px(size / 2, size / 2)) + 8 < sum(with_roof));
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
    const bytes = try host.shapes.cube(testing.allocator, 1, .{}, &.{});
    defer testing.allocator.free(bytes);
    const mesh = try drawer.loadMesh(bytes, null);
    var list: [2]gpu.Instance3d = .{
        .{ .mesh = mesh, .world = Mat4.fromTrs(.{ .translation = Vec3.init(0, -0.1, 0), .scale = Vec3.init(40, 0.2, 40) }) },
        .{ .mesh = mesh, .world = Mat4.fromTrs(.{ .translation = Vec3.init(0, 3, 0), .scale = Vec3.init(4, 0.2, 4) }), .rain_occluder = true },
    };
    const scene: gpu.Scene3d = .{
        .camera = camera(),
        .lighting = .{ .sun = .{ .direction = .{ 0.2, -1, -0.3 }, .intensity = 2 }, .ambient = .{ .flat = .{ 0.2, 0.2, 0.2 } } },
        .instances = &list,
        .rain = .{ .occlusion = .{ .refresh = .{ .every = 2 } } },
        .rain_fx = .{},
    };
    try drawer.prepareLights(.{});
    try drawer.prepareRain(.{});
    // A frame without rain first builds the targets that are not the rain's (the depth of this size).
    {
        var plain = scene;
        plain.rain = null;
        plain.rain_fx = null;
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
    if (drawer.scene3dStats().rain_scenes == 0) return error.SkipZigTest;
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
}
