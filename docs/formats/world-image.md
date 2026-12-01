# World image v2

Implemented by `src/world/snapshot.zig` and `src/world/codec.zig` (`gk_world`). GabKit's own format. All integers are
little-endian; values are written field by field, never as raw structs, so an image does not depend on padding, field
order in memory or container layout (columns or rows).

Version 2 added the `_` mark of a non-exhaustive enum to the type signature. No v1 saves shipped, so v1 images are
not migrated: they are `BadImage`.

## Layout

| Part | Content |
|---|---|
| magic | 4 bytes `GKWI` |
| header section | u32 length, then: u32 format version (2; 1 is `BadImage`, anything else `UnsupportedVersion`), u64 GabKit build, u64 game build |
| type section | u32 length (at most `RestoreOptions.max_type_bytes`, default 1 MiB, else `BadImage` before parsing), then the layout signature text of the World (below) |
| world section | u32 length, then the encoded World |
| state section | u32 length, then: u32 count, and per entry u32 name length, name bytes, u32 length, bytes |

The state section carries plugin state (the headless App stores `"gk.app"`: u64 tick count and u64 seed). Unknown
entries are ignored. Any length that runs past the image, trailing bytes in the world section, bytes after the state
section, or a state section that is not exactly its entries, is `BadImage`; so is
any count that cannot fit in the bytes left (each type's minimum encoded size is known from the signature; list rows
that encode to no bytes are bounded by the list's capacity instead), and any value outside its type (a tag, an integer
outside its declared width, also when migrating to a wider type, an exhaustive enum value that names no member, a
bool or presence byte other than 0 or 1, a generation of 0, a text longer than the image's own `text(n)`). Fields the
World drops are checked the same way, a table's free list included. A struct, enum or union that names a member
twice, an enum that gives two members one value or a member a value outside its declared width, is `BadImage`; when a
rename maps two image fields onto one field of the World (`renamed` old name and new name), the first claims it and
the second is dropped.

## Value encoding

Integers at their width rounded up to whole bytes (`usize` as 64 bits; a `u5` takes one byte and must stay below 32; `u0`, the tag of a single-variant enum or union, takes none); floats as IEEE bits; bool one byte; enum the
integer tag (a non-exhaustive enum may hold any value of its width); vectors and arrays their elements; optional a presence byte then the payload; struct its fields in
declaration order; tagged union the tag then the active payload (a `void` variant writes nothing); `FixedString` a u32 length then the bytes.

A **table** writes: capacity (snapshot only, not hashed), slots used, free count, the free slots in reuse order, a u32
generation per used slot, then the live rows in ascending slot order. A **list** writes capacity (snapshot only), its
length, then its rows. Restoring into a smaller comptime capacity succeeds when the slots used still fit, or when
the slots past the capacity are all free (they are dropped with the table tail); otherwise it is `CapacityExceeded`. A
table's free list may not repeat a slot, also past a smaller comptime capacity.

The capacity of a runtime container is image state: it restores to exactly the image's capacity, whatever the live
container held (an image capacity of 0 leaves it unstarted), so a restored or rewound run replays the saved one. A
runtime container the image lacks is started like the live World's, except inside an optional or a union, where it
comes out unstarted. Because the image chooses the capacity,
allocation is bounded by the **restore budget**, not by the image size: `RestoreOptions.max_container_bytes` (default
512 MiB) caps the bytes the runtime containers read from the image hold (rows plus per-slot bookkeeping, at their
saved capacities). Each is charged before it is allocated; past the budget the restore fails with
`RestoreBudgetExceeded` and changes nothing. Storage started like the live World for a container the image lacks is
not charged, and comptime capacities live inside the World and are not charged. List rows whose image encoding takes
no bytes are bounded by the capacity (charged, or comptime), not by the image: they all read the same value, so one is
converted and copied, and rows of a zero-size World type are not looped over at all. A runtime list of a zero-size
row type is charged one byte a slot, so the budget also bounds its length.

## Type signature

The text is `gk_hash.signature` for container-free types, extended with `table` or `list` followed by the row signature (`table{hp:f32;...}`), and `text(n)`:
structs `{name:type;...}`, optionals `?type`, arrays `[n]type`, vectors `@Vector(n,type)`, enums
`enum(uN){name=value,...}` (a non-exhaustive enum ends in `_`: `enum(u8){a=0,b=1,_}`, `enum(u16){_}`), unions `union(enum(uN){...}){name:type;...}` (a `void` variant is `name:void`). Integers are
written at their declared width, `u5` or `i12`; the reader rounds that up to the wire width (whole bytes), so `u5` and
`u8` differ as types (a migration between them is range-checked) but take the same byte. Restore parses it,
matches fields by name against the compiled World and converts (migration rules in `docs/world.md`). An image whose
signature equals the compiled one is read without conversion.

## World hash

XXH3-64 (seed 0, the function of `std.hash.XxHash3`) over the same encoding with capacity left out. Equal worlds hash equal in either container layout. `src/world/xxh3.zig` computes it with vector block loads (std's loads are slow in Zig 0.17.1); `src/world/tests_hash.zig` pins the hash of every container kind and layout and checks that hasher against std.
