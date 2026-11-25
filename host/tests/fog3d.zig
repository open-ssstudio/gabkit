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
