//! The vertex-animation texture bake end to end (docs/formats/vat.md): a generated humanoid glTF in, a `GKVT` entry out of the
//! pack, decoded and compared with the CPU skin of the same clips through the `gk_anim3d` runtime.

const std = @import("std");
const gabkit = @import("gabkit");
const assets = @import("gk_assets");
const a3 = @import("gk_anim3d");
const lib = @import("lib.zig");
const fx = @import("fixture_gltf.zig");
const vat_bake = @import("vat_bake.zig");
const mesh_bake = @import("mesh_bake.zig");
const at = @import("anim_test.zig");
const Env = at.Env;
const has = at.has;

const mesh = gabkit.mesh;
const vat = mesh.vat;

const path = "models/hero.gltf";
const on = ".{ .vat = true, .vat_once = .{\"attack\"} }";

const Baked = struct {
    m: mesh.Mesh,
    g: gabkit.gkan.Gkan,
    v: vat.Vat,
    /// The three payloads' bytes, to compare bakes.
    vat_bytes: []const u8,
};

fn bakeHero(e: *Env, sidecar: []const u8) !at.Baked {
    const text = try fx.humanoidGltf(std.testing.allocator);
    defer std.testing.allocator.free(text);
    try e.write("src/models/hero.gltf", text);
    if (sidecar.len != 0) try e.write("src/models/hero.gltf.import.zon", sidecar);
    return e.bake();
}

fn parseHero(r: at.Baked) !Baked {
    const pack = try assets.Pack.parse(r.pack_bytes);
    try pack.verify();
    const id = assets.idOfPath(path);
    const me = pack.findKind(id, .mesh) orelse return error.NoMesh;
    const an = pack.findKind(assets.anim3dId(id), .anim3d) orelse return error.NoAnim3d;
    const va = pack.findKind(assets.vatId(id), .vat) orelse return error.NoVat;
    return .{ .m = try mesh.Mesh.parse(me.payload), .g = try gabkit.gkan.Gkan.parse(an.payload), .v = try vat.Vat.parse(va.payload), .vat_bytes = va.payload };
}

/// The skin of vertex `i` of primitive 0 as the baker reads it: bind position and normal, joints and weights (narrow skin).
const Vtx = struct { p: [3]f32, n: [3]f32, j: [4]u32, w: [4]f32 };

fn vertexOf(m: mesh.Mesh, i: usize) Vtx {
    const v = m.vertexBytes(0)[i * mesh.format.vertex_stride ..];
    const sv = m.skinVertexBytes(0)[i * 8 ..];
    var out: Vtx = undefined;
    for (0..3) |k| out.p[k] = @bitCast(std.mem.readInt(u32, v[k * 4 ..][0..4], .little));
    var n: [3]f32 = undefined;
    for (0..3) |k| n[k] = @max(-1, @as(f32, @floatFromInt(std.mem.readInt(i16, v[12 + k * 2 ..][0..2], .little))) / 32767);
    const l = @sqrt(n[0] * n[0] + n[1] * n[1] + n[2] * n[2]);
    out.n = .{ n[0] / l, n[1] / l, n[2] / l };
    for (0..4) |q| {
        out.j[q] = sv[q];
        out.w[q] = @as(f32, @floatFromInt(sv[4 + q])) / 255;
    }
    return out;
}

/// The reference skin, independent of the baker's: positions through `gk_anim3d.skinPoint`, the normal as the weighted sum of
/// `mat3(skin_j) * n`, normalised.
fn cpuSkin(skin: []const a3.Mat4, v: Vtx) struct { p: [3]f32, n: [3]f32 } {
    var n = [3]f32{ 0, 0, 0 };
    for (v.j, v.w) |j, w| {
        const m = skin[j];
        n[0] += w * (m[0] * v.n[0] + m[4] * v.n[1] + m[8] * v.n[2]);
        n[1] += w * (m[1] * v.n[0] + m[5] * v.n[1] + m[9] * v.n[2]);
        n[2] += w * (m[2] * v.n[0] + m[6] * v.n[1] + m[10] * v.n[2]);
    }
    const l = @sqrt(n[0] * n[0] + n[1] * n[1] + n[2] * n[2]);
    return .{ .p = a3.skinPoint(skin, v.j, v.w, v.p), .n = .{ n[0] / l, n[1] / l, n[2] / l } };
}

const Rigged = struct {
    rig: a3.Rig,
    inst: a3.Instance,

    fn init(p: Baked) !*Rigged {
        const a = std.testing.allocator;
        const r = try a.create(Rigged);
        r.rig = try a3.Rig.load(a, p.g.bytes);
        r.inst = try a3.Instance.init(a, &r.rig, 0, .{ .max_layers = 1, .mesh = p.m });
        return r;
    }

    fn deinit(r: *Rigged) void {
        const a = std.testing.allocator;
        r.inst.deinit(a);
        r.rig.deinit(a);
        a.destroy(r);
    }

    fn pose(r: *Rigged, name: []const u8, t: f32) !void {
        const id = r.rig.findClip(0, name) orelse return error.NoClip;
        try r.inst.evaluate(&.{.{ .clip = id, .time = t, .loop = false }});
    }

    fn duration(r: *Rigged, name: []const u8) f32 {
        return r.rig.clips[r.rig.findClip(0, name).?].duration;
    }
};

fn step(v: vat.Vat) [3]f32 {
    var s: [3]f32 = undefined;
    for (0..3) |k| s[k] = (v.bound_max[k] - v.bound_min[k]) / 65535;
    return s;
}

fn dist(a: [3]f32, b: [3]f32) f32 {
    return @sqrt((a[0] - b[0]) * (a[0] - b[0]) + (a[1] - b[1]) * (a[1] - b[1]) + (a[2] - b[2]) * (a[2] - b[2]));
}

test "the humanoid bakes to a VAT whose texels are the CPU skin of every frame" {
    const e = try Env.init();
    defer e.deinit();
    const r = try bakeHero(e, on);
    try std.testing.expectEqual(lib.Status.ok, r.status);
    // The fixture bakes clean: no warnings.
    try std.testing.expect(!has(r.err, "warning"));
    const p = try parseHero(r);
    try std.testing.expect(p.v.matches(p.m));
    try std.testing.expectEqual(@as(u32, 1), p.m.primitive_count);
    try std.testing.expectEqual(@as(u32, fx.humanoid_vertex_count), p.v.vertex_count);
    try std.testing.expectEqual(@as(u32, 1), p.v.prim_count);
    try std.testing.expectEqual(@as(u32, 0), p.v.prim(0).mesh_primitive);

    // The clip table: container order, contiguous frames, loop flags, the effective rates.
    try std.testing.expectEqual(@as(u32, 3), p.v.clip_count);
    const want = [3]struct { frames: u32, loop: bool }{ .{ .frames = 36, .loop = true }, .{ .frames = 30, .loop = true }, .{ .frames = 25, .loop = false } };
    var start: u32 = 0;
    for (0..3) |i| {
        const c = p.v.clip(@intCast(i));
        try std.testing.expectEqualStrings(fx.humanoid_clip_names[i], c.name);
        try std.testing.expectEqual(start, c.start_frame);
        try std.testing.expectEqual(want[i].frames, c.frame_count);
        try std.testing.expectEqual(want[i].loop, c.loop);
        const secs: f64 = fx.humanoid_clip_seconds[i];
        const eff: f64 = if (c.loop) @as(f64, @floatFromInt(c.frame_count)) / secs else @as(f64, @floatFromInt(c.frame_count - 1)) / secs;
        try std.testing.expectApproxEqRel(eff, c.fps, 1e-5);
        start += c.frame_count;
    }
    try std.testing.expectEqual(start, p.v.frame_count);
    try std.testing.expectEqual(@as(?u32, 2), p.v.findClip("attack"));
    // 91 frames x 288 vertices = 26208 texels: 256 wide (sqrt 162 -> 256), 103 high.
    try std.testing.expectEqual(@as(u32, 256), p.v.tex_width);
    try std.testing.expectEqual(@as(u32, 103), p.v.tex_height);

    var rg = try Rigged.init(p);
    defer rg.deinit();
    const st = step(p.v);
    for (0..3) |ci| {
        const c = p.v.clip(@intCast(ci));
        const secs: f32 = rg.duration(c.name);
        var f: u32 = 0;
        while (f < c.frame_count) : (f += 1) {
            const n: f64 = @floatFromInt(c.frame_count);
            const fi: f64 = @floatFromInt(f);
            const t: f32 = @floatCast(if (c.loop) fi * secs / n else secs * fi / (n - 1));
            try rg.pose(c.name, t);
            const skin = rg.inst.skinMatrices();
            var vi: usize = 0;
            while (vi < p.v.vertex_count) : (vi += 1) {
                const ref = cpuSkin(skin, vertexOf(p.m, vi));
                const d = p.v.decode(c.start_frame + f, @intCast(vi));
                for (0..3) |k| {
                    try std.testing.expectApproxEqAbs(ref.p[k], d.position[k], st[k] + 1e-5);
                    try std.testing.expectApproxEqAbs(ref.n[k], d.normal[k], 0.02);
                    // The clip's culling bound holds every sampled vertex.
                    try std.testing.expect(d.position[k] >= c.aabb_min[k] - st[k] - 1e-5 and d.position[k] <= c.aabb_max[k] + st[k] + 1e-5);
                    try std.testing.expect(d.position[k] >= p.v.bound_min[k] - 1e-5 and d.position[k] <= p.v.bound_max[k] + 1e-5);
                }
            }
        }
    }
    // The bind pose stands on y = 0 and is 1.8 m tall, so the idle clip's box is about that.
    const idle = p.v.clip(0);
    try std.testing.expect(idle.aabb_min[1] > -0.1 and idle.aabb_max[1] < 1.95 and idle.aabb_max[1] > 1.7);
}

/// The matrix of a node with this translation and rotation (column-major, as `a3.Mat4`).
fn nodeMatrix(t: [3]f32, q: [4]f32) a3.Mat4 {
    const x, const y, const z, const w = q;
    return .{
        1 - 2 * (y * y + z * z), 2 * (x * y + z * w),     2 * (x * z - y * w),     0,
        2 * (x * y - z * w),     1 - 2 * (x * x + z * z), 2 * (y * z + x * w),     0,
        2 * (x * z + y * w),     2 * (y * z - x * w),     1 - 2 * (x * x + y * y), 0,
        t[0],                    t[1],                    t[2],                    1,
    };
}

/// Bakes the humanoid carrying `prop` with `on`; the baked pack's parts and the bake result (`r.err` holds the warnings).
fn bakeProp(e: *Env, prop: fx.Prop) !at.Baked {
    const text = try fx.humanoidGltfWith(std.testing.allocator, prop);
    defer std.testing.allocator.free(text);
    try e.write("src/models/hero.gltf", text);
    try e.write("src/models/hero.gltf.import.zon", on);
    const r = try e.bake();
    if (r.status != .ok) std.debug.print("{s}\n", .{r.err});
    try std.testing.expectEqual(lib.Status.ok, r.status);
    return r;
}

/// The prop (primitive 1) is baked as `model[joint] * local * p` for the joint of skin index 7 (the lower right arm), in every
/// frame of every clip, and the attack clip moves it away from its bind placement.
fn expectRigid(p: Baked, local: a3.Mat4) !void {
    try std.testing.expect(p.v.matches(p.m));
    try std.testing.expectEqual(@as(u32, 2), p.v.prim_count);
    try std.testing.expectEqual(@as(u32, fx.humanoid_vertex_count + fx.weapon_vertex_count), p.v.vertex_count);
    try std.testing.expectEqual(@as(u32, fx.humanoid_vertex_count), p.v.prim(1).vertex_base);
    var rg = try Rigged.init(p);
    defer rg.deinit();
    const st = step(p.v);
    const base = p.v.prim(1).vertex_base;
    const sword = p.m.vertexBytes(1);
    var moved = false;
    for (0..3) |ci| {
        const c = p.v.clip(@intCast(ci));
        const secs: f32 = rg.duration(c.name);
        var f: u32 = 0;
        while (f < c.frame_count) : (f += 1) {
            const n: f64 = @floatFromInt(c.frame_count);
            const fi: f64 = @floatFromInt(f);
            const t: f32 = @floatCast(if (c.loop) fi * secs / n else secs * fi / (n - 1));
            try rg.pose(c.name, t);
            const model = rg.inst.modelMatrices()[rg.rig.skeletons[0].skin_to_joint[7]];
            const world = a3.mul(model, local);
            var vi: usize = 0;
            while (vi < fx.weapon_vertex_count) : (vi += 1) {
                var raw: [3]f32 = undefined;
                for (0..3) |k| raw[k] = @bitCast(std.mem.readInt(u32, sword[vi * mesh.format.vertex_stride + k * 4 ..][0..4], .little));
                const ref = a3.transformPoint(world, raw);
                const d = p.v.decode(c.start_frame + f, base + @as(u32, @intCast(vi)));
                for (0..3) |k| try std.testing.expectApproxEqAbs(ref[k], d.position[k], st[k] + 1e-5);
                if (ci == 2 and f == c.frame_count / 2 and vi == 0) {
                    // The attack raises the arm: the prop is not where the bind pose leaves it.
                    const rest = a3.transformPoint(local, raw);
                    moved = dist(rest, d.position) > 0.1;
                }
            }
        }
    }
    try std.testing.expect(moved);
}

test "a rigid primitive under a joint is baked with the joint, in world space, every frame" {
    const e = try Env.init();
    defer e.deinit();
    const r = try bakeProp(e, .hand);
    try std.testing.expect(!has(r.err, "warning"));
    const p = try parseHero(r);
    try std.testing.expectEqual(@as(u32, 2), p.m.primitive_count);
    // The sword node's transform below the lower right arm (its joint node): translate (0, -0.3, 0), a quarter turn about X.
    try expectRigid(p, .{ 1, 0, 0, 0, 0, 0, 1, 0, 0, -1, 0, 0, 0, -0.3, 0, 1 });
}

test "a rigid primitive on a node below a non-joint node under a joint is placed by the whole chain" {
    const e = try Env.init();
    defer e.deinit();
    const r = try bakeProp(e, .grip);
    // The empty "tip" node below the sword and the grip above it change nothing about the warnings: none.
    try std.testing.expect(!has(r.err, "warning"));
    const p = try parseHero(r);
    try std.testing.expectEqual(@as(u32, 2), p.m.primitive_count);
    // grip (translate, turn) then sword (translate, turn): L(grip) * L(sword), outermost first.
    const local = a3.mul(nodeMatrix(fx.grip_translation, fx.grip_rotation), nodeMatrix(fx.weapon_translation, fx.weapon_rotation));
    try expectRigid(p, local);
}

test "a rigid primitive on a joint's own node is baked with that joint, without a local transform" {
    const e = try Env.init();
    defer e.deinit();
    const r = try bakeProp(e, .joint);
    try std.testing.expect(!has(r.err, "warning"));
    const p = try parseHero(r);
    try expectRigid(p, a3.identity);
}

test "the bake says which primitives it dropped and which a second node also places" {
    const e = try Env.init();
    defer e.deinit();
    const r = try bakeProp(e, .warned);
    // Primitive 1 (the sword) is placed by node 13 under the hand and again by node 14 at the root: baked once, for node 13.
    // Primitive 2 (the stray mesh, one node at the root, under no joint) is dropped. The skinned primitive 0 is neither.
    try std.testing.expect(has(r.err, "vat: primitive(s) 2 are neither deformed by skin 0 nor rigid under one of its joints, so a crowd unit does not draw them"));
    try std.testing.expect(has(r.err, "vat: primitive(s) 1 are placed by more than one node; the VAT bakes each once, for the first node that places it"));
    const p = try parseHero(r);
    try std.testing.expectEqual(@as(u32, 3), p.m.primitive_count);
    try std.testing.expectEqual(@as(u32, 2), p.v.prim_count);
    try expectRigid(p, .{ 1, 0, 0, 0, 0, 0, 1, 0, 0, -1, 0, 0, 0, -0.3, 0, 1 });
}

test "loops are seamless and a one-shot ends on its last pose" {
    const e = try Env.init();
    defer e.deinit();
    const r = try bakeHero(e, on);
    try std.testing.expectEqual(lib.Status.ok, r.status);
    const p = try parseHero(r);
    var rg = try Rigged.init(p);
    defer rg.deinit();
    const st = step(p.v);
    const tol = @max(st[0], @max(st[1], st[2])) * 2 + 1e-5;

    // The wrap step (last frame to first) is of the order of a regular step, and the pose at t = duration is the first frame.
    for ([_][]const u8{ "idle", "walk" }) |name| {
        const c = p.v.clip(p.v.findClip(name).?);
        var worst_regular: f32 = 0;
        var worst_wrap: f32 = 0;
        var vi: u32 = 0;
        while (vi < p.v.vertex_count) : (vi += 1) {
            var f: u32 = 0;
            while (f + 1 < c.frame_count) : (f += 1) {
                worst_regular = @max(worst_regular, dist(p.v.decode(c.start_frame + f, vi).position, p.v.decode(c.start_frame + f + 1, vi).position));
            }
            worst_wrap = @max(worst_wrap, dist(p.v.decode(c.start_frame + c.frame_count - 1, vi).position, p.v.decode(c.start_frame, vi).position));
        }
        try std.testing.expect(worst_wrap <= 2 * worst_regular + tol);
        try std.testing.expect(worst_wrap > 0);
        // The clip's own pose at the loop point equals the first frame.
        try rg.pose(name, rg.duration(name));
        const skin = rg.inst.skinMatrices();
        vi = 0;
        while (vi < p.v.vertex_count) : (vi += 1) {
            const ref = cpuSkin(skin, vertexOf(p.m, vi));
            const d = p.v.decode(c.start_frame, vi);
            // The first and last keys are equal in the source, but ozz's optimiser (1 mm at 10 cm) and key quantisation keep the
            // two poses only within a few millimetres of each other.
            try std.testing.expect(dist(ref.p, d.position) <= tol + 6e-3);
        }
        // And playback at that time wraps to the first frame.
        const b = c.locate(rg.duration(name));
        try std.testing.expectEqual(c.start_frame, b.frame0);
    }

    // The one-shot: first frame is the pose at 0, last frame the pose at the end, and playback past the end holds it.
    const c = p.v.clip(p.v.findClip("attack").?);
    const last = c.start_frame + c.frame_count - 1;
    for ([_]struct { t: f32, f: u32 }{ .{ .t = 0, .f = c.start_frame }, .{ .t = rg.duration("attack"), .f = last } }) |case| {
        try rg.pose("attack", case.t);
        const skin = rg.inst.skinMatrices();
        var vi: u32 = 0;
        while (vi < p.v.vertex_count) : (vi += 1) {
            const ref = cpuSkin(skin, vertexOf(p.m, vi));
            try std.testing.expect(dist(ref.p, p.v.decode(case.f, vi).position) <= tol);
        }
    }
    try std.testing.expectEqual(last, c.locate(5).frame0);
    try std.testing.expectEqual(last, c.locate(5).frame1);
    // The strike moves the hand: the attack's first and last frames differ from its middle.
    var moved: f32 = 0;
    var vi: u32 = 0;
    while (vi < p.v.vertex_count) : (vi += 1) {
        moved = @max(moved, dist(p.v.decode(c.start_frame, vi).position, p.v.decode(c.start_frame + c.frame_count / 2, vi).position));
    }
    try std.testing.expect(moved > 0.3);
}

test "playback blends two stored frames" {
    const e = try Env.init();
    defer e.deinit();
    const r = try bakeHero(e, on);
    try std.testing.expectEqual(lib.Status.ok, r.status);
    const p = try parseHero(r);
    const walk = p.v.clip(p.v.findClip("walk").?);
    // At half a frame the blend is halfway between frames 3 and 4 of the walk.
    const b = walk.locate(3.5 / walk.fps);
    try std.testing.expectEqual(walk.start_frame + 3, b.frame0);
    try std.testing.expectEqual(walk.start_frame + 4, b.frame1);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), b.t, 1e-4);
}

test "a file without the vat setting bakes exactly as before, with no vat entry" {
    const a = std.testing.allocator;
    const e = try Env.init();
    defer e.deinit();
    const off = try bakeHero(e, "");
    try std.testing.expectEqual(lib.Status.ok, off.status);
    const id = assets.idOfPath(path);
    const pack_off = try assets.Pack.parse(off.pack_bytes);
    try std.testing.expect(pack_off.findKind(assets.vatId(id), .vat) == null);
    try std.testing.expect(pack_off.find(assets.vatId(id)) == null);
    try std.testing.expectEqual(@as(u32, 2), pack_off.len()); // the mesh and the animation container
    const mesh_off = try a.dupe(u8, pack_off.findKind(id, .mesh).?.payload);
    defer a.free(mesh_off);
    const anim_off = try a.dupe(u8, pack_off.findKind(assets.anim3dId(id), .anim3d).?.payload);
    defer a.free(anim_off);

    // vat = false spelled out is the same pack bytes; vat = true adds only the vat entry.
    const explicit = try bakeHero(e, ".{ .vat = false }");
    try std.testing.expectEqualSlices(u8, mesh_off, (try assets.Pack.parse(explicit.pack_bytes)).findKind(id, .mesh).?.payload);
    const with = try bakeHero(e, on);
    const pack_on = try assets.Pack.parse(with.pack_bytes);
    try std.testing.expectEqual(pack_off.len() + 1, pack_on.len());
    try std.testing.expectEqualSlices(u8, mesh_off, pack_on.findKind(id, .mesh).?.payload);
    try std.testing.expectEqualSlices(u8, anim_off, pack_on.findKind(assets.anim3dId(id), .anim3d).?.payload);
    try std.testing.expect(pack_on.findKind(assets.vatId(id), .vat) != null);
}

test "baking twice gives the same VAT" {
    const a = std.testing.allocator;
    const e = try Env.init();
    defer e.deinit();
    const first = try bakeHero(e, on);
    try std.testing.expectEqual(lib.Status.ok, first.status);
    const x = try a.dupe(u8, (try parseHero(first)).vat_bytes);
    defer a.free(x);
    const second = try bakeHero(e, on);
    try std.testing.expectEqualSlices(u8, x, (try parseHero(second)).vat_bytes);
    try std.testing.expectEqualSlices(u8, first.pack_bytes, second.pack_bytes);
}

test "vat_clips picks and orders clips; additive clips are skipped by default" {
    const e = try Env.init();
    defer e.deinit();
    var r = try bakeHero(e, ".{ .vat = true, .vat_clips = .{ \"walk\", \"idle\" }, .vat_fps = 10 }");
    try std.testing.expectEqual(lib.Status.ok, r.status);
    var p = try parseHero(r);
    try std.testing.expectEqual(@as(u32, 2), p.v.clip_count);
    try std.testing.expectEqualStrings("walk", p.v.clip(0).name);
    try std.testing.expectEqualStrings("idle", p.v.clip(1).name);
    try std.testing.expectEqual(@as(u32, 10), p.v.clip(0).frame_count); // 1 s at 10 fps
    try std.testing.expectEqual(@as(u32, 12), p.v.clip(1).frame_count);
    try std.testing.expectEqual(@as(u32, 10), p.v.clip(0).start_frame * 0 + p.v.clip(1).start_frame);

    // The one-shot spec: 0.8 s at 10 fps is 8 intervals, 9 frames, rate 10.
    r = try bakeHero(e, ".{ .vat = true, .vat_clips = .{\"attack\"}, .vat_once = .{\"attack\"}, .vat_fps = 10 }");
    p = try parseHero(r);
    try std.testing.expectEqual(@as(u32, 9), p.v.clip(0).frame_count);
    try std.testing.expect(!p.v.clip(0).loop);
    try std.testing.expectApproxEqRel(@as(f32, 10), p.v.clip(0).fps, 1e-4);

    // Additive clips are not baked by default.
    r = try bakeHero(e, ".{ .vat = true, .anim_additive = .{\"walk\"} }");
    try std.testing.expectEqual(lib.Status.ok, r.status);
    p = try parseHero(r);
    try std.testing.expectEqual(@as(u32, 2), p.v.clip_count);
    try std.testing.expect(p.v.findClip("walk") == null);
}

test "bad vat settings and impossible bakes fail with a diagnostic that names the cause" {
    const e = try Env.init();
    defer e.deinit();
    const Case = struct { sidecar: []const u8, expect: []const u8 };
    const cases = [_]Case{
        .{ .sidecar = ".{ .vat = true, .vat_max_size = 256, .vat_fps = 240 }", .expect = "vat_max_size" },
        .{ .sidecar = ".{ .vat = true, .vat_clips = .{\"nope\"} }", .expect = "vat_clips names 'nope'" },
        .{ .sidecar = ".{ .vat = true, .vat_once = .{\"nope\"} }", .expect = "vat_once names 'nope'" },
        .{ .sidecar = ".{ .vat = true, .vat_skin = 1 }", .expect = "vat_skin is 1" },
        .{ .sidecar = ".{ .vat = true, .vat_fps = 0 }", .expect = "vat_fps must be 1 to 240" },
        .{ .sidecar = ".{ .vat = true, .vat_fps = 241 }", .expect = "vat_fps must be 1 to 240" },
        .{ .sidecar = ".{ .vat = true, .vat_max_size = 128 }", .expect = "vat_max_size must be 256 to 16384" },
        .{ .sidecar = ".{ .vat = true, .vat_max_size = 16385 }", .expect = "vat_max_size must be 256 to 16384" },
        .{ .sidecar = ".{ .vat = true, .anim_additive = .{\"idle\"}, .vat_clips = .{\"idle\"} }", .expect = "baked additive" },
        .{ .sidecar = ".{ .vat = true, .vat_clips = .{ \"idle\", \"idle\" } }", .expect = "lists 'idle' twice" },
        .{ .sidecar = ".{ .vat = true, .anim_additive = .{ \"idle\", \"walk\", \"attack\" } }", .expect = "every clip of skin 0 is additive" },
    };
    for (cases) |cs| {
        const r = try bakeHero(e, cs.sidecar);
        try std.testing.expect(r.status != .ok);
        if (!has(r.err, cs.expect)) {
            std.debug.print("expected '{s}' in:\n{s}\n", .{ cs.expect, r.err });
            return error.TestExpectedEqual;
        }
    }
}

test "the texture limit error names the asset, the texel count and the limit" {
    const e = try Env.init();
    defer e.deinit();
    // 240 fps over 1.2 + 1 + 0.8 s of clips is 288 + 240 + 192 = 720 frames of 288 vertices: 207,360 texels > 256^2.
    const r = try bakeHero(e, ".{ .vat = true, .vat_fps = 240, .vat_max_size = 256 }");
    try std.testing.expect(r.status != .ok);
    try std.testing.expect(has(r.err, "models/hero.gltf"));
    try std.testing.expect(has(r.err, "207360 texels"));
    try std.testing.expect(has(r.err, "256 x 256"));
    try std.testing.expect(has(r.err, "vat_max_size"));
    try std.testing.expect(has(r.err, "lower vat_fps"));
}

test "vat on a file without a skin, or a skin without clips, is an error" {
    const e = try Env.init();
    defer e.deinit();
    const a = std.testing.allocator;
    const tube = try fx.tubeGltf(a, .{});
    defer a.free(tube);

    // No skin: the tube without its skin reference.
    var t = try at.mutate(a, tube, ",\"skin\":0}", "}");
    defer a.free(t);
    const t2 = try at.mutate(a, t, ",\"JOINTS_0\":2,\"WEIGHTS_0\":3", "");
    a.free(t);
    t = t2;
    try e.write("src/models/hero.gltf", t);
    try e.write("src/models/hero.gltf.import.zon", ".{ .vat = true }");
    var r = try e.bake();
    try std.testing.expect(r.status != .ok);
    try std.testing.expect(has(r.err, "vat is set, but this file has no skinned mesh"));
    try std.testing.expect(has(r.err, "models/hero.gltf"));

    // A skin and no animations.
    const bare = try at.mutate(a, tube, "\"animations\":[", "\"unused\":[");
    defer a.free(bare);
    try e.write("src/models/hero.gltf", bare);
    r = try e.bake();
    try std.testing.expect(r.status != .ok);
    try std.testing.expect(has(r.err, "has no animation clips"));

    // The same tube with its animations bakes a VAT: 16 + ... frames of 20 vertices.
    try e.write("src/models/hero.gltf", tube);
    r = try e.bake();
    try std.testing.expectEqual(lib.Status.ok, r.status);
    const pack = try assets.Pack.parse(r.pack_bytes);
    const id = assets.idOfPath(path);
    const v = try vat.Vat.parse(pack.findKind(assets.vatId(id), .vat).?.payload);
    try std.testing.expectEqual(@as(u32, 20), v.vertex_count);
    try std.testing.expectEqual(@as(u32, 2), v.clip_count);
    try std.testing.expect(v.matches(try mesh.Mesh.parse(pack.findKind(id, .mesh).?.payload)));
}

test "a VAT does not match another mesh, or a tampered hash" {
    const a = std.testing.allocator;
    const e = try Env.init();
    defer e.deinit();
    const hero = try bakeHero(e, on);
    try std.testing.expectEqual(lib.Status.ok, hero.status);
    const p = try parseHero(hero);
    try std.testing.expect(p.v.matches(p.m));
    const hero_vat = try a.dupe(u8, p.vat_bytes);
    defer a.free(hero_vat);

    // The tube's mesh is a different skinned mesh.
    const tube = try fx.tubeGltf(a, .{});
    defer a.free(tube);
    try e.write("src/models/hero.gltf", tube);
    try e.write("src/models/hero.gltf.import.zon", ".{ .vat = true }");
    const other = try e.bake();
    try std.testing.expectEqual(lib.Status.ok, other.status);
    const op = try assets.Pack.parse(other.pack_bytes);
    const other_mesh = try mesh.Mesh.parse(op.findKind(assets.idOfPath(path), .mesh).?.payload);
    try std.testing.expect(!p.v.matches(other_mesh));
    const other_vat = try vat.Vat.parse(op.findKind(assets.vatId(assets.idOfPath(path)), .vat).?.payload);
    try std.testing.expect(other_vat.matches(other_mesh));
    try std.testing.expect(!other_vat.matches(p.m));

    // One flipped bit in the hash.
    const bad = try a.dupe(u8, hero_vat);
    defer a.free(bad);
    bad[56] ^= 1;
    try std.testing.expect(!(try vat.Vat.parse(bad)).matches(p.m));
}

test "the skinning rule: blended matrix, upper 3 x 3 for the normal, bind normal on degeneracy" {
    const id = a3.identity;
    // Joint 1 rotates 90 degrees about Z and moves by (1, 0, 0): x -> y.
    const rot: a3.Mat4 = .{ 0, 1, 0, 0, -1, 0, 0, 0, 0, 0, 1, 0, 1, 0, 0, 1 };
    const skin = [_]a3.Mat4{ id, rot };
    const v: vat_bake.Vtx = .{ .p = .{ 2, 0, 0 }, .n = .{ 1, 0, 0 }, .joints = .{ 0, 1, 0, 0 }, .w = .{ 0, 1, 0, 0 } };
    const r = vat_bake.skinVertex(&skin, v);
    try std.testing.expectApproxEqAbs(@as(f32, 1), r.p[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 2), r.p[1], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1), r.n[1], 1e-6);
    // Half and half: the matrices are summed, then applied; the normal is renormalised.
    const half = vat_bake.skinVertex(&skin, .{ .p = .{ 2, 0, 0 }, .n = .{ 1, 0, 0 }, .joints = .{ 0, 1, 0, 0 }, .w = .{ 0.5, 0.5, 0, 0 } });
    try std.testing.expectApproxEqAbs(@as(f32, 1.5), half.p[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1), half.p[1], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1), @sqrt(half.n[0] * half.n[0] + half.n[1] * half.n[1] + half.n[2] * half.n[2]), 1e-6);
    // Opposite normals cancel (the blended matrix collapses it): the bind normal is the fallback.
    const flip: a3.Mat4 = .{ -1, 0, 0, 0, 0, -1, 0, 0, 0, 0, -1, 0, 0, 0, 0, 1 };
    const deg = vat_bake.skinVertex(&.{ id, flip }, .{ .p = .{ 0, 0, 0 }, .n = .{ 0, 0, 1 }, .joints = .{ 0, 1, 0, 0 }, .w = .{ 0.5, 0.5, 0, 0 } });
    try std.testing.expectEqual([3]f32{ 0, 0, 1 }, deg.n);
}

const Tri = [9]u32;

/// Every triangle of primitive 0 as its three corner positions (the f32 bits), the corners sorted and the triangles sorted: the
/// geometry without the vertex and triangle order the optimiser picked.
fn triangleSet(a: std.mem.Allocator, m: mesh.Mesh) ![]Tri {
    const p = m.primitive(0);
    const ix = m.indexBytes(0);
    const vx = m.vertexBytes(0);
    const out = try a.alloc(Tri, p.index_count / 3);
    for (out, 0..) |*t, k| {
        var corners: [3][3]u32 = undefined;
        for (0..3) |c| {
            const i: usize = if (p.index32()) std.mem.readInt(u32, ix[(k * 3 + c) * 4 ..][0..4], .little) else std.mem.readInt(u16, ix[(k * 3 + c) * 2 ..][0..2], .little);
            for (0..3) |q| corners[c][q] = std.mem.readInt(u32, vx[i * mesh.format.vertex_stride + q * 4 ..][0..4], .little);
        }
        std.mem.sort([3]u32, &corners, {}, struct {
            fn less(_: void, x: [3]u32, y: [3]u32) bool {
                return std.mem.order(u32, &x, &y) == .lt;
            }
        }.less);
        t.* = @bitCast(corners);
    }
    std.mem.sort(Tri, out, {}, struct {
        fn less(_: void, x: Tri, y: Tri) bool {
            return std.mem.order(u32, &x, &y) == .lt;
        }
    }.less);
    return out;
}

test "flat merges the corners of a faceted model, marks its primitives and keeps the geometry and the VAT" {
    const a = std.testing.allocator;
    const e = try Env.init();
    defer e.deinit();
    const split = try parseHero(try bakeHero(e, on));
    const flat = try parseHero(try bakeHero(e, ".{ .vat = true, .vat_once = .{\"attack\"}, .flat = true }"));
    try std.testing.expectEqual(@as(u16, 2), split.m.version);
    try std.testing.expectEqual(@as(u16, 3), flat.m.version);
    const ps = split.m.primitive(0);
    const pf = flat.m.primitive(0);
    try std.testing.expect(!ps.flatNormals() and pf.flatNormals());
    try std.testing.expectEqual(ps.index_count, pf.index_count);
    try std.testing.expect(pf.vertex_count < ps.vertex_count);
    // Skin and colour are part of the merge key: the skin stream stays per vertex.
    try std.testing.expectEqual(@as(usize, pf.vertex_count) * 8, flat.m.skinVertexBytes(0).len);
    const ts = try triangleSet(a, split.m);
    defer a.free(ts);
    const tf = try triangleSet(a, flat.m);
    defer a.free(tf);
    try std.testing.expectEqualSlices(Tri, ts, tf);
    // The placeholders: +Y normal, +X tangent with sign +1, in every vertex.
    const v = flat.m.vertexBytes(0);
    for (0..pf.vertex_count) |i| {
        const o = i * mesh.format.vertex_stride;
        try std.testing.expectEqual(@as(i16, 32767), std.mem.readInt(i16, v[o + 14 ..][0..2], .little));
        try std.testing.expectEqual(@as(i16, 32767), std.mem.readInt(i16, v[o + 20 ..][0..2], .little));
        try std.testing.expectEqual(@as(i16, 32767), std.mem.readInt(i16, v[o + 26 ..][0..2], .little));
    }
    // The VAT is baked from the merged mesh: one texel per merged vertex per frame, bound to it by hash.
    try std.testing.expectEqual(pf.vertex_count, flat.v.vertex_count);
    try std.testing.expectEqual(split.v.frame_count, flat.v.frame_count);
    try std.testing.expectEqual(std.hash.XxHash3.hash(0, flat.m.bytes), flat.v.mesh_hash);
}

test "flat off bakes exactly as before, and flat bakes twice to the same bytes" {
    const a = std.testing.allocator;
    const e = try Env.init();
    defer e.deinit();
    const id = assets.idOfPath(path);
    const plain = try bakeHero(e, "");
    const plain_mesh = try a.dupe(u8, (try assets.Pack.parse(plain.pack_bytes)).findKind(id, .mesh).?.payload);
    defer a.free(plain_mesh);
    const off = try bakeHero(e, ".{ .flat = false }");
    try std.testing.expectEqualSlices(u8, plain_mesh, (try assets.Pack.parse(off.pack_bytes)).findKind(id, .mesh).?.payload);
    const one = try a.dupe(u8, (try assets.Pack.parse((try bakeHero(e, ".{ .flat = true }")).pack_bytes)).findKind(id, .mesh).?.payload);
    defer a.free(one);
    const two = (try assets.Pack.parse((try bakeHero(e, ".{ .flat = true }")).pack_bytes)).findKind(id, .mesh).?.payload;
    try std.testing.expectEqualSlices(u8, one, two);
    try std.testing.expect(!std.mem.eql(u8, plain_mesh, one));
}

fn casterIndex(m: mesh.Mesh, k: usize) u32 {
    const ix = m.casterIndexBytes(0);
    return if (m.primitive(0).index32()) std.mem.readInt(u32, ix[k * 4 ..][0..4], .little) else std.mem.readInt(u16, ix[k * 2 ..][0..2], .little);
}

const shadow_on = ".{ .vat = true, .vat_once = .{\"attack\"}, .shadow_ratio = 0.25 }";

test "shadow_ratio bakes a coarser caster list over the same vertices and leaves the rest of the mesh and the VAT alone" {
    const a = std.testing.allocator;
    const e = try Env.init();
    defer e.deinit();
    const full = try parseHero(try bakeHero(e, on));
    const cast = try parseHero(try bakeHero(e, shadow_on));
    try std.testing.expectEqual(@as(u16, 2), full.m.version);
    try std.testing.expectEqual(@as(u16, 4), cast.m.version);
    const pf = full.m.primitive(0);
    const pc = cast.m.primitive(0);
    // The full geometry is the same, byte for byte: vertices, skin stream and index list.
    try std.testing.expectEqual(pf.vertex_count, pc.vertex_count);
    try std.testing.expectEqualSlices(u8, full.m.vertexBytes(0), cast.m.vertexBytes(0));
    try std.testing.expectEqualSlices(u8, full.m.skinVertexBytes(0), cast.m.skinVertexBytes(0));
    try std.testing.expectEqualSlices(u8, full.m.indexBytes(0), cast.m.indexBytes(0));
    // The caster is a smaller triangle list that uses fewer of the vertices, merged by position.
    try std.testing.expect(pc.caster_index_count >= 3 and pc.caster_index_count % 3 == 0);
    try std.testing.expect(pc.caster_index_count <= pc.index_count);
    var used = try a.alloc(bool, pc.vertex_count);
    defer a.free(used);
    @memset(used, false);
    var unique: u32 = 0;
    var lo: [3]f32 = @splat(std.math.inf(f32));
    var hi: [3]f32 = @splat(-std.math.inf(f32));
    const vx = cast.m.vertexBytes(0);
    for (0..pc.caster_index_count) |k| {
        const i = casterIndex(cast.m, k);
        try std.testing.expect(i < pc.vertex_count);
        if (!used[i]) unique += 1;
        used[i] = true;
        for (0..3) |q| {
            const x: f32 = @bitCast(std.mem.readInt(u32, vx[i * mesh.format.vertex_stride + q * 4 ..][0..4], .little));
            lo[q] = @min(lo[q], x);
            hi[q] = @max(hi[q], x);
        }
    }
    try std.testing.expect(unique < pc.vertex_count / 2);
    // No two used vertices share a position (the merge picked one of each).
    for (0..pc.vertex_count) |i| if (used[i]) for (i + 1..pc.vertex_count) |j| if (used[j]) {
        try std.testing.expect(!std.mem.eql(u8, vx[i * mesh.format.vertex_stride ..][0..12], vx[j * mesh.format.vertex_stride ..][0..12]));
    };
    // The silhouette keeps its size: the caster spans most of the full mesh's box.
    for (0..3) |q| {
        const span = pf.aabb_max[q] - pf.aabb_min[q];
        if (hi[q] - lo[q] < 0.7 * span) std.debug.print("axis {d}: caster {d}..{d}, full {d}..{d}; {d} of {d} indices, {d} of {d} vertices\n", .{ q, lo[q], hi[q], pf.aabb_min[q], pf.aabb_max[q], pc.caster_index_count, pc.index_count, unique, pc.vertex_count });
        try std.testing.expect(hi[q] - lo[q] >= 0.7 * span);
    }
    // The VAT is baked per vertex of the mesh as before, bound to the new mesh by hash.
    try std.testing.expectEqual(full.v.vertex_count, cast.v.vertex_count);
    try std.testing.expectEqual(full.v.frame_count, cast.v.frame_count);
    try std.testing.expectEqualSlices(u8, full.v.texels(), cast.v.texels());
    try std.testing.expectEqual(std.hash.XxHash3.hash(0, cast.m.bytes), cast.v.mesh_hash);
    try std.testing.expect(cast.v.matches(cast.m));
}

test "shadow_ratio off bakes exactly as before, on bakes twice to the same bytes, and a bad ratio is an error" {
    const a = std.testing.allocator;
    const e = try Env.init();
    defer e.deinit();
    const id = assets.idOfPath(path);
    const plain = try bakeHero(e, "");
    const plain_mesh = try a.dupe(u8, (try assets.Pack.parse(plain.pack_bytes)).findKind(id, .mesh).?.payload);
    defer a.free(plain_mesh);
    const off = try bakeHero(e, ".{ .shadow_ratio = 0 }");
    try std.testing.expectEqualSlices(u8, plain_mesh, (try assets.Pack.parse(off.pack_bytes)).findKind(id, .mesh).?.payload);
    const one = try a.dupe(u8, (try assets.Pack.parse((try bakeHero(e, ".{ .shadow_ratio = 0.25 }")).pack_bytes)).findKind(id, .mesh).?.payload);
    defer a.free(one);
    const two = (try assets.Pack.parse((try bakeHero(e, ".{ .shadow_ratio = 0.25 }")).pack_bytes)).findKind(id, .mesh).?.payload;
    try std.testing.expectEqualSlices(u8, one, two);
    try std.testing.expect(!std.mem.eql(u8, plain_mesh, one));
    for ([_][]const u8{ ".{ .shadow_ratio = 1.5 }", ".{ .shadow_ratio = -0.1 }" }) |sidecar| {
        const r = try bakeHero(e, sidecar);
        try std.testing.expect(r.status != .ok);
        try std.testing.expect(has(r.err, "shadow_ratio must be 0 (off) to 1"));
    }
}

/// A flat n x n grid of quads (2 n^2 triangles) with a duplicated vertex row along the middle, as a texture or normal seam makes: the
/// two copies share a position. `skin` stripes the skin stream so the copies can differ.
fn gridCorners(a: std.mem.Allocator, n: usize, split_skin: bool) !struct { verts: []align(4) u8, skin: []u8, idx: []u32 } {
    const stride = mesh.format.vertex_stride;
    const row = n + 1;
    const count = row * row + row; // one extra row: the seam copy
    const verts = try a.alignedAlloc(u8, .@"4", count * stride);
    @memset(verts, 0);
    const skin = try a.alloc(u8, count * 8);
    @memset(skin, 0);
    for (0..row + 1) |y| for (0..row) |x| {
        const v = y * row + x;
        const gy = if (y > n / 2) y - 1 else y; // rows n/2 and n/2 + 1 are the same grid row
        const px: f32 = @floatFromInt(x);
        const py: f32 = @floatFromInt(gy);
        const pz: f32 = @sin(px * 0.3) * @cos(py * 0.3);
        for ([_]f32{ px, py, pz }, 0..) |c, k| std.mem.writeInt(u32, verts[v * stride + k * 4 ..][0..4], @bitCast(c), .little);
        skin[v * 8 + 4] = 255;
        if (split_skin and y > n / 2 and x % 2 == 0) skin[v * 8] = 1; // the copy below the seam binds to joint 1
    };
    var idx: std.ArrayList(u32) = .empty;
    for (0..n) |y| for (0..n) |x| {
        const yy = if (y >= n / 2) y + 1 else y; // upper rows use the copy below the seam
        const a0: u32 = @intCast(yy * row + x);
        const b0: u32 = a0 + 1;
        const c0: u32 = a0 + @as(u32, @intCast(row));
        const d0: u32 = c0 + 1;
        try idx.appendSlice(a, &.{ a0, b0, c0, b0, d0, c0 });
    };
    return .{ .verts = verts, .skin = skin, .idx = idx.items };
}

fn casterStats(list: mesh.write.Indices, vcount: usize, a: std.mem.Allocator) !struct { tris: usize, unique: usize } {
    const seen = try a.alloc(bool, vcount);
    @memset(seen, false);
    var unique: usize = 0;
    const n = switch (list) {
        inline else => |x| x.len,
    };
    for (0..n) |k| {
        const v: usize = switch (list) {
            inline else => |x| x[k],
        };
        try std.testing.expect(v < vcount);
        if (!seen[v]) unique += 1;
        seen[v] = true;
    }
    return .{ .tris = n / 3, .unique = unique };
}

test "the caster simplifier merges seam copies, keeps different skin weights apart and reaches the ratio" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const n = 24;
    const g = try gridCorners(a, n, false);
    const vcount = g.verts.len / mesh.format.vertex_stride;
    const full = try casterStats(.{ .u32 = g.idx }, vcount, a);
    const rigid = (try mesh_bake.casterIndices(a, g.idx, g.verts, vcount, g.skin, 8, 0.25, true)).?;
    const s = try casterStats(rigid, vcount, a);
    try std.testing.expect(s.tris <= full.tris / 3);
    try std.testing.expect(s.tris >= full.tris / 8);
    try std.testing.expect(s.unique < full.unique / 3);
    // ratio 1 only merges: the same triangles, fewer vertices.
    const merged = (try mesh_bake.casterIndices(a, g.idx, g.verts, vcount, g.skin, 8, 1.0, true)).?;
    const m = try casterStats(merged, vcount, a);
    try std.testing.expectEqual(full.tris, m.tris);
    try std.testing.expect(m.unique < full.unique);
    // A seam copy with another skin weight set is not the same vertex: more survive than with one skin.
    const g2 = try gridCorners(a, n, true);
    const merged2 = (try mesh_bake.casterIndices(a, g2.idx, g2.verts, vcount, g2.skin, 8, 1.0, true)).?;
    const m2 = try casterStats(merged2, vcount, a);
    try std.testing.expect(m2.unique > m.unique);
    // Same input, same list.
    const again = (try mesh_bake.casterIndices(a, g.idx, g.verts, vcount, g.skin, 8, 0.25, true)).?;
    try std.testing.expectEqualSlices(u16, rigid.u16, again.u16);
    // A mesh the merge and the simplifier cannot shrink has no caster list.
    const quad_idx = [_]u32{ 0, 1, 2 };
    try std.testing.expectEqual(@as(?mesh.write.Indices, null), try mesh_bake.casterIndices(a, &quad_idx, g.verts, vcount, g.skin, 8, 0.25, true));
}
