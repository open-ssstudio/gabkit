//! The CPU half of the 3D renderer (docs/3d.md "Renderer"): draw-list building, frustum culling, sorting, instancing
//! groups and steady-state allocation freedom, all on a `HeadlessDrawer` (no GPU, no SDL).
const std = @import("std");
const host = @import("../root.zig");
const gpu = host.gpu;
const g3 = host.scene3d;
const Vec3 = g3.Vec3;
const Mat4 = g3.Mat4;

const testing = std.testing;

const Rig = struct {
    h: gpu.HeadlessDrawer,
    cube: gpu.MeshId,
    sphere: gpu.MeshId,
    glass: gpu.MeshId,

    fn init(a: std.mem.Allocator) !Rig {
        var h = try gpu.HeadlessDrawer.init(a, .{ .max_quads = 16 });
        errdefer h.deinit();
        const shapes = host.shapes;
        const cube_bytes = try shapes.cube(a, 1, .{}, &.{});
        defer a.free(cube_bytes);
        const sphere_bytes = try shapes.sphere(a, 0.5, 12, 6, .{}, &.{});
        defer a.free(sphere_bytes);
        const glass_bytes = try shapes.cube(a, 1, .{ .alpha_mode = .blend, .base_color = .{ 1, 1, 1, 0.5 } }, &.{});
        defer a.free(glass_bytes);
        const cube = try h.loadMesh(cube_bytes, null);
        const sphere = try h.loadMesh(sphere_bytes, null);
        const glass = try h.loadMesh(glass_bytes, null);
        return .{ .h = h, .cube = cube, .sphere = sphere, .glass = glass };
    }

    fn deinit(r: *Rig) void {
        r.h.deinit();
    }

    fn camera() g3.Camera {
        var cam = g3.Camera.perspective(1.0, 1.0, 0.1, 100, .metal);
        cam.lookAt(Vec3.init(0, 0, 10), Vec3.zero, Vec3.unit_y);
        return cam;
    }

    fn at(x: f32, y: f32, z: f32) Mat4 {
        return Mat4.translation(Vec3.init(x, y, z));
    }

    fn prepare(r: *Rig, scene: gpu.Scene3d) !gpu.Stats {
        const layers = [_]gpu.Layer{.{ .scene3d = scene }};
        return r.h.prepare(256, 256, .{ .layers = &layers });
    }
};

test "instances of one mesh become one instanced draw, grouped across an interleaved list" {
    var rig = try Rig.init(testing.allocator);
    defer rig.deinit();
    var list: [6]gpu.Instance3d = undefined;
    for (&list, 0..) |*inst, i| inst.* = .{ .mesh = if (i % 2 == 0) rig.cube else rig.sphere, .world = Rig.at(@as(f32, @floatFromInt(i)) - 2.5, 0, 0) };
    _ = try rig.prepare(.{ .camera = Rig.camera(), .instances = &list });
    const counts = rig.h.scene3dCounts();
    try testing.expectEqual(@as(usize, 1), counts.scenes);
    try testing.expectEqual(@as(usize, 2), counts.draws);
    try testing.expectEqual(@as(usize, 6), counts.records);
    const stats = rig.h.scene3dStats();
    try testing.expectEqual(@as(u32, 6), stats.instances);
    try testing.expectEqual(@as(u32, 0), stats.culled);
    try testing.expectEqual(@as(u32, 2), stats.draws);
}

test "the frustum drops instances outside it and an unknown mesh is skipped" {
    var rig = try Rig.init(testing.allocator);
    defer rig.deinit();
    const list = [_]gpu.Instance3d{
        .{ .mesh = rig.cube, .world = Rig.at(0, 0, 0) },
        .{ .mesh = rig.cube, .world = Rig.at(500, 0, 0) }, // far to the side
        .{ .mesh = rig.cube, .world = Rig.at(0, 0, 50) }, // behind the camera
        .{ .mesh = rig.cube, .world = Rig.at(0, 0, -500) }, // beyond the far plane
        .{ .mesh = @fromBackingInt(@intCast(999)) },
        .{ .mesh = @fromBackingInt(@intCast(0)) },
    };
    _ = try rig.prepare(.{ .camera = Rig.camera(), .instances = &list });
    const stats = rig.h.scene3dStats();
    try testing.expectEqual(@as(u32, 4), stats.instances);
    try testing.expectEqual(@as(u32, 3), stats.culled);
    try testing.expectEqual(@as(usize, 1), rig.h.scene3dCounts().records);
}

test "opaque draws sort front to back and blended draws back to front" {
    var rig = try Rig.init(testing.allocator);
    defer rig.deinit();
    const list = [_]gpu.Instance3d{
        .{ .mesh = rig.cube, .world = Rig.at(0, 0, -6) },
        .{ .mesh = rig.cube, .world = Rig.at(0, 0, 4) },
        .{ .mesh = rig.cube, .world = Rig.at(0, 0, -1) },
        .{ .mesh = rig.glass, .world = Rig.at(0, 0, -2) },
        .{ .mesh = rig.glass, .world = Rig.at(0, 0, 3) },
        .{ .mesh = rig.glass, .world = Rig.at(0, 0, -5) },
    };
    _ = try rig.prepare(.{ .camera = Rig.camera(), .instances = &list });
    const records = rig.h.inner.scene.records.items;
    try testing.expectEqual(@as(usize, 6), records.len);
    // Opaque: nearest (z = 4) first.
    const opaque_z = [3]f32{ 4, -1, -6 };
    for (opaque_z, 0..) |z, i| try testing.expectEqual(z, records[i].v[11]);
    // Blended: farthest (z = -5) first.
    const blend_z = [3]f32{ -5, -2, 3 };
    for (blend_z, 0..) |z, i| try testing.expectEqual(z, records[3 + i].v[11]);
    // Two draws: the opaque cubes, then the glass cubes (which stay in one instanced draw: same mesh, consecutive).
    try testing.expectEqual(@as(usize, 2), rig.h.scene3dCounts().draws);
}

test "a viewport rect sets the culling aspect" {
    var rig = try Rig.init(testing.allocator);
    defer rig.deinit();
    const list = [_]gpu.Instance3d{.{ .mesh = rig.cube, .world = Rig.at(6, 0, 0) }};
    var scene: gpu.Scene3d = .{ .camera = Rig.camera(), .instances = &list };
    // A square viewport at fov 1 rad sees about 5.5 m either side at distance 10: x = 6 (half a metre wide) is out.
    _ = try rig.prepare(scene);
    // A wide rect (4:1) widens the horizontal view fourfold: now it is in.
    scene.viewport = .{ .x = 0, .y = 0, .width = 256, .height = 64 };
    _ = try rig.prepare(scene);
    try testing.expectEqual(@as(u32, 0), rig.h.scene3dStats().culled);
}

test "billboards are culled by distance to the view, sorted by texture, and blended ones go last" {
    var rig = try Rig.init(testing.allocator);
    defer rig.deinit();
    const tex_a = rig.h.texture(16, 16);
    const tex_b = rig.h.texture(16, 16);
    const base: gpu.Billboard3d = .{ .texture = tex_a, .src = .{ .x = 0, .y = 0, .w = 16, .h = 16 }, .position = .{ 0, 0, 0 }, .size = .{ 1, 1 } };
    var list: [4]gpu.Billboard3d = .{ base, base, base, base };
    list[1].texture = tex_b;
    list[2].position = .{ 900, 0, 0 };
    list[3].blend = true;
    _ = try rig.prepare(.{ .camera = Rig.camera(), .billboards = &list });
    const counts = rig.h.scene3dCounts();
    try testing.expectEqual(@as(u32, 3), rig.h.scene3dStats().billboards);
    try testing.expectEqual(@as(usize, 12), counts.billboard_vertices);
    try testing.expectEqual(@as(usize, 3), counts.draws);
}

test "a frame without a scene3d layer has no 3D work" {
    var rig = try Rig.init(testing.allocator);
    defer rig.deinit();
    _ = try rig.h.prepare(64, 64, .{ .layers = &.{}, .clear = .{ .r = 1, .g = 2, .b = 3, .a = 255 } });
    const counts = rig.h.scene3dCounts();
    try testing.expectEqual(@as(usize, 0), counts.scenes);
    try testing.expectEqual(@as(usize, 0), counts.draws);
    try testing.expectEqual(@as(u32, 0), rig.h.scene3dStats().instances);
}

test "a warm 3D frame is steady-state allocation free" {
    var counter = std.testing.FailingAllocator.init(testing.allocator, .{});
    const a = counter.allocator();
    var rig = try Rig.init(a);
    defer rig.deinit();
    const tex = rig.h.texture(16, 16);
    var list: [1200]gpu.Instance3d = undefined;
    for (&list, 0..) |*inst, i| {
        const f: f32 = @floatFromInt(i);
        inst.* = .{ .mesh = switch (i % 3) {
            0 => rig.cube,
            1 => rig.sphere,
            else => rig.glass,
        }, .world = Rig.at(@mod(f, 40) - 20, 0, -@mod(f, 17)) };
    }
    const bills = [_]gpu.Billboard3d{
        .{ .texture = tex, .src = .{ .x = 0, .y = 0, .w = 16, .h = 16 }, .position = .{ 0, 0, 0 }, .size = .{ 1, 1 } },
        .{ .texture = tex, .src = .{ .x = 0, .y = 0, .w = 16, .h = 16 }, .position = .{ 1, 0, 0 }, .size = .{ 1, 1 }, .blend = true },
    };
    const scene: gpu.Scene3d = .{ .camera = Rig.camera(), .instances = &list, .billboards = &bills };
    for (0..3) |_| _ = try rig.prepare(scene);
    const allocations = counter.allocations;
    const resizes = counter.resize_index;
    for (0..20) |_| _ = try rig.prepare(scene);
    try testing.expectEqual(allocations, counter.allocations);
    try testing.expectEqual(resizes, counter.resize_index);
}

/// A model of `nodes` nodes, each placing the same one-triangle mesh a little to the right of the last.
fn manyNodes(a: std.mem.Allocator, nodes: usize) ![]u8 {
    const gk_mesh = @import("gk_mesh");
    const format = gk_mesh.format;
    var vertices: [3 * format.vertex_stride]u8 = @splat(0);
    const corners = [3][3]f32{ .{ 0, 0, 0 }, .{ 0.01, 0, 0 }, .{ 0, 0.01, 0 } };
    for (corners, 0..) |p, v| for (p, 0..) |x, k| std.mem.writeInt(u32, vertices[v * format.vertex_stride + k * 4 ..][0..4], @bitCast(x), .little);
    for (0..3) |v| std.mem.writeInt(i16, vertices[v * format.vertex_stride + format.vertex_normal_offset + 4 ..][0..2], 32767, .little);
    const list = try a.alloc(gk_mesh.write.NodeIn, nodes);
    defer a.free(list);
    for (list, 0..) |*n, i| n.* = .{ .mesh = 0, .translation = .{ @as(f32, @floatFromInt(i)) * 0.02 - 3, 0, 0 } };
    return gk_mesh.write.build(a, .{
        .nodes = list,
        .meshes = &.{.{ .first_primitive = 0, .primitive_count = 1 }},
        .primitives = &.{.{ .material = 0, .vertices = &vertices, .indices = .{ .u16 = &.{ 0, 1, 2 } } }},
        .materials = &.{.{}},
    });
}

test "a model's primitives are counted over its nodes: 300 nodes draw, past the key's 13 bits it is refused" {
    const a = testing.allocator;
    var rig = try Rig.init(a);
    defer rig.deinit();
    const bytes = try manyNodes(a, 300);
    defer a.free(bytes);
    const many = try rig.h.loadMesh(bytes, null);
    try testing.expectEqual(@as(u32, 300), rig.h.inner.scene.meshInfo(many).?.primitives);
    const list = [_]gpu.Instance3d{.{ .mesh = many }};
    _ = try rig.prepare(.{ .camera = Rig.camera(), .instances = &list });
    const counts = rig.h.scene3dCounts();
    try testing.expectEqual(@as(usize, 300), counts.records);
    // One draw per primitive, each a distinct primitive index (an overflowing u8 would repeat them).
    try testing.expectEqual(@as(usize, 300), counts.draws);
    var seen: [300]bool = @splat(false);
    for (rig.h.inner.scene.draws.items) |d| {
        try testing.expect(!seen[d.prim]);
        seen[d.prim] = true;
    }
    const too_many = try manyNodes(a, 8192);
    defer a.free(too_many);
    try testing.expectError(error.TooManyPrimitives, rig.h.loadMesh(too_many, null));
    const limit = try manyNodes(a, 8191);
    defer a.free(limit);
    const at_limit = try rig.h.loadMesh(limit, null);
    rig.h.unloadMesh(at_limit);
}

test "equal sort keys keep submission order" {
    var rig = try Rig.init(testing.allocator);
    defer rig.deinit();
    var list: [40]gpu.Instance3d = undefined;
    for (&list, 0..) |*inst, i| inst.* = .{ .mesh = rig.cube, .world = Rig.at(0, 0, 0), .tint = .{ @as(f32, @floatFromInt(i)), 0, 0, 1 } };
    _ = try rig.prepare(.{ .camera = Rig.camera(), .instances = &list });
    const records = rig.h.inner.scene.records.items;
    try testing.expectEqual(@as(usize, 40), records.len);
    for (records, 0..) |r, i| try testing.expectEqual(@as(f32, @floatFromInt(i)), r.v[12]);
}

test "an unloaded mesh id is dead at once and never names the model that reuses its slot" {
    var rig = try Rig.init(testing.allocator);
    defer rig.deinit();
    const a = testing.allocator;
    const old = rig.sphere;
    const list = [_]gpu.Instance3d{.{ .mesh = old }};
    _ = try rig.prepare(.{ .camera = Rig.camera(), .instances = &list });
    try testing.expectEqual(@as(u32, 1), rig.h.scene3dStats().instances);
    rig.h.unloadMesh(old);
    // Dead before the next frame is prepared, and a second unload is harmless.
    try testing.expect(rig.h.inner.scene.meshInfo(old) == null);
    rig.h.unloadMesh(old);
    _ = try rig.prepare(.{ .camera = Rig.camera(), .instances = &list });
    try testing.expectEqual(@as(u32, 0), rig.h.scene3dStats().instances);
    // The slot is free now: a new model takes it under another generation.
    const bytes = try host.shapes.cube(a, 1, .{}, &.{});
    defer a.free(bytes);
    const fresh = try rig.h.loadMesh(bytes, null);
    try testing.expectEqual(@as(u32, @backingInt(old)) & 0xFFFF, @as(u32, @backingInt(fresh)) & 0xFFFF);
    try testing.expect(old != fresh);
    _ = try rig.prepare(.{ .camera = Rig.camera(), .instances = &list });
    try testing.expectEqual(@as(u32, 0), rig.h.scene3dStats().instances);
    const live = [_]gpu.Instance3d{.{ .mesh = fresh }};
    _ = try rig.prepare(.{ .camera = Rig.camera(), .instances = &live });
    try testing.expectEqual(@as(u32, 1), rig.h.scene3dStats().instances);
}

test "an empty or non-finite viewport draws nothing and a billboard with an array texture is refused" {
    var rig = try Rig.init(testing.allocator);
    defer rig.deinit();
    const list = [_]gpu.Instance3d{.{ .mesh = rig.cube }};
    var scene: gpu.Scene3d = .{ .camera = Rig.camera(), .instances = &list };
    for ([_]g3.Viewport{
        .{ .x = 0, .y = 0, .width = 0, .height = 64 },
        .{ .x = 0, .y = 0, .width = 64, .height = std.math.nan(f32) },
        .{ .x = std.math.inf(f32), .y = 0, .width = 64, .height = 64 },
        .{ .x = 0, .y = 0, .width = -5, .height = 64 },
    }) |vp| {
        scene.viewport = vp;
        _ = try rig.prepare(scene);
        try testing.expectEqual(@as(usize, 0), rig.h.scene3dCounts().draws);
    }
    scene.viewport = .{ .x = -50, .y = 0, .width = 128, .height = 128 };
    _ = try rig.prepare(scene);
    try testing.expectEqual(@as(usize, 1), rig.h.scene3dCounts().draws);
    var array_texture = rig.h.texture(16, 16);
    array_texture.layers = 4;
    const bills = [_]gpu.Billboard3d{.{ .texture = array_texture, .src = .{ .x = 0, .y = 0, .w = 16, .h = 16 }, .position = .{ 0, 0, 0 }, .size = .{ 1, 1 } }};
    try testing.expectError(error.ArrayTextureBillboard, rig.prepare(.{ .camera = Rig.camera(), .billboards = &bills }));
}

test "a wide billboard whose pivot is at its edge is kept while any corner is in view" {
    var rig = try Rig.init(testing.allocator);
    defer rig.deinit();
    const tex = rig.h.texture(16, 16);
    // Camera at z = 10, fov 1 rad (about 5.5 m half-width at the origin plane). Position 9 m to the side, 8 m wide with the
    // pivot at the right edge: its corner at x = 1 is in view though its position is not.
    const wide: gpu.Billboard3d = .{ .texture = tex, .src = .{ .x = 0, .y = 0, .w = 16, .h = 16 }, .position = .{ 9, 0, 0 }, .size = .{ 8, 0.5 }, .pivot = .{ 1, 0.5 } };
    var far = wide;
    far.position = .{ 30, 0, 0 };
    const list = [_]gpu.Billboard3d{ wide, far };
    _ = try rig.prepare(.{ .camera = Rig.camera(), .billboards = &list });
    try testing.expectEqual(@as(u32, 1), rig.h.scene3dStats().billboards);
}
