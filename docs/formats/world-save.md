# World save v1

Implemented by `src/world/save.zig` (`gk_world.save`, pure: no I/O) and `src/save/world.zig` (`gk_save`: the `world`
and `gk.app` modules). GabKit's own format. A World save is a module of the save envelope
([save.md](save.md)), so it gets the envelope's versions, migration steps, backup, quarantine and atomic write.
Guide: [world.md "Saves"](../world.md#saves).

## Modules

```json
{"schemaVersion":1,"modules":{
 "gk.app":{"version":1,"data":{"ticks":300,"seed":7}},
 "world":{"version":3,"data":{
  "battle":{"wave":12,"phase":"choosing","boss":null},
  "units":{"len":4,"free":[2],"gen":[1,1,3,1],"rows":[{"hp":40},{"hp":9},{"hp":70}]},
  "shots":[{"tag":"bolt","value":{"dmg":5}},{"tag":"fizzle"}]}}}}
```

| Module | Data |
|---|---|
| `world` | The World's saved fields (`pub const save`), by name, in declaration order. Its version is the game's (`WorldModule(World, .{ .version })`). |
| `gk.app` | The App clock (GKIT-D106): `ticks` completed and the run `seed`, both u64. Version 1. Written by `putApp`, read by `applyApp` unless `clock = false`. |

The data is minified and canonical: the same World gives the same bytes. Capacity is not saved.

## Value forms

| Type | JSON |
|---|---|
| bool | `true` / `false` |
| integer (any width) | exact decimal: `18446744073709551615`, `-9223372036854775808` |
| float | shortest round-trip decimal; `"inf"`, `"-inf"`, and NaN as `"nan"` or, with the sign bit set, `"-nan"` (x86's `0.0 / 0.0` is negative), as strings. A NaN loads as the quiet NaN of that sign: another payload is not kept, so a World that hashes NaN payloads hashes differently after a load |
| enum | the variant name; an unnamed value of a non-exhaustive enum as its integer |
| packed struct (flags included) | an object of its fields; the padding field `_` of a flags set is left out |
| struct | an object of its fields in declaration order, minus the type's `save_skip` |
| fixed array, `@Vector` | an array |
| optional | `null` or the payload |
| union | `{"tag":"name","value":...}`; a `void` variant has no `value` |
| `FixedString` | a string; bytes that are not UTF-8 are written as U+FFFD |
| `Table(T).Id` | `{"index":3,"generation":1}`; the none id is `null`, except inside an optional, where `null` is the absent optional and a present none id is written as `{"index":4294967295,"generation":0}` |
| `Table` | `{"len":N,"free":[...],"gen":[...],"rows":[...]}`: `len` slots, the free slots in reuse order, a generation per slot (each at least 1), and the live rows in slot order |
| `List` | an array of its rows |

Names are written as declared, unescaped: a field, variant or enum name that would need JSON escaping is a compile
error. Release builds keep them (GKIT-D109): a name-stripping build must leave the saved
view's field, variant and enum names, and `test-world-hash-fast` checks a ReleaseFast save.

## Reading

`apply` follows the World's type, never the input: it reads each saved field by name and ignores everything else.

- **Migration by name**, as a snapshot restore ([world.md "Snapshot, restore, hash"](../world.md#snapshot-restore-hash)):
  a field the save lacks keeps the World's value (`report.added`), a key the World does not save is dropped
  (`report.dropped`), `pub const renamed = .{ .new_name = "old_name" }` maps old names (`report.renamed`). Integers
  convert when they fit and floats when they are whole and fit (`report.converted`, else `OutOfRange`), enums and
  union tags map by name (`UnknownVariant`, at `path.?`), arrays may grow (a longer saved array is `TypeChanged`),
  any other kind change is `TypeChanged`. Saved rows must fit the live capacity (`CapacityExceeded`).
- **`on_field_error`**: `.fail` fails the load and names the field (`report.failedPath()`); `.default` gives that
  struct member, array element or table row field its start value, lists it in `report.reset` and goes on.
- **Damage** is `CorruptData` in both modes: a table without `len`, `free`, `gen` or `rows`, counts that disagree
  (`gen` must have `len` entries, `rows` must have `len - free` entries), a free slot out of range or listed twice, a
  generation of 0, a World that is not an object.
- **All or nothing**: apply fills one scratch copy of the World and swaps it in only on success. The scratch World is
  sized by the live World, never by the input, and a failed apply frees it and leaves the World unchanged.

The envelope bounds nesting at 64 levels, its own three included (`CorruptData`, [save.md](save.md#limits)), so the
saved view nests at most 61: `WorldModule` checks `gk_world.save.depth(World)` at compile time, so a World that saves
also loads. Numbers are parsed as text, so 64-bit integers and floats keep every digit.

A load frees and allocates the World's runtime-capacity containers with the World's allocator, which `applyWorld`
takes as an argument and `applyApp` takes from the App (`Headless.gpa`, `Ctx.gpa`), never from the document: a
document loaded through a `Store` uses the store runtime's allocator.

## Shape lock

`WorldModule(...).lockEntry()` is the `world` module's lock entry; a game that saves the clock (`putApp`) lists
`gk_save.AppModule` in `lockEntries` beside it, so the `gk.app` shape is locked too. Its signature is the saved view's
(`gk_world.save.signature(World)`): fields outside `save` and `save_skip`ped fields are not part of it, so changing
them needs no version bump. Changes that names can migrate (added, dropped, renamed or widened fields) need a version
bump in the lock but no step; `WorldModule` gives every version below the current one an empty step when the game
supplies none.
