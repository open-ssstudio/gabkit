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
    /// The skin that deforms this node's mesh (version 2); null for a static node and in every version 1 blob.
    skin: ?u32,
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
    /// The skin the primitive's skin vertices index into; null when the primitive is static.
    skin: ?u32 = null,
    /// Version 4: indices in the primitive's caster triangle list (`Mesh.casterIndexBytes`); 0 when it has none.
    caster_index_count: u32 = 0,

    pub fn index32(p: Primitive) bool {
        return p.flags & f.prim_index32 != 0;
    }
    /// Version 3: shaded with the facet normal derived per pixel (`format.prim_flat_normals`).
    pub fn flatNormals(p: Primitive) bool {
        return p.flags & f.prim_flat_normals != 0;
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
    srgb: bool,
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

pub const Skin = struct {
    name: []const u8,
    first_joint: u32,
    joint_count: u32,
    /// 16-bit joint indices and weights (more than 256 joints); else 8-bit.
    wide: bool,
    /// Identity of the joint names and inverse bind matrices (`format.SkinHasher`); the GKAN container records it.
    hash: u64,

    pub fn vertexStride(sk: Skin) u32 {
        return f.skinVertexStride(sk.wide);
    }
};

pub const SkinJoint = struct {
    /// The joint's node.
    node: u32,
    name: []const u8,
    /// Inverse bind matrix, column-major (`m[col * 4 + row]`).
    ibm: [16]f32,
};

pub const Image = struct {
    /// Project path of the texture asset (slash-separated, relative to the asset root), the key of the `texture` asset
    /// in the pack: `gk_assets.idOfPath(uri)`.
    uri: []const u8,
};

pub const Mesh = struct {
    bytes: []const u8,
    /// Format version, 1 to 4.
    version: u16,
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
    /// Versions 2 to 4; zero in version 1.
    skin_count: u32 = 0,
    skins_off: u32 = 0,
    skin_joint_count: u32 = 0,
    skin_joints_off: u32 = 0,

    /// Validates the whole blob. `bytes` must outlive the `Mesh`; no alignment is required (everything is decoded
    /// with byte reads), but the pack hands the payload out 16-byte aligned.
    pub fn parse(bytes: []const u8) Error!Mesh {
        if (bytes.len < f.header_size) return error.CorruptData;
        if (!std.mem.eql(u8, bytes[0..4], &f.magic)) return error.CorruptData;
        // One arm per version; a version this reader does not know is an error, not a guess.
        const version = std.mem.readInt(u16, bytes[4..6], .little);
        const header_len: u32 = switch (version) {
            f.format_version => f.header_size,
            f.format_version_skin, f.format_version_flat, f.format_version_caster => f.header_size_v2,
            else => return error.VersionMismatch,
        };
        if (bytes.len < header_len) return error.CorruptData;
        if (std.mem.readInt(u16, bytes[6..8], .little) != 0) return error.BadFlags;
        if (u32At(bytes, 8) != bytes.len or bytes.len > std.math.maxInt(u32)) return error.BadSize;
        var m: Mesh = .{
            .bytes = bytes,
            .version = version,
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
        if (version != f.format_version) {
            m.skin_count = u32At(bytes, 64);
            m.skins_off = u32At(bytes, 68);
            m.skin_joint_count = u32At(bytes, 72);
            m.skin_joints_off = u32At(bytes, 76);
            // A version 2 blob exists to carry skins; an empty one is a version 1 blob.
            if ((version == f.format_version_skin and m.skin_count == 0) or m.skin_joint_count < m.skin_count) return error.BadSkin;
        }
        // The sections follow each other with no gaps (every entry size is a multiple of 16).
        const size: u64 = bytes.len;
        var at: u64 = header_len;
        const sections = [_]struct { off: u32, count: u32, entry: u32 }{
            .{ .off = m.nodes_off, .count = m.node_count, .entry = f.node_size },
            .{ .off = m.meshes_off, .count = m.mesh_count, .entry = f.mesh_size },
            .{ .off = m.primitives_off, .count = m.primitive_count, .entry = f.primitive_size },
            .{ .off = m.materials_off, .count = m.material_count, .entry = f.material_size },
            .{ .off = m.images_off, .count = m.image_count, .entry = f.image_size },
            .{ .off = m.skins_off, .count = m.skin_count, .entry = f.skin_size },
            .{ .off = m.skin_joints_off, .count = m.skin_joint_count, .entry = f.skin_joint_size },
        };
        // Version 1 has no skin tables.
        for (sections[0 .. if (version == f.format_version) 5 else sections.len]) |s| {
            if (s.off != at) return error.BadOffset;
            at += @as(u64, s.count) * s.entry;
            if (at > size) return error.CorruptData;
        }
        if (m.strings_off != at) return error.BadOffset;
        at += m.strings_len;
        if (at > size) return error.CorruptData;
        if (m.data_off != f.alignUp(at)) return error.BadOffset;
        if (m.data_off > size) return error.CorruptData;

        try m.validateNodes();
        try m.validateMeshes();
        // The skins first: a primitive's skin vertices are checked against its skin.
        if (version != f.format_version) try m.validateSkins();
        try m.validatePrimitives();
        if (version == f.format_version_caster) {
            // A version 4 blob exists to carry caster arrays; one with none is a version 1 to 3 blob.
            var any = false;
            for (0..m.primitive_count) |q| any = any or m.primitive(@intCast(q)).caster_index_count != 0;
            if (!any) return error.BadPrimitive;
        }
        try m.validateMaterials();
        try m.validateImages();
        try m.validateSkinUse();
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
            if (m.version == f.format_version) {
                if (!allZero(e[56..64])) return error.BadReserved;
            } else {
                const skin_ref = u32At(e, 56);
                if (skin_ref != f.none and (skin_ref >= m.skin_count or mesh_ref == f.none)) return error.BadSkin;
                if (u32At(e, 60) != 0) return error.BadReserved;
            }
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
            const known = switch (m.version) {
                f.format_version => f.prim_known_flags,
                f.format_version_skin => f.prim_known_flags_v2,
                f.format_version_flat => f.prim_known_flags_v3,
                else => f.prim_known_flags_v4,
            };
            if (flags & ~known != 0) return error.BadFlags;
            if (vertex_count == 0 or index_count == 0 or index_count % 3 != 0) return error.BadPrimitive;
            const wide = flags & f.prim_index32 != 0;
            if (!wide and vertex_count > 65536) return error.BadPrimitive;
            if (material_ref != f.none and material_ref >= m.material_count) return error.BadMaterial;
            if (!boxOk(vec3At(e, 24), vec3At(e, 36))) return error.BadValue;
            if (m.version == f.format_version) {
                if (!allZero(e[48..64])) return error.BadReserved;
            } else {
                if (m.version != f.format_version_caster and !allZero(e[56..64])) return error.BadReserved;
                try m.validateSkinVertices(e, vertex_count, flags);
            }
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
            if (m.version == f.format_version_caster) try m.validateCaster(e, vertex_count, flags);
        }
    }

    /// A version 4 primitive's caster fields: either absent (flag clear, offset none, count 0) or a triangle list inside the data
    /// section, 16-aligned, in the primitive's index width, over its own vertices.
    fn validateCaster(m: Mesh, e: []const u8, vertex_count: u32, flags: u32) Error!void {
        const off = u32At(e, 56);
        const count = u32At(e, 60);
        if (flags & f.prim_has_caster == 0) {
            if (off != f.none or count != 0) return error.BadPrimitive;
            return;
        }
        if (count == 0 or count % 3 != 0 or off == f.none) return error.BadPrimitive;
        const wide = flags & f.prim_index32 != 0;
        const size: u64 = if (wide) 4 else 2;
        const end = @as(u64, off) + @as(u64, count) * size;
        if (off % f.alignment != 0 or off < m.data_off) return error.BadOffset;
        if (end > m.bytes.len) return error.BadRange;
        const ix = m.bytes[off..@intCast(end)];
        var k: usize = 0;
        while (k < count) : (k += 1) {
            const v: u32 = if (wide) std.mem.readInt(u32, ix[k * 4 ..][0..4], .little) else std.mem.readInt(u16, ix[k * 2 ..][0..2], .little);
            if (v >= vertex_count) return error.BadIndex;
        }
    }

    /// A version 2 primitive's skin fields: either all absent (flag clear, both references none) or all present, with the
    /// skin vertex stream in range, every joint index below the skin's joint count and every weight set summing exactly.
    fn validateSkinVertices(m: Mesh, e: []const u8, vertex_count: u32, flags: u32) Error!void {
        const skin_off = u32At(e, 48);
        const skin_ref = u32At(e, 52);
        const flagged = flags & f.prim_skinned != 0;
        if (!flagged) {
            if (skin_off != f.none or skin_ref != f.none) return error.BadSkin;
            return;
        }
        if (skin_off == f.none or skin_ref == f.none or skin_ref >= m.skin_count) return error.BadSkin;
        const sk = m.skin(skin_ref);
        const stride = sk.vertexStride();
        const end = @as(u64, skin_off) + @as(u64, vertex_count) * stride;
        if (skin_off % f.alignment != 0 or skin_off < m.data_off) return error.BadOffset;
        if (end > m.bytes.len) return error.BadRange;
        const sv = m.bytes[skin_off..@intCast(end)];
        var k: usize = 0;
        while (k < vertex_count) : (k += 1) {
            const v = sv[k * stride ..][0..stride];
            var sum: u32 = 0;
            for (0..f.skin_influences) |q| {
                const joint: u32 = if (sk.wide) std.mem.readInt(u16, v[q * 2 ..][0..2], .little) else v[q];
                const w: u32 = if (sk.wide) std.mem.readInt(u16, v[8 + q * 2 ..][0..2], .little) else v[4 + q];
                if (joint >= sk.joint_count) return error.BadSkin;
                sum += w;
            }
            if (sum != (if (sk.wide) f.skin_weight_sum_wide else f.skin_weight_sum_narrow)) return error.BadSkin;
        }
    }

    fn validateSkins(m: Mesh) Error!void {
        var next: u64 = 0;
        var i: u32 = 0;
        while (i < m.skin_count) : (i += 1) {
            const e = m.entry(m.skins_off, f.skin_size, i);
            const first = u32At(e, 0);
            const count = u32At(e, 4);
            if (first != next or count == 0 or count > f.max_skin_joints) return error.BadSkin;
            next += count;
            if (next > m.skin_joint_count) return error.BadSkin;
            if (!m.stringOk(u32At(e, 8), u32At(e, 12))) return error.BadRange;
            const flags = u32At(e, 16);
            if (flags & ~f.skin_flag_wide != 0) return error.BadFlags;
            if ((flags & f.skin_flag_wide != 0) != f.skinIsWide(count)) return error.BadSkin;
            if (u32At(e, 20) != 0 or !allZero(e[32..64])) return error.BadReserved;
            var hasher = f.SkinHasher.init(count);
            var k: u32 = 0;
            while (k < count) : (k += 1) {
                const j = m.entry(m.skin_joints_off, f.skin_joint_size, first + k);
                if (u32At(j, 0) >= m.node_count) return error.BadSkin;
                if (!m.stringOk(u32At(j, 4), u32At(j, 8))) return error.BadRange;
                if (u32At(j, 12) != 0) return error.BadReserved;
                var fl: [16]f32 = undefined;
                for (&fl, 0..) |*x, q| x.* = f32At(j, 16 + q * 4);
                if (!finite(16, fl)) return error.BadValue;
                hasher.addJoint(m.str(u32At(j, 4), u32At(j, 8)), j[16..80]);
            }
            if (std.mem.readInt(u64, e[24..32], .little) != hasher.final()) return error.BadSkin;
        }
        if (next != m.skin_joint_count) return error.BadSkin;
    }

    /// A node and every primitive of its mesh agree on the skin (both none for a static node).
    fn validateSkinUse(m: Mesh) Error!void {
        // All primitives of one mesh agree on their skin, referenced by a node or not.
        var mi: u32 = 0;
        while (mi < m.mesh_count) : (mi += 1) {
            const info = m.mesh(mi);
            var p: u32 = 1;
            while (p < info.primitive_count) : (p += 1) {
                if (m.primitive(info.first_primitive + p).skin != m.primitive(info.first_primitive).skin) return error.BadSkin;
            }
        }
        var i: u32 = 0;
        while (i < m.node_count) : (i += 1) {
            const n = m.node(i);
            const mesh_ref = n.mesh orelse continue;
            const info = m.mesh(mesh_ref);
            var p: u32 = 0;
            while (p < info.primitive_count) : (p += 1) {
                if (m.primitive(info.first_primitive + p).skin != n.skin) return error.BadSkin;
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
                if (t[7] & ~f.slot_srgb != 0) return error.BadFlags;
            }
        }
    }

    fn validateImages(m: Mesh) Error!void {
        var i: u32 = 0;
        while (i < m.image_count) : (i += 1) {
            const e = m.entry(m.images_off, f.image_size, i);
            if (!m.stringOk(u32At(e, 0), u32At(e, 4))) return error.BadRange;
            if (u32At(e, 8) != 0 or u32At(e, 12) != 0) return error.BadReserved;
        }
    }

    pub fn node(m: Mesh, i: u32) Node {
        const e = m.entry(m.nodes_off, f.node_size, i);
        const parent = u32At(e, 0);
        const mesh_ref = u32At(e, 4);
        return .{
            .parent = if (parent == f.none) null else parent,
            .mesh = if (mesh_ref == f.none) null else mesh_ref,
            .skin = if (m.version != f.format_version and u32At(e, 56) != f.none) u32At(e, 56) else null,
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
            .skin = if (m.version != f.format_version and u32At(e, 52) != f.none) u32At(e, 52) else null,
            .caster_index_count = if (m.version == f.format_version_caster) u32At(e, 60) else 0,
        };
    }

    /// Version 4: the shadow caster triangle list of primitive `i`, `Primitive.caster_index_count` little-endian u16 or u32 indices
    /// (`Primitive.index32`) into the primitive's own vertices, counter-clockwise like `indexBytes`. Empty when it has none.
    pub fn casterIndexBytes(m: Mesh, i: u32) []const u8 {
        const p = m.primitive(i);
        if (p.caster_index_count == 0) return &.{};
        const e = m.entry(m.primitives_off, f.primitive_size, i);
        const size: usize = if (p.index32()) 4 else 2;
        return m.bytes[u32At(e, 56)..][0 .. @as(usize, p.caster_index_count) * size];
    }

    /// The skin vertices of primitive `i`: `vertex_count * skin.vertexStride()` bytes, per vertex four joint indices then
    /// four weights (little-endian u8 or u16, unorm); empty for a static primitive. Same vertex order as `vertexBytes`.
    pub fn skinVertexBytes(m: Mesh, i: u32) []const u8 {
        const p = m.primitive(i);
        const sk = p.skin orelse return &.{};
        const e = m.entry(m.primitives_off, f.primitive_size, i);
        return m.bytes[u32At(e, 48)..][0 .. @as(usize, p.vertex_count) * m.skin(sk).vertexStride()];
    }

    pub fn skin(m: Mesh, i: u32) Skin {
        const e = m.entry(m.skins_off, f.skin_size, i);
        return .{
            .name = m.str(u32At(e, 8), u32At(e, 12)),
            .first_joint = u32At(e, 0),
            .joint_count = u32At(e, 4),
            .wide = u32At(e, 16) & f.skin_flag_wide != 0,
            .hash = std.mem.readInt(u64, e[24..32], .little),
        };
    }

    /// Joint `j` (0 to `joint_count`) of skin `i`, in the glTF `skin.joints` order that the skin vertices index.
    pub fn skinJoint(m: Mesh, i: u32, j: u32) SkinJoint {
        const sk = m.skin(i);
        std.debug.assert(j < sk.joint_count);
        const e = m.entry(m.skin_joints_off, f.skin_joint_size, sk.first_joint + j);
        var out: SkinJoint = .{ .node = u32At(e, 0), .name = m.str(u32At(e, 4), u32At(e, 8)), .ibm = undefined };
        for (&out.ibm, 0..) |*x, q| x.* = f32At(e, 16 + q * 4);
        return out;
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
                .srgb = x[7] & f.slot_srgb != 0,
            };
        }
        return out;
    }

    pub fn image(m: Mesh, i: u32) Image {
        const e = m.entry(m.images_off, f.image_size, i);
        return .{ .uri = m.str(u32At(e, 0), u32At(e, 4)) };
    }
};
