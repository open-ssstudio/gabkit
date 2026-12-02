# Save format v1

Implemented by `src/save/` (`gk_save`). GabKit's own format; no byte compatibility with GabCore Runestone.

## Envelope

UTF-8 JSON, one document per slot file:

```json
{
  "schemaVersion": 1,
  "build": "1.4.2+77",
  "writtenAt": 1700000000123,
  "modules": {
    "profile": { "version": 2, "data": { "gold": 12 } },
    "settings": { "version": 1, "data": { "volume": 0.5 } }
  }
}
```

| Field | Meaning |
|---|---|
| `schemaVersion` | Envelope format version (this document: 1). A larger value is `VersionMismatch`; the file is left untouched. |
| `build` | Free-form build id of the writer. Optional on read. |
| `writtenAt` | Unix milliseconds **provided by the host**; the core never reads a clock. Optional on read. |
| `modules` | Object keyed by module id. Each entry needs an integer `version >= 1` and a `data` value. |

Writers emit modules sorted by id, minified, so equal documents give equal bytes. Modules a build does not know are
preserved verbatim when the document is rewritten. A malformed envelope is `CorruptData`.

## Modules and migrations

A module is `Module(T, .{ .id, .version, .min_version = 1, .steps })`. Reading a module:

1. `version > current` or `version < min_version` is `VersionMismatch`.
2. Older data runs the steps `from .. current-1` in order on a copy of the JSON tree; the result replaces the stored
   tree only if every step succeeded. A step is declarative ops, then an optional custom function
   `fn (arena, *std.json.Value) !void`. Steps must cover `min_version .. version-1` (checked at comptime).
3. The tree is parsed into `T` with `std.json.parseFromValue`, unknown fields ignored, struct defaults filling missing
   fields. A shape mismatch is `CorruptData`.

### Numbers in custom steps

A custom step sees every number as `.number_string`, never `.integer` or `.float`. Read and write them with the
helpers in `gk_save` (also `gk_save.migrate`), which accept all three kinds:

```zig
fn addBonus(arena: std.mem.Allocator, data: *std.json.Value) !void {
    const coins = data.object.getPtr("coins") orelse return;
    const n = gk_save.intOf(u64, coins.*) orelse return error.CorruptData; // null: not a number, or does not fit
    try gk_save.setNumber(arena, coins, n + 100);                          // written as .number_string
}
```

- `intOf(T, value) ?T` reads an integer type: `.integer`, a whole `.float`, or `.number_string`; null for anything else
  and for a number that does not fit `T`.
- `floatOf(T, value) ?T` reads a float type the same way; null for anything else and for a number that is not finite
  in `T`.
- `setNumber(arena, slot, x) !void` writes an integer or float as `.number_string`, the form `Doc.parse` produces
  (`error.NotFinite` for NaN and infinities, which JSON cannot hold).

**A wrong match does not fail to compile.** `if (value == .integer)` or `switch (value) { .integer => ... }` compiles,
never matches on a loaded save, and the step then fails or skips: the save is quarantined as corrupt and the player
starts fresh. To audit steps written before GKIT-59:

```sh
grep -rnE '== \.integer|\.integer\b|\.float\b' --include=*.zig src
```

Every hit in a migration step should become `intOf` / `floatOf` / `setNumber`.

Ops address object keys by dotted path (`stats.hp`); arrays need a custom step. A missing source is a no-op.

| Op | Effect |
|---|---|
| `rename {path, to, on_conflict}` | Renames the last key of `path` within its parent. |
| `move {from, to, on_conflict}` | Moves a value, creating intermediate objects. |
| `remove path` | Removes a value. |
| `set_default {path, json, on_conflict}` | Sets `path` to the JSON text `json` when absent (`replace` always sets). |

`on_conflict` (destination already present): `keep_existing` (default; a rename/move still drops the source),
`replace`, or `fail` (`CorruptData`).

## Limits

Parsing (`Doc.parse`, and `put` of a module value) accepts JSON nested at most 64 levels deep (`gk_save.max_depth`),
counting the envelope's own objects; deeper input is `CorruptData` before it is parsed. A module's data sits under
three of them (the envelope, `modules`, the module), so `put`/`putText` count from there and refuse data nested deeper
than 61 levels with `CorruptData`: what saves, loads. A migration whose result
nests deeper is `CorruptData` too. So no route can give `migrate.cloneValue` or `Doc.write`, which recurse, a tree
deeper than the limit, and a tampered save cannot overflow the stack.

Numbers are kept as text (`parse_numbers = false`): a module's `data` holds `.number_string` values, never `.integer`
or `.float`, so 64-bit integers and floats keep every digit.

The read limit bounds a file's size (below). Pick it near 8 times the largest legitimate save: the parsed tree takes
several times the bytes it came from.

World saves are a module of this envelope: [world-save.md](world-save.md).

## Shape lock

`save_schema.lock.json`, committed next to the game's code:

```json
{ "lockVersion": 1, "modules": { "profile": { "version": 2, "shape": "<sha256 hex>", "signature": "{gold:u64;...}" } } }
```

`shape` is SHA-256 of `gk_hash.signature(T)` (fields in declaration order with exact types; defaults are not part of
it, so reordering or retyping fields is a shape change). Generate it with `shape.render(gpa, lockEntries(.{...}))`.
`shape.check(gpa, lock_text, entries, writer)` is meant for a build-step tool: it prints one line per problem and
returns false unless the lock matches the code. Problems: shape changed without a version bump, version newer or
older than the lock, module new to or removed from the code.

## Store

Files in the runtime root, under a directory the host chooses (`saves` by default): `<slot>.json`, `<slot>.json.bak`,
`<slot>.json.corrupt-<n>`, `<slot>.json.newer-<n>`. Slot names are `[A-Za-z0-9_-]{1,64}`.

- **save**: the new bytes must be a valid envelope. Then, depending on the current primary:
  - valid: renamed to `.bak`;
  - corrupt: quarantined as `.corrupt-<n>` (first free n), `.bak` untouched;
  - written by a newer envelope format: quarantined as `.newer-<n>` byte for byte, `.bak` untouched, so a good backup
    is never displaced and the newer data stays available to a newer build.

  The new file is then written atomically (below).
- **load**: read the primary; if it is corrupt, rename it to `.corrupt-<n>` and read `.bak`; if that is corrupt too it
  is quarantined as well and the result is `CorruptData`. Nothing on disk is `NotFound`. A newer-format primary is
  `VersionMismatch`; load leaves it in place and does not fall back.
- **atomic write**: the bytes go to `<path>.<16 random hex digits>.tmp` (unique per write, so concurrent writers never
  share a tmp file), are synced, renamed over the target, and the parent directory is synced where the platform
  allows it. A crash can leave an orphan `*.tmp`; loading never reads it and directory listings skip names ending in
  `.tmp`.
- **read limit**: reads (including loads) fail with `CapacityExceeded` above the runtime's `limit` option
  (default 256 MiB).

One operation per slot at a time. The `Store` tracks slots in flight; a second sync or async operation on a busy slot
returns `error.Pending` (status `pending`). An async operation holds its slot until its job ends, whether by
completion, failure or ticket release; a sync one for the duration of the call. The `Store` must stay at a fixed
address and outlive its tickets.

Every operation exists synchronously and as a ticket (`beginSave` / `beginLoad`, then `Runtime.poll`, then
`Runtime.take` / `Store.takeLoad`).
