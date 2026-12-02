# Recording format v1

This is the `gk_sequencing` chunk format (`GKRC`), a columnar table store for match and replay data. It is not what
`--gk-record` writes: that is an input script (`.zon`, docs/formats/agent-script.md), replayed with `--gk-script FILE`
(there is no `--gk-replay`). The dev rewind history's input log is `gk.history` (docs/formats/history.md).

Implemented by `src/sequencing/recording.zig` (`gk_sequencing`). GabKit's own format; no byte compatibility with
GabCore's MemoryPack recordings. All integers little-endian; values are written field by field, never as raw structs.

A recording is one or more **chunks** concatenated. Each chunk holds one columnar table (and optionally a second,
"aux" table that `Window {start: u32, len: u32}` fields of the main rows index into). Chunks are self-contained, so
a match recorded by several producers is just their chunks, ordered by `sequence_no`.

## Chunk

| Offset | Size | Field |
|---|---|---|
| 0 | 4 | magic `GKRC` |
| 4 | 2 | format version (1). 0 is corrupt; larger is `VersionMismatch` |
| 6 | 2 | flags, must be 0 (otherwise `Unsupported`) |
| 8 | 8 | schema id: first 8 bytes (LE) of SHA-256 over `gk_hash.signature(Row)` (+ `"|"` + signature of the aux type) |
| 16 | 4 | schema version of the rows (the game's own counter) |
| 20 | 8 | sequence_no, the canonical match-order key |
| 28 | 8 | timestamp, host-provided unix ms (signed) |
| 36 | 2 | build id length B |
| 38 | B | build id bytes |
| 38+B | 4 | payload length P |
| 42+B | 4 | FNV-1a 32 of the payload |
| 46+B | P | payload |

## Payload

One table section per table (main, then aux if the recording type declares one):

```text
u32 row_count
u16 column_count            must equal the number of struct fields
column_count times:
  u32 byte_length           must equal row_count * encoded size of the field
  bytes                     the field's values for every row, in row order
```

Element encodings: unsigned/signed integers at their declared width (whole bytes only, no `usize`), `f32`/`f64` as
IEEE bits, `bool` as one byte (0 or 1, anything else is corrupt), enums as their tag integer (an unknown tag is
corrupt), arrays as consecutive elements, nested structs as consecutive fields. Fields are columns in declaration
order. The payload must be consumed exactly.

## Reading

1. `parseHeader` checks framing and the checksum (`CorruptData`).
2. `orderChunks(buffers)` returns headers of every chunk, stably sorted by `sequence_no`.
3. Decoding with `Recording(Row, .{ .version, .migrations, .aux })`:
   - schema version above the current one: `VersionMismatch`;
   - equal: the schema id must match, otherwise `SchemaMismatch`;
   - older: the migration chain runs on the raw payload (`from -> from + 1`, `fn (gpa, payload) ![]u8`), then the
     result is decoded against the current layout. A missing step is `VersionMismatch`. The old schema id is not
     checked; the migration author owns the old layout.

Allocation is bounded by the input: column lengths are validated against the remaining bytes before any row storage
is allocated.
