//! Dynamic lights and shadows (docs/3d.md "Lights and shadows"): the CPU light list and shadow budgets on a
//! `HeadlessDrawer`, and the GPU pixels (lavapipe in CI): point and spot falloff, a sun cascade's shadow, shadowed point and
//! spot lights, static, skinned and VAT casters, and steady-state allocation freedom with lights and shadows on.
const std = @import("std");
const host = @import("../root.zig");
const gpu = host.gpu;
const sdl = host.sdl;
const g3 = host.scene3d;
const Vec3 = g3.Vec3;
const Mat4 = g3.Mat4;
const fixture = @import("anim_fixture.zig");
const base = @import("scene3d.zig");
const Rig = base.Rig;
const size = base.size;

const testing = std.testing;
const lights_cap = @import("../src/gpu/lights3d.zig").max_lights;

const grey: host.ui.draw.Color = .{ .r = 60, .g = 60, .b = 60, .a = 255 };

fn lum(c: [3]u8) f32 {
    return (@as(f32, @floatFromInt(c[0])) + @as(f32, @floatFromInt(c[1])) + @as(f32, @floatFromInt(c[2]))) / 3.0;
}

/// A camera looking at `target` from `eye`, 1:1.
fn lookCamera(eye: Vec3, target: Vec3) g3.Camera {
    var cam = g3.Camera.perspective(0.9, 1.0, 0.1, 100, .metal);
    cam.lookAt(eye, target, Vec3.unit_y);
    return cam;
}

/// The pixel a world point lands on.
fn pixelOf(cam: g3.Camera, p: Vec3) [2]usize {
    const s = cam.project(p, .{ .width = size, .height = size }).?;
    return .{ @intFromFloat(s.x), @intFromFloat(s.y) };
}

fn lumAt(rig: *const Rig, cam: g3.Camera, p: Vec3) f32 {
    const at = pixelOf(cam, p);
    std.debug.assert(at[0] < size and at[1] < size);
    return lum(rig.px(at[0], at[1]));
}

const dark: gpu.Lighting3d = .{ .sun = null, .ambient = .{ .flat = .{ 0, 0, 0 } } };

fn ground(rig: *const Rig) gpu.Instance3d {
    return .{ .mesh = rig.cube, .world = Mat4.fromTrs(.{ .translation = Vec3.init(0, -0.05, 0), .scale = Vec3.init(30, 0.1, 30) }) };
}

fn boxAt(rig: *const Rig, x: f32, y: f32, z: f32, s: f32) gpu.Instance3d {
    return .{ .mesh = rig.cube, .world = Mat4.fromTrs(.{ .translation = Vec3.init(x, y, z), .scale = Vec3.splat(s) }) };
}

fn shoot(rig: *Rig, scene: gpu.Scene3d) !void {
    const layers = [_]gpu.Layer{.{ .scene3d = scene }};
    try rig.render(.{ .layers = &layers });
}

test "a point light brightens the ground by distance, with a smooth falloff that is exactly zero at its range" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const cam = lookCamera(Vec3.init(0, 9, 7), Vec3.init(0, 0, 0));
    const list = [_]gpu.Instance3d{ground(rig)};
    const point = [_]gpu.Light3d{.{ .position = .{ 0, 2, 0 }, .range = 6, .intensity = 1.5, .color = .{ 1, 0.8, 0.5 } }};
    const scene: gpu.Scene3d = .{ .camera = cam, .clear = .{ .color_depth = grey }, .lighting = dark, .instances = &list, .lights = &point };
    try shoot(rig, scene);
    const stats = rig.drawer.scene3dStats();
    try testing.expectEqual(@as(u32, 1), stats.lights_submitted);
    try testing.expectEqual(@as(u32, 1), stats.lights_visible);
    var last: f32 = 1e9;
    var values: [4]f32 = undefined;
    for ([_]f32{ 0, 2, 4, 5.5 }, 0..) |d, i| {
        values[i] = lumAt(rig, cam, Vec3.init(d, 0, 0));
        try testing.expect(values[i] < last);
        last = values[i];
    }
    try testing.expect(values[0] > 60);
    // Warm light: red above green above blue under the lamp.
    const under = rig.px(pixelOf(cam, Vec3.zero)[0], pixelOf(cam, Vec3.zero)[1]);
    try testing.expect(under[0] > under[1] and under[1] > under[2]);
    // Beyond the range the ground gets nothing: black, with no ambient and no sun.
    const outside = lumAt(rig, cam, Vec3.init(0, 0, -6.5));
    try testing.expectEqual(@as(f32, 0), outside);
    // Without the light the same scene is black everywhere the ground shows.
    var empty = scene;
    empty.lights = &.{};
    try shoot(rig, empty);
    try testing.expectEqual(@as(f32, 0), lumAt(rig, cam, Vec3.zero));
}

test "a spot light lights its cone and leaves the rest of the ground dark" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const cam = lookCamera(Vec3.init(0, 10, 8), Vec3.init(0, 0, 0));
    const list = [_]gpu.Instance3d{ground(rig)};
    const spot = [_]gpu.Light3d{.{ .kind = .spot, .position = .{ -3, 4, 0 }, .direction = .{ 1, -1, 0 }, .range = 14, .intensity = 40, .inner_angle = 0.15, .outer_angle = 0.35 }};
    try shoot(rig, .{ .camera = cam, .clear = .{ .color_depth = grey }, .lighting = dark, .instances = &list, .lights = &spot });
    // The axis hits the ground at (1, 0, 0); a metre away across the axis is outside the 0.35 rad cone's edge.
    try testing.expect(lumAt(rig, cam, Vec3.init(1, 0, 0)) > 40);
    try testing.expectEqual(@as(f32, 0), lumAt(rig, cam, Vec3.init(1, 0, -5)));
    try testing.expectEqual(@as(f32, 0), lumAt(rig, cam, Vec3.init(-6, 0, 0)));
}

// The sun's shadow of a box on a plane: the point behind the box is dark with shadows on and as bright as its
// surroundings with them off, and a point not behind it is the same either way.
test "a cascade shadows the ground behind a box and nothing else" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const cam = lookCamera(Vec3.init(0, 14, 12), Vec3.init(1, 0, 0));
    const list = [_]gpu.Instance3d{ ground(rig), boxAt(rig, 0, 1, 0, 2) };
    const lighting: gpu.Lighting3d = .{ .sun = .{ .direction = .{ 1, -1, 0 }, .intensity = 1 }, .ambient = .{ .flat = .{ 0.05, 0.05, 0.05 } } };
    var scene: gpu.Scene3d = .{ .camera = cam, .clear = .{ .color_depth = grey }, .lighting = lighting, .instances = &list };
    try shoot(rig, scene);
    const lit_shadowed_point = lumAt(rig, cam, Vec3.init(2.2, 0, 0));
    const lit_control = lumAt(rig, cam, Vec3.init(-3, 0, 0));
    const lit_side = lumAt(rig, cam, Vec3.init(2.2, 0, 4));
    try testing.expect(lit_shadowed_point > 100);
    scene.shadows = .{ .cascades = 2, .sun_resolution = 1024, .light_resolution = 256, .max_distance = 40 };
    try shoot(rig, scene);
    const stats = rig.drawer.scene3dStats();
    try testing.expect(stats.shadow_casters_cascade[0] >= 1 and stats.shadow_casters_cascade[1] >= 1);
    try testing.expect(stats.shadow_draws >= 2 and stats.shadow_views == 2);
    const shadowed = lumAt(rig, cam, Vec3.init(2.2, 0, 0));
    try testing.expect(shadowed < lit_shadowed_point * 0.35);
    try testing.expectApproxEqAbs(lit_control, lumAt(rig, cam, Vec3.init(-3, 0, 0)), 3);
    try testing.expectApproxEqAbs(lit_side, lumAt(rig, cam, Vec3.init(2.2, 0, 4)), 3);
    // The box's own lit top is not shadowed by itself (the bias keeps the surface off its own map).
    const top = lumAt(rig, cam, Vec3.init(0, 2, 0));
    try testing.expect(top > 100);
}

test "a shadowed point light and a shadowed spot light cast; an unshadowed one does not" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const cam = lookCamera(Vec3.init(0, 9, 8), Vec3.init(0, 0, 0));
    const list = [_]gpu.Instance3d{ ground(rig), boxAt(rig, 2, 0.5, 0, 1) };
    const settings: gpu.Shadows3d = .{ .sun_resolution = 256, .light_resolution = 512, .spots = 1, .points = 1 };
    // The point light at (0, 3, 0): the ground behind the box (3.2, 0, 0) is in its shadow, the mirrored point is not.
    var point = [_]gpu.Light3d{.{ .position = .{ 0, 3, 0 }, .range = 12, .intensity = 18, .shadow = false }};
    var scene: gpu.Scene3d = .{ .camera = cam, .clear = .{ .color_depth = grey }, .lighting = dark, .instances = &list, .lights = &point, .shadows = settings };
    try shoot(rig, scene);
    const open_behind = lumAt(rig, cam, Vec3.init(3.2, 0, 0));
    const open_mirror = lumAt(rig, cam, Vec3.init(-3.2, 0, 0));
    try testing.expect(open_behind > 30);
    try testing.expectApproxEqAbs(open_behind, open_mirror, 3);
    try testing.expectEqual(@as(u32, 0), rig.drawer.scene3dStats().shadow_views);
    point[0].shadow = true;
    try shoot(rig, scene);
    try testing.expectEqual(@as(u32, 6), rig.drawer.scene3dStats().shadow_views);
    try testing.expect(lumAt(rig, cam, Vec3.init(3.2, 0, 0)) < open_behind * 0.3);
    try testing.expectApproxEqAbs(open_mirror, lumAt(rig, cam, Vec3.init(-3.2, 0, 0)), 3);

    // The spot at (-3, 5, 0) aimed at the origin: the ground just right of the box is in the box's shadow.
    var spot = [_]gpu.Light3d{.{ .kind = .spot, .position = .{ -3, 5, 0 }, .direction = .{ 3, -5, 0 }, .range = 16, .intensity = 60, .inner_angle = 0.5, .outer_angle = 0.8 }};
    const spot_list = [_]gpu.Instance3d{ ground(rig), boxAt(rig, 0, 0.5, 0, 1) };
    scene.instances = &spot_list;
    scene.lights = &spot;
    try shoot(rig, scene);
    const spot_open = lumAt(rig, cam, Vec3.init(1.1, 0, 0));
    try testing.expect(spot_open > 20);
    spot[0].shadow = true;
    try shoot(rig, scene);
    try testing.expectEqual(@as(u32, 1), rig.drawer.scene3dStats().shadow_views);
    try testing.expect(lumAt(rig, cam, Vec3.init(1.1, 0, 0)) < spot_open * 0.3);
}

test "shadow strength lifts the sun's and a light's shadow toward the lit pixel, and 1 is the full shadow" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const cam = lookCamera(Vec3.init(0, 14, 12), Vec3.init(1, 0, 0));
    const list = [_]gpu.Instance3d{ ground(rig), boxAt(rig, 0, 1, 0, 2) };
    const behind = Vec3.init(2.2, 0, 0);
    const shadows: gpu.Shadows3d = .{ .cascades = 2, .sun_resolution = 1024, .light_resolution = 256, .max_distance = 40 };
    var sun: gpu.Lighting3d = .{ .sun = .{ .direction = .{ 1, -1, 0 }, .intensity = 1 }, .ambient = .{ .flat = .{ 0.05, 0.05, 0.05 } } };
    var scene: gpu.Scene3d = .{ .camera = cam, .clear = .{ .color_depth = grey }, .lighting = sun, .instances = &list };
    try shoot(rig, scene);
    const open = lumAt(rig, cam, behind);
    scene.shadows = shadows;
    try shoot(rig, scene);
    const full = lumAt(rig, cam, behind);
    try testing.expect(full < open * 0.35);
    // The default is the same as an explicit 1; 0 is the unshadowed pixel; 0.5 sits between; a value outside 0..1 is clamped.
    sun.sun.?.shadow_strength = 1;
    scene.lighting = sun;
    try shoot(rig, scene);
    try testing.expectEqual(full, lumAt(rig, cam, behind));
    sun.sun.?.shadow_strength = 0.5;
    scene.lighting = sun;
    try shoot(rig, scene);
    const half = lumAt(rig, cam, behind);
    try testing.expect(half > full + 20 and half < open - 20);
    sun.sun.?.shadow_strength = 0;
    scene.lighting = sun;
    try shoot(rig, scene);
    try testing.expectApproxEqAbs(open, lumAt(rig, cam, behind), 2);
    sun.sun.?.shadow_strength = 7;
    scene.lighting = sun;
    try shoot(rig, scene);
    try testing.expectEqual(full, lumAt(rig, cam, behind));
    sun.sun.?.shadow_strength = -3;
    scene.lighting = sun;
    try shoot(rig, scene);
    try testing.expectApproxEqAbs(open, lumAt(rig, cam, behind), 2);

    // A shadowed point light: the same law, and an unshadowed light ignores the field.
    var point = [_]gpu.Light3d{.{ .position = .{ 0, 3, 0 }, .range = 12, .intensity = 18, .shadow = true }};
    const light_scene: gpu.Scene3d = .{ .camera = cam, .clear = .{ .color_depth = grey }, .lighting = dark, .instances = &list, .lights = &point, .shadows = .{ .sun_resolution = 256, .light_resolution = 512, .spots = 1, .points = 1 } };
    try shoot(rig, light_scene);
    const point_full = lumAt(rig, cam, behind);
    point[0].shadow_strength = 0.5;
    try shoot(rig, light_scene);
    const point_half = lumAt(rig, cam, behind);
    point[0].shadow_strength = 0;
    try shoot(rig, light_scene);
    const point_none = lumAt(rig, cam, behind);
    try testing.expect(point_full < point_half and point_half < point_none);
    point[0].shadow = false;
    point[0].shadow_strength = 1;
    try shoot(rig, light_scene);
    try testing.expectApproxEqAbs(point_none, lumAt(rig, cam, behind), 2);
}

const strip_color = [4]f32{ 0.9, 0.6, 0.3, 1 };

fn stripCaster(rig: *Rig, comptime variant: @TypeOf(.static)) !f32 {
    const a = testing.allocator;
    const skinned_bytes = try fixture.skinnedBlob(a, false, strip_color);
    defer a.free(skinned_bytes);
    const model = try rig.drawer.loadMesh(skinned_bytes, null);
    const identity = Mat4.identity.m;
    const poses = [_]fixture.Pose{ fixture.pose(&.{ identity, fixture.bend(0, 0) }), fixture.pose(&.{ identity, fixture.bend(0, 0) }) };
    const vat_bytes = try fixture.vatBlob(a, skinned_bytes, &.{.{ .name = "still", .fps = 2, .loop = true, .poses = &poses }});
    defer a.free(vat_bytes);
    const vat = try rig.drawer.loadVat(model, vat_bytes);
    const pal = try fixture.palette(a, false, 0, 0);
    defer a.free(pal);
    const instances = [_]gpu.Instance3d{ ground(rig), .{ .mesh = model, .skin = if (variant == .skinned) pal else null } };
    const crowd = [_]gpu.VatInstance3d{.{ .vat = vat }};
    const lighting: gpu.Lighting3d = .{ .sun = .{ .direction = .{ 0, -1, -1 }, .intensity = 1 }, .ambient = .{ .flat = .{ 0.05, 0.05, 0.05 } } };
    const cam = lookCamera(Vec3.init(8, 8, 3), Vec3.init(0, 0, -1));
    var scene: gpu.Scene3d = .{ .camera = cam, .clear = .{ .color_depth = grey }, .lighting = lighting, .instances = instances[0..if (variant == .vat) 1 else 2], .vat_instances = if (variant == .vat) &crowd else &.{} };
    try shoot(rig, scene);
    const open = lumAt(rig, cam, Vec3.init(0, 0, -1));
    scene.shadows = .{ .cascades = 1, .sun_resolution = 1024, .light_resolution = 256, .max_distance = 30 };
    try shoot(rig, scene);
    const stats = rig.drawer.scene3dStats();
    try testing.expectEqual(@as(u32, 2), stats.shadow_casters_cascade[0]); // the ground and the strip
    // The ground a half metre behind the strip is in its shadow now.
    const shadowed = lumAt(rig, cam, Vec3.init(0, 0, -1));
    try testing.expect(open > 100);
    return shadowed / open;
}

test "static, skinned and VAT casters all shadow the ground" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    inline for (.{ .static, .skinned, .vat }) |variant| {
        const ratio = try stripCaster(rig, variant);
        try testing.expect(ratio < 0.4);
    }
}

const CasterRun = struct { ratio: f32, triangles: u64, simple: u64, strip: [3]u8 };

/// The strip with a caster list of `caster` (indices into its vertices), shadowing the ground a metre behind it from half a metre up.
fn casterStrip(rig: *Rig, comptime variant: @TypeOf(.static), caster: []const u16, simple: bool) !CasterRun {
    const a = testing.allocator;
    const skinned_bytes = try fixture.casterSkinnedBlob(a, strip_color, caster);
    defer a.free(skinned_bytes);
    const model = try rig.drawer.loadMesh(skinned_bytes, null);
    defer rig.drawer.unloadMesh(model);
    const identity = Mat4.identity.m;
    const poses = [_]fixture.Pose{ fixture.pose(&.{ identity, fixture.bend(0, 0) }), fixture.pose(&.{ identity, fixture.bend(0, 0) }) };
    const vat_bytes = try fixture.vatBlob(a, skinned_bytes, &.{.{ .name = "still", .fps = 2, .loop = true, .poses = &poses }});
    defer a.free(vat_bytes);
    const vat = try rig.drawer.loadVat(model, vat_bytes);
    defer rig.drawer.unloadVat(vat);
    const pal = try fixture.palette(a, false, 0, 0);
    defer a.free(pal);
    const instances = [_]gpu.Instance3d{ ground(rig), .{ .mesh = model, .skin = if (variant == .skinned) pal else null } };
    const crowd = [_]gpu.VatInstance3d{.{ .vat = vat }};
    const lighting: gpu.Lighting3d = .{ .sun = .{ .direction = .{ 0, -1, -1 }, .intensity = 1 }, .ambient = .{ .flat = .{ 0.05, 0.05, 0.05 } } };
    const cam = lookCamera(Vec3.init(8, 8, 3), Vec3.init(0, 0, -1));
    var scene: gpu.Scene3d = .{ .camera = cam, .clear = .{ .color_depth = grey }, .lighting = lighting, .instances = instances[0..if (variant == .vat) 1 else 2], .vat_instances = if (variant == .vat) &crowd else &.{} };
    try shoot(rig, scene);
    const open = lumAt(rig, cam, Vec3.init(0, 0, -1));
    scene.shadows = .{ .cascades = 1, .sun_resolution = 1024, .light_resolution = 256, .max_distance = 30, .simple_casters = simple };
    try shoot(rig, scene);
    const stats = rig.drawer.scene3dStats();
    const at = pixelOf(cam, Vec3.init(0, 0.5, 0)); // on the strip itself, facing the sun
    return .{ .ratio = lumAt(rig, cam, Vec3.init(0, 0, -1)) / open, .triangles = stats.shadow_triangles, .simple = stats.shadow_triangles_simple, .strip = rig.px(at[0], at[1]) };
}

test "a caster list replaces the full list in the shadow views only, for static, skinned and VAT casters" {
    const rig = try Rig.init(testing.allocator);
    defer rig.deinit(testing.allocator);
    const all = fixture.indices();
    // Quads 6 and 7, the top half metre: the point a metre behind the strip, shadowed from y = 1, is not under them.
    const top = all[6 * 6 ..][0..12].*;
    inline for (.{ .static, .skinned, .vat }) |variant| {
        const full = try casterStrip(rig, variant, &all, true);
        const off = try casterStrip(rig, variant, &top, false);
        const on = try casterStrip(rig, variant, &top, true);
        // A caster list that is the whole list shadows as the plain model does.
        try testing.expect(full.ratio < 0.4);
        try testing.expectEqual(@as(u64, 0), off.simple);
        try testing.expect(off.ratio < 0.4);
        // The coarse list is drawn instead of the full one: 12 of the strip's 16 triangles are gone, and the shadow lost their part.
        try testing.expectEqual(on.triangles + 12, off.triangles);
        try testing.expectEqual(@as(u64, 4), on.simple);
        try testing.expect(on.ratio > 0.8);
        // The colour pass still draws the full strip: a lit pixel on it is the same with and without the caster list.
        try testing.expectEqualSlices(u8, &off.strip, &on.strip);
    }
}

test "the rain occlusion map draws the full list of a model with a caster list, while the shadow views draw the caster list" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const all = fixture.indices();
    const top = all[6 * 6 ..][0..12].*;
    const bytes = try fixture.casterSkinnedBlob(a, strip_color, &top);
    defer a.free(bytes);
    const model = try rig.drawer.loadMesh(bytes, null);
    defer rig.drawer.unloadMesh(model);
    const instances = [_]gpu.Instance3d{ ground(rig), .{ .mesh = model, .occluder = true } };
    const scene: gpu.Scene3d = .{
        .camera = lookCamera(Vec3.init(8, 8, 3), Vec3.init(0, 0, -1)),
        .clear = .{ .color_depth = grey },
        .lighting = .{ .sun = .{ .direction = .{ 0, -1, -1 }, .intensity = 1 }, .ambient = .{ .flat = .{ 0.05, 0.05, 0.05 } } },
        .instances = &instances,
        .shadows = .{ .cascades = 1, .sun_resolution = 512, .light_resolution = 256, .max_distance = 30, .simple_casters = true },
        .wet = .{ .occlusion = .{ .refresh = .{ .every = 1 } } },
    };
    try shoot(rig, scene);
    // A device without what the wet variants need draws no wet scene.
    if (rig.drawer.scene3dStats().wet_scenes == 0) return error.SkipZigTest;
    const frame = rig.drawer.scene.scenes.items[0];
    const od = frame.occ.?;
    try testing.expect(od.refresh and od.map_end > od.map_begin);
    for (rig.drawer.scene.shadow_draws.items[od.map_begin..od.map_end]) |d| try testing.expect(!d.caster);
    var casters: usize = 0;
    for (rig.drawer.scene.shadow_draws.items[frame.caster_draws_begin..frame.caster_draws_end]) |d| casters += @intFromBool(d.caster);
    try testing.expect(casters > 0);
}

/// A scene with lights and shadows over static, skinned and VAT geometry, for the steady-state tests.
fn crowdScene(cube: gpu.MeshId, skinned: gpu.MeshId, vat: gpu.VatId, pal: []const [16]f32, instances: []gpu.Instance3d, crowd: []gpu.VatInstance3d, lights: []gpu.Light3d, tick: usize) gpu.Scene3d {
    instances[0] = .{ .mesh = cube, .world = Mat4.fromTrs(.{ .translation = Vec3.init(0, -0.05, 0), .scale = Vec3.init(30, 0.1, 30) }) };
    for (instances[1..], 0..) |*inst, i| inst.* = .{ .mesh = skinned, .world = Mat4.translation(Vec3.init(@as(f32, @floatFromInt(i)) * 0.4 - 1, 0, 0)), .skin = pal };
    for (crowd, 0..) |*inst, i| inst.* = .{ .vat = vat, .world = Mat4.translation(Vec3.init(@as(f32, @floatFromInt(i % 10)) * 0.5 - 2, 0, -@as(f32, @floatFromInt(i / 10)) * 0.5)), .time = @as(f32, @floatFromInt(i)) * 0.1 };
    for (lights, 0..) |*l, i| {
        const t = @as(f32, @floatFromInt(tick)) * 0.05 + @as(f32, @floatFromInt(i));
        l.* = .{ .kind = if (i % 3 == 0) .spot else .point, .position = .{ @sin(t) * 3, 1.5, @cos(t) * 2 }, .direction = .{ 0, -1, 0 }, .range = 4, .intensity = 3, .shadow = i < 5 };
    }
    return .{
        .camera = lookCamera(Vec3.init(0, 7, 6), Vec3.init(0, 0, -1)),
        .clear = .{ .color_depth = grey },
        .lighting = .{ .sun = .{ .direction = .{ 0.3, -1, -0.5 }, .intensity = 0.4 }, .ambient = .{ .flat = .{ 0.02, 0.02, 0.03 } } },
        .instances = instances,
        .vat_instances = crowd,
        .lights = lights,
        .shadows = .{ .cascades = 3, .sun_resolution = 512, .light_resolution = 256, .max_distance = 30 },
    };
}

test "lit and shadowed frames are allocation free once warm and create no GPU object mid-frame" {
    var device = try base.gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var counter = std.testing.FailingAllocator.init(testing.allocator, .{});
    var drawer = try gpu.Drawer.init(counter.allocator(), device, .{ .max_quads = 16 });
    defer drawer.deinit();
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    const a = testing.allocator;
    const cube_bytes = try host.shapes.cube(a, 1, .{}, &.{});
    defer a.free(cube_bytes);
    const cube = try drawer.loadMesh(cube_bytes, null);
    const skinned_bytes = try fixture.skinnedBlob(a, false, strip_color);
    defer a.free(skinned_bytes);
    const skinned = try drawer.loadMesh(skinned_bytes, null);
    const identity = Mat4.identity.m;
    const poses = [_]fixture.Pose{ fixture.pose(&.{ identity, fixture.bend(0, 0) }), fixture.pose(&.{ identity, fixture.bend(0.6, 0) }) };
    const vat_bytes = try fixture.vatBlob(a, skinned_bytes, &.{.{ .name = "bend", .fps = 2, .loop = true, .poses = &poses }});
    defer a.free(vat_bytes);
    const vat = try drawer.loadVat(skinned, vat_bytes);
    const pal = try fixture.palette(a, false, 0.5, 0);
    defer a.free(pal);
    var instances: [4]gpu.Instance3d = undefined;
    var crowd: [60]gpu.VatInstance3d = undefined;
    var lights: [48]gpu.Light3d = undefined;
    for (0..24) |t| {
        const layers = [_]gpu.Layer{.{ .scene3d = crowdScene(cube, skinned, vat, pal, &instances, &crowd, &lights, t) }};
        _ = try drawer.render(target, .{ .layers = &layers });
    }
    try drawer.wait();
    const stats = drawer.scene3dStats();
    try testing.expect(stats.lights_visible == 48 and stats.shadow_views > 3 and stats.shadow_draws > 3);
    try testing.expectEqual(@as(u64, (instances.len + crowd.len) * 96), stats.shadow_record_bytes);
    try testing.expectEqual(stats.shadow_index_bytes, drawer.scene.staged.caster_indices);
    try testing.expect(stats.shadow_index_bytes > (instances.len + crowd.len) * @sizeOf(u32));
    const allocations = counter.allocations;
    const resizes = counter.resize_index;
    const counters = gpu.gpu_counters;
    const before = counters.*;
    for (24..40) |t| {
        const layers = [_]gpu.Layer{.{ .scene3d = crowdScene(cube, skinned, vat, pal, &instances, &crowd, &lights, t) }};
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
}

test "an atlas that must grow does so at the frame boundary, not while recording" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const list = [_]gpu.Instance3d{ ground(rig), boxAt(rig, 0, 1, 0, 2) };
    const sun: gpu.Lighting3d = .{ .sun = .{ .direction = .{ 1, -1, 0 } }, .ambient = .{ .flat = .{ 0.1, 0.1, 0.1 } } };
    var scene: gpu.Scene3d = .{ .camera = lookCamera(Vec3.init(0, 9, 8), Vec3.zero), .clear = .{ .color_depth = grey }, .lighting = sun, .instances = &list, .shadows = .{ .cascades = 1, .sun_resolution = 256, .light_resolution = 128, .spots = 0, .points = 0 } };
    try rig.renderComposed(.{ .layers = &.{.{ .scene3d = scene }} });
    const counters = gpu.gpu_counters;
    const before = counters.textures_created;
    const violations = counters.violations;
    // A bigger atlas next frame creates its texture at the boundary: no violation, one more texture.
    scene.shadows.?.sun_resolution = 1024;
    try rig.renderComposed(.{ .layers = &.{.{ .scene3d = scene }} });
    try testing.expectEqual(before + 1, counters.textures_created);
    try testing.expectEqual(violations, counters.violations);
    // Back to the small one: the atlas keeps its size and nothing is created.
    scene.shadows.?.sun_resolution = 256;
    try rig.renderComposed(.{ .layers = &.{.{ .scene3d = scene }} });
    try testing.expectEqual(before + 1, counters.textures_created);
}

test "shadow settings without a sun and without lights render exactly the unlit scene" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const list = [_]gpu.Instance3d{ ground(rig), boxAt(rig, 0, 1, 0, 2) };
    var scene: gpu.Scene3d = .{ .camera = lookCamera(Vec3.init(0, 9, 8), Vec3.zero), .clear = .{ .color_depth = grey }, .lighting = .{ .sun = null, .ambient = .{ .flat = .{ 0.3, 0.3, 0.3 } } }, .instances = &list };
    try shoot(rig, scene);
    const plain = rig.pixels;
    scene.shadows = .{};
    try shoot(rig, scene);
    try testing.expectEqualSlices(u8, &plain, &rig.pixels);
    try testing.expectEqual(@as(u32, 0), rig.drawer.scene3dStats().shadow_views);
    // A sun with shadows off is the unlit path too.
    scene.shadows = null;
    scene.lighting = .{ .sun = .{ .direction = .{ 1, -1, 0 } } };
    try shoot(rig, scene);
    const sun_plain = rig.pixels;
    scene.lights = &.{};
    try shoot(rig, scene);
    try testing.expectEqualSlices(u8, &sun_plain, &rig.pixels);
}

// The slim lit shaders leave out the shadow and wet code, which a scene without shadows and rain never runs: same pixels, fewer registers.
test "a lit scene without shadows or rain draws through the slim pipelines with the full shader's pixels" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const skinned_bytes = try fixture.skinnedBlob(a, false, strip_color);
    defer a.free(skinned_bytes);
    const skinned = try rig.drawer.loadMesh(skinned_bytes, null);
    const identity = Mat4.identity.m;
    const poses = [_]fixture.Pose{ fixture.pose(&.{ identity, fixture.bend(0, 0) }), fixture.pose(&.{ identity, fixture.bend(0.6, 0) }) };
    const vat_bytes = try fixture.vatBlob(a, skinned_bytes, &.{.{ .name = "bend", .fps = 2, .loop = true, .poses = &poses }});
    defer a.free(vat_bytes);
    const vat = try rig.drawer.loadVat(skinned, vat_bytes);
    const pal = try fixture.palette(a, false, 0.5, 0);
    defer a.free(pal);
    const tested = try loadCube(a, rig, .{ .metallic = 0, .roughness = 0.6, .alpha_mode = .mask, .alpha_cutoff = 0.5, .base_color = .{ 0.8, 0.5, 0.2, 0.9 } });
    const glass = try loadCube(a, rig, .{ .metallic = 0, .roughness = 0.4, .alpha_mode = .blend, .base_color = .{ 0.3, 0.6, 0.9, 0.5 } });
    var instances = [_]gpu.Instance3d{
        ground(rig),
        boxAt(rig, 0, 1, 0, 2),
        .{ .mesh = tested, .world = Mat4.fromTrs(.{ .translation = Vec3.init(3, 0.5, -1), .scale = Vec3.splat(1) }) },
        .{ .mesh = glass, .world = Mat4.fromTrs(.{ .translation = Vec3.init(-1, 0.5, 0), .scale = Vec3.splat(1) }) },
        .{ .mesh = rig.cube, .world = Mat4.fromTrs(.{ .translation = Vec3.init(-3, 0.5, 1), .scale = Vec3.splat(1) }), .flash = .{ 1, 0.14, 0.1, 0.45 }, .emissive = .{ 0.2, 0.1, 0 } },
        .{ .mesh = skinned, .world = Mat4.translation(Vec3.init(2, 0, 2)), .skin = pal },
    };
    var crowd: [6]gpu.VatInstance3d = undefined;
    for (&crowd, 0..) |*inst, i| inst.* = .{ .vat = vat, .world = Mat4.translation(Vec3.init(@as(f32, @floatFromInt(i)) * 0.5 - 2, 0, 3)), .time = @as(f32, @floatFromInt(i)) * 0.1 };
    // The first lamp asks for a shadow, which a scene without shadow maps cannot give: it is still a slim scene.
    const lamps = [_]gpu.Light3d{
        .{ .position = .{ 1.5, 2, 1 }, .range = 7, .color = .{ 1, 0.7, 0.4 }, .intensity = 4, .shadow = true },
        .{ .kind = .spot, .position = .{ -3, 4, 3 }, .direction = .{ 0.5, -1, -0.5 }, .range = 12, .intensity = 20 },
    };
    var scene: gpu.Scene3d = .{
        .camera = lookCamera(Vec3.init(0, 8, 7), Vec3.init(0, 0, 0.5)),
        .clear = .{ .color_depth = grey },
        .lighting = .{ .sun = .{ .direction = .{ 0.3, -1, -0.5 }, .intensity = 0.8 }, .ambient = .{ .hemisphere = .{ .sky = .{ 0.1, 0.12, 0.2 }, .ground = .{ 0.04, 0.03, 0.02 } } } },
        .instances = &instances,
        .vat_instances = &crowd,
        .lights = &lamps,
    };
    const state = &rig.drawer.scene;
    state.slim = false;
    try shoot(rig, scene);
    const full = rig.pixels;
    try testing.expectEqual(@as(u32, 0), rig.drawer.scene3dStats().slim_draws);
    try testing.expect(lumAt(rig, scene.camera, Vec3.init(1.5, 0, 1)) > 20);
    // The slim pipelines are made a frame at a time: the frames in between draw with the full ones, and give the same pixels.
    state.slim = true;
    var frames: usize = 0;
    while (frames < 24) : (frames += 1) {
        try shoot(rig, scene);
        try testing.expectEqualSlices(u8, &full, &rig.pixels);
        const stats = rig.drawer.scene3dStats();
        if (stats.slim_draws == stats.draws) break;
    }
    const slim = rig.drawer.scene3dStats();
    try testing.expect(slim.draws >= 5 and slim.slim_draws == slim.draws);
    // Shadows bring the full shader back, with their own pixels.
    scene.shadows = .{ .cascades = 2, .sun_resolution = 256, .light_resolution = 128 };
    try shoot(rig, scene);
    try testing.expectEqual(@as(u32, 0), rig.drawer.scene3dStats().slim_draws);
    // Rain takes the wet slim shaders, built the same way, with the full wet shader's pixels.
    scene.shadows = null;
    scene.wet = .{ .puddles = .{ .cover = 1 } };
    state.slim = false;
    try shoot(rig, scene);
    const wet_full = rig.pixels;
    state.slim = true;
    frames = 0;
    while (frames < 24) : (frames += 1) {
        try shoot(rig, scene);
        try testing.expectEqualSlices(u8, &wet_full, &rig.pixels);
        const stats = rig.drawer.scene3dStats();
        if (stats.slim_draws == stats.draws) break;
    }
    try testing.expect(rig.drawer.scene3dStats().slim_draws == rig.drawer.scene3dStats().draws);
}

fn loadCube(a: std.mem.Allocator, rig: *Rig, material: host.shapes.MaterialIn) !gpu.MeshId {
    const bytes = try host.shapes.cube(a, 1, material, &.{});
    defer a.free(bytes);
    return rig.drawer.loadMesh(bytes, null);
}

fn countPipes(state: anytype, comptime field: []const u8) usize {
    var n: usize = 0;
    for (state.pipes) |set| {
        if (comptime std.mem.eql(u8, field, "slim")) {
            for (set.slim) |list| for (list) |h| {
                n += @intFromBool(h != null);
            };
        } else for (set.pipes.lit) |h| {
            n += @intFromBool(h != null);
        }
    }
    return n;
}

test "a wet scene without shadows draws through the wet slim pipelines with the full shader's pixels, with and without the rain occlusion map" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const skinned_bytes = try fixture.skinnedBlob(a, false, strip_color);
    defer a.free(skinned_bytes);
    const skinned = try rig.drawer.loadMesh(skinned_bytes, null);
    const identity = Mat4.identity.m;
    const poses = [_]fixture.Pose{ fixture.pose(&.{ identity, fixture.bend(0, 0) }), fixture.pose(&.{ identity, fixture.bend(0.6, 0) }) };
    const vat_bytes = try fixture.vatBlob(a, skinned_bytes, &.{.{ .name = "bend", .fps = 2, .loop = true, .poses = &poses }});
    defer a.free(vat_bytes);
    const vat = try rig.drawer.loadVat(skinned, vat_bytes);
    const pal = try fixture.palette(a, false, 0.5, 0);
    defer a.free(pal);
    const tested = try loadCube(a, rig, .{ .metallic = 0, .roughness = 0.6, .alpha_mode = .mask, .alpha_cutoff = 0.5, .base_color = .{ 0.8, 0.5, 0.2, 0.9 } });
    const glass = try loadCube(a, rig, .{ .metallic = 0, .roughness = 0.4, .alpha_mode = .blend, .base_color = .{ 0.3, 0.6, 0.9, 0.5 } });
    const state = &rig.drawer.scene;
    // A rain game's load: both slim shaders for every lit pipeline its loaded models need (3 static variants, and all skinned and VAT ones for the hints).
    try rig.drawer.prepareLights(.{ .skinned = true, .vat = true, .wet = true });
    const lit_before = countPipes(state, "lit");
    try testing.expectEqual(@as(usize, 3 + 12 + 6), lit_before);
    try testing.expectEqual(2 * lit_before, countPipes(state, "slim"));
    var instances = [_]gpu.Instance3d{
        ground(rig),
        boxAt(rig, 0, 1, 0, 2),
        .{ .mesh = tested, .world = Mat4.fromTrs(.{ .translation = Vec3.init(3, 0.5, -1), .scale = Vec3.splat(1) }) },
        .{ .mesh = glass, .world = Mat4.fromTrs(.{ .translation = Vec3.init(-1, 0.5, 0), .scale = Vec3.splat(1) }) },
        .{ .mesh = rig.cube, .world = Mat4.fromTrs(.{ .translation = Vec3.init(-3, 0.5, 1), .scale = Vec3.splat(1) }), .flash = .{ 1, 0.14, 0.1, 0.45 } },
        .{ .mesh = skinned, .world = Mat4.translation(Vec3.init(2, 0, 2)), .skin = pal },
    };
    var crowd: [4]gpu.VatInstance3d = undefined;
    for (&crowd, 0..) |*inst, i| inst.* = .{ .vat = vat, .world = Mat4.translation(Vec3.init(@as(f32, @floatFromInt(i)) * 0.5 - 2, 0, 3)), .time = @as(f32, @floatFromInt(i)) * 0.1 };
    const lamps = [_]gpu.Light3d{
        .{ .position = .{ 1.5, 1, 1 }, .range = 7, .color = .{ 1, 0.7, 0.4 }, .intensity = 4 },
        .{ .kind = .spot, .position = .{ -3, 4, 3 }, .direction = .{ 0.5, -1, -0.5 }, .range = 12, .intensity = 20 },
    };
    var scene: gpu.Scene3d = .{
        .camera = lookCamera(Vec3.init(0, 8, 7), Vec3.init(0, 0, 0.5)),
        .clear = .{ .color_depth = grey },
        .lighting = .{ .sun = .{ .direction = .{ 0.3, -1, -0.5 }, .intensity = 0.8 }, .ambient = .{ .hemisphere = .{ .sky = .{ 0.1, 0.12, 0.2 }, .ground = .{ 0.04, 0.03, 0.02 } } } },
        .instances = &instances,
        .vat_instances = &crowd,
        .lights = &lamps,
    };
    for ([2]?gpu.WetOcclusion3d{ null, .{} }) |occlusion| {
        scene.wet = .{ .intensity = 0.8, .time = 1.3, .puddles = .{ .cover = 1 }, .occlusion = occlusion };
        state.slim = false;
        try shoot(rig, scene);
        const full = rig.pixels;
        try testing.expectEqual(@as(u32, 0), rig.drawer.scene3dStats().slim_draws);
        // Puddles and the darkened ground are in the picture, or this compares nothing.
        scene.wet = null;
        try shoot(rig, scene);
        try testing.expect(!std.mem.eql(u8, &full, &rig.pixels));
        scene.wet = .{ .intensity = 0.8, .time = 1.3, .puddles = .{ .cover = 1 }, .occlusion = occlusion };
        state.slim = true;
        try shoot(rig, scene);
        try testing.expectEqualSlices(u8, &full, &rig.pixels);
        const wet = rig.drawer.scene3dStats();
        try testing.expect(wet.draws >= 5 and wet.slim_draws == wet.draws);
        try testing.expectEqual(@as(u32, @intFromBool(occlusion != null)), wet.occlusion_scenes);
    }
    // Nothing was built in play.
    try testing.expectEqual(2 * lit_before, countPipes(state, "slim"));
    try testing.expectEqual(lit_before, countPipes(state, "lit"));
}

test "after prepareLights a slim scene creates no pipeline: the models built theirs, as they loaded" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const decal = try loadCube(a, rig, .{ .metallic = 0, .roughness = 0.5, .alpha_mode = .blend, .base_color = .{ 0.4, 0.1, 0.1, 0.6 } });
    const state = &rig.drawer.scene;
    try rig.drawer.prepareLights(.{});
    // The ground's cube and the decal: two static variants, no hints, in the one format the scenes draw to.
    try testing.expectEqual(@as(usize, 2), countPipes(state, "slim"));
    try testing.expectEqual(@as(usize, 2), countPipes(state, "lit"));
    // A model loaded after the warm-up builds its own, full and slim, at its load.
    const skinned_bytes = try fixture.skinnedBlob(a, false, strip_color);
    defer a.free(skinned_bytes);
    const skinned = try rig.drawer.loadMesh(skinned_bytes, null);
    const pal = try fixture.palette(a, false, 0.5, 0);
    defer a.free(pal);
    try testing.expectEqual(@as(usize, 3), countPipes(state, "slim"));
    try testing.expectEqual(@as(usize, 3), countPipes(state, "lit"));
    const lamps = [_]gpu.Light3d{.{ .position = .{ 1, 2, 1 }, .range = 7, .intensity = 4 }};
    var instances = [_]gpu.Instance3d{
        ground(rig),
        .{ .mesh = decal, .world = Mat4.fromTrs(.{ .translation = Vec3.init(0, 0.02, 0), .scale = Vec3.init(2, 0.02, 2) }) },
        .{ .mesh = skinned, .world = Mat4.translation(Vec3.init(1, 0, 1)), .skin = pal },
    };
    const scene: gpu.Scene3d = .{
        .camera = lookCamera(Vec3.init(0, 8, 7), Vec3.init(0, 0, 0.5)),
        .clear = .{ .color_depth = grey },
        .lighting = .{ .sun = .{ .direction = .{ 0.3, -1, -0.5 }, .intensity = 0.8 }, .ambient = .{ .flat = .{ 0.1, 0.1, 0.1 } } },
        .instances = &instances,
        .lights = &lamps,
    };
    try shoot(rig, scene);
    const first = rig.drawer.scene3dStats();
    try testing.expect(first.draws >= 3 and first.slim_draws == first.draws);
    try testing.expectEqual(@as(usize, 3), countPipes(state, "slim"));
    try testing.expectEqual(@as(usize, 3), countPipes(state, "lit"));
}

// A slim pipeline the driver refuses is logged once and the full shader draws the same picture.
test "a slim pipeline that fails to build falls back to the full ones with the same pixels" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const state = &rig.drawer.scene;
    var instances = [_]gpu.Instance3d{ ground(rig), boxAt(rig, 0, 1, 0, 2) };
    const lamps = [_]gpu.Light3d{.{ .position = .{ 1.5, 2, 1 }, .range = 7, .color = .{ 1, 0.7, 0.4 }, .intensity = 4 }};
    const scene: gpu.Scene3d = .{
        .camera = lookCamera(Vec3.init(0, 8, 7), Vec3.init(0, 0, 0.5)),
        .clear = .{ .color_depth = grey },
        .lighting = .{ .sun = .{ .direction = .{ 0.3, -1, -0.5 }, .intensity = 0.8 }, .ambient = .{ .flat = .{ 0.1, 0.1, 0.1 } } },
        .instances = &instances,
        .lights = &lamps,
    };
    state.slim = false;
    try shoot(rig, scene);
    const full = rig.pixels;
    state.slim = true;
    gpu.Health.quiet = true;
    defer gpu.Health.quiet = false;
    state.fail_slim_build = true;
    try shoot(rig, scene);
    try testing.expect(!state.slim);
    try testing.expectEqual(@as(u32, 0), rig.drawer.scene3dStats().slim_draws);
    try testing.expectEqualSlices(u8, &full, &rig.pixels);
    try shoot(rig, scene);
    try testing.expectEqualSlices(u8, &full, &rig.pixels);
}

test "two lit scenes in one frame, the second with a lamp, each read their own chunk of the light buffer and their own shadows" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const list = [_]gpu.Instance3d{ ground(rig), boxAt(rig, 0, 1, 0, 2) };
    const sun: gpu.Lighting3d = .{ .sun = .{ .direction = .{ 1, -1, 0 }, .intensity = 1 }, .ambient = .{ .flat = .{ 0.05, 0.05, 0.05 } } };
    const left_vp: g3.Viewport = .{ .x = 0, .y = 0, .width = 128, .height = 64 };
    const right_vp: g3.Viewport = .{ .x = 0, .y = 64, .width = 128, .height = 64 };
    var cam = lookCamera(Vec3.init(0, 14, 12), Vec3.init(1, 0, 0));
    cam.projection.perspective.aspect = 2;
    const settings: gpu.Shadows3d = .{ .cascades = 2, .sun_resolution = 512, .light_resolution = 256, .max_distance = 40 };
    var lights = [_]gpu.Light3d{.{ .position = .{ -3, 4, 0 }, .range = 8, .intensity = 6, .shadow = true }};
    const scenes = [2]gpu.Scene3d{
        .{ .camera = cam, .viewport = left_vp, .clear = .{ .color_depth = grey }, .lighting = sun, .instances = &list, .shadows = settings },
        .{ .camera = cam, .viewport = right_vp, .clear = .none, .lighting = sun, .instances = &list, .lights = &lights, .shadows = settings },
    };
    const layers = [_]gpu.Layer{ .{ .scene3d = scenes[0] }, .{ .scene3d = scenes[1] } };
    try rig.render(.{ .layers = &layers });
    const state = &rig.drawer.scene;
    try testing.expectEqual(@as(usize, 2), state.scenes.items.len);
    try testing.expect(state.scenes.items[0].lit_extra.lit_info[0] == 0 and state.scenes.items[1].lit_extra.lit_info[0] > 0);
    // The ground behind the box (away from the sun) is dark in both halves, the open ground beside it is bright.
    for ([2]g3.Viewport{ left_vp, right_vp }) |vp| {
        const behind = cam.project(Vec3.init(2.2, 0, 0), vp).?;
        const open = cam.project(Vec3.init(-4, 0, 1), vp).?;
        const shaded = lum(rig.px(@intFromFloat(behind.x), @intFromFloat(behind.y)));
        const bright = lum(rig.px(@intFromFloat(open.x), @intFromFloat(open.y)));
        try testing.expect(bright > 90);
        try testing.expect(shaded < bright * 0.4);
    }
}

test "a light near the top edge of the view lights the ground there and nowhere else" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const cam = lookCamera(Vec3.init(0, 9, 7), Vec3.init(0, 0, 0));
    const list = [_]gpu.Instance3d{ground(rig)};
    // The ground point whose pixel row is near the top.
    var z: f32 = -2;
    var row: usize = size;
    while (z > -40) : (z -= 1) {
        const at = pixelOf(cam, Vec3.init(0, 0, z));
        row = at[1];
        if (row < 10) break;
    }
    try testing.expect(row < 10);
    const lamp = [_]gpu.Light3d{.{ .position = .{ 0, 1, z }, .range = 3, .intensity = 5 }};
    try shoot(rig, .{ .camera = cam, .clear = .{ .color_depth = grey }, .lighting = dark, .instances = &list, .lights = &lamp });
    try testing.expect(lumAt(rig, cam, Vec3.init(0, 0, z)) > 30);
    // The middle and the bottom of the view are not touched by it.
    try testing.expectEqual(@as(f32, 0), lumAt(rig, cam, Vec3.init(0, 0, 0)));
    try testing.expectEqual(@as(f32, 0), lumAt(rig, cam, Vec3.init(0, 0, 4)));
}

test "shadow resolutions are lowered to fit the atlas cap, counted, and the shadow still falls" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const cam = lookCamera(Vec3.init(0, 14, 12), Vec3.init(1, 0, 0));
    const list = [_]gpu.Instance3d{ ground(rig), boxAt(rig, 0, 1, 0, 2) };
    const lighting: gpu.Lighting3d = .{ .sun = .{ .direction = .{ 1, -1, 0 }, .intensity = 1 }, .ambient = .{ .flat = .{ 0.05, 0.05, 0.05 } } };
    try shoot(rig, .{ .camera = cam, .clear = .{ .color_depth = grey }, .lighting = lighting, .instances = &list, .shadows = .{ .cascades = 2, .sun_resolution = 4096, .light_resolution = 2048, .max_distance = 40, .max_atlas_side = 1024 } });
    const stats = rig.drawer.scene3dStats();
    try testing.expectEqual(@as(u32, 1), stats.shadow_resolution_clamped);
    try testing.expect(rig.drawer.scene.atlas_size[0] <= 1024 and rig.drawer.scene.atlas_size[1] <= 1024);
    try testing.expect(lumAt(rig, cam, Vec3.init(2.2, 0, 0)) < lumAt(rig, cam, Vec3.init(-3, 0, 0)) * 0.4);
}

test "prepareLights builds the lit and shadow pipelines and the atlas, so the first lit frame creates nothing" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const settings: gpu.Shadows3d = .{ .cascades = 2, .sun_resolution = 256, .light_resolution = 128, .spots = 1, .points = 1 };
    try rig.drawer.prepareLights(.{ .shadows = settings });
    const state = &rig.drawer.scene;
    const lit_before = state.pipes[0].pipes.lit;
    const shadow_before = state.shadow_pipes;
    const atlas_before = state.atlas;
    const size_before = state.atlas_size;
    try testing.expect(atlas_before != null);
    try testing.expect(lit_before[0] != null or lit_before[1] != null);
    const list = [_]gpu.Instance3d{ ground(rig), boxAt(rig, 0, 1, 0, 2) };
    // The target's own depth buffer is made by the first 3D frame whatever it draws: get it out of the way.
    try shoot(rig, .{ .camera = lookCamera(Vec3.init(0, 9, 8), Vec3.zero), .instances = &list });
    const textures = gpu.gpu_counters.textures_created;
    const violations = gpu.gpu_counters.violations;
    var lamp = [_]gpu.Light3d{.{ .position = .{ 0, 3, 0 }, .range = 8, .shadow = true }};
    const lighting: gpu.Lighting3d = .{ .sun = .{ .direction = .{ 1, -1, 0 } } };
    try rig.renderComposed(.{ .layers = &.{.{ .scene3d = .{ .camera = lookCamera(Vec3.init(0, 9, 8), Vec3.zero), .lighting = lighting, .instances = &list, .lights = &lamp, .shadows = settings } }} });
    try testing.expectEqual(@as(u32, 2 + 6), rig.drawer.scene3dStats().shadow_views);
    try testing.expectEqualSlices(?*anyopaque, @ptrCast(&lit_before), @ptrCast(&state.pipes[0].pipes.lit));
    try testing.expectEqualSlices(?*anyopaque, @ptrCast(&shadow_before), @ptrCast(&state.shadow_pipes));
    try testing.expect(state.atlas == atlas_before and state.atlas_size[0] == size_before[0] and state.atlas_size[1] == size_before[1]);
    try testing.expectEqual(textures, gpu.gpu_counters.textures_created);
    try testing.expectEqual(violations, gpu.gpu_counters.violations);
    // Inside the compose window it refuses.
    gpu.Guard.compose_open = true;
    defer gpu.Guard.compose_open = false;
    try testing.expectError(error.Scene3dPreparedWhileComposing, rig.drawer.prepareLights(.{}));
}

test "a lit scene of skinned geometry builds no unlit skinned pipeline" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const skinned_bytes = try fixture.skinnedBlob(a, false, strip_color);
    defer a.free(skinned_bytes);
    const model = try rig.drawer.loadMesh(skinned_bytes, null);
    const pal = try fixture.palette(a, false, 0.3, 0);
    defer a.free(pal);
    const list = [_]gpu.Instance3d{.{ .mesh = model, .skin = pal }};
    const cam = lookCamera(Vec3.init(0, 1, 5), Vec3.init(0, 1, 0));
    var lamp = [_]gpu.Light3d{.{ .position = .{ 0, 2, 3 }, .range = 8 }};
    try shoot(rig, .{ .camera = cam, .instances = &list, .lights = &lamp });
    try testing.expectEqual(@as(u32, 0), rig.drawer.scene.anim_mask);
    try testing.expect(rig.drawer.scene3dStats().skinned == 1);
    try shoot(rig, .{ .camera = cam, .instances = &list });
    try testing.expect(rig.drawer.scene.anim_mask != 0);
}

test "the sun's shadow fades over a tenth of the depth span, however far the near plane is" {
    var rig = try Cpu.init(testing.allocator);
    defer rig.h.deinit();
    var cam = g3.Camera.ortho(30, 1.6, 85, 155, .metal);
    cam.lookAt(Vec3.init(0, 70, 100), Vec3.zero, Vec3.unit_y);
    const list = [_]gpu.Instance3d{.{ .mesh = rig.cube }};
    _ = try rig.prepare(.{ .camera = cam, .instances = &list, .shadows = .{ .cascades = 2 } });
    const info = rig.h.inner.scene.scenes.items[0].lit_extra.sun_shadow;
    // Max depth is the far plane, 155; the fade is its last tenth of the span from the near plane (85): 148 to 155.
    try testing.expectApproxEqAbs(@as(f32, 155), info[2], 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 148), info[1], 1e-3);
    // A perspective camera with a small near plane fades over the last tenth of its (about) distance as before.
    _ = try rig.prepare(.{ .camera = cpuCamera(), .instances = &list, .shadows = .{ .cascades = 2, .max_distance = 50 } });
    const p = rig.h.inner.scene.scenes.items[0].lit_extra.sun_shadow;
    try testing.expectApproxEqAbs(@as(f32, 50), p[2], 1e-3);
    try testing.expect(p[1] > 45 and p[1] < 46);
}

test "the largest shadow settings are fitted under the atlas cap" {
    var rig = try Cpu.init(testing.allocator);
    defer rig.h.deinit();
    var lights: [8]gpu.Light3d = undefined;
    for (&lights, 0..) |*l, i| l.* = .{ .kind = if (i < 4) .spot else .point, .position = .{ @as(f32, @floatFromInt(i)) - 4, 3, 0 }, .range = 6, .shadow = true };
    const list = [_]gpu.Instance3d{.{ .mesh = rig.cube }};
    const stats = try rig.prepare(.{ .camera = cpuCamera(), .instances = &list, .lights = &lights, .shadows = .{ .cascades = 4, .sun_resolution = 4096, .light_resolution = 2048, .spots = 4, .points = 4 } });
    try testing.expectEqual(@as(u32, 1), stats.shadow_resolution_clamped);
    try testing.expect(rig.h.inner.scene.atlas_need[0] <= 8192 and rig.h.inner.scene.atlas_need[1] <= 8192);
    try testing.expect(rig.h.inner.scene.atlas_need[0] >= 64);
    // A cap the settings fit under changes nothing.
    const fits = try rig.prepare(.{ .camera = cpuCamera(), .instances = &list, .lights = &lights, .shadows = .{ .cascades = 2, .sun_resolution = 1024, .light_resolution = 512 } });
    try testing.expectEqual(@as(u32, 0), fits.shadow_resolution_clamped);
}

test "shadow views batch by mesh and reuse caster records" {
    var rig = try Cpu.init(testing.allocator);
    defer rig.h.deinit();
    const a = testing.allocator;
    const sphere_bytes = try host.shapes.sphere(a, 0.5, 8, 4, .{}, &.{});
    defer a.free(sphere_bytes);
    const sphere = try rig.h.loadMesh(sphere_bytes, null);
    const list = try a.alloc(gpu.Instance3d, 3000);
    defer a.free(list);
    for (list, 0..) |*inst, i| inst.* = .{ .mesh = if (i % 3 == 0) sphere else rig.cube, .world = Mat4.translation(Vec3.init(@as(f32, @floatFromInt(i % 60)) * 0.2 - 6, 0.5, @as(f32, @floatFromInt(i / 60)) * 0.2 - 5)) };
    const stats = try rig.prepare(.{ .camera = cpuCamera(), .instances = list, .shadows = .{ .cascades = 2 } });
    // Two meshes, one primitive each: two draws per cascade, at most.
    try testing.expectEqual(@as(u32, 2 * 2), stats.shadow_draws);
    try testing.expect(stats.shadow_casters_cascade[0] > 1000);
    const state = &rig.h.inner.scene;
    const references: usize = stats.shadow_casters_cascade[0] + stats.shadow_casters_cascade[1];
    try testing.expect(references > list.len);
    try testing.expectEqual(references * @sizeOf(u32), stats.shadow_index_bytes);
    try testing.expect(stats.shadow_record_bytes <= list.len * 96);
    const first, const second = state.shadow_views.items[0..2].*;
    const first_indices = state.caster_indices.items[0..stats.shadow_casters_cascade[0]];
    const second_indices = state.caster_indices.items[stats.shadow_casters_cascade[0]..];
    try testing.expectEqual(@as(u32, 0), state.shadow_draws.items[first.draws_begin].first);
    try testing.expectEqual(stats.shadow_casters_cascade[0], state.shadow_draws.items[second.draws_begin].first);
    var matched: usize = 0;
    for (second_indices) |index| {
        if (std.mem.indexOfScalar(u32, first_indices, index) != null) matched += 1;
    }
    try testing.expect(matched >= references - list.len);
}

// -- the CPU half: budgets, caps and counters ------------------------------------------------------------------------

const Cpu = struct {
    h: gpu.HeadlessDrawer,
    cube: gpu.MeshId,

    fn init(a: std.mem.Allocator) !Cpu {
        var h = try gpu.HeadlessDrawer.init(a, .{ .max_quads = 16 });
        errdefer h.deinit();
        const bytes = try host.shapes.cube(a, 1, .{}, &.{});
        defer a.free(bytes);
        const cube = try h.loadMesh(bytes, null);
        return .{ .h = h, .cube = cube };
    }

    fn prepare(c: *Cpu, scene: gpu.Scene3d) !gpu.Scene3dStats {
        const layers = [_]gpu.Layer{.{ .scene3d = scene }};
        _ = try c.h.prepare(256, 256, .{ .layers = &layers });
        return c.h.scene3dStats();
    }
};

fn cpuCamera() g3.Camera {
    return lookCamera(Vec3.init(0, 8, 10), Vec3.zero);
}

test "lights over the cap are dropped and counted; invalid and off-screen lights are not visible" {
    var rig = try Cpu.init(testing.allocator);
    defer rig.h.deinit();
    const a = testing.allocator;
    const lights = try a.alloc(gpu.Light3d, lights_cap + 10);
    defer a.free(lights);
    for (lights, 0..) |*l, i| l.* = .{ .position = .{ @as(f32, @floatFromInt(i % 8)) - 4, 1, 0 }, .range = 2 };
    lights[3].range = -1;
    lights[4].position = .{ 1000, 0, 0 };
    lights[5].intensity = std.math.nan(f32);
    const stats = try rig.prepare(.{ .camera = cpuCamera(), .lighting = .{}, .lights = lights });
    try testing.expectEqual(@as(u32, @intCast(lights.len)), stats.lights_submitted);
    try testing.expectEqual(@as(u32, 10), stats.lights_dropped);
    try testing.expectEqual(@as(u32, lights_cap - 3), stats.lights_visible);
}

test "a crowded cluster overflows and is counted" {
    var rig = try Cpu.init(testing.allocator);
    defer rig.h.deinit();
    var lights: [100]gpu.Light3d = undefined;
    for (&lights) |*l| l.* = .{ .position = .{ 0, 0, 0 }, .range = 0.5 };
    const stats = try rig.prepare(.{ .camera = cpuCamera(), .lights = &lights });
    try testing.expect(stats.cluster_overflows >= 1);
    try testing.expectEqual(@as(u32, 100), stats.lights_visible);
}

test "shadow budgets: lights past the spot and point budget draw unshadowed and are counted" {
    var rig = try Cpu.init(testing.allocator);
    defer rig.h.deinit();
    var lights: [9]gpu.Light3d = undefined;
    for (&lights, 0..) |*l, i| l.* = .{
        .kind = if (i < 5) .spot else .point,
        .position = .{ @as(f32, @floatFromInt(i)) - 4, 3, 0 },
        .direction = .{ 0, -1, 0 },
        .range = 6,
        .shadow = true,
    };
    const list = [_]gpu.Instance3d{.{ .mesh = rig.cube }};
    const stats = try rig.prepare(.{ .camera = cpuCamera(), .lighting = .{ .sun = null }, .instances = &list, .lights = &lights, .shadows = .{ .spots = 2, .points = 1, .cascades = 1 } });
    // Five spots ask for two maps, four points for one cube of six faces; the sun is off, so no cascade.
    try testing.expectEqual(@as(u32, 3 + 3), stats.shadow_lights_over_budget);
    try testing.expectEqual(@as(u32, 2 + 6), stats.shadow_views);
    try testing.expectEqual(@as(u32, 0), stats.shadow_casters_cascade[0]);
    try testing.expect(stats.shadow_casters_lights >= 1 and stats.shadow_draws >= 1);
}

test "a scene without lights and without shadows is untouched: no lit data, no shadow views" {
    var rig = try Cpu.init(testing.allocator);
    defer rig.h.deinit();
    const list = [_]gpu.Instance3d{.{ .mesh = rig.cube }};
    const stats = try rig.prepare(.{ .camera = cpuCamera(), .instances = &list });
    try testing.expectEqual(@as(u32, 0), stats.lights_submitted);
    try testing.expectEqual(@as(u32, 0), stats.shadow_views);
    try testing.expectEqual(@as(usize, 0), rig.h.inner.scene.lit.items.len);
    try testing.expect(!rig.h.inner.scene.scenes.items[0].lit);
    // Shadow settings alone do not light a scene that has no sun and no lights.
    const with_shadows = try rig.prepare(.{ .camera = cpuCamera(), .instances = &list, .lighting = .{ .sun = null }, .shadows = .{} });
    try testing.expectEqual(@as(u32, 0), with_shadows.shadow_views);
    try testing.expect(!rig.h.inner.scene.scenes.items[0].lit);
}

test "the lit CPU build allocates nothing once warm" {
    var counter = std.testing.FailingAllocator.init(testing.allocator, .{});
    var h = try gpu.HeadlessDrawer.init(counter.allocator(), .{ .max_quads = 16 });
    defer h.deinit();
    const bytes = try host.shapes.cube(testing.allocator, 1, .{}, &.{});
    defer testing.allocator.free(bytes);
    const cube = try h.loadMesh(bytes, null);
    var list: [50]gpu.Instance3d = undefined;
    for (&list, 0..) |*inst, i| inst.* = .{ .mesh = cube, .world = Mat4.translation(Vec3.init(@as(f32, @floatFromInt(i % 10)) - 5, 0.5, @as(f32, @floatFromInt(i / 10)) - 2)) };
    var lights: [200]gpu.Light3d = undefined;
    for (&lights, 0..) |*l, i| l.* = .{ .position = .{ @as(f32, @floatFromInt(i % 20)) * 0.5 - 5, 1, @as(f32, @floatFromInt(i / 20)) - 4 }, .range = 3, .shadow = i < 6 };
    const layers = [_]gpu.Layer{.{ .scene3d = .{ .camera = cpuCamera(), .instances = &list, .lights = &lights, .shadows = .{ .cascades = 2 } } }};
    // The same scene with every light piled on one point: its clusters overflow and are ranked.
    var piled: [200]gpu.Light3d = undefined;
    for (&piled, &lights) |*p, l| p.* = .{ .position = .{ 0, 1, 0 }, .range = 3, .intensity = 0.1 + 0.01 * l.position[0] * l.position[0], .shadow = l.shadow };
    const crowded = [_]gpu.Layer{.{ .scene3d = .{ .camera = cpuCamera(), .instances = &list, .lights = &piled, .shadows = .{ .cascades = 2 } } }};
    for (0..3) |_| {
        _ = try h.prepare(256, 256, .{ .layers = &layers });
        _ = try h.prepare(256, 256, .{ .layers = &crowded });
    }
    try testing.expect(h.scene3dStats().cluster_overflows > 0);
    const allocations = counter.allocations;
    const resizes = counter.resize_index;
    for (0..8) |_| {
        _ = try h.prepare(256, 256, .{ .layers = &layers });
        _ = try h.prepare(256, 256, .{ .layers = &crowded });
        try testing.expect(h.scene3dStats().cluster_overflows > 0);
    }
    try testing.expectEqual(allocations, counter.allocations);
    try testing.expectEqual(resizes, counter.resize_index);
}

test "scene effect sees exactly the assigned local shadows and their packed slice IDs" {
    const hooks = gpu.hooks3d;
    const Probe = struct {
        transfer: *sdl.SDL_GPUTransferBuffer,
        shadows: [4]hooks.LocalLightShadow = undefined,
        count: usize = 0,
        copied: bool = false,

        fn accept(owner: *anyopaque, _: *const anyopaque, p: *const hooks.SceneParams, _: hooks.PayloadWriter) gpu.hook.AcceptError!?hooks.Needs {
            const self: *@This() = @ptrCast(@alignCast(owner));
            testing.expect(p.local_light_shadows.len <= self.shadows.len) catch @panic("too many local light shadows");
            self.count = p.local_light_shadows.len;
            @memcpy(self.shadows[0..self.count], p.local_light_shadows);
            return .{};
        }

        fn ensure(_: *anyopaque, _: *const hooks.EnsureParams) gpu.hook.Error!void {}

        fn draw(owner: *anyopaque, _: []align(16) const u8, p: *const hooks.PassParams) void {
            const self: *@This() = @ptrCast(@alignCast(owner));
            const lit = p.lit orelse return;
            const copy = sdl.SDL_BeginGPUCopyPass(p.cmd) orelse return;
            sdl.SDL_DownloadFromGPUBuffer(copy, &.{
                .buffer = lit.lights,
                .offset = lit.info[0] * 16,
                .size = 4 * 64,
            }, &.{ .transfer_buffer = self.transfer, .offset = 0 });
            sdl.SDL_EndGPUCopyPass(copy);
            self.copied = true;
        }

        const vtable: hooks.VTable = .{ .tag = hooks.typeTag(u32), .accept = accept, .ensure = ensure, .draw = draw };
    };

    const rig = try Rig.init(testing.allocator);
    defer rig.deinit(testing.allocator);
    const transfer = sdl.SDL_CreateGPUTransferBuffer(rig.device.handle, &.{ .usage = sdl.SDL_GPU_TRANSFERBUFFERUSAGE_DOWNLOAD, .size = 4 * 64 }) orelse return error.TransferCreate;
    defer sdl.SDL_ReleaseGPUTransferBuffer(rig.device.handle, transfer);
    var probe: Probe = .{ .transfer = transfer };
    const settings: u32 = 0;
    const effects = [_]hooks.SceneEffect{.{ .owner = &probe, .settings = &settings, .tag = hooks.typeTag(u32), .vtable = &Probe.vtable }};
    const lights = [_]gpu.Light3d{
        .{ .position = .{ 500, 2, 0 }, .range = 8, .shadow = true },
        .{ .kind = .spot, .position = .{ 0, 4, 0 }, .range = 8, .shadow = true },
        .{ .kind = .spot, .position = .{ 1, 4, 0 }, .range = 8, .shadow = true },
        .{ .position = .{ 0, 2, 0 }, .range = 8, .shadow = true },
        .{ .position = .{ 1, 2, 0 }, .range = 8, .shadow = true },
    };
    const list = [_]gpu.Instance3d{ground(rig)};
    var scene: gpu.Scene3d = .{
        .clear = .{ .color_depth = grey },
        .camera = lookCamera(Vec3.init(0, 9, 8), Vec3.zero),
        .lighting = dark,
        .instances = &list,
        .lights = &lights,
        .shadows = .{ .spots = 1, .points = 1, .light_resolution = 128 },
        .effects = &effects,
    };
    for ([_]u32{ 0, 2 }) |cascades| {
        if (cascades > 0) {
            scene.lighting.sun = .{ .direction = .{ 0, -1, -1 } };
            scene.shadows.?.cascades = @intCast(cascades);
            scene.shadows.?.sun_resolution = 128;
        }
        probe.copied = false;
        try shoot(rig, scene);
        try testing.expectEqual(@as(usize, 2), probe.count);
        try testing.expectEqual(@as(u32, 1), probe.shadows[0].light_index);
        try testing.expectEqual(@as(u32, 3), probe.shadows[1].light_index);
        try testing.expect(probe.copied);
        try testing.expectEqual(cascades, probe.shadows[0].first_slice);
        try testing.expectEqual(cascades + 1, probe.shadows[1].first_slice);
        {
            const values: *align(1) const [64]f32 = @ptrCast(sdl.SDL_MapGPUTransferBuffer(rig.device.handle, transfer, false) orelse return error.TransferMap);
            defer sdl.SDL_UnmapGPUTransferBuffer(rig.device.handle, transfer);
            try testing.expectEqual(@as(f32, @floatFromInt(probe.shadows[0].first_slice)), values[13]);
            try testing.expectEqual(@as(f32, @floatFromInt(probe.shadows[1].first_slice)), values[2 * 16 + 13]);
            try testing.expectEqual(@as(f32, -1), values[16 + 13]);
            try testing.expectEqual(@as(f32, -1), values[3 * 16 + 13]);
        }
    }
    scene.shadows.?.spots = 0;
    scene.shadows.?.points = 0;
    try shoot(rig, scene);
    try testing.expectEqual(@as(usize, 0), probe.count);
    scene.shadows = null;
    try shoot(rig, scene);
    try testing.expectEqual(@as(usize, 0), probe.count);
}

test "two neighbouring crowded cells keep the same strong lights, so no seam shows between them" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    // A top-down orthographic view 16 m high: the 16 x 16 cluster grid has one metre per cell, and the cell edge is at x = 0.
    var cam = g3.Camera.ortho(16, 1.0, 1, 40, .metal);
    cam.lookAt(Vec3.init(0, 20, 0), Vec3.zero, Vec3.init(0, 0, -1));
    const list = [_]gpu.Instance3d{ground(rig)};
    // 60 faint lights submitted first reach only the cell left of the edge; 50 strong ones piled on the edge reach both. Both cells
    // hold more than 48, and the first 48 in submission order would be the faint ones on the left and the strong ones on the right.
    var lights: [110]gpu.Light3d = undefined;
    for (lights[0..60], 0..) |*l, i| l.* = .{ .position = .{ -1.5, 1, -2 + 0.07 * @as(f32, @floatFromInt(i)) }, .range = 1.2, .intensity = 0.001 };
    for (lights[60..]) |*l| l.* = .{ .position = .{ 0, 1, 0 }, .range = 2.5, .intensity = 0.05 };
    try shoot(rig, .{ .camera = cam, .clear = .{ .color_depth = grey }, .lighting = dark, .instances = &list, .lights = &lights });
    try testing.expect(rig.drawer.scene3dStats().cluster_overflows >= 2);
    for ([_]f32{ -0.5, 0, 0.5 }) |z| {
        const left = lumAt(rig, cam, Vec3.init(-0.1, 0, z));
        const right = lumAt(rig, cam, Vec3.init(0.1, 0, z));
        try testing.expect(left > 20 and right > 20);
        try testing.expect(@abs(left - right) < 4);
    }
}
