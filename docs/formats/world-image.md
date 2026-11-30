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
entries are ignored. Any length that runs past the image, trailing bytes in the world section, bytes after the state
section, or a state section that is not exactly its entries, is `BadImage`; so is
any count that cannot fit in the bytes left (each type's minimum encoded size is known from the signature; a list row
costs at least one byte unless the World's row type is zero-sized), and any value outside its type (a tag, an integer
outside its declared width, also when migrating to a wider type, a bool or presence byte other than 0 or 1, a
generation of 0, a text longer than the image's own `text(n)`). Fields the World drops are checked the same way. A
struct, enum or union that names a member twice, or an enum that gives two members one value, is `BadImage`; when a rename maps two image fields onto one field of the World (`renamed` old name and new
name), the first claims it and the second is dropped.

## Value encoding

Integers at their width rounded up to whole bytes (`usize` as 64 bits; a `u5` takes one byte and must stay below 32; `u0`, the tag of a single-variant enum or union, takes none); floats as IEEE bits; bool one byte; enum the
integer tag; vectors and arrays their elements; optional a presence byte then the payload; struct its fields in
declaration order; tagged union the tag then the active payload (a `void` variant writes nothing); `FixedString` a u32 length then the bytes.

A **table** writes: capacity (snapshot only, not hashed), slots used, free count, the free slots in reuse order, a u32
generation per used slot, then the live rows in ascending slot order. A **list** writes capacity (snapshot only), its
length, then its rows. Restoring into a smaller comptime capacity succeeds when the slots used still fit, or when
the slots past the capacity are all free (they are dropped with the table tail); otherwise it is `CapacityExceeded`. A
table's free list may not repeat a slot, also past a smaller comptime capacity.

The capacity of a runtime container is image state: it restores to the image's capacity, or to the live container's
when that is larger (a container with no started live counterpart, in a fresh World or inside an optional or union,
takes exactly the image's; an image capacity of 0 leaves it unstarted). A restored run therefore has at least the room
the saved run had. Because the image chooses the capacity, allocation is bounded by the **restore budget**, not by the
image size: `RestoreOptions.max_container_bytes` (default 512 MiB) caps the bytes all runtime containers of the restored
World hold (rows plus per-slot bookkeeping, at their restored capacities, including storage started like the live
World). Each container is charged before it is allocated; past the budget the restore fails with
`RestoreBudgetExceeded` and changes nothing. Comptime capacities live inside the World and are not charged. A list
whose World row type is zero-sized holds nothing per row, so its length is limited to 2^20 rows per list instead.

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
