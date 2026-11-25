//! GKMS reader. `Mesh.parse` validates the whole blob; the accessors then decode entries by value and never fail.

const std = @import("std");
const f = @import("format.zig");
const Error = f.Error;

fn u32At(b: []const u8, off: usize) u32 {
    return std.mem.readInt(u32, b[off..][0..4], .little);
}

fn f32At(b: []const u8, off: usize) f32 {
    return @bitCast(u32At(b, off));
}

fn vec3At(b: []const u8, off: usize) [3]f32 {
    return .{ f32At(b, off), f32At(b, off + 4), f32At(b, off + 8) };
}

fn vec4At(b: []const u8, off: usize) [4]f32 {
    return .{ f32At(b, off), f32At(b, off + 4), f32At(b, off + 8), f32At(b, off + 12) };
}

fn allZero(b: []const u8) bool {
    for (b) |x| if (x != 0) return false;
    return true;
}

fn finite(comptime n: usize, v: [n]f32) bool {
    for (v) |x| if (!std.math.isFinite(x)) return false;
    return true;
}

fn boxOk(min: [3]f32, max: [3]f32) bool {
    if (!finite(3, min) or !finite(3, max)) return false;
    for (min, max) |lo, hi| if (lo > hi) return false;
    return true;
}

pub const Node = struct {
    /// Index of the parent node, always smaller than this node's own index; null for a root.
    parent: ?u32,
    mesh: ?u32,
    name: []const u8,
    translation: [3]f32,
    /// Unit quaternion x, y, z, w.
    rotation: [4]f32,
    scale: [3]f32,
};

pub const MeshInfo = struct {
    first_primitive: u32,
    primitive_count: u32,
    name: []const u8,
    aabb_min: [3]f32,
    aabb_max: [3]f32,
    /// Centre xyz and radius.
    sphere: [4]f32,
};

pub const Primitive = struct {
    vertex_count: u32,
    index_count: u32,
    material: ?u32,
    flags: u32,
    aabb_min: [3]f32,
    aabb_max: [3]f32,

    pub fn index32(p: Primitive) bool {
        return p.flags & f.prim_index32 != 0;
    }
    pub fn hasColor(p: Primitive) bool {
        return p.flags & f.prim_has_color != 0;
    }
};

pub const TextureRef = struct {
    image: ?u32,
    wrap_s: f.Wrap,
    wrap_t: f.Wrap,
    filter: f.Filter,
};

pub const Material = struct {
    name: []const u8,
    base_color: [4]f32,
    emissive: [3]f32,
    alpha_cutoff: f32,
    metallic: f32,
    roughness: f32,
    normal_scale: f32,
    occlusion_strength: f32,
    alpha_mode: f.AlphaMode,
    double_sided: bool,
    /// Indexed by `format.Slot`.
    textures: [f.slot_count]TextureRef,

    pub fn texture(m: Material, slot: f.Slot) TextureRef {
        return m.textures[@intFromEnum(slot)];
    }
};

pub const Image = struct {
    /// Project path of the texture asset (slash-separated, relative to the asset root), the key of the `texture` asset
    /// in the pack: `gk_assets.idOfPath(uri)`.
    uri: []const u8,
    srgb: bool,
};

pub const Mesh = struct {
    bytes: []const u8,
    node_count: u32,
    mesh_count: u32,
    primitive_count: u32,
    material_count: u32,
    image_count: u32,
    nodes_off: u32,
    meshes_off: u32,
    primitives_off: u32,
    materials_off: u32,
    images_off: u32,
    strings_off: u32,
    strings_len: u32,
    data_off: u32,

    /// Validates the whole blob. `bytes` must outlive the `Mesh`; no alignment is required (everything is decoded
    /// with byte reads), but the pack hands the payload out 16-byte aligned.
    pub fn parse(bytes: []const u8) Error!Mesh {
        if (bytes.len < f.header_size) return error.Truncated;
        if (!std.mem.eql(u8, bytes[0..4], &f.magic)) return error.BadMagic;
        if (std.mem.readInt(u16, bytes[4..6], .little) != f.format_version) return error.UnsupportedVersion;
        if (std.mem.readInt(u16, bytes[6..8], .little) != 0) return error.BadFlags;
        if (u32At(bytes, 8) != bytes.len or bytes.len > std.math.maxInt(u32)) return error.BadSize;
        var m: Mesh = .{
            .bytes = bytes,
            .node_count = u32At(bytes, 12),
            .mesh_count = u32At(bytes, 16),
            .primitive_count = u32At(bytes, 20),
            .material_count = u32At(bytes, 24),
            .image_count = u32At(bytes, 28),
            .nodes_off = u32At(bytes, 32),
            .meshes_off = u32At(bytes, 36),
            .primitives_off = u32At(bytes, 40),
            .materials_off = u32At(bytes, 44),
            .images_off = u32At(bytes, 48),
            .strings_off = u32At(bytes, 52),
            .strings_len = u32At(bytes, 56),
            .data_off = u32At(bytes, 60),
        };
        // The sections follow each other with no gaps (every entry size is a multiple of 16).
        const size: u64 = bytes.len;
        var at: u64 = f.header_size;
        const sections = [_]struct { off: u32, count: u32, entry: u32 }{
            .{ .off = m.nodes_off, .count = m.node_count, .entry = f.node_size },
            .{ .off = m.meshes_off, .count = m.mesh_count, .entry = f.mesh_size },
            .{ .off = m.primitives_off, .count = m.primitive_count, .entry = f.primitive_size },
            .{ .off = m.materials_off, .count = m.material_count, .entry = f.material_size },
            .{ .off = m.images_off, .count = m.image_count, .entry = f.image_size },
        };
        for (sections) |s| {
            if (s.off != at) return error.BadOffset;
            at += @as(u64, s.count) * s.entry;
            if (at > size) return error.Truncated;
        }
        if (m.strings_off != at) return error.BadOffset;
        at += m.strings_len;
        if (at > size) return error.Truncated;
        if (m.data_off != f.alignUp(at)) return error.BadOffset;
        if (m.data_off > size) return error.Truncated;

        try m.validateNodes();
        try m.validateMeshes();
        try m.validatePrimitives();
        try m.validateMaterials();
        try m.validateImages();
        return m;
    }

    fn entry(m: Mesh, base: u32, size: u32, i: u32) []const u8 {
        std.debug.assert(@as(u64, base) + @as(u64, i + 1) * size <= m.bytes.len);
        return m.bytes[base + @as(usize, i) * size ..][0..size];
    }

    fn stringOk(m: Mesh, off: u32, len: u32) bool {
        return @as(u64, off) + len <= m.strings_len;
    }

    fn str(m: Mesh, off: u32, len: u32) []const u8 {
        return m.bytes[m.strings_off + off ..][0..len];
    }

    fn validateNodes(m: Mesh) Error!void {
        var i: u32 = 0;
        while (i < m.node_count) : (i += 1) {
            const e = m.entry(m.nodes_off, f.node_size, i);
            const parent = u32At(e, 0);
            if (parent != f.none and parent >= i) return error.BadNode;
            const mesh_ref = u32At(e, 4);
            if (mesh_ref != f.none and mesh_ref >= m.mesh_count) return error.BadNode;
            if (!m.stringOk(u32At(e, 8), u32At(e, 12))) return error.BadRange;
            const t = vec3At(e, 16);
            const r = vec4At(e, 28);
            const s = vec3At(e, 44);
            if (!finite(3, t) or !finite(4, r) or !finite(3, s)) return error.BadValue;
            const len2 = r[0] * r[0] + r[1] * r[1] + r[2] * r[2] + r[3] * r[3];
            if (!(len2 > 0.99 and len2 < 1.01)) return error.BadValue;
            if (!allZero(e[56..64])) return error.BadReserved;
        }
    }

    fn validateMeshes(m: Mesh) Error!void {
        var next: u64 = 0;
        var i: u32 = 0;
        while (i < m.mesh_count) : (i += 1) {
            const e = m.entry(m.meshes_off, f.mesh_size, i);
            // The meshes partition the primitive table in order.
            if (u32At(e, 0) != next) return error.BadMesh;
            next += u32At(e, 4);
            if (next > m.primitive_count) return error.BadMesh;
            if (!m.stringOk(u32At(e, 8), u32At(e, 12))) return error.BadRange;
            if (!boxOk(vec3At(e, 16), vec3At(e, 28))) return error.BadValue;
            const sphere = vec4At(e, 40);
            if (!finite(4, sphere) or sphere[3] < 0) return error.BadValue;
            if (!allZero(e[56..64])) return error.BadReserved;
        }
        if (next != m.primitive_count) return error.BadMesh;
    }

    fn validatePrimitives(m: Mesh) Error!void {
        var i: u32 = 0;
        while (i < m.primitive_count) : (i += 1) {
            const e = m.entry(m.primitives_off, f.primitive_size, i);
            const vertex_count = u32At(e, 0);
            const index_count = u32At(e, 4);
            const vertex_off = u32At(e, 8);
            const index_off = u32At(e, 12);
            const material_ref = u32At(e, 16);
            const flags = u32At(e, 20);
            if (flags & ~f.prim_known_flags != 0) return error.BadFlags;
            if (vertex_count == 0 or index_count == 0 or index_count % 3 != 0) return error.BadPrimitive;
            const wide = flags & f.prim_index32 != 0;
            if (!wide and vertex_count > 65536) return error.BadPrimitive;
            if (material_ref != f.none and material_ref >= m.material_count) return error.BadMaterial;
            if (!boxOk(vec3At(e, 24), vec3At(e, 36))) return error.BadValue;
            if (!allZero(e[48..64])) return error.BadReserved;
            const index_size: u64 = if (wide) 4 else 2;
            const vertex_end = @as(u64, vertex_off) + @as(u64, vertex_count) * f.vertex_stride;
            const index_end = @as(u64, index_off) + @as(u64, index_count) * index_size;
            if (vertex_off % f.alignment != 0 or index_off % f.alignment != 0) return error.BadOffset;
            if (vertex_off < m.data_off or index_off < m.data_off) return error.BadOffset;
            if (vertex_end > m.bytes.len or index_end > m.bytes.len) return error.BadRange;
            const ix = m.bytes[index_off..@intCast(index_end)];
            var k: usize = 0;
            while (k < index_count) : (k += 1) {
                const v: u32 = if (wide) std.mem.readInt(u32, ix[k * 4 ..][0..4], .little) else std.mem.readInt(u16, ix[k * 2 ..][0..2], .little);
                if (v >= vertex_count) return error.BadIndex;
            }
        }
    }

    fn validateMaterials(m: Mesh) Error!void {
        var i: u32 = 0;
        while (i < m.material_count) : (i += 1) {
            const e = m.entry(m.materials_off, f.material_size, i);
            var floats: [12]f32 = undefined;
            floats[0..4].* = vec4At(e, 0);
            floats[4..7].* = vec3At(e, 16);
            floats[7..12].* = .{ f32At(e, 28), f32At(e, 32), f32At(e, 36), f32At(e, 40), f32At(e, 44) };
            if (!finite(12, floats)) return error.BadValue;
            const flags = u32At(e, 48);
            if (flags & ~(f.material_alpha_mask | f.material_double_sided) != 0 or flags & f.material_alpha_mask == 3) return error.BadFlags;
            if (!m.stringOk(u32At(e, 52), u32At(e, 56))) return error.BadRange;
            if (u32At(e, 60) != 0 or !allZero(e[104..112])) return error.BadReserved;
            var s: usize = 0;
            while (s < f.slot_count) : (s += 1) {
                const t = e[64 + s * 8 ..][0..8];
                const image_ref = u32At(t, 0);
                if (image_ref != f.none and image_ref >= m.image_count) return error.BadMaterial;
                if (std.enums.fromInt(f.Wrap, t[4]) == null or std.enums.fromInt(f.Wrap, t[5]) == null or std.enums.fromInt(f.Filter, t[6]) == null) return error.BadValue;
                if (t[7] != 0) return error.BadReserved;
            }
        }
    }

    fn validateImages(m: Mesh) Error!void {
        var i: u32 = 0;
        while (i < m.image_count) : (i += 1) {
            const e = m.entry(m.images_off, f.image_size, i);
            if (!m.stringOk(u32At(e, 0), u32At(e, 4))) return error.BadRange;
            if (u32At(e, 8) & ~f.image_srgb != 0) return error.BadFlags;
            if (u32At(e, 12) != 0) return error.BadReserved;
        }
    }

    pub fn node(m: Mesh, i: u32) Node {
        const e = m.entry(m.nodes_off, f.node_size, i);
        const parent = u32At(e, 0);
        const mesh_ref = u32At(e, 4);
        return .{
            .parent = if (parent == f.none) null else parent,
            .mesh = if (mesh_ref == f.none) null else mesh_ref,
            .name = m.str(u32At(e, 8), u32At(e, 12)),
            .translation = vec3At(e, 16),
            .rotation = vec4At(e, 28),
            .scale = vec3At(e, 44),
        };
    }

    pub fn mesh(m: Mesh, i: u32) MeshInfo {
        const e = m.entry(m.meshes_off, f.mesh_size, i);
        return .{
            .first_primitive = u32At(e, 0),
            .primitive_count = u32At(e, 4),
            .name = m.str(u32At(e, 8), u32At(e, 12)),
            .aabb_min = vec3At(e, 16),
            .aabb_max = vec3At(e, 28),
            .sphere = vec4At(e, 40),
        };
    }

    pub fn primitive(m: Mesh, i: u32) Primitive {
        const e = m.entry(m.primitives_off, f.primitive_size, i);
        const material_ref = u32At(e, 16);
        return .{
            .vertex_count = u32At(e, 0),
            .index_count = u32At(e, 4),
            .material = if (material_ref == f.none) null else material_ref,
            .flags = u32At(e, 20),
            .aabb_min = vec3At(e, 24),
            .aabb_max = vec3At(e, 36),
        };
    }

    /// `vertex_count * format.vertex_stride` bytes, ready for a GPU vertex buffer.
    pub fn vertexBytes(m: Mesh, i: u32) []const u8 {
        const e = m.entry(m.primitives_off, f.primitive_size, i);
        return m.bytes[u32At(e, 8)..][0 .. @as(usize, u32At(e, 0)) * f.vertex_stride];
    }

    /// `index_count` little-endian u16 or u32 indices (`Primitive.index32`), triangle list, counter-clockwise front faces.
    pub fn indexBytes(m: Mesh, i: u32) []const u8 {
        const e = m.entry(m.primitives_off, f.primitive_size, i);
        const size: usize = if (u32At(e, 20) & f.prim_index32 != 0) 4 else 2;
        return m.bytes[u32At(e, 12)..][0 .. @as(usize, u32At(e, 4)) * size];
    }

    pub fn material(m: Mesh, i: u32) Material {
        const e = m.entry(m.materials_off, f.material_size, i);
        const flags = u32At(e, 48);
        var out: Material = .{
            .name = m.str(u32At(e, 52), u32At(e, 56)),
            .base_color = vec4At(e, 0),
            .emissive = vec3At(e, 16),
            .alpha_cutoff = f32At(e, 28),
            .metallic = f32At(e, 32),
            .roughness = f32At(e, 36),
            .normal_scale = f32At(e, 40),
            .occlusion_strength = f32At(e, 44),
            .alpha_mode = @enumFromInt(@as(u2, @intCast(flags & f.material_alpha_mask))),
            .double_sided = flags & f.material_double_sided != 0,
            .textures = undefined,
        };
        for (&out.textures, 0..) |*t, s| {
            const x = e[64 + s * 8 ..][0..8];
            const image_ref = u32At(x, 0);
            t.* = .{
                .image = if (image_ref == f.none) null else image_ref,
                .wrap_s = @enumFromInt(x[4]),
                .wrap_t = @enumFromInt(x[5]),
                .filter = @enumFromInt(x[6]),
            };
        }
        return out;
    }

    pub fn image(m: Mesh, i: u32) Image {
        const e = m.entry(m.images_off, f.image_size, i);
        return .{ .uri = m.str(u32At(e, 0), u32At(e, 4)), .srgb = u32At(e, 8) & f.image_srgb != 0 };
    }
};
