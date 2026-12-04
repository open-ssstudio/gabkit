//! The skin and animation bake end to end on generated glTF (`fixture_gltf.zig`): glTF in, GKMS and GKAN out of the pack, the
//! baked clips sampled through ozz and compared with the poses the glTF channels define, and the failure cases of the baker.

const std = @import("std");
const gabkit = @import("gabkit");
const assets = @import("gk_assets");
const lib = @import("lib.zig");
const fx = @import("fixture_gltf.zig");
const o = @import("ozz_offline");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const gkan = gabkit.gkan;
const mesh = gabkit.mesh;

const eps: f32 = 3e-3;

pub const Baked = struct {
    pack_bytes: []align(assets.alignment) u8,
    status: lib.Status,
    err: []const u8,
    out: []const u8,
};

pub const Env = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    base: []const u8,

    pub fn init() !*Env {
        const e = try std.testing.allocator.create(Env);
        e.tmp = std.testing.tmpDir(.{ .iterate = true });
        e.arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        e.base = try e.tmp.dir.realPathFileAlloc(std.testing.io, ".", e.arena.allocator());
        return e;
    }

    pub fn deinit(e: *Env) void {
        e.tmp.cleanup();
        e.arena.deinit();
        std.testing.allocator.destroy(e);
    }

    pub fn write(e: *Env, rel: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(rel)) |d| try e.tmp.dir.createDirPath(std.testing.io, d);
        try e.tmp.dir.writeFile(std.testing.io, .{ .sub_path = rel, .data = data });
    }

    pub fn path(e: *Env, rel: []const u8) []const u8 {
        return std.fs.path.join(e.arena.allocator(), &.{ e.base, rel }) catch @panic("oom");
    }

    /// Bakes `src/` (cleaning `out/` and `cache/` first so every run bakes).
    pub fn bake(e: *Env) !Baked {
        return e.bakeWith(false, true);
    }

    pub fn bakeWith(e: *Env, embed_mesh_images: bool, clear: bool) !Baked {
        const a = e.arena.allocator();
        if (clear) {
            e.tmp.dir.deleteTree(std.testing.io, "out") catch {};
            e.tmp.dir.deleteTree(std.testing.io, "cache") catch {};
        }
        var out: Io.Writer.Allocating = .init(a);
        var err: Io.Writer.Allocating = .init(a);
        const outcome = try lib.run(std.testing.allocator, std.testing.io, .{
            .source = e.path("src"),
            .out = e.path("out"),
            .cache = e.path("cache"),
            .identity = .{ 1, 2 },
            .embed_mesh_images = embed_mesh_images,
        }, &out.writer, &err.writer);
        var pack: []align(assets.alignment) u8 = &.{};
        if (outcome.status == .ok) {
            const file = try e.tmp.dir.readFileAlloc(std.testing.io, "out/main.gkpack", a, .limited(1 << 28));
            pack = try a.alignedAlloc(u8, .fromByteUnits(assets.alignment), file.len);
            @memcpy(pack, file);
        }
        return .{ .pack_bytes = pack, .status = outcome.status, .err = err.written(), .out = out.written() };
    }
};

pub fn has(text: []const u8, needle: []const u8) bool {
    return std.mem.find(u8, text, needle) != null;
}

const Parsed = struct { m: mesh.Mesh, g: gkan.Gkan };

fn parsePack(bytes: []align(assets.alignment) u8, path: []const u8) !Parsed {
    const pack = try assets.Pack.parse(bytes);
    try pack.verify();
    const id = assets.idOfPath(path);
    const me = pack.findKind(id, .mesh) orelse return error.NoMesh;
    const an = pack.findKind(assets.anim3dId(id), .anim3d) orelse return error.NoAnim3d;
    return .{ .m = try mesh.Mesh.parse(me.payload), .g = try gkan.Gkan.parse(an.payload) };
}

const all_clips: fx.Options = .{ .step_clip = true, .spline_clip = true, .pose_clip = true };

/// Samples clip `name` of skeleton 0 at `seconds` and returns the model matrices of the joints.
fn sample(g: gkan.Gkan, name: []const u8, seconds: f32) ![3][16]f32 {
    const ai = g.findAnimation(0, name) orelse return error.NoClip;
    const an = g.animation(ai);
    var out: [3][16]f32 = undefined;
    var joints: c_int = 0;
    const sk = g.skeleton(0);
    const r = o.gk_ozzo_sample_model(sk.payload.ptr, sk.payload.len, an.payload.ptr, an.payload.len, std.math.clamp(seconds / an.duration, 0, 1), &out[0], 3, &joints);
    try std.testing.expectEqual(@as(c_int, 0), r);
    try std.testing.expectEqual(@as(c_int, 3), joints);
    return out;
}

fn expectTip(g: gkan.Gkan, name: []const u8, t: f32, want: [3]f32) !void {
    const m = try sample(g, name, t);
    for (want, m[2][12..15]) |w, got| try std.testing.expectApproxEqAbs(w, got, eps);
}

test "a skinned glTF bakes to a skinned mesh and a skeleton container" {
    const e = try Env.init();
    defer e.deinit();
    const text = try fx.tubeGltf(std.testing.allocator, all_clips);
    defer std.testing.allocator.free(text);
    try e.write("src/models/tube.gltf", text);
    const r = try e.bake();
    try std.testing.expectEqual(lib.Status.ok, r.status);
    const p = try parsePack(r.pack_bytes, "models/tube.gltf");

    // The mesh: version 2, one skin of three joints, one skinned primitive of 20 vertices.
    try std.testing.expectEqual(@as(u16, 2), p.m.version);
    try std.testing.expectEqual(@as(u32, 1), p.m.skin_count);
    const sk = p.m.skin(0);
    try std.testing.expectEqual(@as(u32, 3), sk.joint_count);
    try std.testing.expect(!sk.wide);
    try std.testing.expectEqualStrings("mid", p.m.skinJoint(0, 1).name);
    const prim = p.m.primitive(0);
    try std.testing.expect(prim.skin != null and prim.skin.? == 0);
    try std.testing.expectEqual(@as(u32, 20), prim.vertex_count);
    try std.testing.expectEqual(@as(usize, 20 * 8), p.m.skinVertexBytes(0).len);
    // The node that carries the mesh names the skin.
    var skinned_nodes: u32 = 0;
    for (0..p.m.node_count) |i| if (p.m.node(@intCast(i)).skin != null) {
        skinned_nodes += 1;
    };
    try std.testing.expectEqual(@as(u32, 1), skinned_nodes);
    // The inverse bind of the mid joint is a translation by -1 in Y.
    try std.testing.expectApproxEqAbs(@as(f32, -1), p.m.skinJoint(0, 1).ibm[13], 1e-6);

    // The container: one skeleton, five clips, durations from the glTF key times.
    try std.testing.expectEqual(@as(u32, 1), p.g.skeleton_count);
    const s = p.g.skeleton(0);
    try std.testing.expectEqualStrings("tube", s.name);
    try std.testing.expectEqual(sk.hash, s.skin_hash);
    try std.testing.expectEqual(@as(u32, 3), s.joint_count);
    try std.testing.expectEqual(@as(u32, 5), s.animation_count);
    for (0..3) |j| try std.testing.expectEqual(@as(u16, @intCast(j)), p.g.skinJoint(0, @intCast(j)));
    const durations = [_]struct { name: []const u8, d: f32 }{
        .{ .name = "idle", .d = 2 },   .{ .name = "wave", .d = 1.5 },        .{ .name = "stepper", .d = 2 },
        .{ .name = "spline", .d = 1 }, .{ .name = "pose", .d = 1.0 / 30.0 },
    };
    for (durations) |d| {
        const an = p.g.animation(p.g.findAnimation(0, d.name).?);
        try std.testing.expectApproxEqAbs(d.d, an.duration, 1e-6);
        try std.testing.expect(!an.additive);
    }
    // Warnings for the resampled channels are reported.
    try std.testing.expect(has(r.err, "STEP channels are baked with an extra key"));
    try std.testing.expect(has(r.err, "CUBICSPLINE channels are resampled at 30 Hz"));
}

test "embedded glTF images require opt-in and become texture pack entries" {
    const e = try Env.init();
    defer e.deinit();
    const text = try fx.tubeGltf(std.testing.allocator, .{ .embedded_image = true });
    defer std.testing.allocator.free(text);
    try e.write("src/models/tube.gltf", text);

    const rejected = try e.bake();
    try std.testing.expectEqual(lib.Status.errors, rejected.status);
    const diagnostic = "embedded texture images are not supported; export the textures as separate PNG or JPEG files";
    try std.testing.expect(has(rejected.err, diagnostic));
    try std.testing.expect(has(rejected.err, "material 'checker'"));

    const accepted = try e.bakeWith(true, true);
    try std.testing.expectEqual(lib.Status.ok, accepted.status);
    const pack = try assets.Pack.parse(accepted.pack_bytes);
    try pack.verify();
    const id = assets.idOfPath("models/tube.gltf");
    const baked_mesh = try mesh.Mesh.parse(pack.findKind(id, .mesh).?.payload);
    try std.testing.expectEqual(@as(u32, 1), baked_mesh.image_count);
    const image_uri = baked_mesh.image(0).uri;
    try std.testing.expectEqualStrings("models/tube.gltf#embedded-image-0", image_uri);
    const texture_entry = pack.findKind(assets.idOfPath(image_uri), .texture) orelse return error.MissingEmbeddedTexture;
    const texture = try assets.texture.parse(texture_entry.payload);
    try std.testing.expectEqual(assets.texture.Format.png, texture.header.format);
    try std.testing.expectEqual(@as(u16, 1), texture.header.width);
    try std.testing.expectEqual(@as(u16, 1), texture.header.height);
    try std.testing.expect(texture.image.len > 32);

    // The flag is part of the mesh cache key; disabling it against this warm cache must not reuse the opted-in object.
    const rejected_warm = try e.bakeWith(false, false);
    try std.testing.expectEqual(lib.Status.errors, rejected_warm.status);
    try std.testing.expect(has(rejected_warm.err, diagnostic));
}

test "unused embedded glTF images do not change the default mesh bake" {
    const e = try Env.init();
    defer e.deinit();
    const text = try fx.tubeGltf(std.testing.allocator, .{ .unused_embedded_image = true });
    defer std.testing.allocator.free(text);
    try e.write("src/models/tube.gltf", text);
    const baked = try e.bake();
    try std.testing.expectEqual(lib.Status.ok, baked.status);
    const pack = try assets.Pack.parse(baked.pack_bytes);
    try pack.verify();
    try std.testing.expect(pack.findKind(assets.idOfPath("models/tube.gltf"), .mesh) != null);
}

test "baked clips sample to the poses the glTF channels define" {
    const e = try Env.init();
    defer e.deinit();
    const text = try fx.tubeGltf(std.testing.allocator, all_clips);
    defer std.testing.allocator.free(text);
    try e.write("src/models/tube.gltf", text);
    const r = try e.bake();
    const p = try parsePack(r.pack_bytes, "models/tube.gltf");
    const g = p.g;
    const rad = std.math.degreesToRadians;
    const s10 = @sin(rad(10.0));
    const c10 = @cos(rad(10.0));
    // idle: the mid joint leans 10 degrees at t=1 (the tip joint's own rotation does not move its origin).
    try expectTip(g, "idle", 0, .{ 0, 2, 0 });
    try expectTip(g, "idle", 1, .{ -s10, 1 + c10, 0 });
    try expectTip(g, "idle", 0.5, .{ -@sin(rad(5.0)), 1 + @cos(rad(5.0)), 0 });
    try expectTip(g, "idle", 2, .{ 0, 2, 0 });
    // wave: the base bobs by 0.1 and the mid joint leans 20 degrees at t=0.5.
    try expectTip(g, "wave", 0.5, .{ -@sin(rad(20.0)), 0.1 + 1 + @cos(rad(20.0)), 0 });
    try expectTip(g, "wave", 1.5, .{ 0, 2, 0 });
    // The tip's own rotation shows in its axes: 40 degrees at t=0.5 on top of the mid joint's 20.
    const m = try sample(g, "wave", 0.5);
    try std.testing.expectApproxEqAbs(@cos(rad(60.0)), m[2][0], eps);
    try std.testing.expectApproxEqAbs(@sin(rad(60.0)), m[2][1], eps);
    // STEP: the tip's rotation holds 0 until t=1, then 30 degrees until t=2 (a key sits just before the jump).
    var q = try sample(g, "stepper", 0.99);
    try std.testing.expectApproxEqAbs(@as(f32, 1), q[2][0], eps);
    q = try sample(g, "stepper", 1.01);
    try std.testing.expectApproxEqAbs(@cos(rad(30.0)), q[2][0], eps);
    q = try sample(g, "stepper", 1.9);
    try std.testing.expectApproxEqAbs(@cos(rad(30.0)), q[2][0], eps);
    // CUBICSPLINE with zero tangents: halfway is the midpoint of the two rotations, 30 degrees.
    try expectTip(g, "spline", 0.5, .{ -@sin(rad(30.0)), 1 + @cos(rad(30.0)), 0 });
    try expectTip(g, "spline", 1, .{ -@sin(rad(60.0)), 1 + @cos(rad(60.0)), 0 });
    // A one-key clip is a still pose.
    try expectTip(g, "pose", 0, .{ -@sin(rad(45.0)), 1 + @cos(rad(45.0)), 0 });
}

test "the optimiser keeps poses within its tolerance and shrinks resampled clips; additive and rate are settings" {
    const e = try Env.init();
    defer e.deinit();
    const text = try fx.tubeGltf(std.testing.allocator, all_clips);
    defer std.testing.allocator.free(text);
    try e.write("src/models/tube.gltf", text);
    const on = try e.bake();
    const p_on = try parsePack(on.pack_bytes, "models/tube.gltf");

    try e.write("src/models/tube.gltf.import.zon", ".{ .anim_optimize = false, .anim_additive = .{\"wave\"} }");
    const off = try e.bake();
    try std.testing.expectEqual(lib.Status.ok, off.status);
    const p_off = try parsePack(off.pack_bytes, "models/tube.gltf");
    const spline_on = p_on.g.animation(p_on.g.findAnimation(0, "spline").?).payload.len;
    const spline_off = p_off.g.animation(p_off.g.findAnimation(0, "spline").?).payload.len;
    try std.testing.expect(spline_on < spline_off);
    // The optimised spline still matches the unoptimised one at several times.
    for ([_]f32{ 0, 0.1, 0.33, 0.5, 0.77, 1 }) |t| {
        const a = try sample(p_on.g, "spline", t);
        const b = try sample(p_off.g, "spline", t);
        for (a[2][12..15], b[2][12..15]) |x, y| try std.testing.expectApproxEqAbs(y, x, 2e-3);
    }
    // `wave` was baked additive: the flag is set and its first key is the identity delta.
    try std.testing.expect(p_off.g.animation(p_off.g.findAnimation(0, "wave").?).additive);
    try std.testing.expect(!p_off.g.animation(p_off.g.findAnimation(0, "idle").?).additive);
    const wave_t0 = try sample(p_off.g, "wave", 0);
    try std.testing.expectApproxEqAbs(@as(f32, 0), wave_t0[2][12], eps); // base translation delta 0 at t=0, rotation identity
}

test "a skin of more than 256 joints bakes with 16-bit joints, and 1025 joints is an error" {
    const e = try Env.init();
    defer e.deinit();
    const text = try fx.chainGltf(std.testing.allocator, 300);
    defer std.testing.allocator.free(text);
    try e.write("src/models/chain.gltf", text);
    const r = try e.bake();
    try std.testing.expectEqual(lib.Status.ok, r.status);
    const p = try parsePack(r.pack_bytes, "models/chain.gltf");
    try std.testing.expect(p.m.skin(0).wide);
    try std.testing.expectEqual(@as(u32, 300), p.m.skin(0).joint_count);
    try std.testing.expectEqual(@as(usize, 3 * 16), p.m.skinVertexBytes(0).len);
    try std.testing.expectEqual(@as(u32, 300), p.g.skeleton(0).joint_count);
    try std.testing.expectEqual(@as(u32, 0), p.g.skeleton(0).animation_count);
    // Weights of the first vertex: joints 299 and 298 at 3/4 and 1/4 of 65535 (largest remainder gives the odd unit to the first).
    const sv = p.m.skinVertexBytes(0);
    try std.testing.expectEqual(@as(u16, 299), std.mem.readInt(u16, sv[0..2], .little));
    try std.testing.expectEqual(@as(u16, 298), std.mem.readInt(u16, sv[2..4], .little));
    const w0 = std.mem.readInt(u16, sv[8..10], .little);
    const w1 = std.mem.readInt(u16, sv[10..12], .little);
    try std.testing.expectEqual(@as(u32, 65535), @as(u32, w0) + w1);
    try std.testing.expect(w0 == 49151 or w0 == 49152);

    const too_many = try fx.chainGltf(std.testing.allocator, 1025);
    defer std.testing.allocator.free(too_many);
    try e.write("src/models/chain.gltf", too_many);
    const bad = try e.bake();
    try std.testing.expect(bad.status != .ok);
    try std.testing.expect(has(bad.err, "has 1025 joints; the limit is 1024"));
}

pub fn mutate(a: Allocator, text: []const u8, from: []const u8, to: []const u8) ![]u8 {
    try std.testing.expect(has(text, from));
    return std.mem.replaceOwned(u8, a, text, from, to);
}

test "malformed skins and clips are refused or reported" {
    const e = try Env.init();
    defer e.deinit();
    const a = std.testing.allocator;
    const text = try fx.tubeGltf(a, .{});
    defer a.free(text);

    const Case = struct { from: []const u8, to: []const u8, expect: []const u8 };
    const cases = [_]Case{
        // The primitive loses its joints.
        .{ .from = "\"JOINTS_0\":2,", .to = "", .expect = "is skinned but has no JOINTS_0 and WEIGHTS_0" },
        // A vertex uses joint 2 but the skin lists only two joints (and no inverse binds).
        .{ .from = "\"joints\":[1,2,3],\"inverseBindMatrices\":5", .to = "\"joints\":[1,2]", .expect = "uses joint 2, but the skin has 2 joints" },
        // A joint listed twice.
        .{ .from = "\"joints\":[1,2,3]", .to = "\"joints\":[1,2,2]", .expect = "lists joint 'mid' twice" },
        // A joint outside the scene.
        .{ .from = "\"scenes\":[{\"nodes\":[0,1]}]", .to = "\"scenes\":[{\"nodes\":[0]}]", .expect = "is not part of the exported scene" },
    };
    for (cases) |cs| {
        const bad = try mutate(a, text, cs.from, cs.to);
        defer a.free(bad);
        try e.write("src/models/tube.gltf", bad);
        const r = try e.bake();
        try std.testing.expect(r.status != .ok);
        try std.testing.expect(has(r.err, cs.expect));
    }
    {
        // Used skinned and unskinned: a second node with the mesh and no skin, listed in the scene.
        var bad = try mutate(a, text, "{\"name\":\"tip\",\"translation\":[0,1,0]}],", "{\"name\":\"tip\",\"translation\":[0,1,0]},{\"name\":\"plain\",\"mesh\":0}],");
        defer a.free(bad);
        const bad2 = try mutate(a, bad, "\"scenes\":[{\"nodes\":[0,1]}]", "\"scenes\":[{\"nodes\":[0,1,4]}]");
        a.free(bad);
        bad = bad2;
        try e.write("src/models/tube.gltf", bad);
        const r = try e.bake();
        try std.testing.expect(r.status != .ok);
        try std.testing.expect(has(r.err, "both skinned and unskinned nodes"));
    }
    {
        // Two clips with one name: the second is renamed, with a warning.
        const dup = try mutate(a, text, "\"name\":\"wave\"", "\"name\":\"idle\"");
        defer a.free(dup);
        try e.write("src/models/tube.gltf", dup);
        const r = try e.bake();
        try std.testing.expectEqual(lib.Status.ok, r.status);
        try std.testing.expect(has(r.err, "shares the name 'idle'"));
        const p = try parsePack(r.pack_bytes, "models/tube.gltf");
        try std.testing.expect(p.g.findAnimation(0, "idle") != null);
        try std.testing.expect(p.g.findAnimation(0, "idle#1") != null);
    }
}

test "a CUBICSPLINE channel too long to resample is an error" {
    const e = try Env.init();
    defer e.deinit();
    // 20,000 s at the default 30 Hz is 600,000 samples (fine); at 1000 Hz it is 20 million, over the 2^24 limit.
    const text = try fx.tubeGltf(std.testing.allocator, .{ .spline_clip = true, .spline_seconds = 20000 });
    defer std.testing.allocator.free(text);
    try e.write("src/models/tube.gltf", text);
    const ok = try e.bake();
    try std.testing.expectEqual(lib.Status.ok, ok.status);
    try e.write("src/models/tube.gltf.import.zon", ".{ .anim_rate = 1000 }");
    const bad = try e.bake();
    try std.testing.expect(bad.status != .ok);
    try std.testing.expect(has(bad.err, "needs more than 16777216 samples"));
}

test "an additive name that matches no animation is reported" {
    const e = try Env.init();
    defer e.deinit();
    const text = try fx.tubeGltf(std.testing.allocator, .{});
    defer std.testing.allocator.free(text);
    try e.write("src/models/tube.gltf", text);
    try e.write("src/models/tube.gltf.import.zon", ".{ .anim_additive = .{\"wvae\"} }");
    const r = try e.bake();
    try std.testing.expectEqual(lib.Status.ok, r.status);
    try std.testing.expect(has(r.err, "anim_additive names 'wvae'"));
}

test "a static glTF still bakes as version 1 and gets no animation entry" {
    const e = try Env.init();
    defer e.deinit();
    const a = std.testing.allocator;
    // The tube without its skin: drop the skin reference, the skin and the joint attributes.
    const text = try fx.tubeGltf(a, .{});
    defer a.free(text);
    var t = try mutate(a, text, ",\"skin\":0}", "}");
    defer a.free(t);
    const t2 = try mutate(a, t, ",\"JOINTS_0\":2,\"WEIGHTS_0\":3", "");
    a.free(t);
    t = t2;
    try e.write("src/models/tube.gltf", t);
    const r = try e.bake();
    try std.testing.expectEqual(lib.Status.ok, r.status);
    const pack = try assets.Pack.parse(r.pack_bytes);
    const id = assets.idOfPath("models/tube.gltf");
    const me = pack.findKind(id, .mesh).?;
    try std.testing.expect(pack.findKind(assets.anim3dId(id), .anim3d) == null);
    const m = try mesh.Mesh.parse(me.payload);
    try std.testing.expectEqual(@as(u16, 1), m.version);
    // The old warning still names what was dropped: animations without a skin.
    try std.testing.expect(has(r.err, "animations are ignored (2 in the file)"));
}

test "flat is ignored, with one warning, on a primitive whose material has a normal map" {
    const e = try Env.init();
    defer e.deinit();
    const id = assets.idOfPath("models/tube.gltf");
    try e.write("src/models/tube.gltf.import.zon", ".{ .flat = true }");

    // A normal map needs the tangent frame: the primitive stays smooth, in a version 2 mesh with no flat flag.
    const mapped = try fx.tubeGltf(std.testing.allocator, .{ .embedded_image = true, .normal_map = true });
    defer std.testing.allocator.free(mapped);
    try e.write("src/models/tube.gltf", mapped);
    const r = try e.bakeWith(true, true);
    try std.testing.expectEqual(lib.Status.ok, r.status);
    try std.testing.expect(has(r.err, "flat is ignored on primitives whose material has a normal map"));
    const pack = try assets.Pack.parse(r.pack_bytes);
    const kept = try mesh.Mesh.parse(pack.findKind(id, .mesh).?.payload);
    try std.testing.expectEqual(@as(u16, 2), kept.version);
    try std.testing.expect(!kept.primitive(0).flatNormals());
    // Its bytes are those of the same file baked without the setting.
    try e.write("src/models/tube.gltf.import.zon", ".{}");
    const plain = try e.bakeWith(true, true);
    try std.testing.expectEqualSlices(u8, pack.findKind(id, .mesh).?.payload, (try assets.Pack.parse(plain.pack_bytes)).findKind(id, .mesh).?.payload);

    // The same material without the normal map is flat: no warning, version 3.
    const unmapped = try fx.tubeGltf(std.testing.allocator, .{ .embedded_image = true });
    defer std.testing.allocator.free(unmapped);
    try e.write("src/models/tube.gltf", unmapped);
    try e.write("src/models/tube.gltf.import.zon", ".{ .flat = true }");
    const flat = try e.bakeWith(true, true);
    try std.testing.expectEqual(lib.Status.ok, flat.status);
    try std.testing.expect(!has(flat.err, "flat is ignored"));
    const m = try mesh.Mesh.parse((try assets.Pack.parse(flat.pack_bytes)).findKind(id, .mesh).?.payload);
    try std.testing.expectEqual(@as(u16, 3), m.version);
    try std.testing.expect(m.primitive(0).flatNormals());
}
