//! Ground fog (docs/3d.md "Ground fog (G3-4d)"): the CPU half (the sanitised inputs, the noise texture, the grid's indices) and the GPU
//! pixels (lavapipe in CI): the off path is byte-identical, the fog is a pure function of position and the time input, density
//! thickens it, carvers and a disturbance texture clear it, the disc ends it, a surface above its layer stays clear, the sun's cascades
//! shadow it, the scene count, and the steady state's allocation and creation freedom.
//! Surfaces are black under no light unless a test says otherwise and the fog is white with `lighting` 0 (its flat colour), so a pixel
//! is the fog's opacity (through the sRGB encode: only its order matters, and 0 is the unfogged pixel).
const std = @import("std");
const host = @import("gk_host");
const env = @import("../../src/env3d/ground_fog.zig");
const atlas = @import("../../src/env3d/fog_detail.zig");
const sim_field = @import("../../src/env3d/field3d.zig");
const gpu = host.gpu;
const sdl = host.sdl;
const g3 = host.scene3d;
const Vec3 = g3.Vec3;
const Mat4 = g3.Mat4;
const base = @import("rig.zig");
const Rig = base.Rig;
const size = base.size;

const testing = std.testing;

const grey: host.ui.draw.Color = .{ .r = 60, .g = 60, .b = 60, .a = 255 };
const dark: gpu.Lighting3d = .{ .sun = null, .ambient = .{ .flat = .{ 0, 0, 0 } } };
const Fog = env.GroundFog3d;
const Shot = [size * size * 4]u8;

/// The Godot project's fog in white and flat (`lighting` 0), on the whole disc: a covered black pixel is as bright as the fog is opaque.
const white_fog: Fog = .{ .color = .{ 1, 1, 1 }, .lighting = 0 };

/// A fog that covers the floor at the test camera's scale: 1 m tall and dense, with no coverage holes and a short soft ground, and
/// the clock at a place where the hills are in view. Tests that need "fogged here" or "unfogged there" start from it.
fn solidFog() Fog {
    var f = white_fog;
    f.fog_height = 1;
    f.density = 40;
    f.coverage_softness = 0.01;
    f.ground_softness = 0.05;
    f.time = 5;
    return f;
}

fn lookCamera(eye: Vec3, target: Vec3, fov: f32) g3.Camera {
    var cam = g3.Camera.perspective(fov, 1.0, 0.1, 200, .metal);
    cam.lookAt(eye, target, Vec3.unit_y);
    return cam;
}

/// Looking almost straight down at the middle of the floor from 6 m (84 degrees): the floor in view is about 2.9 m either side of the
/// middle (screen right is +x, screen up is -z, 22 pixels to the metre), and the layer is thin along the view.
fn topDown() g3.Camera {
    return lookCamera(Vec3.init(0, 6, 0.6), Vec3.zero, 0.9);
}

/// 15 degrees above the floor, 8 m out: the view crosses the layer for metres.
fn grazing() g3.Camera {
    return lookCamera(Vec3.init(0, 2.1, 8), Vec3.init(0, 0.3, 0), 0.9);
}

fn at(shot: *const Shot, x: usize, y: usize) [3]u8 {
    return shot[(y * size + x) * 4 ..][0..3].*;
}

/// The summed green channel of the whole shot (the fog is white, so this is the opacity summed over the pixels, nonlinearly).
fn total(shot: *const Shot) u64 {
    var sum: u64 = 0;
    var i: usize = 0;
    while (i < shot.len) : (i += 4) sum += shot[i + 1];
    return sum;
}

/// The summed green lift of `on` over `off` in the window [x0, x1) x [y0, y1): how much fog is there.
fn lift(on: *const Shot, off: *const Shot, x0: usize, y0: usize, x1: usize, y1: usize) i64 {
    var sum: i64 = 0;
    for (y0..y1) |y| for (x0..x1) |x| {
        sum += @as(i64, at(on, x, y)[1]) - @as(i64, at(off, x, y)[1]);
    };
    return sum;
}

fn sameShot(a: *const Shot, b: *const Shot) bool {
    return std.mem.eql(u8, a, b);
}

fn blackMaterial() host.shapes.MaterialIn {
    return .{ .base_color = .{ 0, 0, 0, 1 }, .metallic = 0, .roughness = 1 };
}

fn floorMesh(rig: *Rig) !gpu.MeshId {
    const bytes = try host.shapes.plane(testing.allocator, 100, 1, blackMaterial(), &.{});
    defer testing.allocator.free(bytes);
    return rig.drawer.loadMesh(bytes, null);
}

fn shoot(rig: *Rig, scene: gpu.Scene3d) !Shot {
    const layers = [_]gpu.Layer{.{ .scene3d = scene }};
    try rig.render(.{ .layers = &layers });
    return rig.pixels;
}

/// The fog settings and effect lists of the scenes the tests build: a scene value holds a slice of `fx_slots` (the effect points to its `fog_slots`
/// entry), so copies of a scene share its fog until `ownFog` gives the copy its own. The ring is far larger than any test's live scenes.
var fog_slots: [64]Fog = undefined;
var fx_slots: [64]gpu.SceneEffect3d = undefined;
var slot_next: usize = 0;

/// `scene` with `fog` as its ground fog effect (none for null), drawn by the active effect object (`rig.active`).
fn withFog(scene: gpu.Scene3d, fog: ?Fog) gpu.Scene3d {
    var out = scene;
    out.effects = &.{};
    if (fog) |f| {
        const i = slot_next;
        slot_next = (slot_next + 1) % fog_slots.len;
        fog_slots[i] = f;
        fx_slots[i] = base.active.effect(&fog_slots[i]);
        out.effects = fx_slots[i..][0..1];
    }
    return out;
}

/// The settings of the scene's ground fog.
fn fogOf(scene: *const gpu.Scene3d) *Fog {
    return @ptrCast(@alignCast(@constCast(scene.effects[0].settings)));
}

/// A copy of `scene` whose fog is a copy of its fog, so the two change apart.
fn ownFog(scene: gpu.Scene3d) gpu.Scene3d {
    return withFog(scene, fogOf(&scene).*);
}

fn floorScene(cam: g3.Camera, list: []const gpu.Instance3d, fog: ?Fog) gpu.Scene3d {
    return withFog(.{ .camera = cam, .clear = .{ .color_depth = grey }, .lighting = dark, .instances = list }, fog);
}

fn fogV2Camera(x: f32, z: f32) g3.Camera {
    var cam = g3.Camera.ortho(5, 1, 0.1, 100, .metal);
    cam.lookAt(Vec3.init(x, 5.736, 8.192 + z), Vec3.init(x, 0, z), Vec3.unit_y);
    return cam;
}

fn prepareDetail(rig: *Rig) !void {
    try rig.fx.prepare(&rig.drawer, .{ .shadows = false, .detail = true, .viewport = .{ size, size } });
}

test "v2 billows change the fog at fixed coverage" {
    const rig = try Rig.init(testing.allocator);
    defer rig.deinit(testing.allocator);
    try prepareDetail(rig);
    const floor = try floorMesh(rig);
    const list = [_]gpu.Instance3d{.{ .mesh = floor }};
    var f = solidFog();
    f.density = 0.7;
    const scene = floorScene(fogV2Camera(0, 0), &list, f);
    const plain = try shoot(rig, scene);
    fogOf(&scene).billow_strength = 0.8;
    const billows = try shoot(rig, scene);
    var changed: usize = 0;
    for (0..size * size) |i| changed += @intFromBool(@abs(@as(i16, plain[i * 4]) - billows[i * 4]) > 3);
    try testing.expect(changed > size * size / 10);
}

test "v2 billow frames are byte-identical when repeated at the same time" {
    const rig = try Rig.init(testing.allocator);
    defer rig.deinit(testing.allocator);
    try prepareDetail(rig);
    const floor = try floorMesh(rig);
    const list = [_]gpu.Instance3d{.{ .mesh = floor }};
    var f = solidFog();
    f.density = 0.7;
    f.wind = .{ 0, 0 };
    f.coverage_drift = .{ 0, 0 };
    f.billow_strength = 0.8;
    const scene = floorScene(fogV2Camera(0, 0), &list, f);
    const first = try shoot(rig, scene);
    fogOf(&scene).time += 4;
    try testing.expect(!sameShot(&first, &try shoot(rig, scene)));
    fogOf(&scene).time = f.time;
    try testing.expect(sameShot(&first, &try shoot(rig, scene)));
}

test "v2 contact fade reduces the fog discontinuity at raised scene depth" {
    const rig = try Rig.init(testing.allocator);
    defer rig.deinit(testing.allocator);
    const floor = try floorMesh(rig);
    const bytes = try host.shapes.cube(testing.allocator, 1, blackMaterial(), &.{});
    defer testing.allocator.free(bytes);
    const step = try rig.drawer.loadMesh(bytes, null);
    const list = [_]gpu.Instance3d{
        .{ .mesh = floor },
        .{ .mesh = step, .world = Mat4.translation(Vec3.init(1, 0.13, 0)).mul(Mat4.scaling(Vec3.init(2, 0.5, 8))) },
    };
    var f = solidFog();
    f.density = 5;
    const scene = floorScene(fogV2Camera(0, 0), &list, f);
    const hard = try shoot(rig, scene);
    fogOf(&scene).contact_fade = 2;
    const soft = try shoot(rig, scene);
    try testing.expect(lift(&hard, &soft, 66, 45, 88, 80) > 2000);
    try testing.expect(lift(&hard, &soft, 66, 45, 88, 80) > 2 * lift(&hard, &soft, 40, 45, 62, 80));
}

test "v2 dither is visible and stays fixed at a static world-pixel origin" {
    const rig = try Rig.init(testing.allocator);
    defer rig.deinit(testing.allocator);
    try prepareDetail(rig);
    const floor = try floorMesh(rig);
    const list = [_]gpu.Instance3d{.{ .mesh = floor }};
    var f = solidFog();
    f.density = 0.3;
    f.wind = .{ 0, 0 };
    f.coverage_drift = .{ 0, 0 };
    var scene = floorScene(fogV2Camera(0, 0), &list, f);
    const plain = try shoot(rig, scene);
    fogOf(&scene).alpha_dither = 1;
    fogOf(&scene).world_pixel_origin = .{ 27, -31 };
    const dithered = try shoot(rig, scene);
    try testing.expect(!sameShot(&plain, &dithered));
    fogOf(&scene).time += 1;
    try testing.expect(sameShot(&dithered, &try shoot(rig, scene)));
    fogOf(&scene).world_pixel_origin = .{ 28, -31 };
    try testing.expect(!sameShot(&dithered, &try shoot(rig, scene)));
    scene.camera = fogV2Camera(5.0 / @as(f32, @floatFromInt(size)), 0);
    const moved = try shoot(rig, scene);
    try expectDitherPan(&dithered, &moved, 1, 0);

    // An already-warmed atlas does not change a fog with its knobs off.
    fogOf(&scene).* = f;
    scene.camera = fogV2Camera(0, 0);
    try testing.expect(sameShot(&plain, &try shoot(rig, scene)));
}

test "v2 contact fade preserves floor wisps over a lowered base and softens prop feet" {
    const rig = try Rig.init(testing.allocator);
    defer rig.deinit(testing.allocator);
    try prepareDetail(rig);
    const floor = try floorMesh(rig);
    const bytes = try host.shapes.cube(testing.allocator, 1, blackMaterial(), &.{});
    defer testing.allocator.free(bytes);
    const prop = try rig.drawer.loadMesh(bytes, null);
    var list = [_]gpu.Instance3d{
        .{ .mesh = floor },
        .{ .mesh = prop, .world = Mat4.translation(Vec3.init(1, 0.03, 0)).mul(Mat4.scaling(Vec3.init(2, 0.06, 8))) },
    };
    var f = solidFog();
    f.base_y = -0.06;
    f.contact_floor_y = 0;
    f.coverage_cutoff = 1;
    f.density = 2;
    var scene = floorScene(fogV2Camera(0, 0), list[0..1], f);
    const bare = try shoot(rig, scene);
    fogOf(&scene).wisps = 1;
    const visible = try shoot(rig, scene);
    try testing.expect(total(&visible) > total(&bare) + 10_000);
    fogOf(&scene).contact_fade = 0.65;
    try testing.expect(sameShot(&visible, &try shoot(rig, scene)));

    scene.instances = &list;
    const softened = try shoot(rig, scene);
    fogOf(&scene).contact_fade = 0;
    const hard = try shoot(rig, scene);
    try testing.expect(lift(&hard, &softened, 66, 45, 112, 80) > 100);
    try testing.expectEqual(@as(i64, 0), lift(&hard, &softened, 20, 45, 62, 80));

    // Both props sit inside the blend band. The taller one relies on the perspective
    // expansion, since it would get the full fade in the orthographic view.
    const cameras = [_]g3.Camera{ scene.camera, lookCamera(Vec3.init(0, 95, 0.6), Vec3.zero, 0.06) };
    for (cameras, [_]f32{ 0.012, 0.06 }) |camera, height| {
        scene.camera = camera;
        list[1].world = Mat4.translation(Vec3.init(1, height * 0.5, 0)).mul(Mat4.scaling(Vec3.init(2, height, 8)));
        fogOf(&scene).contact_fade = 0;
        const unfaded = try shoot(rig, scene);
        fogOf(&scene).contact_fade = 0.65;
        fogOf(&scene).contact_floor_y = 0;
        const blended = try shoot(rig, scene);
        fogOf(&scene).contact_floor_y = -1;
        const full_fade = try shoot(rig, scene);
        try testing.expect(lift(&unfaded, &blended, 66, 45, 106, 80) > 100);
        try testing.expect(lift(&blended, &full_fade, 66, 45, 106, 80) > 100);
    }
}

test "v2 self-shading darkens creases at fixed height and density" {
    const rig = try Rig.init(testing.allocator);
    defer rig.deinit(testing.allocator);
    try prepareDetail(rig);
    const list = [_]gpu.Instance3d{.{ .mesh = try floorMesh(rig) }};
    var f = solidFog();
    f.density = 0.65;
    f.hill_scale = 0.001;
    var scene = floorScene(fogV2Camera(0, 0), &list, f);
    const plain = try shoot(rig, scene);
    fogOf(&scene).self_shading = 1;
    const shaded = try shoot(rig, scene);
    try testing.expect(total(&plain) > total(&shaded) + 20_000);

    // The billow normals should respond to a change in sun direction even on a nearly flat macro layer.
    fogOf(&scene).lighting = 1;
    scene.lighting.sun = .{ .direction = .{ 1, -0.3, 0 }, .intensity = 1 };
    const shaded_left = try shoot(rig, scene);
    fogOf(&scene).self_shading = 0;
    const flat_left = try shoot(rig, scene);
    scene.lighting.sun.?.direction[0] = -1;
    const flat_right = try shoot(rig, scene);
    fogOf(&scene).self_shading = 1;
    const shaded_right = try shoot(rig, scene);
    var flat_delta: u64 = 0;
    var shaded_delta: u64 = 0;
    for (0..size * size) |i| {
        flat_delta += @abs(@as(i16, flat_left[i * 4]) - flat_right[i * 4]);
        shaded_delta += @abs(@as(i16, shaded_left[i * 4]) - shaded_right[i * 4]);
    }
    try testing.expect(shaded_delta > flat_delta + 20_000);
}

test "v2 edge erosion takes opacity out of a thin bank" {
    const rig = try Rig.init(testing.allocator);
    defer rig.deinit(testing.allocator);
    try prepareDetail(rig);
    const list = [_]gpu.Instance3d{.{ .mesh = try floorMesh(rig) }};
    var f = solidFog();
    f.density = 0.65;
    f.coverage_softness = 1;
    const scene = floorScene(fogV2Camera(0, 0), &list, f);
    const plain = try shoot(rig, scene);
    fogOf(&scene).edge_erosion = 1;
    const eroded = try shoot(rig, scene);
    try testing.expect(total(&plain) > total(&eroded) + 20_000);
}

test "v2 wisps add visible fog in the gaps between banks" {
    const rig = try Rig.init(testing.allocator);
    defer rig.deinit(testing.allocator);
    try prepareDetail(rig);
    const list = [_]gpu.Instance3d{.{ .mesh = try floorMesh(rig) }};
    var f = solidFog();
    f.coverage_cutoff = 1;
    f.density = 0.8;
    const scene = floorScene(fogV2Camera(0, 0), &list, f);
    const plain = try shoot(rig, scene);
    fogOf(&scene).wisps = 1;
    const wisps = try shoot(rig, scene);
    try testing.expect(total(&wisps) > total(&plain) + 10_000);
}

test "v2 wisps keep their opacity and color across zero bank coverage" {
    const rig = try Rig.init(testing.allocator);
    defer rig.deinit(testing.allocator);
    try prepareDetail(rig);
    const list = [_]gpu.Instance3d{.{ .mesh = try floorMesh(rig) }};
    var f = solidFog();
    f.fog_height = 0.25;
    f.density = 6;
    f.coverage_scale = 0.07;
    f.coverage_cutoff = 0.45;
    f.coverage_softness = 0.26;
    const scene = floorScene(fogV2Camera(0, 0), &list, f);
    const banks = try shoot(rig, scene);
    fogOf(&scene).wisps = 1;
    fogOf(&scene).billow_strength = 1;
    // A slight cutoff change moves the contour through visible streamers. White fog on black
    // measures opacity with shading off, then also picks up any discontinuity in crease color.
    var largest: [2]u16 = @splat(0);
    for ([_]f32{ 0, 1 }, &largest) |shading, *delta| {
        fogOf(&scene).self_shading = shading;
        fogOf(&scene).coverage_cutoff = f.coverage_cutoff;
        const before = try shoot(rig, scene);
        fogOf(&scene).coverage_cutoff += 0.001;
        const after = try shoot(rig, scene);
        var visible: usize = 0;
        for (0..size * size) |i| {
            if (banks[i * 4] != 0 or before[i * 4] < 16) continue;
            delta.* = @max(delta.*, @abs(@as(i16, before[i * 4]) - after[i * 4]));
            visible += 1;
        }
        try testing.expect(visible > size * size / 16);
    }
    std.debug.print("contour largest opacity/color deltas={any}\n", .{largest});
    try testing.expect(largest[0] <= 14 and largest[1] <= 14);
}

test "v2 billows and ribbons differ across their atlas near-periods" {
    const rig = try Rig.init(testing.allocator);
    defer rig.deinit(testing.allocator);
    try prepareDetail(rig);
    const list = [_]gpu.Instance3d{.{ .mesh = try floorMesh(rig) }};
    var f = solidFog();
    f.radius = 64;
    f.edge_softness = 1;
    f.density = 0.65;
    // Compare the crease color relative to unshaded fog, or the opacity of isolated wisps.
    // The ribbon offset is (18, -12) in the wind frame, about 21.6 m in world space.
    for ([_]f32{ 0.0386, 0.0193, 0.027, 0.07 }) |hill_scale| {
        f.hill_scale = hill_scale;
        var correlations: [3]f64 = undefined;
        inline for (.{ "self_shading", "self_shading", "wisps" }, [_][2]f32{ .{ 32, 0 }, .{ 8, 16 }, .{ 12, 18 } }, 0..) |knob, offset, pass| {
            f.coverage_cutoff = if (comptime std.mem.eql(u8, knob, "wisps")) 1 else 0;
            f.wind = .{ 0, 1 };
            var scene = floorScene(fogV2Camera(0, 0), &list, f);
            const near_plain = try shoot(rig, scene);
            @field(fogOf(&scene), knob) = 1;
            const near_detail = try shoot(rig, scene);
            scene.camera = fogV2Camera(offset[0], offset[1]);
            @field(fogOf(&scene), knob) = 0;
            const far_plain = try shoot(rig, scene);
            @field(fogOf(&scene), knob) = 1;
            const far_detail = try shoot(rig, scene);
            var sum_near: f64 = 0;
            var sum_far: f64 = 0;
            var sum_near_sq: f64 = 0;
            var sum_far_sq: f64 = 0;
            var sum_product: f64 = 0;
            for (0..size * size) |i| {
                const near = @as(f64, @floatFromInt(near_detail[i * 4])) / @as(f64, @floatFromInt(@max(near_plain[i * 4], 1)));
                const far = @as(f64, @floatFromInt(far_detail[i * 4])) / @as(f64, @floatFromInt(@max(far_plain[i * 4], 1)));
                sum_near += near;
                sum_far += far;
                sum_near_sq += near * near;
                sum_far_sq += far * far;
                sum_product += near * far;
            }
            const count = size * size;
            const covariance = sum_product - sum_near * sum_far / count;
            const near_variance = sum_near_sq - sum_near * sum_near / count;
            const far_variance = sum_far_sq - sum_far * sum_far / count;
            correlations[pass] = covariance / @sqrt(near_variance * far_variance);

            // A snapped grid translation across the same patch preserves the world-space field.
            fogOf(&scene).center = .{ offset[0], offset[1] + 2 };
            const recentered = try shoot(rig, scene);
            var stable: usize = 0;
            for (0..size * size) |i| {
                stable += @intFromBool(@abs(@as(i16, recentered[i * 4]) - far_detail[i * 4]) <= 1);
            }
            try testing.expect(stable > size * size * 99 / 100);
        }
        std.debug.print("hill_scale={d} near-period correlations={any}\n", .{ f.hill_scale, correlations });
        for (correlations, [3]f64{ 0.72, 0.72, 0.85 }) |correlation, limit| {
            try testing.expect(correlation < limit);
        }
    }
}

fn expectDitherPan(before: *const Shot, after: *const Shot, dx: usize, dy: usize) !void {
    var agreement: usize = 0;
    for (0..size - dy) |y| for (0..size - dx) |x| {
        agreement += @intFromBool(at(after, x, y)[0] == at(before, x + dx, y + dy)[0]);
    };
    try testing.expect(agreement > (size - dx) * (size - dy) * 98 / 100);
}

test "v2 orthographic pan anchors dither when world_pixel_origin is null" {
    const rig = try Rig.init(testing.allocator);
    defer rig.deinit(testing.allocator);
    try prepareDetail(rig);
    const list = [_]gpu.Instance3d{.{ .mesh = try floorMesh(rig) }};
    var f = solidFog();
    f.density = 0.3;
    var scene = floorScene(fogV2Camera(0, 0), &list, f);
    const plain = try shoot(rig, scene);
    fogOf(&scene).alpha_dither = 1;
    const before = try shoot(rig, scene);
    try testing.expect(!sameShot(&plain, &before));
    const pixel = 5.0 / @as(f32, @floatFromInt(size));
    scene.camera = fogV2Camera(pixel, pixel / 0.5736);
    try expectDitherPan(&before, &try shoot(rig, scene), 1, 1);
}

test "v2 explicit world-pixel origin anchors dither under a vertical pan" {
    const rig = try Rig.init(testing.allocator);
    defer rig.deinit(testing.allocator);
    try prepareDetail(rig);
    const list = [_]gpu.Instance3d{.{ .mesh = try floorMesh(rig) }};
    var f = solidFog();
    f.density = 0.3;
    f.alpha_dither = 1;
    f.world_pixel_origin = .{ 27, -31 };
    var scene = floorScene(fogV2Camera(0, 0), &list, f);
    const before = try shoot(rig, scene);
    // One vertical pixel on the 35-degree view, projected from a translation in world z.
    scene.camera = fogV2Camera(0, 5.0 / @as(f32, @floatFromInt(size)) / 0.5736);
    fogOf(&scene).world_pixel_origin.?[1] += 1;
    try expectDitherPan(&before, &try shoot(rig, scene), 0, 1);
}

test "v2 dither cannot round discarded alpha into visible speckles" {
    const rig = try Rig.init(testing.allocator);
    defer rig.deinit(testing.allocator);
    try prepareDetail(rig);
    const list = [_]gpu.Instance3d{.{ .mesh = try floorMesh(rig) }};
    var f = solidFog();
    f.density = 0.001;
    const scene = floorScene(fogV2Camera(0, 0), &list, f);
    const plain = try shoot(rig, scene);
    fogOf(&scene).alpha_dither = 1;
    try testing.expect(sameShot(&plain, &try shoot(rig, scene)));
}

test "v2 unprepared detail turns on only after explicit prewarm" {
    var allocations = testing.FailingAllocator.init(testing.allocator, .{});
    const rig = try Rig.init(testing.allocator);
    defer rig.deinit(testing.allocator);
    rig.fx.a = allocations.allocator();
    try rig.fx.prepare(&rig.drawer, .{ .shadows = false, .viewport = .{ size, size } });
    const list = [_]gpu.Instance3d{.{ .mesh = try floorMesh(rig) }};
    var f = solidFog();
    f.density = 0.65;
    const scene = floorScene(fogV2Camera(0, 0), &list, f);
    const plain = try shoot(rig, scene);
    const textures = gpu.gpu_counters.textures_created;
    const alloc_count = allocations.allocations;
    fogOf(&scene).billow_strength = 1;
    fogOf(&scene).alpha_dither = 1;
    try testing.expect(sameShot(&plain, &try shoot(rig, scene)));
    try testing.expectEqual(textures, gpu.gpu_counters.textures_created);
    try testing.expectEqual(alloc_count, allocations.allocations);
    try testing.expectEqual(@as(u32, 1), rig.fx.stats(&rig.drawer).detail_unprepared);
    try prepareDetail(rig);
    try testing.expect(!sameShot(&plain, &try shoot(rig, scene)));
    try testing.expectEqual(@as(u32, 0), rig.fx.stats(&rig.drawer).detail_unprepared);
}

test "v2 atlas creation and upload failures leave plain fog and count failed prepares" {
    const rig = try Rig.init(testing.allocator);
    defer rig.deinit(testing.allocator);
    try rig.fx.prepare(&rig.drawer, .{ .shadows = false, .viewport = .{ size, size } });
    const list = [_]gpu.Instance3d{.{ .mesh = try floorMesh(rig) }};
    var f = solidFog();
    f.density = 0.65;
    const scene = floorScene(fogV2Camera(0, 0), &list, f);
    const plain = try shoot(rig, scene);
    fogOf(&scene).billow_strength = 1;
    for ([_]*u32{ &gpu.Health.inject_create_failures, &gpu.Health.inject_transfer_failures }, 1..) |inject, failure| {
        {
            gpu.Health.quiet = true;
            defer gpu.Health.quiet = false;
            inject.* = 1;
            defer inject.* = 0;
            try prepareDetail(rig);
            try testing.expectEqual(@as(u32, 0), inject.*);
        }
        try testing.expectEqual(@as(u32, @intCast(failure)), rig.fx.stats(&rig.drawer).detail_prepare_failures);
        try testing.expect(sameShot(&plain, &try shoot(rig, scene)));
        try testing.expectEqual(@as(u32, 1), rig.fx.stats(&rig.drawer).detail_unprepared);
        try testing.expectEqual(@as(u32, @intCast(failure)), rig.fx.stats(&rig.drawer).detail_prepare_failures);
    }
    try prepareDetail(rig);
    try testing.expect(!sameShot(&plain, &try shoot(rig, scene)));
    try testing.expectEqual(@as(u32, 2), rig.fx.stats(&rig.drawer).detail_prepare_failures);
}

test "v2 detail atlas bakes to the same hash twice" {
    const pixels = try testing.allocator.alloc([4]u8, atlas.width * atlas.height);
    defer testing.allocator.free(pixels);
    var first: [32]u8 = undefined;
    var second: [32]u8 = undefined;
    try atlas.bake(testing.allocator, pixels);
    std.crypto.hash.sha2.Sha256.hash(std.mem.sliceAsBytes(pixels), &first, .{});
    @memset(pixels, .{ 42, 42, 42, 42 });
    try atlas.bake(testing.allocator, pixels);
    std.crypto.hash.sha2.Sha256.hash(std.mem.sliceAsBytes(pixels), &second, .{});
    try testing.expectEqual(first, second);
}

test "v2 detail atlas thresholds contain each byte four times" {
    const pixels = try testing.allocator.alloc([4]u8, atlas.width * atlas.height);
    defer testing.allocator.free(pixels);
    try atlas.bake(testing.allocator, pixels);
    var histogram: [256]u16 = @splat(0);
    for (0..atlas.dither_size) |y| for (0..atlas.dither_size) |x| {
        histogram[pixels[y * atlas.width + x][3]] += 1;
    };
    for (histogram) |count| try testing.expectEqual(@as(u16, 4), count);
}

test "v2 settings sanitize non-finite values and clamp gains" {
    const invalid: Fog = .{
        .billow_strength = std.math.nan(f32),
        .self_shading = -std.math.inf(f32),
        .edge_erosion = 2,
        .wisps = -1,
        .light_bowls = std.math.inf(f32),
        .contact_fade = 100,
        .contact_floor_y = std.math.inf(f32),
        .base_y = -0.06,
        .alpha_dither = -0.5,
    };
    const safe = invalid.sanitized();
    try testing.expectEqual(@as(f32, 0), safe.billow_strength);
    try testing.expectEqual(@as(f32, 0), safe.self_shading);
    try testing.expectEqual(@as(f32, 1), safe.edge_erosion);
    try testing.expectEqual(@as(f32, 0), safe.wisps);
    try testing.expectEqual(@as(f32, 0), safe.light_bowls);
    try testing.expectEqual(@as(f32, 10), safe.contact_fade);
    try testing.expectEqual(safe.base_y, safe.contact_floor_y.?);
    try testing.expectEqual(@as(?f32, null), (Fog{}).sanitized().contact_floor_y);
    try testing.expectEqual(@as(f32, 0), safe.alpha_dither);
}

// -- The CPU half --------------------------------------------------------------------------------------------------------------

test "ground fog inputs are sanitised: nothing non-finite or out of range reaches the shader" {
    const nan = std.math.nan(f32);
    const inf = std.math.inf(f32);
    const d: Fog = .{};
    var hostile: Fog = .{};
    hostile.radius = nan;
    hostile.edge_softness = inf;
    hostile.resolution = 0;
    hostile.base_y = nan;
    hostile.fog_height = -3;
    hostile.density = inf;
    hostile.color = .{ nan, inf, -1 };
    hostile.lighting = 9;
    hostile.ground_softness = 0;
    hostile.hill_scale = nan;
    hostile.wind = .{ inf, nan };
    hostile.morph_speed = 5;
    hostile.coverage_scale = -1;
    hostile.coverage_drift = .{ nan, nan };
    hostile.coverage_cutoff = 4;
    hostile.coverage_softness = 0;
    hostile.camera_fade = inf;
    hostile.center = .{ nan, 1e30 };
    hostile.time = nan;
    hostile.carver_count = 255;
    hostile.carvers[0] = .{ .x = nan, .z = inf, .radius = 0, .strength = 9 };
    const f = hostile.sanitized();
    try testing.expectEqual(d.radius, f.radius);
    try testing.expectEqual(d.edge_softness, f.edge_softness);
    try testing.expect(f.resolution >= 32 and f.resolution <= 512);
    try testing.expectEqual(@as(f32, 0), f.fog_height);
    try testing.expectEqual(d.density, f.density); // not finite: the default
    try testing.expectEqual(@as(f32, 100), (Fog{ .density = 1e9 }).sanitized().density);
    try testing.expectEqual(@as(f32, 1), f.lighting);
    try testing.expect(f.ground_softness >= 0.01 and f.hill_scale == (Fog{}).hill_scale);
    try testing.expectEqual(@as(f32, 1), f.morph_speed);
    try testing.expectEqual(@as(f32, 1), f.coverage_cutoff);
    try testing.expectEqual(@as(f32, 0.01), f.coverage_softness);
    try testing.expectEqual(d.camera_fade, f.camera_fade); // inf is not finite: the default
    // A zero edge softness or camera fade would make the shader's smoothstep edges equal (NaN): both keep a floor.
    try testing.expect((Fog{ .edge_softness = 0 }).sanitized().edge_softness >= 1e-3 and (Fog{ .camera_fade = 0 }).sanitized().camera_fade >= 1e-3);
    try testing.expectEqual(@as(f32, 0), f.time);
    try testing.expectEqual(@as(u8, env.ground_fog_max_carvers), f.carver_count);
    try testing.expect(std.math.isFinite(f.center[0]) and std.math.isFinite(f.center[1]) and @abs(f.center[1]) <= 1e6);
    try testing.expect(std.math.isFinite(f.carvers[0].x) and f.carvers[0].radius > 0 and f.carvers[0].strength == 1);
    for (f.color) |c| try testing.expect(std.math.isFinite(c) and c >= 0 and c <= 64);
    try testing.expect(!f.active());
    try testing.expect((Fog{}).active());
    try testing.expect(!(Fog{ .density = 0 }).active() and !(Fog{ .fog_height = 0 }).active());
}

test "the G3-4e settings are sanitised, off by default, and the uniform sizes are pinned" {
    const nan = std.math.nan(f32);
    const inf = std.math.inf(f32);
    const d: Fog = .{};
    try testing.expect(d.light_diffuse == 0 and d.light_glow == 0 and d.flow == 0);
    try testing.expectEqual(@as(f32, 0.6), d.glow_height);
    try testing.expectEqual(@as(f32, 0.5), d.glow_core);
    try testing.expectEqual(@as(f32, 0), d.glow_max);
    for ([_]f32{ nan, inf, -inf, -1, 65, 0.82 }, [_]f32{ 0, 0, 0, 0, 64, 0.82 }) |input, expected| {
        try testing.expectEqual(expected, (Fog{ .glow_max = input }).sanitized().glow_max);
    }
    try testing.expectEqual(@as(f32, 1.6), d.flow_period);
    try testing.expectEqual(@as(f32, 1.2), d.flow_max);
    var h: Fog = .{};
    h.light_diffuse = nan;
    h.light_glow = inf;
    h.glow_height = -2;
    h.glow_core = 0;
    h.flow = nan;
    h.flow_period = 0;
    h.flow_max = -inf;
    const f = h.sanitized();
    try testing.expectEqual(@as(f32, 0), f.light_diffuse); // not finite: the default
    try testing.expectEqual(d.light_glow, f.light_glow);
    try testing.expectEqual(@as(f32, 0), f.glow_height);
    try testing.expect(f.glow_core >= 0.01);
    try testing.expectEqual(@as(f32, 0), f.flow);
    try testing.expect(f.flow_period >= 0.2);
    try testing.expectEqual(d.flow_max, f.flow_max);
    var big: Fog = .{ .light_diffuse = 1e9, .light_glow = 1e9, .glow_height = 9, .glow_core = 1e9, .flow = 1e9, .flow_period = 1e9, .flow_max = 1e9 };
    big = big.sanitized();
    try testing.expect(big.light_diffuse == 64 and big.light_glow == 64 and big.glow_height == 1 and big.glow_core == 100);
    try testing.expect(big.flow == 16 and big.flow_period == 30 and big.flow_max == 20);
    // The plain pipelines keep their uniform; the FX block is appended after it (16 lights of 3 vec4s and 3 vec4s of settings).
    try testing.expectEqual(env.uniform_bytes + 3 * 16 + env.fog_max_lights * 48, env.fx_uniform_bytes);
    try testing.expect(env.fog_max_lights >= 8 and env.fx_uniform_bytes <= 4096);
}

test "the FX pipelines are used only when flow has a field to read or a light was picked" {
    var f: Fog = .{};
    try testing.expect(!env.fxActive(f, true, 5)); // all gains 0: the plain pipelines, whatever is there
    f.flow = 1;
    try testing.expect(!env.fxActive(f, false, 0)); // flow without a field does nothing
    try testing.expect(env.fxActive(f, true, 0));
    f.flow = 0;
    f.light_glow = 1;
    try testing.expect(!env.fxActive(f, true, 0)); // lights wanted but none picked
    try testing.expect(env.fxActive(f, false, 1));
    f.light_glow = 0;
    f.light_diffuse = 1;
    try testing.expect(env.fxActive(f, false, 1));
}

fn lamp(x: f32, y: f32, z: f32, range: f32, intensity: f32) gpu.Light3d {
    return .{ .position = .{ x, y, z }, .range = range, .intensity = intensity };
}

test "light selection: invalid and out-of-reach lights are dropped, the strongest N stay, the order is deterministic" {
    const nan = std.math.nan(f32);
    const inf = std.math.inf(f32);
    // The fog disc: centre (10, 0), radius 8, ground 0, 1.2 m tall.
    const centre: [2]f32 = .{ 10, 0 };
    var spot_nan = lamp(10, 1, 0, 5, 1);
    spot_nan.kind = .spot;
    spot_nan.direction = .{ nan, 0, 0 };
    var bad_colour = lamp(10, 1, 0, 5, 1);
    bad_colour.color = .{ 1, inf, 1 };
    var overflow = lamp(10, 1, 0, 5, 3e38);
    overflow.color = .{ 4, 4, 4 };
    const list = [_]gpu.Light3d{
        lamp(nan, 1, 0, 5, 1), // non-finite position
        lamp(10, 1, 0, nan, 1), // non-finite range
        lamp(10, 1, 0, 0, 1), // range 0
        lamp(10, 1, 0, -2, 1), // negative range
        lamp(10, 1, 0, 5, -1), // negative intensity
        lamp(10, 1, 0, 5, inf),
        spot_nan,
        bad_colour,
        overflow,
        lamp(10, 1, 0, 5, 0), // dark
        lamp(40, 1, 0, 5, 1), // 22 m past the rim, range 5
        lamp(10, 30, 0, 5, 1), // far above the layer
        lamp(10, -9, 0, 5, 1), // far below it
        lamp(20, 1, 0, 5, 1), // 2 m from the rim: its sphere reaches in
    };
    const pick = env.selectLights(&list, centre, 8, 0, 1.2);
    try testing.expectEqual(@as(u32, list.len), pick.considered);
    try testing.expectEqual(@as(u32, 1), pick.count);
    try testing.expectEqual(@as(f32, 20), pick.lights[0].pos[0]);
    try testing.expectEqual(@as(f32, 1.0 / 5.0), pick.lights[0].pos[3]);
    try testing.expectEqual(@as(f32, 0), pick.lights[0].axis[3]); // a point light

    // More than N: the strongest N by intensity / (1 + d^2 / range^2), in that order, and the same on every call.
    var many: [env.fog_max_lights + 6]gpu.Light3d = undefined;
    for (&many, 0..) |*l, i| l.* = lamp(10, 0.5, 0, 6, 1 + @as(f32, @floatFromInt(i)) * 0.25);
    const top = env.selectLights(&many, centre, 8, 0, 1.2);
    try testing.expectEqual(@as(u32, env.fog_max_lights), top.count);
    try testing.expectEqual(@as(u32, many.len), top.considered);
    for (top.lights[0..top.count], 0..) |l, i| {
        // Colour is intensity times colour, strongest first: the six weakest (indices 0 to 5) are dropped.
        try testing.expectEqual(1 + @as(f32, @floatFromInt(many.len - 1 - i)) * 0.25, l.col[0]);
    }
    const again = env.selectLights(&many, centre, 8, 0, 1.2);
    try testing.expectEqualSlices(u8, std.mem.asBytes(&top), std.mem.asBytes(&again));

    // Equal scores (the same strength and place, a marker in the green channel): the earlier lights keep their slots in order and the last is dropped.
    var ties: [env.fog_max_lights + 1]gpu.Light3d = undefined;
    for (&ties, 0..) |*l, i| {
        l.* = lamp(10, 0.5, 0, 6, 2);
        l.color = .{ 1, 0.01 * @as(f32, @floatFromInt(i + 1)), 0 };
    }
    const tie_pick = env.selectLights(&ties, centre, 8, 0, 1.2);
    try testing.expectEqual(@as(u32, env.fog_max_lights), tie_pick.count);
    for (tie_pick.lights[0..tie_pick.count], 0..) |l, i| try testing.expectApproxEqAbs(0.02 * @as(f32, @floatFromInt(i + 1)), l.col[1], 1e-5);

    // A nearer light beats a farther one of the same power, and a spot light packs the renderer's cone terms.
    var spot = lamp(10, 1, 0, 6, 2);
    spot.kind = .spot;
    spot.direction = .{ 0, -2, 0 };
    spot.inner_angle = 0.2;
    spot.outer_angle = 0.5;
    const pair = [_]gpu.Light3d{ lamp(16, 1, 0, 6, 2), spot };
    const ordered = env.selectLights(&pair, centre, 8, 0, 1.2);
    try testing.expectEqual(@as(u32, 2), ordered.count);
    try testing.expectEqual(@as(f32, 10), ordered.lights[0].pos[0]);
    const scale = 1 / (@cos(@as(f32, 0.2)) - @cos(@as(f32, 0.5)));
    try testing.expectApproxEqAbs(scale, ordered.lights[0].axis[3], 1e-3);
    try testing.expectApproxEqAbs(-@cos(@as(f32, 0.5)) * scale, ordered.lights[0].col[3], 1e-3);
    try testing.expectApproxEqAbs(@as(f32, -1), ordered.lights[0].axis[1], 1e-6); // normalised
    var up = lamp(10, 2.2, 0, 3, 1);
    up.kind = .spot;
    up.direction = .{ 0, 1, 0 };
    var out = lamp(19, 1, 0, 3, 1);
    out.kind = .spot;
    out.direction = .{ 1, 0, 0 };
    var across = lamp(19, 2.2, 0, 1.5, 1);
    across.kind = .spot;
    across.direction = .{ 0, 0, 1 };
    across.outer_angle = 0.8;
    const piled = lamp(10, 2.2, 0, 0.2, 1);
    try testing.expectEqual(@as(u32, 0), env.selectLights(&.{ up, out, across, piled }, centre, 8, 0, 1.2).count);
    try testing.expectEqual(@as(u32, 1), env.selectLights(&.{piled}, centre, 8, 0, 2.4).count);
    // No lights, no pick.
    try testing.expectEqual(@as(u32, 0), env.selectLights(&.{}, centre, 8, 0, 1.2).count);
}

test "the noise texture is seamless, spans the range, and is the same bytes for a seed" {
    const a = testing.allocator;
    const n = env.gfog_noise_size;
    const first = try a.alloc(u8, n * n);
    defer a.free(first);
    const second = try a.alloc(u8, n * n);
    defer a.free(second);
    const other = try a.alloc(u8, n * n);
    defer a.free(other);
    try env.groundFogNoise(a, first, 7);
    try env.groundFogNoise(a, second, 7);
    try env.groundFogNoise(a, other, 8);
    try testing.expectEqualSlices(u8, first, second);
    try testing.expect(!std.mem.eql(u8, first, other));
    var lo: u8 = 255;
    var hi: u8 = 0;
    var sum: u64 = 0;
    for (first) |v| {
        lo = @min(lo, v);
        hi = @max(hi, v);
        sum += v;
    }
    try testing.expect(lo <= 2 and hi >= 253);
    const mean = sum / first.len;
    try testing.expect(mean > 90 and mean < 165);
    // Seamless: across the wrap the step is no bigger than a step inside (the gradient is smooth, at most a few levels per texel).
    var worst_inside: u32 = 0;
    var worst_wrap: u32 = 0;
    for (0..n) |y| {
        for (0..n - 1) |x| worst_inside = @max(worst_inside, @abs(@as(i32, first[y * n + x]) - @as(i32, first[y * n + x + 1])));
        worst_wrap = @max(worst_wrap, @abs(@as(i32, first[y * n + n - 1]) - @as(i32, first[y * n])));
    }
    try testing.expect(worst_wrap <= worst_inside + 2);
}

test "the grid's indices are two counter-clockwise triangles a quad over (res + 1)^2 vertices" {
    const res = 5;
    const indices = try env.groundFogIndices(testing.allocator, res);
    defer testing.allocator.free(indices);
    try testing.expectEqual(@as(usize, res * res * 6), indices.len);
    const side = res + 1;
    var area: f32 = 0;
    var t: usize = 0;
    while (t < indices.len) : (t += 3) {
        var p: [3][2]f32 = undefined;
        for (0..3) |k| {
            try testing.expect(indices[t + k] < side * side);
            p[k] = .{ @floatFromInt(indices[t + k] % side), @floatFromInt(indices[t + k] / side) };
        }
        const cross = (p[1][0] - p[0][0]) * (p[2][1] - p[0][1]) - (p[1][1] - p[0][1]) * (p[2][0] - p[0][0]);
        try testing.expect(cross < 0); // x right, z toward the viewer: counter-clockwise from above
        area += @abs(cross) / 2;
    }
    try testing.expectEqual(@as(f32, res * res), area);
}

/// Two scenes of different resolutions in one frame and the pixels of each: their lift over the bare frame.
fn twoResolutions(rig: *Rig, left_res: u16, right_res: u16) !struct { fogged: Shot, off: Shot, tiles: u32 } {
    const list = [_]gpu.Instance3d{.{ .mesh = try floorMesh(rig) }};
    var left = floorScene(topDown(), &list, solidFog());
    left.viewport = .{ .x = 0, .y = 0, .width = 64, .height = 64 };
    fogOf(&left).resolution = left_res;
    var right = ownFog(left);
    right.viewport = .{ .x = 64, .y = 64, .width = 64, .height = 64 };
    right.clear = .depth; // a colour clear would wipe the first scene's viewport too
    fogOf(&right).resolution = right_res;
    const both = [_]gpu.Layer{ .{ .scene3d = left }, .{ .scene3d = right } };
    try rig.render(.{ .layers = &both });
    const fogged = rig.pixels;
    const tiles = rig.fx.stats(&rig.drawer).tiles_drawn;
    left.effects = &.{};
    right.effects = &.{};
    const bare = [_]gpu.Layer{ .{ .scene3d = left }, .{ .scene3d = right } };
    try rig.render(.{ .layers = &bare });
    return .{ .fogged = fogged, .off = rig.pixels, .tiles = tiles };
}

test "scenes of one frame draw each their own grid resolution, whatever the hint names" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    try rig.fx.prepare(&rig.drawer, .{ .shadows = false, .resolutions = &.{64} });
    const shots = try twoResolutions(rig, 160, 50); // 50 is no multiple of the tile: its last tiles hang over the grid and collapse
    try testing.expect(shots.tiles >= 2);
    try testing.expect(lift(&shots.fogged, &shots.off, 0, 0, 64, 64) > 0);
    try testing.expect(lift(&shots.fogged, &shots.off, 64, 64, 128, 128) > 0);
}

/// The tile cull's picture and the full grid's of one scene: the pixels must be the same, and the cull must have dropped tiles.
fn expectCullInvisible(rig: *Rig, scene: gpu.Scene3d, max_kept_percent: u32) !void {
    return expectCullWithin(rig, scene, max_kept_percent, 0);
}

/// `expectCullInvisible` that lets up to `slack` pixels differ by one level: the baked MOTION fog samples a texture whose origin follows the cull, so
/// a few pixels round differently.
fn expectCullWithin(rig: *Rig, scene: gpu.Scene3d, max_kept_percent: u32, slack: usize) !void {
    rig.fx.no_cull = false;
    const culled = try shoot(rig, scene);
    const kept = rig.fx.stats(&rig.drawer);
    rig.fx.no_cull = true;
    defer rig.fx.no_cull = false;
    const full = try shoot(rig, scene);
    const all = rig.fx.stats(&rig.drawer);
    try testing.expectEqual(kept.tiles_total, all.tiles_total);
    try testing.expectEqual(all.tiles_total, all.tiles_drawn);
    try testing.expect(kept.tiles_drawn > 0);
    try testing.expectEqual(kept.tiles_drawn * env.fog_tile_quads * env.fog_tile_quads, kept.quads_drawn);
    try testing.expect(kept.tiles_drawn * 100 <= all.tiles_drawn * max_kept_percent);
    try testing.expect(total(&culled) > 0);
    var off: usize = 0;
    for (culled, full) |a, b| {
        try testing.expect(@abs(@as(i32, a) - b) <= @intFromBool(slack > 0));
        off += @intFromBool(a != b);
    }
    try testing.expect(off <= slack);
}

test "the tile cull leaves the picture of the full grid, for an overhead, an orthographic and a grazing camera and for the disc's edge" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const list = [_]gpu.Instance3d{.{ .mesh = try floorMesh(rig) }};
    try expectCullInvisible(rig, floorScene(topDown(), &list, solidFog()), 50);
    try expectCullInvisible(rig, floorScene(fogV2Camera(0, 0), &list, solidFog()), 50);
    try expectCullInvisible(rig, floorScene(fogV2Camera(7.3, -5.1), &list, solidFog()), 50);
    try expectCullInvisible(rig, floorScene(grazing(), &list, solidFog()), 100);
    // A disc smaller than the view: its edge is inside the picture and the tiles beyond it are dropped.
    var small = solidFog();
    small.radius = 3;
    small.center = .{ 0.4, -0.3 };
    try expectCullInvisible(rig, floorScene(fogV2Camera(0, 0), &list, small), 90);
    // A carver changes the surface's height: the bound holds.
    var carved = solidFog();
    carved.carvers[0] = .{ .x = 1, .z = 0.5, .radius = 1.5, .strength = 0.9 };
    carved.carver_count = 1;
    try expectCullInvisible(rig, floorScene(topDown(), &list, carved), 50);
}

test "the tile cull leaves the picture with a piled field, for the plain, FX and MOTION vertex shaders" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    try rig.fx.prepare(&rig.drawer, .{ .shadows = false, .fx = true, .detail = true, .motion = true, .viewport = .{ size, size } });
    const list = [_]gpu.Instance3d{.{ .mesh = try floorMesh(rig) }};
    var field = try sim_field.Field.init(a, &rig.drawer, .{ .size = 12, .resolution = 96, .params = .denseBank() });
    defer {
        rig.drawer.wait() catch {};
        field.deinit();
    }
    // A burst raises a lip of fog (R below 0) round its hole; the surface there reaches past the fog's own height.
    for (0..24) |i| {
        field.begin(.{ 0, 0 }, 1.0 / 60.0);
        if (i == 0) field.burst(.{ .radius = 0.6, .reach = 0.9, .life = 0.3, .width = 0.35, .spin = 0.95, .pile = 0.9, .center = .{ 0, 0 } });
        _ = try rig.drawer.render(rig.target, .{ .layers = &.{field.layer()} });
    }
    const on_field: env.GroundFogField = .{ .texture = field.texture(), .rect = field.rect() };
    var plain = solidFog();
    plain.field = on_field;
    var flowing = plain;
    flowing.flow = 1;
    var motion: Fog = .denseBank();
    motion.time = 0.6;
    motion.field = on_field;
    for ([_]Fog{ plain, flowing, motion }, [_]usize{ 0, 0, 32 }) |fog, slack| {
        try expectCullWithin(rig, floorScene(topDown(), &list, fog), 50, slack);
        try expectCullWithin(rig, floorScene(grazing(), &list, fog), 100, slack);
        try expectCullWithin(rig, floorScene(fogV2Camera(2.5, -1.5), &list, fog), 50, slack);
    }
}

test "a MOTION fog with no tile in view bakes nothing, one in view bakes its texels" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    try rig.fx.prepare(&rig.drawer, .{ .shadows = false, .fx = true, .detail = true, .motion = true, .viewport = .{ size, size } });
    const list = [_]gpu.Instance3d{.{ .mesh = try floorMesh(rig) }};
    var away: Fog = .denseBank();
    away.center = .{ 500, 500 };
    away.radius = 3;
    _ = try shoot(rig, floorScene(topDown(), &list, away));
    const none = rig.fx.stats(&rig.drawer);
    try testing.expectEqual(@as(u32, 0), none.tiles_drawn);
    try testing.expectEqual(@as(u32, 0), none.bake_texels);
    _ = try shoot(rig, floorScene(topDown(), &list, .denseBank()));
    const some = rig.fx.stats(&rig.drawer);
    try testing.expect(some.tiles_drawn > 0);
    try testing.expect(some.bake_texels > 0);
    try testing.expectEqual(@as(u32, 0), some.fx_fallbacks);
}

test "a MOTION fog whose bake and FX pipelines fail falls back to the plain fog and counts a fallback" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    // The FX pipeline, the MOTION mesh fragment and the bake build in that order: the first three fail.
    rig.fx.inject_fx_failures = 3;
    try rig.fx.prepare(&rig.drawer, .{ .shadows = false, .fx = true, .detail = true, .motion = true, .viewport = .{ size, size } });
    try testing.expectEqual(@as(u32, 3), rig.fx.stats(&rig.drawer).fx_prepare_failures);
    const list = [_]gpu.Instance3d{.{ .mesh = try floorMesh(rig) }};
    const shot = try shoot(rig, floorScene(topDown(), &list, .denseBank()));
    const st = rig.fx.stats(&rig.drawer);
    try testing.expect(total(&shot) > 0);
    try testing.expectEqual(@as(u32, 1), st.fx_fallbacks);
    try testing.expectEqual(@as(u32, 0), st.bake_texels);
}

test "alternating the resolutions frame to frame never leaves a scene without fog" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const list = [_]gpu.Instance3d{.{ .mesh = try floorMesh(rig) }};
    var first: ?Shot = null;
    for (0..4) |frame| {
        var scene = floorScene(topDown(), &list, solidFog());
        fogOf(&scene).resolution = if (frame % 2 == 0) 64 else 160;
        const shot = try shoot(rig, scene);
        try testing.expectEqual(@as(u32, 1), rig.fx.stats(&rig.drawer).scenes);
        try testing.expect(rig.fx.stats(&rig.drawer).tiles_drawn > 0);
        try testing.expect(total(&shot) > 0);
        if (frame % 2 == 0) {
            if (first) |f| try testing.expect(sameShot(&f, &shot)) else first = shot;
        }
    }
}

// -- The pixels ----------------------------------------------------------------------------------------------------------------

test "off is identical: a null fog, no density and no height draw the same bytes" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const list = [_]gpu.Instance3d{.{ .mesh = try floorMesh(rig) }};
    const off = try shoot(rig, floorScene(grazing(), &list, null));
    try testing.expectEqual(@as(u32, 0), rig.fx.stats(&rig.drawer).scenes);
    const on = try shoot(rig, floorScene(grazing(), &list, solidFog()));
    try testing.expect(!sameShot(&off, &on));
    try testing.expectEqual(@as(u32, 1), rig.fx.stats(&rig.drawer).scenes);
    // Off after on: the first shot again, byte for byte. A fog that cannot show changes nothing, and counts as no scene.
    const again = try shoot(rig, floorScene(grazing(), &list, null));
    try testing.expect(sameShot(&off, &again));
    for ([_]Fog{ .{ .density = 0 }, .{ .fog_height = 0 }, .{ .density = -4 } }) |dud| {
        var f = solidFog();
        f.density = dud.density;
        f.fog_height = dud.fog_height;
        const none = try shoot(rig, floorScene(grazing(), &list, f));
        try testing.expect(sameShot(&off, &none));
        try testing.expectEqual(@as(u32, 0), rig.fx.stats(&rig.drawer).scenes);
    }
}

test "the fog is a pure function of position and time, and the seed moves it" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const list = [_]gpu.Instance3d{.{ .mesh = try floorMesh(rig) }};
    var f = white_fog;
    f.time = 2;
    const first = try shoot(rig, floorScene(grazing(), &list, f));
    const second = try shoot(rig, floorScene(grazing(), &list, f));
    try testing.expect(sameShot(&first, &second));
    f.time = 9;
    const later = try shoot(rig, floorScene(grazing(), &list, f));
    try testing.expect(!sameShot(&first, &later));
    f.time = 2;
    f.seed = 3;
    const seeded = try shoot(rig, floorScene(grazing(), &list, f));
    try testing.expect(!sameShot(&first, &seeded));
    // The wind carries the noise by `wind * time`: with none the clock changes nothing in the hills (the second layer morphs by it too).
    f = white_fog;
    f.wind = .{ 0, 0 };
    f.coverage_drift = .{ 0, 0 };
    f.time = 2;
    const still_a = try shoot(rig, floorScene(grazing(), &list, f));
    f.time = 9;
    const still_b = try shoot(rig, floorScene(grazing(), &list, f));
    try testing.expect(sameShot(&still_a, &still_b));
}

test "density thickens the fog monotonically" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const list = [_]gpu.Instance3d{.{ .mesh = try floorMesh(rig) }};
    const off = try shoot(rig, floorScene(grazing(), &list, null));
    var last: u64 = total(&off);
    for ([_]f32{ 0.05, 0.2, 0.8 }) |density| {
        var f = solidFog();
        f.density = density;
        const shot = try shoot(rig, floorScene(grazing(), &list, f));
        const sum = total(&shot);
        try testing.expect(sum > last);
        last = sum;
    }
}

test "fog_height thickens it, and the colour is the fog's own" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const list = [_]gpu.Instance3d{.{ .mesh = try floorMesh(rig) }};
    var thin = solidFog();
    thin.fog_height = 0.2;
    var tall = solidFog();
    tall.fog_height = 2;
    const thin_shot = try shoot(rig, floorScene(grazing(), &list, thin));
    const tall_shot = try shoot(rig, floorScene(grazing(), &list, tall));
    try testing.expect(total(&tall_shot) > total(&thin_shot));
    // A red fog over the black floor has no blue or green: the fog's linear colour is what it adds.
    var red = solidFog();
    red.color = .{ 1, 0, 0 };
    const shot = try shoot(rig, floorScene(grazing(), &list, red));
    var greens: u64 = 0;
    var reds: u64 = 0;
    var i: usize = 0;
    while (i < shot.len) : (i += 4) {
        greens += shot[i + 1];
        reds += shot[i];
    }
    const off = try shoot(rig, floorScene(grazing(), &list, null));
    // The grey sky is the same in both; the floor in the lower half gains red only.
    try testing.expect(reds > total(&off) / 1);
    try testing.expect(greens <= total(&off) + 2000);
}

test "carvers clear holes, only the first carver_count count, and a texture replaces them" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const list = [_]gpu.Instance3d{.{ .mesh = try floorMesh(rig) }};
    const cam = topDown();
    const off = try shoot(rig, floorScene(cam, &list, null));
    const f = solidFog();
    const plain = try shoot(rig, floorScene(cam, &list, f));
    const fogged = lift(&plain, &off, 0, 0, size, size);
    try testing.expect(fogged > 0);
    // One carver clears the middle of the view.
    var one = f;
    one.carvers[0] = .{ .x = 0, .z = 0, .radius = 2.5, .strength = 1 };
    one.carver_count = 1;
    const holed = try shoot(rig, floorScene(cam, &list, one));
    const inner = lift(&holed, &off, size / 2 - 3, size / 2 - 3, size / 2 + 3, size / 2 + 3);
    const inner_plain = lift(&plain, &off, size / 2 - 3, size / 2 - 3, size / 2 + 3, size / 2 + 3);
    try testing.expect(inner_plain > 0 and inner * 4 < inner_plain);
    // Carvers beyond the count are ignored.
    var none = one;
    none.carver_count = 0;
    const ignored = try shoot(rig, floorScene(cam, &list, none));
    try testing.expect(sameShot(&ignored, &plain));
    // A texture: all rest is the fog with no carver (and the carvers are ignored while it is set), all cleared is no fog.
    var rest: [4 * 4 * 4]u8 = @splat(0);
    var cleared: [4 * 4 * 4]u8 = undefined;
    for (0..16) |i| {
        rest[i * 4 + 3] = 255;
        cleared[i * 4 ..][0..4].* = .{ 255, 0, 0, 255 };
    }
    const rest_tex = try rig.drawer.loadRgba(&rest, 4, 4, 16);
    const cleared_tex = try rig.drawer.loadRgba(&cleared, 4, 4, 16);
    var with_rest = one;
    with_rest.field = .{ .texture = rest_tex, .rect = .{ -50, -50, 50, 50 } };
    const rest_shot = try shoot(rig, floorScene(cam, &list, with_rest));
    try testing.expect(sameShot(&rest_shot, &plain));
    var with_cleared = f;
    with_cleared.field = .{ .texture = cleared_tex, .rect = .{ -50, -50, 50, 50 } };
    const cleared_shot = try shoot(rig, floorScene(cam, &list, with_cleared));
    try testing.expect(lift(&cleared_shot, &off, 0, 0, size, size) * 20 < fogged);
    // Outside the rectangle the fog is undisturbed: a cleared texture that covers 1 m around the origin leaves the rest of the view foggy.
    with_cleared.field = .{ .texture = cleared_tex, .rect = .{ -1, -1, 1, 1 } };
    const small = try shoot(rig, floorScene(cam, &list, with_cleared));
    const small_lift = lift(&small, &off, 0, 0, size, size);
    try testing.expect(small_lift > @divTrunc(fogged, 2) and small_lift < fogged);
    // A texture that is not a plain 2D one (an empty rectangle) is not used: the carvers are.
    var bad = one;
    bad.field = .{ .texture = cleared_tex, .rect = .{ 1, 1, 1, 1 } };
    const bad_shot = try shoot(rig, floorScene(cam, &list, bad));
    try testing.expect(sameShot(&bad_shot, &holed));
}

test "the disc ends the fog: nothing beyond the radius, and it follows the centre" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const list = [_]gpu.Instance3d{.{ .mesh = try floorMesh(rig) }};
    const off = try shoot(rig, floorScene(grazing(), &list, null));
    var f = solidFog();
    f.radius = 4;
    f.edge_softness = 1;
    const shot = try shoot(rig, floorScene(grazing(), &list, f));
    // The floor beyond 4 m of the origin (the camera looks over 8 m toward -z): the upper half of the floor's pixels is untouched.
    try testing.expect(lift(&shot, &off, 0, 0, size, size / 2 - 40) == 0);
    try testing.expect(lift(&shot, &off, 0, size / 2, size, size) > 0);
    // Moved off to the side the same fog is no longer under the view.
    f.center = .{ 40, 0 };
    const away = try shoot(rig, floorScene(grazing(), &list, f));
    try testing.expect(sameShot(&away, &off));
}

test "a surface above the layer is not fogged: the fog is only where the scene is behind it" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const bytes = try host.shapes.cube(a, 1, blackMaterial(), &.{});
    defer a.free(bytes);
    const cube = try rig.drawer.loadMesh(bytes, null);
    // A pillar 6 m tall: its upper part is far above the 1 m fog and in front of its surface, its foot is inside.
    const list = [_]gpu.Instance3d{
        .{ .mesh = try floorMesh(rig) },
        .{ .mesh = cube, .world = Mat4.fromTrs(.{ .translation = Vec3.init(0, 3, 0), .scale = Vec3.init(2, 6, 2) }) },
    };
    const cam = lookCamera(Vec3.init(0, 3, 9), Vec3.init(0, 2.5, 0), 0.9);
    const off = try shoot(rig, floorScene(cam, &list, null));
    const on = try shoot(rig, floorScene(cam, &list, solidFog()));
    // Rows of the pillar's top half: identical (the face stands in front of the fog's surface there, ray length 0).
    try testing.expectEqual(@as(i64, 0), lift(&on, &off, size / 2 - 10, 4, size / 2 + 10, 44));
    // The floor around its foot is fogged.
    try testing.expect(lift(&on, &off, 0, size - 40, size, size) > 0);
}

test "an orthographic camera is fogged too" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const list = [_]gpu.Instance3d{.{ .mesh = try floorMesh(rig) }};
    var cam = g3.Camera.ortho(8, 1.0, 0.1, 200, .metal);
    cam.lookAt(Vec3.init(0, 20, 20), Vec3.zero, Vec3.unit_y);
    const off = try shoot(rig, floorScene(cam, &list, null));
    const on = try shoot(rig, floorScene(cam, &list, solidFog()));
    try testing.expect(lift(&on, &off, 0, 0, size, size) > 0);
}

fn shadowScene(cam: g3.Camera, list: []const gpu.Instance3d, fog: ?Fog, shadows: ?gpu.Shadows3d) gpu.Scene3d {
    return withFog(.{
        .camera = cam,
        .clear = .{ .color_depth = grey },
        .lighting = .{ .sun = .{ .direction = .{ -0.5, -1, -0.2 }, .intensity = 1 }, .ambient = .{ .flat = .{ 0, 0, 0 } } },
        .instances = list,
        .shadows = shadows,
    }, fog);
}

test "the sun's cascades shadow the fog when shadows is on, and it does nothing without them" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const bytes = try host.shapes.cube(a, 1, blackMaterial(), &.{});
    defer a.free(bytes);
    const cube = try rig.drawer.loadMesh(bytes, null);
    // A tall pillar: its shadow lies across the fog. The fog is lit by the sun (lighting 1) where lit and dark in the shadow.
    const list = [_]gpu.Instance3d{
        .{ .mesh = try floorMesh(rig) },
        .{ .mesh = cube, .world = Mat4.fromTrs(.{ .translation = Vec3.init(0, 2, 0), .scale = Vec3.init(1, 4, 1) }) },
    };
    var f = solidFog();
    f.lighting = 1;
    f.shadows = true;
    const cascades: gpu.Shadows3d = .{ .cascades = 2, .sun_resolution = 1024, .max_distance = 40 };
    const cam = lookCamera(Vec3.init(0, 9, 5), Vec3.init(0, 0, 0.5), 0.9);
    const lit = blk: {
        var g = f;
        g.shadows = false;
        break :blk try shoot(rig, shadowScene(cam, &list, g, cascades));
    };
    const shadowed = try shoot(rig, shadowScene(cam, &list, f, cascades));
    try testing.expect(rig.drawer.scene3dStats().shadow_views >= 2);
    // The shadow darkens the fog somewhere and brightens nothing.
    var darker: u32 = 0;
    var fogged: u32 = 0;
    var in_sun: u32 = 0;
    var i: usize = 0;
    while (i < lit.len) : (i += 4) {
        const sh: i32 = shadowed[i + 1];
        const li: i32 = lit[i + 1];
        try testing.expect(sh <= li + 1);
        if (sh + 12 < li) darker += 1;
        if (li > 30) {
            fogged += 1;
            if (sh + 2 > li) in_sun += 1;
        }
    }
    try testing.expect(darker > 30);
    // And only the shadow: a lookup that darkened all the fog would pass the lower bound, so most of the fogged pixels (those the
    // pillar's shadow cannot reach) must keep the unshadowed value to within 1 level.
    try testing.expect(fogged > 2000);
    try testing.expect(in_sun * 10 >= fogged * 9);
    try testing.expect(darker * 4 < fogged);
    // Without `shadows` on the scene the unlit pipeline draws, and the flag does nothing.
    const plain = try shoot(rig, shadowScene(cam, &list, f, null));
    var off_flag = f;
    off_flag.shadows = false;
    const plain_off = try shoot(rig, shadowScene(cam, &list, off_flag, null));
    try testing.expect(sameShot(&plain, &plain_off));
}

test "degenerate and non-finite inputs draw a finite picture" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const list = [_]gpu.Instance3d{.{ .mesh = try floorMesh(rig) }};
    const nan = std.math.nan(f32);
    const inf = std.math.inf(f32);
    const off = try shoot(rig, floorScene(grazing(), &list, null));
    var hostile = white_fog;
    hostile.color = .{ nan, inf, -1 };
    hostile.base_y = nan;
    hostile.hill_scale = 0;
    hostile.wind = .{ inf, nan };
    hostile.time = nan;
    hostile.center = .{ nan, nan };
    hostile.radius = nan;
    hostile.resolution = 0;
    hostile.carver_count = 255;
    hostile.carvers[0] = .{ .x = nan, .z = nan, .radius = 0, .strength = inf };
    const shot = try shoot(rig, floorScene(grazing(), &list, hostile));
    // The sky rows are untouched and no pixel is the readback of a NaN.
    for (0..size) |x| try testing.expectEqualSlices(u8, &at(&off, x, 2), &at(&shot, x, 2));
    for ([_]Fog{ .{ .fog_height = 0.001 }, .{ .density = 100, .fog_height = 100 }, .{ .hill_scale = 0.001 }, .{ .hill_scale = 0.5 }, .{ .radius = 2 }, .{ .radius = 64, .resolution = 512 } }) |extreme| {
        var f = extreme;
        f.color = .{ 1, 1, 1 };
        f.lighting = 0;
        const shot2 = try shoot(rig, floorScene(grazing(), &list, f));
        try testing.expect(total(&shot2) >= total(&off));
    }
}

test "every scene with a ground fog counts, and a scene's viewport keeps its own fog" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const list = [_]gpu.Instance3d{.{ .mesh = try floorMesh(rig) }};
    const one = floorScene(grazing(), &list, solidFog());
    var two = one;
    two.viewport = .{ .x = 0, .y = 0, .width = 64, .height = 64 };
    var other = one;
    other.viewport = .{ .x = 64, .y = 64, .width = 64, .height = 64 };
    other.effects = &.{};
    const layers = [_]gpu.Layer{ .{ .scene3d = two }, .{ .scene3d = other }, .{ .scene3d = one } };
    try rig.render(.{ .layers = &layers });
    try testing.expectEqual(@as(u32, 2), rig.fx.stats(&rig.drawer).scenes);
}

// -- The steady state --------------------------------------------------------------------------------------------------------------

test "ground fog frames are allocation free once warm and create no GPU object mid-frame" {
    var device = try base.gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var counter = std.testing.FailingAllocator.init(testing.allocator, .{});
    var drawer = try gpu.Drawer.init(counter.allocator(), device, .{ .max_quads = 16 });
    defer drawer.deinit();
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    const floor_bytes = try host.shapes.plane(testing.allocator, 100, 1, blackMaterial(), &.{});
    defer testing.allocator.free(floor_bytes);
    const floor = try drawer.loadMesh(floor_bytes, null);
    const white: [64]u8 = @splat(255);
    const tex = try drawer.loadRgba(&white, 4, 4, 16);
    // The hint builds the noise, the samplers and the pipeline, so the very first fogged frame creates nothing.
    var fx = env.GroundFogEffect.init(counter.allocator());
    defer fx.deinit();
    base.active = &fx;
    try drawer.prepare3d();
    try fx.prepare(&drawer, .{ .shadows = false, .viewport = .{ size, size } });
    const list = [_]gpu.Instance3d{.{ .mesh = floor }};
    const counters = gpu.gpu_counters;
    {
        // The scene path's own first-frame lists (7 allocations, fog or not) are not the fog's: warm them with a bare frame, so every
        // allocation counted below, from the first fogged frame on, is the fog's.
        const bare = [_]gpu.Layer{.{ .scene3d = floorScene(grazing(), &list, null) }};
        gpu.Guard.compose_open = true;
        defer gpu.Guard.compose_open = false;
        _ = try drawer.render(target, .{ .layers = &bare });
    }
    for (0..24) |t| {
        const x: f32 = @floatFromInt(t);
        var fog = white_fog;
        fog.time = x * 0.3;
        fog.center = .{ @sin(x), 0 };
        fog.carvers[0] = .{ .x = @sin(x), .z = 0, .radius = 1 + 0.1 * x, .strength = 0.5 };
        fog.carver_count = @intCast(t % 3);
        if (t % 2 == 0) fog.field = .{ .texture = tex, .rect = .{ -5, -5, 5, 5 } };
        const scene = floorScene(grazing(), &list, fog);
        const layers = [_]gpu.Layer{.{ .scene3d = scene }};
        if (t == 12) try drawer.wait();
        const allocations = counter.allocations;
        const resizes = counter.resize_index;
        const before = counters.*;
        {
            gpu.Guard.compose_open = true;
            defer gpu.Guard.compose_open = false;
            _ = try drawer.render(target, .{ .layers = &layers });
        }
        {
            try testing.expectEqual(allocations, counter.allocations);
            try testing.expectEqual(resizes, counter.resize_index);
            try testing.expectEqual(@as(u64, 0), counters.violations - before.violations);
            try testing.expectEqual(before.textures_created, counters.textures_created);
        }
    }
    try drawer.wait();
    try testing.expectEqual(@as(u32, 1), fx.stats(&drawer).scenes);
}

// -- G3-4e: lights in the fog and flow advection ------------------------------------------------------------------------------

/// A grey, flat fog (lighting 0) whose pixels brighten where a light scatters in it, over the floor, seen from the top.
fn glowFog() Fog {
    var f = solidFog();
    f.color = .{ 0.15, 0.15, 0.15 };
    f.light_glow = 1;
    return f;
}

fn withLights(scene: gpu.Scene3d, lights: []const gpu.Light3d) gpu.Scene3d {
    var out = scene;
    out.lights = lights;
    return out;
}

test "a light inside the fog brightens it nearby with light_glow, and nothing changes with the gain at 0 or no light picked" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const list = [_]gpu.Instance3d{.{ .mesh = try floorMesh(rig) }};
    const cam = topDown();
    const lamps = [_]gpu.Light3d{lamp(0, 0.5, 0, 2.2, 0.15)};
    var f = glowFog();
    const off_gain = blk: {
        var g = f;
        g.light_glow = 0;
        break :blk try shoot(rig, withLights(floorScene(cam, &list, g), &lamps));
    };
    try testing.expectEqual(@as(u32, 0), rig.fx.stats(&rig.drawer).fx_scenes);
    try testing.expectEqual(@as(u32, 0), rig.fx.stats(&rig.drawer).lights_considered); // gains 0: nothing looked at
    // (A lit scene with a gain of 0 is the same picture as a scene with no light at all, for the fog.)
    f.light_glow = 0;
    const no_lamp = try shoot(rig, floorScene(cam, &list, f));
    try testing.expect(sameShot(&off_gain, &no_lamp));
    const glow = try shoot(rig, withLights(floorScene(cam, &list, glowFog()), &lamps));
    const st = rig.fx.stats(&rig.drawer);
    try testing.expectEqual(@as(u32, 1), st.fx_scenes);
    try testing.expectEqual(@as(u32, 1), st.lights_considered);
    try testing.expectEqual(@as(u32, 1), st.lights_selected);
    try testing.expectEqual(@as(u32, 0), st.lights_dropped);
    // Brighter around the lamp, and the same far from it (the lamp reaches 2.2 m; the view's corners are 4 m out).
    const mid = size / 2;
    try testing.expect(lift(&glow, &off_gain, mid - 8, mid - 8, mid + 8, mid + 8) > 0);
    try testing.expectEqual(@as(i64, 0), lift(&glow, &off_gain, 0, 0, 12, 12));
    try testing.expectEqual(@as(i64, 0), lift(&glow, &off_gain, size - 12, size - 12, size, size));
    // A light that cannot reach the fog is not picked: the plain pipelines, the same bytes as no light.
    const far = [_]gpu.Light3d{lamp(60, 0.5, 0, 2.2, 3)};
    const none = try shoot(rig, withLights(floorScene(cam, &list, glowFog()), &far));
    try testing.expect(sameShot(&none, &off_gain));
    const st_far = rig.fx.stats(&rig.drawer);
    try testing.expectEqual(@as(u32, 0), st_far.fx_scenes);
    try testing.expectEqual(@as(u32, 1), st_far.lights_considered);
    try testing.expectEqual(@as(u32, 0), st_far.lights_selected);
    try testing.expectEqual(@as(u32, 1), st_far.lights_dropped);
    // A smaller glow gain is dimmer.
    var less = glowFog();
    less.light_glow = 0.3;
    const dim = try shoot(rig, withLights(floorScene(cam, &list, less), &lamps));
    try testing.expect(lift(&dim, &off_gain, mid - 8, mid - 8, mid + 8, mid + 8) > 0);
    try testing.expect(lift(&glow, &dim, mid - 8, mid - 8, mid + 8, mid + 8) > 0);
}

test "v2 light bowls brighten nearby fog and keep the first lamp at capacity" {
    const rig = try Rig.init(testing.allocator);
    defer rig.deinit(testing.allocator);
    try rig.fx.prepare(&rig.drawer, .{ .shadows = false, .fx = true, .viewport = .{ size, size } });
    const list = [_]gpu.Instance3d{.{ .mesh = try floorMesh(rig) }};
    var lamps: [env.fog_max_lights + 1]gpu.Light3d = @splat(lamp(7, 0.5, 0, 2, 4));
    lamps[0] = lamp(0, 0.5, 0, 2, 0.3);
    var f = glowFog();
    f.light_glow = 0;
    const scene = withLights(floorScene(topDown(), &list, f), &lamps);
    const plain = try shoot(rig, scene);
    const just_first = withLights(scene, lamps[0..1]);
    try testing.expect(sameShot(&plain, &try shoot(rig, just_first)));
    fogOf(&scene).light_bowls = 1;
    const single_bowl = try shoot(rig, just_first);
    try testing.expect(lift(&single_bowl, &plain, 56, 56, 72, 72) > 500);
    const ranked = try shoot(rig, scene);
    try testing.expect(sameShot(&plain, &ranked));
    fogOf(&scene).prioritize_first_light = true;
    const bowls = try shoot(rig, scene);
    try testing.expect(sameShot(&bowls, &single_bowl));
    try testing.expectEqual(@as(i64, 0), lift(&bowls, &plain, 0, 0, 12, 12));
    try testing.expectEqual(@as(u32, env.fog_max_lights), rig.fx.stats(&rig.drawer).lights_selected);

    fogOf(&scene).carvers[0] = .{ .x = 0, .z = 0, .radius = 2, .strength = 0.47 };
    fogOf(&scene).carver_count = 1;
    const rim = try shoot(rig, just_first);
    fogOf(&scene).light_bowls = 0;
    const plain_carve = try shoot(rig, just_first);
    try testing.expect(lift(&rim, &plain_carve, 56, 56, 72, 72) > 2 * lift(&single_bowl, &plain, 56, 56, 72, 72));
}

test "an FX prepare failure draws plain fog once per scene until the target format changes" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    rig.fx.inject_fx_failures = 1;
    try rig.fx.prepare(&rig.drawer, .{ .shadows = false, .viewport = .{ size, size }, .fx = true });
    try testing.expectEqual(@as(u32, 1), rig.fx.stats(&rig.drawer).fx_prepare_failures);

    const cam = topDown();
    const list = [_]gpu.Instance3d{.{ .mesh = try floorMesh(rig) }};
    const lamps = [_]gpu.Light3d{lamp(0, 0.5, 0, 3, 2)};
    const no_fog = try shoot(rig, withLights(floorScene(cam, &list, null), &lamps));
    var plain = glowFog();
    plain.light_glow = 0;
    const plain_shot = try shoot(rig, withLights(floorScene(cam, &list, plain), &lamps));
    try testing.expect(!sameShot(&plain_shot, &no_fog));

    const fx = glowFog();
    const scene = withLights(floorScene(cam, &list, fx), &lamps);
    // Replay each accepted payload's draw as warm can do. Use render to stage the 3D scene's depth and light buffers.
    const DrawTwice = struct {
        fn draw(owner: *anyopaque, payload: []align(16) const u8, pass: *const gpu.hooks3d.PassParams) void {
            const fog: *env.GroundFogEffect = @ptrCast(@alignCast(owner));
            const encode = fog.effect(&.{}).vtable.draw;
            encode(owner, payload, pass);
            encode(owner, payload, pass);
        }
    };
    var effect = rig.fx.effect(&fx);
    var replay = effect.vtable.*;
    replay.draw = DrawTwice.draw;
    effect.vtable = &replay;
    var repeated_scene = scene;
    repeated_scene.effects = (&effect)[0..1];
    const layers = [_]gpu.Layer{ .{ .scene3d = repeated_scene }, .{ .scene3d = repeated_scene } };
    try rig.render(.{ .layers = &layers });
    var st = rig.fx.stats(&rig.drawer);
    try testing.expectEqual(@as(u32, 2), st.scenes);
    try testing.expectEqual(@as(u32, 2), st.fx_fallbacks);
    try testing.expectEqual(@as(u32, 0), st.fx_scenes);

    for (0..3) |_| {
        const fallback = try shoot(rig, scene);
        try testing.expect(sameShot(&fallback, &plain_shot));
        st = rig.fx.stats(&rig.drawer);
        try testing.expectEqual(@as(u32, 1), st.fx_fallbacks);
        try testing.expectEqual(@as(u32, 0), st.fx_scenes);
        try testing.expectEqual(@as(u32, 1), st.fx_prepare_failures);
    }
    try rig.drawer.wait();

    // Change the same pipeline slot's format at the boundary. Rendering to RGBA8 then rebuilds it with FX.
    {
        const boundary = gpu.hooks3d.Boundary.enter();
        defer boundary.leave();
        try effect.vtable.ensure(effect.owner, &.{
            .device = rig.device,
            .formats = .{ sdl.SDL_GPU_TEXTUREFORMAT_B8G8R8A8_UNORM, sdl.SDL_GPU_TEXTUREFORMAT_INVALID, sdl.SDL_GPU_TEXTUREFORMAT_INVALID },
        });
    }
    const lit = try shoot(rig, scene);
    try testing.expect(!sameShot(&lit, &plain_shot));
    st = rig.fx.stats(&rig.drawer);
    try testing.expectEqual(@as(u32, 1), st.fx_scenes);
    try testing.expectEqual(@as(u32, 0), st.fx_fallbacks);
    try testing.expectEqual(@as(u32, 1), st.fx_prepare_failures);

    try rig.render(.{ .layers = &layers });
    st = rig.fx.stats(&rig.drawer);
    try testing.expectEqual(@as(u32, 2), st.fx_scenes);
    try testing.expectEqual(@as(u32, 0), st.fx_fallbacks);
}

test "light_diffuse lights the fog's surface, and a neutral FX draw is the plain picture to the byte" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const list = [_]gpu.Instance3d{.{ .mesh = try floorMesh(rig) }};
    const cam = topDown();
    var f = solidFog();
    f.color = .{ 0.15, 0.15, 0.15 };
    f.lighting = 1;
    const lamps = [_]gpu.Light3d{lamp(0, 1.4, 0, 3, 3)};
    const plain = try shoot(rig, withLights(floorScene(cam, &list, f), &lamps));
    var d = f;
    d.light_diffuse = 1;
    const diffuse = try shoot(rig, withLights(floorScene(cam, &list, d), &lamps));
    const mid = size / 2;
    try testing.expect(lift(&diffuse, &plain, mid - 8, mid - 8, mid + 8, mid + 8) > 0);
    try testing.expectEqual(@as(i64, 0), lift(&diffuse, &plain, 0, 0, 10, 10));
    // A field at rest selects the FX shader without advecting the noise.
    const rest = try rig.drawer.loadRgba(&.{ 0, 0, 0, 0 }, 1, 1, 4);
    f.field = .{ .texture = rest, .rect = .{ -10, -10, 10, 10 } };
    var g = f;
    g.flow = 1;
    const neutral = try shoot(rig, floorScene(cam, &list, g));
    try testing.expectEqual(@as(u32, 1), rig.fx.stats(&rig.drawer).fx_scenes);
    const baseline = try shoot(rig, floorScene(cam, &list, f));
    try testing.expectEqual(@as(u32, 0), rig.fx.stats(&rig.drawer).fx_scenes);
    try testing.expect(sameShot(&neutral, &baseline));
}

test "the sun-shadow FX variant: a neutral FX draw matches the plain lit fog, and a light glows in the shadowed fog" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const list = [_]gpu.Instance3d{.{ .mesh = try floorMesh(rig) }};
    var f = solidFog();
    f.color = .{ 0.15, 0.15, 0.15 };
    f.lighting = 1;
    f.shadows = true;
    const cascades: gpu.Shadows3d = .{ .cascades = 2, .sun_resolution = 512, .max_distance = 40 };
    const cam = topDown();
    const rest = try rig.drawer.loadRgba(&.{ 0, 0, 0, 0 }, 1, 1, 4);
    f.field = .{ .texture = rest, .rect = .{ -10, -10, 10, 10 } };
    const baseline = try shoot(rig, shadowScene(cam, &list, f, cascades));
    var g = f;
    g.flow = 1;
    const neutral = try shoot(rig, shadowScene(cam, &list, g, cascades));
    try testing.expectEqual(@as(u32, 1), rig.fx.stats(&rig.drawer).fx_scenes);
    try testing.expect(sameShot(&neutral, &baseline));
    const lamps = [_]gpu.Light3d{lamp(0, 0.5, 0, 2.2, 0.15)};
    const plain = try shoot(rig, withLights(shadowScene(cam, &list, f, cascades), &lamps));
    var glowing = f;
    glowing.light_glow = 1;
    const glow = try shoot(rig, withLights(shadowScene(cam, &list, glowing, cascades), &lamps));
    const mid = size / 2;
    try testing.expect(lift(&glow, &plain, mid - 8, mid - 8, mid + 8, mid + 8) > 0);
    try testing.expectEqual(@as(i64, 0), lift(&glow, &plain, 0, 0, 12, 12));
}

/// A 4 x 4 field texture whose velocity (GB, 8 bits so it cannot be negative) is `g` and `b` out of 255 and that carves nothing.
fn flowTexture(rig: *Rig, g: u8, b: u8) !gpu.Texture {
    var px: [4 * 4 * 4]u8 = undefined;
    for (0..16) |i| px[i * 4 ..][0..4].* = .{ 0, g, b, 255 };
    return rig.drawer.loadRgba(&px, 4, 4, 16);
}

const phase_side = 32;
const Complex = std.math.Complex(f64);
const Spectrum = [phase_side][phase_side]Complex;

fn transformPhase(input: *const Spectrum, roots: *const [phase_side]Complex) Spectrum {
    var result: Spectrum = undefined;
    var rows: Spectrum = undefined;
    for (input, &rows) |line, *out| for (out, 0..) |*v, k| {
        v.* = .init(0, 0);
        for (line, 0..) |s, n| v.* = v.add(s.mul(roots[(k * n) % phase_side]));
    };
    for (&result, 0..) |*line, k| for (line, 0..) |*v, x| {
        v.* = .init(0, 0);
        for (rows, 0..) |row, n| v.* = v.add(row[x].mul(roots[(k * n) % phase_side]));
    };
    return result;
}

fn shotSpectrum(shot: *const Shot, roots: *const [phase_side]Complex) Spectrum {
    var signal: Spectrum = undefined;
    const stride = size / phase_side;
    var mean: f64 = 0;
    for (&signal, 0..) |*row, y| for (row, 0..) |*v, x| {
        var sum: u32 = 0;
        for (0..stride) |dy| for (0..stride) |dx| {
            sum += at(shot, x * stride + dx, y * stride + dy)[1];
        };
        v.* = .init(@as(f64, @floatFromInt(sum)) / (stride * stride), 0);
        mean += v.re;
    };
    mean /= phase_side * phase_side;
    // The Hann window stops the crop's border from voting for an artificial zero shift.
    for (&signal, 0..) |*row, y| for (row, 0..) |*v, x| {
        v.re = (v.re - mean) * (1 - roots[x].re) * (1 - roots[y].re);
    };
    return transformPhase(&signal, roots);
}

fn phaseShift(a: *const Shot, b: *const Shot) [2]i32 {
    var roots: [phase_side]Complex = undefined;
    for (&roots, 0..) |*v, i| {
        const theta = -std.math.tau * @as(f64, @floatFromInt(i)) / phase_side;
        v.* = .init(@cos(theta), @sin(theta));
    }
    const sa = shotSpectrum(a, &roots);
    const sb = shotSpectrum(b, &roots);
    var cross: Spectrum = undefined;
    for (&cross, sa, sb) |*row, ar, br| for (row, ar, br) |*v, av, bv| {
        const power = bv.mul(av.conjugate());
        const norm = @max(power.magnitude(), 1e-8);
        v.* = .init(power.re / norm, power.im / norm);
    };
    for (&roots) |*v| v.* = v.conjugate();
    const correlation = transformPhase(&cross, &roots);
    var peak: f64 = -std.math.inf(f64);
    var shift: [2]i32 = @splat(0);
    for (correlation, 0..) |row, y| for (row, 0..) |v, x| {
        if (v.re > peak) {
            peak = v.re;
            for ([_]usize{ x, y }, &shift) |i, *out| {
                const wrapped: i32 = @intCast((i + phase_side / 2) % phase_side);
                out.* = (wrapped - phase_side / 2) * (size / phase_side);
            }
        }
    };
    return shift;
}

fn changedFogPixels(a: *const Shot, b: *const Shot) usize {
    var changed: usize = 0;
    for (0..size * size) |i| {
        if (@abs(@as(i32, a[i * 4 + 1]) - b[i * 4 + 1]) >= 2) changed += 1;
    }
    return changed;
}

fn fogHighFrequencyEnergy(shot: *const Shot) f64 {
    var sum: u64 = 0;
    for (1..size - 1) |y| for (1..size - 1) |x| {
        const c: i32 = at(shot, x, y)[1];
        const dx = @as(i32, at(shot, x - 1, y)[1]) + at(shot, x + 1, y)[1] - 2 * c;
        const dy = @as(i32, at(shot, x, y - 1)[1]) + at(shot, x, y + 1)[1] - 2 * c;
        sum += @intCast(dx * dx + dy * dy);
    };
    return @as(f64, @floatFromInt(sum)) / ((size - 2) * (size - 2));
}

test "dense fog motion keeps the lit surface smooth at pixel scale" {
    const rig = try Rig.init(testing.allocator);
    defer rig.deinit(testing.allocator);
    try rig.fx.prepare(&rig.drawer, .{ .shadows = false, .detail = true, .motion = true, .viewport = .{ size, size } });
    const list = [_]gpu.Instance3d{.{ .mesh = try floorMesh(rig) }};
    var cam = g3.Camera.ortho(2.5, 1, 0.1, 100, .metal);
    cam.lookAt(Vec3.init(0, 5, 7), Vec3.zero, Vec3.unit_y);
    var fog: Fog = .denseBank();
    fog.time = 2;
    fog.shadows = false;
    fog.coverage_cutoff = 0;
    fog.coverage_softness = 0.01;
    const sunlight: gpu.Lighting3d = .{
        .sun = .{ .direction = .{ -0.65, -0.55, -0.52 }, .color = .{ 1, 1, 1 }, .intensity = 0.7 },
        .ambient = .{ .flat = .{ 0.2, 0.2, 0.2 } },
    };
    var scene = floorScene(cam, &list, fog);
    scene.lighting = sunlight;
    const motion = fogHighFrequencyEnergy(&try shoot(rig, scene));
    // Keep detail, lighting, and coverage fixed to isolate the hill normal.
    fog.idle_morph = 0;
    fog.detail_flow = false;
    fog.carve_density_power = 0;
    const before = fogHighFrequencyEnergy(&try shoot(rig, withFog(scene, fog)));
    std.debug.print("dense fog pixel-scale energy: before {d:.3}, motion {d:.3}\n", .{ before, motion });
    try testing.expect(motion <= before * 1.15 + 0.1);
}

test "motion fog shades opposite walls of a stamped crater in the sun direction" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    try rig.fx.prepare(&rig.drawer, .{ .shadows = false, .motion = true, .viewport = .{ size, size } });
    const list = [_]gpu.Instance3d{.{ .mesh = try floorMesh(rig) }};
    var field = try sim_field.Field.init(a, &rig.drawer, .{ .size = 12, .resolution = 128, .params = .denseBank() });
    defer {
        rig.drawer.wait() catch {};
        field.deinit();
    }
    for (0..24) |_| {
        field.begin(.{ 0, 0 }, 1.0 / 60.0);
        field.disc(.{ .center = .{ 0, 0 }, .radius = 1.6, .softness = 0.65 });
        _ = try rig.drawer.render(rig.target, .{ .layers = &.{field.layer()} });
    }

    var cam = g3.Camera.ortho(4, 1, 0.1, 100, .metal);
    cam.lookAt(Vec3.init(0, 8, 0), Vec3.zero, Vec3.init(0, 0, -1));
    var fog = solidFog();
    fog.hill_scale = 0.001;
    fog.coverage_cutoff = 0;
    fog.coverage_scale = 0.001;
    fog.lighting = 1;
    fog.shadows = false;
    fog.carve_density_power = 1;
    fog.field = .{ .texture = field.texture(), .rect = field.rect() };
    for ([_]u16{ 256, 128 }) |resolution| {
        fog.resolution = resolution;
        for ([_]bool{ true, false }) |along_x| {
            const axis: usize = if (along_x) 0 else 2;
            var scene = floorScene(cam, &list, fog);
            scene.lighting.sun = .{ .direction = .{ 0, -0.31, 0 }, .color = .{ 1, 1, 1 }, .intensity = 1 };
            scene.lighting.sun.?.direction[axis] = 0.95;
            const from_low = try shoot(rig, scene);
            scene.lighting.sun.?.direction[axis] = -0.95;
            const from_high = try shoot(rig, scene);

            // Reverse the sun to cancel any opacity or coverage difference between the walls.
            const a0 = 24;
            const a1 = 34;
            const b0 = 59;
            const b1 = 69;
            const pixels = (a1 - a0) * (b1 - b0);
            const low = if (along_x)
                lift(&from_high, &from_low, a0, b0, a1, b1)
            else
                lift(&from_high, &from_low, b0, a0, b1, a1);
            const high = if (along_x)
                lift(&from_low, &from_high, size - a1, b0, size - a0, b1)
            else
                lift(&from_low, &from_high, b0, size - a1, b1, size - a0);
            std.debug.print("crater walls ({d} quads, {s}): sun-facing lift (green levels) {d:.1}, {d:.1}\n", .{
                resolution, if (along_x) "X" else "Z", @as(f64, @floatFromInt(low)) / pixels, @as(f64, @floatFromInt(high)) / pixels,
            });
            try testing.expect(low > 12 * pixels and high > 12 * pixels);
        }
    }
}

test "motion fog on a coarse field shades its crater walls without texel steps" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    try rig.fx.prepare(&rig.drawer, .{ .shadows = false, .motion = true, .viewport = .{ size, size } });
    const list = [_]gpu.Instance3d{.{ .mesh = try floorMesh(rig) }};
    // 37.5 cm texels, wider than the 10 cm slope step: the step grows to one texel, or each bilinear cell shades flat.
    var field = try sim_field.Field.init(a, &rig.drawer, .{ .size = 12, .resolution = 32, .params = .denseBank() });
    defer {
        rig.drawer.wait() catch {};
        field.deinit();
    }
    for (0..24) |_| {
        field.begin(.{ 0, 0 }, 1.0 / 60.0);
        field.disc(.{ .center = .{ 0, 0 }, .radius = 1.6, .softness = 0.65 });
        _ = try rig.drawer.render(rig.target, .{ .layers = &.{field.layer()} });
    }
    var cam = g3.Camera.ortho(4, 1, 0.1, 100, .metal);
    cam.lookAt(Vec3.init(0, 8, 0), Vec3.zero, Vec3.init(0, 0, -1));
    var fog = solidFog();
    fog.hill_scale = 0.001;
    fog.coverage_cutoff = 0;
    fog.coverage_scale = 0.001;
    fog.lighting = 1;
    fog.shadows = false;
    fog.carve_density_power = 1;
    fog.resolution = 256;
    fog.field = .{ .texture = field.texture(), .rect = field.rect() };
    var scene = floorScene(cam, &list, fog);
    scene.lighting.sun = .{ .direction = .{ 0.95, -0.31, 0 }, .color = .{ 1, 1, 1 }, .intensity = 1 };
    const from_low = try shoot(rig, scene);
    scene.lighting.sun.?.direction[0] = -0.95;
    const from_high = try shoot(rig, scene);
    // The sun-facing lift of each column of the left wall (eight rows): it ramps over the wall, with no jump at a texel edge
    // (a 10 cm step gave flat runs and jumps of 152).
    var peak: i64 = 0;
    var jump: i64 = 0;
    var previous = lift(&from_high, &from_low, 0, 60, 1, 68);
    for (1..64) |x| {
        const column = lift(&from_high, &from_low, x, 60, x + 1, 68);
        peak = @max(peak, column);
        jump = @max(jump, @as(i64, @intCast(@abs(column - previous))));
        previous = column;
    }
    std.debug.print("coarse field wall: peak lift {d}, largest column jump {d} (eight rows)\n", .{ peak, jump });
    try testing.expect(peak > 300);
    try testing.expect(jump < 80);
}

test "motion fog shades the analytic carver and disc-edge slopes in the sun direction" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    try rig.fx.prepare(&rig.drawer, .{ .shadows = false, .motion = true, .viewport = .{ size, size } });
    const list = [_]gpu.Instance3d{.{ .mesh = try floorMesh(rig) }};
    var flat = solidFog();
    flat.hill_scale = 0.001;
    flat.coverage_cutoff = 0;
    flat.coverage_scale = 0.001;
    flat.lighting = 1;
    flat.shadows = false;
    // Thinning by carvers turns on the motion variant without a field, so the slopes come from the analytic paths alone.
    flat.carve_density_power = 1;
    // One static carver in the middle (the strongest carver's smoothstep in `ground-fog.glsl`): its wall rises away from the centre.
    var carver = flat;
    carver.carvers[0] = .{ .x = 0, .z = 0, .radius = 3, .strength = 1 };
    carver.carver_count = 1;
    // The disc's soft edge, a ring from `radius - edge_softness` to `radius` that falls away from the centre; the carver is out of view.
    // The view is 8 m wide, so the ring covers pixels 16 to 40 from each side.
    var disc = flat;
    disc.carvers[0] = .{ .x = 50, .z = 50, .radius = 1, .strength = 1 };
    disc.carver_count = 1;
    disc.radius = 3;
    disc.edge_softness = 1.5;
    const Case = struct { name: []const u8, fog: Fog, view: f32, rises_outward: bool };
    const cases = [_]Case{
        .{ .name = "carver", .fog = carver, .view = 4, .rises_outward = true },
        .{ .name = "disc edge", .fog = disc, .view = 8, .rises_outward = false },
    };
    for (cases) |case| for ([_]u16{ 256, 128 }) |resolution| {
        var cam = g3.Camera.ortho(case.view, 1, 0.1, 100, .metal);
        cam.lookAt(Vec3.init(0, 8, 0), Vec3.zero, Vec3.init(0, 0, -1));
        var fog = case.fog;
        fog.resolution = resolution;
        for ([_]bool{ true, false }) |along_x| {
            const axis: usize = if (along_x) 0 else 2;
            var scene = floorScene(cam, &list, fog);
            scene.lighting.sun = .{ .direction = .{ 0, -0.31, 0 }, .color = .{ 1, 1, 1 }, .intensity = 1 };
            scene.lighting.sun.?.direction[axis] = 0.95;
            const from_low = try shoot(rig, scene);
            scene.lighting.sun.?.direction[axis] = -0.95;
            const from_high = try shoot(rig, scene);

            // Each wall is lit more by the sun it faces; reversing the sun cancels opacity, so only the slope's shading is left.
            const near: *const Shot = if (case.rises_outward) &from_high else &from_low;
            const far: *const Shot = if (case.rises_outward) &from_low else &from_high;
            const a0 = 24;
            const a1 = 34;
            const b0 = 59;
            const b1 = 69;
            const pixels = (a1 - a0) * (b1 - b0);
            const low = if (along_x) lift(near, far, a0, b0, a1, b1) else lift(near, far, b0, a0, b1, a1);
            const high = if (along_x)
                lift(far, near, size - a1, b0, size - a0, b1)
            else
                lift(far, near, b0, size - a1, b1, size - a0);
            std.debug.print("{s} ({d} quads, {s}): sun-facing lift (green levels) {d:.1}, {d:.1}\n", .{
                case.name, resolution, if (along_x) "X" else "Z", @as(f64, @floatFromInt(low)) / pixels, @as(f64, @floatFromInt(high)) / pixels,
            });
            try testing.expect(low > 12 * pixels and high > 12 * pixels);
        }
    };
}

test "dense bank changes shape in place over one second and travels with wind" {
    const rig = try Rig.init(testing.allocator);
    defer rig.deinit(testing.allocator);
    try rig.fx.prepare(&rig.drawer, .{ .shadows = false, .detail = true, .motion = true, .viewport = .{ size, size } });
    const list = [_]gpu.Instance3d{.{ .mesh = try floorMesh(rig) }};
    var cam = g3.Camera.ortho(11, 1, 0.1, 100, .metal);
    cam.lookAt(Vec3.init(0, 9, 0), Vec3.zero, Vec3.init(0, 0, -1));

    var fog: Fog = .denseBank();
    fog.shadows = false;
    fog.lighting = 0;
    fog.self_shading = 0;
    fog.edge_erosion = 0;
    fog.wisps = 0;
    fog.density = 2;
    // Flatten coverage and hills across this view. The remaining image texture comes from the moving billows.
    fog.hill_scale = 0.001;
    fog.coverage_scale = 0.001;
    fog.coverage_cutoff = 0;
    fog.coverage_softness = 0.01;
    fog.time = 0.25;
    const before = try shoot(rig, floorScene(cam, &list, fog));
    fog.time += 1;
    const after = try shoot(rig, floorScene(cam, &list, fog));
    const calm = phaseShift(&before, &after);
    const changed = changedFogPixels(&before, &after);
    try testing.expect(sameShot(&after, &try shoot(rig, floorScene(cam, &list, fog))));

    fog.wind = .{ 0.0015, 0 };
    fog.time = 0.25;
    const windy_before = try shoot(rig, floorScene(cam, &list, fog));
    fog.time += 1;
    const windy_after = try shoot(rig, floorScene(cam, &list, fog));
    const windy = phaseShift(&windy_before, &windy_after);
    std.debug.print("dense billow phases: idle {any}, windy {any}, {d} changed pixels\n", .{ calm, windy, changed });
    try testing.expect(changed > size * size / 8);
    try testing.expect(@abs(calm[0]) <= 4 and @abs(calm[1]) <= 4);
    try testing.expect(windy[0] <= -8);

    fog.wind = .{ 0, 0 };
    fog.hill_scale = Fog.denseBank().hill_scale;
    fog.billow_strength = 0;
    fog.time = 0.25;
    const hills = try shoot(rig, floorScene(cam, &list, fog));
    fog.time += 1;
    const evolved = try shoot(rig, floorScene(cam, &list, fog));
    try testing.expect(changedFogPixels(&hills, &evolved) > size * size / 20);
}

test "carve extinction makes a partial carve clearer and preserves the intact bank" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    try rig.fx.prepare(&rig.drawer, .{ .shadows = false, .motion = true, .viewport = .{ size, size } });
    const list = [_]gpu.Instance3d{.{ .mesh = try floorMesh(rig) }};
    const texels: [16][4]u8 = @splat(.{ 166, 0, 0, 255 });
    const texture = try rig.drawer.loadRgba(std.mem.asBytes(&texels), 4, 4, 16);
    for ([_]bool{ false, true }) |use_field| {
        var fog = solidFog();
        if (use_field) {
            fog.field = .{ .texture = texture, .rect = .{ -1.5, -1.5, 1.5, 1.5 } };
        } else {
            fog.carvers[0] = .{ .x = 0, .z = 0, .radius = 1.5, .strength = 0.65 };
            fog.carver_count = 1;
        }
        const height_only = try shoot(rig, floorScene(topDown(), &list, fog));
        fog.carve_density_power = Fog.denseBank().carve_density_power;
        const thinned = try shoot(rig, floorScene(topDown(), &list, fog));
        const centre = size / 2;
        try testing.expect(@as(u32, at(&thinned, centre, centre)[1]) + 40 < at(&height_only, centre, centre)[1]);
        try testing.expectEqual(at(&height_only, centre + 45, centre), at(&thinned, centre + 45, centre));
    }
}

test "detail flow translates billows in the direction of a uniform field" {
    const rig = try Rig.init(testing.allocator);
    defer rig.deinit(testing.allocator);
    try rig.fx.prepare(&rig.drawer, .{ .shadows = false, .detail = true, .motion = true, .viewport = .{ size, size } });
    const list = [_]gpu.Instance3d{.{ .mesh = try floorMesh(rig) }};
    var cam = g3.Camera.ortho(8, 1, 0.1, 100, .metal);
    cam.lookAt(Vec3.init(0, 9, 0), Vec3.zero, Vec3.init(0, 0, -1));
    var fog = solidFog();
    fog.density = 1;
    fog.hill_scale = 0.001;
    fog.coverage_scale = 0.001;
    fog.billow_strength = 1;
    fog.flow = 1;
    fog.flow_period = 2;
    fog.flow_max = 6;
    fog.time = 1; // Phase a has age 0.5 and weight 1, a single translation of about 1.2 m.
    fog.field = .{ .texture = try flowTexture(rig, 4, 0), .rect = .{ -50, -50, 50, 50 } };
    const held = try shoot(rig, floorScene(cam, &list, fog));
    fog.detail_flow = true;
    const advected = try shoot(rig, floorScene(cam, &list, fog));
    const shift = phaseShift(&held, &advected);
    std.debug.print("uniform field billow phase shift: {any} pixels\n", .{shift});
    try testing.expect(shift[0] >= 12 and shift[0] <= 24 and @abs(shift[1]) <= 4);
}

test "detail flow carries the atlas in the velocity of a spinning field burst" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    try rig.fx.prepare(&rig.drawer, .{ .shadows = false, .detail = true, .motion = true, .viewport = .{ size, size } });
    const list = [_]gpu.Instance3d{.{ .mesh = try floorMesh(rig) }};
    var field = try sim_field.Field.init(a, &rig.drawer, .{ .size = 12, .resolution = 96, .params = .denseBank() });
    defer {
        rig.drawer.wait() catch {};
        field.deinit();
    }
    var clockwise: Shot = undefined;
    for ([_]f32{ 0.95, -0.95 }) |spin| {
        field.reset();
        // The burst lasts 0.23 s. Compare at 1.20 s, with no further impulse.
        for (0..72) |i| {
            field.begin(.{ 0, 0 }, 1.0 / 60.0);
            if (i == 0) field.burst(.{ .radius = 0.3, .reach = 0.55, .life = 0.23, .width = 0.27, .spin = spin, .pile = 0.45, .center = .{ 0, 0 } });
            _ = try rig.drawer.render(rig.target, .{ .layers = &.{field.layer()} });
        }
        var fog: Fog = .denseBank();
        fog.time = 0.6;
        fog.field = .{ .texture = field.texture(), .rect = field.rect() };
        const both = try shoot(rig, floorScene(topDown(), &list, fog));
        if (spin > 0) clockwise = both else try testing.expect(!sameShot(&clockwise, &both));
        for ([_]bool{ true, false }) |billows| {
            var detail_only = fog;
            if (billows) {
                detail_only.edge_erosion = 0;
                detail_only.wisps = 0;
            } else {
                detail_only.billow_strength = 0;
                detail_only.self_shading = 0;
                // Keep the edge in the visible opacity range when the billows are absent.
                detail_only.coverage_softness = 1;
                detail_only.density = 1.2;
                detail_only.lighting = 0;
            }
            const advected = try shoot(rig, floorScene(topDown(), &list, detail_only));
            detail_only.detail_flow = false;
            const held = try shoot(rig, floorScene(topDown(), &list, detail_only));
            var changed: usize = 0;
            for (0..size * size) |i| {
                if (@abs(@as(i32, advected[i * 4 + 1]) - held[i * 4 + 1]) >= 2) changed += 1;
            }
            std.debug.print("dense burst {s} after 0.97s (spin {d:.2}): {d} pixels differ by at least two levels\n", .{ if (billows) "billows" else "ribbons", spin, changed });
            try testing.expect(changed > 40);
        }
        fog.flow = 0;
        const off = try shoot(rig, floorScene(topDown(), &list, fog));
        fog.detail_flow = false;
        try testing.expect(sameShot(&off, &try shoot(rig, floorScene(topDown(), &list, fog))));
    }
}

test "flow advects the fog along the field's velocity: pixels change with the gain, not at 0, not without a field or velocity" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const list = [_]gpu.Instance3d{.{ .mesh = try floorMesh(rig) }};
    const cam = topDown();
    const moving = try flowTexture(rig, 160, 100);
    const still = try flowTexture(rig, 0, 0);
    // A thin fog, so the hills show in the opacity (a saturated one would hide any shift).
    var f = white_fog;
    f.fog_height = 1;
    f.density = 3;
    f.coverage_softness = 0.01;
    f.time = 5;
    f.field = .{ .texture = moving, .rect = .{ -50, -50, 50, 50 } };
    const off = try shoot(rig, floorScene(cam, &list, f));
    try testing.expectEqual(@as(u32, 0), rig.fx.stats(&rig.drawer).fx_scenes);
    var on = f;
    on.flow = 1;
    const flowing = try shoot(rig, floorScene(cam, &list, on));
    try testing.expectEqual(@as(u32, 1), rig.fx.stats(&rig.drawer).fx_scenes);
    try testing.expect(!sameShot(&off, &flowing));
    // Deterministic: the same clock, the same pixels; another clock, another picture.
    const again = try shoot(rig, floorScene(cam, &list, on));
    try testing.expect(sameShot(&flowing, &again));
    var later = on;
    later.time = 5.4;
    try testing.expect(!sameShot(&flowing, &try shoot(rig, floorScene(cam, &list, later))));
    // A gain of 0 is the plain fog's bytes (the same as before the feature); so is no field, and a field with no velocity.
    var zero = on;
    zero.flow = 0;
    try testing.expect(sameShot(&off, &try shoot(rig, floorScene(cam, &list, zero))));
    var no_field = on;
    no_field.field = null;
    var plain_no_field = f;
    plain_no_field.field = null;
    const nf = try shoot(rig, floorScene(cam, &list, no_field));
    try testing.expectEqual(@as(u32, 0), rig.fx.stats(&rig.drawer).fx_scenes);
    try testing.expect(sameShot(&nf, &try shoot(rig, floorScene(cam, &list, plain_no_field))));
    var calm = on;
    calm.field = .{ .texture = still, .rect = .{ -50, -50, 50, 50 } };
    var calm_off = calm;
    calm_off.flow = 0;
    const calm_shot = try shoot(rig, floorScene(cam, &list, calm));
    try testing.expectEqual(@as(u32, 1), rig.fx.stats(&rig.drawer).fx_scenes); // the FX variant draws, and leaves the picture alone
    try testing.expect(sameShot(&calm_shot, &try shoot(rig, floorScene(cam, &list, calm_off))));
    // The displacement is compressed: a huge gain moves the noise no further than flow_max, so it is the same picture as a modest gain
    // that already saturates, up to a few levels.
    var strong = on;
    strong.flow = 16;
    strong.flow_max = 0.05;
    var weaker = strong;
    weaker.flow = 8;
    const s1 = try shoot(rig, floorScene(cam, &list, strong));
    const s2 = try shoot(rig, floorScene(cam, &list, weaker));
    var worst: u32 = 0;
    var i: usize = 0;
    while (i < s1.len) : (i += 4) worst = @max(worst, @abs(@as(i32, s1[i + 1]) - @as(i32, s2[i + 1])));
    try testing.expect(worst < 40);
}

test "flow fades to rest at the field edge and reaches full strength inside" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const list = [_]gpu.Instance3d{.{ .mesh = try floorMesh(rig) }};
    const cam = topDown();
    var fog = white_fog;
    fog.density = 3;
    fog.radius = 8;
    fog.hill_scale = 0.2;
    fog.coverage_cutoff = 0;
    fog.time = 5;
    // Hold the pipeline constant and compare against zero velocity.
    fog.flow = 0.35;
    fog.field = .{ .texture = try flowTexture(rig, 0, 0), .rect = .{ 0, -15, 30, 15 } };
    const still = try shoot(rig, floorScene(cam, &list, fog));
    fog.field.?.texture = try flowTexture(rig, 160, 100);
    const edge = try shoot(rig, floorScene(cam, &list, fog));
    fog.field.?.rect = .{ -15, -15, 15, 15 };
    const full = try shoot(rig, floorScene(cam, &list, fog));

    var outside: u32 = 0;
    var near_edge: u32 = 0;
    var full_near_edge: u32 = 0;
    var inside: u32 = 0;
    var full_inside: u32 = 0;
    for (16..size - 16) |y| {
        // Keep the outside samples beyond the fog-depth shader's neighbouring taps.
        for (size / 2 - 12..size / 2 - 8) |x| {
            outside += @abs(@as(i32, at(&edge, x, y)[1]) - at(&still, x, y)[1]);
        }
        for (size / 2..size / 2 + 4) |x| {
            const rest: i32 = at(&still, x, y)[1];
            near_edge += @abs(@as(i32, at(&edge, x, y)[1]) - rest);
            full_near_edge += @abs(@as(i32, at(&full, x, y)[1]) - rest);
        }
        for (size - 12..size - 6) |x| {
            inside += @abs(@as(i32, at(&edge, x, y)[1]) - at(&full, x, y)[1]);
            full_inside += @abs(@as(i32, at(&full, x, y)[1]) - at(&still, x, y)[1]);
        }
    }
    errdefer std.debug.print("flow edge readback: outside {d}, edge {d}/{d}, inside residual {d}/{d}\n", .{
        outside, near_edge, full_near_edge, inside, full_inside,
    });
    try testing.expectEqual(@as(u32, 0), outside);
    try testing.expect(full_near_edge > 100 and near_edge * 4 < full_near_edge);
    try testing.expect(full_inside > 100 and inside * 20 < full_inside);
}

test "an injected crowd buffer failure keeps regular field stamps and fog working" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const list = [_]gpu.Instance3d{.{ .mesh = try floorMesh(rig) }};
    const cam = topDown();
    const undisturbed = try shoot(rig, floorScene(cam, &list, solidFog()));
    var plain = try sim_field.Field.init(a, &rig.drawer, .{});
    defer plain.deinit();
    var failed = failed: {
        gpu.Health.quiet = true;
        defer gpu.Health.quiet = false;
        gpu.Health.inject_buffer_failures = 1;
        defer gpu.Health.inject_buffer_failures = 0;
        var f = try sim_field.Field.init(a, &rig.drawer, .{ .crowd_capacity = 4 });
        errdefer {
            rig.drawer.wait() catch {};
            f.deinit();
        }
        try testing.expectEqual(@as(u32, 0), gpu.Health.inject_buffer_failures);
        break :failed f;
    };
    defer failed.deinit();
    defer rig.drawer.wait() catch {};
    try testing.expect(!failed.stats().crowd_enabled);
    try testing.expectEqual(@as(u64, 1), failed.stats().crowd_failed);

    var plain_shot: Shot = undefined;
    for ([_]*sim_field.Field{ &plain, &failed }, 0..) |f, i| {
        for (0..8) |_| {
            f.begin(.{ 0, 0 }, @as(f32, 1.0 / 60.0));
            f.disc(.{ .center = .{ 0, 0 }, .radius = 1.5 });
            if (i == 1) f.crowd(&.{.{ 2, 0 }}, 0.5, 1);
            var fog = solidFog();
            fog.field = .{ .texture = f.texture(), .rect = f.rect() };
            const layers = [_]gpu.Layer{ f.layer(), .{ .scene3d = floorScene(cam, &list, fog) } };
            _ = try rig.drawer.render(rig.target, .{ .layers = &layers });
        }
        try rig.drawer.wait();
        try rig.target.readRgba(&rig.pixels);
        if (i == 0) plain_shot = rig.pixels;
    }
    const mid = size / 2;
    try testing.expect(lift(&undisturbed, &plain_shot, mid - 8, mid - 8, mid + 8, mid + 8) > 0);
    try testing.expect(sameShot(&plain_shot, &rig.pixels));
    try testing.expectEqual(@as(u64, 8), failed.stats().steps);
    try testing.expectEqual(@as(u32, 0), failed.stats().crowd_points);
    try testing.expectEqual(@as(u32, 1), failed.stats().crowd_dropped);
}

test "the FX pipelines warmed by the hint create nothing mid-frame, and allocate nothing once warm" {
    var device = try base.gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var counter = std.testing.FailingAllocator.init(testing.allocator, .{});
    var drawer = try gpu.Drawer.init(counter.allocator(), device, .{ .max_quads = 16 });
    defer drawer.deinit();
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    const floor_bytes = try host.shapes.plane(testing.allocator, 100, 1, blackMaterial(), &.{});
    defer testing.allocator.free(floor_bytes);
    const floor = try drawer.loadMesh(floor_bytes, null);
    var px: [4 * 4 * 4]u8 = undefined;
    for (0..16) |i| px[i * 4 ..][0..4].* = .{ 0, 160, 100, 255 };
    const tex = try drawer.loadRgba(&px, 4, 4, 16);
    var fx = env.GroundFogEffect.init(counter.allocator());
    defer fx.deinit();
    base.active = &fx;
    try drawer.prepare3d();
    try fx.prepare(&drawer, .{ .shadows = false, .viewport = .{ size, size }, .motion = true, .detail = true });
    const list = [_]gpu.Instance3d{.{ .mesh = floor }};
    const lamps = [_]gpu.Light3d{ lamp(0, 0.5, 0, 3, 2), lamp(1, 0.5, 1, 3, 2) };
    const counters = gpu.gpu_counters;
    {
        // (With the lights: the scene path's own light lists grow on their first frame too.)
        const bare = [_]gpu.Layer{.{ .scene3d = withLights(floorScene(grazing(), &list, null), &lamps) }};
        gpu.Guard.compose_open = true;
        defer gpu.Guard.compose_open = false;
        _ = try drawer.render(target, .{ .layers = &bare });
    }
    for (0..16) |t| {
        const x: f32 = @floatFromInt(t);
        var fog = white_fog;
        fog.time = x * 0.3;
        fog.field = .{ .texture = tex, .rect = .{ -5, -5, 5, 5 } };
        fog.flow = if (t % 2 == 0) 1 else 0;
        fog.light_glow = if (t % 3 == 0) 1 else 0;
        fog.light_diffuse = if (t % 4 == 0) 1 else 0;
        fog.billow_strength = 0.5;
        fog.wisps = 0.4;
        fog.alpha_dither = 1;
        fog.idle_morph = if (t >= 8) 0.46 else 0;
        fog.detail_flow = t >= 8;
        const scene = withLights(floorScene(grazing(), &list, fog), &lamps);
        const layers = [_]gpu.Layer{.{ .scene3d = scene }};
        if (t == 8) try drawer.wait();
        const allocations = counter.allocations;
        const resizes = counter.resize_index;
        const before = counters.*;
        {
            gpu.Guard.compose_open = true;
            defer gpu.Guard.compose_open = false;
            _ = try drawer.render(target, .{ .layers = &layers });
        }
        try testing.expectEqual(allocations, counter.allocations);
        try testing.expectEqual(resizes, counter.resize_index);
        try testing.expectEqual(@as(u64, 0), counters.violations - before.violations);
        try testing.expectEqual(before.textures_created, counters.textures_created);
    }
    try drawer.wait();
}

test "the shaft variant is prewarmed in announced slots and its first draw creates nothing" {
    var counter = testing.FailingAllocator.init(testing.allocator, .{});
    const a = counter.allocator();
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const mesh = try floorMesh(rig);
    const list = [_]gpu.Instance3d{.{ .mesh = mesh }};
    var lights = [_]gpu.Light3d{lamp(0, 0.6, 0, 8, 2)};
    lights[0].shadow = true;
    const shadows: gpu.Shadows3d = .{ .spots = 0, .points = 1, .light_resolution = 128 };
    try rig.drawer.prepareLights(.{ .shadows = shadows });
    try rig.fx.prepare(&rig.drawer, .{ .shadows = false, .shafts = true, .viewport = .{ size, size }, .resolutions = &.{32} });
    try rig.fx.listenFormats();
    const swap = gpu.hook.slot_swapchain;
    const bgra: sdl.SDL_GPUTextureFormat = sdl.SDL_GPU_TEXTUREFORMAT_B8G8R8A8_UNORM;
    try testing.expectEqual(@as(u32, 3), rig.fx.pipelineCount());
    try rig.drawer.warm(.{ .target = rig.target, .swapchain_format = bgra });
    try rig.drawer.wait();
    try testing.expectEqual(bgra, rig.fx.sets[swap].format);
    try testing.expectEqual(@as(u32, 6), rig.fx.pipelineCount());
    const offscreen_pipes = rig.fx.sets[gpu.hook.slot_rgba8].pipes;
    const swap_pipes = rig.fx.sets[swap].pipes;
    var fog = solidFog();
    fog.resolution = 32;
    fog.shadows = false;
    fog.light_glow = 1;
    var scene = withLights(floorScene(grazing(), &list, fog), &lights);
    scene.shadows = shadows;
    // Warm the renderer's lit buffers and the fog payload arena before taking allocation snapshots.
    for (0..4) |_| _ = try shoot(rig, scene);
    const before = gpu.gpu_counters.*;
    fogOf(&scene).light_shadows = 2;
    for (0..8) |_| {
        _ = try shoot(rig, scene);
        const st = rig.fx.stats(&rig.drawer);
        try testing.expectEqual(@as(u32, 1), st.shaft_scenes);
        try testing.expectEqual(@as(u32, 1), st.shadow_lights_selected);
        try testing.expectEqual(offscreen_pipes, rig.fx.sets[gpu.hook.slot_rgba8].pipes);
        try testing.expectEqual(swap_pipes, rig.fx.sets[swap].pipes);
        try testing.expectEqual(before.textures_created, gpu.gpu_counters.textures_created);
        try testing.expectEqual(before.buffers_created, gpu.gpu_counters.buffers_created);
        try testing.expectEqual(before.violations, gpu.gpu_counters.violations);
    }
    const allocations = counter.allocations;
    const resizes = counter.resize_index;
    for (0..8) |_| _ = try shoot(rig, scene);
    try testing.expectEqual(allocations, counter.allocations);
    try testing.expectEqual(resizes, counter.resize_index);

    try rig.fx.prepare(&rig.drawer, .{ .shadows = false, .shafts = true, .motion = true, .viewport = .{ size, size }, .resolutions = &.{32} });
    fogOf(&scene).idle_morph = 0.46;
    fogOf(&scene).density = 3;
    const motion_first = try shoot(rig, scene);
    fogOf(&scene).time += 1;
    const motion_later = try shoot(rig, scene);
    try testing.expect(!sameShot(&motion_first, &motion_later));
    try testing.expectEqual(@as(u32, 1), rig.fx.stats(&rig.drawer).shaft_scenes);
    try testing.expectEqual(@as(u32, 0), rig.fx.stats(&rig.drawer).fx_fallbacks);
}

test "a failed shafts pipeline falls back to the existing FX lighting" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const mesh = try floorMesh(rig);
    const list = [_]gpu.Instance3d{.{ .mesh = mesh }};
    var lights = [_]gpu.Light3d{lamp(0, 0.6, 0, 8, 2)};
    lights[0].shadow = true;
    var fog = solidFog();
    fog.shadows = false;
    fog.light_glow = 1;
    var scene = withLights(floorScene(grazing(), &list, fog), &lights);
    scene.shadows = .{ .spots = 0, .points = 1, .light_resolution = 128 };
    var hint: env.GroundFogHint = .{ .shadows = false, .fx = true, .viewport = .{ size, size } };
    try rig.fx.prepare(&rig.drawer, hint);
    const legacy = try shoot(rig, scene);

    rig.fx.inject_fx_failures = 1;
    hint.shafts = true;
    try rig.fx.prepare(&rig.drawer, hint);
    try testing.expectEqual(@as(u32, 1), rig.fx.stats(&rig.drawer).fx_prepare_failures);
    fogOf(&scene).light_shadows = 1;
    const fallback = try shoot(rig, scene);
    try testing.expect(sameShot(&legacy, &fallback));
    const st = rig.fx.stats(&rig.drawer);
    try testing.expectEqual(@as(u32, 1), st.fx_fallbacks);
    try testing.expectEqual(@as(u32, 1), st.fx_scenes);
    try testing.expectEqual(@as(u32, 0), st.shaft_scenes);
}

test "shafts draw only with selected local shadows or sun cascades" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const mesh = try floorMesh(rig);
    const list = [_]gpu.Instance3d{.{ .mesh = mesh }};
    const lights = [_]gpu.Light3d{lamp(0, 0.6, 0, 8, 2)};
    var scene = withLights(floorScene(grazing(), &list, solidFog()), &lights);
    scene.lighting.sun = .{ .direction = .{ 0, -1, -1 } };
    const legacy = try shoot(rig, scene);
    fogOf(&scene).light_shadows = 2;
    const no_shadows = try shoot(rig, scene);
    try testing.expect(sameShot(&legacy, &no_shadows));
    const no_shadow_stats = rig.fx.stats(&rig.drawer);
    try testing.expectEqual(@as(u32, 0), no_shadow_stats.shaft_scenes);
    try testing.expectEqual(@as(u32, 0), no_shadow_stats.fx_scenes);
    try testing.expectEqual(@as(u32, 0), no_shadow_stats.fx_fallbacks);

    scene.shadows = .{ .cascades = 2, .spots = 0, .points = 0, .sun_resolution = 128 };
    _ = try shoot(rig, scene);
    const sun_stats = rig.fx.stats(&rig.drawer);
    try testing.expectEqual(@as(u32, 1), sun_stats.shaft_scenes);
    try testing.expectEqual(@as(u32, 0), sun_stats.shadow_lights_selected);
}

