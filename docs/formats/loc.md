# Locale blob v1 and v2 (`GKLC`)

A locale blob holds every string of one language: the entries of all tables, a name index, tooltip link
targets and a deduplicated string pool. `gk-loc-bake` writes one per locale from Lokate's GabKit-mode output.
Its reader is [`src/loc/root.zig`](../../src/loc/root.zig); the layout constants and the writer are
[`layout.zig`](../../src/loc/layout.zig) and [`builder.zig`](../../src/loc/builder.zig). Usage is in
[`docs/loc.md`](../loc.md).

**Versions.** Version 1 has no plural forms. Version 2 adds the variants section (below) and nothing else changes: the baker
writes version 2 only when some key is plural, and version 1 otherwise, so a catalog with no plurals is byte-identical to what
this format always wrote. A reader accepts both. A reader from before plurals refuses a version 2 blob with `VersionMismatch`
and a version 1 blob that claims variants with `UnsupportedVariants`. Version 1 blobs load unchanged.

The blob is little-endian and never cast to a struct, so it needs no alignment. The reader borrows it:
keep it immutable and alive while a `Catalog` is in use. All integers are unsigned. Every string is UTF-8, addressed
as an `(offset, length)` pair into the string pool (offset 0, length 0 is the empty string).

The baker is deterministic: the same sources and options produce the same bytes.

## Header (96 bytes)

| Offset | Type | Field |
|---:|---|---|
| 0 | byte[4] | Magic `GKLC` |
| 4 | u16 | Version, 1 or 2 |
| 6 | u16 | Flags: bit 0 fallback is the key (`#Table.key`), bit 1 pseudo locale, bit 2 numbers (below); other bits must be zero |
| 8 | u32 x2 | Locale code: pool offset, length |
| 16 | u32 x2 | Source locale code: pool offset, length |
| 24 | u32 | Entry count |
| 28 | u32 | Table count |
| 32 | u32 | Tables section offset (96) |
| 36 | u32 | Entries section offset |
| 40 | u32 | Index section offset |
| 44 | u32 | Index slot count, a power of two |
| 48 | u32 | Links section offset |
| 52 | u32 | Links section byte length, 0 when no table has links |
| 56 | u32 | Variants section offset, 0 in v1 and when no key is plural |
| 60 | u32 | Variants count: the number of plural keys, 0 in v1 |
| 64 | u32 | String pool offset (the last section) |
| 68 | u32 | String pool byte length |
| 72 | u64 | Schema hash: FNV-1a 64 over the ordered table names, key counts, keys, each entry's source-language `{n}` argument mask and, for a plural key, its count argument |
| 80 | u64 | Content hash: FNV-1a 64 over the whole blob, with these eight bytes read as zero |
| 88 | u32 | Number symbols: pool offset of the string below, 0 when the locale uses the defaults |
| 92 | u32 | Number symbols: byte length, 0 for the defaults |

The number symbols string is `decimal`, `group` and the percent pattern joined by `0x1f`, kept in the string pool. A locale
with the default symbols (`.`, `,`, `{}%`) stores 0 and 0 and takes no pool space. A blob written before these fields has the
same bytes as zero, so the layout stays v1: no version bump. `Catalog.load` returns `CorruptData` when the string is out of the pool
or does not decode into valid symbols (separators of 1 to 8 bytes, a pattern of at most 16 bytes with exactly one `{}`, no
control characters). Argument specifiers (`{n:SPEC}`) are part of the entry's markup and plain text, so the content hash
covers them; the schema hash still folds only the argument index mask.

**Header flag bit 2, numbers.** The baker sets it exactly when the locale has non-default number symbols or any entry's
markup (a missing entry's fallback text included) has an `{n:SPEC}` slot; a blob with neither never has it, so it is
byte-identical to what the previous format version wrote. Readers from before number formats (main at 0c7dac7) reject
unknown flags, so they refuse every such blob with `CorruptData`, the same way, instead of loading some of them and showing a raw
`{0:P}`. Reading these blobs needs this version or later, which accepts the flag. Older blobs, flag clear and the old
reserved bytes zero, still load unchanged with the default symbols. The version stays 1: the flag is the compatibility gate.

Sections follow the header in the order tables, entries, index, links, variants, pool, each starting on an 8-byte boundary.
`load` checks the magic, version, flags, that every section lies inside the blob and that no `(offset, length)`
points outside the pool. It does not hash the content; `Catalog.verify` does (O(size)).

## Tables (16 bytes each, sorted by name)

| Offset | Type | Field |
|---:|---|---|
| 0 | u32 x2 | Table name: pool offset, length |
| 8 | u32 | First entry id |
| 12 | u32 | Entry count |

Entry ids are dense. Tables are in name order and keys keep the source CSV's order, so every locale of one bake
has the same ids. The generated key enums carry each table's first id.

## Entries (32 bytes each)

| Offset | Type | Field |
|---:|---|---|
| 0 | u32 x2 | Full name `Table.key`: pool offset, length |
| 8 | u32 x2 | Markup, the GKRT source text: pool offset, length |
| 16 | u32 x2 | Plain text: pool offset, length |
| 24 | u16 | Flags (below) |
| 26 | u16 | Argument mask: bit n set when the markup uses `{n}` |
| 28 | u32 | Variants (v2): the byte offset of the entry's plural record from the start of the variants section, 0 for a key that is not plural. 0 in v1 |

Entry flags: bit 0 **missing** (the locale had no translation; the markup is the configured fallback), bit 1 has
arguments, bit 2 the plain text differs from the markup, bit 3 an intentionally empty string (`\e`).

The **markup** is the validated GKRT text: tags, `{n}` arguments and the `\<`, `\{`, `\\` escapes. The **plain
text** has tags removed and escapes resolved; `{n}` stays as written, and a text with no tags or escapes shares
the markup's pool bytes. A missing cell is stored as its fallback (the source-language markup, or `#Table.key`)
with the missing flag, so a lookup never branches on the locale.

The blob stores source markup, not a parsed form. A GKRT wire embeds style ids, icon texture ids and effect ids
that belong to one UI bake, and binding the blob to that would force a rebake of every locale on a UI change.
`gk_ui.LocBridge` parses each locale once when it becomes current. See [`docs/loc.md`](../loc.md).

## Index

`index_slots` u32 slots, at most half full. A slot holds an entry id plus one; 0 is empty. A name hashes with FNV-1a
64 (`gk_hash.fnv64`) to slot `hash & (slots - 1)` and probes linearly. A lookup compares the full name, never the hash alone.

## Links

Present only when a table has a `<Table>.links.json`. An 8-byte prefix (u32 source count, u32 target count), then the
sources, then the targets.

Source (28 bytes), sorted by table index, type, id (byte order):

| Offset | Type | Field |
|---:|---|---|
| 0 | u32 | Table index |
| 4 | u32 x2 | Source type: pool offset, length |
| 12 | u32 x2 | Source id: pool offset, length |
| 20 | u32 | First target index |
| 24 | u32 | Target count |

Target (16 bytes): type (offset, length) and id (offset, length), both pool strings. Ids are strings because Lokate
writes them as strings (`"1001"`) and integers are converted to decimal.

## Variants (version 2)

The plural forms of the keys that have them. The section starts with the locale's rules and is followed by one record
per plural key.

**Prefix (40 bytes).** Five `(pool offset, length)` u32 pairs, for `zero`, `one`, `two`, `few` and `many`: the CLDR condition
of that category (`v = 0 and i % 10 = 1`), or 0, 0 when the language does not have it. `other` has no condition. The locale's
**categories** are the non-empty ones plus `other`; a reader checks that every condition parses (`CorruptData` otherwise).

**Record.** A 4-byte header (u8 count argument, 0 to 9, then three zero bytes) and one form of 20 bytes per category of the
locale, in the order zero, one, two, few, many, other (so `other` is last, and a language with only `other` has one form).
Every record is the same size, `4 + 20 * categories`. A form:

| Offset | Type | Field |
|---:|---|---|
| 0 | u32 x2 | Markup, the GKRT source text: pool offset, length |
| 8 | u32 x2 | Plain text: pool offset, length |
| 16 | u16 | Flags: the entry flags (missing, arguments, markup differs, empty) for this form |
| 18 | u16 | Argument mask of the form |

The entry's own markup and plain text are its `other` form, so `text` and `markupOf` need no variants. The entry's argument
mask is the union of its forms'. The entry is flagged **missing** when any of its forms is. A form with no translation holds its
fallback text (see [loc.md](../loc.md#plurals)), so a lookup never branches on it. The selection is
`category = rules.select(operands of the count)`; a category the locale lacks reads `other`.

The section ends before the pool, and the reader checks that the records fit and that every entry's offset lands on a record.

## Generated module

`gk-loc-bake` also writes `loc.zig` beside the blobs: one `enum(u32)` per table (key names as identifiers, the
source-language text as a doc comment, `gk_loc_base` the table's first id), the locale list, `schema_hash`,
`load` (a checked `Catalog.load`), and typed accessors `fmt.<Table>.<key>` and `text_args.<Table>.<key>` for every entry
in `dynamic.json`. The schema hash also folds each plural key's count argument. A blob loaded through `load` must carry the same schema hash as the module, so keys and blobs cannot drift apart.
