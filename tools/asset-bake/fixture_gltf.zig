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
    try w.print("\"meshes\":[{{\"name\":\"tube\",\"primitives\":[{{\"attributes\":{{\"POSITION\":{d},\"NORMAL\":{d},\"JOINTS_0\":{d},\"WEIGHTS_0\":{d}}},\"indices\":{d}}}]}}],", .{ a_pos, a_nrm, a_jnt, a_wgt, a_idx });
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

test "the fixture is valid JSON" {
    const a = std.testing.allocator;
    const text = try tubeGltf(a, .{ .step_clip = true, .spline_clip = true, .pose_clip = true });
    defer a.free(text);
    var parsed = try std.json.parseFromSlice(std.json.Value, a, text, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 5), parsed.value.object.get("animations").?.array.items.len);
}
