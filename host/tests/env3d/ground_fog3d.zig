//! Ground fog (docs/3d.md "Ground fog (G3-4d)"): the CPU half (the sanitised inputs, the noise texture, the grid's indices) and the GPU
//! pixels (lavapipe in CI): the off path is byte-identical, the fog is a pure function of position and the time input, density
//! thickens it, carvers and a disturbance texture clear it, the disc ends it, a surface above its layer stays clear, the sun's cascades
//! shadow it, the scene count, and the steady state's allocation and creation freedom.
//! Surfaces are black under no light unless a test says otherwise and the fog is white with `lighting` 0 (its flat colour), so a pixel
//! is the fog's opacity (through the sRGB encode: only its order matters, and 0 is the unfogged pixel).
const std = @import("std");
const host = @import("gk_host");
const env = @import("../../src/env3d/ground_fog.zig");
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
fn twoResolutions(rig: *Rig, left_res: u16, right_res: u16) !struct { fogged: Shot, off: Shot } {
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
    left.effects = &.{};
    right.effects = &.{};
    const bare = [_]gpu.Layer{ .{ .scene3d = left }, .{ .scene3d = right } };
    try rig.render(.{ .layers = &bare });
    return .{ .fogged = fogged, .off = rig.pixels };
}

test "scenes of one frame draw each their own grid resolution, indexed when warmed and non-indexed when not, to the same pixels" {
    const a = testing.allocator;
    var warm_shot: Shot = undefined;
    {
        const rig = try Rig.init(a);
        defer rig.deinit(a);
        try rig.fx.prepare(&rig.drawer, .{ .shadows = false, .resolutions = &.{ 64, 160 } });
        const shots = try twoResolutions(rig, 160, 64);
        warm_shot = shots.fogged;
        try testing.expect(lift(&shots.fogged, &shots.off, 0, 0, 64, 64) > 0);
        try testing.expect(lift(&shots.fogged, &shots.off, 64, 64, 128, 128) > 0);
        // (The counter is of the last render, which was the bare frame; the fogged frame's is read below.)
    }
    {
        // Only 64 warmed: the 160 scene is drawn from vertex ids alone, counted, and looks the same.
        const rig = try Rig.init(a);
        defer rig.deinit(a);
        try rig.fx.prepare(&rig.drawer, .{ .shadows = false, .resolutions = &.{64} });
        const list = [_]gpu.Instance3d{.{ .mesh = try floorMesh(rig) }};
        var left = floorScene(topDown(), &list, solidFog());
        left.viewport = .{ .x = 0, .y = 0, .width = 64, .height = 64 };
        fogOf(&left).resolution = 160;
        var right = ownFog(left);
        right.viewport = .{ .x = 64, .y = 64, .width = 64, .height = 64 };
        right.clear = .depth;
        fogOf(&right).resolution = 64;
        const both = [_]gpu.Layer{ .{ .scene3d = left }, .{ .scene3d = right } };
        try rig.render(.{ .layers = &both });
        try testing.expectEqual(@as(u32, 1), rig.fx.stats(&rig.drawer).unindexed);
        try testing.expectEqual(@as(u32, 2), rig.fx.stats(&rig.drawer).scenes);
        try testing.expect(sameShot(&rig.pixels, &warm_shot));
    }
    {
        // Nothing warmed but the default: every scene still draws.
        const rig = try Rig.init(a);
        defer rig.deinit(a);
        const shots = try twoResolutions(rig, 160, 64);
        try testing.expect(lift(&shots.fogged, &shots.off, 0, 0, 64, 64) > 0);
        try testing.expect(lift(&shots.fogged, &shots.off, 64, 64, 128, 128) > 0);
        try testing.expect(sameShot(&shots.fogged, &warm_shot));
    }
}

test "alternating the resolutions frame to frame never leaves a scene without fog" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    try rig.fx.prepare(&rig.drawer, .{ .shadows = false, .resolutions = &.{ 64, 160 } });
    const list = [_]gpu.Instance3d{.{ .mesh = try floorMesh(rig) }};
    var first: ?Shot = null;
    for (0..4) |frame| {
        var scene = floorScene(topDown(), &list, solidFog());
        fogOf(&scene).resolution = if (frame % 2 == 0) 64 else 160;
        const shot = try shoot(rig, scene);
        try testing.expectEqual(@as(u32, 1), rig.fx.stats(&rig.drawer).scenes);
        try testing.expectEqual(@as(u32, 0), rig.fx.stats(&rig.drawer).unindexed);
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
