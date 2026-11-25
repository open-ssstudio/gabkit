# Mesh v1 (`GKMS`)

One little-endian blob per glTF file, written by `gk-asset-bake` (kind `mesh`, pack kind 14, see
[asset-pack.md](asset-pack.md) and [`docs/assets.md`](../assets.md)). The reader is `gk_mesh` ([`src/mesh/read.zig`](../../src/mesh/read.zig),
`Mesh.parse`); the writer is [`src/mesh/write.zig`](../../src/mesh/write.zig) and `src/mesh/format.zig` holds the constants.
Overview of the 3D work: [`docs/3d.md`](../3d.md).

`Mesh.parse` validates the whole blob once and returns an error (never asserts) for any bad offset, range, reference,
flag, reserved byte, non-finite float or out-of-range index. After it succeeds the accessors cannot fail and allocate
nothing. A blob is a pure function of its source: the same file, buffers and settings give the same bytes.

## Layout

Every section starts on a 16-byte boundary and the sections follow each other in this order with no gaps, so every
offset is implied by the counts; the header repeats them and the reader checks they agree. Integers and floats are
little-endian. A reference of `0xFFFFFFFF` means none.

| Section | Entry size | Count |
|---|---|---|
| header | 64 | 1 |
| nodes | 64 | `node_count` |
| meshes | 64 | `mesh_count` |
| primitives | 64 | `primitive_count` |
| materials | 112 | `material_count` |
| images | 16 | `image_count` |
| strings | 1 | `strings_len` (UTF-8, no terminators; entries are `off, len`) |
| data | | vertex and index arrays, each 16-byte aligned; starts at `data_off = align16(strings end)` |

### Header (64 bytes)

| Offset | Type | Field |
|---|---|---|
| 0 | `[4]u8` | magic `GKMS` |
| 4 | u16 | version (1) |
| 6 | u16 | flags (0) |
| 8 | u32 | file size |
| 12, 16, 20, 24, 28 | u32 | node, mesh, primitive, material, image counts |
| 32, 36, 40, 44, 48 | u32 | offsets of the nodes, meshes, primitives, materials, images |
| 52, 56 | u32 | strings offset and length |
| 60 | u32 | data offset |

### Node (64 bytes)

The scene's node hierarchy is **kept**, not flattened, so a game can animate or re-parent parts and instance a model
under a parent. Nodes are in depth-first order and a parent always precedes its children (`parent < index`), so one
linear pass computes world matrices.

| Offset | Type | Field |
|---|---|---|
| 0 | u32 | parent node, or none |
| 4 | u32 | mesh index, or none |
| 8, 12 | u32 | name offset, length (strings) |
| 16 | f32 x3 | translation |
| 28 | f32 x4 | rotation, unit quaternion x y z w (checked to within 1% of unit length) |
| 44 | f32 x3 | scale |
| 56 | 8 bytes | zero |

The baker takes the glTF default scene (else the first, else every root node), emits nodes depth-first and decomposes
`matrix` nodes into translation, rotation and scale (a mirroring matrix becomes a negative X scale). Only meshes that a
node uses are written, in first-use order, and meshes used by several nodes are written once.

### Mesh (64 bytes)

| Offset | Type | Field |
|---|---|---|
| 0, 4 | u32 | first primitive, primitive count (the meshes partition the primitive table in order) |
| 8, 12 | u32 | name offset, length |
| 16, 28 | f32 x3 | local AABB min, max (union of the primitives') |
| 40 | f32 x4 | bounding sphere: centre xyz, radius (centre of the AABB, radius reaching its farthest vertex) |
| 56 | 8 bytes | zero |

### Primitive (64 bytes)

| Offset | Type | Field |
|---|---|---|
| 0, 4 | u32 | vertex count, index count (a multiple of 3, triangle list) |
| 8, 12 | u32 | byte offsets of the vertex and index arrays (16-byte aligned, inside the data section) |
| 16 | u32 | material index, or none |
| 20 | u32 | flags: bit 0 32-bit indices (else 16-bit; only when more than 65535 vertices), bit 1 has vertex colour, bit 2 normals were generated (flat), bit 3 tangents were generated, bit 4 has UV0 |
| 24, 36 | f32 x3 | local AABB min, max |
| 48 | 16 bytes | zero |

Every primitive has the same 40-byte vertex, each attribute in a native GPU vertex format:

| Offset | Format | Attribute |
|---|---|---|
| 0 | float32 x3 | position |
| 12 | snorm16 x4 | normal (xyz, w = 0) |
| 20 | snorm16 x4 | tangent (xyz, w = bitangent sign, +1 or -1) |
| 28 | float32 x2 | UV0 (zero when the source has none; the flag says so) |
| 36 | unorm8 x4 | colour (255 x 4 when the source has none) |

Vertices are deduplicated by their packed bytes. With `.optimize` (the default) the triangles are reordered for the
vertex cache, then overdraw (threshold 1.05), then the vertices for fetch order, by meshoptimizer. The index buffer's
winding is the source's: counter-clockwise front faces (the glTF convention).

Missing normals are generated flat (per triangle). Missing tangents are generated MikkTSpace-compatible by
meshoptimizer when there are UVs (the glTF specification asks for exactly that), else an arbitrary perpendicular of the normal.
The sign of w follows glTF whether the tangent came from the file or was generated: the bitangent `cross(normal, tangent) * w`
points toward the top of the image, along -V (meshoptimizer's own w has the opposite sign, so the baker negates it).

### Material (112 bytes)

| Offset | Type | Field |
|---|---|---|
| 0 | f32 x4 | base colour factor (linear RGBA) |
| 16 | f32 x3 | emissive factor (`KHR_materials_emissive_strength` is folded in) |
| 28 | f32 | alpha cutoff |
| 32, 36 | f32 | metallic, roughness |
| 40, 44 | f32 | normal scale, occlusion strength |
| 48 | u32 | flags: bits 0-1 alpha mode (0 opaque, 1 mask, 2 blend), bit 2 double sided |
| 52, 56 | u32 | name offset, length |
| 60 | u32 | zero |
| 64 | 5 x 8 bytes | texture slots, in order base colour, metallic-roughness, normal, occlusion, emissive: `u32 image or none`, `u8 wrap_s`, `u8 wrap_t` (0 repeat, 1 clamp, 2 mirror), `u8 filter` (0 linear, 1 nearest), `u8 flags`: bit 0 sRGB (set for the base colour and emissive slots; the same image may be sRGB in one slot and linear in another) |
| 104 | 8 bytes | zero |

The primitive's material reference is per primitive, so one mesh can mix materials.

### Image (16 bytes)

| Offset | Type | Field |
|---|---|---|
| 0, 4 | u32 | URI offset, length (strings) |
| 8 | u32 | zero (colour space is per texture slot) |
| 12 | u32 | zero |

The URI is the image's path **relative to the asset root** (`textures/hero.png`), normalised, so it is also the path of
the `texture` asset the baker made from it. The mesh does not embed texels. The baker requires the file to be a PNG or
JPEG inside the root; a missing image, an embedded or data-URI image, a path leaving the root (or a symbolic link that
does) and an image used through `TEXCOORD_1` or higher are bake errors. The driver also requires the path to be a
standalone `texture` asset of the project, in any pack; the game loads that pack before it uses the mesh ([3d.md](../3d.md#the-mesh-bake)).

A material without a texture slot keeps normal scale and occlusion strength 1.

## What the baker supports

| glTF | Handling |
|---|---|
| `.gltf` with external or data-URI buffers, `.glb` | read; external buffers are recorded as dependencies of the asset (editing one rebakes it) |
| triangle lists, indexed or not, u8/u16/u32 indices | baked; other primitive modes are errors |
| POSITION, NORMAL, TANGENT, TEXCOORD_0, COLOR_0 (vec3 or vec4, float or normalized integer) | baked; further attribute sets are ignored with a warning |
| `KHR_mesh_quantization`, `KHR_materials_emissive_strength` | supported |
| any other `extensionsRequired` (Draco, meshopt compression, ...) | error |
| skins, animations, morph targets, `KHR_texture_transform` (listed as used), `COLOR_1` and up | ignored with a warning (G3-2 reads skins and animations) |
| a node `matrix` with shear or a projective last row | error (only translation * rotation * scale) |
| accessors with a misaligned offset or stride, no `bufferView` on `POSITION` or the indices, more than 16M vertices or indices per primitive, non-finite positions, UVs or colours | error |
| cameras, lights | ignored |

## Versioning

Version 1 only. A reader rejects any other version, nonzero reserved or flag bits it does not know. Additive changes
bump the version.
