//! Blob shadows (docs/3d.md "Blob shadows"): pixels on lavapipe. The CPU lists and the draw counts are in `scene3d_cpu.zig`.
const std = @import("std");
const host = @import("../root.zig");
const gpu = host.gpu;
const g3 = host.scene3d;
const Vec3 = g3.Vec3;
const Mat4 = g3.Mat4;
const base = @import("scene3d.zig");
const Rig = base.Rig;

const testing = std.testing;

const grey: host.ui.draw.Color = .{ .r = 60, .g = 60, .b = 60, .a = 255 };
const lit_ground: [4]f32 = .{ 0.8, 0.8, 0.8, 1 };

/// The camera looks down at the origin from the front, 8.5 m away.
fn camera() g3.Camera {
    var cam = g3.Camera.perspective(0.9, 1.0, 0.1, 100, .metal);
    cam.lookAt(Vec3.init(0, 6, 6), Vec3.zero, Vec3.unit_y);
    return cam;
}

const Scene = struct {
    ground: [1]gpu.Instance3d,
    stand: [1]gpu.Instance3d,

    /// A wide slab whose top is the ground at y = 0, and a 1 m cube standing on it at x = 2.5 (to see how a blob sits behind it).
    fn init(rig: *const Rig) Scene {
        return .{
            .ground = .{.{ .mesh = rig.cube, .world = Mat4.fromTrs(.{ .translation = Vec3.init(0, -0.5, 0), .scale = Vec3.init(30, 1, 30) }), .tint = lit_ground }},
            .stand = .{.{ .mesh = rig.cube, .world = Mat4.fromTrs(.{ .translation = Vec3.init(2.5, 0.5, 0) }), .tint = .{ 1, 0, 0, 1 } }},
        };
    }

    fn render(sc: *const Scene, rig: *Rig, blobs: []const gpu.BlobShadow3d, fog: ?gpu.DistanceFog3d) !void {
        var list: [2]gpu.Instance3d = .{ sc.ground[0], sc.stand[0] };
        const layers = [_]gpu.Layer{.{ .scene3d = .{
            .camera = camera(),
            .clear = .{ .color_depth = grey },
            .lighting = .{ .sun = null, .ambient = .{ .flat = .{ 1, 1, 1 } } },
            .instances = &list,
            .blob_shadows = blobs,
            .distance_fog = fog,
        } }};
        try rig.render(.{ .layers = &layers });
    }
};

/// The brightness of the ground at the centre of the image, out of the ground away from any blob.
fn centre(rig: *const Rig) f32 {
    return @as(f32, @floatFromInt(rig.px(64, 64)[0])) / @as(f32, @floatFromInt(rig.px(8, 100)[0]));
}

test "a blob shadow darkens the ground inside its ellipse by its opacity and leaves the rest and the objects alone" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const sc = Scene.init(rig);
    try sc.render(rig, &.{}, null);
    const bare = rig.pixels;
    try testing.expect(rig.px(64, 64)[0] > 150);

    try sc.render(rig, &.{.{ .position = .{ 0, 0, 0 }, .radius = .{ 1.5, 1.5 }, .opacity = 1, .softness = 0.1 }}, null);
    try testing.expect(rig.px(64, 64)[0] < 8);
    // Away from the blob and on the standing cube, the frame is what it was.
    for ([_][2]usize{ .{ 8, 100 }, .{ 120, 120 }, .{ 2, 2 } }) |p| try testing.expectEqual(bare[(p[1] * base.size + p[0]) * 4 ..][0..3].*, rig.px(p[0], p[1]));
    var cube_pixels: usize = 0;
    for (0..base.size * base.size) |i| {
        const x = i % base.size;
        if (x < 80) continue;
        const was = bare[i * 4 ..][0..3].*;
        if (was[0] > 200 and was[1] < 40) {
            cube_pixels += 1;
            try testing.expectEqual(was, rig.pixels[i * 4 ..][0..3].*);
        }
    }
    try testing.expect(cube_pixels > 50);

    try sc.render(rig, &.{.{ .position = .{ 0, 0, 0 }, .radius = .{ 1.5, 1.5 }, .opacity = 0.5, .softness = 0.1 }}, null);
    try testing.expectApproxEqAbs(@as(f32, 0.5), centre(rig), 0.04);
    try testing.expectEqual(@as(u32, 1), rig.drawer.scene3dStats().blob_draws);
}

test "a blob is an ellipse of its two radii, turned by its yaw, and softness feathers its edge" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const sc = Scene.init(rig);
    // Wide along x: a pixel 2 m to the right is inside, 1 m in front (toward the camera) is outside.
    try sc.render(rig, &.{.{ .position = .{ 0, 0, 0 }, .radius = .{ 2.5, 0.5 }, .opacity = 1, .softness = 0.05 }}, null);
    const dark_x = rig.px(64 + 30, 64)[0];
    try testing.expect(dark_x < 40);
    try testing.expect(rig.px(64, 64 + 18)[0] > 150);
    // Turned a quarter turn the long side points along z.
    try sc.render(rig, &.{.{ .position = .{ 0, 0, 0 }, .radius = .{ 2.5, 0.5 }, .yaw = std.math.pi / 2.0, .opacity = 1, .softness = 0.05 }}, null);
    try testing.expect(rig.px(64 + 30, 64)[0] > 150);
    try testing.expect(rig.px(64, 64 + 18)[0] < 40);
    // A soft blob is darkest at its centre and fades toward the rim.
    try sc.render(rig, &.{.{ .position = .{ 0, 0, 0 }, .radius = .{ 2, 2 }, .opacity = 1, .softness = 1 }}, null);
    const mid = rig.px(64, 64)[0];
    const near_rim = rig.px(64 + 24, 64)[0];
    try testing.expect(mid < 8);
    try testing.expect(near_rim > 150 and near_rim < 225);
}

test "an instance's blob turns with the instance's heading, and its yaw adds to it" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const sc = Scene.init(rig);
    // A small cube turned a quarter turn about Y; the blob (radius in the instance's units, scaled by 0.05) is 2.5 m long on its own x axis.
    const turned = Mat4.fromTrs(.{ .rotation = g3.Quat.fromAxisAngle(Vec3.unit_y, std.math.pi / 2.0), .scale = Vec3.splat(0.05) });
    for ([_]f32{ 0, std.math.pi / 2.0 }) |yaw| {
        const list = [_]gpu.Instance3d{ sc.ground[0], .{ .mesh = rig.cube, .world = turned, .blob = .{ .radius = .{ 50, 10 }, .yaw = yaw, .opacity = 1, .softness = 0.05 } } };
        const layers = [_]gpu.Layer{.{ .scene3d = .{ .camera = camera(), .clear = .{ .color_depth = grey }, .lighting = .{ .sun = null, .ambient = .{ .flat = .{ 1, 1, 1 } } }, .instances = &list } }};
        try rig.render(.{ .layers = &layers });
        // The turn alone points the long side along z; with the quarter turn of yaw it is back along x.
        const along_x = rig.px(64 + 30, 64)[0] < 40;
        const along_z = rig.px(64, 64 + 18)[0] < 40;
        try testing.expectEqual(yaw != 0, along_x);
        try testing.expectEqual(yaw == 0, along_z);
    }
}

test "a blob's yaw is the right-handed turn about +Y: an instance turned by Quat.fromAxisAngle and a BlobShadow with the same yaw lie along one axis" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const sc = Scene.init(rig);
    const quarter = std.math.pi / 4.0;
    const turned = Mat4.fromTrs(.{ .rotation = g3.Quat.fromAxisAngle(Vec3.unit_y, quarter), .scale = Vec3.splat(0.05) });
    const list = [_]gpu.Instance3d{ sc.ground[0], .{ .mesh = rig.cube, .world = turned, .blob = .{ .radius = .{ 50, 10 }, .opacity = 1, .softness = 0.05 } } };
    var frames: [3][base.size * base.size * 4]u8 = undefined;
    for ([_]?f32{ null, quarter, -quarter }, &frames) |yaw, *out| {
        const blobs = [_]gpu.BlobShadow3d{.{ .position = .{ 0, 0, 0 }, .radius = .{ 2.5, 0.5 }, .yaw = yaw orelse 0, .opacity = 1, .softness = 0.05 }};
        const layers = [_]gpu.Layer{.{ .scene3d = .{
            .camera = camera(),
            .clear = .{ .color_depth = grey },
            .lighting = .{ .sun = null, .ambient = .{ .flat = .{ 1, 1, 1 } } },
            // The first frame is the instance's blob, the others the explicit ones.
            .instances = if (yaw == null) &list else list[0..1],
            .blob_shadows = if (yaw == null) &.{} else &blobs,
        } }};
        try rig.render(.{ .layers = &layers });
        out.* = rig.pixels;
    }
    var same: usize = 0;
    var opposite: usize = 0;
    for (0..base.size * base.size) |i| {
        const x = i % base.size;
        const y = i / base.size;
        if (@abs(@as(i32, @intCast(x)) - 64) < 6 and @abs(@as(i32, @intCast(y)) - 64) < 6) continue;
        if (@abs(@as(i32, frames[0][i * 4]) - frames[1][i * 4]) > 16) same += 1;
        if (@abs(@as(i32, frames[0][i * 4]) - frames[2][i * 4]) > 16) opposite += 1;
    }
    try testing.expect(same < 30);
    try testing.expect(opposite > 150);
}

test "blobs that overlap darken each other, and two at half opacity make a quarter of the light" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const sc = Scene.init(rig);
    const half: gpu.BlobShadow3d = .{ .position = .{ 0, 0, 0 }, .radius = .{ 1.5, 1.5 }, .opacity = 0.5, .softness = 0.1 };
    try sc.render(rig, &.{ half, half }, null);
    try testing.expectApproxEqAbs(@as(f32, 0.25), centre(rig), 0.05);
}

test "a blob fades with the classic distance fog, as the ground it lies on does" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const sc = Scene.init(rig);
    const blob: gpu.BlobShadow3d = .{ .position = .{ 0, 0, 0 }, .radius = .{ 1.5, 1.5 }, .opacity = 1, .softness = 0.1 };
    // Fog complete at the blob's distance (8.5 m): the ground is the fog colour, so a blob on it can only show as that colour.
    try sc.render(rig, &.{blob}, .{ .color = .{ 0, 0, 0 }, .start = 0, .end = 4 });
    try testing.expectEqual(rig.px(8, 100), rig.px(64, 64));
    // No fog on the blob that is the ground's colour in the clear.
    try sc.render(rig, &.{blob}, .{ .color = .{ 1, 1, 1 }, .start = 0, .end = 4 });
    try testing.expectEqual(rig.px(8, 100), rig.px(64, 64));
    // Half way into a long fog the blob is neither black nor gone.
    try sc.render(rig, &.{blob}, .{ .color = .{ 1, 1, 1 }, .start = 0, .end = 17 });
    try testing.expect(rig.px(64, 64)[0] > 20);
    try testing.expect(rig.px(64, 64)[0] < rig.px(8, 100)[0] - 20);
}

test "a blob keeps the fog's own light: a black fog at half strength still makes a fully dark blob, and a white fog leaves the fog colour in the blob" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const sc = Scene.init(rig);
    const blob: gpu.BlobShadow3d = .{ .position = .{ 0, 0, 0 }, .radius = .{ 1.5, 1.5 }, .opacity = 1, .softness = 0.1 };
    // Fog complete at the blob's distance but at half its largest amount.
    for ([_][3]f32{ .{ 0, 0, 0 }, .{ 1, 1, 1 }, .{ 0.2, 0.5, 1 } }) |color| {
        const fog: gpu.DistanceFog3d = .{ .color = color, .start = 0, .end = 4, .max_opacity = 0.5 };
        try sc.render(rig, &.{blob}, fog);
        const shadowed = rig.px(64, 64);
        const beside = rig.px(8, 100);
        // The fog's light stays in the blob at full strength: nothing for a black fog, half the colour for the others (the target's encoding
        // brightens it, so only the order of the channels and a floor are checked).
        if (color[0] == 0 and color[1] == 0) {
            try testing.expect(shadowed[0] < 4 and shadowed[1] < 4 and shadowed[2] < 4);
            try testing.expect(beside[0] > 40);
        } else if (color[0] == 1) {
            for (shadowed) |c| try testing.expect(c > 170 and c < 205);
        } else {
            try testing.expect(shadowed[0] > 40);
            try testing.expect(shadowed[2] > shadowed[1] and shadowed[1] > shadowed[0]);
        }
    }
}

test "blobs sit under a blended billboard and a lit blended mesh, and are not drawn over them" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const sc = Scene.init(rig);
    const white: [64]u8 = @splat(255);
    const tex = try rig.drawer.loadRgba(&white, 4, 4, 16);
    const cube = try host.shapes.cube(a, 1, .{ .metallic = 0, .roughness = 1, .alpha_mode = .blend, .base_color = .{ 1, 0, 0, 0.5 } }, &.{});
    defer a.free(cube);
    const glass = try rig.drawer.loadMesh(cube, null);
    const list = [_]gpu.Instance3d{
        sc.ground[0],
        .{ .mesh = glass, .world = Mat4.fromTrs(.{ .translation = Vec3.init(1, 0.6, 0), .scale = Vec3.splat(1.2) }) },
    };
    const bills = [_]gpu.Billboard3d{.{ .texture = tex, .src = .{ .x = 0, .y = 0, .w = 4, .h = 4 }, .position = .{ -1, 0, 0 }, .size = .{ 1.2, 1.2 }, .pivot = .{ 0.5, 0.5 }, .blend = true, .tint = .{ .r = 255, .g = 255, .b = 255, .a = 128 } }};
    var frames: [2][base.size * base.size * 4]u8 = undefined;
    const blob: gpu.BlobShadow3d = .{ .position = .{ 0, 0, 0 }, .radius = .{ 1.5, 1.5 }, .opacity = 1, .softness = 0.1 };
    for ([_][]const gpu.BlobShadow3d{ &.{}, &.{blob} }, &frames) |blobs, *out| {
        const layers = [_]gpu.Layer{.{ .scene3d = .{
            .camera = camera(),
            .clear = .{ .color_depth = grey },
            .lighting = .{ .sun = null, .ambient = .{ .flat = .{ 1, 1, 1 } } },
            .instances = &list,
            .billboards = &bills,
            .blob_shadows = blobs,
        } }};
        try rig.render(.{ .layers = &layers });
        out.* = rig.pixels;
    }
    const at = struct {
        fn px(f: *const [base.size * base.size * 4]u8, x: usize, y: usize) [3]u8 {
            return f[(y * base.size + x) * 4 ..][0..3].*;
        }
    }.px;
    // The billboard (half white) over the dark blob is half white, not darkened by a blob drawn after it; over the bare ground it is lighter still.
    const over_blob = at(&frames[1], 49, 61);
    const over_ground = at(&frames[0], 49, 61);
    try testing.expect(over_blob[0] > 100 and over_blob[0] < 160);
    try testing.expect(over_blob[0] < over_ground[0]);
    // The glass over the blob is half its own red over the dark ground (little green, none of it darkened again by a blob drawn after it); over the bare ground it is much paler.
    var red_only: usize = 0;
    var red_bare: usize = 0;
    for (0..base.size * base.size) |i| {
        const p = frames[1][i * 4 ..][0..3];
        if (p[0] > 100 and p[1] < 40 and p[2] < 40) red_only += 1;
        const q = frames[0][i * 4 ..][0..3];
        if (q[0] > 100 and q[1] < 40 and q[2] < 40) red_bare += 1;
    }
    try testing.expect(red_only > 20);
    try testing.expectEqual(@as(usize, 0), red_bare);
    try testing.expectEqual(@as(u32, 1), rig.drawer.scene3dStats().blob_draws);
}

test "a scene without blobs builds no blob pipeline, and one with them builds it once" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const sc = Scene.init(rig);
    try sc.render(rig, &.{}, null);
    try testing.expectEqual(@as(u8, 0), rig.drawer.scene.blob_mask);
    try sc.render(rig, &.{.{ .position = .{ 0, 0, 0 } }}, null);
    try testing.expectEqual(@as(u8, 1), rig.drawer.scene.blob_mask);
    for (rig.drawer.scene.pipes) |set| {
        if (set.format != host.sdl.SDL_GPU_TEXTUREFORMAT_INVALID) try testing.expect(set.pipes.blob != null);
    }
}

test "a blob draws in a volumetric fog scene through its own fog pipeline, darker than the ground beside it" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const sc = Scene.init(rig);
    var list: [2]gpu.Instance3d = .{ sc.ground[0], sc.stand[0] };
    var lamp = [_]gpu.Light3d{.{ .position = .{ 0, 3, 0 }, .range = 12, .intensity = 4 }};
    const fog: gpu.Fog3d = .{ .density = 0.03, .noise = .{ .strength = 0 }, .anisotropy = 0, .ambient = 0, .sun_scale = 1, .lights_scale = 1, .history_weight = 0, .quality = .high };
    const blob: gpu.BlobShadow3d = .{ .position = .{ 0, 0, 0 }, .radius = .{ 1.5, 1.5 }, .opacity = 1, .softness = 0.1 };
    const blobs = [_]gpu.BlobShadow3d{blob};
    const layers = [_]gpu.Layer{.{ .scene3d = .{
        .camera = camera(),
        .clear = .{ .color_depth = grey },
        .lighting = .{ .sun = null, .ambient = .{ .flat = .{ 0.8, 0.8, 0.8 } } },
        .instances = &list,
        .lights = &lamp,
        .fog = fog,
        .blob_shadows = &blobs,
    } }};
    try rig.render(.{ .layers = &layers });
    if (rig.drawer.fogInfo().state == .unsupported) return error.SkipZigTest;
    try testing.expectEqual(@as(u32, 1), rig.drawer.scene3dStats().fog_scenes);
    try testing.expectEqual(@as(u32, 1), rig.drawer.scene3dStats().blob_draws);
    for (rig.drawer.scene.pipes) |set| {
        if (set.format != host.sdl.SDL_GPU_TEXTUREFORMAT_INVALID) try testing.expect(set.fog.blob != null);
    }
    const inside = rig.px(64, 64);
    const beside = rig.px(8, 100);
    try testing.expect(inside[0] + 40 < beside[0]);
}
