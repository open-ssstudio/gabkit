//! Ambient occlusion and depth of field (docs/3d.md "Ambient occlusion", "Depth of field"): the CPU half on a `HeadlessDrawer`
//! (acceptance, refusal, stats) and the GPU pixels (lavapipe in CI): the occlusion darkens a contact and a corner and leaves an
//! open plane and direct light alone, perspective and orthographic; the depth of field keeps the focused pixels exact and blurs
//! the rest (lens, band, plane); pre-warming, steady-state allocation and creation freedom.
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

fn lum(c: [3]u8) f32 {
    return (@as(f32, @floatFromInt(c[0])) + @as(f32, @floatFromInt(c[1])) + @as(f32, @floatFromInt(c[2]))) / 3.0;
}

fn box(mesh: gpu.MeshId, c: Vec3, s: Vec3) gpu.Instance3d {
    return .{ .mesh = mesh, .world = Mat4.fromTrs(.{ .translation = c, .scale = s }) };
}

fn perspective(eye: Vec3, target: Vec3) g3.Camera {
    var cam = g3.Camera.perspective(0.9, 1.0, 0.1, 100, .metal);
    cam.lookAt(eye, target, Vec3.unit_y);
    return cam;
}

fn orthographic(eye: Vec3, target: Vec3) g3.Camera {
    var cam = g3.Camera.ortho(8, 1.0, 0.1, 100, .metal);
    cam.lookAt(eye, target, Vec3.unit_y);
    return cam;
}

fn lumAt(rig: *const Rig, cam: g3.Camera, p: Vec3) f32 {
    const s = cam.project(p, .{ .width = size, .height = size }).?;
    return lum(rig.px(@intFromFloat(s.x), @intFromFloat(s.y)));
}

fn shoot(rig: *Rig, scene: gpu.Scene3d) !void {
    const layers = [_]gpu.Layer{.{ .scene3d = scene }};
    try rig.render(.{ .layers = &layers });
}

fn skipIfNoAo(rig: *const Rig) !void {
    if (rig.drawer.aoInfo().state == .unsupported) return error.SkipZigTest;
}

/// White surfaces under flat ambient: what the picture shows is the ambient term, which is what the occlusion scales.
const ambient: gpu.Lighting3d = .{ .sun = null, .ambient = .{ .flat = .{ 0.8, 0.8, 0.8 } } };

/// A ground slab (top at y = 0) and a pillar standing on it.
fn pillarScene(rig: *const Rig, list: *[2]gpu.Instance3d) void {
    list[0] = box(rig.cube, Vec3.init(0, -0.1, 0), Vec3.init(40, 0.2, 40));
    list[1] = box(rig.cube, Vec3.init(0, 1, 0), Vec3.init(1, 2, 1));
    list[1].tint = .{ 0.5, 0.5, 0.5, 1 };
}

fn occlusionCase(rig: *Rig, cam: g3.Camera, contact: Vec3, open: Vec3, half: bool) !void {
    var list: [2]gpu.Instance3d = undefined;
    pillarScene(rig, &list);
    var scene: gpu.Scene3d = .{ .camera = cam, .clear = .{ .color_depth = black }, .lighting = ambient, .instances = &list };
    try shoot(rig, scene);
    const off_contact = lumAt(rig, cam, contact);
    const off_open = lumAt(rig, cam, open);
    try testing.expect(off_contact > 50);
    scene.ao = .{ .radius = 0.6, .intensity = 2, .half_resolution = half };
    try shoot(rig, scene);
    try skipIfNoAo(rig);
    try testing.expectEqual(@as(u32, 1), rig.drawer.scene3dStats().ao_scenes);
    try testing.expectEqual(@as(u32, 6), rig.drawer.scene3dStats().ao_passes);
    try testing.expect(rig.drawer.aoInfo().bytes > 0);
    // The contact, and the pillar's base seen from the camera, darken; the open ground does not move.
    try testing.expect(lumAt(rig, cam, contact) < off_contact * 0.95);
    try testing.expectApproxEqAbs(off_open, lumAt(rig, cam, open), off_open * 0.03);
    // With the occlusion off again the picture is the first one's.
    scene.ao = null;
    try shoot(rig, scene);
    try testing.expectApproxEqAbs(off_contact, lumAt(rig, cam, contact), 0.01);
}

test "occlusion darkens a contact and leaves open ground alone: perspective, half and full resolution" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const cam = perspective(Vec3.init(0, 3, 6), Vec3.init(0, 0.3, 0));
    for ([2]bool{ true, false }) |half|
        try occlusionCase(rig, cam, Vec3.init(0, 0, 0.58), Vec3.init(1.2, 0, 3), half);
}

/// The summed luminance of the picture the rig just drew.
fn totalLum(rig: *const Rig) f64 {
    var sum: f64 = 0;
    for (0..size) |y| for (0..size) |x| {
        sum += lum(rig.px(x, y));
    };
    return sum;
}

/// How much the occlusion darkens the whole picture (0 to 1) with `radius` at one resolution: the random slice rotation differs
/// between the two resolutions, so a sum over the picture is compared, not one pixel.
fn darkening(rig: *Rig, cam: g3.Camera, radius: f32, half: bool) !f64 {
    var list: [2]gpu.Instance3d = undefined;
    pillarScene(rig, &list);
    var scene: gpu.Scene3d = .{ .camera = cam, .clear = .{ .color_depth = black }, .lighting = ambient, .instances = &list };
    try shoot(rig, scene);
    const off = totalLum(rig);
    scene.ao = .{ .radius = radius, .intensity = 2, .half_resolution = half };
    try shoot(rig, scene);
    try skipIfNoAo(rig);
    return 1 - totalLum(rig) / off;
}

test "a radius of a few pixels darkens as much at half resolution as at full" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    // 8 world units over 128 pixels: 16 pixels a unit, so these radii are 2.4 to 6.4 pixels, less than the 2 pixel step of the
    // half-resolution lattice's taps would allow.
    const cam = orthographic(Vec3.init(6, 6, 6), Vec3.zero);
    for ([_]f32{ 0.15, 0.2, 0.3, 0.4 }) |radius| {
        const full = try darkening(rig, cam, radius, false);
        const half = try darkening(rig, cam, radius, true);
        try testing.expect(full > 0.002);
        try testing.expect(half > full * 0.8);
    }
}

test "every occlusion level darkens a contact, and changing the level between frames keeps the textures" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const cam = perspective(Vec3.init(0, 3, 6), Vec3.init(0, 0.3, 0));
    const contact = Vec3.init(0, 0, 0.58);
    var list: [2]gpu.Instance3d = undefined;
    pillarScene(rig, &list);
    var scene: gpu.Scene3d = .{ .camera = cam, .clear = .{ .color_depth = black }, .lighting = ambient, .instances = &list };
    try shoot(rig, scene);
    const off_contact = lumAt(rig, cam, contact);
    var textures: [4]?*sdl.SDL_GPUTexture = undefined;
    var created: u64 = 0;
    for ([_]gpu.AoQuality3d{ .low, .medium, .high, .ultra, .low }, 0..) |q, k| {
        scene.ao = .{ .radius = 0.6, .intensity = 2, .quality = q };
        try shoot(rig, scene);
        try skipIfNoAo(rig);
        try testing.expect(lumAt(rig, cam, contact) < off_contact * 0.95);
        // The same four textures every frame, and none created after the first occlusion frame.
        if (k == 0) {
            textures = rig.drawer.scene.ao_tex;
            created = gpu.gpu_counters.textures_created;
        } else {
            try testing.expectEqualSlices(?*sdl.SDL_GPUTexture, &textures, &rig.drawer.scene.ao_tex);
            try testing.expectEqual(created, gpu.gpu_counters.textures_created);
        }
    }
}

test "occlusion darkens a contact and leaves open ground alone: orthographic" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const cam = orthographic(Vec3.init(6, 6, 6), Vec3.zero);
    for ([2]bool{ true, false }) |half|
        try occlusionCase(rig, cam, Vec3.init(0.62, 0, 0.62), Vec3.init(-2, 0, 2), half);
}

test "occlusion works for an orthographic camera with a negative near plane, where view depths reach 0 and below" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    // The eye sits next to the contact, so the contact, the pillar and part of the floor lie at view depths of 0 or below.
    var cam = g3.Camera.ortho(8, 1.0, -50, 50, .metal);
    cam.lookAt(Vec3.init(0.3, 0.3, 0.3), Vec3.zero, Vec3.unit_y);
    for ([2]bool{ true, false }) |half|
        try occlusionCase(rig, cam, Vec3.init(0.62, 0, 0.62), Vec3.init(-2, 0, 2), half);
}

/// The occlusion of a floor and a pillar with `extra` drawn as well (the luminance of the floor next to the pillar's base).
fn contactLum(rig: *Rig, cam: g3.Camera, extra: []const gpu.Instance3d, ao: bool) !f32 {
    var list: [3]gpu.Instance3d = undefined;
    pillarScene(rig, list[0..2]);
    for (extra, 0..) |e, i| list[2 + i] = e;
    var scene: gpu.Scene3d = .{ .camera = cam, .clear = .{ .color_depth = black }, .lighting = ambient, .instances = list[0 .. 2 + extra.len] };
    if (ao) scene.ao = .{ .radius = 0.6, .intensity = 2 };
    try shoot(rig, scene);
    if (ao) try skipIfNoAo(rig);
    return lumAt(rig, cam, Vec3.init(0, 0, 0.58));
}

test "the depth prepass culls like the colour pass: a back-facing single-sided quad in front of a contact does not hide its occlusion" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const cam = perspective(Vec3.init(0, 3, 6), Vec3.init(0, 0.3, 0));
    const open = try contactLum(rig, cam, &.{}, false);
    const dark = try contactLum(rig, cam, &.{}, true);
    try testing.expect(dark < open * 0.95);
    // A plane facing down, 1 m up on the line of sight to the contact: the colour pass culls it (the picture is the same), so the
    // prepass must not store its depth either.
    const bytes = try host.shapes.plane(a, 1, 1, .{ .metallic = 0, .roughness = 1 }, &.{});
    defer a.free(bytes);
    const plane = try rig.drawer.loadMesh(bytes, null);
    const flip = g3.Quat.fromAxisAngle(Vec3.unit_x, std.math.pi);
    const down: gpu.Instance3d = .{ .mesh = plane, .world = Mat4.fromTrs(.{ .translation = Vec3.init(0, 1, 2.4), .rotation = flip, .scale = Vec3.init(3, 1, 3) }) };
    try testing.expectApproxEqAbs(open, try contactLum(rig, cam, &.{down}, false), 0.01);
    try testing.expectApproxEqAbs(dark, try contactLum(rig, cam, &.{down}, true), dark * 0.02 + 0.5);
    // Facing the camera it does hide it (the same plane, no flip): the contact is no longer what the camera sees.
    var up = down;
    up.world = Mat4.fromTrs(.{ .translation = Vec3.init(0, 1, 2.4), .scale = Vec3.init(3, 1, 3) });
    try testing.expect(try contactLum(rig, cam, &.{up}, true) != dark);
}

test "an alpha-tested material whose alpha is cut out does not occlude in the prepass" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const cam = perspective(Vec3.init(0, 3, 6), Vec3.init(0, 0.3, 0));
    const dark = try contactLum(rig, cam, &.{}, true);
    // Both sides, so the quad is a double-sided mask variant whichever way it faces; its alpha is below the cutoff everywhere.
    const bytes = try host.shapes.plane(a, 1, 1, .{ .metallic = 0, .roughness = 1, .alpha_mode = .mask, .alpha_cutoff = 0.5, .base_color = .{ 1, 1, 1, 0 }, .double_sided = true }, &.{});
    defer a.free(bytes);
    const plane = try rig.drawer.loadMesh(bytes, null);
    const cut: gpu.Instance3d = .{ .mesh = plane, .world = Mat4.fromTrs(.{ .translation = Vec3.init(0, 1, 2.4), .scale = Vec3.init(3, 1, 3) }) };
    try testing.expectApproxEqAbs(dark, try contactLum(rig, cam, &.{cut}, true), dark * 0.02 + 0.5);
    // The same quad opaque does hide the contact's occlusion (it is the surface the camera sees... through the mask path).
    const solid_bytes = try host.shapes.plane(a, 1, 1, .{ .metallic = 0, .roughness = 1, .alpha_mode = .mask, .alpha_cutoff = 0.5, .double_sided = true }, &.{});
    defer a.free(solid_bytes);
    const solid_plane = try rig.drawer.loadMesh(solid_bytes, null);
    var whole = cut;
    whole.mesh = solid_plane;
    try testing.expect(try contactLum(rig, cam, &.{whole}, true) > dark + 1);
}

/// A wall 3 m behind a floating box, seen from above: the wall's crease with the floor is dark, the box's face is open. At half
/// resolution the dark texels beside the box's vertical edge must not leak onto its face.
fn silhouetteRow(rig: *Rig, half: bool, face: *[8]f32, wall: *f32) !void {
    const wall_ground = box(rig.cube, Vec3.init(0, -0.1, 0), Vec3.init(40, 0.2, 40));
    const back = box(rig.cube, Vec3.init(0, 3, -3.1), Vec3.init(40, 6, 0.2));
    const floating = box(rig.cube, Vec3.init(0, 2, 0), Vec3.init(1, 2, 1));
    const list = [_]gpu.Instance3d{ wall_ground, back, floating };
    const cam = perspective(Vec3.init(0, 6, 6), Vec3.init(0, 1, 0));
    const scene: gpu.Scene3d = .{ .camera = cam, .clear = .{ .color_depth = black }, .lighting = ambient, .instances = &list, .ao = .{ .radius = 1.2, .intensity = 3, .half_resolution = half } };
    try shoot(rig, scene);
    try skipIfNoAo(rig);
    const row: usize = @intFromFloat(cam.project(Vec3.init(0, 0.15, -3), .{ .width = size, .height = size }).?.y);
    const edge: usize = @intFromFloat(@round(cam.project(Vec3.init(-0.5, 2.2, 0.5), .{ .width = size, .height = size }).?.x));
    wall.* = lum(rig.px(edge - 8, row));
    for (face, 0..) |*f, k| f.* = lum(rig.px(edge + 2 + k, row));
}

test "the half-resolution upsample keeps the occlusion of one side of a vertical silhouette off the other" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    var reference: [8]f32 = undefined;
    var wall: f32 = 0;
    try silhouetteRow(rig, false, &reference, &wall);
    // The wall beside the box really is occluded here, or the test proves nothing.
    try testing.expect(wall < reference[7] * 0.9);
    var face: [8]f32 = undefined;
    try silhouetteRow(rig, true, &face, &wall);
    try testing.expect(wall < face[7] * 0.9);
    // From the third pixel on, the box's face reads the same as at full resolution: no dark fringe beyond one pixel.
    for (face, reference) |f, r| try testing.expect(f > r * 0.95);
}

test "occlusion scales the ambient term only: direct sun and point light are untouched" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    var list: [2]gpu.Instance3d = undefined;
    pillarScene(rig, &list);
    const cam = perspective(Vec3.init(0, 3, 6), Vec3.init(0, 0.3, 0));
    const sun: gpu.Lighting3d = .{ .sun = .{ .direction = .{ 0.3, -1, -0.6 }, .intensity = 1.5 }, .ambient = .{ .flat = .{ 0, 0, 0 } } };
    var lamp = [_]gpu.Light3d{.{ .position = .{ 1.2, 1, 1.5 }, .range = 8, .intensity = 4 }};
    // The unlit path (a sun, no lights), then the lit path (a light too).
    for ([2][]const gpu.Light3d{ &.{}, &lamp }) |lights| {
        var scene: gpu.Scene3d = .{ .camera = cam, .clear = .{ .color_depth = black }, .lighting = sun, .instances = &list, .lights = lights };
        try shoot(rig, scene);
        const without = rig.pixels;
        scene.ao = .{ .radius = 0.6 };
        try shoot(rig, scene);
        try skipIfNoAo(rig);
        try testing.expectEqual(@as(u32, 1), rig.drawer.scene3dStats().ao_scenes);
        try testing.expectEqualSlices(u8, &without, &rig.pixels);
    }
}

test "a second scene with occlusion in the frame draws without it; zero intensity and no draws are not scenes" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    var list: [2]gpu.Instance3d = undefined;
    pillarScene(rig, &list);
    const cam = perspective(Vec3.init(0, 3, 6), Vec3.init(0, 0.3, 0));
    var scene: gpu.Scene3d = .{ .camera = cam, .clear = .{ .color_depth = black }, .lighting = ambient, .instances = &list, .ao = .{} };
    const layers = [_]gpu.Layer{ .{ .scene3d = scene }, .{ .scene3d = scene } };
    try rig.render(.{ .layers = &layers });
    try skipIfNoAo(rig);
    try testing.expectEqual(@as(u32, 1), rig.drawer.scene3dStats().ao_scenes);
    try testing.expectEqual(@as(u32, 1), rig.drawer.scene3dStats().ao_refused);
    scene.ao = .{ .intensity = 0 };
    try shoot(rig, scene);
    try testing.expectEqual(@as(u32, 0), rig.drawer.scene3dStats().ao_scenes);
    scene.ao = .{ .radius = std.math.nan(f32), .intensity = std.math.inf(f32), .falloff = -1 };
    try shoot(rig, scene);
    try testing.expectEqual(@as(u32, 1), rig.drawer.scene3dStats().ao_scenes);
    scene.instances = &.{};
    try shoot(rig, scene);
    try testing.expectEqual(@as(u32, 0), rig.drawer.scene3dStats().ao_scenes);
}

test "occlusion and depth of field counters on a headless drawer" {
    const a = testing.allocator;
    var h = try gpu.HeadlessDrawer.init(a, .{ .max_quads = 16 });
    defer h.deinit();
    const cam = perspective(Vec3.init(0, 3, 6), Vec3.zero);
    const bytes = try host.shapes.cube(a, 1, .{}, &.{});
    defer a.free(bytes);
    const mesh = try h.loadMesh(bytes, null);
    const list = [_]gpu.Instance3d{box(mesh, Vec3.zero, Vec3.one)};
    const scene: gpu.Scene3d = .{ .camera = cam, .lighting = ambient, .instances = &list, .ao = .{}, .dof = .{ .focus = .{ .lens = .{} } } };
    // Not in a post bracket: the depth of field is ignored, the occlusion is not.
    const layers = [_]gpu.Layer{.{ .scene3d = scene }};
    _ = try h.prepare(128, 128, .{ .layers = &layers });
    try testing.expectEqual(@as(u32, 1), h.scene3dStats().ao_scenes);
    try testing.expectEqual(@as(u32, 0), h.scene3dStats().dof_scenes);
    try testing.expectEqual(@as(u32, 1), h.scene3dStats().dof_ignored);
}

// -- depth of field ---------------------------------------------------------------------------------------------------

fn postRig() !*Rig {
    const rig = try Rig.init(testing.allocator);
    errdefer rig.deinit(testing.allocator);
    try rig.drawer.enablePost(.{ .quality = .medium, .hdr = true });
    return rig;
}

fn shootPost(rig: *Rig, scene: gpu.Scene3d) !void {
    const layers = [_]gpu.Layer{ .post_world, .{ .scene3d = scene }, .{ .post = .{ .tonemap = .none } } };
    try rig.render(.{ .layers = &layers });
}

/// The brightest luminance in column `x` over rows `y0..y1`.
fn peak(rig: *const Rig, x: usize, y0: usize, y1: usize) f32 {
    var best: f32 = 0;
    for (y0..y1) |y| best = @max(best, lum(rig.px(x, y)));
    return best;
}

test "depth of field: a thin lens keeps the focus plane exact and blurs what is far from it" {
    const rig = try postRig();
    defer rig.deinit(testing.allocator);
    // Two bright bars, one at the focus distance and one far behind it.
    const list = [_]gpu.Instance3d{ box(rig.cube, Vec3.init(-0.9, 0, 0), Vec3.init(0.3, 6, 0.1)), box(rig.cube, Vec3.init(2.4, 0, -10), Vec3.init(0.15, 12, 0.1)) };
    const cam = perspective(Vec3.init(0, 0, 6), Vec3.zero);
    const lens: gpu.DofLens3d = .{ .focus_distance = 6, .focal_length = 0.1, .f_number = 0.7, .sensor_height = 0.024 };
    var scene: gpu.Scene3d = .{ .camera = cam, .clear = .{ .color_depth = black }, .lighting = ambient, .instances = &list };
    try shootPost(rig, scene);
    const near = cam.project(Vec3.init(-0.9, 0, 0), .{ .width = size, .height = size }).?;
    const far = cam.project(Vec3.init(2.4, 0, -10), .{ .width = size, .height = size }).?;
    const nx: usize = @intFromFloat(near.x);
    const fx: usize = @intFromFloat(far.x);
    const near_off = rig.px(nx, 64);
    const far_off = peak(rig, fx, 60, 68);
    try testing.expect(lum(near_off) > 100 and far_off > 100);
    scene.dof = .{ .focus = .{ .lens = lens }, .max_radius = 8 };
    try shootPost(rig, scene);
    try testing.expectEqual(@as(u32, 1), rig.drawer.scene3dStats().dof_scenes);
    try testing.expectEqual(@as(u32, 1), rig.drawer.scene3dStats().dof_passes);
    // The focused bar's centre is exactly what it was; the far bar's peak fell.
    try testing.expectEqualSlices(u8, &near_off, &rig.px(nx, 64));
    try testing.expect(peak(rig, fx, 60, 68) < far_off * 0.8);
    // Without a post bracket the same scene is ignored and unchanged.
    try shoot(rig, .{ .camera = cam, .clear = .{ .color_depth = black }, .lighting = ambient, .instances = &list, .dof = scene.dof });
    try testing.expectEqual(@as(u32, 0), rig.drawer.scene3dStats().dof_scenes);
    try testing.expectEqual(@as(u32, 1), rig.drawer.scene3dStats().dof_ignored);
}

test "depth of field: a tilt-shift band is sharp in its band and blurred outside it" {
    const rig = try postRig();
    defer rig.deinit(testing.allocator);
    // One tall bar across the whole view, orthographic.
    const list = [_]gpu.Instance3d{box(rig.cube, Vec3.zero, Vec3.init(0.4, 30, 0.2))};
    const cam = orthographic(Vec3.init(0, 0, 10), Vec3.zero);
    var scene: gpu.Scene3d = .{ .camera = cam, .clear = .{ .color_depth = black }, .lighting = ambient, .instances = &list };
    try shootPost(rig, scene);
    const mid_off = rig.px(size / 2, size / 2);
    const top_off = peak(rig, size / 2, 8, 20);
    try testing.expect(lum(mid_off) > 100 and top_off > 100);
    scene.dof = .{ .focus = .{ .band = .{ .center = 0.5, .half_width = 0.1, .falloff = 0.2 } }, .max_radius = 6 };
    try shootPost(rig, scene);
    try testing.expectEqualSlices(u8, &mid_off, &rig.px(size / 2, size / 2));
    try testing.expect(peak(rig, size / 2, 8, 20) < top_off * 0.9);
    // The bottom blurs as well (in front of the band).
    try testing.expect(peak(rig, size / 2, 108, 120) < top_off * 0.9);
}

test "depth of field: a world focus plane is sharp at the plane and blurred away from it" {
    const rig = try postRig();
    defer rig.deinit(testing.allocator);
    const list = [_]gpu.Instance3d{ box(rig.cube, Vec3.init(-0.9, 0, 0), Vec3.init(0.3, 6, 0.1)), box(rig.cube, Vec3.init(2.4, 0, -10), Vec3.init(0.15, 12, 0.1)) };
    const cam = perspective(Vec3.init(0, 0, 6), Vec3.zero);
    var scene: gpu.Scene3d = .{ .camera = cam, .clear = .{ .color_depth = black }, .lighting = ambient, .instances = &list };
    try shootPost(rig, scene);
    const near = cam.project(Vec3.init(-0.9, 0, 0), .{ .width = size, .height = size }).?;
    const far = cam.project(Vec3.init(2.4, 0, -10), .{ .width = size, .height = size }).?;
    const nx: usize = @intFromFloat(near.x);
    const fx: usize = @intFromFloat(far.x);
    const near_off = rig.px(nx, 64);
    const far_off = peak(rig, fx, 60, 68);
    scene.dof = .{ .focus = .{ .plane = .{ .point = .{ 0, 0, 0 }, .normal = .{ 0, 0, 1 }, .half_width = 0.5, .falloff = 3 } }, .max_radius = 8 };
    try shootPost(rig, scene);
    try testing.expectEqualSlices(u8, &near_off, &rig.px(nx, 64));
    try testing.expect(peak(rig, fx, 60, 68) < far_off * 0.8);
}

test "depth of field: every level keeps the focus exact and blurs the far, and the half-size targets follow the level" {
    const rig = try postRig();
    defer rig.deinit(testing.allocator);
    try checkLevels(rig);
}

test "depth of field: the levels also run on an RGBA8 world target" {
    const rig = try Rig.init(testing.allocator);
    defer rig.deinit(testing.allocator);
    try rig.drawer.enablePost(.{ .quality = .medium, .hdr = false });
    try checkLevels(rig);
}

fn checkLevels(rig: *Rig) !void {
    const list = [_]gpu.Instance3d{ box(rig.cube, Vec3.init(-0.9, 0, 0), Vec3.init(0.3, 6, 0.1)), box(rig.cube, Vec3.init(2.4, 0, -10), Vec3.init(0.15, 12, 0.1)) };
    const cam = perspective(Vec3.init(0, 0, 6), Vec3.zero);
    var scene: gpu.Scene3d = .{ .camera = cam, .clear = .{ .color_depth = black }, .lighting = ambient, .instances = &list };
    try shootPost(rig, scene);
    const near = cam.project(Vec3.init(-0.9, 0, 0), .{ .width = size, .height = size }).?;
    const far = cam.project(Vec3.init(2.4, 0, -10), .{ .width = size, .height = size }).?;
    const nx: usize = @intFromFloat(near.x);
    const fx: usize = @intFromFloat(far.x);
    const near_off = rig.px(nx, 64);
    const far_off = peak(rig, fx, 60, 68);
    const focus: gpu.DofFocus3d = .{ .plane = .{ .point = .{ 0, 0, 0 }, .normal = .{ 0, 0, 1 }, .half_width = 0.5, .falloff = 3 } };
    var created_by_switch: u64 = 1;
    // Each level in turn: the half-size targets exist for `low` and `medium` only, and the change between them creates nothing.
    for ([_]gpu.DofQuality3d{ .low, .medium, .high, .low }, 0..) |level, i| {
        scene.dof = .{ .focus = focus, .max_radius = 8, .quality = level };
        const before = gpu.gpu_counters.textures_created;
        try shootPost(rig, scene);
        try rig.drawer.wait();
        try testing.expectEqualSlices(u8, &near_off, &rig.px(nx, 64));
        try testing.expect(peak(rig, fx, 60, 68) < far_off * 0.8);
        try testing.expectEqual(level != .high, rig.drawer.builtin.dof.bytes() > 0);
        if (i == 1) created_by_switch = gpu.gpu_counters.textures_created - before;
    }
    try testing.expectEqual(@as(u64, 0), created_by_switch);
    // `near_spread` takes the full-size gather whatever the level.
    scene.dof = .{ .focus = focus, .max_radius = 8, .quality = .low, .near_spread = true };
    try shootPost(rig, scene);
    try testing.expectEqual(@as(u64, 0), rig.drawer.builtin.dof.bytes());
}

test "depth of field with no radius, and refused twice, changes nothing" {
    const rig = try postRig();
    defer rig.deinit(testing.allocator);
    const list = [_]gpu.Instance3d{box(rig.cube, Vec3.zero, Vec3.init(0.4, 30, 0.2))};
    const cam = orthographic(Vec3.init(0, 0, 10), Vec3.zero);
    var scene: gpu.Scene3d = .{ .camera = cam, .clear = .{ .color_depth = black }, .lighting = ambient, .instances = &list };
    try shootPost(rig, scene);
    const plain = rig.pixels;
    scene.dof = .{ .focus = .{ .band = .{} }, .max_radius = 0 };
    try shootPost(rig, scene);
    try testing.expectEqual(@as(u32, 0), rig.drawer.scene3dStats().dof_scenes);
    try testing.expectEqualSlices(u8, &plain, &rig.pixels);
    scene.dof = .{ .focus = .{ .band = .{ .center = std.math.nan(f32), .half_width = std.math.inf(f32), .falloff = -3 } }, .max_radius = std.math.inf(f32) };
    const layers = [_]gpu.Layer{ .post_world, .{ .scene3d = scene }, .{ .scene3d = scene }, .{ .post = .{ .tonemap = .none } } };
    try rig.render(.{ .layers = &layers });
    try testing.expectEqual(@as(u32, 1), rig.drawer.scene3dStats().dof_scenes);
    try testing.expectEqual(@as(u32, 1), rig.drawer.scene3dStats().dof_refused);
}

// -- steady state -----------------------------------------------------------------------------------------------------

fn crowdScene(mesh: gpu.MeshId, list: *[2]gpu.Instance3d, t: usize) gpu.Scene3d {
    const f: f32 = @floatFromInt(t);
    list[0] = box(mesh, Vec3.init(0, -0.1, 0), Vec3.init(40, 0.2, 40));
    list[1] = box(mesh, Vec3.init(@sin(f * 0.3), 1, 0), Vec3.init(1, 2, 1));
    return .{
        .camera = perspective(Vec3.init(0, 3, 6), Vec3.init(0, 0.3, 0)),
        .clear = .{ .color_depth = black },
        .lighting = ambient,
        .instances = list,
        .ao = .{ .radius = 0.6 },
        .dof = .{ .focus = .{ .lens = .{ .focus_distance = 6, .focal_length = 0.1, .f_number = 1 } } },
    };
}

test "occlusion and depth of field frames are allocation free once warm, and a pre-warmed first frame creates nothing" {
    var device = try base.gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var counter = std.testing.FailingAllocator.init(testing.allocator, .{});
    var drawer = try gpu.Drawer.init(counter.allocator(), device, .{ .max_quads = 16 });
    defer drawer.deinit();
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    try drawer.enablePost(.{ .quality = .medium, .hdr = true });
    const world = drawer.worldPixels(size, size);
    const bytes = try host.shapes.cube(testing.allocator, 1, .{}, &.{});
    defer testing.allocator.free(bytes);
    const mesh = try drawer.loadMesh(bytes, null);
    var list: [2]gpu.Instance3d = undefined;
    // A frame without them first builds the world target and everything that is not theirs.
    {
        var scene = crowdScene(mesh, &list, 0);
        scene.ao = null;
        scene.dof = null;
        const layers = [_]gpu.Layer{ .post_world, .{ .scene3d = scene }, .{ .post = .{} } };
        _ = try drawer.render(target, .{ .layers = &layers });
    }
    try drawer.prepareAo(.{ .viewport = world, .lit = false, .dof = true });
    try drawer.prepareDof(.{ .viewport = world });
    if (drawer.aoInfo().state == .unsupported) return error.SkipZigTest;
    try testing.expect(drawer.aoInfo().bytes > 0);
    const state = &drawer.scene;
    try testing.expect(state.ao_gen != null and state.ao_blur != null and drawer.builtin.dof.pipes.pipeline(gpu.hookpost.slot_hdr) != null);
    try testing.expect(state.pipes[2].ao.mesh[0] != null and state.pipes[2].ao.mesh[3] != null);
    try drawer.wait();
    const kept = state.kept_depth.texture;
    const ao_final = state.ao_tex[2];
    const counters = gpu.gpu_counters;
    const before = counters.*;
    for (0..4) |t| {
        const layers = [_]gpu.Layer{ .post_world, .{ .scene3d = crowdScene(mesh, &list, t) }, .{ .post = .{} } };
        {
            gpu.Guard.compose_open = true;
            defer gpu.Guard.compose_open = false;
            _ = try drawer.render(target, .{ .layers = &layers });
        }
    }
    try drawer.wait();
    try testing.expectEqual(@as(u32, 1), drawer.scene3dStats().ao_scenes);
    try testing.expectEqual(@as(u32, 1), drawer.scene3dStats().dof_scenes);
    try testing.expectEqual(@as(u64, 0), counters.violations - before.violations);
    try testing.expectEqual(before.textures_created, counters.textures_created);
    try testing.expect(state.kept_depth.texture == kept and state.ao_tex[2] == ao_final);
    const allocations = counter.allocations;
    const resizes = counter.resize_index;
    for (4..24) |t| {
        const layers = [_]gpu.Layer{ .post_world, .{ .scene3d = crowdScene(mesh, &list, t) }, .{ .post = .{} } };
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

test "prepareAo and prepareDof refuse inside the compose window and are idempotent" {
    const rig = try postRig();
    defer rig.deinit(testing.allocator);
    const world = rig.drawer.worldPixels(size, size);
    try rig.drawer.prepareAo(.{ .viewport = world });
    try rig.drawer.prepareDof(.{ .viewport = world });
    const bytes = rig.drawer.aoInfo().bytes;
    try rig.drawer.prepareAo(.{ .viewport = world });
    try rig.drawer.prepareDof(.{ .viewport = world });
    try testing.expectEqual(bytes, rig.drawer.aoInfo().bytes);
    gpu.Guard.compose_open = true;
    defer gpu.Guard.compose_open = false;
    try testing.expectError(error.Scene3dPreparedWhileComposing, rig.drawer.prepareAo(.{}));
    try testing.expectError(error.Scene3dPreparedWhileComposing, rig.drawer.prepareDof(.{}));
}

test "a pre-warmed first occlusion frame creates no texture and no pipeline, and the hint builds only the formats it uses" {
    var device = try base.gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var drawer = try gpu.Drawer.init(testing.allocator, device, .{ .max_quads = 16 });
    defer drawer.deinit();
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    const bytes = try host.shapes.cube(testing.allocator, 1, .{}, &.{});
    defer testing.allocator.free(bytes);
    const mesh = try drawer.loadMesh(bytes, null);
    var list: [2]gpu.Instance3d = undefined;
    var scene = crowdScene(mesh, &list, 0);
    scene.dof = null;
    try drawer.prepareAo(.{ .viewport = .{ size, size }, .lit = false });
    if (drawer.aoInfo().state == .unsupported) return error.SkipZigTest;
    const ao_pipelines = drawer.aoInfo().pipelines;
    // The offscreen target is RGBA8: only its set has variants, and the swapchain's and the HDR world's have none.
    try testing.expect(drawer.scene.pipes[0].ao.mesh[0] != null);
    try testing.expect(drawer.scene.pipes[2].ao.mesh[0] == null and drawer.scene.pipes[1].ao.mesh[0] == null);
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
    try testing.expectEqual(@as(u32, 1), drawer.scene3dStats().ao_scenes);
    try testing.expectEqual(@as(u64, 0), counters.violations - before.violations);
    try testing.expectEqual(before.textures_created, counters.textures_created);
    try testing.expectEqual(ao_pipelines, drawer.aoInfo().pipelines);
}

test "prepareSoftParticles builds the kept depth, so the first soft frame creates no texture" {
    var device = try base.gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var drawer = try gpu.Drawer.init(testing.allocator, device, .{ .max_quads = 16 });
    defer drawer.deinit();
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    const bytes = try host.shapes.cube(testing.allocator, 1, .{}, &.{});
    defer testing.allocator.free(bytes);
    const mesh = try drawer.loadMesh(bytes, null);
    var list: [2]gpu.Instance3d = undefined;
    var scene = crowdScene(mesh, &list, 0);
    scene.dof = null;
    scene.ao = null;
    scene.soft_particles = true;
    try drawer.prepareSoftParticles(.{ .viewport = .{ size, size } });
    try testing.expect(drawer.scene.kept_depth.texture != null);
    try drawer.wait();
    const counters = gpu.gpu_counters;
    const before = counters.*;
    const layers = [_]gpu.Layer{.{ .scene3d = scene }};
    {
        gpu.Guard.compose_open = true;
        defer gpu.Guard.compose_open = false;
        _ = try drawer.render(target, .{ .layers = &layers });
    }
    try drawer.wait();
    try testing.expectEqual(@as(u32, 1), drawer.scene3dStats().soft_scenes);
    try testing.expect(drawer.softDepth() != null);
    try testing.expectEqual(@as(u64, 0), counters.violations - before.violations);
    try testing.expectEqual(before.textures_created, counters.textures_created);
}

test "boot order: enablePost then the prepare calls, with no frame between, build the HDR world's resources and the first frame creates nothing" {
    var device = try base.gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var drawer = try gpu.Drawer.init(testing.allocator, device, .{ .max_quads = 16 });
    defer drawer.deinit();
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    try drawer.enablePost(.{ .quality = .medium, .hdr = true });
    if (!drawer.hdr_ready) return error.SkipZigTest;
    const world = drawer.worldPixels(size, size);
    const bytes = try host.shapes.cube(testing.allocator, 1, .{}, &.{});
    defer testing.allocator.free(bytes);
    const mesh = try drawer.loadMesh(bytes, null);
    var list: [2]gpu.Instance3d = undefined;
    var scene = crowdScene(mesh, &list, 0);
    scene.soft_particles = true;
    try drawer.prepareAo(.{ .viewport = world, .lit = false, .dof = true, .soft_particles = true });
    try drawer.prepareDof(.{ .viewport = world });
    try drawer.prepareSoftParticles(.{ .viewport = world });
    if (drawer.aoInfo().state == .unsupported) return error.SkipZigTest;
    const state = &drawer.scene;
    // The world target is RGBA16F: that set's occlusion variants and the blur of that format, not RGBA8's.
    try testing.expect(state.pipes[2].ao.mesh[0] != null and state.pipes[0].ao.mesh[0] == null);
    try testing.expect(drawer.builtin.dof.pipes.pipeline(gpu.hookpost.slot_hdr) != null);
    try drawer.wait();
    const ao_pipelines = drawer.aoInfo().pipelines;
    const dof_pipe = drawer.builtin.dof.pipes.pipeline(gpu.hookpost.slot_hdr);
    const kept = state.kept_depth.texture;
    const ao_final = state.ao_tex[2];
    const counters = gpu.gpu_counters;
    const before = counters.*;
    for (0..2) |_| {
        const layers = [_]gpu.Layer{ .post_world, .{ .scene3d = scene }, .{ .post = .{} } };
        {
            gpu.Guard.compose_open = true;
            defer gpu.Guard.compose_open = false;
            _ = try drawer.render(target, .{ .layers = &layers });
        }
    }
    try drawer.wait();
    try testing.expectEqual(@as(u32, 1), drawer.scene3dStats().ao_scenes);
    try testing.expectEqual(@as(u32, 1), drawer.scene3dStats().dof_scenes);
    try testing.expectEqual(@as(u32, 1), drawer.scene3dStats().soft_scenes);
    try testing.expectEqual(@as(u64, 0), counters.violations - before.violations);
    // The world target and the bloom chain are the first frame's own; what the prepare calls built must be the very objects it uses.
    try testing.expectEqual(ao_pipelines, drawer.aoInfo().pipelines);
    try testing.expect(drawer.builtin.dof.pipes.pipeline(gpu.hookpost.slot_hdr) == dof_pipe and state.kept_depth.texture == kept and state.ao_tex[2] == ao_final);
}
