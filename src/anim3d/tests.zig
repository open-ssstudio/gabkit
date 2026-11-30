//! gk_anim3d tests: rigs are authored here through the offline wrapper with hand-computed keys, then loaded through the
//! runtime exactly as a baked GKAN would be. Poses are checked against closed-form joint positions, skinning against a
//! reference that never touches ozz, and evaluation against the allocation counter.

const std = @import("std");
const anim3d = @import("gk_anim3d");
const gkan = @import("gk_gkan");
const mesh = @import("gk_mesh");
const o = @import("ozz_offline");

const a = std.testing.allocator;
const eps: f32 = 3e-3; // ozz stores translations as half floats and rotations in 15 bits

// --- authoring helpers ---------------------------------------------------------------------------------------------

const Key3 = struct { t: f32, v: [3]f32 };
const Key4 = struct { t: f32, v: [4]f32 };
const JointKeys = struct { t: []const Key3 = &.{}, r: []const Key4 = &.{}, s: []const Key3 = &.{} };
const ClipDef = struct { name: []const u8, duration: f32, additive: bool = false, joints: []const JointKeys };

const Joint = struct { name: [:0]const u8, parent: i32, t: [3]f32 = .{ 0, 0, 0 } };

/// A chain: joint 0 at the origin, each next joint one unit up its parent's Y axis. Parents come first and the order is
/// depth first, so the ozz joint order is the input order.
const chain3 = [_]Joint{
    .{ .name = "base", .parent = -1 },
    .{ .name = "mid", .parent = 0, .t = .{ 0, 1, 0 } },
    .{ .name = "tip", .parent = 1, .t = .{ 0, 1, 0 } },
};

fn rotZ(deg: f32) [4]f32 {
    const h = std.math.degreesToRadians(deg) / 2;
    return .{ 0, 0, @sin(h), @cos(h) };
}

fn freeC(p: ?[*]u8) void {
    o.gk_ozzo_free(p);
}

fn bakeRig(joints: []const Joint, clips: []const ClipDef, skin_to_joint: []const u16) ![]u8 {
    var parents: [16]i32 = undefined;
    var names: [16][*c]const u8 = undefined;
    var rest: [16 * 10]f32 = undefined;
    var map: [16]i32 = undefined;
    for (joints, 0..) |j, i| {
        parents[i] = j.parent;
        names[i] = j.name.ptr;
        rest[i * 10 ..][0..10].* = .{ j.t[0], j.t[1], j.t[2], 0, 0, 0, 1, 1, 1, 1 };
    }
    var sk_bytes: ?[*]u8 = null;
    var sk_len: usize = 0;
    try std.testing.expectEqual(@as(c_int, 0), o.gk_ozzo_skeleton_build(@intCast(joints.len), &parents, &names, &rest, &sk_bytes, &sk_len, &map));
    defer freeC(sk_bytes);
    for (joints, 0..) |_, i| try std.testing.expectEqual(@as(i32, @intCast(i)), map[i]); // DFS order == input order

    var anims: std.ArrayList(gkan.AnimationIn) = .empty;
    defer {
        for (anims.items) |x| a.free(x.payload);
        anims.deinit(a);
    }
    for (clips) |cl| {
        var tracks: [16]o.gk_ozzo_track = undefined;
        var rest_t: [16]Key3 = undefined;
        var rest_r: [16]Key4 = undefined;
        var rest_s: [16]Key3 = undefined;
        // Flat arrays per component and joint, so the wrapper sees contiguous times and values.
        var tt: [16][8]f32 = undefined;
        var tv: [16][8 * 3]f32 = undefined;
        var rt: [16][8]f32 = undefined;
        var rv: [16][8 * 4]f32 = undefined;
        var st: [16][8]f32 = undefined;
        var sv: [16][8 * 3]f32 = undefined;
        for (joints, 0..) |j, i| {
            const k: JointKeys = if (i < cl.joints.len) cl.joints[i] else .{};
            rest_t[i] = .{ .t = 0, .v = j.t };
            rest_r[i] = .{ .t = 0, .v = .{ 0, 0, 0, 1 } };
            rest_s[i] = .{ .t = 0, .v = .{ 1, 1, 1 } };
            const kt: []const Key3 = if (k.t.len != 0) k.t else rest_t[i .. i + 1];
            const kr: []const Key4 = if (k.r.len != 0) k.r else rest_r[i .. i + 1];
            const ks: []const Key3 = if (k.s.len != 0) k.s else rest_s[i .. i + 1];
            for (kt, 0..) |x, q| {
                tt[i][q] = x.t;
                tv[i][q * 3 ..][0..3].* = x.v;
            }
            for (kr, 0..) |x, q| {
                rt[i][q] = x.t;
                rv[i][q * 4 ..][0..4].* = x.v;
            }
            for (ks, 0..) |x, q| {
                st[i][q] = x.t;
                sv[i][q * 3 ..][0..3].* = x.v;
            }
            tracks[i] = .{
                .nt = @intCast(kt.len), .nr = @intCast(kr.len), .ns = @intCast(ks.len),
                .tt = &tt[i], .tv = &tv[i], .rt = &rt[i], .rv = &rv[i], .st = &st[i], .sv = &sv[i],
            };
        }
        const opts: o.gk_ozzo_options = .{ .optimize = 0, .tolerance = 1e-3, .distance = 0.1, .additive = @intFromBool(cl.additive) };
        var bytes: ?[*]u8 = null;
        var len: usize = 0;
        try std.testing.expectEqual(@as(c_int, 0), o.gk_ozzo_animation_build(sk_bytes, sk_len, cl.name.ptr, cl.duration, &tracks, @intCast(joints.len), &opts, &bytes, &len));
        defer freeC(bytes);
        try anims.append(a, .{ .name = cl.name, .duration = cl.duration, .additive = cl.additive, .payload = try a.dupe(u8, bytes.?[0..len]) });
    }
    return gkan.build(a, .{ .skeletons = &.{.{
        .name = "chain",
        .skin = 0,
        .skin_hash = 0,
        .joint_count = @intCast(joints.len),
        .skin_to_joint = skin_to_joint,
        .payload = sk_bytes.?[0..sk_len],
        .animations = anims.items,
    }} }) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.TestUnexpectedResult,
    };
}

const bend = ClipDef{
    .name = "bend",
    .duration = 2,
    .joints = &.{
        .{},
        .{ .r = &.{ .{ .t = 0, .v = rotZ(0) }, .{ .t = 1, .v = rotZ(90) }, .{ .t = 2, .v = rotZ(0) } } },
    },
};
const slide = ClipDef{
    .name = "slide",
    .duration = 1,
    .joints = &.{.{ .t = &.{ .{ .t = 0, .v = .{ 0, 0, 0 } }, .{ .t = 1, .v = .{ 2, 0, 0 } } } }},
};
const bend_add = ClipDef{
    .name = "bend-add",
    .duration = 2,
    .additive = true,
    .joints = &.{
        .{},
        .{ .r = &.{ .{ .t = 0, .v = rotZ(0) }, .{ .t = 1, .v = rotZ(90) }, .{ .t = 2, .v = rotZ(0) } } },
    },
};

fn loadRig(bytes: []const u8) !anim3d.Rig {
    return anim3d.Rig.load(a, bytes);
}

fn expectPos(inst: *const anim3d.Instance, joint: u32, want: [3]f32) !void {
    const got = inst.skinJointPosition(joint);
    for (got, want) |g, w| try std.testing.expectApproxEqAbs(w, g, eps);
}

const all_clips = [_]ClipDef{ bend, slide, bend_add };
const identity_skin = [_]u16{ 0, 1, 2 };

// --- tests ---------------------------------------------------------------------------------------------------------

test "the rest pose is the bind pose" {
    const bytes = try bakeRig(&chain3, &all_clips, &identity_skin);
    defer a.free(bytes);
    var rig = try loadRig(bytes);
    defer rig.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), rig.skeletons.len);
    try std.testing.expectEqual(@as(usize, 3), rig.clips.len);
    var inst = try anim3d.Instance.init(a, &rig, 0, .{});
    defer inst.deinit(a);
    try expectPos(&inst, 0, .{ 0, 0, 0 });
    try expectPos(&inst, 1, .{ 0, 1, 0 });
    try expectPos(&inst, 2, .{ 0, 2, 0 });
}

test "sampling matches hand-computed poses at keyframes and mid points" {
    const bytes = try bakeRig(&chain3, &all_clips, &identity_skin);
    defer a.free(bytes);
    var rig = try loadRig(bytes);
    defer rig.deinit(a);
    var inst = try anim3d.Instance.init(a, &rig, 0, .{});
    defer inst.deinit(a);
    const bend_id = rig.findClip(0, "bend").?;
    const slide_id = rig.findClip(0, "slide").?;
    try std.testing.expectEqual(@as(?anim3d.ClipId, null), rig.findClip(0, "nope"));

    const s2 = @sqrt(0.5);
    // bend: the tip hangs from the mid joint, which rotates about Z.
    const cases = [_]struct { t: f32, tip: [3]f32 }{
        .{ .t = 0, .tip = .{ 0, 2, 0 } },
        .{ .t = 0.5, .tip = .{ -s2, 1 + s2, 0 } }, // 45 degrees
        .{ .t = 1, .tip = .{ -1, 1, 0 } }, // 90 degrees
        .{ .t = 1.5, .tip = .{ -s2, 1 + s2, 0 } },
        .{ .t = 2, .tip = .{ 0, 2, 0 } }, // looped back to 0
    };
    for (cases) |cs| {
        try inst.evaluate(&.{.{ .clip = bend_id, .time = cs.t, .loop = false }});
        try expectPos(&inst, 1, .{ 0, 1, 0 });
        try expectPos(&inst, 2, cs.tip);
    }
    // slide: the whole chain moves with the base.
    for ([_]f32{ 0, 0.25, 0.5, 1 }) |t| {
        try inst.evaluate(&.{.{ .clip = slide_id, .time = t, .loop = false }});
        try expectPos(&inst, 0, .{ 2 * t, 0, 0 });
        try expectPos(&inst, 2, .{ 2 * t, 2, 0 });
    }
}

test "loop wraps by the duration and a clamped layer holds its last pose" {
    const bytes = try bakeRig(&chain3, &all_clips, &identity_skin);
    defer a.free(bytes);
    var rig = try loadRig(bytes);
    defer rig.deinit(a);
    var inst = try anim3d.Instance.init(a, &rig, 0, .{});
    defer inst.deinit(a);
    const slide_id = rig.findClip(0, "slide").?;
    try inst.evaluate(&.{.{ .clip = slide_id, .time = 2.25, .loop = true }});
    try expectPos(&inst, 0, .{ 0.5, 0, 0 });
    try inst.evaluate(&.{.{ .clip = slide_id, .time = -0.75, .loop = true }});
    try expectPos(&inst, 0, .{ 0.5, 0, 0 });
    try inst.evaluate(&.{.{ .clip = slide_id, .time = 7, .loop = false }});
    try expectPos(&inst, 0, .{ 2, 0, 0 });
    try inst.evaluate(&.{.{ .clip = slide_id, .time = -3, .loop = false }});
    try expectPos(&inst, 0, .{ 0, 0, 0 });
}

test "a 50/50 blend is the midpoint of the two poses" {
    const bytes = try bakeRig(&chain3, &all_clips, &identity_skin);
    defer a.free(bytes);
    var rig = try loadRig(bytes);
    defer rig.deinit(a);
    var inst = try anim3d.Instance.init(a, &rig, 0, .{});
    defer inst.deinit(a);
    const bend_id = rig.findClip(0, "bend").?;
    const slide_id = rig.findClip(0, "slide").?;
    const s2 = @sqrt(0.5);
    // bend@1 puts the mid joint at 90 degrees and the base at 0; slide@1 puts the base at x=2 and the mid joint at rest.
    try inst.evaluate(&.{
        .{ .clip = bend_id, .time = 1, .weight = 0.5 },
        .{ .clip = slide_id, .time = 1, .weight = 0.5, .loop = false },
    });
    try expectPos(&inst, 0, .{ 1, 0, 0 });
    try expectPos(&inst, 1, .{ 1, 1, 0 });
    try expectPos(&inst, 2, .{ 1 - s2, 1 + s2, 0 }); // 45 degrees at the mid joint
    // Weights are relative: 2:2 is the same blend as 0.5:0.5.
    var again = try anim3d.Instance.init(a, &rig, 0, .{});
    defer again.deinit(a);
    try again.evaluate(&.{
        .{ .clip = bend_id, .time = 1, .weight = 2 },
        .{ .clip = slide_id, .time = 1, .weight = 2, .loop = false },
    });
    for (inst.skinMatrices(), again.skinMatrices()) |x, y| for (x, y) |p, q| try std.testing.expectApproxEqAbs(p, q, 1e-6);
}

test "a layer of weight 0 changes nothing" {
    const bytes = try bakeRig(&chain3, &all_clips, &identity_skin);
    defer a.free(bytes);
    var rig = try loadRig(bytes);
    defer rig.deinit(a);
    var one = try anim3d.Instance.init(a, &rig, 0, .{});
    defer one.deinit(a);
    var two = try anim3d.Instance.init(a, &rig, 0, .{});
    defer two.deinit(a);
    const bend_id = rig.findClip(0, "bend").?;
    const slide_id = rig.findClip(0, "slide").?;
    const add_id = rig.findClip(0, "bend-add").?;
    try one.evaluate(&.{.{ .clip = bend_id, .time = 0.7 }});
    try two.evaluate(&.{
        .{ .clip = bend_id, .time = 0.7 },
        .{ .clip = slide_id, .time = 0.9, .weight = 0 },
        .{ .clip = add_id, .time = 1, .weight = 0 },
    });
    // Bit for bit.
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(one.skinMatrices()), std.mem.sliceAsBytes(two.skinMatrices()));
    // Alone, a weight-0 layer leaves the rest pose.
    try two.evaluate(&.{.{ .clip = bend_id, .time = 1, .weight = 0 }});
    try expectPos(&two, 2, .{ 0, 2, 0 });
}

test "an additive clip is added to the blend and scales with its weight" {
    const bytes = try bakeRig(&chain3, &all_clips, &identity_skin);
    defer a.free(bytes);
    var rig = try loadRig(bytes);
    defer rig.deinit(a);
    try std.testing.expect(rig.clips[rig.findClip(0, "bend-add").?].additive);
    try std.testing.expect(!rig.clips[rig.findClip(0, "bend").?].additive);
    var inst = try anim3d.Instance.init(a, &rig, 0, .{});
    defer inst.deinit(a);
    const slide_id = rig.findClip(0, "slide").?;
    const add_id = rig.findClip(0, "bend-add").?;
    const s2 = @sqrt(0.5);
    // Base: the chain slid to x=1. Additive at full weight: the mid joint turns 90 degrees on top.
    try inst.evaluate(&.{
        .{ .clip = slide_id, .time = 0.5, .loop = false },
        .{ .clip = add_id, .time = 1 },
    });
    try expectPos(&inst, 1, .{ 1, 1, 0 });
    try expectPos(&inst, 2, .{ 0, 1, 0 });
    // Half weight: 45 degrees.
    try inst.evaluate(&.{
        .{ .clip = slide_id, .time = 0.5, .loop = false },
        .{ .clip = add_id, .time = 1, .weight = 0.5 },
    });
    try expectPos(&inst, 2, .{ 1 - s2, 1 + s2, 0 });
    // Additive at time 0 is the identity delta: the base shows through unchanged.
    try inst.evaluate(&.{
        .{ .clip = slide_id, .time = 0.5, .loop = false },
        .{ .clip = add_id, .time = 0 },
    });
    try expectPos(&inst, 2, .{ 1, 2, 0 });
}

// --- skinning against a reference that never touches ozz ------------------------------------------------------------

const Mat = anim3d.Mat4;

fn trs(t: [3]f32, q: [4]f32) Mat {
    const x = q[0];
    const y = q[1];
    const z = q[2];
    const w = q[3];
    return .{
        1 - 2 * (y * y + z * z), 2 * (x * y + z * w),     2 * (x * z - y * w),     0,
        2 * (x * y - z * w),     1 - 2 * (x * x + z * z), 2 * (y * z + x * w),     0,
        2 * (x * z + y * w),     2 * (y * z - x * w),     1 - 2 * (x * x + y * y), 0,
        t[0],                    t[1],                    t[2],                    1,
    };
}

fn translation(t: [3]f32) Mat {
    return trs(t, .{ 0, 0, 0, 1 });
}

/// A skinned GKMS tube: three joint nodes in a chain, vertices along Y, each influenced by the two nearest joints.
fn tubeMesh() ![]u8 {
    var ibm: [3][16]f32 = undefined;
    for (&ibm, 0..) |*m, i| m.* = translation(.{ 0, -@as(f32, @floatFromInt(i)), 0 });
    const joint_nodes = [_]mesh.write.NodeIn{
        .{ .name = "base" },
        .{ .name = "mid", .parent = 0, .translation = .{ 0, 1, 0 } },
        .{ .name = "tip", .parent = 1, .translation = .{ 0, 1, 0 } },
    };
    const nodes = joint_nodes ++ [_]mesh.write.NodeIn{.{ .name = "tube", .mesh = 0, .skin = 0 }};
    const n = 5;
    var verts: [n * mesh.format.vertex_stride]u8 = @splat(0);
    var skin_v: [n * 8]u8 = undefined;
    for (0..n) |i| {
        const y: f32 = @as(f32, @floatFromInt(i)) * 0.5;
        const v = verts[i * mesh.format.vertex_stride ..][0..mesh.format.vertex_stride];
        std.mem.writeInt(u32, v[0..4], @bitCast(@as(f32, 0.1)), .little);
        std.mem.writeInt(u32, v[4..8], @bitCast(y), .little);
        // Joint pair and weight: y in [0,1] blends base/mid, y in [1,2] blends mid/tip.
        const seg: u8 = if (y < 1) 0 else 1;
        const f = if (y < 1) y else y - 1;
        const w1: u8 = @intFromFloat(@round(f * 255));
        skin_v[i * 8 ..][0..8].* = .{ seg, seg + 1, 0, 0, 255 - w1, w1, 0, 0 };
        std.mem.writeInt(i16, v[12..14], 32767, .little); // a valid +Y normal
    }
    const idx = [_]u16{ 0, 1, 2, 2, 3, 4 };
    return mesh.write.build(a, .{
        .nodes = &nodes,
        .meshes = &.{.{ .name = "tube", .first_primitive = 0, .primitive_count = 1 }},
        .primitives = &.{.{ .vertices = &verts, .indices = .{ .u16 = &idx }, .skin = 0, .skin_vertices = &skin_v, .flags = mesh.format.prim_skinned }},
        .skins = &.{.{ .name = "tube", .joints = &.{
            .{ .node = 0, .name = "base", .ibm = ibm[0] },
            .{ .node = 1, .name = "mid", .ibm = ibm[1] },
            .{ .node = 2, .name = "tip", .ibm = ibm[2] },
        } }},
    }) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.TestUnexpectedResult,
    };
}

/// The skin joint matrices of the bend clip at 90 degrees, written out by hand: world(mid) = T(0,1,0) R90, world(tip) =
/// world(mid) T(0,1,0), each times its inverse bind.
fn referenceBend90() [3]Mat {
    const w0 = anim3d.identity;
    const w1 = anim3d.mul(translation(.{ 0, 1, 0 }), trs(.{ 0, 0, 0 }, rotZ(90)));
    const w2 = anim3d.mul(w1, translation(.{ 0, 1, 0 }));
    return .{
        anim3d.mul(w0, translation(.{ 0, 0, 0 })),
        anim3d.mul(w1, translation(.{ 0, -1, 0 })),
        anim3d.mul(w2, translation(.{ 0, -2, 0 })),
    };
}

test "skinning matrices equal a CPU reference skin, and the bind pose skins to itself" {
    const m_bytes = try tubeMesh();
    defer a.free(m_bytes);
    const m = try mesh.Mesh.parse(m_bytes);
    // The container records the skin's hash so a rig is only used with the mesh it was baked for.
    const bytes = blk: {
        const base = try bakeRig(&chain3, &all_clips, &identity_skin);
        defer a.free(base);
        const g = try gkan.Gkan.parse(base);
        var anims: [3]gkan.AnimationIn = undefined;
        for (&anims, 0..) |*x, i| {
            const an = g.animation(@intCast(i));
            x.* = .{ .name = an.name, .additive = an.additive, .duration = an.duration, .payload = an.payload };
        }
        const sk = g.skeleton(0);
        break :blk try gkan.build(a, .{ .skeletons = &.{.{
            .name = sk.name,
            .skin = 0,
            .skin_hash = m.skin(0).hash,
            .joint_count = sk.joint_count,
            .skin_to_joint = &identity_skin,
            .payload = sk.payload,
            .animations = &anims,
        }} });
    };
    defer a.free(bytes);
    var rig = try loadRig(bytes);
    defer rig.deinit(a);
    try std.testing.expect(rig.matchesMesh(0, m, 0));
    var inst = try anim3d.Instance.init(a, &rig, 0, .{ .mesh = m });
    defer inst.deinit(a);

    const prim = m.primitive(0);
    _ = prim;
    const sv = m.skinVertexBytes(0);
    const vb = m.vertexBytes(0);
    const vstride = mesh.format.vertex_stride;
    const bend_id = rig.findClip(0, "bend").?;

    // Bind pose: every vertex stays where it is.
    for (0..5) |i| {
        const p = vertexPos(vb, i, vstride);
        const got = anim3d.skinPoint(inst.skinMatrices(), skinJoints(sv, i), skinWeights(sv, i), p);
        for (got, p) |g, w| try std.testing.expectApproxEqAbs(w, g, eps);
    }
    // 90 degrees at the mid joint.
    try inst.evaluate(&.{.{ .clip = bend_id, .time = 1, .loop = false }});
    const ref = referenceBend90();
    for (inst.skinMatrices(), ref) |g, w| for (g, w) |x, y| try std.testing.expectApproxEqAbs(y, x, eps);
    for (0..5) |i| {
        const p = vertexPos(vb, i, vstride);
        const got = anim3d.skinPoint(inst.skinMatrices(), skinJoints(sv, i), skinWeights(sv, i), p);
        const want = anim3d.skinPoint(&ref, skinJoints(sv, i), skinWeights(sv, i), p);
        for (got, want) |g, w| try std.testing.expectApproxEqAbs(w, g, eps);
    }
    // A rig built for another mesh is refused.
    var other = try tubeMesh();
    defer a.free(other);
    // Change a joint name inside the strings (same length) so the skin hash differs: find "tip" in the blob.
    const at = std.mem.lastIndexOf(u8, other, "tip").?;
    other[at] = 'T';
    try std.testing.expectError(error.BadSkin, mesh.Mesh.parse(other)); // the stored hash no longer matches: the reader checks it
    // And a rig whose recorded hash differs from the mesh's is a mismatch.
    var bad_rig = rig;
    var bad_sk = [_]anim3d.Skeleton{rig.skeletons[0]};
    bad_sk[0].skin_hash ^= 1;
    bad_rig.skeletons = &bad_sk;
    try std.testing.expectError(error.SkinMismatch, anim3d.Instance.init(a, &bad_rig, 0, .{ .mesh = m }));
}

fn vertexPos(vb: []const u8, i: usize, stride: usize) [3]f32 {
    var p: [3]f32 = undefined;
    for (&p, 0..) |*x, k| x.* = @bitCast(std.mem.readInt(u32, vb[i * stride + k * 4 ..][0..4], .little));
    return p;
}

fn skinJoints(sv: []const u8, i: usize) [4]u32 {
    return .{ sv[i * 8], sv[i * 8 + 1], sv[i * 8 + 2], sv[i * 8 + 3] };
}

fn skinWeights(sv: []const u8, i: usize) [4]f32 {
    var w: [4]f32 = undefined;
    for (&w, 0..) |*x, k| x.* = @as(f32, @floatFromInt(sv[i * 8 + 4 + k])) / 255.0;
    return w;
}

// --- determinism, allocation, bad input ------------------------------------------------------------------------------

test "the same inputs give the same matrices, whatever came before" {
    const bytes = try bakeRig(&chain3, &all_clips, &identity_skin);
    defer a.free(bytes);
    var rig = try loadRig(bytes);
    defer rig.deinit(a);
    var one = try anim3d.Instance.init(a, &rig, 0, .{});
    defer one.deinit(a);
    var two = try anim3d.Instance.init(a, &rig, 0, .{});
    defer two.deinit(a);
    const layers = [_]anim3d.Layer{
        .{ .clip = rig.findClip(0, "bend").?, .time = 0.37, .weight = 0.6 },
        .{ .clip = rig.findClip(0, "slide").?, .time = 0.81, .weight = 0.4 },
        .{ .clip = rig.findClip(0, "bend-add").?, .time = 1.4, .weight = 0.3 },
    };
    try one.evaluate(&layers);
    // `two` takes a detour through other poses (the sampling caches move) and comes back.
    try two.evaluate(&.{.{ .clip = layers[1].clip, .time = 0.99 }});
    try two.evaluate(&.{.{ .clip = layers[0].clip, .time = 1.9 }});
    try two.evaluate(&layers);
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(one.skinMatrices()), std.mem.sliceAsBytes(two.skinMatrices()));
    try one.evaluate(&layers);
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(one.skinMatrices()), std.mem.sliceAsBytes(two.skinMatrices()));
}

test "evaluation allocates nothing once warm" {
    const bytes = try bakeRig(&chain3, &all_clips, &identity_skin);
    defer a.free(bytes);
    var rig = try loadRig(bytes);
    defer rig.deinit(a);
    var inst = try anim3d.Instance.init(a, &rig, 0, .{ .max_layers = 3 });
    defer inst.deinit(a);
    const ids = [_]anim3d.ClipId{ rig.findClip(0, "bend").?, rig.findClip(0, "slide").?, rig.findClip(0, "bend-add").? };
    // Warm: one pass over every clip.
    for (ids) |id| try inst.evaluate(&.{.{ .clip = id, .time = 0.1 }});
    const before = anim3d.allocationCount();
    var t: f32 = 0;
    var round: usize = 0;
    while (round < 2000) : (round += 1) {
        t += 0.013;
        try inst.evaluate(&.{
            .{ .clip = ids[round % 3], .time = t, .weight = 0.5 },
            .{ .clip = ids[(round + 1) % 3], .time = t * 1.7, .weight = @as(f32, @floatFromInt(round % 3)) * 0.4 },
            .{ .clip = ids[2], .time = t * 0.3, .weight = 0.25 },
        });
    }
    const after = anim3d.allocationCount();
    try std.testing.expectEqual(before.total, after.total);
    try std.testing.expectEqual(before.live, after.live);
}

test "instances and rigs free everything they allocate" {
    const bytes = try bakeRig(&chain3, &all_clips, &identity_skin);
    defer a.free(bytes);
    const before = anim3d.allocationCount();
    {
        var rig = try loadRig(bytes);
        defer rig.deinit(a);
        var inst = try anim3d.Instance.init(a, &rig, 0, .{});
        defer inst.deinit(a);
        try inst.evaluate(&.{.{ .clip = 0, .time = 0.5 }});
    }
    try std.testing.expectEqual(before.live, anim3d.allocationCount().live);
}

test "bad layers and bad containers are errors" {
    const bytes = try bakeRig(&chain3, &all_clips, &identity_skin);
    defer a.free(bytes);
    var rig = try loadRig(bytes);
    defer rig.deinit(a);
    var inst = try anim3d.Instance.init(a, &rig, 0, .{ .max_layers = 1 });
    defer inst.deinit(a);
    try std.testing.expectError(error.TooManyLayers, inst.evaluate(&.{ .{ .clip = 0, .time = 0 }, .{ .clip = 1, .time = 0 } }));
    try std.testing.expectError(error.BadLayer, inst.evaluate(&.{.{ .clip = 99, .time = 0 }}));
    try std.testing.expectError(error.BadLayer, inst.evaluate(&.{.{ .clip = 0, .time = std.math.nan(f32) }}));
    try std.testing.expectError(error.BadArgument, anim3d.Instance.init(a, &rig, 3, .{}));
    try std.testing.expectError(error.BadArgument, anim3d.Instance.init(a, &rig, 0, .{ .max_layers = 0 }));

    try std.testing.expectError(error.CorruptData, anim3d.Rig.load(a, bytes[0..10]));
    // A well-formed container whose skeleton payload is not an ozz archive.
    const junk = try gkan.build(a, .{ .skeletons = &.{.{
        .skin = 0,
        .skin_hash = 0,
        .joint_count = 3,
        .skin_to_joint = &identity_skin,
        .payload = "not an ozz archive at all",
    }} });
    defer a.free(junk);
    try std.testing.expectError(error.BadSkeleton, anim3d.Rig.load(a, junk));
    // An animation whose track count does not match its skeleton: the container says 3 joints, the archive has 2.
    const sk = try gkan.Gkan.parse(bytes);
    const two_joint = try bakeRig(chain3[0..2], &.{bend}, &.{ 0, 1 });
    defer a.free(two_joint);
    const g2 = try gkan.Gkan.parse(two_joint);
    const wrong = try gkan.build(a, .{ .skeletons = &.{.{
        .skin = 0,
        .skin_hash = 0,
        .joint_count = 3,
        .skin_to_joint = &identity_skin,
        .payload = sk.skeleton(0).payload,
        .animations = &.{.{ .name = "bend", .duration = 2, .payload = g2.animation(0).payload }},
    }} });
    defer a.free(wrong);
    try std.testing.expectError(error.BadAnimation, anim3d.Rig.load(a, wrong));
}

test "a truncated ozz archive inside a valid container fails to load" {
    const bytes = try bakeRig(&chain3, &all_clips, &identity_skin);
    defer a.free(bytes);
    const g = try gkan.Gkan.parse(bytes);
    const sk = g.skeleton(0);
    const an = g.animation(0);
    // The container is rebuilt around the cut archive, so its length and hash are consistent; only ozz can notice.
    const cuts = [_]usize{ 1, 8, 16, 40 };
    for (cuts) |cut| {
        const short_sk = sk.payload[0 .. sk.payload.len - cut];
        const bad_skeleton = try gkan.build(a, .{ .skeletons = &.{.{
            .skin = 0,
            .skin_hash = sk.skin_hash,
            .joint_count = sk.joint_count,
            .skin_to_joint = &identity_skin,
            .payload = short_sk,
        }} });
        defer a.free(bad_skeleton);
        try std.testing.expectError(error.BadSkeleton, anim3d.Rig.load(a, bad_skeleton));

        const short_an = an.payload[0 .. an.payload.len - cut];
        const bad_animation = try gkan.build(a, .{ .skeletons = &.{.{
            .skin = 0,
            .skin_hash = sk.skin_hash,
            .joint_count = sk.joint_count,
            .skin_to_joint = &identity_skin,
            .payload = sk.payload,
            .animations = &.{.{ .name = "cut", .duration = an.duration, .payload = short_an }},
        }} });
        defer a.free(bad_animation);
        try std.testing.expectError(error.BadAnimation, anim3d.Rig.load(a, bad_animation));
    }
    // A clip whose container duration disagrees with its archive is refused.
    const wrong_duration = try gkan.build(a, .{ .skeletons = &.{.{
        .skin = 0,
        .skin_hash = sk.skin_hash,
        .joint_count = sk.joint_count,
        .skin_to_joint = &identity_skin,
        .payload = sk.payload,
        .animations = &.{.{ .name = "d", .duration = an.duration + 1, .payload = an.payload }},
    }} });
    defer a.free(wrong_duration);
    try std.testing.expectError(error.BadAnimation, anim3d.Rig.load(a, wrong_duration));
}
