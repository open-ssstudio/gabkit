//! CPU mesh queries in the same model space as the drawer.
const std = @import("std");
const g3 = @import("gk_scene3d");
const mesh = @import("gk_mesh");
const V = g3.Vec3;

pub const Palette = struct { skin: u32, matrices: []const [16]f32 };
pub const Part = struct { primitive: u32, local: g3.Mat4, bounds: g3.Aabb };

pub fn vec(a: [3]f32) V {
    return V.init(a[0], a[1], a[2]);
}

pub fn quat(a: [4]f32) g3.Quat {
    return g3.Quat.init(a[0], a[1], a[2], a[3]);
}

pub fn unionBounds(a: g3.Aabb, b: g3.Aabb) g3.Aabb {
    return .{ .min = a.min.min(b.min), .max = a.max.max(b.max) };
}

pub fn parts(a: std.mem.Allocator, m: mesh.Mesh) ![]Part {
    const worlds = try a.alloc(g3.Mat4, m.node_count);
    defer a.free(worlds);
    var list: std.ArrayList(Part) = .empty;
    errdefer list.deinit(a);
    for (worlds, 0..) |*world, i| {
        const n = m.node(@intCast(i));
        const local: g3.Trs = .{ .translation = vec(n.translation), .rotation = quat(n.rotation), .scale = vec(n.scale) };
        world.* = if (n.parent) |p| worlds[p].mul(local.toMat4()) else local.toMat4();
    }
    for (worlds, 0..) |world, i| {
        const mi = m.node(@intCast(i)).mesh orelse continue;
        try addParts(a, m, &list, mi, world, worlds);
    }
    if (list.items.len == 0) for (0..m.mesh_count) |i| {
        try addParts(a, m, &list, @intCast(i), .identity, worlds);
    };
    return list.toOwnedSlice(a);
}

fn addParts(a: std.mem.Allocator, m: mesh.Mesh, list: *std.ArrayList(Part), mi: u32, world: g3.Mat4, worlds: []const g3.Mat4) !void {
    const info = m.mesh(mi);
    for (info.first_primitive..info.first_primitive + info.primitive_count) |index| {
        const p = m.primitive(@intCast(index));
        var local = world;
        if (p.skin) |skin| {
            // Match the drawer's static fallback when the joint rest transforms agree.
            const first = m.skinJoint(skin, 0);
            const rest = worlds[first.node].mul(.{ .m = first.ibm });
            for (1..m.skin(skin).joint_count) |j| {
                const joint = m.skinJoint(skin, @intCast(j));
                const other = worlds[joint.node].mul(.{ .m = joint.ibm });
                for (rest.m, other.m) |x, y| {
                    if (@abs(x - y) > 1e-4) break;
                } else continue;
                break;
            } else local = rest;
        }
        try list.append(a, .{ .primitive = @intCast(index), .local = local, .bounds = .{ .min = vec(p.aabb_min), .max = vec(p.aabb_max) } });
    }
}

fn matricesFor(palettes: []const Palette, skin: ?u32) ?[]const [16]f32 {
    for (palettes) |p| if (p.skin == skin) return p.matrices;
    return null;
}

pub fn partBounds(p: Part, m: mesh.Mesh, world: g3.Mat4, palettes: []const Palette) g3.Aabb {
    const palette = matricesFor(palettes, m.primitive(p.primitive).skin) orelse return p.bounds.transform(world.mul(p.local));
    // Every weighted skinned vertex is inside the union of the joint-transformed boxes.
    var box = p.bounds.transform(world.mul(.{ .m = palette[0] }));
    for (palette[1..]) |matrix| box = unionBounds(box, p.bounds.transform(world.mul(.{ .m = matrix })));
    return box;
}

pub fn bounds(part_list: []const Part, m: mesh.Mesh, world: g3.Mat4, palettes: []const Palette) ?g3.Aabb {
    if (part_list.len == 0) return null;
    var box = partBounds(part_list[0], m, world, palettes);
    for (part_list[1..]) |p| box = unionBounds(box, partBounds(p, m, world, palettes));
    return box;
}

fn read(comptime T: type, bytes: []const u8, offset: usize) T {
    const Int = @Int(.unsigned, @bitSizeOf(T));
    return @bitCast(std.mem.readInt(Int, bytes[offset..][0..@sizeOf(T)], .little));
}

fn vertex(vertices: []const u8, index: usize, skin_bytes: []const u8, wide: bool, palette: ?[]const [16]f32) V {
    const offset = index * mesh.format.vertex_stride;
    const p = V.init(read(f32, vertices, offset), read(f32, vertices, offset + 4), read(f32, vertices, offset + 8));
    const matrices = palette orelse return p;
    const stride = mesh.format.skinVertexStride(wide);
    const data = skin_bytes[index * stride ..][0..stride];
    var result: V = .zero;
    for (0..4) |i| {
        const j: usize = if (wide) read(u16, data, i * 2) else data[i];
        const weight = if (wide) @as(f32, @floatFromInt(read(u16, data, (i + 4) * 2))) / 65535.0 else @as(f32, @floatFromInt(data[i + 4])) / 255.0;
        if (weight > 0) result = result.add((g3.Mat4{ .m = matrices[j] }).transformPoint(p).scale(weight));
    }
    return result;
}

pub fn intersect(ray: g3.Ray, m: mesh.Mesh, part_list: []const Part, world: g3.Mat4, palettes: []const Palette, max_t: f32) ?f32 {
    var nearest = max_t;
    for (part_list) |p| {
        const broad = ray.intersectAabb(partBounds(p, m, world, palettes)) orelse continue;
        if (broad >= nearest) continue;
        const prim = m.primitive(p.primitive);
        const palette = matricesFor(palettes, prim.skin);
        const matrix = if (palette == null) world.mul(p.local) else world;
        const verts = m.vertexBytes(p.primitive);
        const indices = m.indexBytes(p.primitive);
        const skin_bytes = m.skinVertexBytes(p.primitive);
        const wide = if (prim.skin) |s| m.skin(s).wide else false;
        var i: usize = 0;
        while (i < prim.index_count) : (i += 3) {
            var tri: [3]V = undefined;
            for (&tri, i..i + 3) |*corner, j| {
                const vi: usize = if (prim.index32()) read(u32, indices, j * 4) else read(u16, indices, j * 2);
                corner.* = matrix.transformPoint(vertex(verts, vi, skin_bytes, wide, palette));
            }
            if (ray.intersectTriangle(tri[0], tri[1], tri[2])) |t| nearest = @min(nearest, t);
        }
    }
    return if (nearest < max_t) nearest else null;
}

test "picking rejects a bounding-box-only hit and finds a transformed triangle" {
    const a = std.testing.allocator;
    var vertices: [3 * mesh.format.vertex_stride]u8 = @splat(0);
    std.mem.writeInt(u32, vertices[mesh.format.vertex_stride..][0..4], @bitCast(@as(f32, 1)), .little);
    std.mem.writeInt(u32, vertices[2 * mesh.format.vertex_stride + 4 ..][0..4], @bitCast(@as(f32, 1)), .little);
    const bytes = try mesh.write.build(a, .{
        .nodes = &.{.{ .mesh = 0, .translation = .{ 0, 0, -1 } }},
        .meshes = &.{.{ .first_primitive = 0, .primitive_count = 1 }},
        .primitives = &.{.{ .vertices = &vertices, .indices = .{ .u16 = &.{ 0, 1, 2 } } }},
    });
    defer a.free(bytes);
    const m = try mesh.Mesh.parse(bytes);
    const list = try parts(a, m);
    defer a.free(list);
    const world = g3.Mat4.translation(V.init(0, 0, -2));
    const inside: g3.Ray = .{ .origin = V.init(0.2, 0.2, 1), .dir = V.unit_z.neg() };
    const outside: g3.Ray = .{ .origin = V.init(0.8, 0.8, 1), .dir = V.unit_z.neg() };
    try std.testing.expect(outside.intersectAabb(partBounds(list[0], m, world, &.{})) != null);
    try std.testing.expect(intersect(outside, m, list, world, &.{}, 10) == null);
    try std.testing.expectEqual(@as(?f32, 4), intersect(inside, m, list, world, &.{}, 10));
    try std.testing.expect(intersect(inside, m, list, world, &.{}, 2) == null);
}
