//! A small skinned strip for the 3D animation tests: nine rows of two vertices, a vertical strip 2 m tall and 1 m wide in
//! the XY plane facing +Z, skinned by the first and the last joint of a skin (two joints, or 300 for a wide skin) with a
//! weight that ramps over the middle metre. The CPU pose (linear blend skinning) is the reference the GPU paths are
//! compared with: a static blob made from the posed vertices, and a vertex-animation texture sampled from the poses.
const std = @import("std");
const gk_mesh = @import("gk_mesh");
const g3 = @import("gk_scene3d");
const format = gk_mesh.format;
const write = gk_mesh.write;
const vat = gk_mesh.vat;
const Mat4 = g3.Mat4;
const Vec3 = g3.Vec3;

pub const rows = 9;
pub const vertex_count = rows * 2;
pub const Mat = [16]f32;
pub const Pose = struct { pos: [vertex_count][3]f32, nrm: [vertex_count][3]f32 };

/// The joints of the skin: two, or 300 (a wide skin: u16 joint indices, the last one used is index 299).
pub fn jointCount(wide: bool) u32 {
    return if (wide) 300 else 2;
}

fn bindPos(i: usize) [3]f32 {
    return .{ if (i % 2 == 0) -0.5 else 0.5, @as(f32, @floatFromInt(i / 2)) * 0.25, 0 };
}

/// The second joint's weight of vertex `i`, 0 to 255.
fn weightB(i: usize) u8 {
    const y = @as(f32, @floatFromInt(i / 2)) * 0.25;
    return @intFromFloat(@round(std.math.clamp((y - 0.5) / 1.0, 0, 1) * 255));
}

/// A bend of the upper half: the skin matrix of the last joint, a rotation about (0, 1, 0) by `ax` around X then `az` around Z.
pub fn bend(ax: f32, az: f32) Mat {
    const q = g3.Quat.fromAxisAngle(Vec3.unit_x, ax).mul(g3.Quat.fromAxisAngle(Vec3.unit_z, az));
    return Mat4.translation(Vec3.init(0, 1, 0)).mul(Mat4.fromQuat(q)).mul(Mat4.translation(Vec3.init(0, -1, 0))).m;
}

/// A palette of `jointCount(wide)` matrices: identity except the last, the `bend`.
pub fn palette(a: std.mem.Allocator, wide: bool, ax: f32, az: f32) ![]Mat {
    const out = try a.alloc(Mat, jointCount(wide));
    @memset(out, Mat4.identity.m);
    out[out.len - 1] = bend(ax, az);
    return out;
}

/// Linear blend skinning of every vertex by the first and the last palette matrices: the position by the blended matrix,
/// the normal by its upper 3x3 and normalised (what pbr-skin.vert does).
pub fn pose(p: []const Mat) Pose {
    var out: Pose = undefined;
    const last = p[p.len - 1];
    for (0..vertex_count) |i| {
        const w1 = @as(f32, @floatFromInt(weightB(i))) / 255;
        const w0 = 1 - w1;
        var m: Mat = undefined;
        for (&m, p[0], last) |*x, a, b| x.* = a * w0 + b * w1;
        const v = bindPos(i);
        out.pos[i] = .{
            m[0] * v[0] + m[4] * v[1] + m[8] * v[2] + m[12],
            m[1] * v[0] + m[5] * v[1] + m[9] * v[2] + m[13],
            m[2] * v[0] + m[6] * v[1] + m[10] * v[2] + m[14],
        };
        const n: [3]f32 = .{ m[8], m[9], m[10] };
        const len = @sqrt(n[0] * n[0] + n[1] * n[1] + n[2] * n[2]);
        out.nrm[i] = .{ n[0] / len, n[1] / len, n[2] / len };
    }
    return out;
}

/// `a` to `b` by `t`: positions linearly, normals linearly then normalised (the VAT shader's blend).
pub fn mix(a: Pose, b: Pose, t: f32) Pose {
    var out: Pose = undefined;
    for (0..vertex_count) |i| {
        for (0..3) |k| {
            out.pos[i][k] = a.pos[i][k] + (b.pos[i][k] - a.pos[i][k]) * t;
            out.nrm[i][k] = a.nrm[i][k] + (b.nrm[i][k] - a.nrm[i][k]) * t;
        }
        const n = out.nrm[i];
        const len = @sqrt(n[0] * n[0] + n[1] * n[1] + n[2] * n[2]);
        out.nrm[i] = .{ n[0] / len, n[1] / len, n[2] / len };
    }
    return out;
}

fn snorm(v: f32) i16 {
    return @intFromFloat(@round(std.math.clamp(v, -1, 1) * 32767));
}

fn vertices(a: std.mem.Allocator, p: ?Pose) ![]u8 {
    const out = try a.alloc(u8, vertex_count * format.vertex_stride);
    for (0..vertex_count) |i| {
        const b = out[i * format.vertex_stride ..][0..format.vertex_stride];
        const pos = if (p) |x| x.pos[i] else bindPos(i);
        const nrm: [3]f32 = if (p) |x| x.nrm[i] else .{ 0, 0, 1 };
        for (pos, 0..) |x, k| std.mem.writeInt(u32, b[k * 4 ..][0..4], @bitCast(x), .little);
        const n4 = [4]i16{ snorm(nrm[0]), snorm(nrm[1]), snorm(nrm[2]), 0 };
        const t4 = [4]i16{ 32767, 0, 0, 32767 };
        for (n4, 0..) |x, k| std.mem.writeInt(i16, b[format.vertex_normal_offset + k * 2 ..][0..2], x, .little);
        for (t4, 0..) |x, k| std.mem.writeInt(i16, b[format.vertex_tangent_offset + k * 2 ..][0..2], x, .little);
        const uv = [2]f32{ @floatFromInt(i % 2), @as(f32, @floatFromInt(i / 2)) / 8 };
        for (uv, 0..) |x, k| std.mem.writeInt(u32, b[format.vertex_uv_offset + k * 4 ..][0..4], @bitCast(x), .little);
        b[format.vertex_color_offset..][0..4].* = .{ 255, 255, 255, 255 };
    }
    return out;
}

pub fn indices() [(rows - 1) * 6]u16 {
    var out: [(rows - 1) * 6]u16 = undefined;
    for (0..rows - 1) |r| {
        const v: u16 = @intCast(r * 2);
        out[r * 6 ..][0..6].* = .{ v, v + 1, v + 3, v, v + 3, v + 2 };
    }
    return out;
}

fn material(color: [4]f32) write.MaterialIn {
    return .{ .base_color = color, .metallic = 0, .roughness = 0.6, .double_sided = true };
}

/// The skin stream of the strip: joint 0 and `joint_b`, the second one's weight ramping over the middle metre.
fn skinStream(a: std.mem.Allocator, wide: bool, joint_b: u16) ![]u8 {
    const stride = format.skinVertexStride(wide);
    const sv = try a.alloc(u8, vertex_count * stride);
    for (0..vertex_count) |i| {
        const e = sv[i * stride ..][0..stride];
        const wb: u16 = if (wide) @as(u16, weightB(i)) * 257 else weightB(i);
        const full: u16 = if (wide) 65535 else 255;
        if (wide) {
            const w = [4]u16{ 0, joint_b, 0, 0 };
            const x = [4]u16{ full - wb, wb, 0, 0 };
            for (w, 0..) |q, k| std.mem.writeInt(u16, e[k * 2 ..][0..2], q, .little);
            for (x, 0..) |q, k| std.mem.writeInt(u16, e[8 + k * 2 ..][0..2], q, .little);
        } else {
            e[0..4].* = .{ 0, @intCast(joint_b), 0, 0 };
            e[4..8].* = .{ @intCast(full - wb), @intCast(wb), 0, 0 };
        }
    }
    return sv;
}

/// The skinned strip as a GKMS v2 blob.
pub fn skinnedBlob(a: std.mem.Allocator, wide: bool, color: [4]f32) ![]u8 {
    return armatureBlob(a, wide, color, .{});
}

/// Where the skeleton's root sits in the model: the skin matrices of the bind pose are then this transform (the inverse binds
/// are the identity), and a skinned primitive lands where they put it, not where its raw vertices are.
pub const Armature = struct {
    translation: [3]f32 = .{ 0, 0, 0 },
    rotation: [4]f32 = .{ 0, 0, 0, 1 },
};

pub fn armatureBlob(a: std.mem.Allocator, wide: bool, color: [4]f32, armature: Armature) ![]u8 {
    return armatureBlobFlags(a, wide, color, armature, 0, null);
}

/// The strip with a shadow caster list (GKMS version 4): the triangles in `caster`, indices into the strip's own vertices.
pub fn casterSkinnedBlob(a: std.mem.Allocator, color: [4]f32, caster: []const u16) ![]u8 {
    return armatureBlobFlags(a, false, color, .{}, 0, caster);
}

/// The strip marked flat (GKMS version 3): it lies in one plane, so its facet normal is its stored normal in the bind pose.
pub fn flatSkinnedBlob(a: std.mem.Allocator, wide: bool, color: [4]f32) ![]u8 {
    return armatureBlobFlags(a, wide, color, .{}, format.prim_flat_normals, null);
}

fn armatureBlobFlags(a: std.mem.Allocator, wide: bool, color: [4]f32, armature: Armature, extra_flags: u32, caster: ?[]const u16) ![]u8 {
    const n = jointCount(wide);
    const nodes = try a.alloc(write.NodeIn, n + 2);
    defer a.free(nodes);
    nodes[0] = .{ .name = "root", .translation = armature.translation, .rotation = armature.rotation };
    for (nodes[1 .. n + 1]) |*x| x.* = .{ .parent = 0 };
    nodes[n + 1] = .{ .mesh = 0, .skin = 0, .name = "strip" };
    const joints = try a.alloc(write.SkinJointIn, n);
    defer a.free(joints);
    for (joints, 0..) |*j, i| j.* = .{ .node = @intCast(i + 1), .ibm = Mat4.identity.m };
    const v = try vertices(a, null);
    defer a.free(v);
    const sv = try skinStream(a, wide, @intCast(n - 1));
    defer a.free(sv);
    const idx = indices();
    return write.build(a, .{
        .nodes = nodes,
        .meshes = &.{.{ .first_primitive = 0, .primitive_count = 1 }},
        .primitives = &.{.{ .material = 0, .flags = format.prim_has_uv | extra_flags, .vertices = v, .indices = .{ .u16 = &idx }, .caster_indices = if (caster) |c| .{ .u16 = c } else null, .skin = 0, .skin_vertices = sv }},
        .materials = &.{material(color)},
        .skins = &.{.{ .joints = joints }},
    });
}

/// One model with two skins (2 and 3 joints) and three mesh nodes: the strip skinned by the first, the strip skinned by the
/// second, and the strip unskinned (a static mesh of the same model). A GKMS mesh has one skin, so each is its own mesh.
pub fn twoSkinBlob(a: std.mem.Allocator, color: [4]f32) ![]u8 {
    const nodes = [_]write.NodeIn{
        .{ .name = "root" },
        .{ .parent = 0 }, .{ .parent = 0 }, // skin 0: nodes 1, 2
        .{ .parent = 0 },                            .{ .parent = 0 },                            .{ .parent = 0 }, // skin 1: nodes 3, 4, 5
        .{ .mesh = 0, .skin = 0, .name = "strip0" }, .{ .mesh = 1, .skin = 1, .name = "strip1" }, .{ .mesh = 2, .name = "prop" },
    };
    const j0 = [_]write.SkinJointIn{ .{ .node = 1, .ibm = Mat4.identity.m }, .{ .node = 2, .ibm = Mat4.identity.m } };
    const j1 = [_]write.SkinJointIn{ .{ .node = 3, .ibm = Mat4.identity.m }, .{ .node = 4, .ibm = Mat4.identity.m }, .{ .node = 5, .ibm = Mat4.identity.m } };
    const v = try vertices(a, null);
    defer a.free(v);
    const s0 = try skinStream(a, false, 1);
    defer a.free(s0);
    const s1 = try skinStream(a, false, 2);
    defer a.free(s1);
    const idx = indices();
    const flags = format.prim_has_uv;
    return write.build(a, .{
        .nodes = &nodes,
        .meshes = &.{ .{ .first_primitive = 0, .primitive_count = 1 }, .{ .first_primitive = 1, .primitive_count = 1 }, .{ .first_primitive = 2, .primitive_count = 1 } },
        .primitives = &.{
            .{ .material = 0, .flags = flags, .vertices = v, .indices = .{ .u16 = &idx }, .skin = 0, .skin_vertices = s0 },
            .{ .material = 0, .flags = flags, .vertices = v, .indices = .{ .u16 = &idx }, .skin = 1, .skin_vertices = s1 },
            .{ .material = 0, .flags = flags, .vertices = v, .indices = .{ .u16 = &idx } },
        },
        .materials = &.{material(color)},
        .skins = &.{ .{ .joints = &j0 }, .{ .joints = &j1 } },
    });
}

/// The strip posed on the CPU, as a plain static model (the reference a skinned or VAT render is compared with).
pub fn staticBlob(a: std.mem.Allocator, p: Pose, color: [4]f32) ![]u8 {
    const v = try vertices(a, p);
    defer a.free(v);
    const idx = indices();
    return write.build(a, .{
        .nodes = &.{.{ .mesh = 0 }},
        .meshes = &.{.{ .first_primitive = 0, .primitive_count = 1 }},
        .primitives = &.{.{ .material = 0, .flags = format.prim_has_uv, .vertices = v, .indices = .{ .u16 = &idx } }},
        .materials = &.{material(color)},
    });
}

pub const ClipPoses = struct { name: []const u8, fps: f32, loop: bool, poses: []const Pose };

/// A GKVT atlas for `mesh_bytes` (the skinned strip) from CPU poses: what the baker does with ozz, from known poses.
pub fn vatBlob(a: std.mem.Allocator, mesh_bytes: []const u8, clips: []const ClipPoses) ![]u8 {
    var lo: [3]f32 = @splat(std.math.inf(f32));
    var hi: [3]f32 = @splat(-std.math.inf(f32));
    var frames: usize = 0;
    for (clips) |c| for (c.poses) |p| {
        frames += 1;
        for (p.pos) |v| for (0..3) |k| {
            lo[k] = @min(lo[k], v[k]);
            hi[k] = @max(hi[k], v[k]);
        };
    };
    const texels = try a.alloc([4]u16, frames * vertex_count);
    defer a.free(texels);
    const ins = try a.alloc(vat.ClipIn, clips.len);
    defer a.free(ins);
    var at: usize = 0;
    for (clips, ins) |c, *in| {
        var clo: [3]f32 = @splat(std.math.inf(f32));
        var chi: [3]f32 = @splat(-std.math.inf(f32));
        for (c.poses) |p| {
            for (0..vertex_count) |i| {
                const q = vat.quantizePosition(lo, hi, p.pos[i]);
                texels[at] = .{ q[0], q[1], q[2], vat.encodeNormal(p.nrm[i]) };
                at += 1;
                for (0..3) |k| {
                    clo[k] = @min(clo[k], p.pos[i][k]);
                    chi[k] = @max(chi[k], p.pos[i][k]);
                }
            }
        }
        in.* = .{ .name = c.name, .frame_count = @intCast(c.poses.len), .fps = c.fps, .loop = c.loop, .aabb_min = clo, .aabb_max = chi };
    }
    return vat.build(a, .{
        .mesh_hash = vat.meshHash(mesh_bytes),
        .prims = &.{.{ .mesh_primitive = 0, .vertex_count = vertex_count }},
        .clips = ins,
        .bound_min = lo,
        .bound_max = hi,
        .max_size = 256,
        .texels = texels,
    });
}
