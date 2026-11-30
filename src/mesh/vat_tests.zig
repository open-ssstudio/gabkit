//! GKVT tests: round trip, codecs, the layout pin, every malformed-input class, playback, binding to a mesh.

const std = @import("std");
const mesh = @import("root.zig");
const vat = mesh.vat;
const f = mesh.format;
const w = mesh.write;
const Vat = vat.Vat;

const sample_prims = [_]vat.PrimIn{ .{ .mesh_primitive = 1, .vertex_count = 3 }, .{ .mesh_primitive = 3, .vertex_count = 2 } };
const sample_clips = [_]vat.ClipIn{
    .{ .name = "idle", .frame_count = 4, .fps = 4, .loop = true, .aabb_min = .{ -1, 0, -1 }, .aabb_max = .{ 1, 2, 1 } },
    .{ .name = "hit", .frame_count = 3, .fps = 2, .loop = false, .aabb_min = .{ -2, 0, -1 }, .aabb_max = .{ 1, 2, 3 } },
};
const bound_min: [3]f32 = .{ -2, -1, -1 };
const bound_max: [3]f32 = .{ 2, 3, 3 };

fn sampleTexel(i: usize) [4]u16 {
    const k: u16 = @intCast(i);
    return .{ k * 1000 + 1, k * 777 + 2, 65535 - k * 13, vat.encodeNormal(.{ 0, 1, 0 }) + k };
}

/// Two primitives (3 and 2 vertices), two clips (4 + 3 frames), 35 texels.
fn sample(a: std.mem.Allocator) ![]u8 {
    var texels: [35][4]u16 = undefined;
    for (&texels, 0..) |*t, i| t.* = sampleTexel(i);
    return vat.build(a, .{
        .mesh_hash = 0x0123_4567_89AB_CDEF,
        .prims = &sample_prims,
        .clips = &sample_clips,
        .bound_min = bound_min,
        .bound_max = bound_max,
        .max_size = 256,
        .texels = &texels,
    });
}

fn mutated(a: std.mem.Allocator, blob: []const u8, off: usize, comptime T: type, v: T) ![]u8 {
    const copy = try a.dupe(u8, blob);
    std.mem.writeInt(T, copy[off..][0..@sizeOf(T)], v, .little);
    return copy;
}

fn expectParseError(blob: []const u8, off: usize, comptime T: type, v: T, want: anyerror) !void {
    const copy = try mutated(std.testing.allocator, blob, off, T, v);
    defer std.testing.allocator.free(copy);
    try std.testing.expectError(want, Vat.parse(copy));
}

fn bits(x: f32) u32 {
    return @bitCast(x);
}

test "round trip" {
    const a = std.testing.allocator;
    const blob = try sample(a);
    defer a.free(blob);
    const v = try Vat.parse(blob);
    try std.testing.expectEqual(@as(u16, 1), v.version);
    try std.testing.expectEqual(@as(u32, 5), v.vertex_count);
    try std.testing.expectEqual(@as(u32, 2), v.prim_count);
    try std.testing.expectEqual(@as(u32, 2), v.clip_count);
    try std.testing.expectEqual(@as(u32, 7), v.frame_count);
    // 35 texels: sqrt 5.9 -> 6 -> 8 wide, ceil(35 / 8) = 5 high.
    try std.testing.expectEqual(@as(u32, 8), v.tex_width);
    try std.testing.expectEqual(@as(u32, 5), v.tex_height);
    try std.testing.expectEqual(@as(u64, 0x0123_4567_89AB_CDEF), v.mesh_hash);
    try std.testing.expectEqual(bound_min, v.bound_min);
    try std.testing.expectEqual(bound_max, v.bound_max);
    try std.testing.expectEqual(@as(usize, 8 * 5 * 8), v.texels().len);
    try std.testing.expectEqual(@as(usize, 0), blob.len % vat.alignment);

    const p1 = v.prim(1);
    try std.testing.expectEqual(@as(u32, 3), p1.mesh_primitive);
    try std.testing.expectEqual(@as(u32, 2), p1.vertex_count);
    try std.testing.expectEqual(@as(u32, 3), p1.vertex_base);
    try std.testing.expectEqual(@as(u32, 0), v.prim(0).vertex_base);

    const c0 = v.clip(0);
    try std.testing.expectEqualStrings("idle", c0.name);
    try std.testing.expectEqual(@as(u32, 0), c0.start_frame);
    try std.testing.expectEqual(@as(u32, 4), c0.frame_count);
    try std.testing.expectEqual(@as(f32, 4), c0.fps);
    try std.testing.expect(c0.loop);
    try std.testing.expectEqual([3]f32{ -1, 0, -1 }, c0.aabb_min);
    const c1 = v.clip(1);
    try std.testing.expectEqualStrings("hit", c1.name);
    try std.testing.expectEqual(@as(u32, 4), c1.start_frame);
    try std.testing.expectEqual(@as(u32, 3), c1.frame_count);
    try std.testing.expect(!c1.loop);
    try std.testing.expectEqual(@as(f32, 2), c1.fps);
    try std.testing.expectEqual([3]f32{ 1, 2, 3 }, c1.aabb_max);
    try std.testing.expectEqual(@as(?u32, 1), v.findClip("hit"));
    try std.testing.expectEqual(@as(?u32, null), v.findClip("nope"));

    for (0..35) |i| try std.testing.expectEqual(sampleTexel(i), v.texel(i));
    // The unused tail is zero.
    for (35..40) |i| try std.testing.expectEqual([4]u16{ 0, 0, 0, 0 }, v.texel(i));
    // The stored bytes are little-endian u16 x4 per texel.
    try std.testing.expectEqual(@as(u8, 1000 + 1 & 0xFF), v.texels()[8 + 0]);
    try std.testing.expectEqual(@as(u8, (1000 + 1) >> 8), v.texels()[8 + 1]);

    // decode: frame 2, vertex 4 is texel 2 * 5 + 4.
    const d = v.decode(2, 4);
    const t = sampleTexel(14);
    for (0..3) |k| {
        const want = bound_min[k] + @as(f32, @floatFromInt(t[k])) / 65535 * (bound_max[k] - bound_min[k]);
        try std.testing.expectEqual(want, d.position[k]);
    }
    const n = vat.decodeNormal(t[3]);
    try std.testing.expectEqual(n, d.normal);
}

test "an unaligned blob parses" {
    const a = std.testing.allocator;
    const blob = try sample(a);
    defer a.free(blob);
    const shifted = try a.alloc(u8, blob.len + 1);
    defer a.free(shifted);
    @memcpy(shifted[1..], blob);
    const v = try Vat.parse(shifted[1..]);
    try std.testing.expectEqual(sampleTexel(9), v.texel(9));
}

test "same description gives the same bytes" {
    const a = std.testing.allocator;
    const x = try sample(a);
    defer a.free(x);
    const y = try sample(a);
    defer a.free(y);
    try std.testing.expectEqualSlices(u8, x, y);
}

test "layout is pinned" {
    const a = std.testing.allocator;
    const blob = try sample(a);
    defer a.free(blob);
    try std.testing.expectEqual(@as(usize, 96), vat.header_size);
    try std.testing.expectEqual(@as(usize, 16), vat.prim_size);
    try std.testing.expectEqual(@as(usize, 64), vat.clip_size);
    try std.testing.expectEqualSlices(u8, "GKVT", blob[0..4]);
    const v = try Vat.parse(blob);
    try std.testing.expectEqual(@as(u32, 96), v.prims_off);
    try std.testing.expectEqual(@as(u32, 96 + 2 * 16), v.clips_off);
    try std.testing.expectEqual(@as(u32, 96 + 2 * 16 + 2 * 64), v.strings_off);
    try std.testing.expectEqual(@as(u32, 7), v.strings_len);
    try std.testing.expectEqual(@as(u32, 272), v.data_off);
    try std.testing.expectEqual(@as(usize, 272 + 320), blob.len);
}

test "normal codec" {
    // Axes and diagonals, then a sweep of the sphere: every component within the 8-bit octahedral error.
    const axes = [_][3]f32{ .{ 1, 0, 0 }, .{ -1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, -1, 0 }, .{ 0, 0, 1 }, .{ 0, 0, -1 } };
    for (axes) |n| {
        const d = vat.decodeNormal(vat.encodeNormal(n));
        for (0..3) |k| try std.testing.expectApproxEqAbs(n[k], d[k], 0.02);
    }
    try std.testing.expectEqual(@as(u16, 0xFFFF), vat.encodeNormal(.{ 0, 0, -1 }));
    var worst: f32 = 0;
    var i: u32 = 0;
    while (i <= 40) : (i += 1) {
        var j: u32 = 0;
        while (j < 80) : (j += 1) {
            const th = std.math.pi * @as(f32, @floatFromInt(i)) / 40;
            const ph = 2 * std.math.pi * @as(f32, @floatFromInt(j)) / 80;
            const n: [3]f32 = .{ @sin(th) * @cos(ph), @sin(th) * @sin(ph), @cos(th) };
            const d = vat.decodeNormal(vat.encodeNormal(n));
            const len = @sqrt(d[0] * d[0] + d[1] * d[1] + d[2] * d[2]);
            try std.testing.expectApproxEqAbs(@as(f32, 1), len, 1e-5);
            for (0..3) |k| worst = @max(worst, @abs(n[k] - d[k]));
        }
    }
    try std.testing.expect(worst < 0.02);
    // Degenerate input encodes +Z; every code decodes to a unit vector.
    try std.testing.expectEqual(vat.encodeNormal(.{ 0, 0, 1 }), vat.encodeNormal(.{ 0, 0, 0 }));
    try std.testing.expectEqual(vat.encodeNormal(.{ 0, 0, 1 }), vat.encodeNormal(.{ std.math.nan(f32), 0, 0 }));
    var code: u32 = 0;
    while (code <= 0xFFFF) : (code += 1) {
        const d = vat.decodeNormal(@intCast(code));
        try std.testing.expectApproxEqAbs(@as(f32, 1), @sqrt(d[0] * d[0] + d[1] * d[1] + d[2] * d[2]), 1e-5);
    }
}

test "position codec" {
    const lo: [3]f32 = .{ -1, 0, 5 };
    const hi: [3]f32 = .{ 3, 10, 5 };
    try std.testing.expectEqual([3]u16{ 0, 0, 0 }, vat.quantizePosition(lo, hi, lo));
    try std.testing.expectEqual([3]u16{ 65535, 65535, 0 }, vat.quantizePosition(lo, hi, .{ 3, 10, 5 }));
    // Outside the box clamps; a degenerate axis encodes 0.
    try std.testing.expectEqual([3]u16{ 0, 65535, 0 }, vat.quantizePosition(lo, hi, .{ -9, 99, 7 }));
    const p: [3]f32 = .{ 0.37, 6.1, 5 };
    const back = vat.dequantizePosition(lo, hi, vat.quantizePosition(lo, hi, p));
    try std.testing.expectApproxEqAbs(p[0], back[0], 4.0 / 65535.0 / 2.0 + 1e-6);
    try std.testing.expectApproxEqAbs(p[1], back[1], 10.0 / 65535.0 / 2.0 + 1e-6);
    try std.testing.expectEqual(@as(f32, 5), back[2]);
}

test "texture size" {
    try std.testing.expectEqual([2]u32{ 1, 1 }, vat.textureSize(1, 256).?);
    try std.testing.expectEqual([2]u32{ 8, 5 }, vat.textureSize(35, 256).?);
    try std.testing.expectEqual([2]u32{ 256, 256 }, vat.textureSize(256 * 256, 256).?);
    try std.testing.expectEqual(@as(?[2]u32, null), vat.textureSize(256 * 256 + 1, 256));
    // A limit that is not a power of two clamps the width and still fits up to limit^2.
    try std.testing.expectEqual([2]u32{ 300, 300 }, vat.textureSize(300 * 300, 300).?);
    try std.testing.expectEqual(@as(?[2]u32, null), vat.textureSize(300 * 300 + 1, 300));
    try std.testing.expectEqual([2]u32{ 4096, 4096 }, vat.textureSize(4096 * 4096, 4096).?);
    try std.testing.expectEqual([2]u32{ 16384, 16384 }, vat.textureSize(16384 * 16384, 16384).?);
    try std.testing.expectEqual(@as(?[2]u32, null), vat.textureSize(0, 256));
    try std.testing.expectEqual(@as(?[2]u32, null), vat.textureSize(10, 16385));
    // Every size up to a few thousand fits its own limit.
    var n: u64 = 1;
    while (n < 5000) : (n += 7) {
        const s = vat.textureSize(n, 256).?;
        try std.testing.expect(@as(u64, s[0]) * s[1] >= n and s[0] <= 256 and s[1] <= 256);
    }
}

test "every truncation is rejected" {
    const a = std.testing.allocator;
    const blob = try sample(a);
    defer a.free(blob);
    var n: usize = 0;
    while (n < blob.len) : (n += 1) {
        if (Vat.parse(blob[0..n])) |_| return error.TestExpectedError else |_| {}
    }
    // Every length of the header alone is truncated.
    n = 0;
    while (n < vat.header_size) : (n += 1) try std.testing.expectError(error.CorruptData, Vat.parse(blob[0..n]));
    // One byte more than the blob is a size mismatch.
    const longer = try a.alloc(u8, blob.len + 1);
    defer a.free(longer);
    @memcpy(longer[0..blob.len], blob);
    longer[blob.len] = 0;
    try std.testing.expectError(error.BadSize, Vat.parse(longer));
}

test "bad headers name their error" {
    const a = std.testing.allocator;
    const blob = try sample(a);
    defer a.free(blob);
    const size: u32 = @intCast(blob.len);
    try expectParseError(blob, 0, u8, 'X', error.CorruptData);
    try expectParseError(blob, 4, u16, 0, error.VersionMismatch);
    try expectParseError(blob, 4, u16, 2, error.VersionMismatch);
    try expectParseError(blob, 4, u16, 0xFFFF, error.VersionMismatch);
    try expectParseError(blob, 6, u16, 1, error.BadFlags);
    try expectParseError(blob, 8, u32, size + 16, error.BadSize);
    try expectParseError(blob, 8, u32, size - 1, error.BadSize);
    // Zero counts.
    try expectParseError(blob, 12, u32, 0, error.BadValue);
    try expectParseError(blob, 16, u32, 0, error.BadValue);
    try expectParseError(blob, 20, u32, 0, error.BadValue);
    try expectParseError(blob, 24, u32, 0, error.BadValue);
    try expectParseError(blob, 24, u32, vat.max_frames + 1, error.BadValue);
    // Counts that disagree with the sections.
    try expectParseError(blob, 16, u32, 3, error.BadOffset);
    try expectParseError(blob, 20, u32, 3, error.BadOffset);
    try expectParseError(blob, 16, u32, 0x7FFF_FFFF, error.CorruptData);
    // Texture dimensions.
    try expectParseError(blob, 28, u32, 0, error.BadTexture);
    try expectParseError(blob, 32, u32, 0, error.BadTexture);
    try expectParseError(blob, 28, u32, vat.max_texture_side + 1, error.BadTexture);
    try expectParseError(blob, 32, u32, vat.max_texture_side + 1, error.BadTexture);
    try expectParseError(blob, 28, u32, 4, error.BadTexture); // 4 x 5 < 35 texels
    try expectParseError(blob, 28, u32, 16, error.BadSize); // data length is not width * height * 8
    try expectParseError(blob, 32, u32, 4, error.BadTexture);
    try expectParseError(blob, 32, u32, 6, error.BadSize);
    // Section offsets and the string table.
    try expectParseError(blob, 36, u32, 112, error.BadOffset);
    try expectParseError(blob, 36, u32, 0, error.BadOffset);
    try expectParseError(blob, 40, u32, 144, error.BadOffset);
    try expectParseError(blob, 44, u32, 0xFFFF_FFF0, error.BadOffset);
    try expectParseError(blob, 48, u32, 100, error.BadOffset);
    try expectParseError(blob, 48, u32, 0xFFFF_FFF0, error.CorruptData);
    try expectParseError(blob, 52, u32, 256, error.BadOffset);
    try expectParseError(blob, 52, u32, 288, error.BadOffset);
    try expectParseError(blob, 52, u32, 0xFFFF_FFF0, error.BadOffset);
    // Bounds: not finite, not ordered.
    try expectParseError(blob, 64, u32, bits(std.math.nan(f32)), error.BadValue);
    try expectParseError(blob, 68, u32, bits(std.math.inf(f32)), error.BadValue);
    try expectParseError(blob, 80, u32, bits(-std.math.inf(f32)), error.BadValue);
    try expectParseError(blob, 64, u32, bits(1e9), error.BadValue); // min.x above max.x
    try expectParseError(blob, 84, u32, bits(-9), error.BadValue); // max.z below min.z
    // Reserved bytes.
    try expectParseError(blob, 88, u8, 1, error.BadReserved);
    try expectParseError(blob, 95, u8, 1, error.BadReserved);
}

test "bad primitive entries" {
    const a = std.testing.allocator;
    const blob = try sample(a);
    defer a.free(blob);
    const p0 = 96;
    const p1 = 96 + 16;
    try expectParseError(blob, p1 + 0, u32, 1, error.BadPrimitive); // not after the previous mesh primitive
    try expectParseError(blob, p1 + 0, u32, 0, error.BadPrimitive);
    try expectParseError(blob, p0 + 4, u32, 0, error.BadPrimitive); // empty
    try expectParseError(blob, p1 + 4, u32, 0, error.BadPrimitive);
    try expectParseError(blob, p0 + 4, u32, 4, error.BadPrimitive); // bases and the total no longer add up
    try expectParseError(blob, p1 + 4, u32, 5, error.BadPrimitive);
    try expectParseError(blob, p0 + 4, u32, 0xFFFF_FFFF, error.BadPrimitive);
    try expectParseError(blob, p0 + 8, u32, 1, error.BadPrimitive); // base must be cumulative
    try expectParseError(blob, p1 + 8, u32, 2, error.BadPrimitive);
    try expectParseError(blob, p1 + 8, u32, 0, error.BadPrimitive);
    try expectParseError(blob, p0 + 12, u32, 1, error.BadReserved);
    try expectParseError(blob, p1 + 15, u8, 1, error.BadReserved);
}

test "bad clip entries" {
    const a = std.testing.allocator;
    const blob = try sample(a);
    defer a.free(blob);
    const c0 = 96 + 2 * 16;
    const c1 = c0 + 64;
    try expectParseError(blob, c0 + 0, u32, 5, error.BadRange); // name past the string table
    try expectParseError(blob, c0 + 4, u32, 8, error.BadRange);
    try expectParseError(blob, c1 + 0, u32, 0xFFFF_FFFF, error.BadRange);
    try expectParseError(blob, c1 + 4, u32, 0xFFFF_FFFF, error.BadRange);
    // Frames are contiguous in table order.
    try expectParseError(blob, c0 + 8, u32, 1, error.BadClip);
    try expectParseError(blob, c1 + 8, u32, 3, error.BadClip);
    try expectParseError(blob, c1 + 8, u32, 5, error.BadClip);
    try expectParseError(blob, c0 + 12, u32, 0, error.BadClip);
    try expectParseError(blob, c1 + 12, u32, 0, error.BadClip);
    try expectParseError(blob, c1 + 12, u32, 2, error.BadClip); // sum 6 != 7
    try expectParseError(blob, c1 + 12, u32, 4, error.BadClip); // past the frame count
    try expectParseError(blob, c0 + 12, u32, 0xFFFF_FFFF, error.BadClip);
    // Rates.
    try expectParseError(blob, c0 + 16, u32, bits(0), error.BadValue);
    try expectParseError(blob, c0 + 16, u32, bits(-1), error.BadValue);
    try expectParseError(blob, c1 + 16, u32, bits(std.math.nan(f32)), error.BadValue);
    try expectParseError(blob, c1 + 16, u32, bits(std.math.inf(f32)), error.BadValue);
    try expectParseError(blob, c1 + 16, u32, bits(-std.math.inf(f32)), error.BadValue);
    // Flags and bounds.
    try expectParseError(blob, c0 + 20, u32, 2, error.BadFlags);
    try expectParseError(blob, c1 + 20, u32, 0x8000_0001, error.BadFlags);
    try expectParseError(blob, c0 + 24, u32, bits(9), error.BadValue); // min.x above max.x
    try expectParseError(blob, c0 + 28, u32, bits(std.math.nan(f32)), error.BadValue);
    try expectParseError(blob, c1 + 44, u32, bits(std.math.inf(f32)), error.BadValue);
    try expectParseError(blob, c0 + 48, u8, 1, error.BadReserved);
    try expectParseError(blob, c1 + 63, u8, 1, error.BadReserved);
}

test "no byte flip can crash the parser or an accessor" {
    const a = std.testing.allocator;
    const blob = try sample(a);
    defer a.free(blob);
    const copy = try a.dupe(u8, blob);
    defer a.free(copy);
    var i: usize = 0;
    while (i < blob.len) : (i += 1) {
        for ([_]u8{ 0x00, 0xff, 0x80, 0x01 }) |x| {
            copy[i] = x;
            if (Vat.parse(copy)) |v| {
                // A blob that still parses must be fully readable.
                var k: u32 = 0;
                while (k < v.prim_count) : (k += 1) _ = v.prim(k);
                k = 0;
                while (k < v.clip_count) : (k += 1) {
                    const c = v.clip(k);
                    _ = c.locate(0.37);
                    _ = v.findClip(c.name);
                }
                _ = v.texels();
                _ = v.decode(v.frame_count - 1, v.vertex_count - 1);
            } else |_| {}
            copy[i] = blob[i];
        }
    }
}

test "playback: a loop wraps, a one-shot holds its last frame" {
    const a = std.testing.allocator;
    const blob = try sample(a);
    defer a.free(blob);
    const v = try Vat.parse(blob);
    const loop = v.clip(0); // 4 frames at 4 fps: 1 s long
    const once = v.clip(1); // 3 frames at 2 fps: frames 0, 1, 2 at 0, 0.5, 1 s

    var b = loop.locate(0);
    try std.testing.expectEqual(@as(u32, 0), b.frame0);
    try std.testing.expectEqual(@as(u32, 1), b.frame1);
    try std.testing.expectEqual(@as(f32, 0), b.t);
    b = loop.locate(0.375); // frame position 1.5
    try std.testing.expectEqual(@as(u32, 1), b.frame0);
    try std.testing.expectEqual(@as(u32, 2), b.frame1);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), b.t, 1e-6);
    b = loop.locate(0.875); // 3.5: the last frame blends into the first
    try std.testing.expectEqual(@as(u32, 3), b.frame0);
    try std.testing.expectEqual(@as(u32, 0), b.frame1);
    b = loop.locate(1.25); // wraps to 1.0
    try std.testing.expectEqual(@as(u32, 1), b.frame0);
    b = loop.locate(-0.25); // -1 wraps to 3
    try std.testing.expectEqual(@as(u32, 3), b.frame0);
    try std.testing.expectEqual(@as(u32, 0), b.frame1);
    // A tiny negative time must not index past the clip.
    b = loop.locate(-1e-12);
    try std.testing.expect(b.frame0 < 4 and b.frame1 < 4);

    b = once.locate(0.25); // position 0.5
    try std.testing.expectEqual(@as(u32, 4), b.frame0);
    try std.testing.expectEqual(@as(u32, 5), b.frame1);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), b.t, 1e-6);
    b = once.locate(1.0); // the last frame
    try std.testing.expectEqual(@as(u32, 6), b.frame0);
    try std.testing.expectEqual(@as(u32, 6), b.frame1);
    try std.testing.expectEqual(@as(f32, 0), b.t);
    b = once.locate(99);
    try std.testing.expectEqual(@as(u32, 6), b.frame0);
    try std.testing.expectEqual(@as(u32, 6), b.frame1);
    b = once.locate(-3);
    try std.testing.expectEqual(@as(u32, 4), b.frame0);
    // A non-finite time is time 0.
    b = once.locate(std.math.nan(f32));
    try std.testing.expectEqual(@as(u32, 4), b.frame0);
    b = loop.locate(std.math.inf(f32));
    try std.testing.expectEqual(@as(u32, 0), b.frame0);
}

test "a one-frame loop and a one-frame one-shot sit still" {
    const a = std.testing.allocator;
    const texels = [_][4]u16{ .{ 1, 2, 3, 4 }, .{ 5, 6, 7, 8 } };
    const blob = try vat.build(a, .{
        .mesh_hash = 1,
        .prims = &.{.{ .mesh_primitive = 0, .vertex_count = 1 }},
        .clips = &.{
            .{ .name = "a", .frame_count = 1, .fps = 30, .loop = true, .aabb_min = .{ 0, 0, 0 }, .aabb_max = .{ 1, 1, 1 } },
            .{ .name = "b", .frame_count = 1, .fps = 30, .loop = false, .aabb_min = .{ 0, 0, 0 }, .aabb_max = .{ 1, 1, 1 } },
        },
        .bound_min = .{ 0, 0, 0 },
        .bound_max = .{ 1, 1, 1 },
        .texels = &texels,
    });
    defer a.free(blob);
    const v = try Vat.parse(blob);
    for ([_]u32{ 0, 1 }) |ci| {
        for ([_]f32{ 0, 0.4, 7, -2 }) |t| {
            const b = v.clip(ci).locate(t);
            try std.testing.expectEqual(ci, b.frame0);
            try std.testing.expectEqual(ci, b.frame1);
            try std.testing.expectEqual(@as(f32, 0), b.t);
        }
    }
}

test "the writer rejects an invalid description" {
    const a = std.testing.allocator;
    var texels: [35][4]u16 = undefined;
    for (&texels, 0..) |*t, i| t.* = sampleTexel(i);
    const ok: vat.BuildIn = .{ .mesh_hash = 1, .prims = &sample_prims, .clips = &sample_clips, .bound_min = bound_min, .bound_max = bound_max, .max_size = 256, .texels = &texels };
    const good = try vat.build(a, ok);
    a.free(good);
    var d = ok;
    d.texels = texels[0..34];
    try std.testing.expectError(error.InvalidDescription, vat.build(a, d)); // wrong texel count
    d = ok;
    d.prims = &.{};
    try std.testing.expectError(error.InvalidDescription, vat.build(a, d));
    d = ok;
    d.clips = &.{};
    try std.testing.expectError(error.InvalidDescription, vat.build(a, d));
    d = ok;
    d.prims = &.{ .{ .mesh_primitive = 2, .vertex_count = 3 }, .{ .mesh_primitive = 2, .vertex_count = 2 } };
    try std.testing.expectError(error.InvalidDescription, vat.build(a, d));
    d = ok;
    d.prims = &.{ .{ .mesh_primitive = 1, .vertex_count = 0 }, .{ .mesh_primitive = 3, .vertex_count = 5 } };
    try std.testing.expectError(error.InvalidDescription, vat.build(a, d));
    d = ok;
    d.clips = &.{.{ .name = "x", .frame_count = 7, .fps = 0, .loop = true, .aabb_min = .{ 0, 0, 0 }, .aabb_max = .{ 0, 0, 0 } }};
    try std.testing.expectError(error.InvalidDescription, vat.build(a, d));
    d.clips = &.{.{ .name = "x", .frame_count = 0, .fps = 1, .loop = true, .aabb_min = .{ 0, 0, 0 }, .aabb_max = .{ 0, 0, 0 } }};
    try std.testing.expectError(error.InvalidDescription, vat.build(a, d));
    d = ok;
    d.max_size = 128; // below the smallest limit
    try std.testing.expectError(error.InvalidDescription, vat.build(a, d));
    d.max_size = vat.max_texture_side + 1;
    try std.testing.expectError(error.InvalidDescription, vat.build(a, d));
}

test "a texture over the limit is its own error" {
    const a = std.testing.allocator;
    // 257 x 256 texels do not fit 256 x 256.
    const total = 257 * 256;
    const texels = try a.alloc([4]u16, total);
    defer a.free(texels);
    @memset(texels, .{ 0, 0, 0, 0 });
    const d: vat.BuildIn = .{
        .mesh_hash = 1,
        .prims = &.{.{ .mesh_primitive = 0, .vertex_count = 257 }},
        .clips = &.{.{ .name = "x", .frame_count = 256, .fps = 1, .loop = true, .aabb_min = .{ 0, 0, 0 }, .aabb_max = .{ 0, 0, 0 } }},
        .bound_min = .{ 0, 0, 0 },
        .bound_max = .{ 0, 0, 0 },
        .max_size = 256,
        .texels = texels,
    };
    try std.testing.expectError(error.TextureTooLarge, vat.build(a, d));
    var ok = d;
    ok.max_size = 512;
    const blob = try vat.build(a, ok);
    defer a.free(blob);
    const v = try Vat.parse(blob);
    try std.testing.expect(v.tex_width <= 512 and v.tex_height <= 512);
}

// --- Binding to a mesh --------------------------------------------------------------------------------------------------

fn putVertex(buf: []u8, i: usize, p: [3]f32) void {
    const v = buf[i * f.vertex_stride ..][0..f.vertex_stride];
    for (p, 0..) |x, k| std.mem.writeInt(u32, v[k * 4 ..][0..4], @bitCast(x), .little);
    std.mem.writeInt(i16, v[16..18], 32767, .little); // normal +z
    std.mem.writeInt(i16, v[20..22], 32767, .little); // tangent +x
    std.mem.writeInt(i16, v[26..28], 32767, .little); // sign +1
    @memset(v[36..40], 255);
}

/// Mesh 0: a static triangle (primitive 0). Mesh 1: a primitive of `skinned_vertices` (3 or 4) vertices, all skinned to the one
/// joint (primitive 1).
fn skinnedMesh(a: std.mem.Allocator, skinned_vertices: u32) ![]u8 {
    var tri: [3 * f.vertex_stride]u8 = @splat(0);
    putVertex(&tri, 0, .{ 0, 0, 0 });
    putVertex(&tri, 1, .{ 1, 0, 0 });
    putVertex(&tri, 2, .{ 0, 1, 0 });
    var many: [4 * f.vertex_stride]u8 = @splat(0);
    for (0..4) |i| putVertex(&many, i, .{ @floatFromInt(i), 0, 0 });
    var sv: [4 * 8]u8 = @splat(0);
    for (0..4) |i| sv[i * 8 + 4] = 255; // joint 0, weight 255
    const idx3: []const u16 = &.{ 0, 1, 2 };
    const ibm: [16]f32 = .{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 };
    return w.build(a, .{
        .nodes = &.{
            .{ .name = "static", .mesh = 0 },
            .{ .name = "skinned", .mesh = 1, .skin = 0 },
            .{ .name = "bone" },
        },
        .meshes = &.{
            .{ .first_primitive = 0, .primitive_count = 1 },
            .{ .first_primitive = 1, .primitive_count = 1 },
        },
        .primitives = &.{
            .{ .vertices = &tri, .indices = .{ .u16 = idx3 } },
            .{ .vertices = many[0 .. skinned_vertices * f.vertex_stride], .indices = .{ .u16 = idx3 }, .skin = 0, .skin_vertices = sv[0 .. skinned_vertices * 8] },
        },
        .skins = &.{.{ .name = "rig", .joints = &.{.{ .node = 2, .name = "bone", .ibm = ibm }} }},
    });
}

fn vatFor(a: std.mem.Allocator, mesh_bytes: []const u8, mesh_primitive: u32, vertex_count: u32) ![]u8 {
    const texels = try a.alloc([4]u16, vertex_count);
    defer a.free(texels);
    @memset(texels, .{ 1, 2, 3, 4 });
    return vat.build(a, .{
        .mesh_hash = vat.meshHash(mesh_bytes),
        .prims = &.{.{ .mesh_primitive = mesh_primitive, .vertex_count = vertex_count }},
        .clips = &.{.{ .name = "x", .frame_count = 1, .fps = 1, .loop = true, .aabb_min = .{ 0, 0, 0 }, .aabb_max = .{ 1, 1, 1 } }},
        .bound_min = .{ 0, 0, 0 },
        .bound_max = .{ 1, 1, 1 },
        .max_size = 256,
        .texels = texels,
    });
}

test "a VAT matches the mesh it was baked for and nothing else" {
    const a = std.testing.allocator;
    const mesh_bytes = try skinnedMesh(a, 3);
    defer a.free(mesh_bytes);
    const m = try mesh.Mesh.parse(mesh_bytes);

    const good = try vatFor(a, mesh_bytes, 1, 3);
    defer a.free(good);
    const v = try Vat.parse(good);
    try std.testing.expect(v.matches(m));

    // A tampered hash.
    const bad_hash = try mutated(a, good, 56, u64, v.mesh_hash ^ 1);
    defer a.free(bad_hash);
    try std.testing.expect(!(try Vat.parse(bad_hash)).matches(m));

    // A different mesh (a primitive with another vertex count has other bytes), and a static mesh.
    const other_bytes = try skinnedMesh(a, 4);
    defer a.free(other_bytes);
    try std.testing.expect(!v.matches(try mesh.Mesh.parse(other_bytes)));
    const static_bytes = try w.build(a, .{});
    defer a.free(static_bytes);
    try std.testing.expect(!v.matches(try mesh.Mesh.parse(static_bytes)));

    // Right hash, wrong primitive: a primitive past the table, another vertex count. A static primitive is fine: a rigid
    // one carried by a joint is baked like a skinned one (the baker decides which, the reader checks the counts).
    const on_static = try vatFor(a, mesh_bytes, 0, 3);
    defer a.free(on_static);
    try std.testing.expect((try Vat.parse(on_static)).matches(m));
    const past = try vatFor(a, mesh_bytes, 2, 3);
    defer a.free(past);
    try std.testing.expect(!(try Vat.parse(past)).matches(m));
    const wrong_count = try vatFor(a, mesh_bytes, 1, 2);
    defer a.free(wrong_count);
    try std.testing.expect(!(try Vat.parse(wrong_count)).matches(m));
}
