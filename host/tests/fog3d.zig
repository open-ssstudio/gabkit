//! Volumetric fog (docs/3d.md "Volumetric fog"): the CPU half on a `HeadlessDrawer` (counters, refusal, the lit chunk of a
//! fog-only scene) and the GPU pixels (lavapipe in CI): in-scatter from a light and from the sun's shadowed cascade,
//! transmittance, the modulation texture, the temporal history, pre-warming and steady-state allocation and creation freedom.
//! Every surface here is black unless a test says otherwise, so what the picture shows is the fog alone.
const std = @import("std");
const host = @import("../root.zig");
const gpu = host.gpu;
const sdl = host.sdl;
const g3 = host.scene3d;
const Vec3 = g3.Vec3;
const Mat4 = g3.Mat4;
const base = @import("scene3d.zig");
const Rig = base.Rig;
const size = base.size;

const testing = std.testing;

const black: host.ui.draw.Color = .{ .r = 0, .g = 0, .b = 0, .a = 255 };
const dark: gpu.Lighting3d = .{ .sun = null, .ambient = .{ .flat = .{ 0, 0, 0 } } };

fn lum(c: [3]u8) f32 {
    return (@as(f32, @floatFromInt(c[0])) + @as(f32, @floatFromInt(c[1])) + @as(f32, @floatFromInt(c[2]))) / 3.0;
}

fn lookCamera(eye: Vec3, target: Vec3) g3.Camera {
    var cam = g3.Camera.perspective(0.9, 1.0, 0.1, 100, .metal);
    cam.lookAt(eye, target, Vec3.unit_y);
    return cam;
}

fn lumAt(rig: *const Rig, cam: g3.Camera, p: Vec3) f32 {
    const s = cam.project(p, .{ .width = size, .height = size }).?;
    return lum(rig.px(@intFromFloat(s.x), @intFromFloat(s.y)));
}

fn blackCube(rig: *Rig) !gpu.MeshId {
    const bytes = try host.shapes.cube(testing.allocator, 1, .{ .base_color = .{ 0, 0, 0, 1 }, .metallic = 0, .roughness = 1 }, &.{});
    defer testing.allocator.free(bytes);
    return rig.drawer.loadMesh(bytes, null);
}

fn box(mesh: gpu.MeshId, c: Vec3, s: Vec3) gpu.Instance3d {
    return .{ .mesh = mesh, .world = Mat4.fromTrs(.{ .translation = c, .scale = s }) };
}

fn shoot(rig: *Rig, scene: gpu.Scene3d) !void {
    const layers = [_]gpu.Layer{.{ .scene3d = scene }};
    try rig.render(.{ .layers = &layers });
}

/// A uniform fog with no animation and no history, so a frame is the fog's steady state.
fn plain(density: f32) gpu.Fog3d {
    return .{ .density = density, .noise = .{ .strength = 0 }, .anisotropy = 0, .ambient = 0, .sun_scale = 1, .lights_scale = 1, .history_weight = 0, .quality = .high };
}

fn skipIfUnsupported(rig: *const Rig) !void {
    if (rig.drawer.fogInfo().state == .unsupported) return error.SkipZigTest;
}

test "a fog-off scene is untouched, whatever frames with fog came before" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const cube = try blackCube(rig);
    const list = [_]gpu.Instance3d{ box(cube, Vec3.init(0, 0, -8), Vec3.init(40, 40, 0.2)), .{ .mesh = rig.cube, .world = Mat4.translation(Vec3.init(0, 0, -2)) } };
    const lighting: gpu.Lighting3d = .{ .sun = .{ .direction = .{ 1, -1, -0.3 } }, .ambient = .{ .flat = .{ 0.2, 0.2, 0.2 } } };
    const cam = lookCamera(Vec3.init(0, 1, 6), Vec3.init(0, 0, 0));
    var scene: gpu.Scene3d = .{ .camera = cam, .clear = .{ .color_depth = black }, .lighting = lighting, .instances = &list };
    try shoot(rig, scene);
    const first = rig.pixels;
    try testing.expectEqual(@as(u32, 0), rig.drawer.scene3dStats().fog_scenes);
    try testing.expectEqual(@as(u64, 0), rig.drawer.fogInfo().bytes);
    scene.fog = plain(0.1);
    try shoot(rig, scene);
    try testing.expect(!std.mem.eql(u8, &first, &rig.pixels) or rig.drawer.fogInfo().state == .unsupported);
    scene.fog = null;
    try shoot(rig, scene);
    try testing.expectEqualSlices(u8, &first, &rig.pixels);
    try testing.expectEqual(@as(u32, 0), rig.drawer.scene3dStats().fog_scenes);
}

test "a column in front of a light is brighter than one far from it" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const cube = try blackCube(rig);
    const list = [_]gpu.Instance3d{box(cube, Vec3.init(0, 0, -6), Vec3.init(60, 60, 0.2))};
    const cam = lookCamera(Vec3.init(0, 2, 12), Vec3.init(0, 2, 0));
    var lamp = [_]gpu.Light3d{.{ .position = .{ -3, 2, 0 }, .range = 6, .intensity = 3, .color = .{ 1, 0.9, 0.7 } }};
    try shoot(rig, .{ .camera = cam, .clear = .{ .color_depth = black }, .lighting = dark, .instances = &list, .lights = &lamp, .fog = plain(0.12) });
    try skipIfUnsupported(rig);
    const near = lumAt(rig, cam, Vec3.init(-3, 2, -6));
    const far = lumAt(rig, cam, Vec3.init(5, 2, -6));
    try testing.expect(near > 8);
    try testing.expect(near > far * 3);
    // Warm light: red above blue in the lamp's column.
    const at = cam.project(Vec3.init(-3, 2, -6), .{ .width = size, .height = size }).?;
    const c = rig.px(@intFromFloat(at.x), @intFromFloat(at.y));
    try testing.expect(c[0] > c[2]);
    // The same scene without the fog is black (no ambient, no sun, black surfaces).
    try shoot(rig, .{ .camera = cam, .clear = .{ .color_depth = black }, .lighting = dark, .instances = &list, .lights = &lamp });
    try testing.expect(lumAt(rig, cam, Vec3.init(-3, 2, -6)) < 1);
}

test "the sun's shadow darkens the fog that lies in it" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const cube = try blackCube(rig);
    // A long black wall casts a wedge of shadow along its +x side; the camera looks down the wedge.
    const list = [_]gpu.Instance3d{ box(cube, Vec3.init(0, 1, 0), Vec3.init(2, 2, 40)), box(cube, Vec3.init(0, 0, -24), Vec3.init(60, 60, 0.2)) };
    const cam = lookCamera(Vec3.init(2, 0.5, 14), Vec3.init(2, 0.5, 0));
    const sun: gpu.Lighting3d = .{ .sun = .{ .direction = .{ 1, -1, 0 }, .intensity = 0.5 }, .ambient = .{ .flat = .{ 0, 0, 0 } } };
    var scene: gpu.Scene3d = .{ .camera = cam, .clear = .{ .color_depth = black }, .lighting = sun, .instances = &list, .fog = plain(0.03) };
    try shoot(rig, scene);
    try skipIfUnsupported(rig);
    const lit_in_shadow_column = lumAt(rig, cam, Vec3.init(2, 0.5, -10));
    const lit_control = lumAt(rig, cam, Vec3.init(5, 0.5, -10));
    try testing.expect(lit_in_shadow_column > 4);
    scene.shadows = .{ .cascades = 2, .sun_resolution = 1024, .light_resolution = 256, .max_distance = 60 };
    try shoot(rig, scene);
    const shadowed = lumAt(rig, cam, Vec3.init(2, 0.5, -10));
    try testing.expect(shadowed < lit_in_shadow_column * 0.6);
    // A column outside the wedge keeps its light.
    try testing.expectApproxEqAbs(lit_control, lumAt(rig, cam, Vec3.init(5, 0.5, -10)), lit_control * 0.2 + 2);
}

test "transmittance falls with distance and is one at zero density" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const cube = try blackCube(rig);
    _ = cube;
    // A white wall facing the camera at growing distances, lit by flat ambient only; the fog scatters nothing (albedo 0), so
    // the pixel is the wall times the transmittance.
    const lighting: gpu.Lighting3d = .{ .sun = null, .ambient = .{ .flat = .{ 1, 1, 1 } } };
    const cam = lookCamera(Vec3.init(0, 0, 4), Vec3.zero);
    var fog = plain(0.06);
    fog.albedo = .{ 0, 0, 0 };
    var last: f32 = 1e9;
    var off: f32 = 0;
    for ([_]f32{ 2, 8, 16, 30, 50 }, 0..) |d, i| {
        const list = [_]gpu.Instance3d{.{ .mesh = rig.cube, .world = Mat4.fromTrs(.{ .translation = Vec3.init(0, 0, 4 - d), .scale = Vec3.init(200, 200, 0.1) }) }};
        try shoot(rig, .{ .camera = cam, .clear = .{ .color_depth = black }, .lighting = lighting, .instances = &list, .fog = fog });
        try skipIfUnsupported(rig);
        const v = lum(rig.px(size / 2, size / 2));
        if (i == 0) {
            try shoot(rig, .{ .camera = cam, .clear = .{ .color_depth = black }, .lighting = lighting, .instances = &list });
            off = lum(rig.px(size / 2, size / 2));
        }
        try testing.expect(v < last);
        last = v;
    }
    try testing.expect(last < off * 0.3);
    // Zero density: the fog is there and changes nothing.
    const list = [_]gpu.Instance3d{.{ .mesh = rig.cube, .world = Mat4.fromTrs(.{ .translation = Vec3.init(0, 0, -10), .scale = Vec3.init(200, 200, 0.1) }) }};
    try shoot(rig, .{ .camera = cam, .clear = .{ .color_depth = black }, .lighting = lighting, .instances = &list });
    const plain_pixels = rig.pixels;
    try shoot(rig, .{ .camera = cam, .clear = .{ .color_depth = black }, .lighting = lighting, .instances = &list, .fog = plain(0) });
    try testing.expect(rig.drawer.scene3dStats().fog_scenes == 1);
    for (plain_pixels, rig.pixels) |x, y| try testing.expect(@abs(@as(i32, x) - @as(i32, y)) <= 1);
}

test "a region the modulation texture zeroes has no fog" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const cube = try blackCube(rig);
    const list = [_]gpu.Instance3d{box(cube, Vec3.init(0, 0, -6), Vec3.init(60, 60, 0.2))};
    const cam = lookCamera(Vec3.init(0, 2, 12), Vec3.init(0, 2, 0));
    var lamp = [_]gpu.Light3d{.{ .position = .{ 0, 2, 0 }, .range = 12, .intensity = 20 }};
    const zero = [16]u8{ 0, 0, 0, 255, 0, 0, 0, 255, 0, 0, 0, 255, 0, 0, 0, 255 };
    const tex = try rig.drawer.loadRgba(&zero, 2, 2, 8);
    var fog = plain(0.1);
    var scene: gpu.Scene3d = .{ .camera = cam, .clear = .{ .color_depth = black }, .lighting = dark, .instances = &list, .lights = &lamp };
    // Without fog: the wall's own (specular) light, the baseline every fog-free column must return to.
    try shoot(rig, scene);
    const clear = lumAt(rig, cam, Vec3.init(0, 2, -6));
    scene.fog = fog;
    try shoot(rig, scene);
    try skipIfUnsupported(rig);
    const fogged = lumAt(rig, cam, Vec3.init(0, 2, -6));
    try testing.expect(fogged > clear + 20);
    // The texture covers the whole view: the density there is zero, so the picture is the fog-off one.
    fog.modulation = .{ .texture = tex, .rect = .{ -50, -50, 50, 50 }, .outside = 1 };
    scene.fog = fog;
    try shoot(rig, scene);
    try testing.expectApproxEqAbs(clear, lumAt(rig, cam, Vec3.init(0, 2, -6)), 1.5);
    // Outside the rectangle the outside factor applies: 1 keeps the fog, 0 removes it.
    fog.modulation.?.rect = .{ 40, 40, 50, 50 };
    scene.fog = fog;
    try shoot(rig, scene);
    try testing.expectApproxEqAbs(fogged, lumAt(rig, cam, Vec3.init(0, 2, -6)), 2);
    fog.modulation.?.outside = 0;
    scene.fog = fog;
    try shoot(rig, scene);
    try testing.expectApproxEqAbs(clear, lumAt(rig, cam, Vec3.init(0, 2, -6)), 1.5);
}

test "a non-finite FogModulation.outside falls back to 1 and a huge one is clamped to the cap" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const cube = try blackCube(rig);
    const list = [_]gpu.Instance3d{box(cube, Vec3.init(0, 0, -6), Vec3.init(60, 60, 0.2))};
    const cam = lookCamera(Vec3.init(0, 2, 12), Vec3.init(0, 2, 0));
    var lamp = [_]gpu.Light3d{.{ .position = .{ 0, 2, 0 }, .range = 12, .intensity = 20 }};
    const zero = [16]u8{ 0, 0, 0, 255, 0, 0, 0, 255, 0, 0, 0, 255, 0, 0, 0, 255 };
    const tex = try rig.drawer.loadRgba(&zero, 2, 2, 8);
    var scene: gpu.Scene3d = .{ .camera = cam, .clear = .{ .color_depth = black }, .lighting = dark, .instances = &list, .lights = &lamp, .fog = plain(0.1) };
    try shoot(rig, scene);
    try skipIfUnsupported(rig);
    const fogged = lumAt(rig, cam, Vec3.init(0, 2, -6));
    // The rectangle is far from the view, so every voxel takes the outside factor.
    var fog = plain(0.1);
    fog.modulation = .{ .texture = tex, .rect = .{ 40, 40, 50, 50 }, .outside = std.math.nan(f32) };
    scene.fog = fog;
    try shoot(rig, scene);
    try testing.expectApproxEqAbs(fogged, lumAt(rig, cam, Vec3.init(0, 2, -6)), 2);
    // Infinity is not finite: it falls back to 1 like NaN. A finite huge value is clamped to the cap (1000): the same picture.
    fog.modulation.?.outside = std.math.inf(f32);
    scene.fog = fog;
    try shoot(rig, scene);
    try testing.expectApproxEqAbs(fogged, lumAt(rig, cam, Vec3.init(0, 2, -6)), 2);
    fog.modulation.?.outside = 1000;
    scene.fog = fog;
    try shoot(rig, scene);
    const capped = rig.pixels;
    fog.modulation.?.outside = 1e30;
    scene.fog = fog;
    try shoot(rig, scene);
    try testing.expectEqualSlices(u8, &capped, &rig.pixels);
}

fn historyRun(a: std.mem.Allocator, frames: usize) ![size * size * 4]u8 {
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const cube = try blackCube(rig);
    const list = [_]gpu.Instance3d{box(cube, Vec3.init(0, 0, -6), Vec3.init(60, 60, 0.2))};
    const cam = lookCamera(Vec3.init(0, 2, 12), Vec3.init(0, 2, 0));
    var lamp = [_]gpu.Light3d{.{ .position = .{ 0, 2, 0 }, .range = 12, .intensity = 20 }};
    var fog = plain(0.1);
    fog.history_weight = 0.9;
    fog.noise = .{ .strength = 0.5 };
    for (0..frames) |n| {
        fog.time = @as(f32, @floatFromInt(n)) * 0.1;
        try shoot(rig, .{ .camera = cam, .clear = .{ .color_depth = black }, .lighting = dark, .instances = &list, .lights = &lamp, .fog = fog });
    }
    return rig.pixels;
}

test "the temporal history is deterministic: two runs of the same frames give the same pixels" {
    const a = testing.allocator;
    const one = try historyRun(a, 6);
    const two = try historyRun(a, 6);
    try testing.expectEqualSlices(u8, &one, &two);
    // The history matters: the sixth frame is not the first.
    const first = try historyRun(a, 1);
    try testing.expect(!std.mem.eql(u8, &one, &first));
}

test "history_reset drops the history: every frame is a first frame" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const cube = try blackCube(rig);
    const list = [_]gpu.Instance3d{box(cube, Vec3.init(0, 0, -6), Vec3.init(60, 60, 0.2))};
    const cam = lookCamera(Vec3.init(0, 2, 12), Vec3.init(0, 2, 0));
    var lamp = [_]gpu.Light3d{.{ .position = .{ 0, 2, 0 }, .range = 12, .intensity = 20 }};
    var fog = plain(0.1);
    fog.history_weight = 0.9;
    fog.history_reset = true;
    const scene: gpu.Scene3d = .{ .camera = cam, .clear = .{ .color_depth = black }, .lighting = dark, .instances = &list, .lights = &lamp, .fog = fog };
    try shoot(rig, scene);
    try skipIfUnsupported(rig);
    const first = rig.pixels;
    for (0..4) |_| try shoot(rig, scene);
    try testing.expectEqualSlices(u8, &first, &rig.pixels);
}

test "a device that cannot run the fog draws the scene unfogged and counts it" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const cube = try blackCube(rig);
    const list = [_]gpu.Instance3d{box(cube, Vec3.init(0, 0, -6), Vec3.init(60, 60, 0.2))};
    const cam = lookCamera(Vec3.init(0, 2, 12), Vec3.init(0, 2, 0));
    var lamp = [_]gpu.Light3d{.{ .position = .{ 0, 2, 0 }, .range = 12, .intensity = 20 }};
    var scene: gpu.Scene3d = .{ .camera = cam, .clear = .{ .color_depth = black }, .lighting = dark, .instances = &list, .lights = &lamp };
    try shoot(rig, scene);
    const without = rig.pixels;
    rig.drawer.scene.fog_state = .unsupported;
    scene.fog = plain(0.1);
    try shoot(rig, scene);
    try testing.expectEqual(@as(u32, 1), rig.drawer.scene3dStats().fog_unsupported);
    try testing.expectEqual(@as(u32, 0), rig.drawer.scene3dStats().fog_scenes);
    try testing.expectEqualSlices(u8, &without, &rig.pixels);
}

test "two fogged scenes in one frame: the first fogs, the second is refused and counted" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const cube = try blackCube(rig);
    const list = [_]gpu.Instance3d{box(cube, Vec3.init(0, 0, -6), Vec3.init(60, 60, 0.2))};
    const cam = lookCamera(Vec3.init(0, 2, 12), Vec3.init(0, 2, 0));
    var lamp = [_]gpu.Light3d{.{ .position = .{ 0, 2, 0 }, .range = 12, .intensity = 20 }};
    const scene: gpu.Scene3d = .{ .camera = cam, .clear = .{ .color_depth = black }, .lighting = dark, .instances = &list, .lights = &lamp, .fog = plain(0.1) };
    const layers = [_]gpu.Layer{ .{ .scene3d = scene }, .{ .scene3d = scene } };
    try rig.render(.{ .layers = &layers });
    try skipIfUnsupported(rig);
    const stats = rig.drawer.scene3dStats();
    try testing.expectEqual(@as(u32, 1), stats.fog_scenes);
    try testing.expectEqual(@as(u32, 1), stats.fog_refused);
}

fn fogScene(mesh: gpu.MeshId, list: *[1]gpu.Instance3d, lamp: *[2]gpu.Light3d, t: usize) gpu.Scene3d {
    const f: f32 = @floatFromInt(t);
    list[0] = box(mesh, Vec3.init(0, 0, -6), Vec3.init(60, 60, 0.2));
    lamp[0] = .{ .position = .{ @sin(f * 0.3) * 3, 2, 0 }, .range = 8, .intensity = 20 };
    lamp[1] = .{ .position = .{ 2, 2, 1 }, .range = 5, .intensity = 10, .shadow = true };
    var fog = plain(0.08);
    fog.history_weight = 0.9;
    fog.time = f * 0.05;
    fog.noise = .{ .strength = 0.4 };
    return .{
        .camera = lookCamera(Vec3.init(0, 2, 12), Vec3.init(0, 2, 0)),
        .clear = .{ .color_depth = black },
        .lighting = .{ .sun = .{ .direction = .{ 1, -1, 0 }, .intensity = 1 }, .ambient = .{ .flat = .{ 0.02, 0.02, 0.02 } } },
        .instances = list,
        .lights = lamp,
        .shadows = .{ .cascades = 2, .sun_resolution = 512, .light_resolution = 256, .spots = 0, .points = 1 },
        .fog = fog,
    };
}

test "fog frames are allocation free once warm and create no GPU object mid-frame" {
    var device = try base.gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var counter = std.testing.FailingAllocator.init(testing.allocator, .{});
    var drawer = try gpu.Drawer.init(counter.allocator(), device, .{ .max_quads = 16 });
    defer drawer.deinit();
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    const bytes = try host.shapes.cube(testing.allocator, 1, .{ .base_color = .{ 0, 0, 0, 1 } }, &.{});
    defer testing.allocator.free(bytes);
    const mesh = try drawer.loadMesh(bytes, null);
    var list: [1]gpu.Instance3d = undefined;
    var lamp: [2]gpu.Light3d = undefined;
    // Pre-warm: the volumes, the compute pipelines and the fog pipelines exist before the first fogged frame.
    try drawer.prepareLights(.{ .shadows = .{ .cascades = 2, .sun_resolution = 512, .light_resolution = 256, .spots = 0, .points = 1 } });
    try drawer.prepareFog(.{ .viewport = .{ size, size }, .quality = .high });
    if (drawer.fogInfo().state == .unsupported) return error.SkipZigTest;
    try testing.expect(drawer.fogInfo().bytes > 0);
    const state = &drawer.scene;
    try testing.expect(state.fog_compute[0] != null and state.fog_compute[1] != null);
    try testing.expect(state.pipes[0].fog.mesh[0] != null and state.pipes[0].fog.billboard[0] != null);
    const volumes = state.fog_volumes.integrated;
    for (0..12) |t| {
        const layers = [_]gpu.Layer{.{ .scene3d = fogScene(mesh, &list, &lamp, t) }};
        _ = try drawer.render(target, .{ .layers = &layers });
    }
    try drawer.wait();
    try testing.expect(drawer.scene3dStats().fog_scenes == 1);
    try testing.expect(state.fog_volumes.integrated == volumes);
    const allocations = counter.allocations;
    const resizes = counter.resize_index;
    const counters = gpu.gpu_counters;
    const before = counters.*;
    for (12..28) |t| {
        const layers = [_]gpu.Layer{.{ .scene3d = fogScene(mesh, &list, &lamp, t) }};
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
    try testing.expectEqual(before.textures_created, counters.textures_created);
    try testing.expect(state.fog_volumes.integrated == volumes);
}

test "prepareFog refuses inside the compose window and is idempotent" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    try rig.drawer.prepareFog(.{ .viewport = .{ size, size } });
    const bytes = rig.drawer.fogInfo().bytes;
    const textures = gpu.gpu_counters.textures_created;
    try rig.drawer.prepareFog(.{ .viewport = .{ size, size } });
    try testing.expectEqual(bytes, rig.drawer.fogInfo().bytes);
    try testing.expectEqual(textures, gpu.gpu_counters.textures_created);
    gpu.Guard.compose_open = true;
    defer gpu.Guard.compose_open = false;
    try testing.expectError(error.Scene3dPreparedWhileComposing, rig.drawer.prepareFog(.{}));
}

// -- the CPU half ----------------------------------------------------------------------------------------------------

test "the headless drawer counts a fogged scene and refuses a second one; a fog-only scene builds the light chunk" {
    var h = try gpu.HeadlessDrawer.init(testing.allocator, .{ .max_quads = 16 });
    defer h.deinit();
    const bytes = try host.shapes.cube(testing.allocator, 1, .{}, &.{});
    defer testing.allocator.free(bytes);
    const cube = try h.loadMesh(bytes, null);
    const list = [_]gpu.Instance3d{.{ .mesh = cube }};
    const cam = lookCamera(Vec3.init(0, 4, 8), Vec3.zero);
    var scene: gpu.Scene3d = .{ .camera = cam, .instances = &list };
    var layers = [_]gpu.Layer{.{ .scene3d = scene }};
    _ = try h.prepare(256, 256, .{ .layers = &layers });
    try testing.expectEqual(@as(u32, 0), h.scene3dStats().fog_scenes);
    try testing.expectEqual(@as(usize, 0), h.inner.scene.lit.items.len);
    scene.fog = .{};
    layers = .{.{ .scene3d = scene }};
    _ = try h.prepare(256, 256, .{ .layers = &layers });
    const one = h.scene3dStats();
    try testing.expectEqual(@as(u32, 1), one.fog_scenes);
    try testing.expectEqual(@as(u32, 0), one.fog_refused);
    try testing.expect(h.inner.scene.lit.items.len != 0);
    try testing.expect(one.fog_grid[2] == 64 and one.fog_grid[0] % 8 == 0 and one.fog_bytes == 3 * @as(u64, one.fog_grid[0]) * one.fog_grid[1] * one.fog_grid[2] * 8);
    // The fog-only scene is not a lit surface scene.
    try testing.expect(!h.inner.scene.scenes.items[0].lit);
    var two = [_]gpu.Layer{ .{ .scene3d = scene }, .{ .scene3d = scene } };
    _ = try h.prepare(256, 256, .{ .layers = &two });
    try testing.expectEqual(@as(u32, 1), h.scene3dStats().fog_scenes);
    try testing.expectEqual(@as(u32, 1), h.scene3dStats().fog_refused);
    // Quality sets the grid: high is finer in x and y and in slices than low.
    scene.fog = .{ .quality = .low };
    layers = .{.{ .scene3d = scene }};
    _ = try h.prepare(256, 256, .{ .layers = &layers });
    const low = h.scene3dStats().fog_grid;
    scene.fog = .{ .quality = .high };
    layers = .{.{ .scene3d = scene }};
    _ = try h.prepare(256, 256, .{ .layers = &layers });
    const high = h.scene3dStats().fog_grid;
    try testing.expect(high[0] > low[0] and high[1] > low[1] and high[2] > low[2]);
}

test "the fog CPU build allocates nothing once warm" {
    var counter = std.testing.FailingAllocator.init(testing.allocator, .{});
    var h = try gpu.HeadlessDrawer.init(counter.allocator(), .{ .max_quads = 16 });
    defer h.deinit();
    const bytes = try host.shapes.cube(testing.allocator, 1, .{}, &.{});
    defer testing.allocator.free(bytes);
    const cube = try h.loadMesh(bytes, null);
    const list = [_]gpu.Instance3d{.{ .mesh = cube }};
    var lights: [20]gpu.Light3d = undefined;
    for (&lights, 0..) |*l, i| l.* = .{ .position = .{ @as(f32, @floatFromInt(i)) - 10, 1, 0 }, .range = 3 };
    const layers = [_]gpu.Layer{.{ .scene3d = .{ .camera = lookCamera(Vec3.init(0, 4, 8), Vec3.zero), .instances = &list, .lights = &lights, .fog = .{} } }};
    for (0..3) |_| _ = try h.prepare(256, 256, .{ .layers = &layers });
    const allocations = counter.allocations;
    const resizes = counter.resize_index;
    for (0..8) |_| _ = try h.prepare(256, 256, .{ .layers = &layers });
    try testing.expectEqual(allocations, counter.allocations);
    try testing.expectEqual(resizes, counter.resize_index);
}

test "a wall beyond max_distance is at least as fogged as one just inside it (the volume's depth axis clamps)" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    // A white wall lit by flat ambient, fog that scatters nothing: the pixel is the wall times the transmittance. The volume
    // reaches 20 m; a repeating depth axis would blend its last slice with the first (clear) one past that.
    const lighting: gpu.Lighting3d = .{ .sun = null, .ambient = .{ .flat = .{ 1, 1, 1 } } };
    const cam = lookCamera(Vec3.init(0, 0, 4), Vec3.zero);
    var fog = plain(0.06);
    fog.albedo = .{ 0, 0, 0 };
    fog.max_distance = 20;
    var seen: [4]f32 = undefined;
    for ([_]f32{ 8, 16, 30, 60 }, 0..) |d, i| {
        const list = [_]gpu.Instance3d{.{ .mesh = rig.cube, .world = Mat4.fromTrs(.{ .translation = Vec3.init(0, 0, 4 - d), .scale = Vec3.init(400, 400, 0.1) }) }};
        try shoot(rig, .{ .camera = cam, .clear = .{ .color_depth = black }, .lighting = lighting, .instances = &list, .fog = fog });
        try skipIfUnsupported(rig);
        seen[i] = lum(rig.px(size / 2, size / 2));
    }
    try testing.expect(seen[0] > seen[1]);
    // Past the end of the volume the wall keeps the transmittance of the whole volume: no lighter than one just inside it.
    try testing.expect(seen[2] <= seen[1] + 1);
    try testing.expect(seen[3] <= seen[1] + 1);
}

const strip_color = [4]f32{ 0.9, 0.6, 0.3, 1 };

/// The number of pixels of the left or right half that are not the clear colour.
fn painted(rig: *const Rig, right: bool) usize {
    var n: usize = 0;
    for (0..size) |y| for (0..size / 2) |i| {
        const c = rig.px(i + @as(usize, if (right) size / 2 else 0), y);
        if (c[0] != 60 or c[1] != 60 or c[2] != 60) n += 1;
    };
    return n;
}

test "a fog-only frame draws skinned and VAT crowds that an earlier unfogged frame already drew" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const fixture = @import("anim_fixture.zig");
    const skinned_bytes = try fixture.skinnedBlob(a, false, strip_color);
    defer a.free(skinned_bytes);
    const model = try rig.drawer.loadMesh(skinned_bytes, null);
    const identity = Mat4.identity.m;
    const poses = [_]fixture.Pose{ fixture.pose(&.{ identity, fixture.bend(0, 0) }), fixture.pose(&.{ identity, fixture.bend(0.6, 0) }) };
    const vat_bytes = try fixture.vatBlob(a, skinned_bytes, &.{.{ .name = "bend", .fps = 2, .loop = true, .poses = &poses }});
    defer a.free(vat_bytes);
    const vat = try rig.drawer.loadVat(model, vat_bytes);
    const pal = try fixture.palette(a, false, 0.5, 0);
    defer a.free(pal);
    const grey: host.ui.draw.Color = .{ .r = 60, .g = 60, .b = 60, .a = 255 };
    const skinned = [_]gpu.Instance3d{.{ .mesh = model, .world = Mat4.translation(Vec3.init(-1.2, 0, 0)), .skin = pal }};
    const crowd = [_]gpu.VatInstance3d{.{ .vat = vat, .world = Mat4.translation(Vec3.init(1.2, 0, 0)) }};
    const cam = lookCamera(Vec3.init(0, 3, 6), Vec3.init(0, 0, 0));
    const lighting: gpu.Lighting3d = .{ .sun = null, .ambient = .{ .flat = .{ 0.8, 0.8, 0.8 } } };
    var scene: gpu.Scene3d = .{ .camera = cam, .clear = .{ .color_depth = grey }, .lighting = lighting, .instances = &skinned, .vat_instances = &crowd };
    try shoot(rig, scene);
    const skinned_plain = painted(rig, false);
    const vat_plain = painted(rig, true);
    try testing.expect(skinned_plain > 10 and vat_plain > 10);
    // The same meshes in a fog-only frame (no lights, no sun): both are drawn through the fog pipelines.
    scene.fog = plain(0.001);
    try shoot(rig, scene);
    try skipIfUnsupported(rig);
    try testing.expectEqual(@as(u32, 1), rig.drawer.scene3dStats().fog_scenes);
    try testing.expect(painted(rig, false) * 10 >= skinned_plain * 9);
    try testing.expect(painted(rig, true) * 10 >= vat_plain * 9);
}

/// Read the half-floats themselves. An RGBA8 screenshot can map both infinity and the finite cap to white.
fn expectVolumeCapped(rig: *Rig, texture: *sdl.SDL_GPUTexture, dims: [3]u32) !void {
    const count = dims[0] * dims[1] * dims[2] * 4;
    const device = rig.device;
    const transfer = try device.transfer(sdl.SDL_GPU_TRANSFERBUFFERUSAGE_DOWNLOAD, count * @sizeOf(f16));
    defer sdl.SDL_ReleaseGPUTransferBuffer(device.handle, transfer);
    const cmd = try device.command();
    const copy = sdl.SDL_BeginGPUCopyPass(cmd);
    sdl.SDL_DownloadFromGPUTexture(copy, &.{ .texture = texture, .w = dims[0], .h = dims[1], .d = dims[2] }, &.{ .transfer_buffer = transfer });
    sdl.SDL_EndGPUCopyPass(copy);
    const fence = device.submitFenced(cmd) orelse return error.GpuSubmit;
    defer sdl.SDL_ReleaseGPUFence(device.handle, fence);
    if (!device.waitFence(fence)) return error.GpuWait;
    const raw = sdl.SDL_MapGPUTransferBuffer(device.handle, transfer, false) orelse return error.TransferMap;
    defer sdl.SDL_UnmapGPUTransferBuffer(device.handle, transfer);
    const samples: [*]const f16 = @ptrCast(@alignCast(raw));
    var peak: f16 = 0;
    for (samples[0..count]) |value| {
        if (!std.math.isFinite(value) or value > 60000) {
            std.debug.print("fog volume exceeded the finite cap: {d}\n", .{value});
            return error.FogVolumeExceededCap;
        }
        peak = @max(peak, value);
    }
    try testing.expectEqual(@as(f16, 60000), peak);
}

test "fog injection caps overflowing RGBA16F scatter" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const cube = try blackCube(rig);
    const list = [_]gpu.Instance3d{box(cube, Vec3.init(0, 0, -6), Vec3.init(60, 60, 0.2))};
    const cam = lookCamera(Vec3.init(0, 2, 12), Vec3.init(0, 2, 0));
    var lamp = [_]gpu.Light3d{.{ .position = .{ 0, 2, 0 }, .range = 20, .intensity = 1e6 }};
    // The densest fog: the transmittance underflows to 0 within a few slices, so an infinite scattered value would meet 0 * inf.
    var fog = plain(10);
    fog.anisotropy = 0.95;
    fog.lights_scale = 1e9;
    fog.sun_scale = 1e9;
    fog.ambient = 1e9;
    fog.albedo = .{ 1e9, 1e9, 1e9 };
    fog.history_weight = 0.9;
    for (0..4) |_| {
        try shoot(rig, .{ .camera = cam, .clear = .{ .color_depth = black }, .lighting = .{ .sun = .{ .direction = .{ 1, -1, 0 }, .intensity = 1e6 }, .ambient = .{ .flat = .{ 1e6, 1e6, 1e6 } } }, .instances = &list, .lights = &lamp, .fog = fog });
        try skipIfUnsupported(rig);
        const state = &rig.drawer.scene;
        try expectVolumeCapped(rig, state.fog_volumes.scatter[~state.fog_cur].?, state.fog_volumes.dims);
    }
}

test "fog integration caps overflowing accumulated RGBA16F light" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const cube = try blackCube(rig);
    const list = [_]gpu.Instance3d{box(cube, Vec3.init(0, 0, -6), Vec3.init(60, 60, 0.2))};
    const cam = lookCamera(Vec3.init(0, 2, 12), Vec3.init(0, 2, 0));
    // Scatter peaks at 0.05 * 16 * 60,000 = 48,000, below the inject cap.
    // Long columns integrate toward scatter / extinction = 960,000.
    var fog = plain(0.05);
    fog.ambient = 1000;
    fog.albedo = @splat(16);
    try shoot(rig, .{
        .camera = cam,
        .lighting = .{ .sun = null, .ambient = .{ .flat = @splat(1000) } },
        .instances = &list,
        .fog = fog,
    });
    try skipIfUnsupported(rig);
    const volumes = rig.drawer.scene.fog_volumes;
    try expectVolumeCapped(rig, volumes.integrated.?, volumes.dims);
}

test "non-finite fog settings fall back to the defaults" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const cam = lookCamera(Vec3.init(0, 2, 12), Vec3.init(0, 2, 0));
    // Settings the sanitiser clamps (NaN, infinities) behave like the defaults, not like corruption: a white wall under flat
    // ambient reads the same with a NaN density as with no fog (density 0), and is not black.
    const wall_bytes = try host.shapes.cube(testing.allocator, 1, .{ .base_color = .{ 1, 1, 1, 1 }, .metallic = 0, .roughness = 1 }, &.{});
    defer testing.allocator.free(wall_bytes);
    const wall = try rig.drawer.loadMesh(wall_bytes, null);
    const wall_list = [_]gpu.Instance3d{box(wall, Vec3.init(0, 0, -6), Vec3.init(60, 60, 0.2))};
    const bright: gpu.Lighting3d = .{ .sun = null, .ambient = .{ .flat = .{ 1, 1, 1 } } };
    try shoot(rig, .{ .camera = cam, .clear = .{ .color_depth = black }, .lighting = bright, .instances = &wall_list });
    const open = lumAt(rig, cam, Vec3.init(0, 2, -6));
    try testing.expect(open > 100);
    var fog = plain(std.math.nan(f32));
    fog.anisotropy = std.math.inf(f32);
    fog.sun_scale = std.math.nan(f32);
    fog.ambient = std.math.nan(f32);
    fog.albedo = .{ std.math.nan(f32), std.math.inf(f32), -1 };
    try shoot(rig, .{ .camera = cam, .clear = .{ .color_depth = black }, .lighting = bright, .instances = &wall_list, .fog = fog });
    try skipIfUnsupported(rig);
    try testing.expectEqual(@as(u32, 1), rig.drawer.scene3dStats().fog_scenes);
    try testing.expect(@abs(lumAt(rig, cam, Vec3.init(0, 2, -6)) - open) < 3);
}

test "an array texture is no fog modulation: it is ignored and counted" {
    var h = try gpu.HeadlessDrawer.init(testing.allocator, .{ .max_quads = 16 });
    defer h.deinit();
    const bytes = try host.shapes.cube(testing.allocator, 1, .{}, &.{});
    defer testing.allocator.free(bytes);
    const cube = try h.loadMesh(bytes, null);
    const list = [_]gpu.Instance3d{.{ .mesh = cube }};
    // A texture that claims layers; a headless drawer never binds it.
    const tex: gpu.Texture = .{ .handle = @ptrFromInt(0x1000), .width = 1, .height = 1 };
    var arrayed = tex;
    arrayed.layers = 2;
    var scene: gpu.Scene3d = .{ .camera = lookCamera(Vec3.init(0, 4, 8), Vec3.zero), .instances = &list, .fog = .{ .modulation = .{ .texture = tex, .rect = .{ -5, -5, 5, 5 } } } };
    var layers = [_]gpu.Layer{.{ .scene3d = scene }};
    _ = try h.prepare(256, 256, .{ .layers = &layers });
    try testing.expectEqual(@as(u32, 0), h.scene3dStats().fog_modulation_ignored);
    scene.fog.?.modulation.?.texture = arrayed;
    layers = .{.{ .scene3d = scene }};
    _ = try h.prepare(256, 256, .{ .layers = &layers });
    try testing.expectEqual(@as(u32, 1), h.scene3dStats().fog_modulation_ignored);
    try testing.expectEqual(@as(u32, 1), h.scene3dStats().fog_scenes);
    try testing.expect(h.inner.scene.fog_frame.?.uniform.f3[2] == 0);
}

test "a UI 3D view never takes the frame's fog volume from the world scene" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const cube = try blackCube(rig);
    const list = [_]gpu.Instance3d{box(cube, Vec3.init(0, 0, -6), Vec3.init(60, 60, 0.2))};
    const cam = lookCamera(Vec3.init(0, 2, 12), Vec3.init(0, 2, 0));
    const lighting: gpu.Lighting3d = .{ .sun = null, .ambient = .{ .flat = .{ 1, 1, 1 } } };
    var fog = plain(0.08);
    fog.albedo = .{ 0, 0, 0 };
    const Ctx = struct {
        list: []const gpu.Instance3d,
        fog: gpu.Fog3d,
        cam: g3.Camera,
        fn scene(ctx: ?*anyopaque, w: u32, h: u32) gpu.Scene3d {
            _ = w;
            _ = h;
            const self: *const @This() = @ptrCast(@alignCast(ctx.?));
            return .{ .camera = self.cam, .clear = .{ .color_depth = black }, .lighting = .{ .sun = null, .ambient = .{ .flat = .{ 1, 1, 1 } } }, .instances = self.list, .fog = self.fog, .ao = .{}, .dof = .{ .focus = .{ .lens = .{} } }, .soft_particles = true };
        }
    };
    var ctx: Ctx = .{ .list = &list, .fog = fog, .cam = cam };
    try rig.drawer.setView3d(1, .{ .ctx = &ctx, .scene = Ctx.scene });
    const commands = [_]host.ui.draw.Command{.{ .view3d = .{ .id = 1, .dst = .{ .x = 0, .y = 0, .w = 32, .h = 32 } } }};
    const world: gpu.Scene3d = .{ .camera = cam, .clear = .{ .color_depth = black }, .lighting = lighting, .instances = &list, .fog = fog };
    const layers = [_]gpu.Layer{ .{ .scene3d = world }, .{ .ui = .{ .commands = &commands } } };
    try rig.render(.{ .layers = &layers });
    try skipIfUnsupported(rig);
    // Only the world's scene is fogged: the view's fog was dropped, the world's was not refused.
    const stats = rig.drawer.scene3dStats();
    try testing.expectEqual(@as(u32, 1), stats.fog_scenes);
    try testing.expectEqual(@as(u32, 0), stats.fog_refused);
    // Nor the occlusion, the depth of field or the soft particles: the view's were dropped, and nothing was refused or ignored for them.
    try testing.expectEqual(@as(u32, 0), stats.ao_scenes + stats.ao_refused + stats.dof_scenes + stats.dof_refused + stats.dof_ignored + stats.soft_scenes + stats.soft_refused);
    // The world is fogged (the wall is white without fog), the view in the corner is not.
    try testing.expect(lum(rig.px(size / 2, size - 8)) < 250);
    try testing.expect(lum(rig.px(size / 2, size / 2)) < 250);
}

test "pixel-art mode sizes the fog grid from the world target, and a pre-warmed first fogged frame creates nothing" {
    var device = try base.gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const a = testing.allocator;
    var drawer = try gpu.Drawer.init(a, device, .{ .max_quads = 16 });
    defer drawer.deinit();
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    try drawer.enablePost(.{ .quality = .medium, .hdr = true, .pixel_height = 48 });
    const world = drawer.worldPixels(size, size);
    // 48 low-res rows, 48 columns for the 1:1 drawable, plus the overscan texel.
    try testing.expectEqual([2]u32{ 49, 49 }, world);
    const bytes = try host.shapes.cube(a, 1, .{ .base_color = .{ 0, 0, 0, 1 } }, &.{});
    defer a.free(bytes);
    const mesh = try drawer.loadMesh(bytes, null);
    const list = [_]gpu.Instance3d{box(mesh, Vec3.init(0, 0, -6), Vec3.init(60, 60, 0.2))};
    const cam = lookCamera(Vec3.init(0, 2, 12), Vec3.init(0, 2, 0));
    var scene: gpu.Scene3d = .{ .camera = cam, .clear = .{ .color_depth = black }, .lighting = dark, .instances = &list };
    // An unfogged frame first: it builds the world target and everything that is not the fog's.
    {
        const layers = [_]gpu.Layer{ .post_world, .{ .scene3d = scene }, .{ .post = .{} } };
        _ = try drawer.render(target, .{ .layers = &layers });
    }
    try drawer.prepareFog(.{ .viewport = world, .quality = .medium });
    if (drawer.fogInfo().state == .unsupported) return error.SkipZigTest;
    try testing.expectEqual([3]u32{ 8, 8, 64 }, drawer.fogInfo().grid);
    const bytes_before = drawer.fogInfo().bytes;
    const atlas = drawer.scene.atlas;
    try testing.expect(atlas != null and drawer.scene.atlas_sampler != null);
    try drawer.wait();
    const counters = gpu.gpu_counters;
    const before = counters.*;
    scene.fog = plain(0.05);
    scene.fog.?.quality = .medium;
    {
        gpu.Guard.compose_open = true;
        defer gpu.Guard.compose_open = false;
        const layers = [_]gpu.Layer{ .post_world, .{ .scene3d = scene }, .{ .post = .{} } };
        _ = try drawer.render(target, .{ .layers = &layers });
    }
    try drawer.wait();
    try testing.expectEqual(@as(u32, 1), drawer.scene3dStats().fog_scenes);
    try testing.expectEqual([3]u32{ 8, 8, 64 }, drawer.fogInfo().grid);
    try testing.expectEqual(bytes_before, drawer.fogInfo().bytes);
    try testing.expect(drawer.scene.atlas == atlas);
    try testing.expectEqual(@as(u64, 0), counters.violations - before.violations);
    try testing.expectEqual(before.textures_created, counters.textures_created);
}
