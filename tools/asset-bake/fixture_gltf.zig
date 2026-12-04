//! Generates the animation fixtures as glTF text with an embedded base64 buffer, so no third-party asset is needed: a
//! four-sided tube of five rings standing on Y (height 2) skinned to a chain of three joints (base at the origin, mid and tip
//! one unit up each), with the clips `idle` and `wave`. Optional extra clips exercise STEP and CUBICSPLINE resampling.
//! std only; used by the baker tests and by `anim3d-demo`.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Options = struct {
    /// Adds `stepper`: the tip's rotation jumps with STEP interpolation.
    step_clip: bool = false,
    /// Adds `spline`: the mid joint's rotation along a CUBICSPLINE curve.
    spline_clip: bool = false,
    /// Length of `spline` in seconds.
    spline_seconds: f32 = 1,
    /// Adds `pose`: a one-key clip, a still pose.
    pose_clip: bool = false,
    /// Adds a material using a generated PNG stored in a glTF buffer view.
    embedded_image: bool = false,
    /// With `embedded_image`: the material also uses the image as its normal map.
    normal_map: bool = false,
    /// Declares a generated embedded PNG that no material references.
    unused_embedded_image: bool = false,
};

const View = struct { off: usize, len: usize, target: u32 = 0 };
const Acc = struct { view: usize, comp: u32, count: usize, kind: []const u8, normalized: bool = false };

const Builder = struct {
    a: Allocator,
    bin: std.ArrayList(u8) = .empty,
    views: std.ArrayList(View) = .empty,
    accs: std.ArrayList(Acc) = .empty,

    fn data(b: *Builder, bytes: []const u8, target: u32, comp: u32, count: usize, kind: []const u8) !usize {
        while (b.bin.items.len % 4 != 0) try b.bin.append(b.a, 0);
        try b.views.append(b.a, .{ .off = b.bin.items.len, .len = bytes.len, .target = target });
        try b.bin.appendSlice(b.a, bytes);
        try b.accs.append(b.a, .{ .view = b.views.items.len - 1, .comp = comp, .count = count, .kind = kind });
        return b.accs.items.len - 1;
    }

    fn blobView(b: *Builder, bytes: []const u8) !usize {
        while (b.bin.items.len % 4 != 0) try b.bin.append(b.a, 0);
        try b.views.append(b.a, .{ .off = b.bin.items.len, .len = bytes.len });
        try b.bin.appendSlice(b.a, bytes);
        return b.views.items.len - 1;
    }

    fn floats(b: *Builder, vals: []const f32, kind: []const u8, target: u32) !usize {
        const width: usize = if (std.mem.eql(u8, kind, "SCALAR")) 1 else if (std.mem.eql(u8, kind, "VEC3")) 3 else if (std.mem.eql(u8, kind, "VEC4")) 4 else 16;
        return b.data(std.mem.sliceAsBytes(vals), target, 5126, vals.len / width, kind);
    }
};

pub fn rotZ(deg: f32) [4]f32 {
    const h = std.math.degreesToRadians(deg) / 2;
    return .{ 0, 0, @sin(h), @cos(h) };
}

pub const joint_names = [3][]const u8{ "base", "mid", "tip" };

/// Node indices in the file: 0 the tube mesh node, 1 base, 2 mid, 3 tip.
pub fn tubeGltf(a: Allocator, o: Options) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const t = arena.allocator();
    var b: Builder = .{ .a = t };

    // Geometry: five rings at y = 0, 0.5, 1, 1.5, 2 of four corners at radius 0.25.
    const rings = 5;
    var pos: [rings * 4 * 3]f32 = undefined;
    var nrm: [rings * 4 * 3]f32 = undefined;
    var jnt: [rings * 4 * 4]u8 = undefined;
    var wgt: [rings * 4 * 4]f32 = undefined;
    const corner = [4][2]f32{ .{ 1, 0 }, .{ 0, 1 }, .{ -1, 0 }, .{ 0, -1 } };
    // Rings 0, 2, 4 sit on joints 0, 1, 2; rings 1 and 3 blend two joints.
    const ring_weights = [rings][4]f32{ .{ 1, 0, 0, 0 }, .{ 0.5, 0.5, 0, 0 }, .{ 1, 0, 0, 0 }, .{ 0.5, 0.5, 0, 0 }, .{ 1, 0, 0, 0 } };
    const ring_j = [rings][4]u8{ .{ 0, 0, 0, 0 }, .{ 0, 1, 0, 0 }, .{ 1, 0, 0, 0 }, .{ 1, 2, 0, 0 }, .{ 2, 0, 0, 0 } };
    for (0..rings) |r| {
        for (0..4) |c| {
            const v = r * 4 + c;
            pos[v * 3 ..][0..3].* = .{ corner[c][0] * 0.25, @as(f32, @floatFromInt(r)) * 0.5, corner[c][1] * 0.25 };
            nrm[v * 3 ..][0..3].* = .{ corner[c][0], 0, corner[c][1] };
            jnt[v * 4 ..][0..4].* = ring_j[r];
            wgt[v * 4 ..][0..4].* = ring_weights[r];
        }
    }
    var idx: [(rings - 1) * 4 * 6]u16 = undefined;
    var n: usize = 0;
    for (0..rings - 1) |r| {
        for (0..4) |c| {
            const a0: u16 = @intCast(r * 4 + c);
            const a1: u16 = @intCast(r * 4 + (c + 1) % 4);
            const b0: u16 = a0 + 4;
            const b1: u16 = a1 + 4;
            idx[n..][0..6].* = .{ a0, b0, a1, a1, b0, b1 };
            n += 6;
        }
    }
    const a_pos = try b.floats(&pos, "VEC3", 34962);
    const a_nrm = try b.floats(&nrm, "VEC3", 34962);
    const a_jnt = try b.data(&jnt, 34962, 5121, rings * 4, "VEC4");
    const a_wgt = try b.floats(&wgt, "VEC4", 34962);
    const a_idx = try b.data(std.mem.sliceAsBytes(&idx), 34963, 5123, idx.len, "SCALAR");
    var ibm: [3 * 16]f32 = undefined;
    for (0..3) |j| {
        ibm[j * 16 ..][0..16].* = .{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, -@as(f32, @floatFromInt(j)), 0, 1 };
    }
    const a_ibm = try b.floats(&ibm, "MAT4", 0);
    const embedded_image_view = if (o.embedded_image or o.unused_embedded_image) try b.blobView(&.{
        0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0x00, 0x00, 0x0d, 0x49, 0x48, 0x44, 0x52,
        0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x06, 0x00, 0x00, 0x00, 0x1f, 0x15, 0xc4,
        0x89, 0x00, 0x00, 0x00, 0x0d, 0x49, 0x44, 0x41, 0x54, 0x08, 0xd7, 0x63, 0xf8, 0xcf, 0xc0, 0xf0,
        0x1f, 0x00, 0x05, 0x00, 0x01, 0xff, 0x89, 0x99, 0x3d, 0x1d, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45,
        0x4e, 0x44, 0xae, 0x42, 0x60, 0x82,
    }) else 0;

    // Animations.
    const Chan = struct { node: u8, path: []const u8, interp: []const u8, input: usize, output: usize };
    var chans: std.ArrayList(std.ArrayList(Chan)) = .empty;
    var anim_names: std.ArrayList([]const u8) = .empty;
    {
        // idle: 2 s, the mid joint leans 10 degrees and the tip counter-leans.
        var cs: std.ArrayList(Chan) = .empty;
        const times = try b.floats(&.{ 0, 1, 2 }, "SCALAR", 0);
        const mid = rotZ(10);
        const tip = rotZ(-8);
        const o_mid = try b.floats(&(rotZ(0) ++ mid ++ rotZ(0)), "VEC4", 0);
        const o_tip = try b.floats(&(rotZ(0) ++ tip ++ rotZ(0)), "VEC4", 0);
        try cs.append(t, .{ .node = 2, .path = "rotation", .interp = "LINEAR", .input = times, .output = o_mid });
        try cs.append(t, .{ .node = 3, .path = "rotation", .interp = "LINEAR", .input = times, .output = o_tip });
        try chans.append(t, cs);
        try anim_names.append(t, "idle");
    }
    {
        // wave: 1.5 s, the tip swings 40 degrees each way, the mid joint leans 20, the base bobs.
        var cs: std.ArrayList(Chan) = .empty;
        const times = try b.floats(&.{ 0, 0.5, 1, 1.5 }, "SCALAR", 0);
        const o_tip = try b.floats(&(rotZ(0) ++ rotZ(40) ++ rotZ(-40) ++ rotZ(0)), "VEC4", 0);
        const o_mid = try b.floats(&(rotZ(0) ++ rotZ(20) ++ rotZ(20) ++ rotZ(0)), "VEC4", 0);
        const o_base = try b.floats(&.{ 0, 0, 0, 0, 0.1, 0, 0, 0.1, 0, 0, 0, 0 }, "VEC3", 0);
        try cs.append(t, .{ .node = 3, .path = "rotation", .interp = "LINEAR", .input = times, .output = o_tip });
        try cs.append(t, .{ .node = 2, .path = "rotation", .interp = "LINEAR", .input = times, .output = o_mid });
        try cs.append(t, .{ .node = 1, .path = "translation", .interp = "LINEAR", .input = times, .output = o_base });
        try chans.append(t, cs);
        try anim_names.append(t, "wave");
    }
    if (o.step_clip) {
        var cs: std.ArrayList(Chan) = .empty;
        const times = try b.floats(&.{ 0, 1, 2 }, "SCALAR", 0);
        const o_tip = try b.floats(&(rotZ(0) ++ rotZ(30) ++ rotZ(60)), "VEC4", 0);
        try cs.append(t, .{ .node = 3, .path = "rotation", .interp = "STEP", .input = times, .output = o_tip });
        try chans.append(t, cs);
        try anim_names.append(t, "stepper");
    }
    if (o.spline_clip) {
        // CUBICSPLINE: (in tangent, value, out tangent) per key; zero tangents make an ease between the values.
        var cs: std.ArrayList(Chan) = .empty;
        const times = try b.floats(&.{ 0, o.spline_seconds }, "SCALAR", 0);
        const z = [4]f32{ 0, 0, 0, 0 };
        const o_mid = try b.floats(&(z ++ rotZ(0) ++ z ++ z ++ rotZ(60) ++ z), "VEC4", 0);
        try cs.append(t, .{ .node = 2, .path = "rotation", .interp = "CUBICSPLINE", .input = times, .output = o_mid });
        try chans.append(t, cs);
        try anim_names.append(t, "spline");
    }
    if (o.pose_clip) {
        var cs: std.ArrayList(Chan) = .empty;
        const times = try b.floats(&.{0}, "SCALAR", 0);
        const o_mid = try b.floats(&rotZ(45), "VEC4", 0);
        try cs.append(t, .{ .node = 2, .path = "rotation", .interp = "LINEAR", .input = times, .output = o_mid });
        try chans.append(t, cs);
        try anim_names.append(t, "pose");
    }

    // JSON.
    var out: std.Io.Writer.Allocating = .init(t);
    const w = &out.writer;
    try w.writeAll("{\"asset\":{\"version\":\"2.0\"},\"scene\":0,\"scenes\":[{\"nodes\":[0,1]}],\"nodes\":[");
    try w.writeAll("{\"name\":\"tube\",\"mesh\":0,\"skin\":0},");
    try w.writeAll("{\"name\":\"base\",\"children\":[2]},");
    try w.writeAll("{\"name\":\"mid\",\"translation\":[0,1,0],\"children\":[3]},");
    try w.writeAll("{\"name\":\"tip\",\"translation\":[0,1,0]}],");
    if (o.embedded_image) {
        try w.print("\"meshes\":[{{\"name\":\"tube\",\"primitives\":[{{\"attributes\":{{\"POSITION\":{d},\"NORMAL\":{d},\"JOINTS_0\":{d},\"WEIGHTS_0\":{d}}},\"indices\":{d},\"material\":0}}]}}],", .{ a_pos, a_nrm, a_jnt, a_wgt, a_idx });
        try w.writeAll("\"materials\":[{\"name\":\"checker\",\"pbrMetallicRoughness\":{\"baseColorTexture\":{\"index\":0}}");
        if (o.normal_map) try w.writeAll(",\"normalTexture\":{\"index\":0}");
        try w.print("}}],\"textures\":[{{\"source\":0}}],\"images\":[{{\"bufferView\":{d},\"mimeType\":\"image/png\"}}],", .{embedded_image_view});
    } else {
        try w.print("\"meshes\":[{{\"name\":\"tube\",\"primitives\":[{{\"attributes\":{{\"POSITION\":{d},\"NORMAL\":{d},\"JOINTS_0\":{d},\"WEIGHTS_0\":{d}}},\"indices\":{d}}}]}}],", .{ a_pos, a_nrm, a_jnt, a_wgt, a_idx });
        if (o.unused_embedded_image) try w.print("\"images\":[{{\"bufferView\":{d},\"mimeType\":\"image/png\"}}],", .{embedded_image_view});
    }
    try w.print("\"skins\":[{{\"name\":\"tube\",\"joints\":[1,2,3],\"inverseBindMatrices\":{d}}}],", .{a_ibm});
    try w.writeAll("\"animations\":[");
    for (chans.items, anim_names.items, 0..) |cs, name, ai| {
        if (ai != 0) try w.writeAll(",");
        try w.print("{{\"name\":\"{s}\",\"samplers\":[", .{name});
        for (cs.items, 0..) |c, si| {
            if (si != 0) try w.writeAll(",");
            try w.print("{{\"input\":{d},\"output\":{d},\"interpolation\":\"{s}\"}}", .{ c.input, c.output, c.interp });
        }
        try w.writeAll("],\"channels\":[");
        for (cs.items, 0..) |c, si| {
            if (si != 0) try w.writeAll(",");
            try w.print("{{\"sampler\":{d},\"target\":{{\"node\":{d},\"path\":\"{s}\"}}}}", .{ si, c.node, c.path });
        }
        try w.writeAll("]}");
    }
    try w.writeAll("],\"bufferViews\":[");
    for (b.views.items, 0..) |v, i| {
        if (i != 0) try w.writeAll(",");
        try w.print("{{\"buffer\":0,\"byteOffset\":{d},\"byteLength\":{d}", .{ v.off, v.len });
        if (v.target != 0) try w.print(",\"target\":{d}", .{v.target});
        try w.writeAll("}");
    }
    try w.writeAll("],\"accessors\":[");
    for (b.accs.items, 0..) |ac, i| {
        if (i != 0) try w.writeAll(",");
        try w.print("{{\"bufferView\":{d},\"componentType\":{d},\"count\":{d},\"type\":\"{s}\"", .{ ac.view, ac.comp, ac.count, ac.kind });
        // POSITION needs its bounds.
        if (i == a_pos) try w.writeAll(",\"min\":[-0.25,0,-0.25],\"max\":[0.25,2,0.25]");
        try w.writeAll("}");
    }
    while (b.bin.items.len % 4 != 0) try b.bin.append(t, 0);
    const enc = std.base64.standard.Encoder;
    const text = try t.alloc(u8, enc.calcSize(b.bin.items.len));
    _ = enc.encode(text, b.bin.items);
    try w.print("],\"buffers\":[{{\"byteLength\":{d},\"uri\":\"data:application/octet-stream;base64,{s}\"}}]}}", .{ b.bin.items.len, text });
    return a.dupe(u8, out.written());
}

/// A chain of `joints` joints (each one unit above its parent) and one triangle skinned to the last two with 16-bit joint
/// indices, for the wide skin path and the joint limit.
pub fn chainGltf(a: Allocator, joints: u32) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const t = arena.allocator();
    var b: Builder = .{ .a = t };
    const pos = [_]f32{ 0, 0, 0, 1, 0, 0, 0, 1, 0 };
    const nrm = [_]f32{ 0, 0, 1, 0, 0, 1, 0, 0, 1 };
    const last: u16 = @intCast(@min(joints - 1, 65535));
    const prev: u16 = if (last > 0) last - 1 else 0;
    var jnt: [3 * 4]u16 = undefined;
    for (0..3) |v| jnt[v * 4 ..][0..4].* = .{ last, prev, 0, 0 };
    var wgt: [3 * 4]f32 = undefined;
    for (0..3) |v| wgt[v * 4 ..][0..4].* = .{ 0.75, 0.25, 0, 0 };
    const idx = [_]u16{ 0, 1, 2 };
    const a_pos = try b.floats(&pos, "VEC3", 34962);
    const a_nrm = try b.floats(&nrm, "VEC3", 34962);
    const a_jnt = try b.data(std.mem.sliceAsBytes(&jnt), 34962, 5123, 3, "VEC4");
    const a_wgt = try b.floats(&wgt, "VEC4", 34962);
    const a_idx = try b.data(std.mem.sliceAsBytes(&idx), 34963, 5123, 3, "SCALAR");
    const ibm = try t.alloc(f32, joints * 16);
    for (0..joints) |j| ibm[j * 16 ..][0..16].* = .{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, -@as(f32, @floatFromInt(j)), 0, 1 };
    const a_ibm = try b.floats(ibm, "MAT4", 0);

    var out: std.Io.Writer.Allocating = .init(t);
    const w = &out.writer;
    try w.writeAll("{\"asset\":{\"version\":\"2.0\"},\"scene\":0,\"scenes\":[{\"nodes\":[0,1]}],\"nodes\":[{\"name\":\"mesh\",\"mesh\":0,\"skin\":0}");
    for (0..joints) |j| {
        try w.print(",{{\"name\":\"j{d}\"", .{j});
        if (j + 1 < joints) try w.print(",\"children\":[{d}]", .{j + 2});
        if (j > 0) try w.writeAll(",\"translation\":[0,1,0]");
        try w.writeAll("}");
    }
    try w.print("],\"meshes\":[{{\"primitives\":[{{\"attributes\":{{\"POSITION\":{d},\"NORMAL\":{d},\"JOINTS_0\":{d},\"WEIGHTS_0\":{d}}},\"indices\":{d}}}]}}],", .{ a_pos, a_nrm, a_jnt, a_wgt, a_idx });
    try w.writeAll("\"skins\":[{\"joints\":[");
    for (0..joints) |j| {
        if (j != 0) try w.writeAll(",");
        try w.print("{d}", .{j + 1});
    }
    try w.print("],\"inverseBindMatrices\":{d}}}],\"bufferViews\":[", .{a_ibm});
    for (b.views.items, 0..) |v, i| {
        if (i != 0) try w.writeAll(",");
        try w.print("{{\"buffer\":0,\"byteOffset\":{d},\"byteLength\":{d}}}", .{ v.off, v.len });
    }
    try w.writeAll("],\"accessors\":[");
    for (b.accs.items, 0..) |ac, i| {
        if (i != 0) try w.writeAll(",");
        try w.print("{{\"bufferView\":{d},\"componentType\":{d},\"count\":{d},\"type\":\"{s}\"", .{ ac.view, ac.comp, ac.count, ac.kind });
        if (i == a_pos) try w.writeAll(",\"min\":[0,0,0],\"max\":[1,1,0]");
        try w.writeAll("}");
    }
    while (b.bin.items.len % 4 != 0) try b.bin.append(t, 0);
    const enc = std.base64.standard.Encoder;
    const text = try t.alloc(u8, enc.calcSize(b.bin.items.len));
    _ = enc.encode(text, b.bin.items);
    try w.print("],\"buffers\":[{{\"byteLength\":{d},\"uri\":\"data:application/octet-stream;base64,{s}\"}}]}}", .{ b.bin.items.len, text });
    return a.dupe(u8, out.written());
}

// --- The humanoid ---------------------------------------------------------------------------------------------------------

/// Joints of `humanoidGltf` in skin order; the node of joint `j` is `j + 1` (node 0 is the mesh node).
pub const humanoid_joints = [12][]const u8{
    "hips",        "spine",       "chest",       "head",
    "upper_arm_l", "lower_arm_l", "upper_arm_r", "lower_arm_r",
    "upper_leg_l", "lower_leg_l", "upper_leg_r", "lower_leg_r",
};
const humanoid_parent = [12]i8{ -1, 0, 1, 2, 2, 4, 2, 6, 0, 8, 0, 10 };
/// Local translation of each joint in the bind pose (no rotation, no scale).
const humanoid_local = [12][3]f32{
    .{ 0, 0.95, 0 },    .{ 0, 0.15, 0 },  .{ 0, 0.2, 0 },      .{ 0, 0.3, 0 },
    .{ 0.27, 0.18, 0 }, .{ 0, -0.28, 0 }, .{ -0.27, 0.18, 0 }, .{ 0, -0.28, 0 },
    .{ 0.1, -0.05, 0 }, .{ 0, -0.42, 0 }, .{ -0.1, -0.05, 0 }, .{ 0, -0.42, 0 },
};

/// Names, durations (seconds) and loop flags of the humanoid's clips: `idle` and `walk` loop (first and last key equal),
/// `attack` is a one-shot.
pub const humanoid_clip_names = [3][]const u8{ "idle", "walk", "attack" };
pub const humanoid_clip_seconds = [3]f32{ 1.2, 1.0, 0.8 };
/// 12 boxes of 24 vertices (flat normals) and 12 triangles each.
pub const humanoid_vertex_count = 12 * 24;
pub const humanoid_triangle_count = 12 * 12;

const Box = struct {
    center: [3]f32,
    half: [3]f32,
    bone: u8,
    /// Vertices on the box's top (`.top`) or bottom (`.bottom`) side share their weight between `bone` and `parent`, as a
    /// bending joint does; `.none` is rigid.
    blend: enum { none, top, bottom } = .none,
    parent: u8 = 0,
};

const humanoid_boxes = [12]Box{
    .{ .center = .{ 0, 0.95, 0 }, .half = .{ 0.17, 0.10, 0.10 }, .bone = 0 },
    .{ .center = .{ 0, 1.15, 0 }, .half = .{ 0.16, 0.10, 0.09 }, .bone = 1 },
    .{ .center = .{ 0, 1.39, 0 }, .half = .{ 0.19, 0.14, 0.10 }, .bone = 2 },
    .{ .center = .{ 0, 1.70, 0 }, .half = .{ 0.10, 0.10, 0.10 }, .bone = 3, .blend = .bottom, .parent = 2 },
    .{ .center = .{ 0.27, 1.34, 0 }, .half = .{ 0.05, 0.14, 0.05 }, .bone = 4, .blend = .top, .parent = 2 },
    .{ .center = .{ 0.27, 1.06, 0 }, .half = .{ 0.045, 0.14, 0.045 }, .bone = 5, .blend = .top, .parent = 4 },
    .{ .center = .{ -0.27, 1.34, 0 }, .half = .{ 0.05, 0.14, 0.05 }, .bone = 6, .blend = .top, .parent = 2 },
    .{ .center = .{ -0.27, 1.06, 0 }, .half = .{ 0.045, 0.14, 0.045 }, .bone = 7, .blend = .top, .parent = 6 },
    .{ .center = .{ 0.10, 0.69, 0 }, .half = .{ 0.075, 0.21, 0.075 }, .bone = 8, .blend = .top, .parent = 0 },
    .{ .center = .{ 0.10, 0.24, 0 }, .half = .{ 0.065, 0.24, 0.065 }, .bone = 9, .blend = .top, .parent = 8 },
    .{ .center = .{ -0.10, 0.69, 0 }, .half = .{ 0.075, 0.21, 0.075 }, .bone = 10, .blend = .top, .parent = 0 },
    .{ .center = .{ -0.10, 0.24, 0 }, .half = .{ 0.065, 0.24, 0.065 }, .bone = 11, .blend = .top, .parent = 10 },
};

/// Outward normal, then the two in-plane axes with `u x v = n`, so (-,-), (+,-), (+,+), (-,+) is counter-clockwise from outside.
const box_faces = [6][3][3]f32{
    .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } },
    .{ .{ -1, 0, 0 }, .{ 0, 0, 1 }, .{ 0, 1, 0 } },
    .{ .{ 0, 1, 0 }, .{ 0, 0, 1 }, .{ 1, 0, 0 } },
    .{ .{ 0, -1, 0 }, .{ 1, 0, 0 }, .{ 0, 0, 1 } },
    .{ .{ 0, 0, 1 }, .{ 1, 0, 0 }, .{ 0, 1, 0 } },
    .{ .{ 0, 0, -1 }, .{ 0, 1, 0 }, .{ 1, 0, 0 } },
};

const HumanoidChan = struct { node: u8, path: []const u8, input: usize, output: usize };

fn quat(axis: usize, deg: f32) [4]f32 {
    const h = std.math.degreesToRadians(deg) / 2;
    var q = [4]f32{ 0, 0, 0, @cos(h) };
    q[axis] = @sin(h);
    return q;
}

fn addRot(t: Allocator, b: *Builder, cs: *std.ArrayList(HumanoidChan), times: usize, joint: u8, axis: usize, degs: []const f32) !void {
    const vals = try t.alloc(f32, degs.len * 4);
    for (degs, 0..) |d, i| vals[i * 4 ..][0..4].* = quat(axis, d);
    try cs.append(t, .{ .node = joint + 1, .path = "rotation", .input = times, .output = try b.floats(vals, "VEC4", 0) });
}

fn addMove(t: Allocator, b: *Builder, cs: *std.ArrayList(HumanoidChan), times: usize, joint: u8, keys: []const [3]f32) !void {
    const vals = try t.alloc(f32, keys.len * 3);
    for (keys, 0..) |k, i| vals[i * 3 ..][0..3].* = k;
    try cs.append(t, .{ .node = joint + 1, .path = "translation", .input = times, .output = try b.floats(vals, "VEC3", 0) });
}

/// A low-poly standing humanoid, about 1.8 m tall on y = 0 facing +Z: twelve joints (`humanoid_joints`), one flat-shaded box per
/// body part (288 vertices, 144 triangles, no textures; the boxes are rigid to their bone except the vertices at a bending joint,
/// which share their weight 50/50 with the parent bone), and three LINEAR clips: `idle` (1.2 s loop), `walk` (1 s loop, in place,
/// the hips bob) and `attack` (0.8 s, the right arm raises and strikes, the torso twists). Node 0 is the mesh node; joint `j` is
/// node `j + 1`. std only.
pub fn humanoidGltf(a: Allocator) ![]u8 {
    return humanoidGltfWith(a, .none);
}

/// The sword of `humanoidGltfWith`: one box (24 vertices, 12 triangles) in its own mesh (mesh 1, primitive 1), on its own node
/// (node 13, no skin) under the right lower arm's joint node, turned a quarter about X so its blade points forward.
pub const weapon_vertex_count = 24;
pub const weapon_triangle_count = 12;
pub const weapon_node = 13;
pub const weapon_parent_node = 8;
pub const weapon_translation = [3]f32{ 0, -0.3, 0 };
pub const weapon_rotation = [4]f32{ std.math.sqrt1_2, 0, 0, std.math.sqrt1_2 };
/// `Prop.grip`: a grip node (13, no mesh) under the lower right arm's joint node, the sword on node 14 below it, and an empty
/// node 15 below the sword (the sword node has a child of its own).
pub const grip_translation = [3]f32{ 0.1, -0.2, 0 };
pub const grip_rotation = [4]f32{ 0, 0, std.math.sqrt1_2, std.math.sqrt1_2 };

/// What `humanoidGltfWith` adds to the humanoid: a static mesh that a skin does not deform and a crowd bake must carry.
pub const Prop = enum {
    none,
    /// The sword on node 13, a child of the lower right arm's joint node (8).
    hand,
    /// The sword on node 14, below a non-joint grip node (13) that is a child of joint node 8; node 15 is the sword's child.
    grip,
    /// The sword's mesh on joint node 8 itself.
    joint,
    /// `hand`, plus node 14 at the scene root using the sword's mesh again (placed by more than one node) and node 15 at the
    /// scene root using a third mesh (primitive 2) that no joint carries.
    warned,
};

/// `humanoidGltf`, with a prop on the right hand (`prop`).
pub fn humanoidGltfWith(a: Allocator, prop: Prop) ![]u8 {
    return buildHumanoid(a, prop, false);
}

/// The sword-bearing humanoid with emissive eyes attached to the head joint.
pub fn humanoidGltfWithEyes(a: Allocator) ![]u8 {
    return buildHumanoid(a, .hand, true);
}

fn buildHumanoid(a: Allocator, prop: Prop, eyes: bool) ![]u8 {
    const weapon = prop != .none;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const t = arena.allocator();
    var b: Builder = .{ .a = t };

    // World position of every joint in the bind pose, for the inverse bind matrices.
    var world: [12][3]f32 = undefined;
    for (0..12) |j| {
        world[j] = humanoid_local[j];
        if (humanoid_parent[j] >= 0) {
            const p = world[@intCast(humanoid_parent[j])];
            for (0..3) |k| world[j][k] += p[k];
        }
    }

    // Geometry.
    var pos: [humanoid_vertex_count * 3]f32 = undefined;
    var nrm: [humanoid_vertex_count * 3]f32 = undefined;
    var jnt: [humanoid_vertex_count * 4]u8 = undefined;
    var wgt: [humanoid_vertex_count * 4]f32 = undefined;
    var idx: [humanoid_triangle_count * 3]u16 = undefined;
    var lo: [3]f32 = .{ 1e9, 1e9, 1e9 };
    var hi: [3]f32 = .{ -1e9, -1e9, -1e9 };
    var vi: usize = 0;
    for (humanoid_boxes, 0..) |box, bi| {
        for (box_faces, 0..) |face, fi| {
            const first: u16 = @intCast(vi);
            for ([4][2]f32{ .{ -1, -1 }, .{ 1, -1 }, .{ 1, 1 }, .{ -1, 1 } }) |uv| {
                var p: [3]f32 = undefined;
                for (0..3) |k| p[k] = box.center[k] + face[0][k] * box.half[k] + uv[0] * face[1][k] * box.half[k] + uv[1] * face[2][k] * box.half[k];
                pos[vi * 3 ..][0..3].* = p;
                nrm[vi * 3 ..][0..3].* = face[0];
                for (0..3) |k| {
                    lo[k] = @min(lo[k], p[k]);
                    hi[k] = @max(hi[k], p[k]);
                }
                const on_blend = switch (box.blend) {
                    .none => false,
                    .top => p[1] > box.center[1],
                    .bottom => p[1] < box.center[1],
                };
                jnt[vi * 4 ..][0..4].* = .{ box.bone, if (on_blend) box.parent else 0, 0, 0 };
                wgt[vi * 4 ..][0..4].* = if (on_blend) .{ 0.5, 0.5, 0, 0 } else .{ 1, 0, 0, 0 };
                vi += 1;
            }
            const ti = (bi * 6 + fi) * 6;
            idx[ti..][0..6].* = .{ first, first + 1, first + 2, first, first + 2, first + 3 };
        }
    }
    const a_pos = try b.floats(&pos, "VEC3", 34962);
    const a_nrm = try b.floats(&nrm, "VEC3", 34962);
    const a_jnt = try b.data(&jnt, 34962, 5121, humanoid_vertex_count, "VEC4");
    const a_wgt = try b.floats(&wgt, "VEC4", 34962);
    const a_idx = try b.data(std.mem.sliceAsBytes(&idx), 34963, 5123, idx.len, "SCALAR");
    var ibm: [12 * 16]f32 = undefined;
    for (0..12) |j| ibm[j * 16 ..][0..16].* = .{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, -world[j][0], -world[j][1], -world[j][2], 1 };
    const a_ibm = try b.floats(&ibm, "MAT4", 0);
    var wpos: [weapon_vertex_count * 3]f32 = undefined;
    var wnrm: [weapon_vertex_count * 3]f32 = undefined;
    var widx: [weapon_triangle_count * 3]u16 = undefined;
    var wlo: [3]f32 = .{ 1e9, 1e9, 1e9 };
    var whi: [3]f32 = .{ -1e9, -1e9, -1e9 };
    var a_wpos: usize = 0;
    var a_wnrm: usize = 0;
    var a_widx: usize = 0;
    if (weapon) {
        const center = [3]f32{ 0, 0.3, 0 };
        const half = [3]f32{ 0.025, 0.3, 0.025 };
        var wi: usize = 0;
        for (box_faces, 0..) |face, fi| {
            const first: u16 = @intCast(wi);
            for ([4][2]f32{ .{ -1, -1 }, .{ 1, -1 }, .{ 1, 1 }, .{ -1, 1 } }) |uv| {
                var p: [3]f32 = undefined;
                for (0..3) |k| p[k] = center[k] + face[0][k] * half[k] + uv[0] * face[1][k] * half[k] + uv[1] * face[2][k] * half[k];
                wpos[wi * 3 ..][0..3].* = p;
                wnrm[wi * 3 ..][0..3].* = face[0];
                for (0..3) |k| {
                    wlo[k] = @min(wlo[k], p[k]);
                    whi[k] = @max(whi[k], p[k]);
                }
                wi += 1;
            }
            widx[fi * 6 ..][0..6].* = .{ first, first + 1, first + 2, first, first + 2, first + 3 };
        }
        a_wpos = try b.floats(&wpos, "VEC3", 34962);
        a_wnrm = try b.floats(&wnrm, "VEC3", 34962);
        a_widx = try b.data(std.mem.sliceAsBytes(&widx), 34963, 5123, widx.len, "SCALAR");
    }

    var eye_accessors: [3]usize = undefined;
    if (eyes) {
        const positions = [24]f32{
            -0.077, 0.105, 0.104, -0.024, 0.105, 0.104, -0.024, 0.147, 0.104, -0.077, 0.147, 0.104,
            0.024,  0.105, 0.104, 0.077,  0.105, 0.104, 0.077,  0.147, 0.104, 0.024,  0.147, 0.104,
        };
        const normals = [24]f32{ 0, 0, 1, 0, 0, 1, 0, 0, 1, 0, 0, 1, 0, 0, 1, 0, 0, 1, 0, 0, 1, 0, 0, 1 };
        const indices = [12]u16{ 0, 1, 2, 0, 2, 3, 4, 5, 6, 4, 6, 7 };
        eye_accessors = .{
            try b.floats(&positions, "VEC3", 34962),
            try b.floats(&normals, "VEC3", 34962),
            try b.data(std.mem.sliceAsBytes(&indices), 34963, 5123, indices.len, "SCALAR"),
        };
    }

    // Clips. Joint numbers: 0 hips, 1 spine, 2 chest, 3 head, 4/5 upper/lower arm L, 6/7 R, 8/9 upper/lower leg L, 10/11 R.
    var chans: std.ArrayList(std.ArrayList(HumanoidChan)) = .empty;
    const X = 0;
    const Y = 1;
    const Z = 2;
    {
        // idle: a slow sway of the chest, arms and head; every track returns to its first key.
        var cs: std.ArrayList(HumanoidChan) = .empty;
        const times = try b.floats(&.{ 0, 0.3, 0.6, 0.9, 1.2 }, "SCALAR", 0);
        try addRot(t, &b, &cs, times, 2, Z, &.{ 0, 2, 0, -2, 0 });
        try addRot(t, &b, &cs, times, 1, X, &.{ 0, 1.5, 0, 1.5, 0 });
        try addRot(t, &b, &cs, times, 4, Z, &.{ 0, -3, 0, -3, 0 });
        try addRot(t, &b, &cs, times, 6, Z, &.{ 0, 3, 0, 3, 0 });
        try addRot(t, &b, &cs, times, 3, Y, &.{ 0, 4, 0, -4, 0 });
        try chans.append(t, cs);
    }
    {
        // walk: legs and arms swing in opposition, the knees bend on the forward swing, the hips bob; the root stays in place.
        var cs: std.ArrayList(HumanoidChan) = .empty;
        const times = try b.floats(&.{ 0, 0.25, 0.5, 0.75, 1.0 }, "SCALAR", 0);
        try addMove(t, &b, &cs, times, 0, &.{ .{ 0, 0.95, 0 }, .{ 0, 0.97, 0 }, .{ 0, 0.95, 0 }, .{ 0, 0.97, 0 }, .{ 0, 0.95, 0 } });
        try addRot(t, &b, &cs, times, 8, X, &.{ -25, 0, 25, 0, -25 });
        try addRot(t, &b, &cs, times, 10, X, &.{ 25, 0, -25, 0, 25 });
        try addRot(t, &b, &cs, times, 9, X, &.{ 5, 5, 5, 35, 5 });
        try addRot(t, &b, &cs, times, 11, X, &.{ 5, 35, 5, 5, 5 });
        try addRot(t, &b, &cs, times, 4, X, &.{ 25, 0, -25, 0, 25 });
        try addRot(t, &b, &cs, times, 6, X, &.{ -25, 0, 25, 0, -25 });
        try addRot(t, &b, &cs, times, 5, X, &.{ -10, -5, -10, -20, -10 });
        try addRot(t, &b, &cs, times, 7, X, &.{ -10, -20, -10, -5, -10 });
        try addRot(t, &b, &cs, times, 2, Y, &.{ 3, 0, -3, 0, 3 });
        try chans.append(t, cs);
    }
    {
        // attack: the right arm raises, strikes forward and falls back while the torso winds up and twists through.
        var cs: std.ArrayList(HumanoidChan) = .empty;
        const times = try b.floats(&.{ 0, 0.2, 0.35, 0.5, 0.8 }, "SCALAR", 0);
        try addRot(t, &b, &cs, times, 6, X, &.{ 0, -150, -70, -80, 0 });
        try addRot(t, &b, &cs, times, 7, X, &.{ 0, -30, -5, -10, 0 });
        try addRot(t, &b, &cs, times, 2, Y, &.{ 0, -15, 20, 15, 0 });
        try addRot(t, &b, &cs, times, 1, X, &.{ 0, -5, 12, 8, 0 });
        try addRot(t, &b, &cs, times, 4, X, &.{ 0, 10, -10, -5, 0 });
        try addMove(t, &b, &cs, times, 0, &.{ .{ 0, 0.95, 0 }, .{ 0, 0.95, -0.05 }, .{ 0, 0.93, 0.12 }, .{ 0, 0.94, 0.08 }, .{ 0, 0.95, 0 } });
        try chans.append(t, cs);
    }

    // JSON.
    var out: std.Io.Writer.Allocating = .init(t);
    const w = &out.writer;
    try w.writeAll("{\"asset\":{\"version\":\"2.0\"},\"scene\":0,\"scenes\":[{\"nodes\":[0,1");
    if (prop == .warned) try w.writeAll(",14,15");
    try w.writeAll("]}],\"nodes\":[{\"name\":\"humanoid\",\"mesh\":0,\"skin\":0}");
    for (0..12) |j| {
        try w.print(",{{\"name\":\"{s}\",\"translation\":[{d},{d},{d}]", .{ humanoid_joints[j], humanoid_local[j][0], humanoid_local[j][1], humanoid_local[j][2] });
        if (prop == .joint and j + 1 == weapon_parent_node) try w.writeAll(",\"mesh\":1");
        if (eyes and j == 3) try w.writeAll(",\"mesh\":2");
        var first = true;
        for (0..12) |c| if (humanoid_parent[c] == @as(i8, @intCast(j))) {
            try w.writeAll(if (first) ",\"children\":[" else ",");
            try w.print("{d}", .{c + 1});
            first = false;
        };
        if ((prop == .hand or prop == .grip or prop == .warned) and j + 1 == weapon_parent_node) {
            try w.writeAll(if (first) ",\"children\":[" else ",");
            try w.print("{d}", .{@as(u32, weapon_node)});
            first = false;
        }
        if (!first) try w.writeAll("]");
        try w.writeAll("}");
    }
    const sword_trs = .{ weapon_translation[0], weapon_translation[1], weapon_translation[2], weapon_rotation[0], weapon_rotation[1], weapon_rotation[2], weapon_rotation[3] };
    switch (prop) {
        .none, .joint => {},
        .hand => try w.print(",{{\"name\":\"sword\",\"mesh\":1,\"translation\":[{d},{d},{d}],\"rotation\":[{d},{d},{d},{d}]}}", sword_trs),
        .grip => {
            try w.print(",{{\"name\":\"grip\",\"translation\":[{d},{d},{d}],\"rotation\":[{d},{d},{d},{d}],\"children\":[14]}}", .{ grip_translation[0], grip_translation[1], grip_translation[2], grip_rotation[0], grip_rotation[1], grip_rotation[2], grip_rotation[3] });
            try w.print(",{{\"name\":\"sword\",\"mesh\":1,\"translation\":[{d},{d},{d}],\"rotation\":[{d},{d},{d},{d}],\"children\":[15]}}", sword_trs);
            try w.writeAll(",{\"name\":\"tip\",\"translation\":[0,0.6,0]}");
        },
        .warned => {
            try w.print(",{{\"name\":\"sword\",\"mesh\":1,\"translation\":[{d},{d},{d}],\"rotation\":[{d},{d},{d},{d}]}}", sword_trs);
            try w.writeAll(",{\"name\":\"spare\",\"mesh\":1,\"translation\":[1,0,0]},{\"name\":\"stray\",\"mesh\":2,\"translation\":[-1,0,0]}");
        },
    }
    try w.print("],\"meshes\":[{{\"name\":\"humanoid\",\"primitives\":[{{\"attributes\":{{\"POSITION\":{d},\"NORMAL\":{d},\"JOINTS_0\":{d},\"WEIGHTS_0\":{d}}},\"indices\":{d}}}]}}", .{ a_pos, a_nrm, a_jnt, a_wgt, a_idx });
    if (weapon) try w.print(",{{\"name\":\"sword\",\"primitives\":[{{\"attributes\":{{\"POSITION\":{d},\"NORMAL\":{d}}},\"indices\":{d}}}]}}", .{ a_wpos, a_wnrm, a_widx });
    if (prop == .warned) try w.print(",{{\"name\":\"stray\",\"primitives\":[{{\"attributes\":{{\"POSITION\":{d},\"NORMAL\":{d}}},\"indices\":{d}}}]}}", .{ a_wpos, a_wnrm, a_widx });
    if (eyes) try w.print(",{{\"name\":\"eyes\",\"primitives\":[{{\"attributes\":{{\"POSITION\":{d},\"NORMAL\":{d}}},\"indices\":{d},\"material\":0}}]}}", .{ eye_accessors[0], eye_accessors[1], eye_accessors[2] });
    try w.writeAll("],");
    if (eyes) try w.writeAll("\"materials\":[{\"emissiveFactor\":[0.06,0.55,0.8],\"pbrMetallicRoughness\":{\"baseColorFactor\":[0.02,0.02,0.02,1]}}],");
    try w.writeAll("\"skins\":[{\"name\":\"humanoid\",\"joints\":[");
    for (0..12) |j| try w.print("{s}{d}", .{ if (j == 0) "" else ",", j + 1 });
    try w.print("],\"inverseBindMatrices\":{d}}}],\"animations\":[", .{a_ibm});
    for (chans.items, humanoid_clip_names, 0..) |cs, name, ai| {
        if (ai != 0) try w.writeAll(",");
        try w.print("{{\"name\":\"{s}\",\"samplers\":[", .{name});
        for (cs.items, 0..) |c, si| try w.print("{s}{{\"input\":{d},\"output\":{d},\"interpolation\":\"LINEAR\"}}", .{ if (si == 0) "" else ",", c.input, c.output });
        try w.writeAll("],\"channels\":[");
        for (cs.items, 0..) |c, si| try w.print("{s}{{\"sampler\":{d},\"target\":{{\"node\":{d},\"path\":\"{s}\"}}}}", .{ if (si == 0) "" else ",", si, c.node, c.path });
        try w.writeAll("]}");
    }
    try w.writeAll("],\"bufferViews\":[");
    for (b.views.items, 0..) |v, i| {
        if (i != 0) try w.writeAll(",");
        try w.print("{{\"buffer\":0,\"byteOffset\":{d},\"byteLength\":{d}", .{ v.off, v.len });
        if (v.target != 0) try w.print(",\"target\":{d}", .{v.target});
        try w.writeAll("}");
    }
    try w.writeAll("],\"accessors\":[");
    for (b.accs.items, 0..) |ac, i| {
        if (i != 0) try w.writeAll(",");
        try w.print("{{\"bufferView\":{d},\"componentType\":{d},\"count\":{d},\"type\":\"{s}\"", .{ ac.view, ac.comp, ac.count, ac.kind });
        if (eyes and i == eye_accessors[0]) try w.writeAll(",\"min\":[-0.077,0.105,0.104],\"max\":[0.077,0.147,0.104]");
        if (i == a_pos) try w.print(",\"min\":[{d},{d},{d}],\"max\":[{d},{d},{d}]", .{ lo[0], lo[1], lo[2], hi[0], hi[1], hi[2] });
        if (weapon and i == a_wpos) try w.print(",\"min\":[{d},{d},{d}],\"max\":[{d},{d},{d}]", .{ wlo[0], wlo[1], wlo[2], whi[0], whi[1], whi[2] });
        try w.writeAll("}");
    }
    while (b.bin.items.len % 4 != 0) try b.bin.append(t, 0);
    const enc = std.base64.standard.Encoder;
    const text = try t.alloc(u8, enc.calcSize(b.bin.items.len));
    _ = enc.encode(text, b.bin.items);
    try w.print("],\"buffers\":[{{\"byteLength\":{d},\"uri\":\"data:application/octet-stream;base64,{s}\"}}]}}", .{ b.bin.items.len, text });
    return a.dupe(u8, out.written());
}

test "the humanoid fixture matches the original bytes for every prop" {
    const a = std.testing.allocator;
    for (std.enums.values(Prop)) |prop| {
        // SHA-256 of the unmodified fixture output at 95af5b2.
        const expected = switch (prop) {
            .none => "9401ff457146cc3b444c0735400360776f311c39f746f9f75d361914276da7d3",
            .hand => "06ed30941749eca7e477bf73badd0ee4d5bcee1d095cd02895eaa16a4348d200",
            .grip => "f66f174e50317bae5953b0d8199081a11e6898b91a1434b06a9e43ffd6cedb4b",
            .joint => "3e7315fe6dbf6c801f73fbfa8e2906fc0324b01794ee0c984d4a01ee26f6cbd7",
            .warned => "2e90b602aaccd9f2fef7d8dc80c7b9b455b8deaffcc4765a849a7c0cbfd3fd98",
        };
        const bytes = try humanoidGltfWith(a, prop);
        defer a.free(bytes);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
        const actual = std.fmt.bytesToHex(digest, .lower);
        errdefer std.debug.print("humanoid fixture prop: {s}\n", .{@tagName(prop)});
        try std.testing.expectEqualStrings(expected, &actual);
    }
}

test "the humanoid fixture is valid JSON with the expected rig" {
    const a = std.testing.allocator;
    const text = try humanoidGltf(a);
    defer a.free(text);
    var parsed = try std.json.parseFromSlice(std.json.Value, a, text, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqual(@as(usize, 13), root.get("nodes").?.array.items.len);
    try std.testing.expectEqual(@as(usize, 1), root.get("skins").?.array.items.len);
    try std.testing.expectEqual(@as(usize, 12), root.get("skins").?.array.items[0].object.get("joints").?.array.items.len);
    const anims = root.get("animations").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), anims.len);
    for (anims, humanoid_clip_names) |an, name| try std.testing.expectEqualStrings(name, an.object.get("name").?.string);
    // Deterministic.
    const again = try humanoidGltf(a);
    defer a.free(again);
    try std.testing.expectEqualStrings(text, again);
}

test "the fixture is valid JSON" {
    const a = std.testing.allocator;
    const text = try tubeGltf(a, .{ .step_clip = true, .spline_clip = true, .pose_clip = true });
    defer a.free(text);
    var parsed = try std.json.parseFromSlice(std.json.Value, a, text, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 5), parsed.value.object.get("animations").?.array.items.len);
}
