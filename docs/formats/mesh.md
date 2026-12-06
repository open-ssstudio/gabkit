# Mesh (`GKMS`, versions 1 to 4)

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
| 4 | u16 | version (1; 2 when the mesh has skins, see [Skins](#skins-version-2); 3 when a primitive is flat, see [Flat primitives](#flat-primitives-version-3); 4 when a primitive has a shadow caster list, see [Shadow casters](#shadow-casters-version-4)) |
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
| 20 | u32 | flags: bit 0 32-bit indices (else 16-bit; only when more than 65535 vertices), bit 1 has vertex colour, bit 2 normals were generated (flat), bit 3 tangents were generated, bit 4 has UV0, bit 5 skinned (version 2), bit 6 flat normals (version 3), bit 7 has a caster list (version 4) |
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
| skins, `JOINTS_0` and `WEIGHTS_0` | baked as a version 2 mesh with a skin vertex stream; the skeleton and the clips go to a `GKAN` container ([anim3d.md](anim3d.md)). `JOINTS_1` and up are ignored with a warning |
| animations | baked into the `GKAN` container when the file has a skin; ignored with a warning when it has none |
| morph targets, `KHR_texture_transform` (listed as used), `COLOR_1` and up | ignored with a warning |
| a node `matrix` with shear or a projective last row | error (only translation * rotation * scale) |
| accessors with a misaligned offset or stride, no `bufferView` on `POSITION` or the indices, more than 16M vertices or indices per primitive, non-finite positions, UVs or colours | error |
| cameras, lights | ignored |

## Skins (version 2)

A mesh with at least one skin is written as version 2; a mesh with none is written as version 1, byte-identical to what
G3-1 wrote, so static assets do not change. A reader takes both. The differences:

- **Header, 80 bytes** (the 64 above, then): 64 skin count, 68 skin table offset, 72 skin joint count (all skins), 76 skin
  joint table offset (u32 each). Everything after the header shifts by 16 bytes; the section order is header, nodes,
  meshes, primitives, materials, images, **skins, skin joints**, strings, data.
- **Node, offset 56:** u32 skin index, or none. A node that carries a skinned mesh names its skin; the node's own transform
  does not move the skinned vertices (the skin matrices are in the skeleton's root space, see [3d.md](../3d.md#animation-g3-2-phase-1)).
- **Primitive:** flag bit 5 `skinned`; offset 48 u32 byte offset of the skin vertex array (none when static), offset 52
  u32 skin index (none when static). The skin vertices have the same order and count as the vertices.
- **Skin (64 bytes):** 0 u32 first joint (into the skin joint table), 4 u32 joint count (1 to 1024), 8 and 12 u32 name
  offset and length, 16 u32 flags (bit 0 wide), 20 u32 zero, 24 u64 skin hash, 32 32 bytes zero.
- **Skin joint (80 bytes):** 0 u32 node, 4 and 8 u32 name offset and length, 12 u32 zero, 16 f32 x16 inverse bind
  matrix (column-major, `m[col * 4 + row]`). The order is the glTF `skin.joints` order, which the skin vertices index.
- **Skin vertex:** narrow (a skin of at most 256 joints) 8 bytes: u8 x4 joint indices, then unorm8 x4 weights; wide
  (257 to 1024 joints) 16 bytes: u16 x4 joints, then unorm16 x4 weights. The weights sum to exactly 255 (narrow) or 65535
  (wide), strongest first; a vertex with no weight is joint 0 with the full weight.
- **Skin hash:** XXH3-64 (seed 0) over the joint count, then per joint the name length, the name bytes and the 64 bytes of
  the inverse bind matrix. The `GKAN` container records it so a skeleton only binds to the skin it was baked from.

The baker reads `JOINTS_0` and `WEIGHTS_0` only (four influences, sorted strongest first and quantised by largest remainder so they sum exactly), requires
every joint index to be inside the skin and refuses a primitive of a skinned mesh that lacks `JOINTS_0` or `WEIGHTS_0`.
A mesh used both with and without a skin by different nodes is an error. The vertex dedup, the optimiser passes and
the index order treat the skin vertex as part of the vertex.

## Flat primitives (version 3)

Primitive flag bit 6, `flat normals`, marks a primitive that is shaded with the facet normal, which the pixel stage derives from the
screen-space derivatives of the world position (turned to face the viewer). Its stored normals and tangents are placeholders (+Y and +X,
sign +1) and are never read, so the baker merges its corners by position, UV, colour and skin alone: a faceted model that needed
a vertex per corner (4,409 for 1,560 triangles) needs one per distinct point (874). A flat primitive ignores its material's normal
map, so the baker leaves a primitive whose material has one unflattened. The flag is per primitive and is set by the mesh setting
`flat` ([assets.md](../assets.md)). A version 3 blob has the version 2 layout (header of 80 bytes) and its skin tables may be empty,
so a static flat mesh is a version 3 blob with no skins.

## Shadow casters (version 4)

A shadow map only needs a silhouette, so a model drawn many times into it (a crowd, seen from every cascade and light) can use a coarser
triangle list than the colour pass. A primitive may carry a **caster list** beside its normal index list. The mesh setting `shadow_ratio`
([assets.md](../assets.md)) asks the baker for it; 0 (the default) bakes none and leaves the output unchanged.

- **What it is.** A triangle list of indices into the **primitive's own vertices**. It adds no vertex data: the baker merges the corners
  that share a position (and a skin weight set, for a skinned primitive) into one index, then simplifies with meshoptimizer's
  quadric simplifier to about `shadow_ratio` of the triangles (`meshopt_SimplifySparse`, so the unused duplicate corners do not count as seams), with no error limit so the count decides (a mesh whose topology stops
  collapses early keeps more triangles than the ratio asks for). The simplifier only deletes vertices, so every index in
  the list is a vertex of the full mesh with its skin weights and its VAT texel. A skinned draw or a VAT draw of the caster list reads the
  same animation data as the full draw, which is why the VAT and the skin streams are unchanged (see [vat.md](vat.md)). The list uses the primitive's
  index width, little-endian, counter-clockwise, and is reordered for the vertex cache (when `optimize` is on).
- **Which primitives.** Every primitive of the file except an alpha-masked one (its silhouette depends on the texture), and only when
  the result is smaller than the full list in triangles or in vertices used.
- **Header.** A version 4 blob has the version 2 layout (header of 80 bytes), so a static mesh with a caster list has an empty skin table.
- **Primitive.** Flag bit 7 `has caster`; offset 56 u32 byte offset of the caster list (16-aligned, inside the data section), offset 60 u32
  index count (a positive multiple of 3). Both are `none` and 0 when the flag is clear. In versions 1 to 3 these 8 bytes are zero.
- **The reader** checks the flag against the fields, the offset, the range and that every index is below the primitive's vertex count.
  `Mesh.primitive(i).caster_index_count` and `Mesh.casterIndexBytes(i)` read it (empty and 0 without one).
- **Compatibility.** Only a mesh with at least one caster list is written as version 4; every other mesh keeps the version it had, byte for
  byte, and every older file loads and draws as before. A version 4 blob with no caster list is an error (it would be a version 1 to 3 blob).
  A VAT binds to the mesh by its hash, so a mesh baked with a caster list needs its VAT baked with it (the baker does both together).

## Versioning

Versions 1 to 4. A reader rejects any other version, nonzero reserved bits and flag bits its version does not know
(version 2 adds primitive flag bit 5 and skin flag bit 0, version 3 adds primitive flag bit 6, version 4 adds primitive flag bit 7 and the
two caster fields). Additive changes bump the version; a mesh that does not use
a newer feature is still written in the oldest version that can hold it.
