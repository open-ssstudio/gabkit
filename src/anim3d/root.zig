//! gk_anim3d: the runtime of 3D skeletal animation (docs/3d.md "Animation"). Loads the `GKAN` container that
//! `gk-asset-bake` writes beside a skinned GKMS mesh, samples and blends clips with ozz-animation, converts the pose to model
//! space and produces skinning matrices in the GKMS skin joint order.
//!
//! Everything allocates at load or `Instance.init`; `Instance.evaluate` takes no allocator and allocates nothing (the C++
//! side sizes all its buffers at creation, and the wrapper's allocator counts, see `allocationCount`). Evaluation is a pure
//! function of the clips, times and weights: the same inputs give the same matrices bit for bit on one machine and build.
//! Not in the `gabkit` umbrella: it links ozz (C++), so it is built only with `-Danim3d` and imported as `gk_anim3d`.
//!
//! Conventions: right-handed, Y-up, matrices column-major (`m[col * 4 + row]`), quaternions xyzw, like the rest of GabKit.
//! Skin matrices are in the skeleton's root space (the glTF scene): a renderer draws the skinned mesh with the instance's
//! world matrix, and the mesh node's own transform is ignored for a skinned mesh, as glTF says.
//!
//! Phase 1 limits: no joint masks, no IK, no root-motion extraction, no glTF extras events; the skinning is for the CPU
//! or for whoever uploads the matrices.

const std = @import("std");
const Allocator = std.mem.Allocator;
const gkan = @import("gk_gkan");
const mesh = @import("gk_mesh");
const c = @import("gk_ozz");

pub const Gkan = gkan.Gkan;

pub const LoadError = error{ BadSkeleton, BadAnimation, OutOfMemory } || gkan.Error;
pub const InitError = error{ BadArgument, SkinMismatch, OutOfMemory };
pub const EvalError = error{ WrongSkeleton, TooManyLayers, BadLayer, JobFailed };

/// A clip of the rig: its index in the container (`Rig.findClip` finds one by name).
pub const ClipId = u32;

pub const Mat4 = [16]f32;

pub const max_layers = 64;

/// One term of a blend. `time` is in seconds. A `loop` layer wraps by the clip's duration, else it holds the last pose.
/// Weights are relative: ozz normalises the non-additive layers (a layer of weight 0 is skipped and changes nothing). A clip
/// baked additive is added on top of the blend, scaled by its weight.
pub const Layer = struct {
    clip: ClipId,
    time: f32,
    weight: f32 = 1,
    loop: bool = true,
};

pub const Clip = struct {
    name: []const u8,
    skeleton: u32,
    additive: bool,
    duration: f32,
    handle: *c.gk_ozz_animation,
};

pub const Skeleton = struct {
    name: []const u8,
    /// Index of the skin in the GKMS mesh this was baked with, and that skin's hash.
    skin: u32,
    skin_hash: u64,
    joint_count: u32,
    /// For each skin joint (GKMS order), its joint in the ozz skeleton.
    skin_to_joint: []const u16,
    handle: *c.gk_ozz_skeleton,
};

/// The loaded skeletons and clips of one GKAN file. Immutable once loaded; any number of `Instance`s may share it.
pub const Rig = struct {
    skeletons: []Skeleton,
    clips: []Clip,
    /// The container's string table (skeleton and clip names point into it).
    names: []const u8 = &.{},

    /// Loads every skeleton and clip. The bytes are validated (`gk_gkan`) and copied into ozz's own memory, so they need
    /// not outlive the call. Names point into a copy owned by the rig.
    pub fn load(a: Allocator, bytes: []const u8) LoadError!Rig {
        const g = try Gkan.parse(bytes);
        const names = try a.dupe(u8, g.bytes[g.strings_off..][0..g.strings_len]);
        errdefer a.free(names);
        const skeletons = try a.alloc(Skeleton, g.skeleton_count);
        var loaded_skeletons: usize = 0;
        errdefer {
            for (skeletons[0..loaded_skeletons]) |s| {
                c.gk_ozz_skeleton_free(s.handle);
                a.free(s.skin_to_joint);
            }
            a.free(skeletons);
        }
        const clips = try a.alloc(Clip, g.animation_count);
        var loaded_clips: usize = 0;
        errdefer {
            for (clips[0..loaded_clips]) |cl| c.gk_ozz_animation_free(cl.handle);
            a.free(clips);
        }
        var i: u32 = 0;
        while (i < g.skeleton_count) : (i += 1) {
            const s = g.skeleton(i);
            var handle: ?*c.gk_ozz_skeleton = null;
            switch (c.gk_ozz_skeleton_load(s.payload.ptr, s.payload.len, &handle)) {
                c.GK_OZZ_OK => {},
                c.GK_OZZ_ERR_OOM => return error.OutOfMemory,
                else => return error.BadSkeleton,
            }
            errdefer c.gk_ozz_skeleton_free(handle);
            if (c.gk_ozz_skeleton_joint_count(handle) != s.joint_count) return error.BadSkeleton;
            const map = try a.alloc(u16, s.skin_joint_count);
            errdefer a.free(map);
            for (map, 0..) |*m, j| m.* = g.skinJoint(i, @intCast(j));
            skeletons[i] = .{
                .name = rebase(names, g, s.name),
                .skin = s.skin,
                .skin_hash = s.skin_hash,
                .joint_count = s.joint_count,
                .skin_to_joint = map,
                .handle = handle.?,
            };
            loaded_skeletons += 1;
        }
        i = 0;
        while (i < g.animation_count) : (i += 1) {
            const an = g.animation(i);
            var handle: ?*c.gk_ozz_animation = null;
            switch (c.gk_ozz_animation_load(an.payload.ptr, an.payload.len, &handle)) {
                c.GK_OZZ_OK => {},
                c.GK_OZZ_ERR_OOM => return error.OutOfMemory,
                else => return error.BadAnimation,
            }
            errdefer c.gk_ozz_animation_free(handle);
            const sk = skeletons[an.skeleton];
            if (c.gk_ozz_animation_track_count(handle) != sk.joint_count) return error.BadAnimation;
            // The baker hands ozz and the container the same f32, so the two durations are bit-equal.
            if (c.gk_ozz_animation_duration(handle) != an.duration) return error.BadAnimation;
            clips[i] = .{
                .name = rebase(names, g, an.name),
                .skeleton = an.skeleton,
                .additive = an.additive,
                .duration = an.duration,
                .handle = handle.?,
            };
            loaded_clips += 1;
        }
        // `names` is kept alive by the first skeleton or clip name that points into it; remember it for `deinit`.
        return .{ .skeletons = skeletons, .clips = clips, .names = names };
    }

    pub fn deinit(r: *Rig, a: Allocator) void {
        for (r.clips) |cl| c.gk_ozz_animation_free(cl.handle);
        for (r.skeletons) |s| {
            c.gk_ozz_skeleton_free(s.handle);
            a.free(s.skin_to_joint);
        }
        a.free(r.clips);
        a.free(r.skeletons);
        a.free(r.names);
        r.* = .{ .skeletons = &.{}, .clips = &.{} };
    }

    /// The clip called `name` of skeleton `skeleton`.
    pub fn findClip(r: Rig, skeleton: u32, name: []const u8) ?ClipId {
        for (r.clips, 0..) |cl, i| {
            if (cl.skeleton == skeleton and std.mem.eql(u8, cl.name, name)) return @intCast(i);
        }
        return null;
    }

    /// True when skeleton `skeleton` was baked for skin `skin_index` of `m`: same skin, joint count and hash.
    pub fn matchesMesh(r: Rig, skeleton: u32, m: mesh.Mesh, skin_index: u32) bool {
        if (skeleton >= r.skeletons.len or skin_index >= m.skin_count) return false;
        const s = r.skeletons[skeleton];
        const sk = m.skin(skin_index);
        return s.skin == skin_index and skinJointCount(s) == sk.joint_count and s.skin_hash == sk.hash;
    }
};

fn rebase(names: []const u8, g: Gkan, s: []const u8) []const u8 {
    const off = @intFromPtr(s.ptr) - @intFromPtr(g.bytes.ptr) - g.strings_off;
    return names[off..][0..s.len];
}

fn skinJointCount(s: Skeleton) u32 {
    return @intCast(s.skin_to_joint.len);
}

/// The per-character state: ozz's sampling caches, poses and model matrices, plus the skin matrices. Created once, evaluated
/// every frame without allocating. Not thread safe; use one per character per thread.
pub const Instance = struct {
    rig: *const Rig,
    skeleton: u32,
    handle: *c.gk_ozz_instance,
    c_layers: []c.gk_ozz_layer,
    /// Inverse bind matrices of the skin, in GKMS skin joint order (identity without a mesh).
    ibm: []Mat4,
    skin: []Mat4,
    layer_capacity: u32,

    pub const Options = struct {
        /// Most layers one `evaluate` may take (1 to 64).
        max_layers: u32 = 4,
        /// The mesh whose skin this is: its inverse bind matrices are copied, and its skin must be the one the skeleton
        /// was baked with. Without it the skin matrices are the plain model matrices of the skin joints.
        mesh: ?mesh.Mesh = null,
    };

    /// The instance keeps `rig` (a pointer): the `Rig` must stay at the same address and outlive every instance made from it.
    pub fn init(a: Allocator, rig: *const Rig, skeleton: u32, o: Options) InitError!Instance {
        if (skeleton >= rig.skeletons.len or o.max_layers < 1 or o.max_layers > max_layers) return error.BadArgument;
        const sk = rig.skeletons[skeleton];
        const joints = skinJointCount(sk);
        const ibm = try a.alloc(Mat4, joints);
        errdefer a.free(ibm);
        if (o.mesh) |m| {
            if (!rig.matchesMesh(skeleton, m, sk.skin)) return error.SkinMismatch;
            for (ibm, 0..) |*q, j| q.* = m.skinJoint(sk.skin, @intCast(j)).ibm;
        } else for (ibm) |*q| {
            q.* = identity;
        }
        const skin = try a.alloc(Mat4, joints);
        errdefer a.free(skin);
        const layers = try a.alloc(c.gk_ozz_layer, o.max_layers);
        errdefer a.free(layers);
        var handle: ?*c.gk_ozz_instance = null;
        const sk_handle: *const c.gk_ozz_skeleton = sk.handle;
        switch (c.gk_ozz_instance_new(sk_handle, @intCast(o.max_layers), &handle)) {
            c.GK_OZZ_OK => {},
            c.GK_OZZ_ERR_OOM => return error.OutOfMemory,
            else => return error.BadArgument,
        }
        errdefer c.gk_ozz_instance_free(handle.?);
        var inst: Instance = .{
            .rig = rig,
            .skeleton = skeleton,
            .handle = handle.?,
            .c_layers = layers,
            .ibm = ibm,
            .skin = skin,
            .layer_capacity = o.max_layers,
        };
        // Start in the rest pose: no layers.
        inst.evaluate(&.{}) catch return error.BadArgument;
        return inst;
    }

    pub fn deinit(i: *Instance, a: Allocator) void {
        c.gk_ozz_instance_free(i.handle);
        a.free(i.c_layers);
        a.free(i.ibm);
        a.free(i.skin);
        i.* = undefined;
    }

    /// Samples every layer, blends, converts to model space and refreshes `skinMatrices`. No allocation.
    pub fn evaluate(i: *Instance, layers: []const Layer) EvalError!void {
        if (layers.len > i.layer_capacity) return error.TooManyLayers;
        for (layers, i.c_layers[0..layers.len]) |l, *out| {
            if (l.clip >= i.rig.clips.len) return error.BadLayer;
            const clip = i.rig.clips[l.clip];
            if (clip.skeleton != i.skeleton) return error.WrongSkeleton;
            if (!std.math.isFinite(l.time) or !std.math.isFinite(l.weight)) return error.BadLayer;
            const ratio: f32 = if (l.loop)
                @mod(l.time, clip.duration) / clip.duration
            else
                std.math.clamp(l.time / clip.duration, 0, 1);
            out.* = .{
                .animation = clip.handle,
                .ratio = ratio,
                .weight = l.weight,
                .additive = @intFromBool(clip.additive),
            };
        }
        if (c.gk_ozz_instance_evaluate(i.handle, i.c_layers.ptr, @intCast(layers.len), 0.1) != c.GK_OZZ_OK) return error.JobFailed;
        const sk = i.rig.skeletons[i.skeleton];
        const model = i.modelMatrices();
        for (i.skin, sk.skin_to_joint, i.ibm) |*out, j, ibm| out.* = mul(model[j], ibm);
    }

    /// Model matrices of every ozz joint (the skeleton's order, ancestors of the skin joints included), valid until the
    /// next `evaluate`.
    pub fn modelMatrices(i: *const Instance) []const Mat4 {
        const sk = i.rig.skeletons[i.skeleton];
        const p: [*]const Mat4 = @ptrCast(@alignCast(c.gk_ozz_instance_model(i.handle)));
        return p[0..sk.joint_count];
    }

    /// The skinning matrices, one per skin joint in the GKMS skin joint order: model matrix times inverse bind matrix.
    pub fn skinMatrices(i: *const Instance) []const Mat4 {
        return i.skin;
    }

    /// Model-space position of joint `j` of the skin (GKMS order).
    pub fn skinJointPosition(i: *const Instance, j: u32) [3]f32 {
        const m = i.modelMatrices()[i.rig.skeletons[i.skeleton].skin_to_joint[j]];
        return .{ m[12], m[13], m[14] };
    }
};

pub const identity: Mat4 = .{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 };

/// `a * b` for column-major matrices.
pub fn mul(a: Mat4, b: Mat4) Mat4 {
    var out: Mat4 = undefined;
    for (0..4) |col| {
        for (0..4) |row| {
            var s: f32 = 0;
            for (0..4) |k| s += a[k * 4 + row] * b[col * 4 + k];
            out[col * 4 + row] = s;
        }
    }
    return out;
}

/// Transforms a point by an affine column-major matrix.
pub fn transformPoint(m: Mat4, p: [3]f32) [3]f32 {
    return .{
        m[0] * p[0] + m[4] * p[1] + m[8] * p[2] + m[12],
        m[1] * p[0] + m[5] * p[1] + m[9] * p[2] + m[13],
        m[2] * p[0] + m[6] * p[1] + m[10] * p[2] + m[14],
    };
}

/// Blends one vertex through its skin: the weighted sum of the joint matrices applied to `p` (linear blend skinning), which
/// is what the GPU does. `joints` and `weights` are the vertex's four influences (weights sum to 1).
pub fn skinPoint(skin: []const Mat4, joints: [4]u32, weights: [4]f32, p: [3]f32) [3]f32 {
    var out = [3]f32{ 0, 0, 0 };
    for (joints, weights) |j, w| {
        if (w == 0) continue;
        const q = transformPoint(skin[j], p);
        for (0..3) |k| out[k] += w * q[k];
    }
    return out;
}

/// Allocations ozz made so far through the wrapper's allocator (live blocks, running total). A test brackets `evaluate`
/// with this to prove it allocates nothing.
pub fn allocationCount() struct { live: usize, total: usize } {
    var live: usize = 0;
    var total: usize = 0;
    c.gk_ozz_alloc_stats(&live, &total);
    return .{ .live = live, .total = total };
}
