//! Wet surfaces, the occlusion map and the in-pass effect hook (docs/3d.md "Wet surfaces and the occlusion map", "Environment module hooks"): the
//! CPU half on a `HeadlessDrawer` (acceptance, refusal, refresh schedule of the occlusion map, counters, sanitizing, porosity), the 3D no-cost
//! guarantee (`wet = null` counts nothing) and, on the GPU (lavapipe in CI), the map's schedule and content, the first frame's creation freedom
//! and a test effect that draws inside the main pass and asks for the map.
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
        r.list[1] = .{ .mesh = mesh, .world = Mat4.fromTrs(.{ .translation = Vec3.init(0, 3, 0), .scale = Vec3.init(4, 0.2, 4) }), .occluder = true };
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

    fn scene(r: *Rig, wet: ?gpu.Wet3d) gpu.Scene3d {
        return .{
            .camera = camera(),
            .lighting = .{ .sun = .{ .direction = .{ 0.2, -1, -0.3 }, .intensity = 2 }, .ambient = .{ .flat = .{ 0.2, 0.2, 0.2 } } },
            .instances = &r.list,
            .wet = wet,
        };
    }
};

test "no wet counts nothing and a wet scene counts its parts" {
    const a = testing.allocator;
    const r = try Rig.init(a);
    defer r.deinit(a);
    try r.prepare(r.scene(null));
    var st = r.h.scene3dStats();
    try testing.expectEqual(@as(u32, 0), st.wet_scenes + st.occlusion_scenes + st.occlusion_refused + st.occlusion_casters + st.occlusion_draws);
    try testing.expectEqual(@as(u64, 0), st.occlusion_bytes);
    // Wet without a map: no map, no caster.
    try r.prepare(r.scene(.{ .intensity = 1, .wetness = 1 }));
    st = r.h.scene3dStats();
    try testing.expectEqual(@as(u32, 1), st.wet_scenes);
    try testing.expectEqual(@as(u32, 0), st.occlusion_scenes + st.occlusion_casters);
    try testing.expectEqual(@as(u64, 0), st.occlusion_bytes);
    try r.prepare(r.scene(.{ .intensity = 1, .wetness = 1, .occlusion = .{} }));
    st = r.h.scene3dStats();
    try testing.expectEqual(@as(u32, 1), st.wet_scenes);
    try testing.expectEqual(@as(u32, 1), st.occlusion_scenes);
    // Only the marked slab is a caster of the map, not the ground.
    try testing.expectEqual(@as(u32, 1), st.occlusion_casters);
    try testing.expect(st.occlusion_bytes > 0);
}

test "a second occlusion request in the frame is refused, a second wet scene is not" {
    const a = testing.allocator;
    const r = try Rig.init(a);
    defer r.deinit(a);
    const s = r.scene(.{ .occlusion = .{} });
    const layers = [_]gpu.Layer{ .{ .scene3d = s }, .{ .scene3d = s } };
    _ = try r.h.prepare(128, 128, .{ .layers = &layers });
    const st = r.h.scene3dStats();
    try testing.expectEqual(@as(u32, 2), st.wet_scenes);
    try testing.expectEqual(@as(u32, 1), st.occlusion_scenes);
    try testing.expectEqual(@as(u32, 1), st.occlusion_refused);
}

test "non-finite wet values are sanitized, not propagated" {
    const a = testing.allocator;
    const r = try Rig.init(a);
    defer r.deinit(a);
    const nan = std.math.nan(f32);
    const inf = std.math.inf(f32);
    const s = r.scene(.{
        .intensity = nan,
        .wetness = inf,
        .time = nan,
        .floor = nan,
        .puddles = .{ .cover = nan, .scale = 0, .reflect = inf },
        .ripples = nan,
        .occlusion = .{ .resolution = 3, .reach = inf, .range = nan, .centre = .{ inf, nan } },
    });
    try r.prepare(s);
    const st = r.h.scene3dStats();
    try testing.expectEqual(@as(u32, 1), st.wet_scenes);
    try testing.expect(st.occlusion_bytes > 0 and st.occlusion_bytes <= 4096 * 4096 * 4);
}

test "the first frame draws the occlusion map whatever the schedule says (the schedule itself is wet3d.refreshDue's, tested there)" {
    const a = testing.allocator;
    const r = try Rig.init(a);
    defer r.deinit(a);
    for ([_]gpu.WetOcclusion3d{
        .{ .refresh = .every_frame },
        .{ .refresh = .{ .every = 5 } },
        .{ .refresh = .on_demand },
    }) |occlusion| {
        // A headless drawer records no frame, so the map never counts as built: each prepare asks for it.
        try r.prepare(r.scene(.{ .occlusion = occlusion }));
        try testing.expectEqual(@as(u32, 1), r.h.scene3dStats().occlusion_casters);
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
    const stamps = [_]gpu.WetStamp3d{ .{ .position = .{ nan, 0 } }, .{ .position = .{ 1, 2 }, .age = inf, .strength = 1 }, .{ .position = .{ 3, 4 }, .age = 0.5, .strength = 99 } };
    const pools = [_]gpu.WetPool3d{ .{ .position = .{ inf, 0 } }, .{ .position = .{ 1, 1 }, .radius = nan }, .{ .position = .{ 2, 2 }, .radius = -1 }, .{ .position = .{ 5, 5 }, .radius = 1e9 } };
    try r.prepare(r.scene(.{ .intensity = nan, .wetness = nan, .time = inf, .puddles = .{ .cover = nan, .scale = inf, .reflect = nan }, .ripples = inf, .light_size = nan, .stamps = &stamps, .pools = &pools, .occlusion = .{} }));
    const sd = r.h.inner.scene.scenes.items[0];
    const wd = sd.wet.?;
    const u = r.h.inner.scene.wetUniform(&wd, sd.occ);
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

fn gpuScene(rig: *const base.Rig, list: *[2]gpu.Instance3d, wet: ?gpu.Wet3d) gpu.Scene3d {
    list[0] = .{ .mesh = rig.cube, .world = Mat4.fromTrs(.{ .translation = Vec3.init(0, -0.1, 0), .scale = Vec3.init(40, 0.2, 40) }) };
    list[1] = .{ .mesh = rig.cube, .world = Mat4.fromTrs(.{ .translation = Vec3.init(0, 3, 0), .scale = Vec3.init(4, 0.2, 4) }), .occluder = true };
    return .{
        .camera = camera(),
        .clear = .{ .color_depth = .{ .r = 0, .g = 0, .b = 0, .a = 255 } },
        .lighting = .{ .sun = .{ .direction = .{ 0.2, -1, -0.3 }, .intensity = 2 }, .ambient = .{ .flat = .{ 0.2, 0.2, 0.2 } } },
        .instances = list,
        .wet = wet,
    };
}

fn shoot(rig: *base.Rig, scene: gpu.Scene3d) !void {
    const layers = [_]gpu.Layer{.{ .scene3d = scene }};
    try rig.render(.{ .layers = &layers });
}

fn skipIfNoWet(rig: *const base.Rig) !void {
    // A device without what the lit variants need draws no wet scene; the counters say so.
    if (rig.drawer.scene3dStats().wet_scenes == 0) return error.SkipZigTest;
}

test "the occlusion map refreshes on its schedule, on demand, when the camera moves out, and after a frame without wetness" {
    const a = testing.allocator;
    const rig = try base.Rig.init(a);
    defer rig.deinit(a);
    var list: [2]gpu.Instance3d = undefined;
    const draws = struct {
        fn of(r: *base.Rig) u32 {
            return r.drawer.scene3dStats().occlusion_draws;
        }
    }.of;
    // Every 4 frames: the first frame draws it, the next three do not, the fifth does.
    var every4: [8]bool = undefined;
    for (&every4) |*d| {
        try shoot(rig, gpuScene(rig, &list, .{ .occlusion = .{ .refresh = .{ .every = 4 } } }));
        try skipIfNoWet(rig);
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
    // The window's centre moves out of the window's margin: drawn again by itself, and not for a small step.
    try shoot(rig, gpuScene(rig, &list, .{ .occlusion = .{ .refresh = .on_demand, .centre = .{ 0.5, 0 } } }));
    try testing.expectEqual(@as(u32, 0), draws(rig));
    try shoot(rig, gpuScene(rig, &list, .{ .occlusion = .{ .refresh = .on_demand, .centre = .{ 30, 0 } } }));
    try testing.expect(draws(rig) > 0);
    // A frame without wetness (or with a different scene) leaves the map stale: the next wet frame draws it, whatever the schedule.
    try shoot(rig, gpuScene(rig, &list, null));
    try testing.expectEqual(@as(u32, 0), rig.drawer.scene3dStats().wet_scenes);
    try shoot(rig, gpuScene(rig, &list, .{ .occlusion = .{ .refresh = .on_demand, .centre = .{ 30, 0 } } }));
    try testing.expect(draws(rig) > 0);
    try shoot(rig, gpuScene(rig, &list, .{ .occlusion = .{ .refresh = .on_demand, .centre = .{ 30, 0 } } }));
    try testing.expectEqual(@as(u32, 0), draws(rig));
}

test "the cheap wetness darkens the ground like the full one and ignores puddles, ripples, pools and stamps" {
    const a = testing.allocator;
    const rig = try base.Rig.init(a);
    defer rig.deinit(a);
    var list: [2]gpu.Instance3d = undefined;
    // Dim, so the ground does not saturate and the darkening shows.
    var scene = gpuScene(rig, &list, null);
    scene.lighting = .{ .sun = .{ .direction = .{ 0.2, -1, -0.3 }, .intensity = 0.4 }, .ambient = .{ .flat = .{ 0.1, 0.1, 0.1 } } };
    try shoot(rig, scene);
    const dry = rig.px(size / 2, size / 2);
    const busy: gpu.Wet3d = .{ .quality = .cheap, .puddles = .{ .cover = 1, .reflect = 8 }, .ripples = 2, .light_size = 3, .stamps = &.{.{ .position = .{ 0, 0 } }}, .pools = &.{.{ .position = .{ 0, 0 }, .radius = 20 }} };
    scene.wet = .{ .quality = .cheap, .puddles = .{ .cover = 0 }, .ripples = 0 };
    try shoot(rig, scene);
    try skipIfNoWet(rig);
    const plain = rig.pixels;
    try testing.expect(sum(rig.px(size / 2, size / 2)) + 8 < sum(dry));
    // The settings the cheap wetness does not read change nothing, not one byte.
    scene.wet = busy;
    try shoot(rig, scene);
    try testing.expectEqualSlices(u8, &plain, &rig.pixels);
    // The full wetness with the same puddles and a pool does show them.
    scene.wet.?.quality = .full;
    try shoot(rig, scene);
    try testing.expect(!std.mem.eql(u8, &plain, &rig.pixels));
}

test "the cheap wetness is a flag of the wet uniform and the preset sets it" {
    const a = testing.allocator;
    const r = try Rig.init(a);
    defer r.deinit(a);
    try r.prepare(r.scene(.{ .quality = .cheap }));
    var sd = r.h.inner.scene.scenes.items[0];
    try testing.expectEqual(@as(f32, 1), r.h.inner.scene.wetUniform(&sd.wet.?, sd.occ).cheap[0]);
    try r.prepare(r.scene(.{}));
    sd = r.h.inner.scene.scenes.items[0];
    try testing.expectEqual(@as(f32, 0), r.h.inner.scene.wetUniform(&sd.wet.?, sd.occ).cheap[0]);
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
    try skipIfNoWet(rig);
    const with_roof = rig.px(size / 2, size / 2);
    // The roof leaves the map; the map is still the old one until it refreshes.
    list[1].occluder = false;
    try shoot(rig, scene);
    try testing.expectEqualSlices(u8, &with_roof, &rig.px(size / 2, size / 2));
    scene.wet.?.occlusion.?.refresh_now = true;
    try shoot(rig, scene);
    // Drawn again with no caster: the ground is rained on and darker.
    try testing.expect(sum(rig.px(size / 2, size / 2)) + 8 < sum(with_roof));
}

test "a pre-warmed first wet frame creates nothing, and wet frames allocate nothing once warm" {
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
        .{ .mesh = mesh, .world = Mat4.fromTrs(.{ .translation = Vec3.init(0, 3, 0), .scale = Vec3.init(4, 0.2, 4) }), .occluder = true },
    };
    const scene: gpu.Scene3d = .{
        .camera = camera(),
        .lighting = .{ .sun = .{ .direction = .{ 0.2, -1, -0.3 }, .intensity = 2 }, .ambient = .{ .flat = .{ 0.2, 0.2, 0.2 } } },
        .instances = &list,
        .wet = .{ .occlusion = .{ .refresh = .{ .every = 2 } } },
    };
    try drawer.prepareLights(.{});
    try drawer.prepareOcclusion(1024);
    // A frame without wetness first builds the targets that are not the map's (the depth of this size).
    {
        var plain = scene;
        plain.wet = null;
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
    if (drawer.scene3dStats().wet_scenes == 0) return error.SkipZigTest;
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

// -- the in-pass hook and an effect's occlusion request -----------------------------------------------------------------------

const hooks = gpu.hooks3d;

/// An effect that records what the renderer hands it: where `draw_in_pass` runs relative to `draw`, whether the depth is attached or sampleable
/// there, and the occlusion map.
const Probe = struct {
    in_pass: u32 = 0,
    after: u32 = 0,
    in_pass_before_draw: bool = true,
    depth_in_pass: ?bool = null,
    depth_after: ?bool = null,
    occlusion: ?hooks.OcclusionPass = null,
    payload_ok: bool = false,
    record_in_pass: bool = true,

    const Settings = struct { depth: bool = false, ask: bool = true };

    fn accept(_: *anyopaque, settings: *const anyopaque, _: *const hooks.SceneParams, out: hooks.PayloadWriter) gpu.hook.AcceptError!?hooks.Needs {
        const s: *const Settings = @ptrCast(@alignCast(settings));
        try out.put(@as(u32, 7));
        return .{
            .depth = s.depth,
            .occlusion = if (s.ask) hooks.OcclusionRequest{ .resolution = 256, .centre = .{ 1, 2 }, .reach = 20, .floor = -1, .range = 100, .refresh = .on_demand } else null,
        };
    }

    fn ensure(_: *anyopaque, _: *const hooks.EnsureParams) gpu.hook.Error!void {}

    fn draw(owner: *anyopaque, _: []align(16) const u8, p: *const hooks.PassParams) void {
        const pr: *Probe = @ptrCast(@alignCast(owner));
        pr.after += 1;
        if (pr.record_in_pass and pr.in_pass < pr.after) pr.in_pass_before_draw = false;
        pr.depth_after = p.depth != null;
    }

    fn inPass(owner: *anyopaque, payload: []align(16) const u8, p: *const hooks.PassParams, pass: *sdl.SDL_GPURenderPass) void {
        const pr: *Probe = @ptrCast(@alignCast(owner));
        _ = pass;
        pr.in_pass += 1;
        pr.depth_in_pass = p.depth != null;
        pr.occlusion = p.occlusion;
        pr.payload_ok = hooks.payloadAs(u32, payload).* == 7;
    }

    const with_hook: hooks.VTable = .{ .tag = hooks.typeTag(Settings), .accept = accept, .ensure = ensure, .draw = draw, .draw_in_pass = inPass };
    const without_hook: hooks.VTable = .{ .tag = hooks.typeTag(Settings), .accept = accept, .ensure = ensure, .draw = draw };

    fn effect(pr: *Probe, settings: *const Settings, vtable: *const hooks.VTable) hooks.SceneEffect {
        return .{ .owner = pr, .settings = settings, .tag = hooks.typeTag(Settings), .vtable = vtable };
    }
};

fn probeScene(rig: *const base.Rig, list: *[2]gpu.Instance3d, effects: []const hooks.SceneEffect) gpu.Scene3d {
    var s = gpuScene(rig, list, null);
    // A sun with shadows draws through the lit pipelines, which serve the map.
    s.shadows = .{};
    s.effects = effects;
    return s;
}

test "draw_in_pass runs inside the main pass before draw, with the depth attached; draw gets it sampleable" {
    const a = testing.allocator;
    const rig = try base.Rig.init(a);
    defer rig.deinit(a);
    var list: [2]gpu.Instance3d = undefined;
    var probe: Probe = .{};
    const settings: Probe.Settings = .{ .depth = true, .ask = false };
    try shoot(rig, probeScene(rig, &list, &.{probe.effect(&settings, &Probe.with_hook)}));
    if (probe.after == 0) return error.SkipZigTest; // the scene did not draw on this device
    try testing.expectEqual(@as(u32, 1), probe.in_pass);
    try testing.expect(probe.in_pass_before_draw);
    try testing.expect(probe.payload_ok);
    try testing.expectEqual(@as(?bool, false), probe.depth_in_pass);
    try testing.expectEqual(@as(?bool, true), probe.depth_after);
    // No map was asked for.
    try testing.expect(probe.occlusion == null);
    // Without the hook only `draw` runs.
    var plain: Probe = .{ .record_in_pass = false };
    try shoot(rig, probeScene(rig, &list, &.{plain.effect(&settings, &Probe.without_hook)}));
    try testing.expectEqual(@as(u32, 0), plain.in_pass);
    try testing.expectEqual(@as(u32, 1), plain.after);
}

test "an effect's occlusion request is served to the first scene; later scenes and unlit ones are refused" {
    const a = testing.allocator;
    const rig = try base.Rig.init(a);
    defer rig.deinit(a);
    var list: [2]gpu.Instance3d = undefined;
    var first: Probe = .{};
    var second: Probe = .{};
    const settings: Probe.Settings = .{};
    const fx1 = [_]hooks.SceneEffect{first.effect(&settings, &Probe.with_hook)};
    const fx2 = [_]hooks.SceneEffect{second.effect(&settings, &Probe.with_hook)};
    const layers = [_]gpu.Layer{ .{ .scene3d = probeScene(rig, &list, &fx1) }, .{ .scene3d = probeScene(rig, &list, &fx2) } };
    try rig.render(.{ .layers = &layers });
    if (first.in_pass == 0) return error.SkipZigTest;
    const st = rig.drawer.scene3dStats();
    try testing.expectEqual(@as(u32, 1), st.occlusion_scenes);
    try testing.expectEqual(@as(u32, 1), st.occlusion_refused);
    try testing.expectEqual(@as(u32, 1), st.occlusion_casters);
    const m = first.occlusion.?;
    try testing.expect(m.valid);
    try testing.expectEqual(@as(f32, 1), m.centre[0]);
    try testing.expectApproxEqAbs(hooks.wet3d.mapHalf(20), m.window.half, 1e-5);
    try testing.expectEqual(@as(f32, 99), m.top);
    try testing.expectEqual(@as(f32, 100), m.range);
    // The matrix is the window's, and the texture is the map (not the dummy).
    try testing.expectEqualSlices(f32, &hooks.wet3d.mapMatrix(m.window, -1, 100), &m.matrix);
    const r = second.occlusion.?;
    try testing.expect(!r.valid);
    // A refused scene is handed the dummy texture to bind, not the map.
    try testing.expect(m.texture != r.texture);
    // A scene that is not lit has no map to serve.
    var unlit: Probe = .{};
    var s = probeScene(rig, &list, &.{unlit.effect(&settings, &Probe.with_hook)});
    s.shadows = null;
    s.lighting.sun = null;
    try shoot(rig, s);
    try testing.expect(unlit.occlusion != null and !unlit.occlusion.?.valid);
    try testing.expectEqual(@as(u32, 1), rig.drawer.scene3dStats().occlusion_refused);
}

/// A fullscreen solid-colour quad for checking which in-pass phase runs around scene blending.
/// It deliberately reuses the post copy shaders; the attached depth is left untouched.
const PhasePaint = struct {
    texture: gpu.Texture,
    pipes: [gpu.hook.slot_count]?*sdl.SDL_GPUGraphicsPipeline = @splat(null),
    formats: [gpu.hook.slot_count]sdl.SDL_GPUTextureFormat = @splat(sdl.SDL_GPU_TEXTUREFORMAT_INVALID),
    draws: u32 = 0,
    depth_is_unavailable: bool = false,

    const Settings = struct {};
    const settings_tag = hooks.typeTag(Settings);

    fn accept(_: *anyopaque, _: *const anyopaque, _: *const hooks.SceneParams, out: hooks.PayloadWriter) gpu.hook.AcceptError!?hooks.Needs {
        try out.put(@as(u32, 1));
        return .{};
    }

    fn ensure(owner: *anyopaque, p: *const hooks.EnsureParams) gpu.hook.Error!void {
        const paint: *PhasePaint = @ptrCast(@alignCast(owner));
        var vs: ?*sdl.SDL_GPUShader = null;
        var fs: ?*sdl.SDL_GPUShader = null;
        defer {
            if (vs) |shader| sdl.SDL_ReleaseGPUShader(p.device.handle, shader);
            if (fs) |shader| sdl.SDL_ReleaseGPUShader(p.device.handle, shader);
        }
        for (p.formats, 0..) |format, slot| {
            if (format == sdl.SDL_GPU_TEXTUREFORMAT_INVALID or (paint.pipes[slot] != null and paint.formats[slot] == format)) continue;
            if (vs == null) vs = try gpu.hookpost.fullscreenVertex(p.device);
            if (fs == null) fs = try hooks.shader(p.device, host.shaders.post_copy, sdl.SDL_GPU_SHADERSTAGE_FRAGMENT, 1, 0, 0);
            const color = [_]sdl.SDL_GPUColorTargetDescription{.{ .format = format }};
            const made = sdl.SDL_CreateGPUGraphicsPipeline(p.device.handle, &.{
                .vertex_shader = vs.?,
                .fragment_shader = fs.?,
                .primitive_type = sdl.SDL_GPU_PRIMITIVETYPE_TRIANGLELIST,
                .rasterizer_state = .{ .cull_mode = sdl.SDL_GPU_CULLMODE_NONE, .enable_depth_clip = true },
                .depth_stencil_state = .{
                    .compare_op = sdl.SDL_GPU_COMPAREOP_ALWAYS,
                    .enable_depth_test = true,
                    .enable_depth_write = false,
                },
                .target_info = .{
                    .color_target_descriptions = &color,
                    .num_color_targets = color.len,
                    .depth_stencil_format = hooks.depth_format,
                    .has_depth_stencil_target = true,
                },
            }) orelse return error.PipelineCreation;
            if (paint.pipes[slot]) |old| sdl.SDL_ReleaseGPUGraphicsPipeline(p.device.handle, old);
            paint.pipes[slot] = made;
            paint.formats[slot] = format;
        }
    }

    fn draw(_: *anyopaque, _: []align(16) const u8, _: *const hooks.PassParams) void {}

    fn drawInPass(owner: *anyopaque, payload: []align(16) const u8, p: *const hooks.PassParams, pass: *sdl.SDL_GPURenderPass) void {
        const paint: *PhasePaint = @ptrCast(@alignCast(owner));
        if (hooks.payloadAs(u32, payload).* != 1) return;
        const pipe = paint.pipes[p.format_slot] orelse return;
        sdl.SDL_BindGPUGraphicsPipeline(pass, pipe);
        sdl.SDL_BindGPUFragmentSamplers(pass, 0, &.{
            .texture = p.resolver.resolve(p.resolver.ctx, paint.texture.handle),
            .sampler = p.nearest,
        }, 1);
        sdl.SDL_DrawGPUPrimitives(pass, 3, 1, 0, 0);
        paint.draws += 1;
        paint.depth_is_unavailable = p.depth == null;
    }

    const opaque_vtable: hooks.VTable = .{
        .tag = settings_tag,
        .accept = accept,
        .ensure = ensure,
        .draw = draw,
        .draw_in_pass_opaque = drawInPass,
    };
    const legacy_vtable: hooks.VTable = .{
        .tag = settings_tag,
        .accept = accept,
        .ensure = ensure,
        .draw = draw,
        .draw_in_pass = drawInPass,
    };

    fn effect(paint: *PhasePaint, settings: *const Settings, vtable: *const hooks.VTable) hooks.SceneEffect {
        return .{ .owner = paint, .settings = settings, .tag = settings_tag, .vtable = vtable };
    }

    fn deinit(paint: *PhasePaint, device: hooks.Device) void {
        for (&paint.pipes) |*pipe| {
            if (pipe.*) |old| sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, old);
            pipe.* = null;
        }
    }
};

fn isMostlyRed(rgb: [3]u8) bool {
    return @as(u16, rgb[0]) > @as(u16, rgb[1]) + 24 and @as(u16, rgb[0]) > @as(u16, rgb[2]) + 24;
}

fn isMostlyBlue(rgb: [3]u8) bool {
    return @as(u16, rgb[2]) > @as(u16, rgb[0]) + 24 and @as(u16, rgb[2]) > @as(u16, rgb[1]) + 24;
}

fn isGreen(rgb: [3]u8) bool {
    return rgb[1] > 230 and rgb[0] < 24 and rgb[2] < 24;
}

test "opaque in-pass effects run before blended meshes and billboards; legacy effects run after them" {
    const a = testing.allocator;
    const rig = try base.Rig.init(a);
    defer rig.deinit(a);

    const bytes = try host.shapes.cube(a, 1, .{
        .metallic = 0,
        .roughness = 1,
        .alpha_mode = .blend,
        .base_color = .{ 1, 0, 0, 0.6 },
    }, &.{});
    defer a.free(bytes);
    const glass = try rig.drawer.loadMesh(bytes, null);
    defer rig.drawer.unloadMesh(glass);

    const white_pixels = [_]u8{ 255, 255, 255, 255 };
    const green_pixels = [_]u8{ 0, 255, 0, 255 };
    const blue_pixels = [_]u8{ 0, 0, 255, 160 };
    const white = try rig.drawer.loadRgba(&white_pixels, 1, 1, 4);
    defer rig.drawer.releaseTexture(white);
    const green = try rig.drawer.loadRgba(&green_pixels, 1, 1, 4);
    defer rig.drawer.releaseTexture(green);
    const blue = try rig.drawer.loadRgba(&blue_pixels, 1, 1, 4);
    defer rig.drawer.releaseTexture(blue);

    var early_paint = PhasePaint{ .texture = white };
    var legacy_white = PhasePaint{ .texture = white };
    var legacy_green = PhasePaint{ .texture = green };
    defer {
        rig.drawer.wait() catch {};
        early_paint.deinit(rig.drawer.device);
        legacy_white.deinit(rig.drawer.device);
        legacy_green.deinit(rig.drawer.device);
    }

    var cam = g3.Camera.perspective(0.9, 1, 0.1, 100, .metal);
    cam.lookAt(Vec3.init(0, 0, 6), Vec3.zero, Vec3.unit_y);
    const scene_instances = [_]gpu.Instance3d{
        .{
            .mesh = rig.cube,
            .world = Mat4.fromTrs(.{ .scale = Vec3.splat(1.5) }),
            .tint = .{ 0.08, 0.08, 0.08, 1 },
        },
        .{
            .mesh = glass,
            .world = Mat4.fromTrs(.{ .translation = Vec3.init(-2, 0, 0), .scale = Vec3.splat(1.5) }),
        },
    };
    const sprite = [_]gpu.Billboard3d{.{
        .texture = blue,
        .src = .{ .x = 0, .y = 0, .w = 1, .h = 1 },
        .position = .{ 2, 0, 0.2 },
        .size = .{ 1.5, 1.5 },
        .pivot = .{ 0.5, 0.5 },
        .blend = true,
    }};
    var scene: gpu.Scene3d = .{
        .camera = cam,
        .clear = .{ .color_depth = .{ .r = 0, .g = 0, .b = 0, .a = 255 } },
        .lighting = .{ .sun = null, .ambient = .{ .flat = .{ 1, 1, 1 } } },
        .instances = &scene_instances,
        .billboards = &sprite,
    };

    const settings: PhasePaint.Settings = .{};
    var effects = [_]hooks.SceneEffect{early_paint.effect(&settings, &PhasePaint.opaque_vtable)};
    scene.effects = &effects;
    try shoot(rig, scene);
    try testing.expectEqual(@as(u32, 1), early_paint.draws);
    const red_pixel = rig.px(22, 64);
    const blue_pixel = rig.px(106, 64);
    const sentinel_pixel = rig.px(64, 64);
    std.debug.print("opaque hook pixels: mesh={any}, billboard={any}, opaque sentinel={any}\n", .{ red_pixel, blue_pixel, sentinel_pixel });
    try testing.expect(early_paint.depth_is_unavailable);
    try testing.expect(isMostlyRed(red_pixel));
    try testing.expect(isMostlyBlue(blue_pixel));
    // The opaque centre cube is white only if the opaque hook ran after scene geometry.
    try testing.expectEqualSlices(u8, &.{ 255, 255, 255 }, &rig.px(64, 64));

    // The same scene through the old callback paints after blending, so neither translucent object remains visible.
    var old_effects = [_]hooks.SceneEffect{legacy_white.effect(&settings, &PhasePaint.legacy_vtable)};
    scene.effects = &old_effects;
    try shoot(rig, scene);
    try testing.expectEqual(@as(u32, 1), legacy_white.draws);
    try testing.expect(legacy_white.depth_is_unavailable);
    const legacy_mesh_pixel = rig.px(22, 64);
    const legacy_billboard_pixel = rig.px(106, 64);
    std.debug.print("legacy hook pixels: mesh={any}, billboard={any}\n", .{ legacy_mesh_pixel, legacy_billboard_pixel });
    try testing.expectEqualSlices(u8, &.{ 255, 255, 255 }, &legacy_mesh_pixel);
    try testing.expectEqualSlices(u8, &.{ 255, 255, 255 }, &legacy_billboard_pixel);

    // This second legacy effect is listed before the opaque one; phase order still paints it over both blended objects.
    early_paint.draws = 0;
    var ordered_effects = [_]hooks.SceneEffect{
        legacy_green.effect(&settings, &PhasePaint.legacy_vtable),
        early_paint.effect(&settings, &PhasePaint.opaque_vtable),
    };
    scene.effects = &ordered_effects;
    try shoot(rig, scene);
    try testing.expectEqual(@as(u32, 1), early_paint.draws);
    try testing.expectEqual(@as(u32, 1), legacy_green.draws);
    const ordered_mesh_pixel = rig.px(22, 64);
    const ordered_billboard_pixel = rig.px(106, 64);
    std.debug.print("listed-first legacy hook pixels: mesh={any}, billboard={any}\n", .{ ordered_mesh_pixel, ordered_billboard_pixel });
    try testing.expect(isGreen(ordered_mesh_pixel));
    try testing.expect(isGreen(ordered_billboard_pixel));
}
