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
    try expectParseError(blob, 0, u32, 0, error.CorruptData);
    try expectParseError(blob, 4, u16, 5, error.VersionMismatch);
    try expectParseError(blob, 4, u16, 0, error.VersionMismatch);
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
    const plain = try sample(a);
    defer a.free(plain);
    try flipEverything(a, plain);
    const skinned = try skinnedSample(a, 3);
    defer a.free(skinned);
    try flipEverything(a, skinned);
    const caster = try casterSample(a, false, true);
    defer a.free(caster);
    try flipEverything(a, caster);
}

fn flipEverything(a: std.mem.Allocator, blob: []const u8) !void {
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
                    _ = m.skinVertexBytes(k);
                    _ = m.casterIndexBytes(k);
                }
                k = 0;
                while (k < m.skin_count) : (k += 1) {
                    const sk = m.skin(k);
                    var q: u32 = 0;
                    while (q < sk.joint_count) : (q += 1) _ = m.skinJoint(k, q);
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

/// A quad skinned by `joint_count` joints: a root, then a chain below it; vertex 0 is rigid to joint 0, vertex 1 is shared
/// by joints 0 and 1 (75/25), vertex 2 has three influences and vertex 3 four.
fn skinnedSample(a: std.mem.Allocator, joint_count: u32) ![]u8 {
    std.debug.assert(joint_count >= 2);
    const wide = f.skinIsWide(joint_count);
    const stride = f.skinVertexStride(wide);
    var quad: [4 * f.vertex_stride]u8 = @splat(0);
    putVertex(&quad, 0, .{ -1, 0, 0 }, .{ 0, 0 });
    putVertex(&quad, 1, .{ 1, 0, 0 }, .{ 1, 0 });
    putVertex(&quad, 2, .{ 1, 1, 0 }, .{ 1, 1 });
    putVertex(&quad, 3, .{ -1, 1, 0 }, .{ 0, 1 });
    const sums: [2]u32 = .{ f.skin_weight_sum_narrow, f.skin_weight_sum_wide };
    const total = sums[@intFromBool(wide)];
    const cases = [4][4]u32{ .{ 0, 0, 0, 0 }, .{ 0, 1, 0, 0 }, .{ 0, 1, 1, 0 }, .{ 0, 1, 1, 0 } };
    const weights = [4][4]u32{
        .{ total, 0, 0, 0 },
        .{ total * 3 / 4, total - total * 3 / 4, 0, 0 },
        .{ total / 2, total / 4, total - total / 2 - total / 4, 0 },
        .{ total / 4, total / 4, total / 4, total - 3 * (total / 4) },
    };
    const sv = try a.alloc(u8, 4 * stride);
    defer a.free(sv);
    for (0..4) |v| {
        for (0..4) |q| {
            const e = sv[v * stride ..][0..stride];
            if (wide) {
                std.mem.writeInt(u16, e[q * 2 ..][0..2], @intCast(cases[v][q]), .little);
                std.mem.writeInt(u16, e[8 + q * 2 ..][0..2], @intCast(weights[v][q]), .little);
            } else {
                e[q] = @intCast(cases[v][q]);
                e[4 + q] = @intCast(weights[v][q]);
            }
        }
    }
    const nodes = try a.alloc(w.NodeIn, joint_count + 1);
    defer a.free(nodes);
    const joints = try a.alloc(w.SkinJointIn, joint_count);
    defer a.free(joints);
    nodes[0] = .{ .name = "skinned", .mesh = 0, .skin = 0 };
    for (0..joint_count) |j| {
        nodes[1 + j] = .{ .name = "bone", .parent = if (j == 0) null else @intCast(j), .translation = .{ 0, @floatFromInt(j), 0 } };
        var ibm: [16]f32 = .{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, -@as(f32, @floatFromInt(j)), 0, 1 };
        ibm[12] = 0.5 * @as(f32, @floatFromInt(j));
        joints[j] = .{ .node = @intCast(1 + j), .name = "bone", .ibm = ibm };
    }
    return w.build(a, .{
        .nodes = nodes,
        .meshes = &.{.{ .name = "skin mesh", .first_primitive = 0, .primitive_count = 1 }},
        .primitives = &.{.{ .vertices = &quad, .indices = .{ .u16 = &.{ 0, 1, 2, 0, 2, 3 } }, .skin = 0, .skin_vertices = sv }},
        .skins = &.{.{ .name = "rig", .joints = joints }},
    });
}

test "a skinned mesh is version 2 and round trips" {
    const a = std.testing.allocator;
    const blob = try skinnedSample(a, 3);
    defer a.free(blob);
    const m = try Mesh.parse(blob);
    try std.testing.expectEqual(@as(u16, 2), m.version);
    try std.testing.expectEqual(@as(u32, 1), m.skin_count);
    const sk = m.skin(0);
    try std.testing.expectEqualStrings("rig", sk.name);
    try std.testing.expectEqual(@as(u32, 3), sk.joint_count);
    try std.testing.expect(!sk.wide);
    try std.testing.expectEqual(@as(?u32, 0), m.node(0).skin);
    try std.testing.expectEqual(@as(?u32, null), m.node(1).skin);
    const j2 = m.skinJoint(0, 2);
    try std.testing.expectEqual(@as(u32, 3), j2.node);
    try std.testing.expectEqual(@as(f32, 1.0), j2.ibm[12]);
    try std.testing.expectEqual(@as(f32, -2.0), j2.ibm[13]);
    const p = m.primitive(0);
    try std.testing.expectEqual(@as(?u32, 0), p.skin);
    try std.testing.expect(p.flags & f.prim_skinned != 0);
    const sv = m.skinVertexBytes(0);
    try std.testing.expectEqual(@as(usize, 4 * 8), sv.len);
    try std.testing.expectEqual(@as(u8, 255), sv[4]);
    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(sv.ptr) % 1);
    // Same input, same bytes.
    const again = try skinnedSample(a, 3);
    defer a.free(again);
    try std.testing.expectEqualSlices(u8, blob, again);
}

test "a skin of more than 256 joints stores 16-bit joints and weights" {
    const a = std.testing.allocator;
    const blob = try skinnedSample(a, 300);
    defer a.free(blob);
    const m = try Mesh.parse(blob);
    const sk = m.skin(0);
    try std.testing.expect(sk.wide and sk.joint_count == 300);
    try std.testing.expectEqual(@as(usize, 4 * 16), m.skinVertexBytes(0).len);
}

test "a static mesh is still written as version 1" {
    const a = std.testing.allocator;
    const blob = try sample(a);
    defer a.free(blob);
    try std.testing.expectEqual(@as(u16, 1), (try Mesh.parse(blob)).version);
    try std.testing.expect((try Mesh.parse(blob)).primitive(0).skin == null);
}

test "malformed skins are rejected" {
    const a = std.testing.allocator;
    const blob = try skinnedSample(a, 3);
    defer a.free(blob);
    const m = try Mesh.parse(blob);
    const sk0 = m.skins_off;
    const j0 = m.skin_joints_off;
    const p0 = m.primitives_off;
    const sv_off = std.mem.readInt(u32, blob[p0 + 48 ..][0..4], .little);
    // header
    try expectParseError(blob, 64, u32, 0, error.BadSkin); // no skins in a version 2 blob
    try expectParseError(blob, 72, u32, 0, error.BadSkin);
    try expectParseError(blob, 68, u32, 96, error.BadOffset);
    // skin entry
    try expectParseError(blob, sk0, u32, 1, error.BadSkin); // first joint
    try expectParseError(blob, sk0 + 4, u32, 0, error.BadSkin);
    try expectParseError(blob, sk0 + 4, u32, 4, error.BadSkin); // runs past the joint table
    try expectParseError(blob, sk0 + 8, u32, 9999, error.BadRange);
    try expectParseError(blob, sk0 + 16, u32, 1, error.BadSkin); // wide flag on a 3-joint skin
    try expectParseError(blob, sk0 + 16, u32, 2, error.BadFlags);
    try expectParseError(blob, sk0 + 20, u32, 1, error.BadReserved);
    try expectParseError(blob, sk0 + 24, u64, 1, error.BadSkin); // hash
    try expectParseError(blob, sk0 + 40, u32, 1, error.BadReserved);
    // joint entry: node out of range, string out of range, reserved, NaN matrix, a changed matrix breaks the hash
    try expectParseError(blob, j0, u32, 99, error.BadSkin);
    try expectParseError(blob, j0 + 4, u32, 9999, error.BadRange);
    try expectParseError(blob, j0 + 12, u32, 1, error.BadReserved);
    try expectParseError(blob, j0 + 16, u32, 0x7fc00000, error.BadValue);
    try expectParseError(blob, j0 + 16, u32, @bitCast(@as(f32, 2)), error.BadSkin);
    // node: skin out of range; a skin on a node without a mesh
    try expectParseError(blob, m.nodes_off + 56, u32, 1, error.BadSkin);
    try expectParseError(blob, m.nodes_off + f.node_size + 56, u32, 0, error.BadSkin);
    try expectParseError(blob, m.nodes_off + 60, u32, 1, error.BadReserved);
    // a node that disagrees with its mesh's primitives
    try expectParseError(blob, m.nodes_off + 56, u32, f.none, error.BadSkin);
    // primitive: flag without a stream, stream without the flag, bad references, range, reserved
    try expectParseError(blob, p0 + 20, u32, std.mem.readInt(u32, blob[p0 + 20 ..][0..4], .little) & ~f.prim_skinned, error.BadSkin);
    try expectParseError(blob, p0 + 48, u32, f.none, error.BadSkin);
    try expectParseError(blob, p0 + 52, u32, 5, error.BadSkin);
    try expectParseError(blob, p0 + 48, u32, sv_off + 4, error.BadOffset);
    try expectParseError(blob, p0 + 48, u32, @intCast(blob.len), error.BadRange);
    try expectParseError(blob, p0 + 56, u32, 1, error.BadReserved);
    // skin vertices: a joint index past the skin's joints, weights that do not sum to 255
    try expectParseError(blob, sv_off, u8, 3, error.BadSkin);
    try expectParseError(blob, sv_off + 4, u8, 254, error.BadSkin);
    try expectParseError(blob, sv_off + 7 * 0 + 8 + 5, u8, 77, error.BadSkin);
    // version 1 keeps its reserved bytes: a v1 blob with a skin reference is rejected
    const plain = try sample(a);
    defer a.free(plain);
    const pm = try Mesh.parse(plain);
    try expectParseError(plain, pm.nodes_off + 56, u32, 1, error.BadReserved);
    try expectParseError(plain, pm.primitives_off + 20, u32, f.prim_skinned, error.BadFlags);
}

test "the writer rejects an invalid skin description" {
    const a = std.testing.allocator;
    const ibm: [16]f32 = .{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 };
    try std.testing.expectError(error.InvalidDescription, w.build(a, .{ .nodes = &.{.{ .skin = 0 }} }));
    try std.testing.expectError(error.InvalidDescription, w.build(a, .{ .nodes = &.{.{}}, .skins = &.{.{ .joints = &.{} }} }));
    try std.testing.expectError(error.InvalidDescription, w.build(a, .{ .nodes = &.{.{}}, .skins = &.{.{ .joints = &.{.{ .node = 3, .ibm = ibm }} }} }));
    // skin vertices of the wrong length
    var quad: [3 * f.vertex_stride]u8 = @splat(0);
    try std.testing.expectError(error.InvalidDescription, w.build(a, .{
        .nodes = &.{.{}},
        .primitives = &.{.{ .vertices = &quad, .indices = .{ .u16 = &.{ 0, 1, 2 } }, .skin = 0, .skin_vertices = "xx" }},
        .skins = &.{.{ .joints = &.{.{ .node = 0, .ibm = ibm }} }},
    }));
}

test "format v2 layout is pinned" {
    try std.testing.expectEqual(@as(usize, 80), f.header_size_v2);
    try std.testing.expectEqual(@as(usize, 64), f.skin_size);
    try std.testing.expectEqual(@as(usize, 80), f.skin_joint_size);
    const blob = try skinnedSample(std.testing.allocator, 3);
    defer std.testing.allocator.free(blob);
    try std.testing.expectEqual(@as(u64, 12171499951760166580), std.hash.XxHash3.hash(0, blob));
}

fn flatSample(a: std.mem.Allocator, skinned: bool) ![]u8 {
    var quad: [4 * f.vertex_stride]u8 = @splat(0);
    putVertex(&quad, 0, .{ -1, 0, 0 }, .{ 0, 0 });
    putVertex(&quad, 1, .{ 1, 0, 0 }, .{ 1, 0 });
    putVertex(&quad, 2, .{ 1, 1, 0 }, .{ 1, 1 });
    putVertex(&quad, 3, .{ -1, 1, 0 }, .{ 0, 1 });
    var sv: [4 * 8]u8 = @splat(0);
    for (0..4) |v| sv[v * 8 + 4] = 255; // joint 0, full weight
    const joints: [2]w.SkinJointIn = .{
        .{ .node = 1, .name = "bone", .ibm = .{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 } },
        .{ .node = 2, .name = "bone", .ibm = .{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 } },
    };
    return w.build(a, .{
        .nodes = &.{ .{ .name = "n", .mesh = 0, .skin = if (skinned) 0 else null }, .{ .name = "b0" }, .{ .name = "b1", .parent = 1 } },
        .meshes = &.{.{ .name = "flat", .first_primitive = 0, .primitive_count = 1 }},
        .primitives = &.{.{ .flags = f.prim_flat_normals, .vertices = &quad, .indices = .{ .u16 = &.{ 0, 1, 2, 0, 2, 3 } }, .skin = if (skinned) 0 else null, .skin_vertices = if (skinned) &sv else &.{} }},
        .skins = if (skinned) &.{.{ .name = "rig", .joints = &joints }} else &.{},
    });
}

test "a flat primitive makes the mesh version 3 and round trips, static or skinned" {
    const a = std.testing.allocator;
    const static = try flatSample(a, false);
    defer a.free(static);
    const m = try Mesh.parse(static);
    try std.testing.expectEqual(@as(u16, 3), m.version);
    try std.testing.expectEqual(@as(u32, 0), m.skin_count);
    try std.testing.expect(m.primitive(0).flatNormals());
    try std.testing.expectEqual(@as(?u32, null), m.primitive(0).skin);
    const skinned = try flatSample(a, true);
    defer a.free(skinned);
    const ms = try Mesh.parse(skinned);
    try std.testing.expectEqual(@as(u16, 3), ms.version);
    try std.testing.expect(ms.primitive(0).flatNormals() and ms.primitive(0).skin != null);
    // A mesh without a flat primitive keeps its old version and its flag clear.
    const old = try sample(a);
    defer a.free(old);
    try std.testing.expectEqual(@as(u16, 1), (try Mesh.parse(old)).version);
    try std.testing.expect(!(try Mesh.parse(old)).primitive(0).flatNormals());
}

test "an older version does not know the flat flag" {
    const a = std.testing.allocator;
    const skinned = try flatSample(a, true);
    defer a.free(skinned);
    try expectParseError(skinned, 4, u16, 2, error.BadFlags);
    const static = try flatSample(a, false);
    defer a.free(static);
    try expectParseError(static, 4, u16, 5, error.VersionMismatch);
}

/// A 16-vertex strip of 14 triangles with a 2-triangle caster over its four corner vertices, static or skinned (version 4).
fn casterSample(a: std.mem.Allocator, wide: bool, skinned: bool) ![]u8 {
    var verts: [16 * f.vertex_stride]u8 = @splat(0);
    for (0..16) |i| putVertex(&verts, i, .{ @floatFromInt(i / 2), @floatFromInt(i % 2), 0 }, .{ 0, 0 });
    var sv: [16 * 8]u8 = @splat(0);
    for (0..16) |v| sv[v * 8 + 4] = 255;
    var tris16: [14 * 3]u16 = undefined;
    var tris32: [14 * 3]u32 = undefined;
    for (0..14) |t| {
        const q: [3]u16 = if (t % 2 == 0) .{ @intCast(t), @intCast(t + 1), @intCast(t + 2) } else .{ @intCast(t + 1), @intCast(t), @intCast(t + 2) };
        for (q, 0..) |x, k| {
            tris16[t * 3 + k] = x;
            tris32[t * 3 + k] = x;
        }
    }
    const caster16 = [_]u16{ 0, 1, 14, 1, 15, 14 };
    const caster32 = [_]u32{ 0, 1, 14, 1, 15, 14 };
    const joints: [1]w.SkinJointIn = .{.{ .node = 1, .name = "bone", .ibm = .{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 } }};
    return w.build(a, .{
        .nodes = &.{ .{ .name = "n", .mesh = 0, .skin = if (skinned) 0 else null }, .{ .name = "b0" } },
        .meshes = &.{.{ .name = "strip", .first_primitive = 0, .primitive_count = 1 }},
        .primitives = &.{.{
            .vertices = &verts,
            .indices = if (wide) .{ .u32 = &tris32 } else .{ .u16 = &tris16 },
            .caster_indices = if (wide) .{ .u32 = &caster32 } else .{ .u16 = &caster16 },
            .skin = if (skinned) 0 else null,
            .skin_vertices = if (skinned) &sv else &.{},
        }},
        .skins = if (skinned) &.{.{ .name = "rig", .joints = &joints }} else &.{},
    });
}

test "a caster array makes the mesh version 4 and round trips, 16 or 32 bit, static or skinned" {
    const a = std.testing.allocator;
    for ([_][2]bool{ .{ false, false }, .{ true, false }, .{ false, true } }) |c| {
        const blob = try casterSample(a, c[0], c[1]);
        defer a.free(blob);
        const m = try Mesh.parse(blob);
        try std.testing.expectEqual(@as(u16, 4), m.version);
        const p = m.primitive(0);
        try std.testing.expectEqual(@as(u32, 6), p.caster_index_count);
        try std.testing.expectEqual(c[0], p.index32());
        try std.testing.expectEqual(c[1], p.skin != null);
        const bytes = m.casterIndexBytes(0);
        try std.testing.expectEqual(@as(usize, 6 * (if (c[0]) @as(usize, 4) else 2)), bytes.len);
        const last: u32 = if (c[0]) std.mem.readInt(u32, bytes[20..24], .little) else std.mem.readInt(u16, bytes[10..12], .little);
        try std.testing.expectEqual(@as(u32, 14), last);
        // The full triangle list is untouched.
        try std.testing.expectEqual(@as(u32, 42), p.index_count);
    }
}

test "a mesh without a caster keeps its version and bytes, and reads no caster" {
    const a = std.testing.allocator;
    for ([_][]u8{ try sample(a), try skinnedSample(a, 3), try flatSample(a, false) }, [_]u16{ 1, 2, 3 }) |blob, version| {
        defer a.free(blob);
        const m = try Mesh.parse(blob);
        try std.testing.expectEqual(version, m.version);
        try std.testing.expectEqual(@as(u32, 0), m.primitive(0).caster_index_count);
        try std.testing.expectEqual(@as(usize, 0), m.casterIndexBytes(0).len);
    }
}

test "the caster section is rejected where it does not belong or is malformed" {
    const a = std.testing.allocator;
    const blob = try casterSample(a, false, false);
    defer a.free(blob);
    const m = try Mesh.parse(blob);
    const e = m.primitives_off;
    // Version 3 knows neither the flag nor the offsets.
    try expectParseError(blob, 4, u16, 3, error.BadFlags);
    // An index outside the primitive's vertices.
    const off = std.mem.readInt(u32, blob[e + 56 ..][0..4], .little);
    try expectParseError(blob, off, u16, 16, error.BadIndex);
    // Not a whole number of triangles, a misaligned or missing array, the flag without one.
    try expectParseError(blob, e + 60, u32, 4, error.BadPrimitive);
    try expectParseError(blob, e + 60, u32, 0, error.BadPrimitive);
    try expectParseError(blob, e + 56, u32, off + 2, error.BadOffset);
    try expectParseError(blob, e + 56, u32, f.none, error.BadPrimitive);
    try expectParseError(blob, e + 20, u32, m.primitive(0).flags & ~f.prim_has_caster, error.BadPrimitive);
    // A version 4 blob with no caster is a version 1 to 3 blob.
    const plain = try a.dupe(u8, blob);
    defer a.free(plain);
    std.mem.writeInt(u32, plain[e + 56 ..][0..4], f.none, .little);
    std.mem.writeInt(u32, plain[e + 60 ..][0..4], 0, .little);
    std.mem.writeInt(u32, plain[e + 20 ..][0..4], m.primitive(0).flags & ~f.prim_has_caster, .little);
    try std.testing.expectError(error.BadPrimitive, Mesh.parse(plain));
}

test "the writer rejects a caster the primitive cannot use" {
    const a = std.testing.allocator;
    var verts: [3 * f.vertex_stride]u8 = @splat(0);
    for (0..3) |i| putVertex(&verts, i, .{ @floatFromInt(i), 0, 0 }, .{ 0, 0 });
    const idx = [_]u16{ 0, 1, 2 };
    const idx32 = [_]u32{ 0, 1, 2 };
    const two = [_]u16{ 0, 1 };
    for ([_]w.Indices{ .{ .u32 = &idx32 }, .{ .u16 = &two } }) |bad| {
        try std.testing.expectError(error.InvalidDescription, w.build(a, .{
            .meshes = &.{.{ .first_primitive = 0, .primitive_count = 1 }},
            .primitives = &.{.{ .vertices = &verts, .indices = .{ .u16 = &idx }, .caster_indices = bad }},
        }));
    }
}

test "the caster blob is the same bytes every time" {
    const a = std.testing.allocator;
    const x = try casterSample(a, false, true);
    defer a.free(x);
    const y = try casterSample(a, false, true);
    defer a.free(y);
    try std.testing.expectEqualSlices(u8, x, y);
}
