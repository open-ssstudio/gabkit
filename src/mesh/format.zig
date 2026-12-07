//! The GKMS mesh format: constants and layout shared by the reader and the writer. Spec: docs/formats/mesh.md.
//! All integers and floats are little-endian; every section starts on a 16-byte boundary.

const std = @import("std");

pub const magic = "GKMS".*;
/// Version 1: static meshes. A mesh with no skins is always written as version 1 (byte-identical to what G3-1 wrote).
pub const format_version: u16 = 1;
/// Version 2 adds skins (docs/formats/mesh.md "Skins"): a longer header, the skin and skin-joint tables, a skin reference
/// on nodes and a skin vertex stream on primitives. The reader takes both.
pub const format_version_skin: u16 = 2;
/// Version 3 adds the primitive flag `prim_flat_normals` (docs/formats/mesh.md "Flat primitives"). It has the version 2 layout, with the
/// skin tables allowed to be empty. A mesh with no flat primitive is still written as version 1 or 2, byte-identical to before.
pub const format_version_flat: u16 = 3;
/// Version 4 adds a caster index array to primitives (docs/formats/mesh.md "Shadow casters"): a coarser triangle list over the primitive's
/// own vertices that the shadow passes draw instead of the full one. It has the version 3 layout. Only a mesh with at least one caster
/// is written as version 4; every other mesh keeps the version it had, byte-identical.
pub const format_version_caster: u16 = 4;
pub const alignment = 16;

pub const header_size = 64;
pub const header_size_v2 = 80;
pub const node_size = 64;
pub const mesh_size = 64;
pub const primitive_size = 64;
pub const material_size = 112;
pub const image_size = 16;
pub const skin_size = 64;
pub const skin_joint_size = 80;

/// Most joints in one skin. The runtime skeleton (ozz) holds at most 1024 joints including the ancestors of the skin's joints.
pub const max_skin_joints = 1024;
/// A skin with at most this many joints stores 8-bit joint indices and 8-bit weights (8-byte skin vertex); a larger skin
/// stores 16-bit ones (16-byte skin vertex).
pub const skin_narrow_max_joints = 256;
pub const skin_vertex_stride_narrow = 8;
pub const skin_vertex_stride_wide = 16;
/// Influences per vertex.
pub const skin_influences = 4;
/// The weights of a skin vertex sum to exactly this (255 narrow, 65535 wide).
pub const skin_weight_sum_narrow: u32 = 255;
pub const skin_weight_sum_wide: u32 = 65535;
pub const skin_flag_wide: u32 = 1 << 0;

/// "No reference": node parent, node mesh, primitive material, material texture image.
pub const none: u32 = 0xFFFF_FFFF;

/// The vertex of every primitive, 40 bytes, each attribute a native GPU vertex format.
pub const vertex_stride = 40;
pub const vertex_position_offset = 0; // float32 x3
pub const vertex_normal_offset = 12; // snorm16 x4: xyz, w = 0
pub const vertex_tangent_offset = 20; // snorm16 x4: xyz, w = bitangent sign (+-1)
pub const vertex_uv_offset = 28; // float32 x2
pub const vertex_color_offset = 36; // unorm8 x4, 255 x4 when the source has no colour

pub const prim_index32: u32 = 1 << 0;
pub const prim_has_color: u32 = 1 << 1;
pub const prim_generated_normals: u32 = 1 << 2;
pub const prim_generated_tangents: u32 = 1 << 3;
pub const prim_has_uv: u32 = 1 << 4;
/// Version 2: the primitive has a skin vertex stream (`skin_vertex_off`) and names its skin.
pub const prim_skinned: u32 = 1 << 5;
/// Version 3: the primitive is shaded with the facet normal the pixel stage derives from the world position, so its stored normals
/// and tangents are placeholders and its corners are shared between faces.
pub const prim_flat_normals: u32 = 1 << 6;
/// Version 4: the primitive has a caster index array (`caster_index_off`, `caster_index_count` at offsets 56 and 60 of its record).
pub const prim_has_caster: u32 = 1 << 7;
pub const prim_known_flags: u32 = prim_index32 | prim_has_color | prim_generated_normals | prim_generated_tangents | prim_has_uv;
pub const prim_known_flags_v2: u32 = prim_known_flags | prim_skinned;
pub const prim_known_flags_v3: u32 = prim_known_flags_v2 | prim_flat_normals;
/// The flags a version 4 primitive may set.
pub const prim_known_flags_v4: u32 = prim_known_flags_v3 | prim_has_caster;

pub const AlphaMode = enum(u2) { @"opaque" = 0, mask = 1, blend = 2 };
pub const material_double_sided: u32 = 1 << 2;
pub const material_alpha_mask: u32 = 3;

pub const Slot = enum(u8) { base_color = 0, metallic_roughness = 1, normal = 2, occlusion = 3, emissive = 4 };
pub const slot_count = 5;

pub const Wrap = enum(u8) { repeat = 0, clamp = 1, mirror = 2 };
pub const Filter = enum(u8) { linear = 0, nearest = 1 };

/// Flags byte of a texture slot: the image is sampled as sRGB colour (base colour, emissive) rather than linear data.
/// The colour space belongs to the slot, not the image, because one image may serve slots of both kinds.
pub const slot_srgb: u8 = 1 << 0;

pub const Error = error{
    CorruptData,
    VersionMismatch,
    BadSize,
    BadOffset,
    BadRange,
    BadReserved,
    BadFlags,
    BadValue,
    BadNode,
    BadMesh,
    BadPrimitive,
    BadMaterial,
    BadIndex,
    BadSkin,
};

pub fn alignUp(n: u64) u64 {
    return (n + (alignment - 1)) & ~@as(u64, alignment - 1);
}

pub fn skinVertexStride(wide: bool) u32 {
    return if (wide) skin_vertex_stride_wide else skin_vertex_stride_narrow;
}

pub fn skinIsWide(joint_count: u32) bool {
    return joint_count > skin_narrow_max_joints;
}

/// The identity of a skin: XXH3-64 over the joint count and, per joint, the name length, the name and the 64 bytes of
/// its inverse bind matrix. The GKAN animation container records it, so a skeleton is only ever bound to the skin it was
/// baked from.
pub const SkinHasher = struct {
    h: std.hash.XxHash3,

    pub fn init(joint_count: u32) SkinHasher {
        var h = std.hash.XxHash3.init(0);
        var n: [4]u8 = undefined;
        std.mem.writeInt(u32, &n, joint_count, .little);
        h.update(&n);
        return .{ .h = h };
    }

    pub fn addJoint(s: *SkinHasher, name: []const u8, ibm_le: *const [64]u8) void {
        var n: [4]u8 = undefined;
        std.mem.writeInt(u32, &n, @intCast(name.len), .little);
        s.h.update(&n);
        s.h.update(name);
        s.h.update(ibm_le);
    }

    pub fn final(s: *SkinHasher) u64 {
        return s.h.final();
    }
};
