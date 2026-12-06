//! GKMS writer: builds a blob from an in-memory description. The asset baker and the tests use it; the output is a pure
//! function of the description (same input, same bytes).

const std = @import("std");
const f = @import("format.zig");
const Allocator = std.mem.Allocator;

pub const NodeIn = struct {
    parent: ?u32 = null,
    mesh: ?u32 = null,
    /// Index into `Description.skins` (version 2). The node's mesh must be skinned by it.
    skin: ?u32 = null,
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
    /// A skinned primitive names its skin and carries `n * format.skinVertexStride(wide)` bytes of skin vertices: per
    /// vertex four joint indices (u8 or u16) then four weights (unorm8 or unorm16, summing to 255 or 65535).
    skin: ?u32 = null,
    skin_vertices: []const u8 = &.{},
    /// A shadow caster triangle list over this primitive's vertices (version 4); the same index width as `indices`.
    caster_indices: ?Indices = null,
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

pub const SkinJointIn = struct {
    /// Index into `Description.nodes`.
    node: u32,
    name: []const u8 = "",
    /// Inverse bind matrix, column-major.
    ibm: [16]f32,
};

pub const SkinIn = struct {
    name: []const u8 = "",
    joints: []const SkinJointIn,
};

pub const Description = struct {
    nodes: []const NodeIn = &.{},
    meshes: []const MeshIn = &.{},
    primitives: []const PrimitiveIn = &.{},
    materials: []const MaterialIn = &.{},
    images: []const ImageIn = &.{},
    /// Any skin makes the blob version 2; none keeps version 1. A primitive with `format.prim_flat_normals` makes it version 3, and one with `caster_indices` version 4.
    skins: []const SkinIn = &.{},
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

fn checkSkins(d: Description) Error!void {
    for (d.skins) |sk| {
        if (sk.joints.len == 0 or sk.joints.len > f.max_skin_joints) return error.InvalidDescription;
        for (sk.joints) |j| if (j.node >= d.nodes.len) return error.InvalidDescription;
    }
    for (d.nodes) |n| if (n.skin) |sk| if (sk >= d.skins.len) return error.InvalidDescription;
    for (d.primitives) |p| {
        if (p.skin) |sk| {
            if (sk >= d.skins.len) return error.InvalidDescription;
        } else if (p.skin_vertices.len != 0) return error.InvalidDescription;
    }
}

pub fn build(a: Allocator, d: Description) Error![]u8 {
    var strings_len: u64 = 0;
    for (d.nodes) |n| strings_len += n.name.len;
    for (d.meshes) |m| strings_len += m.name.len;
    for (d.materials) |m| strings_len += m.name.len;
    for (d.images) |im| strings_len += im.uri.len;
    for (d.skins) |sk| {
        strings_len += sk.name.len;
        for (sk.joints) |j| strings_len += j.name.len;
    }
    var flat = false;
    for (d.primitives) |p| flat = flat or p.flags & f.prim_flat_normals != 0;
    var caster = false;
    for (d.primitives) |p| caster = caster or p.caster_indices != null;
    const v2 = d.skins.len != 0 or flat or caster;
    const version: u16 = if (caster) f.format_version_caster else if (flat) f.format_version_flat else if (v2) f.format_version_skin else f.format_version;
    try checkSkins(d);

    var at: u64 = if (v2) f.header_size_v2 else f.header_size;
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
    const skins_off = at;
    at += @as(u64, d.skins.len) * f.skin_size;
    var skin_joint_total: u64 = 0;
    for (d.skins) |sk| skin_joint_total += sk.joints.len;
    const skin_joints_off = at;
    at += skin_joint_total * f.skin_joint_size;
    const strings_off = at;
    at += strings_len;
    const data_off = f.alignUp(at);
    at = data_off;
    // Per primitive: vertices then indices, each 16-aligned.
    const offsets = try a.alloc([4]u64, d.primitives.len);
    defer a.free(offsets);
    for (d.primitives, offsets) |p, *o| {
        if (p.vertices.len == 0 or p.vertices.len % f.vertex_stride != 0) return error.InvalidDescription;
        const index_bytes: u64 = switch (p.indices) {
            .u16 => |x| @as(u64, x.len) * 2,
            .u32 => |x| @as(u64, x.len) * 4,
        };
        o[0] = at;
        at = f.alignUp(try checkedAdd(at, p.vertices.len));
        o[2] = f.none;
        if (p.skin) |sk| {
            const stride = f.skinVertexStride(f.skinIsWide(@intCast(d.skins[sk].joints.len)));
            if (p.skin_vertices.len != (p.vertices.len / f.vertex_stride) * stride) return error.InvalidDescription;
            o[2] = at;
            at = f.alignUp(try checkedAdd(at, p.skin_vertices.len));
        }
        o[1] = at;
        at = f.alignUp(try checkedAdd(at, index_bytes));
        o[3] = f.none;
        if (p.caster_indices) |c| {
            if (std.meta.activeTag(c) != std.meta.activeTag(p.indices)) return error.InvalidDescription;
            const n = switch (c) {
                inline else => |x| x.len,
            };
            if (n == 0 or n % 3 != 0) return error.InvalidDescription;
            o[3] = at;
            at = f.alignUp(try checkedAdd(at, @as(u64, n) * (if (c == .u32) @as(u64, 4) else 2)));
        }
    }
    const total = try checkedAdd(at, 0);
    const buf = try a.alloc(u8, @intCast(total));
    errdefer a.free(buf);
    @memset(buf, 0);
    const o: Out = .{ .buf = buf };

    @memcpy(buf[0..4], &f.magic);
    std.mem.writeInt(u16, buf[4..6], version, .little);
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
    if (v2) {
        o.u32w(64, @intCast(d.skins.len));
        o.u32w(68, @intCast(skins_off));
        o.u32w(72, @intCast(skin_joint_total));
        o.u32w(76, @intCast(skin_joints_off));
    }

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
        if (v2) o.u32w(e + 56, n.skin orelse f.none);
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
        o.u32w(e + 20, (p.flags & ~(f.prim_index32 | f.prim_skinned | f.prim_has_caster)) | (if (wide) f.prim_index32 else 0) | (if (p.skin != null) f.prim_skinned else 0) | (if (p.caster_indices != null) f.prim_has_caster else 0));
        const b = primitiveBounds(p);
        o.vec(e + 24, b.min);
        o.vec(e + 36, b.max);
        if (v2) {
            o.u32w(e + 48, if (p.skin != null) @intCast(off[2]) else f.none);
            o.u32w(e + 52, p.skin orelse f.none);
        }
        if (caster) {
            o.u32w(e + 56, if (p.caster_indices != null) @intCast(off[3]) else f.none);
            o.u32w(e + 60, if (p.caster_indices) |c| switch (c) {
                inline else => |x| @intCast(x.len),
            } else 0);
        }
        @memcpy(buf[@intCast(off[0])..][0..p.vertices.len], p.vertices);
        if (p.skin != null) @memcpy(buf[@intCast(off[2])..][0..p.skin_vertices.len], p.skin_vertices);
        switch (p.indices) {
            .u16 => |x| for (x, 0..) |v, k| std.mem.writeInt(u16, buf[@intCast(off[1] + k * 2)..][0..2], v, .little),
            .u32 => |x| for (x, 0..) |v, k| std.mem.writeInt(u32, buf[@intCast(off[1] + k * 4)..][0..4], v, .little),
        }
        if (p.caster_indices) |c| switch (c) {
            .u16 => |x| for (x, 0..) |v, k| std.mem.writeInt(u16, buf[@intCast(off[3] + k * 2)..][0..2], v, .little),
            .u32 => |x| for (x, 0..) |v, k| std.mem.writeInt(u32, buf[@intCast(off[3] + k * 4)..][0..4], v, .little),
        };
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

    var joint_at: u32 = 0;
    for (d.skins, 0..) |sk, i| {
        const e: usize = @intCast(skins_off + i * f.skin_size);
        const wide = f.skinIsWide(@intCast(sk.joints.len));
        o.u32w(e, joint_at);
        o.u32w(e + 4, @intCast(sk.joints.len));
        S.put(o, strings_off, &str_at, e + 8, sk.name);
        o.u32w(e + 16, if (wide) f.skin_flag_wide else 0);
        var hasher = f.SkinHasher.init(@intCast(sk.joints.len));
        for (sk.joints, 0..) |j, k| {
            const x: usize = @intCast(skin_joints_off + @as(u64, joint_at + k) * f.skin_joint_size);
            o.u32w(x, j.node);
            S.put(o, strings_off, &str_at, x + 4, j.name);
            o.vec(x + 16, j.ibm);
            hasher.addJoint(j.name, buf[x + 16 ..][0..64]);
        }
        std.mem.writeInt(u64, buf[e + 24 ..][0..8], hasher.final(), .little);
        joint_at += @intCast(sk.joints.len);
    }
    return buf;
}
