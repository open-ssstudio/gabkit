//! The vertex-animation texture bake (docs/formats/vat.md): every vertex of the baked skin, in every frame of the chosen
//! clips, skinned on the CPU exactly the way the GPU will skin it, quantised into one RGBA16 atlas and written as a `GKVT` blob.
//!
//! Sampling goes through the phase-1 runtime (`gk_anim3d`: the same ozz evaluation a game runs), so the texture shows what
//! `Instance.evaluate` produces. The bake is a pure function of the mesh, the container and the settings. It runs the
//! animation twice (first for the exact bounds, then to quantise over them) instead of keeping every frame in memory.
//!
//! What a crowd unit draws is the skinned primitives of `vat_skin` and the rigid ones under its joints: a static primitive
//! whose node descends from a joint of the skin (a weapon or a helmet on a bone node) is baked as if fully weighted to that
//! joint, its world-space positions per frame. Any other primitive is not in the VAT, so a crowd unit does not draw it (the
//! baker warns, listing them).

const std = @import("std");
const gabkit = @import("gabkit");
const a3 = @import("gk_anim3d");
const settings = @import("settings.zig");
const kinds = @import("kinds.zig");
const anim_bake = @import("anim_bake.zig");
const Allocator = std.mem.Allocator;

const mesh = gabkit.mesh;
const vat = mesh.vat;
const fmt_ = mesh.format;
const Mat4 = a3.Mat4;

/// The setting ranges, checked before the mesh is baked so a bad sidecar fails fast.
pub fn checkSettings(c: *kinds.Context, s: settings.Mesh) kinds.Error!void {
    if (s.vat_fps < 1 or s.vat_fps > 240) return c.fail("vat_fps must be 1 to 240, not {d}", .{s.vat_fps});
    if (s.vat_max_size < vat.min_max_size or s.vat_max_size > vat.max_texture_side) {
        return c.fail("vat_max_size must be {d} to {d}, not {d}", .{ vat.min_max_size, vat.max_texture_side, s.vat_max_size });
    }
}

/// One vertex as the GPU skins it: bind position and normal, four joints and four weights summing to 1.
pub const Vtx = struct {
    p: [3]f32,
    n: [3]f32,
    joints: [4]u16,
    w: [4]f32,
    /// A rigid vertex (a static primitive on a joint's node, `p` and `n` already in that joint's node space): the skeleton
    /// joint whose model matrix places it, instead of the skin matrices.
    rigid: ?u16 = null,
};

pub const Skinned = struct { p: [3]f32, n: [3]f32 };

/// The skinning rule the VAT and the GPU share (docs/formats/vat.md "Skinning rule"): the weighted sum of the joint matrices
/// `M = sum w_i * skin[j_i]`, `position = M * (p, 1)` (the upper 3 x 4 only) and `normal = normalize(mat3(M) * n)`. That is the
/// upper 3 x 3 of the blended matrix, not an inverse transpose; a degenerate result falls back to the bind normal.
pub fn skinVertex(skin: []const Mat4, v: Vtx) Skinned {
    var m: [16]f32 = @splat(0);
    for (v.joints, v.w) |j, w| {
        if (w == 0) continue;
        const sm = skin[j];
        for (0..16) |k| m[k] += w * sm[k];
    }
    return place(m, v.p, v.n);
}

/// A vertex as the VAT stores it: skinned, or for a rigid one placed by its joint's model matrix (`model` is the skeleton's).
pub fn poseVertex(skin: []const Mat4, model: []const Mat4, v: Vtx) Skinned {
    if (v.rigid) |j| return place(model[j], v.p, v.n);
    return skinVertex(skin, v);
}

fn place(m: Mat4, p: [3]f32, n: [3]f32) Skinned {
    const pos: [3]f32 = .{
        m[0] * p[0] + m[4] * p[1] + m[8] * p[2] + m[12],
        m[1] * p[0] + m[5] * p[1] + m[9] * p[2] + m[13],
        m[2] * p[0] + m[6] * p[1] + m[10] * p[2] + m[14],
    };
    const nn: [3]f32 = .{
        m[0] * n[0] + m[4] * n[1] + m[8] * n[2],
        m[1] * n[0] + m[5] * n[1] + m[9] * n[2],
        m[2] * n[0] + m[6] * n[1] + m[10] * n[2],
    };
    const len = @sqrt(nn[0] * nn[0] + nn[1] * nn[1] + nn[2] * nn[2]);
    if (!std.math.isFinite(len) or !(len > 1e-12)) return .{ .p = pos, .n = n };
    return .{ .p = pos, .n = .{ nn[0] / len, nn[1] / len, nn[2] / len } };
}

/// A node's local matrix: translation * rotation * scale, column-major.
fn localMatrix(n: mesh.Node) Mat4 {
    const x = n.rotation[0];
    const y = n.rotation[1];
    const z = n.rotation[2];
    const w = n.rotation[3];
    const r = [3][3]f32{
        .{ 1 - 2 * (y * y + z * z), 2 * (x * y - z * w), 2 * (x * z + y * w) },
        .{ 2 * (x * y + z * w), 1 - 2 * (x * x + z * z), 2 * (y * z - x * w) },
        .{ 2 * (x * z - y * w), 2 * (y * z + x * w), 1 - 2 * (x * x + y * y) },
    };
    var m: Mat4 = undefined;
    for (0..3) |col| {
        for (0..3) |row| m[col * 4 + row] = r[row][col] * n.scale[col];
        m[col * 4 + 3] = 0;
        m[12 + col] = n.translation[col];
    }
    m[15] = 1;
    return m;
}

/// How a primitive that the skin does not deform is carried by a joint: the joint's skeleton index and the transform from the
/// primitive's node to the joint's node (the product of the local matrices between them; the animation moves the joint, the
/// ones below it are fixed).
const Rigid = struct { joint: u16, local: Mat4 };

fn i16At(b: []const u8, off: usize) i16 {
    return std.mem.readInt(i16, b[off..][0..2], .little);
}

fn f32At(b: []const u8, off: usize) f32 {
    return @bitCast(std.mem.readInt(u32, b[off..][0..4], .little));
}

/// The decoded vertices of one primitive, appended to `out`: the position and snorm16 normal of the GKMS vertex and the
/// skin vertex's joints and weights (normalised by 255 or 65535).
fn gatherPrimitive(a: Allocator, out: *std.ArrayList(Vtx), m: mesh.Mesh, pi: u32, rigid: ?Rigid) Allocator.Error!void {
    const p = m.primitive(pi);
    const sk = if (p.skin) |si| m.skin(si) else null;
    const verts = m.vertexBytes(pi);
    const skin_verts = if (sk != null) m.skinVertexBytes(pi) else verts[0..0];
    const stride = if (sk) |k| k.vertexStride() else 0;
    const wsum: f32 = if (sk) |k| (if (k.wide) @floatFromInt(fmt_.skin_weight_sum_wide) else @floatFromInt(fmt_.skin_weight_sum_narrow)) else 1;
    var i: usize = 0;
    while (i < p.vertex_count) : (i += 1) {
        const v = verts[i * fmt_.vertex_stride ..][0..fmt_.vertex_stride];
        const sv = skin_verts[i * stride ..][0..stride];
        var out_v: Vtx = undefined;
        out_v.p = .{ f32At(v, fmt_.vertex_position_offset), f32At(v, fmt_.vertex_position_offset + 4), f32At(v, fmt_.vertex_position_offset + 8) };
        var n: [3]f32 = undefined;
        for (0..3) |k| n[k] = @max(-1, @as(f32, @floatFromInt(i16At(v, fmt_.vertex_normal_offset + k * 2))) / 32767);
        const nl = @sqrt(n[0] * n[0] + n[1] * n[1] + n[2] * n[2]);
        out_v.n = if (nl > 1e-6) .{ n[0] / nl, n[1] / nl, n[2] / nl } else .{ 0, 0, 1 };
        out_v.rigid = null;
        if (sk) |k| {
            for (0..fmt_.skin_influences) |q| {
                if (k.wide) {
                    out_v.joints[q] = std.mem.readInt(u16, sv[q * 2 ..][0..2], .little);
                    out_v.w[q] = @as(f32, @floatFromInt(std.mem.readInt(u16, sv[8 + q * 2 ..][0..2], .little))) / wsum;
                } else {
                    out_v.joints[q] = sv[q];
                    out_v.w[q] = @as(f32, @floatFromInt(sv[4 + q])) / wsum;
                }
            }
        } else {
            // Fully weighted to the joint: the primitive's node space is brought into the joint's node space once, here.
            const r = rigid.?;
            const placed = place(r.local, out_v.p, out_v.n);
            out_v.p = placed.p;
            out_v.n = placed.n;
            out_v.joints = .{ 0, 0, 0, 0 };
            out_v.w = .{ 1, 0, 0, 0 };
            out_v.rigid = r.joint;
        }
        try out.append(a, out_v);
    }
}

/// The joint of `skin` that carries node `node` (the node itself, else the nearest ancestor that is one of its joints), and
/// the transform from `node` to that joint's node; null when no joint of the skin is on the way up to the root.
fn rigidOf(m: mesh.Mesh, skin: u32, skin_to_joint: []const u16, node: u32) ?Rigid {
    const joints = m.skin(skin).joint_count;
    var local: Mat4 = a3.identity;
    var cur = node;
    while (true) {
        var j: u32 = 0;
        while (j < joints) : (j += 1) {
            if (m.skinJoint(skin, j).node == cur) return .{ .joint = skin_to_joint[j], .local = local };
        }
        const n = m.node(cur);
        const parent = n.parent orelse return null;
        local = a3.mul(localMatrix(n), local);
        cur = parent;
    }
}

/// One baked clip: its source, how many frames it samples, the rate stored for it and where its frames sit in time.
const Plan = struct {
    clip: a3.ClipId,
    name: []const u8,
    frames: u32,
    fps: f32,
    loop: bool,
    duration: f64,
    start_frame: u32,

    /// Time of the clip's frame `i`. A loop samples `i * duration / N` (so frame N would be frame 0 again); a one-shot samples
    /// `duration * i / (N - 1)` (so the last frame is the end pose).
    fn time(p: Plan, i: u32) f32 {
        const fi: f64 = @floatFromInt(i);
        const n: f64 = @floatFromInt(p.frames);
        return @floatCast(if (p.loop) fi * p.duration / n else p.duration * fi / (n - 1));
    }
};

fn nameInIds(list: []const u32, id: u32) bool {
    return std.mem.indexOfScalar(u32, list, id) != null;
}

/// "3, 7, 9".
fn idList(a: std.mem.Allocator, ids: []const u32) ![]const u8 {
    var list: std.Io.Writer.Allocating = .init(a);
    for (ids, 0..) |d, i| list.writer.print("{s}{d}", .{ if (i == 0) "" else ", ", d }) catch return error.OutOfMemory;
    return list.written();
}

fn nameIn(list: []const []const u8, name: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, name)) return true;
    return false;
}

/// Bakes the VAT blob of `parsed` (the baked GKMS, `mesh_bytes`) from the skeleton container `container`.
pub fn bake(sink: anim_bake.Sink, s: settings.Mesh, parsed: mesh.Mesh, mesh_bytes: []const u8, container: []const u8) kinds.Error![]const u8 {
    const c = sink.c;
    const a = c.a;
    try checkSettings(c, s);
    if (parsed.skin_count == 0) return c.fail("vat is set, but this file has no skinned mesh (no node uses a skin)", .{});
    if (s.vat_skin >= parsed.skin_count) return c.fail("vat_skin is {d}, but the file has {d} skinned skin(s)", .{ s.vat_skin, parsed.skin_count });

    var rig = a3.Rig.load(a, container) catch |e| return c.fail("internal error: the vat bake could not load the animation container: {s}", .{@errorName(e)});
    defer rig.deinit(a);
    var skeleton: ?u32 = null;
    for (rig.skeletons, 0..) |sk, i| if (sk.skin == s.vat_skin) {
        skeleton = @intCast(i);
    };
    const sk_index = skeleton orelse return c.fail("internal error: no skeleton was baked for skin {d}", .{s.vat_skin});
    if (!rig.matchesMesh(sk_index, parsed, s.vat_skin)) return c.fail("internal error: the skeleton does not match skin {d}", .{s.vat_skin});
    const skin_name = parsed.skin(s.vat_skin).name;

    // The clips: the named ones in the order given, else every non-additive clip of the skeleton in container order.
    var clip_total: usize = 0;
    for (rig.clips) |cl| clip_total += @intFromBool(cl.skeleton == sk_index);
    if (clip_total == 0) return c.fail("vat: skin {d} ('{s}') has no animation clips; there is nothing to bake (add animations to the glTF or turn vat off)", .{ s.vat_skin, skin_name });
    var selected: std.ArrayList(a3.ClipId) = .empty;
    if (s.vat_clips.len == 0) {
        for (rig.clips, 0..) |cl, i| if (cl.skeleton == sk_index and !cl.additive) try selected.append(a, @intCast(i));
    } else for (s.vat_clips) |name| {
        const id = rig.findClip(sk_index, name) orelse return c.fail("vat_clips names '{s}', but skin {d} ('{s}') has no animation of that name", .{ name, s.vat_skin, skin_name });
        if (rig.clips[id].additive) return c.fail("vat_clips names '{s}', which is baked additive (anim_additive); an additive clip is only a delta and cannot be sampled alone", .{name});
        for (selected.items) |q| if (q == id) return c.fail("vat_clips lists '{s}' twice", .{name});
        try selected.append(a, id);
    }
    if (selected.items.len == 0) return c.fail("vat: no clips to bake (every clip of skin {d} is additive)", .{s.vat_skin});
    for (s.vat_once) |name| {
        const id = rig.findClip(sk_index, name) orelse return c.fail("vat_once names '{s}', but skin {d} ('{s}') has no animation of that name", .{ name, s.vat_skin, skin_name });
        var in_set = false;
        for (selected.items) |q| in_set = in_set or q == id;
        if (!in_set) try sink.warn("vat_once names '{s}', which is not one of the baked vat clips", .{name});
    }

    // The vertices: every primitive the skin deforms, and every static one on a node under one of its joints, in
    // primitive-table order.
    const skin_to_joint = rig.skeletons[sk_index].skin_to_joint;
    const owner = try a.alloc(?u32, parsed.primitive_count);
    @memset(owner, null);
    var shared: std.ArrayList(u32) = .empty;
    var ni: u32 = 0;
    while (ni < parsed.node_count) : (ni += 1) {
        const mesh_ref = parsed.node(ni).mesh orelse continue;
        const info = parsed.mesh(mesh_ref);
        var k: u32 = 0;
        while (k < info.primitive_count) : (k += 1) {
            const at = info.first_primitive + k;
            if (owner[at] == null) owner[at] = ni else if (!nameInIds(shared.items, at)) try shared.append(a, at);
        }
    }
    // Only static primitives go through `rigidOf`, so only they have a placement to pick; skinned ones ignore their nodes.
    var placed_twice: std.ArrayList(u32) = .empty;
    for (shared.items) |at| if (parsed.primitive(at).skin == null) try placed_twice.append(a, at);
    var vertices: std.ArrayList(Vtx) = .empty;
    var prims: std.ArrayList(vat.PrimIn) = .empty;
    var dropped: std.ArrayList(u32) = .empty;
    var pi: u32 = 0;
    while (pi < parsed.primitive_count) : (pi += 1) {
        const p = parsed.primitive(pi);
        if (p.skin) |ps| {
            if (ps != s.vat_skin) {
                try dropped.append(a, pi);
                continue;
            }
            try gatherPrimitive(a, &vertices, parsed, pi, null);
        } else {
            const rigid = if (owner[pi]) |node| rigidOf(parsed, s.vat_skin, skin_to_joint, node) else null;
            if (rigid == null) {
                try dropped.append(a, pi);
                continue;
            }
            try gatherPrimitive(a, &vertices, parsed, pi, rigid);
        }
        try prims.append(a, .{ .mesh_primitive = pi, .vertex_count = p.vertex_count });
    }
    if (dropped.items.len != 0) try sink.warn("vat: primitive(s) {s} are neither deformed by skin {d} nor rigid under one of its joints, so a crowd unit does not draw them", .{ try idList(a, dropped.items), s.vat_skin });
    if (placed_twice.items.len != 0) try sink.warn("vat: primitive(s) {s} are placed by more than one node; the VAT bakes each once, for the first node that places it", .{try idList(a, placed_twice.items)});
    if (vertices.items.len == 0) return c.fail("vat: no primitive uses skin {d}", .{s.vat_skin});
    const vcount: u64 = vertices.items.len;
    if (vcount > std.math.maxInt(u32)) return c.fail("vat: too many skinned vertices ({d})", .{vcount});

    // The frame plan, and the texture size it needs: refuse before sampling anything.
    const plans = try a.alloc(Plan, selected.items.len);
    var total_frames: u64 = 0;
    for (selected.items, plans) |id, *plan| {
        const cl = rig.clips[id];
        const duration: f64 = cl.duration;
        const once = nameIn(s.vat_once, cl.name);
        const fps: f64 = @floatFromInt(s.vat_fps);
        // The tolerance keeps float noise (0.8 f32 is a hair above 0.8) from adding a frame to a one-shot.
        const want: f64 = if (once) @ceil(duration * fps - 1e-3) + 1 else @round(duration * fps);
        if (!(want <= vat.max_frames)) return c.fail("vat: clip '{s}' of {d} s at {d} fps needs more than {d} frames; lower vat_fps or shorten the clip", .{ cl.name, cl.duration, s.vat_fps, vat.max_frames });
        const min_frames: f64 = if (once) 2 else 1;
        const n: u32 = @intFromFloat(@max(want, min_frames));
        plan.* = .{
            .clip = id,
            .name = cl.name,
            .frames = n,
            .loop = !once,
            .duration = duration,
            .fps = @floatCast(if (once) @as(f64, @floatFromInt(n - 1)) / duration else @as(f64, @floatFromInt(n)) / duration),
            .start_frame = @intCast(total_frames),
        };
        total_frames += n;
    }
    const texels_needed = total_frames * vcount;
    if (total_frames > vat.max_frames or vat.textureSize(texels_needed, s.vat_max_size) == null) {
        return c.fail(
            "vat: {d} frames of {d} vertices need {d} texels, which does not fit a {d} x {d} texture (vat_max_size); use fewer or shorter clips (vat_clips), a lower vat_fps, fewer skinned vertices, or raise vat_max_size (at most {d})",
            .{ total_frames, vcount, texels_needed, s.vat_max_size, s.vat_max_size, vat.max_texture_side },
        );
    }

    var inst = a3.Instance.init(a, &rig, sk_index, .{ .max_layers = 1, .mesh = parsed }) catch |e| return c.fail("internal error: the vat bake could not create an animation instance: {s}", .{@errorName(e)});
    defer inst.deinit(a);

    // Pass 1: the exact bounds, per clip and over everything.
    const inf = std.math.inf(f32);
    const aabbs = try a.alloc([2][3]f32, plans.len);
    var g_min: [3]f32 = .{ inf, inf, inf };
    var g_max: [3]f32 = .{ -inf, -inf, -inf };
    for (plans, aabbs) |plan, *box| {
        box.* = .{ .{ inf, inf, inf }, .{ -inf, -inf, -inf } };
        var f: u32 = 0;
        while (f < plan.frames) : (f += 1) {
            inst.evaluate(&.{.{ .clip = plan.clip, .time = plan.time(f), .loop = false }}) catch |e| return c.fail("internal error: sampling clip '{s}' failed: {s}", .{ plan.name, @errorName(e) });
            const skin = inst.skinMatrices();
            const model = inst.modelMatrices();
            for (vertices.items) |v| {
                const r = poseVertex(skin, model, v);
                if (!std.math.isFinite(r.p[0] + r.p[1] + r.p[2])) return c.fail("vat: clip '{s}' frame {d} skins a vertex to a non-finite position", .{ plan.name, f });
                for (0..3) |k| {
                    box[0][k] = @min(box[0][k], r.p[k]);
                    box[1][k] = @max(box[1][k], r.p[k]);
                }
            }
        }
        for (0..3) |k| {
            g_min[k] = @min(g_min[k], box[0][k]);
            g_max[k] = @max(g_max[k], box[1][k]);
        }
    }
    // The quantisation box: the union, grown by a hair so a flat axis still has an extent.
    var scale: f32 = 1;
    for (0..3) |k| scale = @max(scale, @max(@abs(g_min[k]), @abs(g_max[k])));
    const pad = 1e-6 * scale;
    var bound_min: [3]f32 = undefined;
    var bound_max: [3]f32 = undefined;
    for (0..3) |k| {
        bound_min[k] = g_min[k] - pad;
        bound_max[k] = g_max[k] + pad;
    }

    // Pass 2: quantise every frame over the box. Texel index = frame * vertex_count + vertex.
    const texels = try a.alloc([4]u16, @intCast(texels_needed));
    for (plans) |plan| {
        var f: u32 = 0;
        while (f < plan.frames) : (f += 1) {
            inst.evaluate(&.{.{ .clip = plan.clip, .time = plan.time(f), .loop = false }}) catch |e| return c.fail("internal error: sampling clip '{s}' failed: {s}", .{ plan.name, @errorName(e) });
            const skin = inst.skinMatrices();
            const model = inst.modelMatrices();
            const base = (@as(usize, plan.start_frame) + f) * vertices.items.len;
            for (vertices.items, 0..) |v, vi| {
                const r = poseVertex(skin, model, v);
                const q = vat.quantizePosition(bound_min, bound_max, r.p);
                texels[base + vi] = .{ q[0], q[1], q[2], vat.encodeNormal(r.n) };
            }
        }
    }

    const clips = try a.alloc(vat.ClipIn, plans.len);
    for (plans, aabbs, clips) |plan, box, *out| {
        out.* = .{ .name = plan.name, .frame_count = plan.frames, .fps = plan.fps, .loop = plan.loop, .aabb_min = box[0], .aabb_max = box[1] };
    }
    const blob = vat.build(a, .{
        .mesh_hash = vat.meshHash(mesh_bytes),
        .prims = prims.items,
        .clips = clips,
        .bound_min = bound_min,
        .bound_max = bound_max,
        .max_size = s.vat_max_size,
        .texels = texels,
    }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TextureTooLarge => return c.fail("vat: {d} texels do not fit a {d} x {d} texture (vat_max_size)", .{ texels_needed, s.vat_max_size, s.vat_max_size }),
        error.TooLarge => return c.fail("the baked vat is larger than 4 GiB", .{}),
        error.InvalidDescription => return c.fail("internal error: invalid vat description", .{}),
    };
    // The reader is the format's contract: a blob it rejects, or that does not match its own mesh, is a baker bug.
    const back = vat.Vat.parse(blob) catch |e| return c.fail("internal error: the baked vat does not validate: {s}", .{@errorName(e)});
    if (!back.matches(parsed)) return c.fail("internal error: the baked vat does not match its mesh", .{});
    return blob;
}
