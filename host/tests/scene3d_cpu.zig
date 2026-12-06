//! The CPU half of the 3D renderer (docs/3d.md "Renderer"): draw-list building, frustum culling, sorting, instancing
//! groups and steady-state allocation freedom, all on a `HeadlessDrawer` (no GPU, no SDL).
const std = @import("std");
const host = @import("../root.zig");
const gpu = host.gpu;
const ui = host.ui;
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

// ---------------------------------------------------------------------------------------------------------------------
// GPU skinning and VAT crowds, CPU side (docs/3d.md "GPU skinning", "VAT crowds"): batching, palette staging, culling.

const fixture = @import("anim_fixture.zig");

/// A headless drawer with the skinned strip (2 joints) and a VAT of it: one looping clip `bend` (two poses) and `sway`.
const Crowd = struct {
    h: gpu.HeadlessDrawer,
    strip: gpu.MeshId,
    vat: gpu.VatId,
    pal: [][16]f32,

    fn init(a: std.mem.Allocator) !Crowd {
        return initWith(a, .{});
    }

    fn initWith(a: std.mem.Allocator, device_options: gpu.Device.Options) !Crowd {
        var h = try gpu.HeadlessDrawer.initWith(a, .{ .max_quads = 16 }, device_options);
        errdefer h.deinit();
        const bytes = try fixture.skinnedBlob(a, false, .{ 1, 1, 1, 1 });
        defer a.free(bytes);
        const strip = try h.loadMesh(bytes, null);
        const rest = try fixture.palette(a, false, 0, 0);
        defer a.free(rest);
        const bent = try fixture.palette(a, false, 0.8, 0);
        const poses = [_]fixture.Pose{ fixture.pose(rest), fixture.pose(bent) };
        const clips = [_]fixture.ClipPoses{
            .{ .name = "bend", .fps = 10, .loop = true, .poses = &poses },
            .{ .name = "sway", .fps = 10, .loop = false, .poses = poses[0..1] },
        };
        const vat_bytes = try fixture.vatBlob(a, bytes, &clips);
        defer a.free(vat_bytes);
        const vat = try h.loadVat(strip, vat_bytes);
        return .{ .h = h, .strip = strip, .vat = vat, .pal = bent };
    }

    fn deinit(c: *Crowd, a: std.mem.Allocator) void {
        a.free(c.pal);
        c.h.deinit();
    }

    fn prepare(c: *Crowd, scene: gpu.Scene3d) !gpu.Stats {
        const layers = [_]gpu.Layer{.{ .scene3d = scene }};
        return c.h.prepare(256, 256, .{ .layers = &layers });
    }
};

fn cameraAt10() g3.Camera {
    var cam = g3.Camera.perspective(1.0, 1.0, 0.1, 100, .metal);
    cam.lookAt(Vec3.init(0, 0, 10), Vec3.zero, Vec3.unit_y);
    return cam;
}

test "skinned instances of one mesh batch into one draw and stage one palette each, visible ones only" {
    const a = testing.allocator;
    var c = try Crowd.init(a);
    defer c.deinit(a);
    var list: [5]gpu.Instance3d = undefined;
    for (&list, 0..) |*inst, i| inst.* = .{ .mesh = c.strip, .world = Rig.at(@as(f32, @floatFromInt(i)) - 2, 0, 0), .skin = c.pal };
    list[4].world = Rig.at(900, 0, 0); // far outside the frustum: no draw record, no palette
    _ = try c.prepare(.{ .camera = cameraAt10(), .instances = &list });
    try testing.expectEqual(@as(u32, 4), c.h.scene3dStats().skinned);
    try testing.expectEqual(@as(u32, 1), c.h.scene3dStats().draws);
    try testing.expectEqual(@as(u32, 1), c.h.scene3dStats().culled);
    try testing.expectEqual(@as(u32, 4 * 2 * 64), c.h.scene3dStats().palette_bytes);
    const counts = c.h.scene3dCounts();
    try testing.expectEqual(@as(usize, 4), counts.records);
}

test "an instance without a usable palette draws the bind pose through the static pipeline, and the palette bases of good ones follow submission order" {
    const a = testing.allocator;
    var c = try Crowd.init(a);
    defer c.deinit(a);
    const short = c.pal[0..1];
    const list = [_]gpu.Instance3d{
        .{ .mesh = c.strip, .world = Rig.at(-1, 0, 0), .skin = short }, // too short for the skin: bind pose
        .{ .mesh = c.strip, .world = Rig.at(1, 0, 0) }, // no palette at all: bind pose
        .{ .mesh = c.strip, .world = Rig.at(0, 0, 0), .skin = c.pal, .skin_index = 7 }, // names no skin: bind pose
    };
    _ = try c.prepare(.{ .camera = cameraAt10(), .instances = &list });
    const stats = c.h.scene3dStats();
    try testing.expectEqual(@as(u32, 0), stats.skinned);
    try testing.expectEqual(@as(u32, 1), stats.draws);
    try testing.expectEqual(@as(u32, 0), stats.palette_bytes);
    try testing.expectEqual(@as(usize, 3), c.h.scene3dCounts().records);
    const first = c.h.inner.scene.draws.items[0];
    try testing.expect(first.kind == .mesh);
    try testing.expectEqual(@as(u32, 3), first.count);
    // The record is the model's static one: the instance's world (the strip's node transform is the identity).
    try testing.expectEqual(@as(f32, 1), c.h.inner.scene.records.items[1].v[9]);
    // Two good instances: palette bases 0 and 2 (matrices), in submission order.
    const good = [_]gpu.Instance3d{
        .{ .mesh = c.strip, .world = Rig.at(-1, 0, 0), .skin = c.pal },
        .{ .mesh = c.strip, .world = Rig.at(1, 0, 0), .skin = c.pal },
    };
    _ = try c.prepare(.{ .camera = cameraAt10(), .instances = &good });
    const state = &c.h.inner.scene;
    try testing.expectEqual(@as(usize, 4), state.palette.items.len);
    try testing.expectEqualSlices(f32, &c.pal[1], &state.palette.items[1]);
    const rec = state.records.items;
    try testing.expectEqual(@as(f32, 0), rec[0].v[21]);
    try testing.expectEqual(@as(f32, 2), rec[1].v[21]);
    try testing.expect(state.draws.items[0].kind == .skin);
}

fn drew(h: *gpu.HeadlessDrawer, kind: anytype, prim: u32) bool {
    for (h.inner.scene.draws.items) |d| if (d.kind == kind and d.prim == prim) return true;
    return false;
}

test "a model with two skins draws only the skin an instance's palette is for, and its static primitives once, with skin 0" {
    const a = testing.allocator;
    var h = try gpu.HeadlessDrawer.init(a, .{ .max_quads = 16 });
    defer h.deinit();
    const bytes = try fixture.twoSkinBlob(a, .{ 1, 1, 1, 1 });
    defer a.free(bytes);
    const mesh = try h.loadMesh(bytes, null);
    var pal: [3][16]f32 = undefined;
    for (&pal) |*m| m.* = Mat4.identity.m;
    const layers = struct {
        fn run(hh: *gpu.HeadlessDrawer, list: []const gpu.Instance3d) !@TypeOf(hh.scene3dStats()) {
            const l = [_]gpu.Layer{.{ .scene3d = .{ .camera = cameraAt10(), .instances = list } }};
            _ = try hh.prepare(256, 256, .{ .layers = &l });
            return hh.scene3dStats();
        }
    };
    // Skin 0 (2 joints): its primitive skinned, the other skin's skipped, the static one drawn: two draws.
    var stats = try layers.run(&h, &.{.{ .mesh = mesh, .skin = pal[0..2], .skin_index = 0 }});
    try testing.expectEqual(@as(u32, 1), stats.skinned);
    try testing.expectEqual(@as(u32, 2), stats.draws);
    try testing.expectEqual(@as(u32, 2 * 64), stats.palette_bytes);
    try testing.expect(drew(&h, .skin, 0) and drew(&h, .mesh, 2) and !drew(&h, .skin, 1));
    // Skin 1 needs 3 matrices: 3 give its primitive skinned; the static one rides on skin 0's instance, not this one.
    stats = try layers.run(&h, &.{.{ .mesh = mesh, .skin = pal[0..3], .skin_index = 1 }});
    try testing.expectEqual(@as(u32, 1), stats.skinned);
    try testing.expectEqual(@as(u32, 1), stats.draws);
    try testing.expectEqual(@as(u32, 3 * 64), stats.palette_bytes);
    try testing.expect(drew(&h, .skin, 1) and !drew(&h, .mesh, 2) and !drew(&h, .skin, 0));
    // Skin 1 with the 2 matrices of skin 0: too short for it, so the whole model is its bind pose (three static draws).
    stats = try layers.run(&h, &.{.{ .mesh = mesh, .skin = pal[0..2], .skin_index = 1 }});
    try testing.expectEqual(@as(u32, 0), stats.skinned);
    try testing.expectEqual(@as(u32, 3), stats.draws);
    // One instance per skin: both skinned primitives and the static one, drawn once: three draws, the static one single.
    stats = try layers.run(&h, &.{
        .{ .mesh = mesh, .skin = pal[0..2], .skin_index = 0 },
        .{ .mesh = mesh, .skin = pal[0..3], .skin_index = 1 },
    });
    try testing.expectEqual(@as(u32, 2), stats.skinned);
    try testing.expectEqual(@as(u32, 3), stats.draws);
    try testing.expectEqual(@as(u32, 5 * 64), stats.palette_bytes);
    for (h.inner.scene.draws.items) |d| if (d.kind == .mesh) try testing.expectEqual(@as(u32, 1), d.count);
}

test "the skinned bound follows the joints' bind matrices: a rotated and translated armature is not culled where its vertices are" {
    const a = testing.allocator;
    var h = try gpu.HeadlessDrawer.init(a, .{ .max_quads = 16 });
    defer h.deinit();
    // The skeleton's root is 30 m along +X and turned a quarter about Z; the inverse binds are the identity, so the bind
    // pose's skin matrices are that transform. An instance 30 m back along -X puts the strip at the origin, in view.
    const s = std.math.sqrt1_2;
    const bytes = try fixture.armatureBlob(a, false, .{ 1, 1, 1, 1 }, .{ .translation = .{ 30, 0, 0 }, .rotation = .{ 0, 0, s, s } });
    defer a.free(bytes);
    const mesh = try h.loadMesh(bytes, null);
    const arm: [16]f32 = .{ 0, 1, 0, 0, -1, 0, 0, 0, 0, 0, 1, 0, 30, 0, 0, 1 };
    const pal = [2][16]f32{ arm, arm };
    const list = [_]gpu.Instance3d{.{ .mesh = mesh, .world = Rig.at(-30, 0, 0), .skin = &pal }};
    const layers = [_]gpu.Layer{.{ .scene3d = .{ .camera = cameraAt10(), .instances = &list } }};
    _ = try h.prepare(256, 256, .{ .layers = &layers });
    try testing.expectEqual(@as(u32, 0), h.scene3dStats().culled);
    try testing.expectEqual(@as(u32, 1), h.scene3dStats().skinned);
    try testing.expectEqual(@as(u32, 1), h.scene3dStats().draws);
    // Without its palette the same instance sits at the skeleton's rest pose (every joint's world times inverse bind is the
    // armature's transform), so it does not jump: not culled, one static draw, its record the instance world times the armature.
    const bare = [_]gpu.Instance3d{.{ .mesh = mesh, .world = Rig.at(-30, 0, 0) }};
    const bare_layers = [_]gpu.Layer{.{ .scene3d = .{ .camera = cameraAt10(), .instances = &bare } }};
    _ = try h.prepare(256, 256, .{ .layers = &bare_layers });
    try testing.expectEqual(@as(u32, 0), h.scene3dStats().culled);
    try testing.expectEqual(@as(u32, 0), h.scene3dStats().skinned);
    try testing.expectEqual(@as(u32, 1), h.scene3dStats().draws);
    try testing.expect(h.inner.scene.draws.items[0].kind == .mesh);
    const r = h.inner.scene.records.items[0].v;
    const want = [12]f32{ 0, 1, 0, -1, 0, 0, 0, 0, 1, 0, 0, 0 };
    for (want, r[0..12]) |w, g| try testing.expectApproxEqAbs(w, g, 1e-5);
}

fn loadAndUnloadVat(a: std.mem.Allocator, mesh_bytes: []const u8, vat_bytes: []const u8) !void {
    var h = try gpu.HeadlessDrawer.init(a, .{ .max_quads = 16 });
    defer h.deinit();
    const mesh = try h.loadMesh(mesh_bytes, null);
    const first = try h.loadVat(mesh, vat_bytes);
    const second = try h.loadVat(mesh, vat_bytes);
    try testing.expectEqual(@as(u32, 2), h.vatClipCount(first));
    h.unloadVat(first);
    try testing.expectEqual(@as(u32, 0), h.vatClipCount(first));
    _ = second;
}

test "an atlas over the limit is VatTooLarge, and nothing is left loaded" {
    const a = testing.allocator;
    var c = try Crowd.init(a);
    defer c.deinit(a);
    const bytes = try fixture.skinnedBlob(a, false, .{ 1, 1, 1, 1 });
    defer a.free(bytes);
    const rest = try fixture.palette(a, false, 0, 0);
    defer a.free(rest);
    const poses = [_]fixture.Pose{fixture.pose(rest)};
    const vat_bytes = try fixture.vatBlob(a, bytes, &.{.{ .name = "one", .fps = 10, .loop = true, .poses = &poses }});
    defer a.free(vat_bytes);
    c.h.inner.scene.max_vat_bytes = 1; // any atlas is bigger
    try testing.expectError(error.VatTooLarge, c.h.loadVat(c.strip, vat_bytes));
    c.h.inner.scene.max_vat_bytes = 1 << 20;
    const ok = try c.h.loadVat(c.strip, vat_bytes);
    try testing.expectEqual(@as(u32, 1), c.h.vatClipCount(ok));
}

test "loading a VAT frees every allocation exactly once when an allocation fails" {
    const a = testing.allocator;
    const bytes = try fixture.skinnedBlob(a, false, .{ 1, 1, 1, 1 });
    defer a.free(bytes);
    const rest = try fixture.palette(a, false, 0, 0);
    defer a.free(rest);
    const bent = try fixture.palette(a, false, 0.8, 0);
    defer a.free(bent);
    const poses = [_]fixture.Pose{ fixture.pose(rest), fixture.pose(bent) };
    const clips = [_]fixture.ClipPoses{
        .{ .name = "bend", .fps = 10, .loop = true, .poses = &poses },
        .{ .name = "sway", .fps = 10, .loop = false, .poses = poses[0..1] },
    };
    const vat_bytes = try fixture.vatBlob(a, bytes, &clips);
    defer a.free(vat_bytes);
    try testing.checkAllAllocationFailures(a, loadAndUnloadVat, .{ bytes, vat_bytes });
}

test "the skinned bound is the bind box grown by the margin: default, per mesh and per instance" {
    const a = testing.allocator;
    var c = try Crowd.init(a);
    defer c.deinit(a);
    // The strip is 1 m wide, centred on x; the frustum's half-width at z = 0 is 10 * tan(0.5) = 5.46 m. At x = 6.06 the bind
    // box starts at 5.56: outside. The default margin (a quarter of the 2 m edge) reaches 5.06: inside.
    var inst: gpu.Instance3d = .{ .mesh = c.strip, .world = Rig.at(6.06, 0, 0), .skin = c.pal };
    const scene = struct {
        fn run(cr: *Crowd, i: *const gpu.Instance3d) !u32 {
            const one = [_]gpu.Instance3d{i.*};
            _ = try cr.prepare(.{ .camera = cameraAt10(), .instances = &one });
            return cr.h.scene3dStats().skinned;
        }
    };
    try testing.expectEqual(@as(u32, 1), try scene.run(&c, &inst));
    c.h.setSkinMargin(c.strip, 0);
    try testing.expectEqual(@as(u32, 0), try scene.run(&c, &inst));
    inst.skin_margin = 1; // the instance's own margin wins over the mesh's
    try testing.expectEqual(@as(u32, 1), try scene.run(&c, &inst));
}

test "a thousand VAT instances are one draw, clip boxes cull, an unknown clip is skipped" {
    const a = testing.allocator;
    var c = try Crowd.init(a);
    defer c.deinit(a);
    var crowd: [1003]gpu.VatInstance3d = undefined;
    for (crowd[0..1000], 0..) |*u, i| {
        const f: f32 = @floatFromInt(i);
        u.* = .{ .vat = c.vat, .world = Rig.at(@mod(f, 25) * 0.3 - 4, 0, -@mod(f, 7)), .clip = @intCast(i % 2), .time = f * 0.01 };
    }
    crowd[1000] = .{ .vat = c.vat, .world = Rig.at(900, 0, 0), .clip = 0 }; // outside the frustum
    crowd[1001] = .{ .vat = c.vat, .world = Rig.at(0, 0, 0), .clip = 7 }; // no such clip
    crowd[1002] = .{ .vat = c.vat, .world = Rig.at(0, 0, 0), .clip = 0, .blend_clip = 1, .blend = 0.5 };
    _ = try c.prepare(.{ .camera = cameraAt10(), .vat_instances = &crowd });
    const stats = c.h.scene3dStats();
    try testing.expectEqual(@as(u32, 1001), stats.vat);
    try testing.expectEqual(@as(u32, 1), stats.draws);
    try testing.expectEqual(@as(u32, 1002), stats.instances); // the unknown clip is not counted
    try testing.expect(stats.culled >= 1);
    try testing.expectEqual(@as(usize, 1001), c.h.scene3dCounts().records);
}

test "warm skinned and VAT frames are steady-state allocation free on the headless path" {
    var counter = std.testing.FailingAllocator.init(testing.allocator, .{});
    const a = counter.allocator();
    var c = try Crowd.init(a);
    defer c.deinit(a);
    var skinned: [8]gpu.Instance3d = undefined;
    for (&skinned, 0..) |*inst, i| inst.* = .{ .mesh = c.strip, .world = Rig.at(@as(f32, @floatFromInt(i)) - 4, 0, 0), .skin = c.pal };
    var crowd: [1200]gpu.VatInstance3d = undefined;
    for (&crowd, 0..) |*u, i| {
        const f: f32 = @floatFromInt(i);
        u.* = .{ .vat = c.vat, .world = Rig.at(@mod(f, 40) * 0.2 - 4, 0, -@mod(f, 13)), .clip = @intCast(i % 2), .time = f * 0.03, .blend_clip = if (i % 5 == 0) 0 else null, .blend = 0.3 };
    }
    const scene: gpu.Scene3d = .{ .camera = cameraAt10(), .instances = &skinned, .vat_instances = &crowd };
    for (0..3) |_| _ = try c.prepare(scene);
    const allocations = counter.allocations;
    const resizes = counter.resize_index;
    for (0..20) |_| _ = try c.prepare(scene);
    try testing.expectEqual(allocations, counter.allocations);
    try testing.expectEqual(resizes, counter.resize_index);
}

// ---------------------------------------------------------------------------------------------------------------------
// Outline and see-through silhouette (GKIT-116.10): `Instance3d.outline`, `Instance3d.silhouette` and the same on `VatInstance3d`.

test "an outline and a silhouette are one more draw each, batched across instances, for static, skinned and VAT instances" {
    const a = testing.allocator;
    var c = try Crowd.init(a);
    defer c.deinit(a);
    var list: [7]gpu.Instance3d = undefined;
    for (&list, 0..) |*inst, i| {
        inst.* = .{ .mesh = c.strip, .world = Rig.at(@as(f32, @floatFromInt(i)) - 3, 0, 0), .outline = .{ .width = 3 }, .silhouette = .{} };
        if (i < 4) inst.skin = c.pal; // four skinned, three through the static pipeline
    }
    var crowd: [6]gpu.VatInstance3d = undefined;
    for (&crowd, 0..) |*u, i| u.* = .{ .vat = c.vat, .world = Rig.at(@as(f32, @floatFromInt(i)) - 3, -2, 0), .outline = .{}, .silhouette = .{} };
    _ = try c.prepare(.{ .camera = cameraAt10(), .instances = &list, .vat_instances = &crowd });
    const stats = c.h.scene3dStats();
    // Three groups, each with one silhouette draw and one outline draw.
    try testing.expectEqual(@as(u32, 6), stats.fx_draws);
    try testing.expectEqual(@as(u32, 13), stats.outlines);
    try testing.expectEqual(@as(u32, 13), stats.silhouettes);
    try testing.expectEqual(@as(u32, 3 + 6), stats.draws);
    try testing.expectEqual(@as(usize, 13 * 3), c.h.scene3dCounts().records);
}

test "an outline record carries the colour, the width and the wading flag, and the silhouette the same with width 0" {
    const a = testing.allocator;
    var c = try Crowd.initWith(a, .{ .wading_clip = true });
    defer c.deinit(a);
    const list = [_]gpu.Instance3d{.{ .mesh = c.strip, .world = Rig.at(0, 0, 0), .skin = c.pal, .wade = true, .flash = .{ 1, 0, 0, 1 }, .emissive = .{ 1, 1, 1 }, .outline = .{ .color = .{ 0.1, 0.2, 0.3, 0.4 }, .width = 5 }, .silhouette = .{ .color = .{ 1, 0, 0, 0.5 } } }};
    const crowd = [_]gpu.VatInstance3d{.{ .vat = c.vat, .world = Rig.at(0, -2, 0), .wade = true, .flash = .{ 0, 1, 0, 1 }, .outline = .{ .width = 7 } }};
    _ = try c.prepare(.{ .camera = cameraAt10(), .instances = &list, .vat_instances = &crowd, .clip_height = 0 });
    const records = c.h.inner.scene.records.items;
    // Submission order: the VAT record, the skinned one, then the silhouette, the skinned outline and the VAT outline.
    try testing.expectEqual(@as(usize, 5), records.len);
    const sil = records[2].v;
    try testing.expectEqualSlices(f32, &.{ 1, 0, 0, 0.5 }, sil[12..16]);
    try testing.expectEqual(@as(f32, 0), sil[16]);
    try testing.expectEqualSlices(f32, &.{ 0, 0, 0 }, sil[18..21]);
    try testing.expectEqual(@as(u32, 0x8000_0000), @as(u32, @bitCast(sil[22]))); // wading survives
    try testing.expectEqual(@as(f32, 0), sil[23]);
    const out = records[3].v;
    try testing.expectEqualSlices(f32, &.{ 0.1, 0.2, 0.3, 0.4 }, out[12..16]);
    try testing.expectEqual(@as(f32, 5), out[16]);
    try testing.expectEqual(records[1].v[21], out[21]); // the palette base
    const vat = records[4].v;
    try testing.expectEqualSlices(f32, &.{ 0, 0, 0, 1 }, vat[12..16]);
    try testing.expectEqual(@as(u32, 0x8000_0000) | @as(u32, @bitCast(@as(f32, 7))), @as(u32, @bitCast(vat[23])));
    try testing.expectEqual(records[0].v[16], vat[16]); // the animation words stay
}

test "no outline, a width of zero, a colour with no alpha or a non-finite width draw nothing extra; a blended primitive is left out" {
    var rig = try Rig.init(testing.allocator);
    defer rig.deinit();
    const nan = std.math.nan(f32);
    const list = [_]gpu.Instance3d{
        .{ .mesh = rig.cube },
        .{ .mesh = rig.cube, .outline = .{ .width = 0 } },
        .{ .mesh = rig.cube, .outline = .{ .width = nan } },
        .{ .mesh = rig.cube, .outline = .{ .color = .{ 1, 1, 1, 0 } }, .silhouette = .{ .color = .{ 1, 1, 1, 0 } } },
        .{ .mesh = rig.cube, .silhouette = .{ .color = .{ nan, 1, 1, 1 } } }, // a bad component is 0, the silhouette stays
        .{ .mesh = rig.glass, .outline = .{}, .silhouette = .{} },
    };
    _ = try rig.prepare(.{ .camera = Rig.camera(), .instances = &list });
    const stats = rig.h.scene3dStats();
    try testing.expectEqual(@as(u32, 1), stats.fx_draws);
    try testing.expectEqual(@as(u32, 0), stats.outlines);
    try testing.expectEqual(@as(u32, 1), stats.silhouettes);
    try testing.expectEqual(@as(usize, 6 + 1), rig.h.scene3dCounts().records);
}

test "the instances with a silhouette draw after the others, so the silhouette never sees their own parts" {
    var rig = try Rig.init(testing.allocator);
    defer rig.deinit();
    const list = [_]gpu.Instance3d{
        .{ .mesh = rig.cube },
        .{ .mesh = rig.cube, .silhouette = .{} },
        .{ .mesh = rig.cube },
        .{ .mesh = rig.cube, .silhouette = .{} },
    };
    _ = try rig.prepare(.{ .camera = Rig.camera(), .instances = &list });
    // Two groups of one mesh (the two plain cubes, then the two with a silhouette), then the silhouette's own draw.
    const stats = rig.h.scene3dStats();
    try testing.expectEqual(@as(u32, 1), stats.fx_draws);
    try testing.expectEqual(@as(u32, 3), stats.draws);
    const scene = rig.h.inner.scene.scenes.items[0];
    try testing.expectEqual(@as(u32, 1), scene.draws_late - scene.draws_begin);
    try testing.expectEqual(@as(u32, 2), scene.draws_blended - scene.draws_begin);
    try testing.expectEqual(scene.fx_outline, scene.fx_end);
}

test "a warm frame with outlines and silhouettes is steady-state allocation free" {
    var counter = std.testing.FailingAllocator.init(testing.allocator, .{});
    const a = counter.allocator();
    var c = try Crowd.init(a);
    defer c.deinit(a);
    var skinned: [8]gpu.Instance3d = undefined;
    for (&skinned, 0..) |*inst, i| inst.* = .{ .mesh = c.strip, .world = Rig.at(@as(f32, @floatFromInt(i)) - 4, 0, 0), .skin = c.pal, .outline = .{}, .silhouette = .{} };
    var crowd: [300]gpu.VatInstance3d = undefined;
    for (&crowd, 0..) |*u, i| {
        const f: f32 = @floatFromInt(i);
        u.* = .{ .vat = c.vat, .world = Rig.at(@mod(f, 40) * 0.2 - 4, 0, -@mod(f, 13)), .clip = @intCast(i % 2), .outline = if (i % 3 == 0) .{} else null, .silhouette = if (i % 2 == 0) .{} else null };
    }
    const scene: gpu.Scene3d = .{ .camera = cameraAt10(), .instances = &skinned, .vat_instances = &crowd };
    for (0..3) |_| _ = try c.prepare(scene);
    const allocations = counter.allocations;
    const resizes = counter.resize_index;
    for (0..20) |_| _ = try c.prepare(scene);
    try testing.expectEqual(allocations, counter.allocations);
    try testing.expectEqual(resizes, counter.resize_index);
}

// ---------------------------------------------------------------------------------------------------------------------
// Blob shadows (docs/3d.md "Blob shadows").

/// The 3D stats of one prepared frame.
fn sceneStats(c: *Crowd, scene: gpu.Scene3d) !gpu.Scene3dStats {
    _ = try c.prepare(scene);
    return c.h.scene3dStats();
}

fn blobCrowd(c: *const Crowd, units: []gpu.VatInstance3d) void {
    for (units, 0..) |*u, i| {
        const f: f32 = @floatFromInt(i);
        u.* = .{ .vat = c.vat, .world = Rig.at(@mod(f, 25) * 0.3 - 4, 0, -@mod(f, 7)), .clip = @intCast(i % 2) };
    }
}

test "every blob shadow of a scene is one draw, up to the quad capacity, and a scene without them is as it was" {
    const a = testing.allocator;
    var c = try Crowd.init(a);
    defer c.deinit(a);
    var crowd: [10]gpu.VatInstance3d = undefined;
    blobCrowd(&c, &crowd);
    const plain = try sceneStats(&c, .{ .camera = cameraAt10(), .vat_instances = &crowd });
    try testing.expectEqual(@as(u32, 0), plain.blobs);
    try testing.expectEqual(@as(u32, 0), plain.blob_draws);
    try testing.expectEqual(@as(u32, 1), plain.draws);
    const plain_vertices = c.h.scene3dCounts().billboard_vertices;

    // A blob for each of the crowd's units, a list of the game's own, an instance's and a billboard's: one draw for all.
    const tex = c.h.texture(16, 16);
    const own = [_]gpu.BlobShadow3d{
        .{ .position = .{ 0, 0, 1 } },
        .{ .position = .{ 1, 0, 1 }, .radius = .{ 1, 0.4 }, .yaw = 0.5, .opacity = 0.6, .softness = 1 },
        .{ .position = .{ 900, 0, 0 } }, // outside the view
        .{ .position = .{ 0, 0, 0 }, .radius = .{ 0, 1 } }, // no size
        .{ .position = .{ std.math.nan(f32), 0, 0 } },
    };
    const mesh = [_]gpu.Instance3d{.{ .mesh = c.strip, .world = Rig.at(-1, 0, 0), .blob = .{} }};
    const bills = [_]gpu.Billboard3d{.{ .texture = tex, .src = .{ .x = 0, .y = 0, .w = 16, .h = 16 }, .position = .{ 2, 0, 0 }, .size = .{ 1, 1 }, .blob = .{ .radius = .{ 0.3, 0.3 } } }};
    const stats = try sceneStats(&c, .{ .camera = cameraAt10(), .vat_instances = &crowd, .instances = &mesh, .billboards = &bills, .blob_shadows = &own, .crowd_blobs = .{} });
    try testing.expectEqual(@as(u32, 10 + 2 + 1 + 1), stats.blobs);
    try testing.expectEqual(@as(u32, 1), stats.blob_draws);
    // The crowd's draw, the strip's, the billboard's and the one for all the blobs.
    try testing.expectEqual(@as(u32, 4), stats.draws);
    try testing.expectEqual(plain_vertices + 4 + 14 * 4, c.h.scene3dCounts().billboard_vertices);
}

test "more blob shadows than the quad capacity take one draw per capacity" {
    const a = testing.allocator;
    var c = try Crowd.init(a);
    defer c.deinit(a);
    var list: [40]gpu.BlobShadow3d = undefined;
    for (&list, 0..) |*b, i| b.* = .{ .position = .{ @as(f32, @floatFromInt(i % 10)) * 0.5 - 2, 0, -@as(f32, @floatFromInt(i / 10)) } };
    const ground = [_]gpu.Instance3d{.{ .mesh = c.strip, .world = Rig.at(0, 0, 0) }};
    const stats = try sceneStats(&c, .{ .camera = cameraAt10(), .instances = &ground, .blob_shadows = &list });
    try testing.expectEqual(@as(u32, 40), stats.blobs);
    // The drawer's quad capacity in this rig is 16.
    try testing.expectEqual(@as(u32, 3), stats.blob_draws);
}

test "a unit that casts no shadow gets no crowd blob, and its own blob wins over the crowd's" {
    const a = testing.allocator;
    var c = try Crowd.init(a);
    defer c.deinit(a);
    var crowd: [6]gpu.VatInstance3d = undefined;
    blobCrowd(&c, &crowd);
    crowd[0].cast = .none;
    crowd[1].blob = .{ .radius = .{ 2, 2 } };
    const stats = try sceneStats(&c, .{ .camera = cameraAt10(), .vat_instances = &crowd, .crowd_blobs = .{} });
    try testing.expectEqual(@as(u32, 5), stats.blobs);
    // An own blob without a crowd default still draws, and a crowd without either draws none.
    const own_only = try sceneStats(&c, .{ .camera = cameraAt10(), .vat_instances = &crowd });
    try testing.expectEqual(@as(u32, 1), own_only.blobs);
}

test "the low preset puts a blob under every crowd unit of a game that asked for shadows, and the others keep their shadow maps" {
    const a = testing.allocator;
    var c = try Crowd.init(a);
    defer c.deinit(a);
    var crowd: [12]gpu.VatInstance3d = undefined;
    blobCrowd(&c, &crowd);
    const asked: gpu.Shadows3d = .{};
    for ([_]gpu.GraphicsLevel{ .low, .medium, .high }) |level| {
        const preset = gpu.GraphicsPreset.of(level);
        const sb = preset.shadowsAndBlobs(asked, null);
        const stats = try sceneStats(&c, .{
            .camera = cameraAt10(),
            .vat_instances = &crowd,
            .shadows = sb.shadows,
            .crowd_blobs = sb.crowd_blobs,
        });
        try testing.expectEqual(@as(u32, if (level == .low) 12 else 0), stats.blobs);
        try testing.expectEqual(@as(u32, if (level == .low) 1 else 0), stats.blob_draws);
    }
}

test "a warm frame with blob shadows is steady-state allocation free" {
    var counter = std.testing.FailingAllocator.init(testing.allocator, .{});
    const a = counter.allocator();
    var c = try Crowd.init(a);
    defer c.deinit(a);
    var crowd: [1200]gpu.VatInstance3d = undefined;
    blobCrowd(&c, &crowd);
    var list: [50]gpu.BlobShadow3d = undefined;
    for (&list, 0..) |*b, i| b.* = .{ .position = .{ @as(f32, @floatFromInt(i % 10)) - 5, 0, 0 } };
    const scene: gpu.Scene3d = .{ .camera = cameraAt10(), .vat_instances = &crowd, .blob_shadows = &list, .crowd_blobs = .{} };
    for (0..3) |_| _ = try c.prepare(scene);
    const allocations = counter.allocations;
    const resizes = counter.resize_index;
    for (0..20) |_| _ = try c.prepare(scene);
    try testing.expectEqual(allocations, counter.allocations);
    try testing.expectEqual(resizes, counter.resize_index);
}

// ---------------------------------------------------------------------------------------------------------------------
// Shadow casters per instance (GKIT-56): `Instance3d.cast` and `VatInstance3d.cast`.

const SceneState = @FieldType(gpu.Drawer, "scene");
fn ElemOf(comptime field: []const u8) type {
    return @typeInfo(@FieldType(@FieldType(SceneState, field), "items")).pointer.child;
}

/// The shadow output of one prepared frame, copied out of the drawer so a later frame can be compared with it.
const ShadowSnap = struct {
    cascade: [4]u32,
    lights: u32,
    masked: u32,
    draws: u32,
    views: []ElemOf("shadow_views"),
    shadow_draws: []ElemOf("shadow_draws"),
    indices: []u32,

    fn take(a: std.mem.Allocator, h: *const gpu.HeadlessDrawer) !ShadowSnap {
        const s = &h.inner.scene;
        const st = h.scene3dStats();
        return .{
            .cascade = st.shadow_casters_cascade,
            .lights = st.shadow_casters_lights,
            .masked = st.shadow_casters_masked,
            .draws = st.shadow_draws,
            .views = try a.dupe(ElemOf("shadow_views"), s.shadow_views.items),
            .shadow_draws = try a.dupe(ElemOf("shadow_draws"), s.shadow_draws.items),
            .indices = try a.dupe(u32, s.caster_indices.items),
        };
    }

    fn free(x: ShadowSnap, a: std.mem.Allocator) void {
        a.free(x.views);
        a.free(x.shadow_draws);
        a.free(x.indices);
    }

    fn expectSame(want: ShadowSnap, got: ShadowSnap) !void {
        try testing.expectEqual(want.cascade, got.cascade);
        try testing.expectEqual(want.lights, got.lights);
        try testing.expectEqual(want.draws, got.draws);
        try testing.expectEqual(want.masked, got.masked);
        try testing.expectEqualDeep(want.views, got.views);
        try testing.expectEqualDeep(want.shadow_draws, got.shadow_draws);
        try testing.expectEqualSlices(u32, want.indices, got.indices);
    }
};

/// Two sun cascades and a shadowed point light over static strips and a VAT crowd, the casters spread over both cascades
/// and the light's reach.
fn castScene(statics: []gpu.Instance3d, crowd: []const gpu.VatInstance3d) gpu.Scene3d {
    const lights = struct {
        const list = [_]gpu.Light3d{.{ .kind = .point, .position = .{ 0, 1, -3 }, .range = 6, .shadow = true }};
    };
    var cam = g3.Camera.perspective(1.0, 1.0, 0.1, 100, .metal);
    cam.lookAt(Vec3.init(0, 4, 10), Vec3.init(0, 0, -6), Vec3.unit_y);
    return .{
        .camera = cam,
        .instances = statics,
        .vat_instances = crowd,
        .lights = &lights.list,
        .shadows = .{ .cascades = 2, .points = 1, .sun_resolution = 256, .light_resolution = 64 },
    };
}

fn fillCast(c: *const Crowd, statics: []gpu.Instance3d, crowd: []gpu.VatInstance3d, s_cast: gpu.CastMask3d, v_cast: gpu.CastMask3d) void {
    for (statics, 0..) |*inst, i| {
        const f: f32 = @floatFromInt(i);
        inst.* = .{ .mesh = c.strip, .world = Rig.at(@mod(f, 6) * 2 - 6, 0, -@mod(f * 3, 25)), .cast = s_cast };
    }
    for (crowd, 0..) |*u, i| {
        const f: f32 = @floatFromInt(i);
        u.* = .{ .vat = c.vat, .world = Rig.at(@mod(f, 20) * 0.6 - 6, 0, -@mod(f * 7, 31)), .clip = @intCast(i % 2), .time = f * 0.02, .cast = v_cast };
    }
}

test "cast masks leave instances out of the shadow maps they exclude, and a flip between frames takes effect at once" {
    const a = testing.allocator;
    var c = try Crowd.init(a);
    defer c.deinit(a);
    var statics: [30]gpu.Instance3d = undefined;
    var crowd: [400]gpu.VatInstance3d = undefined;
    const all = gpu.CastMask3d.all;

    // Everything casts (the default): both cascades and the light take casters of both kinds.
    fillCast(&c, &statics, &crowd, all, all);
    _ = try c.prepare(castScene(&statics, &crowd));
    const full = try ShadowSnap.take(a, &c.h);
    defer full.free(a);
    try testing.expect(full.cascade[0] > 0 and full.cascade[1] > 0 and full.lights > 0);
    try testing.expectEqual(@as(u32, 0), full.masked);

    // The statics alone and the crowd alone: what each map takes of either.
    _ = try c.prepare(castScene(&statics, &.{}));
    const only_statics = try ShadowSnap.take(a, &c.h);
    defer only_statics.free(a);
    fillCast(&c, &statics, &crowd, .none, all);
    _ = try c.prepare(castScene(&statics, &crowd));
    const only_crowd = try ShadowSnap.take(a, &c.h);
    defer only_crowd.free(a);
    // The crowd is in every map, so the masks below have something to remove.
    try testing.expect(only_crowd.cascade[0] > 0 and only_crowd.cascade[1] > 0 and only_crowd.lights > 0);
    try testing.expectEqual(full.cascade[0], only_statics.cascade[0] + only_crowd.cascade[0]);

    // The crowd casts into the near cascade only: the far cascade and the light keep the statics' casters alone.
    fillCast(&c, &statics, &crowd, all, .near_only);
    _ = try c.prepare(castScene(&statics, &crowd));
    const near = try ShadowSnap.take(a, &c.h);
    defer near.free(a);
    try testing.expectEqual(full.cascade[0], near.cascade[0]);
    try testing.expectEqual(only_statics.cascade[1], near.cascade[1]);
    try testing.expectEqual(only_statics.lights, near.lights);
    // Each crowd member is counted once in the far cascade and once for the light.
    try testing.expectEqual(@as(u32, 2 * crowd.len), near.masked);
    try testing.expect(near.draws < full.draws or near.indices.len < full.indices.len);

    // Back to the default: the very same views, draws and caster indices as the first frame (nothing kept the masked set).
    fillCast(&c, &statics, &crowd, all, all);
    _ = try c.prepare(castScene(&statics, &crowd));
    const again = try ShadowSnap.take(a, &c.h);
    defer again.free(a);
    try ShadowSnap.expectSame(full, again);

    // No caster anywhere: no shadow draw, every map still rendered (empty).
    fillCast(&c, &statics, &crowd, .none, .none);
    _ = try c.prepare(castScene(&statics, &crowd));
    const st = c.h.scene3dStats();
    try testing.expectEqual([4]u32{ 0, 0, 0, 0 }, st.shadow_casters_cascade);
    try testing.expectEqual(@as(u32, 0), st.shadow_casters_lights);
    try testing.expectEqual(@as(u32, 0), st.shadow_draws);
    try testing.expectEqual(@as(u32, 2 + 6), st.shadow_views);
    // The colour pass is untouched by the masks.
    try testing.expectEqual(c.h.scene3dCounts().draws, blk: {
        fillCast(&c, &statics, &crowd, all, all);
        _ = try c.prepare(castScene(&statics, &crowd));
        break :blk c.h.scene3dCounts().draws;
    });
}

test "a local light's cast mask gives the same casters with and without the light reach filter" {
    const a = testing.allocator;
    var on = try Crowd.init(a);
    defer on.deinit(a);
    var off = try Crowd.init(a);
    defer off.deinit(a);
    off.h.inner.scene.reach_filter = false;
    var statics: [30]gpu.Instance3d = undefined;
    var crowd: [400]gpu.VatInstance3d = undefined;
    // A mix: every third static and every other unit leaves out the light, some units cast nowhere.
    fillCast(&on, &statics, &crowd, .all, .all);
    for (&statics, 0..) |*inst, i| if (i % 3 == 0) {
        inst.cast = .sun_only;
    };
    for (&crowd, 0..) |*u, i| u.cast = if (i % 2 == 0) .near_only else if (i % 5 == 0) .none else .all;
    _ = try on.prepare(castScene(&statics, &crowd));
    _ = try off.prepare(castScene(&statics, &crowd));
    const x = try ShadowSnap.take(a, &on.h);
    defer x.free(a);
    const y = try ShadowSnap.take(a, &off.h);
    defer y.free(a);
    try testing.expect(x.lights > 0);
    try ShadowSnap.expectSame(x, y);
    try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(on.h.inner.scene.records.items), std.mem.sliceAsBytes(off.h.inner.scene.records.items));
}

test "the sun light space prefilter keeps every cascade's casters, draws and records, masks and wading included (GKIT-56)" {
    const a = testing.allocator;
    var on = try Crowd.initWith(a, .{ .wading_clip = true });
    defer on.deinit(a);
    var off = try Crowd.initWith(a, .{ .wading_clip = true });
    defer off.deinit(a);
    off.h.inner.scene.cascade_prefilter = false;
    var statics: [60]gpu.Instance3d = undefined;
    var crowd: [2003]gpu.VatInstance3d = undefined;
    fillCast(&on, &statics, &crowd, .all, .all);
    // Spread the casters over the cascades' sides and splits, with every kind of mask, waders under and over the level,
    // and bounds that are not usable (an unknown clip) or not finite.
    for (&crowd, 0..) |*u, i| {
        const f: f32 = @floatFromInt(i);
        u.world = Rig.at(@sin(f * 12.9898) * 30, @sin(f * 3.7) * 0.6, @sin(f * 78.233) * 40 - 15);
        u.cast = switch (i % 7) {
            0 => .near_only,
            1 => .none,
            2 => .{ .cascade0 = false },
            3 => .{ .cascade2 = false, .local = false },
            else => .all,
        };
        u.wade = i % 3 == 0;
    }
    crowd[2000].clip = 9;
    crowd[2001].world = Rig.at(std.math.nan(f32), 0, 0);
    crowd[2002].world = Rig.at(std.math.inf(f32), 0, 0);
    for (&statics, 0..) |*inst, i| {
        const f: f32 = @floatFromInt(i);
        inst.world = Rig.at(@sin(f * 4.1) * 25, 0, @sin(f * 9.3) * 30 - 10);
        inst.cast = if (i % 4 == 0) .near_only else .all;
        inst.wade = i % 5 == 0;
    }
    for ([_]u8{ 1, 2, 3, 4 }) |cascades| {
        var scene = castScene(&statics, &crowd);
        scene.shadows.?.cascades = cascades;
        scene.clip_height = 0.3;
        _ = try on.prepare(scene);
        _ = try off.prepare(scene);
        const x = try ShadowSnap.take(a, &on.h);
        defer x.free(a);
        const y = try ShadowSnap.take(a, &off.h);
        defer y.free(a);
        for (0..cascades) |k| try testing.expect(x.cascade[k] > 0);
        try testing.expect(x.masked > 0);
        try testing.expectEqual(y.masked, x.masked);
        try ShadowSnap.expectSame(y, x);
        try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(off.h.inner.scene.records.items), std.mem.sliceAsBytes(on.h.inner.scene.records.items));
    }
}

test "a post bracket drops the empty world pass that resumes after a scene, and keeps it when a world draw follows (GKIT-88)" {
    var rig = try Rig.init(testing.allocator);
    defer rig.deinit();
    try rig.h.enablePost(.{ .quality = .medium });
    const list = [_]gpu.Instance3d{.{ .mesh = rig.cube, .world = Rig.at(0, 0, 0) }};
    const scene: gpu.Scene3d = .{ .camera = Rig.camera(), .instances = &list };
    const block = [_]gpu.World{.{ .solid = .{ .dst = .{ .x = 0, .y = 0, .w = 16, .h = 16 }, .tint = .{ .r = 200, .g = 90, .b = 40, .a = 255 } } }};
    const clear: ui.draw.Color = .{ .r = 0, .g = 0, .b = 0, .a = 255 };

    const only_scene = [_]gpu.Layer{ .post_world, .{ .scene3d = scene }, .{ .post = .{} } };
    const scene_then_world = [_]gpu.Layer{ .post_world, .{ .scene3d = scene }, .{ .world = &block }, .{ .post = .{} } };
    const world_then_scene = [_]gpu.Layer{ .post_world, .{ .world = &block }, .{ .scene3d = scene }, .{ .post = .{} } };
    const world_only = [_]gpu.Layer{ .post_world, .{ .world = &block }, .{ .post = .{} } };

    // The scene takes the world pass (with its clear); nothing resumes after it, so the pass list is the scene pass and the composite.
    const dropped = try rig.h.prepare(64, 64, .{ .clear = clear, .layers = &only_scene });
    // A world draw after the scene keeps the resumed pass: the scene pass, the world pass, the composite.
    const kept = try rig.h.prepare(64, 64, .{ .clear = clear, .layers = &scene_then_world });
    try testing.expectEqual(dropped.passes + 1, kept.passes);
    try testing.expect(kept.draws > dropped.draws);
    // A world draw before the scene is the scene pass's own flushed predecessor; the resumed pass after the scene is dropped.
    const before = try rig.h.prepare(64, 64, .{ .clear = clear, .layers = &world_then_scene });
    const plain = try rig.h.prepare(64, 64, .{ .clear = clear, .layers = &world_only });
    try testing.expectEqual(plain.passes + 1, before.passes);
    try testing.expectEqual(dropped.passes, plain.passes);
}
