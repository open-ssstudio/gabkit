//! The GKMS mesh format: constants and layout shared by the reader and the writer. Spec: docs/formats/mesh.md.
//! All integers and floats are little-endian; every section starts on a 16-byte boundary.

pub const magic = "GKMS".*;
pub const format_version: u16 = 1;
pub const alignment = 16;

pub const header_size = 64;
pub const node_size = 64;
pub const mesh_size = 64;
pub const primitive_size = 64;
pub const material_size = 112;
pub const image_size = 16;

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
pub const prim_known_flags: u32 = prim_index32 | prim_has_color | prim_generated_normals | prim_generated_tangents | prim_has_uv;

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
    Truncated,
    BadMagic,
    UnsupportedVersion,
    BadHeader,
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
};

pub fn alignUp(n: u64) u64 {
    return (n + (alignment - 1)) & ~@as(u64, alignment - 1);
}
