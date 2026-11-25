//! Skeleton and animation bake for a skinned glTF (docs/formats/anim3d.md): one ozz skeleton per skin and one ozz animation
//! per glTF animation that drives it, written into a `GKAN` container by `mesh_bake.zig`.
//!
//! The skeleton is the skin's joints plus every ancestor up to the scene root, in node order. ozz orders joints depth first,
//! which for the baker's parent-before-child node order is node order restricted to the set; the wrapper checks it. Animations
//! are authored per skeleton from the glTF channels that target its joints; linear channels become keys directly, STEP and
//! CUBICSPLINE channels are resampled (a warning says so), and ozz's optimiser then thins the keys within a tolerance.

const std = @import("std");
const gabkit = @import("gabkit");
const gltf = @import("cgltf");
const ozz = @import("ozz_offline");
const settings = @import("settings.zig");
const kinds = @import("kinds.zig");
const Allocator = std.mem.Allocator;

const mesh = gabkit.mesh;
const gkan = gabkit.gkan;

pub const no_index: u32 = 0xFFFF_FFFF;

/// A warning sink with the baker's behaviour: a diagnostic plus a line in the cache notes.
pub const Sink = struct {
    c: *kinds.Context,
    notes: *std.Io.Writer.Allocating,

    pub fn warn(s: Sink, comptime f: []const u8, args: anytype) kinds.Error!void {
        s.c.diags.warn(s.c.asset.path, f, args);
        s.notes.writer.print("{s}: warning: " ++ f ++ "\n", .{s.c.asset.path} ++ args) catch return error.OutOfMemory;
    }

    pub fn fail(s: Sink, comptime f: []const u8, args: anytype) kinds.Error {
        return s.c.fail(f, args);
    }
};

pub const Skeleton = struct {
    name: []const u8,
    /// ozz skeleton archive.
    payload: []const u8,
    joint_count: u32,
    /// Per skin joint (GKMS order), the ozz joint index.
    skin_to_joint: []u16,
    /// Per ozz joint, the output node it came from.
    node_of_joint: []u32,
    /// Per output node, its ozz joint (`no_index` when the node is not in the skeleton).
    joint_of_node: []u32,
    /// Per ozz joint, its rest pose.
    rest: []Rest,
};

pub const Rest = struct { t: [3]f32, r: [4]f32, s: [3]f32 };

fn cstr(p: [*c]const u8) []const u8 {
    return if (p == null) "" else std.mem.span(p);
}

/// The ozz skeleton of one skin. `nodes` is the GKMS node table (parents before children).
pub fn bakeSkeleton(sink: Sink, nodes: []const mesh.write.NodeIn, skin: mesh.write.SkinIn) kinds.Error!Skeleton {
    const a = sink.c.a;
    const joint_of_node = try a.alloc(u32, nodes.len);
    @memset(joint_of_node, no_index);
    const in_set = try a.alloc(bool, nodes.len);
    @memset(in_set, false);
    for (skin.joints) |j| {
        var n: ?u32 = j.node;
        while (n) |ni| : (n = nodes[ni].parent) {
            if (in_set[ni]) break;
            in_set[ni] = true;
        }
    }
    var count: usize = 0;
    for (in_set) |x| count += @intFromBool(x);
    if (count > gkan.max_joints) return sink.fail("skin '{s}' needs {d} skeleton joints (its joints and their ancestors); the limit is {d}", .{ skin.name, count, gkan.max_joints });

    const node_of_joint = try a.alloc(u32, count);
    const parents = try a.alloc(i32, count);
    const names = try a.alloc([*c]const u8, count);
    const rest = try a.alloc(f32, count * 10);
    const out_map = try a.alloc(i32, count);
    var used: std.StringHashMapUnmanaged(void) = .empty;
    var k: usize = 0;
    for (nodes, 0..) |nd, ni| {
        if (!in_set[ni]) continue;
        joint_of_node[ni] = @intCast(k);
        node_of_joint[k] = @intCast(ni);
        parents[k] = if (nd.parent) |p| @intCast(joint_of_node[p]) else -1;
        // ozz joint names must be unique; a clash gets the node index appended.
        var name: []const u8 = nd.name;
        if (name.len == 0) name = try std.fmt.allocPrint(a, "joint{d}", .{ni});
        while (used.contains(name)) name = try std.fmt.allocPrint(a, "{s}#{d}", .{ name, ni });
        try used.put(a, name, {});
        names[k] = (try a.dupeSentinel(u8, name, 0)).ptr;
        rest[k * 10 ..][0..10].* = nd.translation ++ nd.rotation ++ nd.scale;
        k += 1;
    }
    var bytes: ?[*]u8 = null;
    var len: usize = 0;
    const r = ozz.gk_ozzo_skeleton_build(@intCast(count), parents.ptr, names.ptr, rest.ptr, &bytes, &len, out_map.ptr);
    if (r != ozz.GK_OZZO_OK) return sink.fail("skin '{s}': ozz could not build the skeleton (code {d})", .{ skin.name, r });
    defer ozz.gk_ozzo_free(bytes);
    const payload = try a.dupe(u8, bytes.?[0..len]);

    // Re-key by ozz order: joint k of the input is ozz joint out_map[k].
    const ozz_node = try a.alloc(u32, count);
    const ozz_of_node = try a.alloc(u32, nodes.len);
    @memset(ozz_of_node, no_index);
    for (0..count) |i| {
        const oj: usize = @intCast(out_map[i]);
        ozz_node[oj] = node_of_joint[i];
        ozz_of_node[node_of_joint[i]] = @intCast(oj);
    }
    const skin_to_joint = try a.alloc(u16, skin.joints.len);
    for (skin.joints, skin_to_joint) |j, *out| out.* = @intCast(ozz_of_node[j.node]);
    const rest_ozz = try a.alloc(Rest, count);
    for (rest_ozz, ozz_node) |*rp, node| rp.* = .{ .t = nodes[node].translation, .r = nodes[node].rotation, .s = nodes[node].scale };
    return .{
        .rest = rest_ozz,
        .name = skin.name,
        .payload = payload,
        .joint_count = @intCast(count),
        .skin_to_joint = skin_to_joint,
        .node_of_joint = ozz_node,
        .joint_of_node = ozz_of_node,
    };
}

/// The smallest clip: a pose with no motion still needs a duration above zero.
const min_duration: f32 = 1.0 / 30.0;
/// A STEP key lands this long before the next one (or at the midpoint of a shorter interval).
const step_gap: f32 = 1e-4;

const Track = struct {
    times: std.ArrayList(f32) = .empty,
    values: std.ArrayList(f32) = .empty,
    present: bool = false,
};

const Components = enum { translation, rotation, scale };

const JointTracks = struct { t: Track = .{}, r: Track = .{}, s: Track = .{} };

pub const AnimationSettings = struct {
    optimize: bool,
    tolerance: f32,
    distance: f32,
    rate: u32,
    additive: []const []const u8,
};

/// Bakes every glTF animation that drives a joint of `skel`. `node_map` maps glTF node index to output node index.
/// `used[i]` is set for each animation that drove at least one joint, so the caller can report the ones that drove none.
pub fn bakeAnimations(sink: Sink, data: *gltf.cgltf_data, node_map: []const u32, skel: Skeleton, opt: AnimationSettings, used: []bool) kinds.Error![]gkan.AnimationIn {
    const a = sink.c.a;
    var out: std.ArrayList(gkan.AnimationIn) = .empty;
    var names: std.StringHashMapUnmanaged(void) = .empty;
    var ai: usize = 0;
    while (ai < data.animations_count) : (ai += 1) {
        const an = &data.animations[ai];
        var tracks = try a.alloc(JointTracks, skel.joint_count);
        for (tracks) |*t| t.* = .{};
        var any = false;
        // The time origin and the duration are those of the whole glTF animation (every channel, whichever skeleton it drives),
        // so the clips of several skins in one file stay in sync.
        var tmin: f32 = std.math.inf(f32);
        var tmax: f32 = -std.math.inf(f32);
        for (an.channels[0..an.channels_count]) |ch| {
            if (ch.target_node == null or ch.target_path == gltf.cgltf_animation_path_type_weights or ch.sampler == null) continue;
            const acc = ch.sampler.*.input;
            if (acc == null or acc.*.count == 0) continue;
            var ends: [2]f32 = undefined;
            if (gltf.cgltf_accessor_read_float(acc, 0, &ends[0], 1) == 0 or gltf.cgltf_accessor_read_float(acc, acc.*.count - 1, &ends[1], 1) == 0) continue;
            if (!std.math.isFinite(ends[0]) or !std.math.isFinite(ends[1])) continue;
            tmin = @min(tmin, ends[0]);
            tmax = @max(tmax, ends[1]);
        }
        var warned_step = false;
        var warned_cubic = false;
        const aname: []const u8 = if (an.name != null and cstr(an.name).len != 0) cstr(an.name) else try std.fmt.allocPrint(a, "animation{d}", .{ai});

        var ci: usize = 0;
        while (ci < an.channels_count) : (ci += 1) {
            const ch = &an.channels[ci];
            if (ch.target_node == null) continue;
            const gn = (@intFromPtr(ch.target_node) - @intFromPtr(data.nodes)) / @sizeOf(gltf.cgltf_node);
            const on = node_map[gn];
            if (on == no_index) continue;
            const joint = skel.joint_of_node[on];
            if (joint == no_index) continue;
            const comp: Components = switch (ch.target_path) {
                gltf.cgltf_animation_path_type_translation => .translation,
                gltf.cgltf_animation_path_type_rotation => .rotation,
                gltf.cgltf_animation_path_type_scale => .scale,
                else => continue, // morph weights: ignored, like morph targets
            };
            const track: *Track = switch (comp) {
                .translation => &tracks[joint].t,
                .rotation => &tracks[joint].r,
                .scale => &tracks[joint].s,
            };
            if (track.present) return sink.fail("animation '{s}': two channels drive the {s} of node '{s}'", .{ aname, @tagName(comp), cstr(ch.target_node.*.name) });
            track.present = true;
            any = true;
            const smp = ch.sampler.*;
            const width: usize = if (comp == .rotation) 4 else 3;
            const cubic = smp.interpolation == gltf.cgltf_interpolation_type_cubic_spline;
            const n = smp.input.*.count;
            if (n == 0) return sink.fail("animation '{s}': a sampler has no keys", .{aname});
            if (smp.output.*.count != (if (cubic) n * 3 else n)) return sink.fail("animation '{s}': a sampler has {d} inputs and {d} outputs", .{ aname, n, smp.output.*.count });
            const times = try a.alloc(f32, n);
            if (gltf.cgltf_accessor_unpack_floats(smp.input, times.ptr, n) != n) return sink.fail("animation '{s}': a sampler input could not be read", .{aname});
            const vals = try a.alloc(f32, smp.output.*.count * width);
            if (gltf.cgltf_accessor_unpack_floats(smp.output, vals.ptr, vals.len) != vals.len) return sink.fail("animation '{s}': a sampler output could not be read", .{aname});
            for (times, 0..) |t, i| {
                if (!std.math.isFinite(t)) return sink.fail("animation '{s}': a key time is not finite", .{aname});
                if (i > 0 and !(t > times[i - 1])) return sink.fail("animation '{s}': key times must strictly increase", .{aname});
            }
            for (vals) |x| if (!std.math.isFinite(x)) return sink.fail("animation '{s}': a key value is not finite", .{aname});

            switch (smp.interpolation) {
                gltf.cgltf_interpolation_type_step => {
                    if (n > 1) warned_step = true;
                    for (0..n) |i| {
                        try appendKey(a, track, times[i], vals[i * width ..][0..width]);
                        if (i + 1 < n) {
                            const before = @max(times[i + 1] - step_gap, (times[i] + times[i + 1]) * 0.5);
                            if (before > times[i] and before < times[i + 1]) try appendKey(a, track, before, vals[i * width ..][0..width]);
                        }
                    }
                },
                gltf.cgltf_interpolation_type_cubic_spline => {
                    if (n > 1) warned_cubic = true;
                    try resampleCubic(sink, aname, track, times, vals, width, opt.rate);
                },
                else => for (0..n) |i| try appendKey(a, track, times[i], vals[i * width ..][0..width]),
            }
        }
        if (!any) continue;
        used[ai] = true;
        if (warned_step) try sink.warn("animation '{s}': STEP channels are baked with an extra key before each jump", .{aname});
        if (warned_cubic) try sink.warn("animation '{s}': CUBICSPLINE channels are resampled at {d} Hz", .{ aname, opt.rate });

        var duration = tmax - tmin;
        if (!(duration >= min_duration)) duration = min_duration;
        // Joints without a channel hold their rest pose with one key.
        var c_tracks = try a.alloc(ozz.gk_ozzo_track, skel.joint_count);
        const rest = skel.rest;
        for (0..skel.joint_count) |j| {
            const jt = &tracks[j];
            const rp = rest[j];
            if (!jt.t.present) try appendKey(a, &jt.t, tmin, &rp.t);
            if (!jt.r.present) try appendKey(a, &jt.r, tmin, &rp.r);
            if (!jt.s.present) try appendKey(a, &jt.s, tmin, &rp.s);
            try finishTrack(a, &jt.t, 3, tmin, duration, false);
            try finishTrack(a, &jt.r, 4, tmin, duration, true);
            try finishTrack(a, &jt.s, 3, tmin, duration, false);
            c_tracks[j] = .{
                .nt = @intCast(jt.t.times.items.len), .nr = @intCast(jt.r.times.items.len), .ns = @intCast(jt.s.times.items.len),
                .tt = jt.t.times.items.ptr, .tv = jt.t.values.items.ptr,
                .rt = jt.r.times.items.ptr, .rv = jt.r.values.items.ptr,
                .st = jt.s.times.items.ptr, .sv = jt.s.values.items.ptr,
            };
        }
        // Unique names within the skeleton.
        var final_name = aname;
        if (names.contains(final_name)) {
            var k: usize = ai;
            while (names.contains(final_name)) : (k += 1) final_name = try std.fmt.allocPrint(a, "{s}#{d}", .{ aname, k });
            try sink.warn("animation {d} shares the name '{s}' with another clip of this skeleton; it is baked as '{s}'", .{ ai, aname, final_name });
        }
        try names.put(a, final_name, {});
        const additive = nameIn(opt.additive, aname);
        const o: ozz.gk_ozzo_options = .{ .optimize = @intFromBool(opt.optimize), .tolerance = opt.tolerance, .distance = opt.distance, .additive = @intFromBool(additive) };
        var bytes: ?[*]u8 = null;
        var len: usize = 0;
        const r = ozz.gk_ozzo_animation_build(skel.payload.ptr, skel.payload.len, (try a.dupeSentinel(u8, final_name, 0)).ptr, duration, c_tracks.ptr, @intCast(skel.joint_count), &o, &bytes, &len);
        if (r != ozz.GK_OZZO_OK) return sink.fail("animation '{s}': ozz could not build it (code {d})", .{ aname, r });
        defer ozz.gk_ozzo_free(bytes);
        try out.append(a, .{ .name = final_name, .additive = additive, .duration = duration, .payload = try a.dupe(u8, bytes.?[0..len]) });
    }
    return out.items;
}

fn nameIn(list: []const []const u8, name: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, name)) return true;
    return false;
}

fn appendKey(a: Allocator, track: *Track, time: f32, v: []const f32) Allocator.Error!void {
    try track.times.append(a, time);
    try track.values.appendSlice(a, v);
}

/// Shifts times by `-origin`, normalises rotations into one hemisphere, and keeps one key per time (rounding can merge two very
/// close times; the later key wins).
fn finishTrack(a: Allocator, track: *Track, width: usize, origin: f32, duration: f32, quat: bool) Allocator.Error!void {
    var n: usize = 0;
    var prev_t: f32 = -std.math.inf(f32);
    var prev_q: [4]f32 = .{ 0, 0, 0, 1 };
    const count = track.times.items.len;
    for (0..count) |i| {
        var t = track.times.items[i] - origin;
        if (t < 0) t = 0;
        if (t > duration) t = duration;
        if (t == prev_t and n > 0) {
            // Two keys rounded to one time: the later one wins (it is the value the channel reaches), so drop the earlier.
            n -= 1;
            prev_t = if (n > 0) track.times.items[n - 1] else -std.math.inf(f32);
            if (quat) prev_q = if (n > 0) track.values.items[(n - 1) * width ..][0..4].* else .{ 0, 0, 0, 1 };
        } else if (!(t > prev_t)) continue;
        var v: [4]f32 = .{ 0, 0, 0, 1 };
        @memcpy(v[0..width], track.values.items[i * width ..][0..width]);
        if (quat) {
            const l = @sqrt(v[0] * v[0] + v[1] * v[1] + v[2] * v[2] + v[3] * v[3]);
            if (l > 1e-12) {
                for (&v) |*x| x.* /= l;
            } else v = .{ 0, 0, 0, 1 };
            if (n > 0 and v[0] * prev_q[0] + v[1] * prev_q[1] + v[2] * prev_q[2] + v[3] * prev_q[3] < 0) {
                for (&v) |*x| x.* = -x.*;
            }
            prev_q = v;
        }
        track.times.items[n] = t;
        @memcpy(track.values.items[n * width ..][0..width], v[0..width]);
        prev_t = t;
        n += 1;
    }
    track.times.shrinkRetainingCapacity(n);
    track.values.shrinkRetainingCapacity(n * width);
    _ = a;
}

/// glTF CUBICSPLINE: `vals` holds (in-tangent, value, out-tangent) per key. Sampled at `rate` Hz from the first to the last key,
/// plus the last key itself.
/// At most this many samples per channel: far past any real clip, and it keeps the step count inside an exact f32 integer.
const max_resample_steps = 1 << 24;

fn resampleCubic(sink: Sink, aname: []const u8, track: *Track, times: []const f32, vals: []const f32, width: usize, rate: u32) kinds.Error!void {
    const a = sink.c.a;
    const n = times.len;
    const t0 = times[0];
    const t1 = times[n - 1];
    if (n == 1) return appendKey(a, track, t0, vals[width .. 2 * width]);
    const span = @ceil((t1 - t0) * @as(f32, @floatFromInt(rate)));
    if (!(span <= max_resample_steps)) return sink.fail("animation '{s}': a CUBICSPLINE channel of {d} s at {d} Hz needs more than {d} samples; lower anim_rate or shorten the clip", .{ aname, t1 - t0, rate, @as(u32, max_resample_steps) });
    const steps: usize = @intFromFloat(span);
    var seg: usize = 0;
    var k: usize = 0;
    var sample: [4]f32 = undefined;
    while (k <= steps) : (k += 1) {
        const t = if (k == steps) t1 else t0 + @as(f32, @floatFromInt(k)) / @as(f32, @floatFromInt(rate));
        if (k != steps and t >= t1) continue;
        while (seg + 2 < n and t >= times[seg + 1]) seg += 1;
        const td = times[seg + 1] - times[seg];
        const s = (t - times[seg]) / td;
        const s2 = s * s;
        const s3 = s2 * s;
        const h00 = 2 * s3 - 3 * s2 + 1;
        const h10 = s3 - 2 * s2 + s;
        const h01 = -2 * s3 + 3 * s2;
        const h11 = s3 - s2;
        for (0..width) |c| {
            const v0 = vals[(seg * 3 + 1) * width + c];
            const out0 = vals[(seg * 3 + 2) * width + c];
            const v1 = vals[((seg + 1) * 3 + 1) * width + c];
            const in1 = vals[((seg + 1) * 3) * width + c];
            sample[c] = h00 * v0 + h10 * td * out0 + h01 * v1 + h11 * td * in1;
        }
        try appendKey(a, track, t, sample[0..width]);
    }
}
