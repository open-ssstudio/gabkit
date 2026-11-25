//! Built-in shapes as GKMS blobs, generated in code with `gk_mesh.write`: a cube, a UV sphere and a ground plane, each with
//! normals, tangents and UVs. The tangent's w follows glTF: the bitangent `cross(normal, tangent) * w` points toward the
//! top of the image, along -V (a normal map's green channel is up), so w is +1 where V runs against `cross(normal,
//! tangent)` (the cube) and -1 where it runs with it (the sphere and the plane). For placeholders, tests and demos; the
//! blob goes to `Drawer.loadMesh` like a baked one. The caller frees the result.
const std = @import("std");
const gk_mesh = @import("gk_mesh");
const write = gk_mesh.write;
const format = gk_mesh.format;

pub const MaterialIn = write.MaterialIn;
pub const ImageIn = write.ImageIn;

const Vec = [3]f32;

fn snorm(v: f32) i16 {
    return @intFromFloat(@round(std.math.clamp(v, -1, 1) * 32767));
}

const Builder = struct {
    a: std.mem.Allocator,
    vertices: std.ArrayList(u8) = .empty,
    indices: std.ArrayList(u16) = .empty,

    fn deinit(b: *Builder) void {
        b.vertices.deinit(b.a);
        b.indices.deinit(b.a);
    }

    fn vertex(b: *Builder, p: Vec, n: Vec, t: Vec, w: i16, uv: [2]f32) !void {
        var bytes: [format.vertex_stride]u8 = undefined;
        for (p, 0..) |x, i| std.mem.writeInt(u32, bytes[i * 4 ..][0..4], @bitCast(x), .little);
        const normal = [4]i16{ snorm(n[0]), snorm(n[1]), snorm(n[2]), 0 };
        const tangent = [4]i16{ snorm(t[0]), snorm(t[1]), snorm(t[2]), w };
        for (normal, 0..) |x, i| std.mem.writeInt(i16, bytes[format.vertex_normal_offset + i * 2 ..][0..2], x, .little);
        for (tangent, 0..) |x, i| std.mem.writeInt(i16, bytes[format.vertex_tangent_offset + i * 2 ..][0..2], x, .little);
        for (uv, 0..) |x, i| std.mem.writeInt(u32, bytes[format.vertex_uv_offset + i * 4 ..][0..4], @bitCast(x), .little);
        bytes[format.vertex_color_offset..][0..4].* = .{ 255, 255, 255, 255 };
        try b.vertices.appendSlice(b.a, &bytes);
    }

    fn count(b: *const Builder) u16 {
        return @intCast(b.vertices.items.len / format.vertex_stride);
    }

    /// Two triangles over four vertices added in (u, v) order (0,0) (1,0) (1,1) (0,1): counter-clockwise from outside.
    fn quad(b: *Builder, first: u16) !void {
        try b.indices.appendSlice(b.a, &.{ first, first + 1, first + 2, first, first + 2, first + 3 });
    }

    /// A rectangle in the plane spanned by tangent `t` (along +U) and `cross(n, t)`, pushed out along `n` by `lift`. V runs
    /// along `cross(n, t)`, or against it with `v_down`, which puts V = 0 (the image's top) on the `cross(n, t)` side:
    /// with `t` pointing right on a face seen from outside, that is the top, so an image reads upright.
    fn face(b: *Builder, n: Vec, t: Vec, lift: f32, w: f32, h: f32, uv_scale: f32, v_down: bool) !void {
        const bt: Vec = .{ n[1] * t[2] - n[2] * t[1], n[2] * t[0] - n[0] * t[2], n[0] * t[1] - n[1] * t[0] };
        const first = b.count();
        for ([4][2]f32{ .{ 0, 0 }, .{ 1, 0 }, .{ 1, 1 }, .{ 0, 1 } }) |c| {
            var p: Vec = undefined;
            for (0..3) |k| p[k] = n[k] * lift + t[k] * (c[0] - 0.5) * w + bt[k] * (c[1] - 0.5) * h;
            const v = if (v_down) 1 - c[1] else c[1];
            try b.vertex(p, n, t, if (v_down) 32767 else -32767, .{ c[0] * uv_scale, v * uv_scale });
        }
        try b.quad(first);
    }

    fn finish(b: *Builder, material: MaterialIn, images: []const ImageIn) ![]u8 {
        return write.build(b.a, .{
            .nodes = &.{.{ .mesh = 0 }},
            .meshes = &.{.{ .first_primitive = 0, .primitive_count = 1 }},
            .primitives = &.{.{
                .material = 0,
                .flags = format.prim_has_uv,
                .vertices = b.vertices.items,
                .indices = .{ .u16 = b.indices.items },
            }},
            .materials = &.{material},
            .images = images,
        });
    }
};

/// A cube of edge `size`, centred on the origin, one quad per face with its own UVs (0 to 1).
pub fn cube(a: std.mem.Allocator, size: f32, material: MaterialIn, images: []const ImageIn) ![]u8 {
    var b: Builder = .{ .a = a };
    defer b.deinit();
    const faces = [6][2]Vec{
        .{ .{ 1, 0, 0 }, .{ 0, 0, -1 } },
        .{ .{ -1, 0, 0 }, .{ 0, 0, 1 } },
        .{ .{ 0, 1, 0 }, .{ 1, 0, 0 } },
        .{ .{ 0, -1, 0 }, .{ 1, 0, 0 } },
        .{ .{ 0, 0, 1 }, .{ 1, 0, 0 } },
        .{ .{ 0, 0, -1 }, .{ -1, 0, 0 } },
    };
    for (faces) |f| try b.face(f[0], f[1], size / 2, size, size, 1, true);
    return b.finish(material, images);
}

/// A UV sphere of `radius` with `segments` around the Y axis and `rings` from pole to pole (u around, v down).
pub fn sphere(a: std.mem.Allocator, radius: f32, segments: u16, rings: u16, material: MaterialIn, images: []const ImageIn) ![]u8 {
    std.debug.assert(segments >= 3 and rings >= 2 and (@as(u32, segments) + 1) * (rings + 1) <= std.math.maxInt(u16));
    var b: Builder = .{ .a = a };
    defer b.deinit();
    for (0..rings + 1) |j| {
        const v = @as(f32, @floatFromInt(j)) / @as(f32, @floatFromInt(rings));
        const theta = v * std.math.pi;
        for (0..segments + 1) |i| {
            const u = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(segments));
            const phi = u * 2 * std.math.pi;
            const n: Vec = .{ @sin(theta) * @cos(phi), @cos(theta), @sin(theta) * @sin(phi) };
            const t: Vec = .{ -@sin(phi), 0, @cos(phi) };
            try b.vertex(.{ n[0] * radius, n[1] * radius, n[2] * radius }, n, t, -32767, .{ u, v });
        }
    }
    const stride: u16 = segments + 1;
    for (0..rings) |j| for (0..segments) |i| {
        const first: u16 = @intCast(j * stride + i);
        // (i, j) (i + 1, j) (i + 1, j + 1) (i, j + 1)
        try b.indices.appendSlice(b.a, &.{ first, first + 1, first + stride + 1, first, first + stride + 1, first + stride });
    };
    return b.finish(material, images);
}

/// A horizontal plane facing +Y, `size` metres square, centred on the origin; UVs run 0 to `tile`.
pub fn plane(a: std.mem.Allocator, size: f32, tile: f32, material: MaterialIn, images: []const ImageIn) ![]u8 {
    var b: Builder = .{ .a = a };
    defer b.deinit();
    try b.face(.{ 0, 1, 0 }, .{ 1, 0, 0 }, 0, size, size, tile, false);
    return b.finish(material, images);
}

test "shapes parse and have the expected counts" {
    const a = std.testing.allocator;
    const bytes = try cube(a, 1, .{}, &.{});
    defer a.free(bytes);
    const mesh = try gk_mesh.Mesh.parse(bytes);
    try std.testing.expectEqual(@as(u32, 24), mesh.primitive(0).vertex_count);
    try std.testing.expectEqual(@as(u32, 36), mesh.primitive(0).index_count);
    const s = try sphere(a, 1, 16, 8, .{}, &.{});
    defer a.free(s);
    const sm = try gk_mesh.Mesh.parse(s);
    try std.testing.expectEqual(@as(u32, 17 * 9), sm.primitive(0).vertex_count);
    const p = try plane(a, 10, 4, .{}, &.{});
    defer a.free(p);
    _ = try gk_mesh.Mesh.parse(p);
}

test "cube side faces read upright: V is 0 at the top and the tangent sign follows glTF" {
    const a = std.testing.allocator;
    const bytes = try cube(a, 2, .{}, &.{});
    defer a.free(bytes);
    const mesh = try gk_mesh.Mesh.parse(bytes);
    const verts = mesh.vertexBytes(0);
    // Faces 0, 1, 4 and 5 are the sides (+X, -X, +Z, -Z); each has four consecutive vertices.
    var checked: usize = 0;
    for ([_]usize{ 0, 1, 4, 5 }) |face| for (0..4) |k| {
        const at = (face * 4 + k) * format.vertex_stride;
        const y: f32 = @bitCast(std.mem.readInt(u32, verts[at + 4 ..][0..4], .little));
        const v: f32 = @bitCast(std.mem.readInt(u32, verts[at + format.vertex_uv_offset + 4 ..][0..4], .little));
        const w = std.mem.readInt(i16, verts[at + format.vertex_tangent_offset + 6 ..][0..2], .little);
        try std.testing.expectEqual(if (y > 0) @as(f32, 0) else 1, v);
        try std.testing.expectEqual(@as(i16, 32767), w);
        checked += 1;
    };
    try std.testing.expectEqual(@as(usize, 16), checked);
}
