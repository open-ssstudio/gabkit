//! Classic distance fog (docs/3d.md "Distance fog"): the CPU half (the factor curves, the sanitised inputs) and the GPU pixels
//! (lavapipe in CI): the fog colour on every kind of draw, depth against radial distance, per-vertex against per-pixel, a UI
//! 3D view, two scenes in a frame, the seamless horizon through HDR, the tonemap and pixel-art mode, the volumetric fog under
//! it, and the off path's (no new pipeline, same pixels) and the steady state's guarantees.
//! Surfaces are black under a flat white ambient unless a test says otherwise, so a fogged pixel is the fog alone.
const std = @import("std");
const host = @import("../root.zig");
const gpu = host.gpu;
const sdl = host.sdl;
const g3 = host.scene3d;
const Vec3 = g3.Vec3;
const Mat4 = g3.Mat4;
const base = @import("scene3d.zig");
const fixture = @import("anim_fixture.zig");
const Rig = base.Rig;
const size = base.size;

const testing = std.testing;

const grey: host.ui.draw.Color = .{ .r = 60, .g = 60, .b = 60, .a = 255 };
const bright: gpu.Lighting3d = .{ .sun = null, .ambient = .{ .flat = .{ 1, 1, 1 } } };
const dark: gpu.Lighting3d = .{ .sun = null, .ambient = .{ .flat = .{ 0, 0, 0 } } };
const Fog = gpu.DistanceFog3d;
const Shot = [size * size * 4]u8;

fn lookCamera(eye: Vec3, target: Vec3, fov: f32) g3.Camera {
    var cam = g3.Camera.perspective(fov, 1.0, 0.1, 200, .metal);
    cam.lookAt(eye, target, Vec3.unit_y);
    return cam;
}

fn blackMesh(rig: *Rig, material: host.shapes.MaterialIn) !gpu.MeshId {
    var m = material;
    m.base_color[0] = 0;
    m.base_color[1] = 0;
    m.base_color[2] = 0;
    m.metallic = 0;
    m.roughness = 1;
    const bytes = try host.shapes.cube(testing.allocator, 1, m, &.{});
    defer testing.allocator.free(bytes);
    return rig.drawer.loadMesh(bytes, null);
}

fn box(mesh: gpu.MeshId, c: Vec3, s: Vec3) gpu.Instance3d {
    return .{ .mesh = mesh, .world = Mat4.fromTrs(.{ .translation = c, .scale = s }) };
}

fn shoot(rig: *Rig, scene: gpu.Scene3d) !Shot {
    const layers = [_]gpu.Layer{.{ .scene3d = scene }};
    try rig.render(.{ .layers = &layers });
    return rig.pixels;
}

fn at(shot: *const Shot, x: usize, y: usize) [3]u8 {
    return shot[(y * size + x) * 4 ..][0..3].*;
}

fn near(a: [3]u8, b: [3]u8, tol: u8) bool {
    for (a, b) |x, y| if (@abs(@as(i16, x) - @as(i16, y)) > tol) return false;
    return true;
}

fn expectNear(got: [3]u8, want: [3]u8, tol: u8) !void {
    if (!near(got, want, tol)) {
        std.debug.print("pixel {any}, wanted {any} within {}\n", .{ got, want, tol });
        return error.TestUnexpectedResult;
    }
}

fn byte(v: f32) u8 {
    return @intFromFloat(@round(std.math.clamp(v, 0, 1) * 255));
}

/// The 8-bit sRGB pixel a fully fogged fragment of `fog` is on the rig's target.
fn pixelOf(fog: Fog) [3]u8 {
    const e = fog.encoded(false, .srgb);
    return .{ byte(e[0]), byte(e[1]), byte(e[2]) };
}

/// Fogs a camera-facing wall of black at `distance` (linear, one more white-in-fog), in `fog`.
fn wall(rig: *Rig, mesh: gpu.MeshId, z: f32, fog: ?Fog, camera: g3.Camera) !Shot {
    const list = [_]gpu.Instance3d{box(mesh, Vec3.init(0, 0, z), Vec3.init(400, 400, 0.1))};
    return shoot(rig, .{ .camera = camera, .clear = .{ .color_depth = grey }, .lighting = dark, .instances = &list, .distance_fog = fog });
}

// -- The CPU half --------------------------------------------------------------------------------------------------------

test "the factor is 0 before start and max_opacity at and after end, for every curve" {
    for ([3]gpu.DistanceFogCurve3d{ .linear, .exp, .exp2 }) |curve| {
        const fog: Fog = .{ .start = 20, .end = 80, .curve = curve, .density = 1, .max_opacity = 0.8 };
        try testing.expectEqual(@as(f32, 0), fog.factor(0));
        try testing.expectEqual(@as(f32, 0), fog.factor(20));
        try testing.expectEqual(@as(f32, 0.8), fog.factor(80));
        try testing.expectEqual(@as(f32, 0.8), fog.factor(5000));
        var last: f32 = 0;
        var d: f32 = 20;
        while (d <= 80) : (d += 1) {
            const f = fog.factor(d);
            try testing.expect(f >= last - 1e-6 and f <= 0.8 + 1e-6);
            last = f;
        }
        // The exp curves bend: the exp one is above the line at the middle, the exp2 one below it.
        const mid = fog.factor(50);
        switch (curve) {
            .linear => try testing.expectApproxEqAbs(@as(f32, 0.4), mid, 1e-5),
            .exp => try testing.expect(mid > 0.4),
            .exp2 => try testing.expect(mid < 0.4),
        }
    }
}

test "distance fog inputs are sanitised: nothing non-finite or inverted reaches the shader" {
    const nan = std.math.nan(f32);
    const inf = std.math.inf(f32);
    const bad: Fog = .{ .color = .{ nan, inf, -3 }, .start = nan, .end = -5, .density = nan, .max_opacity = inf };
    const s = bad.sanitized();
    for (s.color) |c| try testing.expect(std.math.isFinite(c) and c >= 0);
    try testing.expect(std.math.isFinite(s.start) and s.start >= 0);
    try testing.expect(std.math.isFinite(s.end) and s.end > s.start);
    try testing.expect(std.math.isFinite(s.density) and s.density > 0);
    try testing.expect(s.max_opacity >= 0 and s.max_opacity <= 1);
    const inverted: Fog = .{ .start = 50, .end = 10 };
    try testing.expect(inverted.sanitized().end > inverted.sanitized().start);
    const over: Fog = .{ .max_opacity = 7 };
    try testing.expectEqual(@as(f32, 1), over.sanitized().max_opacity);
    try testing.expect(std.math.isFinite(bad.factor(10)));
    // A start so large that start + 0.001 is start in f32, with an inverted end: the ramp still has a finite reciprocal.
    const huge: Fog = .{ .start = 1e6, .end = 0 };
    const h = huge.sanitized();
    try testing.expect(h.end > h.start);
    try testing.expect(std.math.isFinite(1 / (h.end - h.start)));
    try testing.expect(std.math.isFinite(huge.factor(1e6)) and std.math.isFinite(huge.factor(2e6)));
    const big: Fog = .{ .start = 40000, .end = 100 };
    try testing.expect(std.math.isFinite(1 / (big.sanitized().end - big.sanitized().start)));
}

// -- The pixels ------------------------------------------------------------------------------------------------------

test "a wall's pixel is the fog colour at the CPU factor, for every curve" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const mesh = try blackMesh(rig, .{});
    const cam = lookCamera(Vec3.zero, Vec3.init(0, 0, -1), 0.9);
    // Off: the black wall.
    const off = try wall(rig, mesh, -15, null, cam);
    try expectNear(at(&off, 64, 64), .{ 0, 0, 0 }, 1);
    for ([3]gpu.DistanceFogCurve3d{ .linear, .exp, .exp2 }) |curve| {
        var fog: Fog = .{ .color = .{ 1, 1, 1 }, .start = 5, .end = 25, .curve = curve, .density = 3, .distance = .depth };
        const shot = try wall(rig, mesh, -15, fog, cam);
        // The wall at 15 m depth, the centre pixel: its radial distance is the same.
        const f = fog.factor(15);
        const want = pixelOf(.{ .color = .{ f, f, f } });
        try expectNear(at(&shot, 64, 64), want, 2);
        fog.max_opacity = 0.5;
        const half = try wall(rig, mesh, -40, fog, cam);
        try expectNear(at(&half, 64, 64), pixelOf(.{ .color = .{ 0.5, 0.5, 0.5 } }), 2);
    }
    try testing.expectEqual(@as(u32, 1), rig.drawer.scene3dStats().distance_fog_scenes);
    // Fog off again: back to the off pixels.
    const again = try wall(rig, mesh, -15, null, cam);
    try testing.expectEqualSlices(u8, &off, &again);
    try testing.expectEqual(@as(u32, 0), rig.drawer.scene3dStats().distance_fog_scenes);
}

test "depth and radial distance differ at the screen edge, and agree on the axis" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const mesh = try blackMesh(rig, .{});
    const cam = lookCamera(Vec3.zero, Vec3.init(0, 0, -1), 1.6);
    var fog: Fog = .{ .color = .{ 1, 1, 1 }, .start = 5, .end = 60, .distance = .depth };
    const depth = try wall(rig, mesh, -20, fog, cam);
    fog.distance = .radial;
    const radial = try wall(rig, mesh, -20, fog, cam);
    try expectNear(at(&depth, 64, 64), at(&radial, 64, 64), 2);
    const edge_depth = at(&depth, 3, 64)[0];
    const edge_radial = at(&radial, 3, 64)[0];
    try testing.expect(edge_radial > edge_depth + 20);
    // The depth fog is the same all along the wall (a planar distance).
    try expectNear(at(&depth, 3, 64), at(&depth, 64, 64), 2);
}

test "around_point: the amount is the flat distance from the point, and the height and the camera do not count" {
    const fog: Fog = .{ .start = 5, .end = 8, .distance = .around_point, .point = .{ 10, 99, -4 } };
    try testing.expectEqual(@as(f32, 0), fog.amountAt(.{ 10, 0, -4 }));
    try testing.expectEqual(@as(f32, 0), fog.amountAt(.{ 14, -30, -1 }));
    try testing.expectEqual(@as(f32, 1), fog.amountAt(.{ 10, 0, 4 }));
    try testing.expectApproxEqAbs(fog.factor(6.5), fog.amountAt(.{ 10 + 6.5, 7, -4 }), 1e-6);
    // The other metrics need the camera: no amount on the CPU. A non-finite point is the origin.
    var radial = fog;
    radial.distance = .radial;
    try testing.expectEqual(@as(f32, 0), radial.amountAt(.{ 50, 0, 50 }));
    var bad = fog;
    bad.point = .{ std.math.nan(f32), 0, std.math.inf(f32) };
    try testing.expect(std.math.isFinite(bad.amountAt(.{ 1, 0, 1 })));
}

test "around_point: clear inside the radius, fogged outside, and the circle follows a moving point" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const bytes = try host.shapes.plane(a, 400, 1, .{ .base_color = .{ 0, 0, 0, 1 }, .metallic = 0, .roughness = 1 }, &.{});
    defer a.free(bytes);
    const ground = try rig.drawer.loadMesh(bytes, null);
    const list = [_]gpu.Instance3d{.{ .mesh = ground }};
    // The horde game's view: orthographic, 35 degrees down, 45 around, so the radial and the depth metrics could not make a circle.
    var cam = g3.Camera.ortho(40, 1.0, 1, 400, .metal);
    const pitch: f32 = 35.0 * std.math.pi / 180.0;
    const yaw: f32 = 45.0 * std.math.pi / 180.0;
    cam.lookAt(Vec3.init(@cos(pitch) * @sin(yaw), @sin(pitch), @cos(pitch) * @cos(yaw)).scale(120), Vec3.zero, Vec3.unit_y);
    const vp: g3.Viewport = .{ .width = size, .height = size };
    const near_a = Vec3.init(0, 0, 0);
    const mid_a = Vec3.init(6.5, 0, 0);
    const far_a = Vec3.init(-12, 0, 0);
    const far_b = Vec3.init(12, 0, 0);
    var fog: Fog = .{ .color = .{ 1, 1, 1 }, .start = 5, .end = 8, .distance = .around_point, .point = .{ 0, 0, 0 } };
    const px = struct {
        fn of(shot: *const Shot, c: g3.Camera, p: Vec3, viewport: g3.Viewport) [3]u8 {
            const q = c.project(p, viewport).?;
            return at(shot, @intFromFloat(q.x), @intFromFloat(q.y));
        }
    };
    const frame = struct {
        fn go(r: *Rig, c: g3.Camera, l: []const gpu.Instance3d, f: Fog) !Shot {
            return shoot(r, .{ .camera = c, .clear = .{ .color_depth = grey }, .lighting = dark, .instances = l, .distance_fog = f });
        }
    };
    const first = try frame.go(rig, cam, &list, fog);
    try expectNear(px.of(&first, cam, near_a, vp), .{ 0, 0, 0 }, 1);
    try expectNear(px.of(&first, cam, far_a, vp), pixelOf(.{ .color = .{ 1, 1, 1 } }), 1);
    try expectNear(px.of(&first, cam, far_b, vp), pixelOf(.{ .color = .{ 1, 1, 1 } }), 1);
    // In the ramp the pixel is the CPU amount.
    const f = fog.amountAt(.{ mid_a.x, 0, mid_a.z });
    try testing.expect(f > 0.2 and f < 0.8);
    try expectNear(px.of(&first, cam, mid_a, vp), pixelOf(.{ .color = .{ f, f, f } }), 3);
    // The hero walks to (12, 0, 0): the clear circle goes with it, the old place is fogged.
    fog.point = .{ far_b.x, 3, far_b.z };
    const moved = try frame.go(rig, cam, &list, fog);
    try expectNear(px.of(&moved, cam, far_b, vp), .{ 0, 0, 0 }, 1);
    try expectNear(px.of(&moved, cam, near_a, vp), pixelOf(.{ .color = .{ 1, 1, 1 } }), 1);
    // A perspective camera gives the same circle: the metric does not use the eye.
    const persp = lookCamera(Vec3.init(30, 25, 30), Vec3.zero, 0.8);
    fog.point = .{ 0, 0, 0 };
    const p_shot = try frame.go(rig, persp, &list, fog);
    try expectNear(px.of(&p_shot, persp, near_a, vp), .{ 0, 0, 0 }, 1);
    try expectNear(px.of(&p_shot, persp, far_b, vp), pixelOf(.{ .color = .{ 1, 1, 1 } }), 1);
}

test "per-vertex fog differs from per-pixel on a large quad" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const bytes = try host.shapes.plane(a, 400, 1, .{ .base_color = .{ 0, 0, 0, 1 }, .metallic = 0, .roughness = 1 }, &.{});
    defer a.free(bytes);
    const ground = try rig.drawer.loadMesh(bytes, null);
    const list = [_]gpu.Instance3d{.{ .mesh = ground }};
    const cam = lookCamera(Vec3.init(0, 2, 0), Vec3.init(0, 0.2, -10), 1.0);
    var fog: Fog = .{ .color = .{ 1, 1, 1 }, .start = 10, .end = 120, .distance = .radial };
    const scene: gpu.Scene3d = .{ .camera = cam, .clear = .{ .color_depth = grey }, .lighting = dark, .instances = &list };
    var s = scene;
    s.distance_fog = fog;
    const per_pixel = try shoot(rig, s);
    fog.per_vertex = true;
    s.distance_fog = fog;
    const per_vertex = try shoot(rig, s);
    var differing: usize = 0;
    var covered: usize = 0;
    for (0..size) |y| {
        const p = at(&per_pixel, 64, y);
        if (!near(p, .{ 60, 60, 60 }, 0)) covered += 1;
        if (!near(p, at(&per_vertex, 64, y), 6)) differing += 1;
    }
    try testing.expect(covered > 20);
    try testing.expect(differing > 10);
    // Per-pixel fog grows steadily down the column towards the horizon; the per-vertex one is fogged by its four far corners.
    try testing.expect(at(&per_vertex, 64, size - 1)[0] > at(&per_pixel, 64, size - 1)[0]);
}

const strip_color = [4]f32{ 0.9, 0.6, 0.3, 1 };

fn stripCamera() g3.Camera {
    return lookCamera(Vec3.init(0, 0, 3.5), Vec3.zero, 0.9);
}

fn stripWorld() Mat4 {
    return Mat4.translation(Vec3.init(0, -1, 0));
}

/// Every pixel the unfogged `lit` shot draws is `want` in `fogged` (within `tol`); at least `min` such pixels.
fn allFogged(plain: *const Shot, fogged: *const Shot, want: [3]u8, tol: u8, min: usize) !void {
    var covered: usize = 0;
    var i: usize = 0;
    while (i < plain.len) : (i += 4) {
        if (near(plain[i..][0..3].*, .{ grey.r, grey.g, grey.b }, 0)) continue;
        covered += 1;
        try expectNear(fogged[i..][0..3].*, want, tol);
    }
    try testing.expect(covered >= min);
}

const full: Fog = .{ .color = .{ 0.1, 0.8, 0.2 }, .start = 0.01, .end = 0.02, .distance = .radial };

test "static, masked, blended and lit draws are fogged; blended keeps its alpha" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const cam = lookCamera(Vec3.init(0, 0, 5), Vec3.zero, 0.9);
    const want = pixelOf(full);
    const kinds = [_]host.shapes.MaterialIn{ .{}, .{ .alpha_mode = .mask, .alpha_cutoff = 0.5 }, .{ .alpha_mode = .blend, .base_color = .{ 0, 0, 0, 0.5 } } };
    for (kinds, 0..) |material, k| {
        const mesh = try blackMesh(rig, material);
        const list = [_]gpu.Instance3d{.{ .mesh = mesh, .world = Mat4.fromTrs(.{ .translation = Vec3.zero, .scale = Vec3.splat(2) }), .emissive = .{ 0.4, 0.4, 0.4 } }};
        var lamp = [_]gpu.Light3d{.{ .position = .{ 2, 2, 4 }, .range = 20, .intensity = 2 }};
        // Unlit (no dynamic light) and lit.
        for ([2]bool{ false, true }) |lit| {
            var scene: gpu.Scene3d = .{ .camera = cam, .clear = .{ .color_depth = grey }, .lighting = dark, .instances = &list };
            if (lit) scene.lights = &lamp;
            const plain = try shoot(rig, scene);
            scene.distance_fog = full;
            const fogged = try shoot(rig, scene);
            if (k == 2) {
                // Premultiplied over the grey background: the colour is fogged and the draw's alpha (a half) is kept.
                const mixed: [3]u8 = .{ @intCast((@as(u16, want[0]) + grey.r + 1) / 2), @intCast((@as(u16, want[1]) + grey.g + 1) / 2), @intCast((@as(u16, want[2]) + grey.b + 1) / 2) };
                try allFogged(&plain, &fogged, mixed, 4, 800);
            } else try allFogged(&plain, &fogged, want, 2, 800);
        }
    }
}

test "skinned and VAT draws are fogged" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const skinned_bytes = try fixture.skinnedBlob(a, false, strip_color);
    defer a.free(skinned_bytes);
    const skinned = try rig.drawer.loadMesh(skinned_bytes, null);
    const identity = Mat4.identity.m;
    const poses = [_]fixture.Pose{ fixture.pose(&.{ identity, fixture.bend(0, 0) }), fixture.pose(&.{ identity, fixture.bend(0.5, 0.2) }) };
    const vat_bytes = try fixture.vatBlob(a, skinned_bytes, &.{.{ .name = "bend", .fps = 2, .loop = true, .poses = &poses }});
    defer a.free(vat_bytes);
    const crowd = try rig.drawer.loadVat(skinned, vat_bytes);
    const pal = try fixture.palette(a, false, 0.9, 0.4);
    defer a.free(pal);
    const skin_list = [_]gpu.Instance3d{.{ .mesh = skinned, .world = stripWorld(), .skin = pal }};
    const vat_list = [_]gpu.VatInstance3d{.{ .vat = crowd, .world = stripWorld(), .clip = 0, .time = 0.25 }};
    const want = pixelOf(full);
    for ([2]bool{ false, true }) |vat| {
        var lamp = [_]gpu.Light3d{.{ .position = .{ 1, 1, 3 }, .range = 20, .intensity = 2 }};
        for ([2]bool{ false, true }) |lit| {
            var scene: gpu.Scene3d = .{ .camera = stripCamera(), .clear = .{ .color_depth = grey } };
            if (vat) scene.vat_instances = &vat_list else scene.instances = &skin_list;
            if (lit) scene.lights = &lamp;
            const plain = try shoot(rig, scene);
            scene.distance_fog = full;
            const fogged = try shoot(rig, scene);
            try allFogged(&plain, &fogged, want, 2, 800);
            // Per-vertex too: a fully fogged strip is as fogged.
            scene.distance_fog.?.per_vertex = true;
            const vertex = try shoot(rig, scene);
            try allFogged(&plain, &vertex, want, 2, 800);
        }
    }
}

test "billboards are fogged" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const white: [64]u8 = @splat(255);
    const tex = try rig.drawer.loadRgba(&white, 4, 4, 16);
    const cam = lookCamera(Vec3.init(0, 0, 5), Vec3.zero, 0.9);
    const want = pixelOf(full);
    for ([2]bool{ false, true }) |blend| {
        const bills = [_]gpu.Billboard3d{.{ .texture = tex, .src = .{ .x = 0, .y = 0, .w = 4, .h = 4 }, .position = .{ 0, 0, 0 }, .size = .{ 3, 3 }, .pivot = .{ 0.5, 0.5 }, .blend = blend }};
        var scene: gpu.Scene3d = .{ .camera = cam, .clear = .{ .color_depth = grey }, .lighting = dark, .billboards = &bills };
        const plain = try shoot(rig, scene);
        scene.distance_fog = full;
        const fogged = try shoot(rig, scene);
        try allFogged(&plain, &fogged, want, 2, 800);
        // Half the fog: between the sprite and the fog colour.
        scene.distance_fog = .{ .color = full.color, .start = 0.01, .end = 0.02, .max_opacity = 0.5 };
        const half = try shoot(rig, scene);
        const p = at(&plain, 64, 64);
        const h = at(&half, 64, 64);
        const f = at(&fogged, 64, 64);
        for (0..3) |c| {
            const lo = @as(i16, @min(p[c], f[c])) - 2;
            const hi = @as(i16, @max(p[c], f[c])) + 2;
            try testing.expect(h[c] >= lo and h[c] <= hi);
        }
        try testing.expect(!near(h, p, 8) and !near(h, f, 8));
    }
}

/// A fully fogged billboard (centre) against the `Clear.fog` pixel (corner) of the same scene.
fn expectBillboardSeamless(shot: *const Shot) !void {
    try expectNear(at(shot, 64, 64), at(shot, 4, 4), 1);
    try expectNear(at(shot, 50, 70), at(shot, 4, 4), 1);
}

test "a fully fogged billboard is the Clear.fog colour on every target and with per-vertex fog" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const white: [64]u8 = @splat(255);
    const tex = try rig.drawer.loadRgba(&white, 4, 4, 16);
    const cam = lookCamera(Vec3.init(0, 0, 5), Vec3.zero, 0.9);
    const fog: Fog = .{ .color = .{ 0.02, 0.3, 0.8 }, .start = 0.01, .end = 0.02 };
    // 8-bit sRGB and linear output first, then the HDR world once the post chain is on.
    for ([2]bool{ false, true }) |hdr| {
        if (hdr) try rig.drawer.enablePost(.{ .quality = .medium, .hdr = true });
        for ([2]bool{ false, true }) |blend| {
            const bills = [_]gpu.Billboard3d{.{ .texture = tex, .src = .{ .x = 0, .y = 0, .w = 4, .h = 4 }, .position = .{ 0, 0, 0 }, .size = .{ 3, 3 }, .pivot = .{ 0.5, 0.5 }, .blend = blend }};
            for ([2]bool{ false, true }) |per_vertex| {
                var f = fog;
                f.per_vertex = per_vertex;
                const scene: gpu.Scene3d = .{ .camera = cam, .clear = .fog, .lighting = dark, .billboards = &bills, .distance_fog = f };
                if (hdr) {
                    // The HDR world (gamma 2.2), through the post chain without a tonemap.
                    const layers = [_]gpu.Layer{ .post_world, .{ .scene3d = scene }, .{ .post = .{ .tonemap = .none } } };
                    try rig.renderComposed(.{ .layers = &layers, .clear = grey });
                    const shot = rig.pixels;
                    try expectBillboardSeamless(&shot);
                    continue;
                }
                const srgb = try shoot(rig, scene);
                try expectBillboardSeamless(&srgb);
                try expectNear(at(&srgb, 64, 64), pixelOf(f), 1);
                // Linear output: written raw.
                var lin_scene = scene;
                lin_scene.lighting.output = .linear;
                const lin = try shoot(rig, lin_scene);
                try expectBillboardSeamless(&lin);
                try expectNear(at(&lin, 64, 64), .{ byte(fog.color[0]), byte(fog.color[1]), byte(fog.color[2]) }, 1);
            }
        }
    }
}

test "a UI 3D view is fogged by its own scene's fog" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const mesh = try blackMesh(rig, .{});
    const list = [_]gpu.Instance3d{box(mesh, Vec3.init(0, 0, -6), Vec3.init(60, 60, 0.2))};
    const cam = lookCamera(Vec3.init(0, 2, 12), Vec3.init(0, 2, 0), 0.9);
    const Ctx = struct {
        list: []const gpu.Instance3d,
        cam: g3.Camera,
        fn scene(ctx: ?*anyopaque, w: u32, h: u32) gpu.Scene3d {
            _ = w;
            _ = h;
            const self: *const @This() = @ptrCast(@alignCast(ctx.?));
            return .{ .camera = self.cam, .clear = .fog, .lighting = dark, .instances = self.list, .distance_fog = full };
        }
    };
    var ctx: Ctx = .{ .list = &list, .cam = cam };
    try rig.drawer.setView3d(1, .{ .ctx = &ctx, .scene = Ctx.scene });
    const commands = [_]host.ui.draw.Command{.{ .view3d = .{ .id = 1, .dst = .{ .x = 0, .y = 0, .w = 64, .h = 64 } } }};
    const layers = [_]gpu.Layer{.{ .ui = .{ .commands = &commands } }};
    try rig.render(.{ .layers = &layers, .clear = grey });
    // The view shows the wall in the fog colour and, past it, the fogged clear: one colour; outside the view the frame's grey.
    try expectNear(rig.px(10, 10), pixelOf(full), 3);
    try expectNear(rig.px(50, 50), pixelOf(full), 3);
    try expectNear(rig.px(100, 100), .{ grey.r, grey.g, grey.b }, 0);
    try testing.expectEqual(@as(u32, 1), rig.drawer.scene3dStats().distance_fog_scenes);
}

test "two fogged scenes in one frame both fog, each in its own colour" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const mesh = try blackMesh(rig, .{});
    const list = [_]gpu.Instance3d{box(mesh, Vec3.init(0, 0, -6), Vec3.init(60, 60, 0.2))};
    const cam = lookCamera(Vec3.init(0, 0, 4), Vec3.init(0, 0, 0), 0.9);
    const one: Fog = .{ .color = .{ 1, 0.1, 0.1 }, .start = 0.01, .end = 0.02 };
    const two: Fog = .{ .color = .{ 0.1, 0.1, 1 }, .start = 0.01, .end = 0.02 };
    const left: g3.Viewport = .{ .x = 0, .y = 0, .width = size / 2, .height = size };
    const right: g3.Viewport = .{ .x = size / 2, .y = 0, .width = size / 2, .height = size };
    const layers = [_]gpu.Layer{
        .{ .scene3d = .{ .camera = cam, .viewport = left, .clear = .{ .color_depth = grey }, .lighting = dark, .instances = &list, .distance_fog = one } },
        .{ .scene3d = .{ .camera = cam, .viewport = right, .clear = .depth, .lighting = dark, .instances = &list, .distance_fog = two } },
    };
    try rig.render(.{ .layers = &layers });
    try testing.expectEqual(@as(u32, 2), rig.drawer.scene3dStats().distance_fog_scenes);
    try expectNear(rig.px(20, 64), pixelOf(one), 2);
    try expectNear(rig.px(100, 64), pixelOf(two), 2);
}

// -- The seamless horizon -------------------------------------------------------------------------------------------------

/// A black wall over the left half of the view, fully fogged, in front of a `Clear.fog` background: the two halves are one colour.
fn horizonScene(mesh: gpu.MeshId, list: *[1]gpu.Instance3d, fog: Fog) gpu.Scene3d {
    list.* = .{box(mesh, Vec3.init(-100, 0, -30), Vec3.init(200, 200, 0.1))};
    return .{ .camera = lookCamera(Vec3.zero, Vec3.init(0, 0, -1), 0.9), .clear = .fog, .lighting = dark, .instances = list, .distance_fog = fog };
}

fn expectSeamless(shot: *const Shot, tol: u8) !void {
    for ([_]usize{ 8, 40, 64, 90, 120 }) |y| {
        const wall_px = at(shot, 20, y);
        const sky_px = at(shot, 108, y);
        try expectNear(wall_px, sky_px, tol);
    }
}

test "fully fogged geometry and the Clear.fog background are one colour, 8-bit" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const mesh = try blackMesh(rig, .{});
    var list: [1]gpu.Instance3d = undefined;
    const fog: Fog = .{ .color = .{ 0.02, 0.3, 0.8 }, .start = 5, .end = 20 };
    const shot = try shoot(rig, horizonScene(mesh, &list, fog));
    try expectSeamless(&shot, 1);
    try expectNear(at(&shot, 108, 64), pixelOf(fog), 1);
    // A linear-output scene writes the colour raw, and the horizon is still seamless.
    var scene = horizonScene(mesh, &list, fog);
    scene.lighting.output = .linear;
    const raw = try shoot(rig, scene);
    try expectSeamless(&raw, 1);
    try expectNear(at(&raw, 108, 64), .{ byte(fog.color[0]), byte(fog.color[1]), byte(fog.color[2]) }, 1);
}

test "the horizon is seamless through HDR, the tonemap, the grade chain and pixel-art mode" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const mesh = try blackMesh(rig, .{});
    var list: [1]gpu.Instance3d = undefined;
    const fog: Fog = .{ .color = .{ 0.02, 0.3, 0.8 }, .start = 5, .end = 20 };
    const Case = struct { config: gpu.PostConfig, params: gpu.PostParams };
    const cases = [_]Case{
        .{ .config = .{ .quality = .medium, .hdr = true }, .params = .{ .tonemap = .none } },
        .{ .config = .{ .quality = .medium, .hdr = true }, .params = .{ .tonemap = .agx, .exposure_ev = 0.5 } },
        .{ .config = .{ .quality = .medium, .hdr = true }, .params = .{ .tonemap = .pbr_neutral, .posterize = .{ .levels = 16 }, .vignette = .{} } },
        .{ .config = .{ .quality = .medium }, .params = .{} },
        .{ .config = .{ .quality = .medium, .hdr = true, .pixel_height = 48 }, .params = .{ .tonemap = .agx, .posterize = .{ .levels = 12 } } },
    };
    for (cases) |c| {
        try rig.drawer.enablePost(c.config);
        const layers = [_]gpu.Layer{ .post_world, .{ .scene3d = horizonScene(mesh, &list, fog) }, .{ .post = c.params } };
        try rig.renderComposed(.{ .layers = &layers, .clear = grey });
        const shot = rig.pixels;
        try expectSeamless(&shot, 1);
    }
}

// -- Volumetric fog under it --------------------------------------------------------------------------------------------------

test "classic fog composites over the volumetric fog: a fully fogged wall is the classic colour" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const mesh = try blackMesh(rig, .{});
    const list = [_]gpu.Instance3d{box(mesh, Vec3.init(0, 0, -6), Vec3.init(60, 60, 0.2))};
    const cam = lookCamera(Vec3.init(0, 2, 12), Vec3.init(0, 2, 0), 0.9);
    const volume: gpu.Fog3d = .{ .density = 0.08, .albedo = .{ 1, 1, 1 }, .ambient = 1, .noise = .{ .strength = 0 }, .history_weight = 0, .quality = .high };
    var scene: gpu.Scene3d = .{ .camera = cam, .clear = .{ .color_depth = grey }, .lighting = bright, .instances = &list, .fog = volume };
    const volumetric = try shoot(rig, scene);
    if (rig.drawer.fogInfo().state == .unsupported) return error.SkipZigTest;
    try testing.expectEqual(@as(u32, 1), rig.drawer.scene3dStats().fog_scenes);
    // The volume makes the black wall glow; the classic fog, fully on, replaces it with its own colour.
    try testing.expect(at(&volumetric, 64, 64)[1] > 10);
    scene.distance_fog = .{ .color = .{ 0.1, 0.8, 0.2 }, .start = 0.01, .end = 0.02 };
    const both = try shoot(rig, scene);
    try testing.expectEqual(@as(u32, 1), rig.drawer.scene3dStats().fog_scenes);
    try testing.expectEqual(@as(u32, 1), rig.drawer.scene3dStats().distance_fog_scenes);
    try expectNear(at(&both, 64, 64), pixelOf(scene.distance_fog.?), 2);
    // Half of it: the volumetric result mixed with the classic colour, so brighter in green than either alone.
    scene.distance_fog = .{ .color = .{ 0.1, 0.8, 0.2 }, .start = 0.01, .end = 0.02, .max_opacity = 0.5 };
    const half = try shoot(rig, scene);
    const g = at(&half, 64, 64)[1];
    try testing.expect(g != at(&volumetric, 64, 64)[1] and g != at(&both, 64, 64)[1]);
}

// -- The off path and the steady state ------------------------------------------------------------------------------------------

test "distance fog builds no pipeline: the pipeline sets are the same with it on and off" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const mesh = try blackMesh(rig, .{});
    const cam = lookCamera(Vec3.init(0, 0, 5), Vec3.zero, 0.9);
    const list = [_]gpu.Instance3d{box(mesh, Vec3.zero, Vec3.splat(2))};
    const white: [64]u8 = @splat(255);
    const tex = try rig.drawer.loadRgba(&white, 4, 4, 16);
    const bills = [_]gpu.Billboard3d{.{ .texture = tex, .src = .{ .x = 0, .y = 0, .w = 4, .h = 4 }, .position = .{ 1, 0, 0 }, .size = .{ 1, 1 } }};
    var scene: gpu.Scene3d = .{ .camera = cam, .clear = .{ .color_depth = grey }, .lighting = dark, .instances = &list, .billboards = &bills };
    const off = try shoot(rig, scene);
    const pipes = rig.drawer.scene.pipes;
    scene.distance_fog = full;
    const on = try shoot(rig, scene);
    try testing.expect(!std.mem.eql(u8, &off, &on));
    try testing.expectEqualSlices(u8, std.mem.asBytes(&pipes), std.mem.asBytes(&rig.drawer.scene.pipes));
    // Off after on: the first shot again, byte for byte.
    scene.distance_fog = null;
    const again = try shoot(rig, scene);
    try testing.expectEqualSlices(u8, &off, &again);
    // A fog that cannot show (no opacity) changes nothing either.
    scene.distance_fog = .{ .max_opacity = 0 };
    const none = try shoot(rig, scene);
    try testing.expectEqualSlices(u8, &off, &none);
}

test "distance fog frames are allocation free once warm and create no GPU object mid-frame" {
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
    const white: [64]u8 = @splat(255);
    const tex = try drawer.loadRgba(&white, 4, 4, 16);
    var list: [1]gpu.Instance3d = undefined;
    var bills: [1]gpu.Billboard3d = undefined;
    // Pre-warm with the plain hint: classic fog needs no pipeline of its own, so the first fogged frame creates nothing.
    try drawer.prepare3d();
    const cam = lookCamera(Vec3.init(0, 0, 5), Vec3.zero, 0.9);
    const counters = gpu.gpu_counters;
    for (0..24) |t| {
        const x: f32 = @floatFromInt(t);
        list[0] = .{ .mesh = mesh, .world = Mat4.translation(Vec3.init(@sin(x * 0.3), 0, -x)) };
        bills[0] = .{ .texture = tex, .src = .{ .x = 0, .y = 0, .w = 4, .h = 4 }, .position = .{ 1, 0, -x }, .size = .{ 1, 1 } };
        const fog: Fog = .{ .start = 1 + x * 0.1, .end = 30, .curve = @enumFromInt(t % 3), .per_vertex = t % 2 == 0 };
        const layers = [_]gpu.Layer{.{ .scene3d = .{ .camera = cam, .clear = .fog, .lighting = dark, .instances = &list, .billboards = &bills, .distance_fog = fog } }};
        if (t == 12) {
            try drawer.wait();
            // The warm frames: nothing may allocate or create.
        }
        const allocations = counter.allocations;
        const resizes = counter.resize_index;
        const before = counters.*;
        {
            gpu.Guard.compose_open = true;
            defer gpu.Guard.compose_open = false;
            _ = try drawer.render(target, .{ .layers = &layers });
        }
        if (t >= 12) {
            try testing.expectEqual(allocations, counter.allocations);
            try testing.expectEqual(resizes, counter.resize_index);
            try testing.expectEqual(@as(u64, 0), counters.violations - before.violations);
            try testing.expectEqual(before.textures_created, counters.textures_created);
        }
    }
    try drawer.wait();
    try testing.expectEqual(@as(u32, 1), drawer.scene3dStats().distance_fog_scenes);
}
