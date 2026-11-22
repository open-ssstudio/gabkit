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

## Argument slots and number specifiers

Markup arguments are `{n}` or `{n:SPEC}`, n from 0 to 9. The parser keeps the whole text between the braces as the slot's
literal text, so a slot covers 3 codepoints for `{n}` and up to 4 + 11 for `{n:SPEC}`. The wire is unchanged: GKRT v1, the same
9-byte slot records. `substitute` replaces the slot's literal text with the argument string as given; it never formats.
A plain string passed to `NodeHandle.setTextArgs` therefore appears as is. Formatting belongs to the string producer:
`gk_loc`'s `Catalog.format` and `Catalog.textArgs` (and the generated `text_args` accessors) apply the specifier and the
locale's number symbols, then hand finished strings over. Both use the one formatter in `src/numfmt/root.zig`
(`gk_numfmt`, std only, deterministic, no allocation, no libc locale).

| SPEC | Value | Output with default symbols |
|---|---|---|
| (none) | any | int as is; float shortest round-trip with `.`; bool `true`/`false`; string as is |
| `F<d>` (d 0..6) | int or float | fixed d decimals, half away from zero: `{0:F1}` 2.25 gives `2.3` |
| `P` / `P<d>` (d 0..6) | int or float | value x 100 then like `F`, then the locale's percent pattern. Plain `P` prints up to 6 decimals and trims trailing zeros; `P<d>` keeps exactly d. 0.25 gives `25%` |
| `N` / `N<d>` (d 0..6, default 0) | int or float | fixed d decimals with the group separator every 3 integer digits: 12345.6 `N1` gives `12,345.6` |
| `D<w>` (w 1..9) | int | zero-padded to width w; a negative value keeps its sign before the padding: 7 `D3` gives `007`, -7 gives `-007` |
| `O<k>` (k a signed integer) | int | value + k, saturating; `{0:O2}` on 7 gives `9` |

Rules:

- Specifiers are ASCII and case-sensitive. A malformed specifier (`{0:Q}`, `{0:F7}`, `{0:}`, an unterminated `{0:P`) is a
  `bad_specifier` parse error at the slot's byte offset; `{0 :P}` stays a `bad_argument`.
- One specifier per argument index within a template: `{0} and {0:P}` is a `conflicting_specifier` error. The same
  specifier repeated is fine. This is what makes `textArgs`, one string per index, well defined.
- `\{` still escapes a literal `{`, so `\{0:P}` is the text `{0:P}`.
- `rich_validate` compares a translation's argument tokens to the source's as a multiset, with the specifier as part of
  the token: `{0:P1}` against `{0:P}` is one missing and one extra token, spelled with the specifier.
- Rounding is half away from zero on the exact decimal expansion of the binary value, so `{0:F2}` on 1.005 gives `1.00`
  (the double is 1.00499...). A result that rounds to zero has no sign (`-0.001` `F1` gives `0.0`). NaN, infinity and
  NaN and the infinities print `nan`/`inf`/`-inf`; `D` and `O` saturate at the i64 limits (on a float they round it first).
- Locale symbols are a decimal separator, a group separator and a percent pattern with exactly one `{}` (default `.`, `,`,
  `{}%`). Separators are at most 8 bytes, the pattern at most 16, none with control characters.

## Baked inline icons

A `ui-bake --rich-names names.zon` icon entry supplies `.name` and a PNG path in `.value`, relative to
the bake directory. `.inherit_tint` defaults to false for full-color icons, which keep their texture
RGB and use the node's alpha. Set `.inherit_tint = true` for monochrome icons that should take the
label's tint and enclosing rich color.
