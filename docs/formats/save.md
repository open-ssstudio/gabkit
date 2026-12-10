# Save format v1 and v2

Implemented by `src/save/` (`gk_save`). GabKit's own format; no byte compatibility with GabCore Runestone. v2 is v1 plus a MAC (see [Signed saves](#signed-saves-v2)).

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
| `schemaVersion` | Envelope format version: 1, or 2 for a signed save. A larger value is `VersionMismatch`; the file is left untouched. |
| `mac` | v2 only: 64 lowercase hex digits. Read by the store, ignored by `Doc.parse`. |
| `build` | Free-form build id of the writer. Optional on read. |
| `writtenAt` | Unix milliseconds **provided by the host**; the core never reads a clock. Optional on read. |
| `modules` | Object keyed by module id. Each entry needs an integer `version >= 1` and a `data` value. |

Writers emit modules sorted by id, minified, so equal documents give equal bytes. Modules a build does not know are
preserved verbatim when the document is rewritten. A malformed envelope is `CorruptData`.

## Signed saves (v2)

Implemented by `src/save/sign.zig` and `Store`. Signing detects edits. It never rejects a save: a lost key, a new phone and a
forged file look the same on the device, so every parseable save loads, with the same data, whatever its trust.

```json
{"schemaVersion":2,"mac":"<64 lowercase hex>","build":"1.4.2+77","writtenAt":1700000000123,"modules":{}}
```

The head up to and including the opening quote of the digits is fixed: `{"schemaVersion":2,"mac":"`. The MAC is HMAC-SHA256 with a
32-byte key over

```
"gk-save-2\n" ++ slot ++ "\n" ++ every byte after the 64 digits (from the closing quote of mac to the last byte of the file)
```

Signing writes the parsed document out again, so JSON members the format does not define (an unknown top-level key, a stray `mac`) are dropped. The slot is in the MAC, so a save copied into another slot does not verify. The check runs over the bytes read from disk and
re-serialises nothing, and the digits are compared in constant time. Anything but that exact shape is not verified: `mac` in
another place or twice, upper case digits, spaces, a changed or appended byte, or a v1 file.

`Doc.write` and `Loaded.bytes` stay plain v1, so the C ABI is unchanged. The store signs on save (from `Doc.write` output by
writing the parsed document out again, so a `mac` member in the input is never doubled) and turns a v2 file back into the
v1 bytes it was signed from on load (a v2 file in another shape comes back as the written-out document), so `Loaded.bytes` is always v1. A build that only reads v1 answers `VersionMismatch` to a v2 file and leaves it in place,
so a game turns signing on one release after it ships a build that reads v2. Restoring an older genuine save is not detected.
Cloud saves are `Doc.write` output, unsigned; the receiving device signs when it saves.

`Store.signer` (a `Signer`: the 32-byte key and `fresh`, true when this launch created the key) turns signing on. With
`signer = null` the store writes the caller's bytes unchanged and every load reports `unchecked`. A load reports one `Trust`:

| `Trust` | Meaning |
|---|---|
| `verified` | The signer's key signed the file. |
| `first_seen` | The key was created this launch (an update, a new phone or a lost key): every load is `first_seen`, whatever its MAC. |
| `suspect` | Not verified, and the key already existed: the file is unsigned, edited, from another slot or signed by another key. Honest players can be `suspect` (a session that could not read the keystore saves plain v1), so no game should punish on `suspect` alone. |
| `unchecked` | No signer, or the host could not read its key now. A temporary failure never creates a new key. |

`Store.adopt()` signs the slots written before a key existed: each `<slot>.json` and `<slot>.json.bak` that is valid and does
not verify is parsed, written out again and signed, atomically. It does nothing unless `Signer.fresh` is set, so calling it on
every launch cannot bless an edited file. One failing file does not stop the others; the first error is returned at the end. Corrupt files, newer-format files and quarantined files are left
alone, and `.bak` is only ever rewritten from itself. Create the key in memory, call `adopt`, store the key last: a crash or
write failure at any point leaves every file as it was or fully signed, and a repeat finishes the rest. Where the key lives on
a device is the host's job ([host.md](../host.md) "Save signing key").

## Device settings

Implemented by `src/save/settings.zig` (`gk_save.Settings`). Volumes, vsync, haptics and the language belong to the device, not
to a run, so they are not in the World save. They are this same envelope with one module, in the file
`device/<id>.json` beside `saves/` under the same root (`<id>` is the module id, usually `settings`):

```json
{"schemaVersion":1,"build":"","writtenAt":0,"modules":{"settings":{"version":2,"data":{"master":0.25,"vsync":false,"language":"fr"}}}}
```

Everything above applies: versioned module, migration steps, atomic write with `.bak`, a damaged file set aside as
`.corrupt-<n>` and a file of a newer version as `.newer-<n>` by the next save. Reading never fails for a content reason: a missing
file is `fresh`, a damaged or non-fitting one is `unreadable` and a version outside `min_version .. version` is `unsupported`, each with the
defaults of the struct. Fields the file lacks keep their defaults, and fields it has that the struct does not are ignored.
Settings are never signed and never part of a cloud save. API and use: [device-settings.md](../device-settings.md).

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
- **sign** (with a `signer`): the validated bytes are signed before anything on disk changes. A valid current file is rotated
  to `.bak` as it is, signed or not.
- **load**: read the primary; if it is corrupt, rename it to `.corrupt-<n>` and read `.bak`; if that is corrupt too it
  is quarantined as well and the result is `CorruptData`. Nothing on disk is `NotFound`. A newer-format primary is
  `VersionMismatch`; load leaves it in place and does not fall back. A signed file loads like any other; the result carries
  its `Trust` and the v1 bytes. A ticketed load frames its result as `[source | trust << 4][quarantined]` and the bytes; the trust
  nibble is 0 without a signer, which is the frame `gk_save_load_result` reads.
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
