# Asset pack v1 and v2 (`GKPK`)

A pack is one little-endian file of assets: a header, a table sorted by asset id, and 16-byte-aligned payloads. The bake
(`gk-asset-bake`, [`docs/assets.md`](../assets.md)) writes one pack per scope (`<pack>.gkpack`). The reader and writer
are [`src/assets/root.zig`](../../src/assets/root.zig) (`Pack.parse`, `build`); the committed fixture
[`src/assets/testdata/v1.gkpack`](../../src/assets/testdata/v1.gkpack) is read by `src/assets/tests.zig`, so a change that
breaks version 1 fails a test. A format change bumps the version and adds a new fixture; the old fixture stays. Version 2
([`testdata/v2-sealed.gkpack`](../../src/assets/testdata/v2-sealed.gkpack), built with a published test key) adds sealed entries
(below) and nothing else.

The base address of the bytes must be 16-byte aligned (the host reads packs into aligned memory). All integers are
unsigned. The pack is immutable while a `Pack` view is alive. `Pack.parse` validates everything once: magic, version,
header and entry sizes, base alignment, total size, table hash, strictly ascending ids, every offset (16-aligned, past
the table, ascending, inside the file), kind values and reserved fields. A corrupt or truncated pack is an error,
never undefined behaviour.

| Header offset | Type | Field |
|---:|---|---|
| 0 | byte[4] | Magic `GKPK` |
| 4 | u16 | Version, 1, or 2 when at least one entry is sealed |
| 6 | u16 | Header size, 32 |
| 8 | u32 | Entry count |
| 12 | u32 | Entry size, 40 |
| 16 | u64 | File size, exactly the byte length |
| 24 | u64 | xxHash3-64 (seed 0) of the entry table bytes |

The table follows at offset 32: `count` entries, sorted by ascending id, no duplicates.

| Entry offset | Type | Field |
|---:|---|---|
| 0 | u64 | Asset id |
| 8 | u64 | Payload offset from the start of the file, a multiple of 16 |
| 16 | u64 | Payload size in bytes |
| 24 | u64 | xxHash3-64 (seed 0) of the payload |
| 32 | u8 | Kind |
| 33 | u8 | Flags (meaning depends on the kind) |
| 34 | u16 | Storage flags: bit 0 sealed (version 2 only), other bits 0. Reserved and 0 in version 1 |
| 36 | u32 | Reserved, 0 |

Payloads follow the table, each starting at a 16-byte-aligned offset, in id order, padded with zero bytes. The pack is a
pure function of the set of entries (and of the key, when entries are sealed): equal inputs give identical bytes.

`Pack.parse` reads versions 1 and 2. A version 1 pack with the storage bit set fails with `BadReserved`, as does any other
storage bit. A reader older than version 2 rejects a version 2 pack with `VersionMismatch`. The bake writes version 2 only for
a pack that has a sealed entry; every other pack stays byte-identical version 1.

## Sealed payloads (version 2)

A sealed entry (storage flag bit 0, set by the `.seal` import setting, [`docs/assets.md`](../assets.md#sealing)) stores its
payload encrypted with XChaCha20-Poly1305 (`std.crypto`). The payload size in the table is the stored size, 48 bytes more
than the plaintext. The payload offset stays 16-aligned, and so does the ciphertext.

| Payload offset | Type | Field |
|---:|---|---|
| 0 | byte[24] | XChaCha20 nonce |
| 24 | byte[16] | Poly1305 tag |
| 40 | byte[8] | Pad: zero in a file, `UNSEALED` in memory once the entry is decrypted |
| 48 | bytes | Ciphertext, same length as the plaintext (payload size - 48) |

- **Key:** 32 bytes, one per game. Two subkeys come from it with BLAKE3's key derivation (`Blake3.initKdf`, `std.crypto`),
  each from the key bytes under its own context string: `gabkit pack seal v2 nonce key` and `gabkit pack seal v2 cipher key`.
- **Associated data:** 12 bytes: `id` (u64 little endian), kind (u8), flags (u8) and the storage flags (u16 little endian,
  1). Swapping two sealed entries, or changing an entry's kind or flags, fails the check.
- **Nonce:** the first 24 bytes of BLAKE3 keyed with the nonce subkey over the 12 bytes of associated data followed by the
  plaintext. The same input always bakes to the same bytes, and two different entries never share a nonce. The cipher
  subkey keys XChaCha20-Poly1305.
- **Content hash:** it covers the stored bytes (nonce, tag, pad and ciphertext), so `verify`, the hot reload `diff` and
  the bake cache work without the key.
- **Parse checks:** a sealed entry has at least 48 bytes and a pad that is all zero; anything else, the `UNSEALED` marker
  included, is `BadSealedPayload`. A file never carries the marker: anyone can write it next to plain text, so bytes from
  outside the process cannot be trusted for it.
- **At run time:** `Pack.unseal` decrypts every sealed entry in place and writes `UNSEALED` into its pad, so the plaintext
  is at payload offset 48 and `Asset.payload` points there. A pad that already holds the marker is refused before any
  decryption (`BadSealedPayload`), so an unseal cannot run twice. The pack becomes unsealed through the `Pack` value
  `unseal` was called on (`unsealed` is set there and nowhere else), and `verify` skips its sealed entries (their tags
  checked them). `Pack.parse` of memory that was unsealed is `BadSealedPayload`; `Pack.parseTrusted` is the explicit
  parse for such memory and for nothing else. Until `unseal`, `Asset.payload` is empty, `Asset.sealed` is true and
  `Asset.locked` is true.
- **What the format does not protect:** an attacker can write plain text into an entry, clear its storage bit and recompute
  the content hash and the table hash, and the pack parses and verifies. Only the key holder can make an entry that
  unseals, so a game that must not trust a plain entry lists the ids the bake sealed and checks them (`Pack.expectSealed`
  fails for a plain or a missing entry) and reads through the sealed lookups (`Pack.findSealed`), see
  [`docs/assets.md`](../assets.md#sealing).

## Ids

An asset id is xxHash3-64 (seed 0, `gk_hash`) of the normalized project path: slash-separated, relative to the asset
root, no leading `./`, no `..`, with the extension (`textures/hero.png`; a folder asset keeps its folder suffix:
`sprites/hero.sprites`). Parts of one asset use `subId(parent, name)`: xxHash3-64 of `name` seeded with the parent id.
Sprite pages are `pageId(set, index, astc)` (name `page-<n>.png` or `page-<n>.astc`), locale blobs `localeId(catalog,
code)`, a UI bundle's font catalog `subId(ui, "fonts")`, its glyph atlas of one locale `glyphAtlasId(ui, code)` =
`subId(ui, "glyphs/" ++ code)`.

## Kinds and flags

| Value | Kind | Payload | Flags |
|---:|---|---|---|
| 1 | `texture` | `GKTX` header (16 bytes) + the encoded image | none |
| 2 | `sprite_set` | `GKSS` blob ([sprite-set.md](sprite-set.md)) | none |
| 3 | `sprite_page` | One atlas page: a PNG, or an `.astc` file | bit 0: ASTC |
| 4 | `audio` | The source file (ogg, wav, flac, mp3) | bit 0: stream |
| 5 | `font` | The TTF/OTF/TTC file | none |
| 6 | `particles` | The validated `.fx.zon` source followed by one NUL byte (what `particles.load` takes as a sentinel-terminated slice) | none |
| 7 | `config_table` | A config blob ([config-blob.md](config-blob.md)) | none |
| 8 | `config_constants` | A config blob of the constants | none |
| 9 | `loc` | The locale codes of the catalog, one per line | none |
| 10 | `loc_blob` | A `GKLC` locale blob ([loc.md](loc.md)) | none |
| 11 | `ui` | A `.uib` bundle ([ui-bin.md](ui-bin.md)) | none |
| 12 | `ui_fonts` | The bundle's font catalog ([ui-fonts.md](ui-fonts.md)) | none |
| 13 | `raw` | The file as is | none |
| 14 | `mesh` | A `GKMS` mesh blob, version 1 static, version 2 skinned or version 3 flat ([mesh.md](mesh.md)) | none |
| 15 | `anim3d` | A `GKAN` skeleton and animation container ([anim3d.md](anim3d.md)); its id is `anim3dId(mesh id)`, written only next to a skinned mesh | none |
| 16 | `vat` | A `GKVT` vertex-animation texture ([vat.md](vat.md)); its id is `vatId(mesh id)`, written only next to a skinned mesh whose `vat` setting is on | none |
| 17 | `glyph_atlas` | A `GKGA` baked glyph atlas of one locale ([glyph-atlas.md](glyph-atlas.md)); its id is `glyphAtlasId(ui id, code)`, written only when the bundle sets `.glyphs`, in that locale's own pack (`glyphs-<code>`) | bit 0: compressed pages, reserved and always 0 (D91) |
| 18 | `scene` | A `GKSC` flattened scene ([scene.md](scene.md)) | none |

Unknown kinds fail `Pack.parse` (a reader older than kind 15 rejects only packs that hold a skinned mesh, one older than kind 16 only packs that hold a VAT, one older than kind 17 only glyph atlas packs, and one older than kind 18 only packs that hold a scene). Unknown flag bits are ignored by readers.

### Texture payload (`GKTX`)

| Offset | Type | Field |
|---:|---|---|
| 0 | byte[4] | Magic `GKTX` |
| 4 | u8 | Version, 1 |
| 5 | u8 | Image format: 0 PNG, 1 JPEG, 2 ASTC |
| 6 | u8 | Flags: bit 0 mips, bit 1 premultiplied alpha, bit 2 nearest filter |
| 7 | u8 | Reserved, 0 |
| 8 | u16 | Width in pixels, 0 when unknown (JPEG) |
| 10 | u16 | Height in pixels, 0 when unknown (JPEG) |
| 12 | u32 | Reserved, 0 |

The encoded image file starts at byte 16 and is what the drawer loads (`loadImage` for PNG and JPEG, `loadImageArray` with
one page for ASTC).
