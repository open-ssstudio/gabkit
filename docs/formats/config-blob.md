# Config blob v1 (`GKCB`) and constants blob (`GKCN`)

GabKit's own formats, not GabCore's TSCB/GCST (architecture §7). Little-endian only; readers take `[]const T`
slices straight into the bytes, so the buffer must be **8-byte aligned** and must outlive every view. Source of
truth: `src/config/blob.zig` (constants: `src/config/constants.zig`); change this file together with them.

## Table blob

All offsets are bytes from the start of the blob. Padding bytes are zero, so baking is deterministic.

```text
0      [4]u8  magic "GKCB"
4      u16    format_version = 1
6      u16    header_size = 48
8      u64    content_hash   XxHash3-64 (seed 0) over bytes [16 .. total_size). This is the content version.
16     u64    schema_id      first 8 bytes (LE) of SHA-256 over the schema signature (gk_hash.schemaId)
24     u32    total_size     must equal the byte length of the blob
28     u32    table_count    1 + number of child tables, depth-first (root table = index 0)
32     u32    tables_off     8-aligned
36     u32    pool_off
40     u32    pool_len
44     u32    reserved = 0
48 ... table descriptors, column offset arrays, column data, index plan, string pool
```

Table descriptor, 32 bytes, `table_count` of them at `tables_off`:

```text
0  u32 row_count      4  u32 col_count     8  u32 cols_off   (u32[col_count], 4-aligned)
12 u32 plan_kind      16 u32 plan_off      20 u32 plan_len   24 i64 plan_base
```

- **Columns** are struct-of-arrays, one per schema field in declaration order. Column `c` of table `t` starts at
  `u32 @ cols_off[c]`, holds `row_count` elements and is aligned to its element's natural alignment (padding by
  design). Element encodings: ints/floats little-endian at their width; `bool` one byte, 0 or 1; enums their
  integer tag; `StrRef` = `{u32 off, u32 len}` into the string pool; `RowRef` = `u32` row id into the target
  table (`0xFFFFFFFF` = none); `ChildList` = `{u32 start, u32 len}` row range in the child table.
- **Child tables** are ordinary tables later in the descriptor array. A schema's tree is flattened depth-first:
  a child list's table index is its parent's index + 1 + the table counts of earlier child fields' subtrees.
- **String pool:** raw bytes at `pool_off`, deduplicated, in first-use order; `StrRef.off` is relative to the pool,
  strings are not NUL-terminated, the empty string is `{0,0}`.
- **Index plan** (root table with a `key` only; others `none`). Keys are ints of at most 32 bits or strings.
  - `0 none`: no key, or no rows.
  - `1 sequential` (int keys): `key == plan_base + row`; no aux data.
  - `2 sorted`: `u32[plan_len]` row ids at `plan_off`, strictly ascending by key (strings: ASCII
    case-insensitive), `plan_len == row_count`.
  - `3 ranges` (int keys): `Block { i64 first_key, u32 first_row, u32 count }[plan_len]` at `plan_off`, ascending by
    `first_key` without overlap; each block (`count > 0`) is a run of consecutive keys in consecutive rows, and the
    blocks cover every row exactly once.
  - `auto` (bake default): sequential if keys are consecutive in row order, else ranges if runs x 4 <= rows, else
    sorted. String keys are always sorted.
  Cross-table references and string keys are resolved at bake time to dense row ids; key text stays in the pool.

### Load-time checks (`Table.load`)

Magic, version, `total_size`, schema id (else `SchemaMismatch`), content hash (optional via `verify_hash`), table
count, per column: alignment, extent within the blob, `bool` is 0/1, exhaustive-enum values are valid tags, every
`StrRef` lies in the pool, every `ChildList` lies in its table, index plan extents and row ids. The plan is also
checked against the key column (O(rows)): `sequential` keys equal `plan_base + row`, `sorted` keys strictly
ascend, `ranges` blocks are ordered, disjoint, cover all rows and match their keys. A crafted `plan_base` or
`first_key` therefore cannot survive load, and `find` uses widened arithmetic regardless. Cross-table
`RowRef` ids are not checkable without the target blob. A misaligned buffer is `InvalidArgument`
(`ConfigBytes.copyFrom` makes an aligned copy).

### Schema id

`schemaId(signature)`, with the signature built at comptime from the schema struct:
`gkcb1{name:type;...}key=<field>`; types are `u32`, `f32`, `bool`, `str`, `enum(u8){a=0,...}` (`,open` if
non-exhaustive), `ref(<table name>)`, `child{<child signature>}`. Renaming, reordering or retyping a column, or
changing an enum, changes the id.

## Constants blob (`GKCN`)

```text
0 magic "GKCN"   4 u16 version=1   6 u16 header_size=40   8 u64 content_hash (XxHash3-64 over [16..))
16 u64 shape_id  24 u32 total_size  28 u32 data_end        32 u32 pool_off   36 u32 pool_len
40 data (values aligned to their size; strings as {u32 off,u32 len} into the pool), then the string pool
```

`shape_id` hashes the inferred shape text (`{Engine:{TickHz:i32;...};Rates:[3]f64}`). The generated `.zig` holds
the shape and `shape_id`; the blob holds the values. A value edit re-bakes the blob only; a shape change
(key, type, array length) changes `shape_id` and the accessors must be regenerated. Generated
accessors read with `std.mem.readInt`, so `Constants.load` itself needs no alignment. The registry and
`constants.validate` (the header/hash check used by `registerConstants` and LiveApply) require an 8-byte-aligned
buffer, like table blobs; a misaligned one is `InvalidArgument` (`ConfigBytes.copyFrom` makes an aligned copy).

## Content version and aggregate

Per blob: the XxHash3-64 in the header. `ConfigRegistry.aggregateVersion` = XOR over entries of
`fmix64(content_version)` (murmur3 finalizer), independent of registration order; replays stamp it.
