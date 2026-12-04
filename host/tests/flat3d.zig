//! Flat primitives (docs/3d.md "Flat models (GKMS version 3)", docs/formats/mesh.md "Flat primitives") on the GPU (lavapipe in CI): a cube welded to its
//! eight corners and marked flat shades like the cube with a split corner per face, in the lit, ambient-occluded, wet and
//! double-sided paths, and the flag is what does it. It adds no pipeline: a flat and a split model draw through the same ones.
const std = @import("std");
const host = @import("../root.zig");
const gpu = host.gpu;
const g3 = host.scene3d;
const gk_mesh = @import("gk_mesh");
const Vec3 = g3.Vec3;
const Mat4 = g3.Mat4;
const base = @import("scene3d.zig");
const fixture = @import("anim_fixture.zig");
const Rig = base.Rig;
const pipelineCount = @import("wade3d.zig").pipelineCount;

const testing = std.testing;
const stride = gk_mesh.format.vertex_stride;

/// `source` (a mesh of one primitive) with the vertices at one position merged into the first, the stored normals and tangents
/// replaced by the baker's placeholders, and, with `flag`, marked flat. The triangles are the source's, in order.
fn welded(a: std.mem.Allocator, source: []const u8, flag: bool, material: gk_mesh.write.MaterialIn) ![]u8 {
    const m = try gk_mesh.Mesh.parse(source);
    const p = m.primitive(0);
    const vx = m.vertexBytes(0);
    const ix = m.indexBytes(0);
    var verts: std.ArrayList(u8) = .empty;
    defer verts.deinit(a);
    var indices: std.ArrayList(u16) = .empty;
    defer indices.deinit(a);
    var seen: std.AutoHashMapUnmanaged([3]u32, u16) = .empty;
    defer seen.deinit(a);
    for (0..p.index_count) |k| {
        const src: usize = std.mem.readInt(u16, ix[k * 2 ..][0..2], .little);
        const v = vx[src * stride ..][0..stride];
        var key: [3]u32 = undefined;
        for (&key, 0..) |*q, i| q.* = std.mem.readInt(u32, v[i * 4 ..][0..4], .little);
        const hit = try seen.getOrPut(a, key);
        if (!hit.found_existing) {
            hit.value_ptr.* = @intCast(verts.items.len / stride);
            var out: [stride]u8 = v.*;
            const placeholder = [_]i16{ 0, 32767, 0, 0, 32767, 0, 0, 32767 };
            for (placeholder, 0..) |x, i| std.mem.writeInt(i16, out[gk_mesh.format.vertex_normal_offset + i * 2 ..][0..2], x, .little);
            try verts.appendSlice(a, &out);
        }
        try indices.append(a, hit.value_ptr.*);
    }
    return gk_mesh.write.build(a, .{
        .nodes = &.{.{ .mesh = 0 }},
        .meshes = &.{.{ .first_primitive = 0, .primitive_count = 1 }},
        .primitives = &.{.{
            .material = 0,
            .flags = gk_mesh.format.prim_has_uv | if (flag) gk_mesh.format.prim_flat_normals else 0,
            .vertices = verts.items,
            .indices = .{ .u16 = indices.items },
        }},
        .materials = &.{material},
        .images = &.{},
    });
}

const Meshes = struct { split: gpu.MeshId, flat: gpu.MeshId, unflagged: gpu.MeshId };

const smooth: gk_mesh.write.MaterialIn = .{ .metallic = 0, .roughness = 0.6 };

fn load(a: std.mem.Allocator, rig: *Rig, material: gk_mesh.write.MaterialIn) !Meshes {
    const source = try host.shapes.cube(a, 1, material, &.{});
    defer a.free(source);
    const flat = try welded(a, source, true, material);
    defer a.free(flat);
    const unflagged = try welded(a, source, false, material);
    defer a.free(unflagged);
    try testing.expectEqual(@as(u16, 3), (try gk_mesh.Mesh.parse(flat)).version);
    return .{
        .split = try rig.drawer.loadMesh(source, null),
        .flat = try rig.drawer.loadMesh(flat, null),
        .unflagged = try rig.drawer.loadMesh(unflagged, null),
    };
}

fn shoot(rig: *Rig, scene: gpu.Scene3d) !void {
    const layers = [_]gpu.Layer{.{ .scene3d = scene }};
    try rig.render(.{ .layers = &layers });
}

/// The most any channel of any pixel differs, and how many pixels differ by more than 2 levels.
fn diff(x: []const u8, y: []const u8) struct { max: u8, over: usize } {
    var max: u8 = 0;
    var over: usize = 0;
    var i: usize = 0;
    while (i < x.len) : (i += 4) {
        var d: u8 = 0;
        for (0..3) |c| d = @max(d, if (x[i + c] > y[i + c]) x[i + c] - y[i + c] else y[i + c] - x[i + c]);
        max = @max(max, d);
        if (d > 2) over += 1;
    }
    return .{ .max = max, .over = over };
}

fn camera() g3.Camera {
    var cam = g3.Camera.perspective(0.9, 1.0, 0.1, 100, .metal);
    cam.lookAt(Vec3.init(2.2, 2.4, 3.2), Vec3.zero, Vec3.unit_y);
    return cam;
}

const sun: gpu.Lighting3d = .{ .sun = .{ .direction = .{ 0.4, -1, -0.5 }, .intensity = 2 }, .ambient = .{ .flat = .{ 0.15, 0.15, 0.2 } } };
const black: host.ui.draw.Color = .{ .r = 0, .g = 0, .b = 0, .a = 255 };

fn sceneOf(list: []const gpu.Instance3d, lights: []const gpu.Light3d) gpu.Scene3d {
    return .{ .camera = camera(), .clear = .{ .color_depth = black }, .lighting = sun, .instances = list, .lights = lights };
}

test "a welded flat cube shades like the cube with split corners: sun, lights, occlusion, wet" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const m = try load(a, rig, smooth);
    const turn = Mat4.fromTrs(.{ .translation = Vec3.zero, .rotation = g3.Quat.fromAxisAngle(Vec3.unit_y, 0.5), .scale = Vec3.splat(1.5) });
    var split = [_]gpu.Instance3d{.{ .mesh = m.split, .world = turn }};
    var flat = [_]gpu.Instance3d{.{ .mesh = m.flat, .world = turn }};
    var lamp = [_]gpu.Light3d{.{ .position = .{ 1.5, 1.2, 2 }, .range = 8, .intensity = 5, .color = .{ 1, 0.8, 0.6 } }};
    const variants = [_]struct { lights: []const gpu.Light3d, ao: bool, wet: bool }{
        .{ .lights = &.{}, .ao = false, .wet = false },
        .{ .lights = &lamp, .ao = false, .wet = false },
        .{ .lights = &lamp, .ao = true, .wet = false },
        .{ .lights = &lamp, .ao = false, .wet = true },
    };
    for (variants) |v| {
        var s = sceneOf(&split, v.lights);
        if (v.ao) s.ao = .{ .radius = 0.6 };
        if (v.wet) s.wet = .{ .intensity = 1, .wetness = 1 };
        try shoot(rig, s);
        const want = rig.pixels;
        s.instances = &flat;
        try shoot(rig, s);
        const d = diff(&want, &rig.pixels);
        try testing.expect(d.over == 0);
        try testing.expect(d.max <= 4);
        // The picture has a cube in it, not a black frame.
        var lit: usize = 0;
        var i: usize = 0;
        while (i < want.len) : (i += 4) lit += @intFromBool(@as(u32, want[i]) + want[i + 1] + want[i + 2] > 30);
        try testing.expect(lit > 500);
    }
}

test "the flag, not the geometry, makes the welded cube flat; and a flat model adds no pipeline" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const m = try load(a, rig, smooth);
    const turn = Mat4.fromTrs(.{ .translation = Vec3.zero, .scale = Vec3.splat(1.5) });
    var split = [_]gpu.Instance3d{.{ .mesh = m.split, .world = turn }};
    var unflagged = [_]gpu.Instance3d{.{ .mesh = m.unflagged, .world = turn }};
    var flat = [_]gpu.Instance3d{.{ .mesh = m.flat, .world = turn }};
    var lamp = [_]gpu.Light3d{.{ .position = .{ 1.5, 1.2, 2 }, .range = 8, .intensity = 5 }};
    try shoot(rig, sceneOf(&split, &lamp));
    const want = rig.pixels;
    const pipelines = pipelineCount(rig);
    try shoot(rig, sceneOf(&unflagged, &lamp));
    // Placeholder normals without the flag smooth the cube: visibly not the split cube.
    try testing.expect(diff(&want, &rig.pixels).over > 100);
    try shoot(rig, sceneOf(&flat, &lamp));
    try testing.expect(diff(&want, &rig.pixels).over == 0);
    try testing.expectEqual(pipelines, pipelineCount(rig));
}

test "a double-sided flat cube seen from inside is lit on the face seen" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const m = try load(a, rig, .{ .metallic = 0, .roughness = 0.6, .double_sided = true });
    // The camera inside a large cube: only back faces are visible.
    var cam = g3.Camera.perspective(0.9, 1.0, 0.1, 100, .metal);
    cam.lookAt(Vec3.init(0.5, 0.2, 0.6), Vec3.init(-3, -1, -4), Vec3.unit_y);
    const world = Mat4.fromTrs(.{ .translation = Vec3.zero, .scale = Vec3.splat(10) });
    var split = [_]gpu.Instance3d{.{ .mesh = m.split, .world = world }};
    var flat = [_]gpu.Instance3d{.{ .mesh = m.flat, .world = world }};
    var s = sceneOf(&split, &.{});
    s.camera = cam;
    try shoot(rig, s);
    const want = rig.pixels;
    s.instances = &flat;
    try shoot(rig, s);
    const d = diff(&want, &rig.pixels);
    try testing.expect(d.over == 0);
}

test "an orthographic camera, as the horde game's: the facet is turned toward the direction of the view" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const m = try load(a, rig, smooth);
    const turn = Mat4.fromTrs(.{ .translation = Vec3.zero, .rotation = g3.Quat.fromAxisAngle(Vec3.unit_y, 0.7), .scale = Vec3.splat(1.5) });
    var split = [_]gpu.Instance3d{.{ .mesh = m.split, .world = turn }};
    var flat = [_]gpu.Instance3d{.{ .mesh = m.flat, .world = turn }};
    var lamp = [_]gpu.Light3d{.{ .position = .{ 1.5, 1.2, 2 }, .range = 8, .intensity = 5 }};
    var cam = g3.Camera.ortho(5, 1.0, 1, 100, .metal);
    cam.lookAt(Vec3.init(2.2, 2.4, 3.2).scale(5), Vec3.zero, Vec3.unit_y);
    var s = sceneOf(&split, &lamp);
    s.camera = cam;
    try shoot(rig, s);
    const want = rig.pixels;
    s.instances = &flat;
    try shoot(rig, s);
    try testing.expect(diff(&want, &rig.pixels).over == 0);
    try testing.expect(diff(&want, &rig.pixels).max <= 4);
}

test "the alpha-mask variants shade a flat primitive like the split one (the derivatives come before the discard)" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const m = try load(a, rig, .{ .metallic = 0, .roughness = 0.6, .alpha_mode = .mask, .alpha_cutoff = 0.5 });
    const turn = Mat4.fromTrs(.{ .translation = Vec3.zero, .rotation = g3.Quat.fromAxisAngle(Vec3.unit_y, 0.5), .scale = Vec3.splat(1.5) });
    var split = [_]gpu.Instance3d{.{ .mesh = m.split, .world = turn }};
    var flat = [_]gpu.Instance3d{.{ .mesh = m.flat, .world = turn }};
    var lamp = [_]gpu.Light3d{.{ .position = .{ 1.5, 1.2, 2 }, .range = 8, .intensity = 5 }};
    for ([2][]const gpu.Light3d{ &.{}, &lamp }) |lights| {
        var s = sceneOf(&split, lights);
        try shoot(rig, s);
        const want = rig.pixels;
        s.instances = &flat;
        try shoot(rig, s);
        const d = diff(&want, &rig.pixels);
        try testing.expect(d.over == 0 and d.max <= 4);
        var lit: usize = 0;
        var i: usize = 0;
        while (i < want.len) : (i += 4) lit += @intFromBool(@as(u32, want[i]) + want[i + 1] + want[i + 2] > 30);
        try testing.expect(lit > 500);
    }
}

test "a flat VAT draws like a split VAT, in the sun, with a light, and in the shadow maps" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const color = [4]f32{ 0.9, 0.6, 0.3, 1 };
    const identity = Mat4.identity.m;
    const poses = [_]fixture.Pose{ fixture.pose(&.{ identity, fixture.bend(0, 0) }), fixture.pose(&.{ identity, fixture.bend(0, 0) }) };
    const clips = [_]fixture.ClipPoses{.{ .name = "still", .fps = 2, .loop = true, .poses = &poses }};
    var vats: [2]gpu.VatId = undefined;
    for ([2]bool{ false, true }, &vats) |is_flat, *v| {
        const bytes = if (is_flat) try fixture.flatSkinnedBlob(a, false, color) else try fixture.skinnedBlob(a, false, color);
        defer a.free(bytes);
        const vat_bytes = try fixture.vatBlob(a, bytes, &clips);
        defer a.free(vat_bytes);
        v.* = try rig.drawer.loadVat(try rig.drawer.loadMesh(bytes, null), vat_bytes);
    }
    const floor = Mat4.fromTrs(.{ .translation = Vec3.init(0, -1.6, 0), .scale = Vec3.init(20, 0.2, 20) });
    var ground = [_]gpu.Instance3d{.{ .mesh = rig.cube, .world = floor }};
    var lamp = [_]gpu.Light3d{.{ .position = .{ 1.5, 1.2, 2 }, .range = 8, .intensity = 5 }};
    var cam = g3.Camera.perspective(0.9, 1.0, 0.1, 100, .metal);
    cam.lookAt(Vec3.init(2, 0.5, 3), Vec3.init(0, -0.5, 0), Vec3.unit_y);
    const world = Mat4.fromTrs(.{ .translation = Vec3.init(0, -1, 0), .rotation = g3.Quat.fromAxisAngle(Vec3.unit_y, 0.6) });
    var split = [_]gpu.VatInstance3d{.{ .vat = vats[0], .world = world }};
    var flat = [_]gpu.VatInstance3d{.{ .vat = vats[1], .world = world }};
    for ([_]struct { lights: []const gpu.Light3d, shadows: bool }{ .{ .lights = &.{}, .shadows = false }, .{ .lights = &lamp, .shadows = false }, .{ .lights = &lamp, .shadows = true } }) |v| {
        var s = sceneOf(&ground, v.lights);
        s.camera = cam;
        s.vat_instances = &split;
        if (v.shadows) s.shadows = .{};
        try shoot(rig, s);
        const want = rig.pixels;
        s.vat_instances = &flat;
        try shoot(rig, s);
        const d = diff(&want, &rig.pixels);
        try testing.expect(d.max <= 4);
        // The strip is in the picture: more than the floor's pixels differ from a frame without it.
        s.vat_instances = &.{};
        try shoot(rig, s);
        try testing.expect(diff(&want, &rig.pixels).over > 200);
    }
}

test "rain puddles form on a flat ground by its facet normal, in the slim wet and the full lit shaders" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const m = try load(a, rig, smooth);
    const slab = Mat4.fromTrs(.{ .translation = Vec3.init(0, -0.1, 0), .scale = Vec3.init(30, 0.2, 30) });
    var split = [_]gpu.Instance3d{.{ .mesh = m.split, .world = slab }};
    var flat = [_]gpu.Instance3d{.{ .mesh = m.flat, .world = slab }};
    var lamp = [_]gpu.Light3d{.{ .position = .{ 1, 2, 2 }, .range = 12, .intensity = 6 }};
    var cam = g3.Camera.perspective(0.9, 1.0, 0.1, 100, .metal);
    cam.lookAt(Vec3.init(0, 3, 6), Vec3.init(0, 0, 0), Vec3.unit_y);
    for ([2]bool{ false, true }) |shadows| {
        var s = sceneOf(&split, &lamp);
        s.camera = cam;
        if (shadows) s.shadows = .{};
        s.wet = .{ .intensity = 1, .wetness = 1, .floor = 0, .puddles = .{ .cover = 1 } };
        try shoot(rig, s);
        const want = rig.pixels;
        s.instances = &flat;
        try shoot(rig, s);
        // Without shadow maps the scene draws through the slim wet variants once they are built (one a frame).
        if (!shadows) {
            try shoot(rig, s);
            try shoot(rig, s);
            try testing.expect(rig.drawer.scene3dStats().slim_draws > 0);
        }
        const d = diff(&want, &rig.pixels);
        try testing.expect(d.max <= 4);
        // Puddles are in the picture: without them the ground looks different.
        s.instances = &split;
        s.wet = .{ .intensity = 1, .wetness = 1, .floor = 0, .puddles = .{ .cover = 0 } };
        try shoot(rig, s);
        try testing.expect(diff(&want, &rig.pixels).over > 300);
    }
}
