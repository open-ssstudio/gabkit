# Baked glyph atlas v1 (`GKGA`)

A glyph atlas holds one locale's pre-rasterized glyphs and their atlas pages, so the text engine draws a locale's
strings without rasterizing them at runtime. `ui-glyph-bake` writes one per locale (`<code>.gkga`); the asset bake packs
it as kind 17 `glyph_atlas` with id `glyphAtlasId(ui, code)` in its own pack `glyphs-<code>.gkpack`
([asset-pack.md](asset-pack.md)). The writer and validating parser are
[`ui/src/text/glyph_file.zig`](../../ui/src/text/glyph_file.zig) (`write`, `parse`); the baker is
[`glyph_bake.zig`](../../ui/src/text/glyph_bake.zig). The committed fixture
[`ui/src/text/testdata/v1.gkga`](../../ui/src/text/testdata/v1.gkga) is read by `glyph_tests.zig`, so a change that
breaks version 1 fails a test. A format change bumps the version and adds a new fixture; the old fixture stays.

The blob is little-endian and read in place: readers never cast it to a struct, so it needs no particular alignment, and
page slices borrow it (zero copy; keep the bytes alive and unchanged while the engine uses them). All integers are
unsigned unless marked. `parse` validates everything once: magic, version, flags, reserved fields, page size, the exact
layout (faces at 64, glyphs right after, 16-aligned pages that end the blob), every string range, face order and values,
glyph order (strictly ascending, so no duplicates), face indices, rectangles inside their page with room for the glyph and
its padding, empty records all zero, and one mode per page. A corrupt or truncated blob is an error, never undefined
behaviour. Page pixels carry no checksum of their own: the pack's per-payload xxHash3 covers them (`Pack.verify`).

| Header offset | Type | Field |
|---:|---|---|
| 0 | byte[4] | Magic `GKGA` |
| 4 | u16 | Version, 1 |
| 6 | u16 | Flags: bit 0 pseudo-locale; other bits 0 |
| 8 | u64 | Raster hash (`fonts.raster_hash` at bake time) |
| 16 | u64 | Style set hash: the shaping identities baked (diagnostic) |
| 24 | u64 | Content hash of the `GKLC` locale blob the strings came from |
| 32 | u16 | Page size in texels: a multiple of 8, 8 to 4096 |
| 34 | u16 | Page count |
| 36 | u32 | Face count, at most 65,536 |
| 40 | u32 | Glyph count |
| 44 | u32 | Faces offset, 64 |
| 48 | u32 | Glyphs offset, faces offset + 32 × face count |
| 52 | u32 | Pages offset: 16-aligned, after the strings; pages end the blob exactly |
| 56 | u32 | Locale code offset: a u16 length and the bytes, in the string area |
| 60 | u32 | Reserved, 0 |

Faces, 32 bytes each, sorted ascending by (content hash, index, weight bits, width bits, italic, paint synthesis), no
duplicates. A face is the stable identity of a runtime `FaceKey`: the font file's content replaces the runtime blob index.

| Face offset | Type | Field |
|---:|---|---|
| 0 | u64 | xxHash3-64 (seed 0) of the decompressed font file |
| 8 | u32 | Face index in the file |
| 12 | f32 | Weight, finite and positive |
| 16 | f32 | Width, finite and positive |
| 20 | u8 | Italic, 0 or 1 |
| 21 | u8 | Paint synthesis (the rich-text emphasis variant), 0 or 1 |
| 22 | u16 | Path length |
| 24 | u32 | Path offset in the string area: the font path at bake time, for diagnostics only |
| 28 | u32 | Reserved, 0 |

Glyphs, 32 bytes each, sorted ascending by (face, mode, size, embolden, glyph), no duplicates. A record holds exactly
what an atlas entry holds; advances are not stored, because HarfBuzz still shapes at runtime.

| Glyph offset | Type | Field |
|---:|---|---|
| 0 | u32 | Glyph id |
| 4 | u32 | Raster size in 26.6, below 2^22 (`sdf_px × 64` for SDF) |
| 8 | u16 | Face (index into the face table) |
| 10 | u8 | Mode: 0 bitmap, 1 SDF |
| 11 | u8 | Flags: bit 0 synthetic embolden (bitmap), bit 1 empty |
| 12 | u16 | Page |
| 14 | u16 | Bin x, in 8 × 8 texel tiles |
| 16 | u16 | Bin y, in tiles |
| 18 | u16 | Bin width, in tiles |
| 20 | u16 | Bin height, in tiles |
| 22 | u16 | Bitmap width in texels |
| 24 | u16 | Bitmap rows |
| 26 | i16 | Left bearing |
| 28 | i16 | Top bearing |
| 30 | u16 | Reserved, 0 |

An empty glyph (a blank outline such as an ideographic space) has bit 1 set and every placement field 0; the engine
treats it as resident with no quad. Otherwise the bitmap sits at texel (bin x × 8 + pad, bin y × 8 + pad) of its page,
where pad is spread + 1 = 7 for SDF and 1 for bitmap, and the bin covers the bitmap plus padding.

Pages follow the strings, each `page size²` bytes of raw R8 texels, row-major (D91: flags bit 0 of the pack entry, page
compression, is reserved and always 0). They are written by the atlas's own `Page.write` into a fresh atlas that never
evicts, glyphs placed face by face, tallest first, so tiles and padding match a runtime raster byte for byte. Every
glyph on a page has the page's mode.

## Staleness

`Engine.loadGlyphAtlas` compares the raster hash with `fonts.raster_hash`, a compile-time xxHash3 over
`fonts.raster_version`, the FreeType version, the SDF size and spread, the tile size, the padding rule, the synthetic bold
strength and the slant matrix; the page size with the engine's atlas page size; and each face's content hash with the
fonts the engine's styles and its default (fallback) fonts name, the file at the face's recorded path first. A golden pixel test (`ui/src/text/tests.zig`) fails when raster output changes, which is
when `raster_version` must be bumped. Any mismatch leaves those glyphs (or the whole blob) to the runtime rasterizer:
stale data is incomplete, never wrong. See [text.md](../text.md#baked-glyph-atlases).
