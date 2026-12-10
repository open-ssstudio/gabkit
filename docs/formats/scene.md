# Scene v1 (`GKSC`)

A baked scene is one little-endian blob per `*.scene.zon`, stored in a pack as asset kind 18 (`scene`,
[asset-pack.md](asset-pack.md)). The asset bake writes it ([`docs/scene.md`](../scene.md)); the runtime reader is
`gk_scene.Scene` in [`src/scene/root.zig`](../../src/scene/root.zig) and the writer is `format.write` in
[`src/scene/format.zig`](../../src/scene/format.zig). Every instance and variant is already expanded: the blob is a flat
list of objects and one table per component type, in fixed-size records, with no names and no pointers. A layout change
bumps the version and this page.

The base address must be 8-byte aligned (pack payloads are 16-aligned). Integers are unsigned unless stated, floats are
IEEE f32. Every section starts at a multiple of 8.

## Header (40 bytes)

| Offset | Type | Field |
|---:|---|---|
| 0 | byte[4] | Magic `GKSC` |
| 4 | u16 | Version, 1 |
| 6 | u16 | Reserved, 0 |
| 8 | u64 | Content hash: xxHash3-64 (seed 0) of bytes 16 to the end |
| 16 | u32 | Total size, exactly the blob's length |
| 20 | u32 | Object count, at least 1 |
| 24 | u32 | Origin count |
| 28 | u32 | Table count |
| 32 | u64 | Structure hash (below) |

## Sections

In this order, with no gaps:

| Section | Size | What |
|---|---|---|
| Objects | count × 64 | The flattened tree in pre-order; object 0 is the root |
| Keys | count × 16 | `u64 key`, `u32 object index`, `u32` reserved 0, sorted by ascending key |
| Origins | origins × 8 | `u64` asset ids of the scene files objects come from |
| Table headers | tables × 24 | One per component type present, sorted by ascending name id |
| Table data | per table | Owners then rows, in table-header order |

### Object (64 bytes)

| Offset | Type | Field |
|---:|---|---|
| 0 | u32 | Parent index; `0xFFFFFFFF` for the root only |
| 4 | u32 | Subtree end: one past the last object of this object's subtree |
| 8 | u64 | Key: xxHash3-64 (seed 0) of the name path below the root (`"Keep/Glow"`; the root's path is empty) |
| 16 | f32[3] | Local position |
| 28 | f32[4] | Local rotation, a unit quaternion `x, y, z, w` |
| 44 | f32[3] | Local scale, never 0 |
| 56 | u32 | Flags: bit 0 active, bit 1 exported; other bits 0 |
| 60 | u32 | Origin: index into the origin column |

The source writes rotation as Euler degrees; the bake converts them in f64 (X first, then Y, then Z, the scene editor's
inspector order) and stores f32.

### Table header (24 bytes)

| Offset | Type | Field |
|---:|---|---|
| 0 | u64 | Name id: xxHash3-64 (seed 0) of the component name (`"mesh"`, `"prop"`) |
| 8 | u64 | Schema id: `gk_hash.schemaId` of the component type's World layout signature (field names and types) |
| 16 | u32 | Row count, 1 to the object count |
| 20 | u32 | Stride: the type's largest encoding (below) |

### Table data

Each table is its owner column, `row count × u32` object indices in strictly ascending order, padded to a multiple of 8,
then its rows, `row count × stride` bytes, padded to a multiple of 8. The writer pads with zeros; readers ignore padding. An object has at most
one row per table.

A row is the World codec's encoding of the value ([world-image.md](world-image.md) "Values"): bool 1 byte (0 or 1),
integers and floats little-endian at their size, enums as their tag integer, arrays element by element, optionals as a
presence byte then the value, unions as the tag then the payload, text as a u32 length then the bytes, structs field by
field. Where the encoding is shorter than the largest one (an absent optional, a short text, a small union payload), the
rest of the row is zero, so every row has the same stride. Two types the format gives meaning to:

| Type | Encoding | Meaning |
|---|---|---|
| `gk_scene.ObjectRef` | u32 | An object index of this scene, `0xFFFFFFFF` for none |
| `gk_scene.AssetRef(kinds)` | u64 id, u8 kind | A `gk_assets` id and its `Kind` value, both 0 for none |

## Structure hash

xxHash3-64 (seed 0) over, in order: each object's key, then its flags masked to the exported bit (2 when exported, 0
otherwise), each as a little-endian u64; each exported object's name
length (u64), name bytes and index (u64), in object order; each present table's name id and schema id (u64 each), in
the bake's component order. It changes when an object is added, removed, renamed or re-exported, or a component type
appears, disappears or changes layout, and not when a value changes. The generated module of the scene carries the same
value (`structure_hash`), so a game can tell that the blob it loaded indexes objects as its code expects.

## Reader checks

`Scene.parse` reads the blob in place and allocates nothing. It checks:

- the magic, version, reserved header field (0), total size and section sizes;
- every object: the root first with the whole scene as its subtree; `parent < index`; the parent is the nearest earlier
  object whose subtree is still open (true pre-order); each subtree inside its parent's; known flags; a valid origin;
  finite floats; a non-zero scale; a unit quaternion within 1e-3;
- the key column: strictly ascending, each entry naming the object with that key, reserved words 0;
- every table: name ids strictly ascending, row count from 1 to the object count, the span inside the blob, owners
  strictly ascending and below the object count, the last table ending exactly at the blob's end.

`Scene.verify` checks the content hash. The rows of a table are decoded and checked (bools, enum tags, optionals, union
tags, text lengths, every `ObjectRef` empty or below the object count) each time a game asks for that table with a type
whose schema id and stride match; another layout is `error.SchemaMismatch`.
