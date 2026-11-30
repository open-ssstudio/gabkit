# World image v1

Implemented by `src/world/snapshot.zig` and `src/world/codec.zig` (`gk_world`). GabKit's own format. All integers are
little-endian; values are written field by field, never as raw structs, so an image does not depend on padding, field
order in memory or container layout (columns or rows).

## Layout

| Part | Content |
|---|---|
| magic | 4 bytes `GKWI` |
| header section | u32 length, then: u32 format version (1; anything else is `UnsupportedVersion`), u64 GabKit build, u64 game build |
| type section | u32 length, then the layout signature text of the World (below) |
| world section | u32 length, then the encoded World |
| state section | u32 length, then: u32 count, and per entry u32 name length, name bytes, u32 length, bytes |

The state section carries plugin state (the headless App stores `"gk.app"`: u64 tick count and u64 seed). Unknown
entries are ignored. Any length that runs past the image, or trailing bytes in the world section, is `BadImage`; so is
any count that cannot fit in the bytes left (each type's minimum encoded size is known from the signature), and any
value outside its type (a tag, an integer wider than its declared bits, a bool other than 0 or 1, a generation of 0).

## Value encoding

Integers at their width rounded up to whole bytes (`usize` as 64 bits; a `u5` takes one byte and must stay below 32); floats as IEEE bits; bool one byte; enum the
integer tag; vectors and arrays their elements; optional a presence byte then the payload; struct its fields in
declaration order; tagged union the tag then the active payload (a `void` variant writes nothing); `FixedString` a u32 length then the bytes.

A **table** writes: capacity (snapshot only, not hashed), slots used, free count, the free slots in reuse order, a u32
generation per used slot, then the live rows in ascending slot order. A **list** writes capacity (snapshot only), its
length, then its rows. Restoring into a smaller comptime capacity succeeds when the slots used still fit, or when
the slots past the capacity are all free (they are dropped with the table tail); otherwise it is `CapacityExceeded`. A
runtime container keeps the live container's capacity, grown to the slots the image uses; the image's capacity is not
allocated.

## Type signature

The text is `gk_hash.signature` for container-free types, extended with `table` or `list` followed by the row signature (`table{hp:f32;...}`), and `text(n)`:
structs `{name:type;...}`, optionals `?type`, arrays `[n]type`, vectors `@Vector(n,type)`, enums
`enum(uN){name=value,...}`, unions `union(enum(uN){...}){name:type;...}` (a `void` variant is `name:void`). Integers are
written at their declared width, `u5` or `i12`; the reader rounds that up to the wire width (whole bytes), so `u5` and
`u8` differ as types (a migration between them is range-checked) but take the same byte. Restore parses it,
matches fields by name against the compiled World and converts (migration rules in `docs/world.md`). An image whose
signature equals the compiled one is read without conversion.

## World hash

XxHash3 (seed 0) over the same encoding with capacity left out. Equal worlds hash equal in either container layout.
