# Vertex-animation texture (`GKVT`, version 1)

One little-endian blob per skinned glTF file that opts in with the mesh setting `vat = true`, written by `gk-asset-bake`
next to the file's `GKMS` mesh and `GKAN` container (pack kind 16 `vat`, id `assets.vatId(mesh_id)` = `subId(mesh_id, "vat")`,
see [asset-pack.md](asset-pack.md) and [`docs/assets.md`](../assets.md)). It holds the skinned position and normal of every
vertex of the mesh in every frame of the chosen clips, packed into one texture, so a vertex shader plays an animation with a
texture fetch and a blend instead of skinning. The reader and writer are one file, [`src/mesh/vat.zig`](../../src/mesh/vat.zig),
exported as `gk_mesh.vat` (`Vat.parse`, `build`); the constants and the codecs are in the same file, so the layout lives in one
place. The renderer side is in [`docs/3d.md`](../3d.md#gpu-skinning-and-vat-crowds).

`Vat.parse` validates the whole blob once and returns an error (never asserts) for any bad offset, range, count, flag, reserved
byte, non-finite float, texture size or clip table. After it succeeds the accessors cannot fail for in-range arguments and
allocate nothing. A blob is a pure function of the mesh, the clips and the settings: the same inputs give the same bytes.

## Why a separate blob, not a GKMS extension

- **GKMS and GKAN stay byte-identical** for every asset that does not opt in, and for those that do: the `vat` entry is added
  beside them and the mesh and container entries do not change.
- **A VAT is a derived product** of (mesh, clips, settings). A game may bake it into another pack than the mesh, load it only
  on the platforms or quality levels that use it, or leave it out and skin on the GPU or the CPU from the same mesh.
- **It is large** (megabytes, against kilobytes for the mesh), and it is uploaded to a GPU texture as is. Keeping it out of the
  mesh blob keeps the mesh small to load and hash, and a pack can stream or evict it on its own.

It binds to its mesh by hash (`mesh_hash`), so a VAT can never be applied to a mesh it was not baked for.

## Layout

Every section starts on a 16-byte boundary and the sections follow each other in this order with no gaps, so every offset is
implied by the counts; the header repeats them and the reader checks they agree. Integers and floats are little-endian.

| Section | Entry size | Count |
|---|---|---|
| header | 96 | 1 |
| primitives | 16 | `prim_count` |
| clips | 64 | `clip_count` |
| strings | 1 | `strings_len` (UTF-8, no terminators; entries are `off, len`) |
| texture | 8 (one texel) | `tex_width * tex_height`; starts at `data_off = align16(strings end)` and ends at the end of the file |

The file size is exactly `data_off + tex_width * tex_height * 8`.

### Header (96 bytes)

| Offset | Type | Field |
|---:|---|---|
| 0 | `[4]u8` | magic `GKVT` |
| 4 | u16 | version (1) |
| 6 | u16 | flags (0) |
| 8 | u32 | file size |
| 12 | u32 | vertices per frame: the total over the VAT primitives (at least 1) |
| 16 | u32 | primitive count (at least 1) |
| 20 | u32 | clip count (at least 1) |
| 24 | u32 | frame count: frames of all clips together (1 to 1048576) |
| 28, 32 | u32 | texture width and height in texels (each 1 to 16384) |
| 36, 40 | u32 | offsets of the primitive table and the clip table |
| 44, 48 | u32 | strings offset and length |
| 52 | u32 | texture (data) offset |
| 56 | u64 | `mesh_hash`: XXH3-64 (seed 0) of the whole GKMS blob, `std.hash.XxHash3.hash(0, mesh.bytes)` |
| 64 | f32 x3 | `bound_min`: the quantisation box minimum (finite) |
| 76 | f32 x3 | `bound_max`: the box maximum (finite, each axis at least `bound_min`) |
| 88 | 8 bytes | zero |

### Primitive (16 bytes)

The VAT covers every primitive of the GKMS mesh that the baked skin deforms (setting `vat_skin`, default 0), in
primitive-table order, and the vertices are in the baked (post-optimisation) GKMS vertex order of each primitive.

| Offset | Type | Field |
|---:|---|---|
| 0 | u32 | `mesh_primitive`: index in the GKMS primitive table (strictly ascending over the table) |
| 4 | u32 | `vertex_count`: the primitive's vertex count (at least 1; must equal the GKMS primitive's) |
| 8 | u32 | `vertex_base`: index of its first vertex within one frame, cumulative in table order (the first is 0; the reader checks it) |
| 12 | u32 | zero |

The counts add up to the header's vertex count. The index of vertex `v` of table primitive `i` within a frame is
`prim(i).vertex_base + v`.

### Clip (64 bytes)

| Offset | Type | Field |
|---:|---|---|
| 0, 4 | u32 | name offset, length (strings) |
| 8 | u32 | `start_frame`: first global frame of the clip |
| 12 | u32 | `frame_count` (at least 1) |
| 16 | f32 | `fps`: frames per second, finite and above 0 (the baker's effective rate, see Playback) |
| 20 | u32 | flags: bit 0 loop (else one-shot) |
| 24 | f32 x3 | `aabb_min`: object-space bounds of the clip's skinned positions over all its frames (the culling bound) |
| 36 | f32 x3 | `aabb_max` |
| 48 | 16 bytes | zero |

The frames of the clips are contiguous in table order: `start_frame` of clip 0 is 0 and each next one equals the previous
`start_frame + frame_count`; the last clip ends at the header's frame count. The clip AABBs are exact (over the unquantised
positions); the quantised positions can lie a quantisation step outside them.

## The texture

One atlas holds every frame of every clip. A texel is `RGBA16 unorm`, 8 bytes: four little-endian u16, in the order r, g, b, a.
The stored bytes are exactly what the renderer uploads, unchanged (GabKit's renderer puts them in a read-only storage buffer and
reads each texel as two u32, dividing the position by 65535 itself; a renderer with sampled integer textures can use `R16G16B16A16_UINT`,
one with unorm filtering `R16G16B16A16_UNORM`; `Vat.texels()` is the whole
`tex_width * tex_height * 8` bytes; the section is 16-byte aligned, the blob may not be, so a reader does not cast the slice
to a wider pointer type). Rows run from the top, `x` from the left.

- **rgb: position.** The object-space position quantised over the mesh-wide box `bound_min..bound_max`, which is the union of
  every sampled position of every clip, grown by `1e-6 * max(1, largest absolute coordinate)` on every axis so a flat axis still
  has an extent. Per axis, `u = round((p - min) / (max - min) * 65535)`, clamped to 0 to 65535 (an axis with no extent stores 0).
  Decode, which the vertex shader does: `p = min + (u / 65535) * (max - min)`. The error is at most half a step,
  `(max - min) / 131070`, plus f32 rounding.
- **a: normal.** The unit normal, octahedral-packed into 16 bits: the low byte is the octahedral x, the high byte the y.

  Encode (`vat.encodeNormal`):
  ```
  l  = |n.x| + |n.y| + |n.z|
  p  = n.xy / l
  if n.z < 0:  p = (1 - |p.yx|) * signNotZero(p)          // componentwise: p.x' = (1 - |p.y|) * sign(p.x), p.y' = (1 - |p.x|) * sign(p.y)
  byte_x = round((p.x * 0.5 + 0.5) * 255),  byte_y = round((p.y * 0.5 + 0.5) * 255)     // round half away from zero
  a = byte_x | (byte_y << 8)
  ```
  `signNotZero(x)` is 1 for `x >= 0` and -1 otherwise. A zero or non-finite input encodes +Z.

  Decode (`vat.decodeNormal`, mirrored in the shader):
  ```
  p = (byte_x / 255 * 2 - 1,  byte_y / 255 * 2 - 1)
  n = (p.x, p.y, 1 - |p.x| - |p.y|)
  if n.z < 0:  n.xy = (1 - |n.yx|) * signNotZero(n.xy)
  n = normalize(n)
  ```
  The decode error is below 0.02 per component. A shader that reads integers uses `a16` directly; one that
  samples a unorm recovers it with `uint a16 = uint(round(texel.a * 65535.0))`; then `byte_x = a16 & 255`, `byte_y = a16 >> 8`. Packed normals cannot be blended:
  decode both frames, blend the vectors, then normalise.

**Texel index** of global frame `f`, vertex `v` (the index within the frame, `vertex_base` included):
`i = f * vertex_count + v`; the texel is at `(x, y) = (i % tex_width, i / tex_width)`. The unused tail texels are zero.
`tex_width * tex_height` must be at least `frame_count * vertex_count`; the reader checks the byte length is exactly
`tex_width * tex_height * 8`.

**Size.** `width = min(max_size, nextPow2(ceil(sqrt(total))))` and `height = ceil(total / width)`, where `total` is
`frame_count * vertex_count` (`vat.textureSize`). A power-of-two width is the friendliest for every GPU and tool, and the
square-ish atlas fits both sides in the limit whenever `total <= max_size^2`. `max_size` is the setting `vat_max_size`
(256 to 16384, default 4096). 4096 is the Vulkan-guaranteed minimum `maxImageDimension2D`, so a 4096 texture is portable;
the reader accepts up to 16384 and a renderer checks its own limit (GabKit's `Drawer.loadVat` refuses an atlas over 128 MiB with `VatTooLarge`). A bake that does not fit fails with an error that names
the asset, the texel count and the limit and suggests fewer clips, a lower `vat_fps` or fewer vertices.

## Playback

`fps` is the rate the baker stored (see below), `time` is in seconds, `n = frame_count`:

```
frame_position = loop ? mod(time * fps, n) : min(time * fps, n - 1)       // one-shots clamp below at 0 too
f0 = floor(frame_position)                                                // clamped to n - 1
f1 = loop ? (f0 + 1) mod n : min(f0 + 1, n - 1)                           // a loop's last frame blends into its first
t  = frame_position - f0                                                  // 0 when f0 == f1
value = lerp(decode(start_frame + f0), decode(start_frame + f1), t)       // positions lerp; normals decode, lerp, normalise
```

`Clip.locate(time)` returns `{frame0, frame1, t}` with global frame indices (a non-finite time counts as 0). Blending reads two
texels per vertex per attribute.

**What the baker samples.** The clip's duration is the GKAN clip duration. A *looping* clip samples
`N = max(1, round(duration * fps))` frames at `t_i = i * duration / N` and stores `fps_eff = N / duration`, so frame `N - 1` is
one step before the loop point and the wrap from the last frame to the first is one regular step (seamless). A *one-shot* clip
samples `N = max(2, ceil(duration * fps - 0.001) + 1)` frames at `t_i = duration * i / (N - 1)` and stores
`fps_eff = (N - 1) / duration`, so its last frame is exactly the end pose. (The 0.001 keeps float noise, such as 0.8 s held as
the nearest f32, from adding a frame.) Which clips loop is the setting `vat_once`: the clips it names are one-shots, every
other VAT clip loops. Sampling is `gk_anim3d` `Instance.evaluate` (the clip played with `loop = false` at `t_i`), so the
texture shows what the runtime produces: ozz's key optimisation and the clip's own interpolation apply.

## Shadow caster lists

A mesh baked with `shadow_ratio` (GKMS version 4, [mesh.md](mesh.md#shadow-casters-version-4)) has a coarser triangle list for the shadow passes. It indexes the
primitive's own vertices, so the VAT has **no extra rows and no remap**: the shadow vertex stage fetches the texel of the same vertex id
as the colour pass does. A separate caster vertex set would need either a second set of texels (the texture grows with the vertex count
times the frame count) or an id table read per vertex; reusing the original ids costs neither. The VAT only changes because it binds to
the mesh by hash, so it is rebaked with the mesh.

## Skinning rule

The VAT and the GPU skin vertex shader (`pbr-skin`) use the same rule; `tools/asset-bake/vat_bake.zig` `skinVertex` is the
reference. For a vertex with joints `j_0..3` and weights `w_0..3` (the GKMS skin vertex, narrow weights over 255, wide over
65535, summing to 1) and the skin matrices `S` that `Instance.skinMatrices()` gives (model matrix times inverse bind matrix,
in the GKMS joint order):

```
M        = sum_i w_i * S[j_i]                  // the weighted sum of the matrices
position = M * (p, 1)                          // only the upper 3 x 4 is used
normal   = normalize(mat3(M) * n)              // the upper 3 x 3 of the blended matrix: NOT an inverse transpose
```

`p` and `n` are the vertex's bind position (f32 x3 at offset 0 of the GKMS vertex) and normal (snorm16 x3 at offset 12). A
degenerate normalisation input (length below 1e-12 or not finite) falls back to the bind normal. The upper 3 x 3 is exact for
rigid motion and uniform scale; a non-uniform scale in a joint skews the normal slightly, the same on the GPU path.


## Rigid primitives

A VAT primitive is a primitive of the mesh, not necessarily a skinned one. The baker also bakes a **static** primitive whose node is
a joint of `vat_skin` or descends from one (a weapon or a helmet on a bone node), as if it were fully weighted to that joint: per
frame each vertex is `model[joint] * L * p`, where `model[joint]` is the sampled joint's model matrix (the glTF world space of the
hierarchy, as for the skinned vertices), `L` is the product of the local matrices from the joint's node down to the primitive's node
(fixed in the animation), and the normal follows the same upper 3 x 3 rule as skinning. Primitives that are neither (a primitive
of another skin, a static one on no joint of the skin) are left out of the VAT with a warning that lists them, and a crowd unit does
not draw them. A primitive placed by several nodes is baked once, for the first node. The reader's `matches` only checks the
mesh hash and each primitive's vertex count, so it accepts both kinds.

## The reader

```zig
const vat = @import("gk_mesh").vat;
const v = try vat.Vat.parse(bytes);          // validates everything; bytes must outlive v
if (!v.matches(mesh)) return error.WrongVat; // once at load: hashes the mesh bytes
const clip = v.clip(v.findClip("walk").?);
const b = clip.locate(time);                 // frame0, frame1, t
const d = v.decode(b.frame0, vertex);        // CPU reference of the shader fetch: .position, .normal
gpu.upload(v.texels());                       // 8-byte texels, as stored
```

`matches(m)` is true when the hash of `m.bytes` equals `mesh_hash` and every VAT primitive is a primitive of `m` with the
same vertex count (a skinned one, or a rigid one carried by a joint: see "Rigid primitives"). A tampered hash or another mesh is false.

## Bake settings

All on the `mesh` kind, off by default (a file with `vat = false` bakes exactly what it did before): `vat`, `vat_fps` (1 to 240,
default 30), `vat_clips` (names; empty bakes every non-additive clip of the skeleton in container order, else the order given),
`vat_once` (names of one-shot clips), `vat_skin` (default 0), `vat_max_size` (256 to 16384, default 4096); see
[`docs/assets.md`](../assets.md#import-settings). The bake fails, naming the asset, for `vat` on a file with no skinned mesh, a
skin with no animation clips, no clips selected, an unknown or additive clip name, a `vat_skin` out of range, a setting out of
range and a texture over `vat_max_size`.

## Errors

`Vat.parse` returns `CorruptData` (the blob ends early or the magic is wrong), `VersionMismatch`, `BadFlags` (flags or a clip flag bit
the version does not know), `BadSize` (the file size field or the texture data length is wrong), `BadOffset` (a section is not
where the counts put it), `BadRange` (a name outside the strings), `BadReserved` (nonzero reserved bytes), `BadValue` (a zero
count, too many frames, a non-finite or unordered bound or clip box, `fps` not finite or not above 0), `BadPrimitive` (primitives
not ascending, empty, a wrong `vertex_base` or total), `BadClip` (non-contiguous frames, an empty clip or a wrong total) and
`BadTexture` (a side of 0 or over 16384, or too few texels for the frames).

## Versioning

Version 1. `Vat.parse` switches on the version with one arm for 1 and returns `VersionMismatch` for any other, then
rejects nonzero flags (header flags are 0 in version 1; clip flag bit 0 is the only clip flag) and nonzero reserved bytes.
Additive changes bump the version and add an arm; a version 1 file stays readable by the version 1 arm.
