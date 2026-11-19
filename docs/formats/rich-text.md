# Rich-text record (GKRT v1)

`gk_ui_text.rich_wire` encodes one standalone attributed string. Every number uses little-endian byte order. The 30-byte header contains ASCII `GKRT`, a u16 version of 1 and six u32 lengths or counts. The sections follow in the same order as the header fields.

| Section | Record |
|---|---|
| Text | Raw UTF-8. The header field counts bytes. |
| Runs | 12 bytes per run. Three u32s store inclusive start and exclusive end codepoint indices, then the zero-based style index. |
| Styles | 17 bytes per style. One flags byte, a u32 catalog style ID, RGBA8, an f32 size multiplier and u16 link and FX IDs. |
| Objects | 29 bytes per object. A u32 codepoint index, a u32 icon ID, f32 advance, width, height, horizontal bearing and vertical bearing, then one flags byte. Metrics are in em. |
| Links | A u32 byte length followed by the link name bytes. Link IDs are one-based and zero means no link. |
| Slots | 9 bytes per slot. A u8 argument index from 0 to 9 followed by u32 inclusive start and exclusive end codepoint indices. |

Style flags use bits 0–5 for catalog style presence, bold, italic, underline, strike and `nobr`, respectively. Bits 6–7 are reserved and must be zero. When bit 0 is clear the encoder writes zero for the catalog ID. The consumer supplies the matching catalog IDs.

Object flags use bits 0–1 for alignment (0 baseline, 1 center, 2 cap), and bit 2 for tint inheritance. The other bits must be zero. Objects point to U+FFFC and appear in increasing codepoint order. Runs and slots are sorted and nonoverlapping. Runs are nonempty and gaps use the base style. Slots can be empty after argument substitution.

Decoding borrows text and link names from the wire and writes records into caller-provided buffers. The record ends immediately after the slot table.

## Baked inline icons

A `ui-bake --rich-names names.zon` icon entry supplies `.name` and a PNG path in `.value`, relative to
the bake directory. `.inherit_tint` defaults to false for full-color icons, which keep their texture
RGB and use the node's alpha. Set `.inherit_tint = true` for monochrome icons that should take the
label's tint and enclosing rich color.
