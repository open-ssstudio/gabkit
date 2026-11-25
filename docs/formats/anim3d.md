# Skeleton and animation container (`GKAN` v1)

One little-endian blob per skinned glTF file, written by `gk-asset-bake` next to the file's `GKMS` mesh (pack kind 15
`anim3d`, id `assets.anim3dId(mesh_id)` = `subId(mesh_id, "anim3d")`, see [asset-pack.md](asset-pack.md)). It holds the
skeletons of the file's skins and their animation clips. The reader is `gk_gkan` ([`src/anim3d/gkan.zig`](../../src/anim3d/gkan.zig),
`Gkan.parse`), the runtime is `gk_anim3d` ([3d.md](../3d.md#animation-g3-2-phase-1)). A glTF with skins and no animations still
gets a container (skeletons, no clips); a glTF without skins gets none.

`Gkan.parse` validates the whole blob once (offsets, ranges, counts, joint map, reserved bytes, hash) and returns an error,
never asserts; afterwards the accessors cannot fail and allocate nothing.

## Why ozz archives inside a header of our own

The skeleton and every clip are stored as an ozz-animation archive (ozz's own little-endian binary format, produced by its
offline builders and read by its runtime `Load`). The bake does ozz's compression work once (the quantised, sorted-key
runtime animation is what ozz samples fastest), and the runtime loads it with no conversion. The GKAN header exists
because the archives carry no names for our purposes, no skin mapping, no hash and no bounds: it adds the names, the map
from GKMS skin joint order to ozz joint order, the skin identity and a content hash.

**Trust.** ozz's `Load` does no bounds checking of the archive. GKAN therefore guarantees only what its hash covers: a
blob that passes `Gkan.parse` is bit-for-bit what the baker wrote, and the archives are trusted from the baker. A
container from an untrusted source is not safe to load; the pack hash and the pack's own distribution (signed content)
are the integrity story, as for every other blob.

## Layout

Sections follow in this order, each payload 16-byte aligned: header, skeleton table, animation table, strings (UTF-8, no
terminators; entries are `off, len`), data.

### Header (64 bytes)

| Offset | Type | Field |
|---:|---|---|
| 0 | `[4]u8` | magic `GKAN` |
| 4 | u16 | version (1) |
| 6 | u16 | flags (0) |
| 8 | u32 | file size |
| 12 | u32 | skeleton count (at most 256) |
| 16 | u32 | animation count (all skeletons) |
| 20, 24 | u32 | offsets of the skeleton table and the animation table |
| 28, 32 | u32 | strings offset and length |
| 36 | u32 | data offset (16-aligned) |
| 40 | u64 | XXH3-64 (seed 0) of every byte after the header |
| 48 | 16 bytes | zero |

### Skeleton (64 bytes)

| Offset | Type | Field |
|---:|---|---|
| 0, 4 | u32 | name offset, length (the skin's name) |
| 8 | u32 | skin index in the sibling GKMS |
| 12 | u32 | skin joint count |
| 16 | u32 | joint count of the ozz skeleton (the skin's joints plus all their ancestors; at most 1024) |
| 20, 24 | u32 | offset and length of the ozz skeleton archive |
| 28 | u32 | offset of the skin map: `skin joint count` x u16, for each skin joint (GKMS order) its ozz joint index |
| 32 | u64 | skin hash: the GKMS skin's identity (XXH3 over the joint count and each joint's name and inverse bind matrix) |
| 40, 44 | u32 | first animation index, animation count (the clips of one skeleton are contiguous) |
| 48 | 16 bytes | zero |

A runtime binds a skeleton to a mesh only when the skin hash matches (`Rig.matchesMesh`); a mesh and a container baked from
different files, or from the same file before an edit to the skin, are refused at load rather than skinned wrongly.

### Animation (48 bytes)

| Offset | Type | Field |
|---:|---|---|
| 0, 4 | u32 | name offset, length (unique per skeleton: a repeated glTF name becomes `name#index`, with a bake warning) |
| 8 | u32 | skeleton index |
| 12 | u32 | flags: bit 0 additive |
| 16 | f32 | duration in seconds |
| 20 | u32 | joint count the clip was built for (equals the skeleton's) |
| 24, 28 | u32 | offset and length of the ozz animation archive |
| 32 | 16 bytes | zero |

## How the bake builds it

- **Skeleton.** The skin's joints plus every ancestor up to the scene root, in node order, with each node's local
  translation, rotation and scale from the glTF. ozz orders joints depth first; the baker records the resulting order by
  name in the skin map and checks it. Errors: a skin joint outside the exported scene, a joint listed twice, more than 1024
  skin joints or more than 1024 skeleton joints, and a mesh used by nodes with different skins (or by both skinned and
  unskinned nodes).
- **Clips.** A glTF animation is baked for every skeleton whose joints it drives. Channels that target a node outside
  the skeleton are skipped, and so are morph weight channels; a joint with no channel gets a rest-pose key. A clip that
  drives no joint of any skin is dropped with a warning. The earliest key of the whole glTF animation (all its
  channels, so the clips of several skins stay in sync) is moved to time 0, and a clip shorter than 1/30 s gets a duration of
  1/30 s, the last pose held for the rest (a single-key clip is a still pose). Key times must strictly increase and two channels must not drive the same
  property of one joint (errors).
- **Interpolation.** LINEAR is kept. STEP gets an extra key `1e-4` s before each jump (or at the midpoint of a shorter
  interval) so ozz's linear sampler reproduces the hold; a warning notes it. CUBICSPLINE is resampled at `anim_rate` Hz
  (default 30) from the evaluated spline, with a warning (ozz has no tangent keys).
- **Optimiser.** ozz's `AnimationOptimizer` runs by default with tolerance `1e-3` and distance `0.1`
  (`anim_tolerance`, `anim_distance`; `.anim_optimize = false` turns it off). It removes keys that the surrounding keys
  reproduce within the tolerance, so poses of an optimised clip match the source within it, not bit-for-bit.
- **Additive.** Clips named in `.anim_additive` are built as deltas against their first keys and flagged additive.
- **Not baked.** glTF `extras` events and markers are skipped (a later phase may add an event track), as are morph target
  weights and `KHR_animation_pointer`. Scale is kept (ozz stores full translation, rotation and scale).

## Versioning

Version 1 only. A reader rejects any other version and any nonzero reserved or flag bit. Additive changes bump the version.
