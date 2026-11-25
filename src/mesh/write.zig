//! GKMS writer: builds a blob from an in-memory description. The asset baker and the tests use it; the output is a pure
//! function of the description (same input, same bytes).

const std = @import("std");
const f = @import("format.zig");
const Allocator = std.mem.Allocator;

pub const NodeIn = struct {
    parent: ?u32 = null,
    mesh: ?u32 = null,
    name: []const u8 = "",
    translation: [3]f32 = .{ 0, 0, 0 },
    rotation: [4]f32 = .{ 0, 0, 0, 1 },
    scale: [3]f32 = .{ 1, 1, 1 },
};

pub const MeshIn = struct {
    name: []const u8 = "",
    first_primitive: u32,
    primitive_count: u32,
};

pub const Indices = union(enum) { u16: []const u16, u32: []const u32 };

pub const PrimitiveIn = struct {
    material: ?u32 = null,
    /// `format.prim_*` bits except `prim_index32`, which the writer derives from `indices`.
    flags: u32 = 0,
    /// `n * format.vertex_stride` bytes.
    vertices: []const u8,
    indices: Indices,
};

pub const TextureIn = struct {
    image: ?u32 = null,
    wrap_s: f.Wrap = .repeat,
    wrap_t: f.Wrap = .repeat,
    filter: f.Filter = .linear,
    srgb: bool = false,
};

pub const MaterialIn = struct {
    name: []const u8 = "",
    base_color: [4]f32 = .{ 1, 1, 1, 1 },
    emissive: [3]f32 = .{ 0, 0, 0 },
    alpha_cutoff: f32 = 0.5,
    metallic: f32 = 1,
    roughness: f32 = 1,
    normal_scale: f32 = 1,
    occlusion_strength: f32 = 1,
    alpha_mode: f.AlphaMode = .@"opaque",
    double_sided: bool = false,
    textures: [f.slot_count]TextureIn = @splat(.{}),
};

pub const ImageIn = struct { uri: []const u8 };

pub const Description = struct {
    nodes: []const NodeIn = &.{},
    meshes: []const MeshIn = &.{},
    primitives: []const PrimitiveIn = &.{},
    materials: []const MaterialIn = &.{},
    images: []const ImageIn = &.{},
};

pub const Error = error{ InvalidDescription, TooLarge } || Allocator.Error;

const Out = struct {
    buf: []u8,

    fn u32w(o: Out, off: usize, v: u32) void {
        std.mem.writeInt(u32, o.buf[off..][0..4], v, .little);
    }
    fn f32w(o: Out, off: usize, v: f32) void {
        o.u32w(off, @bitCast(v));
    }
    fn vec(o: Out, off: usize, v: anytype) void {
        for (v, 0..) |x, i| o.f32w(off + i * 4, x);
    }
};

fn positionAt(vertices: []const u8, i: usize) [3]f32 {
    const v = vertices[i * f.vertex_stride ..];
    return .{
        @bitCast(std.mem.readInt(u32, v[0..4], .little)),
        @bitCast(std.mem.readInt(u32, v[4..8], .little)),
        @bitCast(std.mem.readInt(u32, v[8..12], .little)),
    };
}

const Bounds = struct {
    min: [3]f32 = .{ std.math.inf(f32), std.math.inf(f32), std.math.inf(f32) },
    max: [3]f32 = .{ -std.math.inf(f32), -std.math.inf(f32), -std.math.inf(f32) },

    fn add(b: *Bounds, p: [3]f32) void {
        for (0..3) |k| {
            b.min[k] = @min(b.min[k], p[k]);
            b.max[k] = @max(b.max[k], p[k]);
        }
    }
    fn empty(b: Bounds) bool {
        return b.min[0] > b.max[0];
    }
};

fn primitiveBounds(p: PrimitiveIn) Bounds {
    var b: Bounds = .{};
    const n = p.vertices.len / f.vertex_stride;
    for (0..n) |i| b.add(positionAt(p.vertices, i));
    return b;
}

fn checkedAdd(a: u64, b: u64) Error!u64 {
    const s = a + b;
    if (s > std.math.maxInt(u32)) return error.TooLarge;
    return s;
}

pub fn build(a: Allocator, d: Description) Error![]u8 {
    var strings_len: u64 = 0;
    for (d.nodes) |n| strings_len += n.name.len;
    for (d.meshes) |m| strings_len += m.name.len;
    for (d.materials) |m| strings_len += m.name.len;
    for (d.images) |im| strings_len += im.uri.len;

    var at: u64 = f.header_size;
    const nodes_off = at;
    at += @as(u64, d.nodes.len) * f.node_size;
    const meshes_off = at;
    at += @as(u64, d.meshes.len) * f.mesh_size;
    const prims_off = at;
    at += @as(u64, d.primitives.len) * f.primitive_size;
    const materials_off = at;
    at += @as(u64, d.materials.len) * f.material_size;
    const images_off = at;
    at += @as(u64, d.images.len) * f.image_size;
    const strings_off = at;
    at += strings_len;
    const data_off = f.alignUp(at);
    at = data_off;
    // Per primitive: vertices then indices, each 16-aligned.
    const offsets = try a.alloc([2]u64, d.primitives.len);
    defer a.free(offsets);
    for (d.primitives, offsets) |p, *o| {
        if (p.vertices.len == 0 or p.vertices.len % f.vertex_stride != 0) return error.InvalidDescription;
        const index_bytes: u64 = switch (p.indices) {
            .u16 => |x| @as(u64, x.len) * 2,
            .u32 => |x| @as(u64, x.len) * 4,
        };
        o[0] = at;
        at = f.alignUp(try checkedAdd(at, p.vertices.len));
        o[1] = at;
        at = f.alignUp(try checkedAdd(at, index_bytes));
    }
    const total = try checkedAdd(at, 0);
    const buf = try a.alloc(u8, @intCast(total));
    errdefer a.free(buf);
    @memset(buf, 0);
    const o: Out = .{ .buf = buf };

    @memcpy(buf[0..4], &f.magic);
    std.mem.writeInt(u16, buf[4..6], f.format_version, .little);
    o.u32w(8, @intCast(total));
    o.u32w(12, @intCast(d.nodes.len));
    o.u32w(16, @intCast(d.meshes.len));
    o.u32w(20, @intCast(d.primitives.len));
    o.u32w(24, @intCast(d.materials.len));
    o.u32w(28, @intCast(d.images.len));
    o.u32w(32, @intCast(nodes_off));
    o.u32w(36, @intCast(meshes_off));
    o.u32w(40, @intCast(prims_off));
    o.u32w(44, @intCast(materials_off));
    o.u32w(48, @intCast(images_off));
    o.u32w(52, @intCast(strings_off));
    o.u32w(56, @intCast(strings_len));
    o.u32w(60, @intCast(data_off));

    var str_at: u32 = 0;
    const S = struct {
        fn put(out: Out, base: u64, cursor: *u32, off_field: usize, text: []const u8) void {
            out.u32w(off_field, cursor.*);
            out.u32w(off_field + 4, @intCast(text.len));
            @memcpy(out.buf[@intCast(base + cursor.*)..][0..text.len], text);
            cursor.* += @intCast(text.len);
        }
    };

    for (d.nodes, 0..) |n, i| {
        const e: usize = @intCast(nodes_off + i * f.node_size);
        o.u32w(e, n.parent orelse f.none);
        o.u32w(e + 4, n.mesh orelse f.none);
        S.put(o, strings_off, &str_at, e + 8, n.name);
        o.vec(e + 16, n.translation);
        o.vec(e + 28, n.rotation);
        o.vec(e + 44, n.scale);
    }

    for (d.meshes, 0..) |m, i| {
        const e: usize = @intCast(meshes_off + i * f.mesh_size);
        o.u32w(e, m.first_primitive);
        o.u32w(e + 4, m.primitive_count);
        S.put(o, strings_off, &str_at, e + 8, m.name);
        if (@as(u64, m.first_primitive) + m.primitive_count > d.primitives.len) return error.InvalidDescription;
        var b: Bounds = .{};
        for (d.primitives[m.first_primitive..][0..m.primitive_count]) |p| {
            const pb = primitiveBounds(p);
            b.add(pb.min);
            b.add(pb.max);
        }
        if (b.empty()) b = .{ .min = .{ 0, 0, 0 }, .max = .{ 0, 0, 0 } };
        const centre: [3]f32 = .{ (b.min[0] + b.max[0]) / 2, (b.min[1] + b.max[1]) / 2, (b.min[2] + b.max[2]) / 2 };
        var r2: f32 = 0;
        for (d.primitives[m.first_primitive..][0..m.primitive_count]) |p| {
            for (0..p.vertices.len / f.vertex_stride) |k| {
                const q = positionAt(p.vertices, k);
                const dx = q[0] - centre[0];
                const dy = q[1] - centre[1];
                const dz = q[2] - centre[2];
                r2 = @max(r2, dx * dx + dy * dy + dz * dz);
            }
        }
        o.vec(e + 16, b.min);
        o.vec(e + 28, b.max);
        o.vec(e + 40, centre);
        o.f32w(e + 52, @sqrt(r2));
    }

    for (d.primitives, offsets, 0..) |p, off, i| {
        const e: usize = @intCast(prims_off + i * f.primitive_size);
        const wide = p.indices == .u32;
        const index_count: usize = switch (p.indices) {
            inline else => |x| x.len,
        };
        o.u32w(e, @intCast(p.vertices.len / f.vertex_stride));
        o.u32w(e + 4, @intCast(index_count));
        o.u32w(e + 8, @intCast(off[0]));
        o.u32w(e + 12, @intCast(off[1]));
        o.u32w(e + 16, p.material orelse f.none);
        o.u32w(e + 20, (p.flags & ~f.prim_index32) | (if (wide) f.prim_index32 else 0));
        const b = primitiveBounds(p);
        o.vec(e + 24, b.min);
        o.vec(e + 36, b.max);
        @memcpy(buf[@intCast(off[0])..][0..p.vertices.len], p.vertices);
        switch (p.indices) {
            .u16 => |x| for (x, 0..) |v, k| std.mem.writeInt(u16, buf[@intCast(off[1] + k * 2)..][0..2], v, .little),
            .u32 => |x| for (x, 0..) |v, k| std.mem.writeInt(u32, buf[@intCast(off[1] + k * 4)..][0..4], v, .little),
        }
    }

    for (d.materials, 0..) |m, i| {
        const e: usize = @intCast(materials_off + i * f.material_size);
        o.vec(e, m.base_color);
        o.vec(e + 16, m.emissive);
        o.f32w(e + 28, m.alpha_cutoff);
        o.f32w(e + 32, m.metallic);
        o.f32w(e + 36, m.roughness);
        o.f32w(e + 40, m.normal_scale);
        o.f32w(e + 44, m.occlusion_strength);
        o.u32w(e + 48, @as(u32, @intFromEnum(m.alpha_mode)) | (if (m.double_sided) f.material_double_sided else 0));
        S.put(o, strings_off, &str_at, e + 52, m.name);
        for (m.textures, 0..) |t, s| {
            const x = e + 64 + s * 8;
            o.u32w(x, t.image orelse f.none);
            buf[x + 4] = @intFromEnum(t.wrap_s);
            buf[x + 5] = @intFromEnum(t.wrap_t);
            buf[x + 6] = @intFromEnum(t.filter);
            buf[x + 7] = if (t.srgb) f.slot_srgb else 0;
        }
    }

    for (d.images, 0..) |im, i| {
        const e: usize = @intCast(images_off + i * f.image_size);
        S.put(o, strings_off, &str_at, e, im.uri);
    }
    return buf;
}
