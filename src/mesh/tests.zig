const std = @import("std");
const mesh = @import("root.zig");
const f = mesh.format;
const w = mesh.write;
const Mesh = mesh.Mesh;

fn putVertex(buf: []u8, i: usize, p: [3]f32, uv: [2]f32) void {
    const v = buf[i * f.vertex_stride ..][0..f.vertex_stride];
    for (p, 0..) |x, k| std.mem.writeInt(u32, v[k * 4 ..][0..4], @bitCast(x), .little);
    std.mem.writeInt(i16, v[12..14], 0, .little);
    std.mem.writeInt(i16, v[14..16], 0, .little);
    std.mem.writeInt(i16, v[16..18], 32767, .little); // normal +z
    std.mem.writeInt(i16, v[20..22], 32767, .little); // tangent +x
    std.mem.writeInt(i16, v[26..28], 32767, .little); // sign +1
    for (uv, 0..) |x, k| std.mem.writeInt(u32, v[28 + k * 4 ..][0..4], @bitCast(x), .little);
    @memset(v[36..40], 255);
}

/// Two nodes (child below parent), one mesh of two primitives, one material with two textured slots.
fn sample(a: std.mem.Allocator) ![]u8 {
    var quad: [4 * f.vertex_stride]u8 = @splat(0);
    putVertex(&quad, 0, .{ -1, -2, 0 }, .{ 0, 0 });
    putVertex(&quad, 1, .{ 1, -2, 0 }, .{ 1, 0 });
    putVertex(&quad, 2, .{ 1, 2, 3 }, .{ 1, 1 });
    putVertex(&quad, 3, .{ -1, 2, 3 }, .{ 0, 1 });
    var tri: [3 * f.vertex_stride]u8 = @splat(0);
    putVertex(&tri, 0, .{ 0, 0, 0 }, .{ 0, 0 });
    putVertex(&tri, 1, .{ 0, 1, 0 }, .{ 0, 1 });
    putVertex(&tri, 2, .{ 5, 0, 0 }, .{ 1, 0 });
    var mat: w.MaterialIn = .{ .name = "paint", .metallic = 0, .roughness = 0.5, .double_sided = true, .alpha_mode = .mask };
    mat.textures[@intFromEnum(f.Slot.base_color)] = .{ .image = 0, .wrap_s = .clamp, .filter = .nearest, .srgb = true };
    mat.textures[@intFromEnum(f.Slot.normal)] = .{ .image = 1 };
    return w.build(a, .{
        .nodes = &.{
            .{ .name = "root", .translation = .{ 1, 2, 3 } },
            .{ .name = "child", .parent = 0, .mesh = 0, .scale = .{ 2, 2, 2 } },
        },
        .meshes = &.{.{ .name = "thing", .first_primitive = 0, .primitive_count = 2 }},
        .primitives = &.{
            .{ .material = 0, .flags = f.prim_has_uv, .vertices = &quad, .indices = .{ .u16 = &.{ 0, 1, 2, 0, 2, 3 } } },
            .{ .flags = f.prim_generated_normals, .vertices = &tri, .indices = .{ .u32 = &.{ 0, 1, 2 } } },
        },
        .materials = &.{mat},
        .images = &.{ .{ .uri = "tex/paint.png" }, .{ .uri = "tex/paint_n.png" } },
    });
}

test "round trip" {
    const a = std.testing.allocator;
    const blob = try sample(a);
    defer a.free(blob);
    try std.testing.expectEqual(@as(usize, 0), blob.len % f.alignment);
    const m = try Mesh.parse(blob);

    try std.testing.expectEqual(@as(u32, 2), m.node_count);
    const root = m.node(0);
    try std.testing.expectEqualStrings("root", root.name);
    try std.testing.expect(root.parent == null and root.mesh == null);
    try std.testing.expectEqual([3]f32{ 1, 2, 3 }, root.translation);
    const child = m.node(1);
    try std.testing.expectEqual(@as(?u32, 0), child.parent);
    try std.testing.expectEqual(@as(?u32, 0), child.mesh);
    try std.testing.expectEqual([4]f32{ 0, 0, 0, 1 }, child.rotation);
    try std.testing.expectEqual([3]f32{ 2, 2, 2 }, child.scale);

    const info = m.mesh(0);
    try std.testing.expectEqualStrings("thing", info.name);
    try std.testing.expectEqual(@as(u32, 2), info.primitive_count);
    try std.testing.expectEqual([3]f32{ -1, -2, 0 }, info.aabb_min);
    try std.testing.expectEqual([3]f32{ 5, 2, 3 }, info.aabb_max);
    // centre (2, 0, 1.5); farthest vertex (-1,2,3) or (5,...) from it
    try std.testing.expectEqual([3]f32{ 2, 0, 1.5 }, [3]f32{ info.sphere[0], info.sphere[1], info.sphere[2] });
    try std.testing.expect(info.sphere[3] >= @sqrt(@as(f32, 9 + 4 + 2.25)) - 1e-5);

    const p0 = m.primitive(0);
    try std.testing.expectEqual(@as(u32, 4), p0.vertex_count);
    try std.testing.expectEqual(@as(u32, 6), p0.index_count);
    try std.testing.expect(!p0.index32());
    try std.testing.expectEqual(@as(?u32, 0), p0.material);
    try std.testing.expectEqual([3]f32{ 1, 2, 3 }, p0.aabb_max);
    try std.testing.expectEqual(@as(usize, 4 * f.vertex_stride), m.vertexBytes(0).len);
    try std.testing.expectEqual(@as(usize, 12), m.indexBytes(0).len);
    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(m.vertexBytes(0).ptr) % 1);
    const p1 = m.primitive(1);
    try std.testing.expect(p1.index32() and p1.material == null);
    try std.testing.expectEqual(@as(usize, 12), m.indexBytes(1).len);

    const mat = m.material(0);
    try std.testing.expectEqualStrings("paint", mat.name);
    try std.testing.expectEqual(f.AlphaMode.mask, mat.alpha_mode);
    try std.testing.expect(mat.double_sided);
    try std.testing.expectEqual(@as(f32, 0.5), mat.roughness);
    const base = mat.texture(.base_color);
    try std.testing.expectEqual(@as(?u32, 0), base.image);
    try std.testing.expectEqual(f.Wrap.clamp, base.wrap_s);
    try std.testing.expectEqual(f.Filter.nearest, base.filter);
    try std.testing.expect(mat.texture(.emissive).image == null);
    try std.testing.expectEqualStrings("tex/paint.png", m.image(0).uri);
    try std.testing.expect(base.srgb and !mat.texture(.normal).srgb);
}

test "same description gives the same bytes" {
    const a = std.testing.allocator;
    const x = try sample(a);
    defer a.free(x);
    const y = try sample(a);
    defer a.free(y);
    try std.testing.expectEqualSlices(u8, x, y);
}

test "an empty mesh file parses" {
    const blob = try w.build(std.testing.allocator, .{});
    defer std.testing.allocator.free(blob);
    const m = try Mesh.parse(blob);
    try std.testing.expectEqual(@as(u32, 0), m.node_count);
}

test "every truncation is rejected" {
    const a = std.testing.allocator;
    const blob = try sample(a);
    defer a.free(blob);
    var n: usize = 0;
    while (n < blob.len) : (n += 1) {
        if (Mesh.parse(blob[0..n])) |_| return error.TestExpectedError else |_| {}
    }
}

fn mutated(a: std.mem.Allocator, blob: []const u8, off: usize, comptime T: type, v: T) ![]u8 {
    const copy = try a.dupe(u8, blob);
    std.mem.writeInt(T, copy[off..][0..@sizeOf(T)], v, .little);
    return copy;
}

fn expectParseError(blob: []const u8, off: usize, comptime T: type, v: T, want: anyerror) !void {
    const copy = try mutated(std.testing.allocator, blob, off, T, v);
    defer std.testing.allocator.free(copy);
    try std.testing.expectError(want, Mesh.parse(copy));
}

test "bad headers and entries name their error" {
    const a = std.testing.allocator;
    const blob = try sample(a);
    defer a.free(blob);
    const m = try Mesh.parse(blob);
    try expectParseError(blob, 0, u32, 0, error.BadMagic);
    try expectParseError(blob, 4, u16, 2, error.UnsupportedVersion);
    try expectParseError(blob, 6, u16, 1, error.BadFlags);
    try expectParseError(blob, 8, u32, @intCast(blob.len + 16), error.BadSize);
    try expectParseError(blob, 12, u32, 3, error.BadOffset); // node count no longer fits the section table
    try expectParseError(blob, 32, u32, 80, error.BadOffset);
    try expectParseError(blob, 60, u32, m.data_off + 16, error.BadOffset);
    // node 1: parent not before it, mesh out of range, string out of range, reserved, NaN
    const n1 = m.nodes_off + f.node_size;
    try expectParseError(blob, n1, u32, 1, error.BadNode);
    try expectParseError(blob, n1 + 4, u32, 5, error.BadNode);
    try expectParseError(blob, n1 + 8, u32, 1000, error.BadRange);
    try expectParseError(blob, n1 + 56, u32, 1, error.BadReserved);
    try expectParseError(blob, n1 + 16, u32, 0x7fc00000, error.BadValue);
    try expectParseError(blob, n1 + 28, u32, 0x3f800000, error.BadValue); // rotation (1,0,0,1) is not a unit quaternion
    // mesh: primitive range
    try expectParseError(blob, m.meshes_off + 4, u32, 3, error.BadMesh);
    try expectParseError(blob, m.meshes_off, u32, 1, error.BadMesh);
    try expectParseError(blob, m.meshes_off + 52, u32, @bitCast(@as(f32, -1)), error.BadValue);
    // primitive 0
    const p0 = m.primitives_off;
    try expectParseError(blob, p0, u32, 0, error.BadPrimitive);
    try expectParseError(blob, p0 + 4, u32, 4, error.BadPrimitive);
    try expectParseError(blob, p0 + 8, u32, m.data_off + 4, error.BadOffset);
    try expectParseError(blob, p0 + 8, u32, 16, error.BadOffset);
    try expectParseError(blob, p0 + 12, u32, @intCast(blob.len), error.BadRange);
    try expectParseError(blob, p0 + 16, u32, 9, error.BadMaterial);
    try expectParseError(blob, p0 + 20, u32, 1 << 20, error.BadFlags);
    try expectParseError(blob, p0 + 48, u32, 1, error.BadReserved);
    // an index past the last vertex
    const ix = std.mem.readInt(u32, blob[p0 + 12 ..][0..4], .little);
    try expectParseError(blob, ix, u16, 4, error.BadIndex);
    // material
    const m0 = m.materials_off;
    try expectParseError(blob, m0 + 48, u32, 3, error.BadFlags);
    try expectParseError(blob, m0 + 48, u32, 1 << 9, error.BadFlags);
    try expectParseError(blob, m0 + 32, u32, 0x7f800000, error.BadValue);
    try expectParseError(blob, m0 + 64, u32, 7, error.BadMaterial);
    try expectParseError(blob, m0 + 64 + 4, u8, 9, error.BadValue);
    try expectParseError(blob, m0 + 64 + 7, u8, 2, error.BadFlags);
    try expectParseError(blob, m0 + 60, u32, 1, error.BadReserved);
    // image
    try expectParseError(blob, m.images_off, u32, 4000, error.BadRange);
    try expectParseError(blob, m.images_off + 8, u32, 1, error.BadReserved);
    try expectParseError(blob, m.images_off + 12, u32, 1, error.BadReserved);
}

test "no byte flip can crash the parser or an accessor" {
    const a = std.testing.allocator;
    const blob = try sample(a);
    defer a.free(blob);
    const copy = try a.dupe(u8, blob);
    defer a.free(copy);
    var i: usize = 0;
    while (i < blob.len) : (i += 1) {
        for ([_]u8{ 0x00, 0xff, 0x80, 0x01 }) |x| {
            copy[i] = x;
            if (Mesh.parse(copy)) |m| {
                // A blob that still parses must be fully readable.
                var k: u32 = 0;
                while (k < m.node_count) : (k += 1) _ = m.node(k);
                k = 0;
                while (k < m.mesh_count) : (k += 1) _ = m.mesh(k);
                k = 0;
                while (k < m.primitive_count) : (k += 1) {
                    _ = m.primitive(k);
                    _ = m.vertexBytes(k);
                    _ = m.indexBytes(k);
                }
                k = 0;
                while (k < m.material_count) : (k += 1) _ = m.material(k);
                k = 0;
                while (k < m.image_count) : (k += 1) _ = m.image(k);
            } else |_| {}
            copy[i] = blob[i];
        }
    }
}

test "the writer rejects an invalid description" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.InvalidDescription, w.build(a, .{ .primitives = &.{.{ .vertices = "abc", .indices = .{ .u16 = &.{} } }} }));
    try std.testing.expectError(error.InvalidDescription, w.build(a, .{ .meshes = &.{.{ .first_primitive = 0, .primitive_count = 1 }} }));
}

test "format v1 layout is pinned" {
    // Changing any of this is a format version bump (docs/formats/mesh.md).
    try std.testing.expectEqual(@as(usize, 64), f.header_size);
    try std.testing.expectEqual(@as(usize, 112), f.material_size);
    try std.testing.expectEqual(@as(usize, 40), f.vertex_stride);
    const blob = try sample(std.testing.allocator);
    defer std.testing.allocator.free(blob);
    try std.testing.expectEqual(@as(u64, 16805373291337581230), std.hash.XxHash3.hash(0, blob));
}
