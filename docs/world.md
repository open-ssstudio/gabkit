# World (`gk_world`, `gabkit.world`)

Headless game-state module: typed tables and lists with generational ids, a type registry, snapshot and restore with
migration, a world hash, and the headless App. No SDL, no I/O, no allocation per tick. Source: `src/world/`; tests:
`zig build test-world`; benchmarks: `zig build world-bench` (ReleaseFast) and `zig build world-bench-debug` (Debug).
The host App, plugins and live restart (E2, E3), `gk.parts`, agent paths and the save slot store build on it.

## A World

A World is a plain struct of containers and fields. Every field needs a default, so `var w: World = .{}` is a valid
empty world. Large worlds (100k rows is about 25 MB) belong on the heap: the headless App allocates the World itself.

```zig
const World = struct {
    units: gabkit.world.Table(Unit, 4096) = .{},       // comptime capacity
    bullets: gabkit.world.List(Bullet, 1024) = .{},
    pets: gabkit.world.TableOf(Pet, .runtime, .{}) = .{}, // runtime capacity: start(gpa, n), resize(gpa, n)
    gold: u64 = 0,
};
```

Allowed field types: integers of 1 to 64 bits, floats, bool, enums (non-exhaustive ones too, such as a typed id
`enum(u16) { _ }`), `@Vector`, arrays, optionals, structs (a `packed struct` with integer, enum or nested packed fields too: paths read it and `set` writes one field through a copy of the packed value, so its neighbours stay), tagged
unions (a variant may be `void`; the tag enum must be exhaustive), `FixedString(n)`, packed-struct flags, table `Id`s, `gk.Rng` (its default is a valid
unseeded state), and containers (`Table`, `List`) anywhere above a row.
A table or list row may not hold a container; slices and pointers are rejected. Validation runs at comptime and names
the field (`World.units.Unit.name: []const u8`).

**World memory must be fully defined.** The snapshot, the live restart's size and write passes, the world hash and the
save writer read every field, and a fixed array `[N]T` is written and hashed in full, all N slots, not just the ones the
game uses. A slot left `undefined` (0xaa in Debug, whatever was in memory otherwise) is written like any other value:
the World hash then depends on it, and a bool, an enum or a union holding garbage is not a legal value. So initialise
every slot (a default on the field is enough: `= @splat(.{})`, or `= .{}` on a struct), or use `List`/`TableOf`, which
write only their live rows. In a safety build (Debug, ReleaseSafe) `codec.write`, and so the snapshot, the hash and the
live restart, and the save writer check each bool (byte 0 or 1), exhaustive enum (a declared value) and tagged union
(a declared tag) before they use it, and panic with the type and the raw value:
`gk_world: invalid tag 0xaa in union game.Row.Kind; undefined memory in the World? ...`. The check is compiled out of
ReleaseFast and ReleaseSmall (no cost, no check). It cannot see a tag integer whose every bit pattern names a variant
(a union of 4 variants has a 2-bit tag) or garbage in a number, so the rule above is the fix, not the panic.

## Table

`Table(T, cap)` is `TableOf(T, cap, .{})`; options: `.layout = .columns` (default, one array per field) or `.rows`
(an array of whole structs), and `.warn` (the 80 percent warning, default on in dev builds). Both layouts give the same
results, the same snapshots and the same hash.

| Call | Meaning |
|---|---|
| `add(value) error{CapacityExceeded}!Id` | Add a row. Freed slots are reused last-in first-out; the new id carries a fresh generation. |
| `remove(id) bool` | Remove a row; false for a stale id. The slot is reset to defaults. |
| `get(id) ?Row`, `read(id) ?T` | A struct of field pointers, or a copy; null for a stale id. |
| `idAt(index) ?Id` | The id of the live row in a slot. |
| `rows()`, `rowsOf(.{ .a, .b })` | Iterate live rows in slot order: `while (it.next()) \|row\| row.hp.* -= 1;`. `rowsOf` carries only the named fields (cheaper in Debug). |
| `.with(.{ .burning = true })`, `.without(...)` | Filter an iterator by the row's packed-struct `flags` field. |
| `it.index()`, `it.id()`, `it.removeCurrent()` | On a `rows`/`rowsOf` iterator or the dense view: the slot and id of the row `next` returned last, and its removal. |
| `dense()`, `denseOf(.{ .a, .b })` | The dense view: the same rows and `Row` structs as `rows()`/`rowsOf`, with no per-row alive or version check. Only for loops that add and remove nothing (below). |
| `d.nextRun()`, `d.row(i)` | The dense view's nested form: runs of consecutive live slots, each a counted loop: `while (d.nextRun()) \|run\| for (run.start..run.end) \|i\| { const e = d.row(i); ... }`. |
| `col(.field)` | The whole column as a slice over `[0..len]`; columns layout only. Freed slots hold defaults, so loops over it are harmless. |
| `count()`, `capacity()`, `clear()`, `stats()` | Counts and housekeeping. |

`Id` is `extern struct { index: u32, generation: u32 }`; generations start at 1, so the zero Id is never live.
Iteration rules for `rows()`/`rowsOf`: removing the current or a not-yet-visited row is allowed (a removed row is not
visited); a row added during an iteration is not visited by that iterator (it sees only rows that existed when it
began). `resize` is also fine; `release` and a snapshot restore (`readImage`) are not allowed during a loop (the
iterator would read freed or replaced rows). `it.removeCurrent()` removes the row just returned; rows never move, so
every later row is still visited once and none twice. Get a row's slot or id from the iterator (`it.index()`,
`it.id()`), not from a separate walk; neither is valid after `removeCurrent` until the next `next()`, or after `next()`
returned null.

The dense view (`dense()`, `denseOf`) is for hot read-and-write sweeps. It cuts the alive mask into runs of
consecutive live slots once per run (a full table is one run) and walks each run by index, like a `List`; it reads
neither the version nor spawn stamps per row. **It is valid only while nothing is added to or removed from the table
between creating the view and its last `next()`/`nextRun()`/`row()`, except the current row through `removeCurrent()`
(in the `next()` form only).** Field writes are fine. Debug and ReleaseSafe builds check this at every `next()`,
`nextRun()`, `row()` and `removeCurrent()` (per row, never per field read) and panic; release builds do not check, and
a violation there makes the view skip rows, or yield removed or newly added ones. Add, remove and `resize` never make
it read outside the table; `release` and a snapshot restore (`readImage`) are not allowed during the loop at all. A
loop that adds rows, or removes rows other than the current one, uses `rows()`. The nested `nextRun()` form compiles
to a counted loop per run, the fastest Table walk: use it for full-scan searches. Use one form per view.

## List

`List(T, cap)` is a dense array with `push`, `swapRemove(index)`, `orderedRemove(index)`, `retain(ctx, keep)`, `truncate(n)`,
`clear`, `len()`, `get(index)`, `read(index)`, `col`, `rows`, `rowsOf`, `items()` and `mut()`. No ids; indices move on
`swapRemove` (the last row fills the gap). Its iterator has `it.index()` and `it.removeCurrent()` like the Table's:
`removeCurrent` moves the last row into the freed index, and that row is visited next (with its new index) unless it was
pushed after the iterator began, so no row is skipped or visited twice.

- **Order-preserving removal.** `orderedRemove(i)` shifts the later rows down one place (one memmove, O(n)); the rows
  stay in push order. `retain(ctx, comptime keep)` calls `keep(ctx, row)` once per row, front to back, and compacts the
  rows it keeps in place in one pass (no allocation, order preserved); it returns the number removed. `row` is `*T`
  when the rows are stored whole (the rows layout, or a packed struct or union) and a mutable row of field pointers in the
  columns layout (as `rows()` gives), so `keep` may update a row it keeps. `get` and `rows()` still give field pointers
  for a plain struct in either layout. Contract: `row` is valid only during the call, so `keep`
  must not keep it, and must not read or keep pointers to other rows of this list (rows move during the pass); it must
  not push or remove; it returns `bool` and cannot fail. Pass `{}` as `ctx` when unused. Both work in either layout.
  **Neither may run while a `rows()` / `rowsOf()` iterator is walking**: the rows shift under the iterator and it skips
  one (Debug builds assert at the next `next()`; Release builds do not check). To drop rows during a walk use `retain`
  instead of a loop, or `it.removeCurrent()` when the order does not matter.
- **Truncate.** `truncate(n)` keeps the first `n` rows and allocates nothing (`n` at most `len()`). It is the end step
  of a manual compaction loop: walk `mut()` or `rows()`, write the kept rows forward, then cut the length; use it where
  `retain` cannot express the loop because the body calls back into game code. Like `clear`, it counts as an order edit
  (a `rows()` walk across it panics at the next `next()` in Debug builds), and `items()` / `mut()` slices taken before the
  call still show the old length.
- **Slice view (rows layout).** `items()` is the live rows as `[]const T` and `mut()` as `[]T`: `for (list.mut()) |*e|
  e.hp -= 1`. It is the fast path for a loop over whole rows (a pointer to each row, no per-field pointers). Using it
  with the columns layout is a compile error (`col()` is the columns-layout view, and is a compile error in the rows
  layout). **The slice is valid until the next `push`, `swapRemove`, `orderedRemove`, `retain`, `truncate`, `clear`,
  `resize`, `release` or snapshot restore**; field writes through it are fine.
- **Union and packed rows.** `List(T, cap)` accepts a tagged `union(enum)` or a `packed struct` as `T` (a `Table` row
  stays a plain struct). These rows are always stored whole: the layout option is ignored (`layout` reads `.rows`)
  because a packed field has no pointer and a union has no columns. `get`, `rows()` and `retain` give a `*T` (or `*const
  T`) instead of a struct of field pointers; `col` and `rowsOf` are compile errors; `read`, `push`, `swapRemove`,
  `orderedRemove`, `items()` and `mut()` work as for struct rows. The image signature is `list` plus the union or struct
  signature. Snapshot and migration follow the rules of a union or packed struct as a field (below): a union that gains
  a variant restores by variant name, and an image variant the World lacks fails with `UnknownVariant`; a packed struct
  matches fields by name, adds and drops them, and converts widths. In a restore that resets a field whose image does
  not convert (`on_field_error = .default`), an unknown union variant in a List row resets the whole List field, not
  just that row. Paths over union rows: `get`, `set` (fields of the active variant, `fx#0.dmg`), `check`, `list`, `find`
  and `despawn` work; `spawn` always starts from the first variant, and choosing a variant through the spawn JSON is
  unsupported. Packed rows follow the packed-struct support of paths.

## Capacity

Comptime capacity lives inside the World. `.runtime` capacity is allocated from the caller's allocator with
`start(gpa, n)`, grown by `resize(gpa, n)` (shrinking below the live slots fails) and released by
`gabkit.world.memory.releaseRuntime(gpa, &world)`. A full container returns `error.CapacityExceeded`; nothing is
reallocated behind your back, except that a restore sets each container to its saved capacity (below). With `.warn`,
a dev build logs once when a container passes 80 percent.

`gabkit.world.memory.copy(gpa, &dst, &src)` makes `dst` a copy of `src` (two Worlds of the same type, same build) without
the snapshot codec: plain data as bytes, each container's rows into `dst`'s own storage (`copyFrom` on `List` and
`Table`). A runtime container is reallocated only when its capacity differs from `src`'s, so copying between the same two
Worlds allocates nothing once their capacities match; an optional or union holding containers copies into what the
destination holds while its presence or tag is the same, and is copied fresh when that changes.
The rewind history keeps its ring images this way (docs/dev-loop.md "Rewind").

`gabkit.world.memory.copyWhole(gpa, &dst, &src)` is `copy` that is all or nothing: when a container's capacity or an
optional's presence or a union's tag differs it first allocates every container into a scratch World made like `src`,
and swaps it in only when all of them succeeded, so `OutOfMemory` leaves `dst` unchanged (at the cost of `dst` plus one
`src` at the peak). When the layouts already match it is exactly `copy`: no allocation, and it cannot fail. The rewind
puts a ring image back into the live World with it.
The live restart writes the World to size the image, so it holds the same rule: every slot of a fixed array must be defined
(see "A World").

`RestoreOptions.lacking` says how what the image lacks is filled from the World being restored over:

- `.start_like` (default; exact, for a rewind or `snapshot load`): a runtime-capacity container the image lacks (a field
  added since the save, an array element past the saved length, or a member `on_field_error = .default` reset) starts
  empty at the live container's capacity; every other value the image lacks takes its default.
- `.take` (the live restart, GKIT-D82 "start, then restore": the image overwrites only what it holds). A field or array
  element the image lacks takes the live World's value: plain data, ids, `Rng`s and comptime-capacity containers by
  bytes, runtime containers moved with their storage and rows. A runtime container the image holds but saved unstarted
  (capacity 0) is the live one; one saved at a capacity below the live one is regrown to the live capacity, keeping the
  saved rows. An optional the image and the live World both hold, or a union with the same tag on both, is paired the
  same way. Moves allocate nothing and come after every allocation, so a failed restore still leaves the World whole.
  The exceptions, which take their default instead of the live value:
  - a field added inside an optional or union payload the live World does not have (null, or another tag), inside a
    packed struct, or inside a flags type;
  - a value `on_field_error = .default` reset: its plain data and comptime-capacity containers (empty) take their
    default; its runtime containers, and fields added since the save where the image's type of it still matches, come
    from the live World. Its other instances, which read fine, are filled like any other value.

  A new field that holds an id `start` took keeps that id, but the container it points into now holds the image's rows,
  so it can name another entity or none: set ids into restored containers in `ready`.

`.start_like` pairs no optional or union, and neither mode pairs rows: a field added to a container's row type takes its
default in every restored row.

## Memory report

`memoryReport(world, out)` fills `out: []MemoryEntry` (size it with `containerCount(World)`), one per container:
`{ path, bytes, meta_bytes, live, capacity }`. The profiler reads it.

## Type registry

`registry.signature(T)` is the layout text; for container-free types it equals `gk_hash.signature` except that integers
keep their declared width (`u5`; gk_hash writes the one-byte wire width `u8`) and a non-exhaustive enum ends in `_`
(`enum(u16){_}`). `registry.describe(T)`
and `registry.registry(World)` give field descriptors (name, tag, byte offset, size, default) and a layout hash per type, the data the
agent paths and editors read.

## Snapshot, restore, hash

```zig
const bytes = try gabkit.world.snapshot.writeAlloc(gpa, &world, .{ .game_build = 7 });  // or write(world, buf, opts)
var report: gabkit.world.RestoreReport = .{};
const info = try gabkit.world.snapshot.restore(gpa, bytes, &world, &report);
const h = gabkit.world.hash(&world);                                                    // u64, XXH3-64 (seed 0)
```

The image holds live rows only, plus free-slot order and per-slot generations, so ids stay valid across a restore and
the next spawns reuse the same slots. Restore builds a scratch World and swaps it in only on success: a failed restore
leaves the World untouched (also on `OutOfMemory`) and `report.failedPath()` names the field. The scratch World
allocates each container once, at the capacity it ends with, so at its peak a restore (or rewind) holds the live World
plus the restored one and the parsed type section, not a second copy at the live capacities.

Capacity is image state. Every runtime-capacity container in the image restores to exactly the capacity it was saved
with, whatever the live World holds: top-level or nested, in a fresh World or in a live one being rewound (tick,
snapshot, tick, restore). A container saved unstarted is unstarted after the restore, and `start` works on it again.
So a restored or rewound run fails `CapacityExceeded` exactly where the saved run did, and replays it with the same
hash. A game that wants more room calls `resize` after the restore. A container the image lacks (a field added since
the save) is started like the live World's, except inside an optional or a union: there it comes out unstarted, and
the game calls `start` on it.

`snapshot.restoreWith(gpa, bytes, &world, &report, opts)` (and `app.restoreWith(bytes, &report, opts)`) takes
`RestoreOptions`; `restore` uses the defaults:

- `max_container_bytes`, the restore budget (default 512 MiB): the bytes the runtime containers read from the image
  may hold, rows plus per-slot bookkeeping at their saved capacities. Each is charged before it is allocated; past the
  budget the restore fails with `error.RestoreBudgetExceeded` and changes nothing. Storage started like the live World
  for a container the image lacks is not charged. The budget is checked container by container with no pre-pass, so
  a tiny damaged image (575 bytes in the review harness) can make a restore allocate close to the budget, up to
  504 MiB of the default, before it is refused; most of those pages are never touched, but the address space is
  taken. Mobile games should pass a budget near their real need (a few times their largest legitimate World).
- `max_type_bytes` (default 1 MiB): the largest type section accepted. Parsing it allocates outside the budget, about
  50 times its size, so a larger one is `error.BadImage` before parsing. Real signatures are kilobytes.
- `on_field_error` (default `.fail`): what a field that cannot migrate does (`TypeChanged`, `OutOfRange`,
  `UnknownVariant`, `CapacityExceeded`). `.fail` fails the restore and names the field (`report.failedPath()`).
  `.default` gives that field the value its enclosing default gives it (`hero: Stats = .{ .hp = 100 }` resets
  `hero.hp` to 100, not to `Stats`' own default; an array element field to that element's default), lists its path once
  in `report.reset` and keeps the rest of the World (the live restart's mode, GKIT-D68). The reset unit is the innermost
  struct member holding the failing value, instance by instance: a table row field that fails on some rows resets on
  those rows only, a member of one array element resets in that element only, while a failure inside an array element,
  an optional payload or a union payload resets the enclosing struct member as a whole. A table or list whose saved rows
  no longer fit a smaller comptime capacity resets to empty. Damage (`BadImage`), the budget and `OutOfMemory` fail in
  both modes. A reset field that holds runtime-capacity containers has them started like the live World's, as if the
  image lacked the field, except inside an optional or a union, where they come out unstarted and the game calls
  `start`; the instances of that member that read cleanly keep what they read.

Format: [formats/world-image.md](formats/world-image.md).

`gabkit.world.diff(&a, &b, skip, &out)` lists the leaf values that differ between two Worlds of the same type, in field
order, at most `out.len` of them (`world.max_differences`, 32, is the usual cap): each `Difference` holds the path (cut
at 160 bytes) and the two values as text (cut at 48). It compares what the hash reads, so equal hashes mean no
differences (capacity, layout, spawn counters and free rows' contents are left out), costs about one hash and allocates
nothing. Paths use the World path syntax ("Paths" below): `battle.wave`, `grid[4].cost`, `units#12.pos.x` (the slot of
a table, the index of a list); a row live in one and free in the other is one difference at `units#12` (`live` /
`free`), a changed generation is `units#12.gen`, and `units.free` is where the free lists part. `skip` drops paths and
everything under them, written as the diff writes them (`units#12.hp`), without rows (`units.hp`: that field of every
row) or as the restore report writes them (`W.units.Unit.hp`). The rewind history names the fields of a divergence with it.

Migration, matched by field name: a field the image lacks takes its default (`report.added`); a field the image has and
the World lacks is dropped (`report.dropped`); `pub const renamed = .{ .new_name = "old_name" }` in a struct maps an old
name (`report.renamed`); integers and floats convert when the value fits (`error.OutOfRange` otherwise, also for an f64 beyond the f32 range),
enums map by variant name (`error.UnknownVariant`); an unnamed value of a non-exhaustive enum maps by raw value (a
value outside the target enum's tag type is `error.OutOfRange`, exhaustive target or not; into a non-exhaustive enum
any other value maps; into an exhaustive one only when a member has that value, `error.UnknownVariant` otherwise), fixed arrays and text may grow (shrinking one is
`error.TypeChanged`), a field made optional (`X` to `?X`) keeps its value, and any other type change is
`error.TypeChanged`. A damaged image (bad bytes, counts that cannot fit in the image, also in a dropped field) is
`error.BadImage`; restore never panics or loops on one.
Converted fields are listed in `report.converted`, and with `on_field_error = .default` the fields that took their default
in `report.reset` (`isClean` needs both empty). A field whose type changed is listed as converted before its values are
read, so a field that then resets is in both lists. The hash covers every live row, generation and free-slot order and
every other field; it ignores capacity and layout.

## Saves

A game save (run resume, checkpoints) is the World's saved view, written as the `world` module of a save envelope
(`gk_save`), beside the App clock `gk.app`. Unlike a snapshot image it survives new builds: it is JSON matched by
name, with the envelope's versions, steps, backup and quarantine. Format: [formats/world-save.md](formats/world-save.md).

```zig
pub const World = struct {
    pub const save = .{ .battle, .units, .shots };   // or `.all`
    battle: Battle = .{},
    units: w.Table(Unit, 512) = .{},
    shots: w.List(Shot, 256) = .{},
    flow: FlowField = .{},                          // derived: not saved, rebuilt after a load
};
pub const Unit = struct {
    pub const save_skip = .{.path_cache};          // nested types trim fields, like hash_skip
    hp: u16 = 10,
    target: ?Units.Id = null,
    path_cache: [16]Vec2 = @splat(.{}),
};
pub const RunSave = gabkit.save.WorldModule(World, .{ .version = 1 });

// Save, at a frame boundary (a pause, backgrounding, a checkpoint; never per tick):
var doc = gabkit.save.Doc.init(gpa);
defer doc.deinit();
try doc.putApp(RunSave, ctx);                     // the World and the clock; `putWorld(RunSave, &world)` for the World only
try store.saveDoc("run", &doc);                   // or `beginSave` with `doc.write` for an async write

// Load, in `start` (after building the new World), with the hook's `ctx`:
var loaded = try store.loadDoc("run");
defer loaded.doc.deinit();
var report: gabkit.world.RestoreReport = .{};
_ = try loaded.doc.applyApp(RunSave, ctx, &report, .{}); // false when the slot has no World
// Elsewhere, on a headless App: `applyApp(RunSave, &app, ...)`; the World only: `applyWorld(RunSave, gpa, world, ...)`
// then rebuild derived state (flow fields, caches) from the loaded World
```

- `save` goes on the World only: top-level field names, or `.all`. `save_skip` trims nested structs. A name that is
  not a field, a World without `save` and a saved `Table(T).Id` whose table is not saved are compile errors.
- `applyApp` / `applyWorld` are all or nothing: a failure (`CorruptData`, `TypeChanged`, `OutOfRange`,
  `UnknownVariant`, `CapacityExceeded`, `OutOfMemory`, the envelope's `VersionMismatch`) leaves the World and the
  clock unchanged and names the field in `report.failedPath()`. `on_field_error = .default` resets what cannot
  migrate instead, as for a restore.
- Migration is by name, as for a restore: fields the save lacks keep the World's value (so they keep what `start`
  gave them), dropped keys are reported, `renamed` maps old names. Saved rows must fit the live capacity. Bump the
  module version when the saved shape changes (the shape lock holds `RunSave.lockEntry()`); a step is needed only for
  what names cannot express.
- `applyApp` takes a headless App or the `ctx` of the game's `start` only: there it restores the tick count and seed
  (`Ctx.setClock`), and the App takes them when `start` returns. Any other hook's Ctx is a copy the App drops, so
  `applyApp` (and `Ctx.setClock`) panics on one (`Ctx.starting` is false) rather than lose the clock; outside `start`,
  load on the App, or pass `.clock = false` (any hook's `ctx` then loads the World alone and keeps the run's clock; so
  does `applyWorld`).
  The `gk.app` clock is required by default: a document with a World but no clock is `CorruptData`. `putApp` works
  with any hook's `ctx`.
- The World's allocator frees and allocates its runtime-capacity containers in a load, never the document's (a
  document from `Store.loadDoc` uses the store runtime's allocator): `applyApp` takes it from the App (`Headless.gpa`,
  `Ctx.gpa`, which `Headless.context` sets), `applyWorld` as its `gpa` argument. A load allocates one scratch World
  plus its runtime containers, sized by the live World, never by the input.
- A World whose saved view nests deeper than module data may (61 levels) is a `WorldModule` compile error, and
  `put` / `putText` refuse deeper data with `CorruptData`: what saves, loads. NaN keeps its sign, not its payload.
- Release builds keep the saved view's names (GKIT-D109); a future name-stripping hardening build must leave them.

A game on the engine App does not write this by hand: declaring `pub const Save = gabkit.save.WorldModule(World, .{})` in the game
module makes the `engine.saves` plugin write it on background, terminating and quit, and the game loads it in `start` with
`ctx.get(engine.saves).?.load(ctx)`, catching its error (docs/engine.md "Saves"). The engine example (`host/example/engine/game.zig`) does this;
`--fresh` starts a new World and saves nothing. The plugin keeps no save when a script, a recording, `--gk-seed` or `--gk-restore` drives the
run, under `zig build dev` (`App.live`: the watcher's image, F5 and `gk-ctl fresh` decide the start), in replays and history, after
a failed tick, frame or event hook, and after a load that failed (newer build, does not apply, unreadable) until the game calls `clearLoadFailure()`.

## Paths

`gabkit.world.path` reads, writes, compares, finds, spawns and despawns by text through the type registry, so agents,
scripts, the console and the World panel share one grammar. All functions allocate nothing except `spawn` (its JSON
goes into the allocator you pass) and run at a frame boundary, never inside a tick.

```
battle.wave            struct fields
units#12.hp            a row of a table or list: #index
units#12@3.hp          the same, requiring generation 3 (a stale id is an error, not another entity)
grid[4].cost           an array or vector element
units#12.flags.burning a flag bit, by name
boss.hp                an optional is transparent; a null one is "absent"
(empty)                the World itself
```

- `get` writes the value as JSON-like text; a struct or container writes a summary. `list` gives a node's children
  (`Entry`: suffix, value text, kind, editable) for a page of a table or list, with the total. A table row's suffix is `#i@g`,
  so a path built from it goes stale when the slot is reused; paging skips dead slots 64 at a time, so a page costs the page.
- `set` converts like snapshot migration: an integer must fit its field (out of range is an error, never a clamp), a float
  written to an integer must be whole, enums and flag bits are written by name, a bool by `true`/`false`. A value may be quoted (a JSON
  string from an agent): flags (`"burning|frozen"`, or a mask that sets only named bits), ids (`"3:1"`, `"none"`), numbers
  and bools convert from the unquoted text. A bad value is `BadValue` or `OutOfRange` with a one-line `Diag` naming the
  path and what was seen. Over the agent the writes (`set`, `spawn`, `despawn`, `snapshot load`) are development-only
  (`-Dagent-control`) and refused with `wrong_state` while a hook failure is held.
- `find TABLE where CONDS`: conditions joined by `and`, each `path OP value` with `< <= == != >= >` on numbers and enum
  names, or a bare bool field (`flags.burning`). It returns the matching ids as `table#index@generation`, at most 100.
- `spawn TABLE {json}` adds a row from JSON (missing fields take the type's defaults; capacity errors are
  `CapacityExceeded`) and returns its id; `despawn PATH` removes a row (a stale id is `Absent`).
- Errors: `BadPath`, `BadValue`, `OutOfRange`, `Absent`, `CapacityExceeded`, `WriteFailed`.

Engine games get these over live control (`gk-ctl world get|set|find|spawn|despawn|count|list|snapshot|hash`), in scripts
(`wait_until` and `expect` with `.world` or `.query`) and in the dev overlay (docs/devtools.md). Register a named
condition with `engine.worldQuery(ctx, world, "boss_alive", fn (*const World) bool)` and use it as `.query = "boss_alive"`. A query
that takes an argument is `fn (*const World, Arg) bool` (`Arg`: an enum, an integer, a bool or `[]const u8`) and is called
`.query = .{ .name = "rune_ready", .arg = .fire }` or `gk-ctl expect query rune_ready fire`.

## Headless App

```zig
const Game = struct {
    pub const World = MyWorld;                       // keep each Rng in the World: loot: gabkit.Rng = .{}
    pub const config = .{ .hz = 30 };                // optional
    pub fn start(world: *World, ctx: *gabkit.world.Ctx) !void { world.loot = ctx.rng(.loot); }  // once per new World
    pub fn tick(world: *World, ctx: *gabkit.world.Ctx) !void {}
};
var app = try gabkit.world.App.headless(gpa, .{ .seed = 42 }, Game);
defer app.deinit();
try app.tick(600);
```

`gabkit.world.Ctx` is one non-generic struct: `seed`, `ticks` (completed before this tick), `hz`, `dt` (f32 seconds),
`time` (f64 seconds, `ticks / hz`), `alpha` (f32, the interpolation factor a host App sets before `frame`; 0 in headless,
`start` and `tick`), `frame_dt` (f32, real seconds since the previous drawn frame, set with `alpha` and 0 elsewhere; presentation only, never for rules), `ext` and `get(T)`, and `rng(.name)`, which returns a fresh `Rng` by value seeded
`seed ^ fnv64(@tagName(name))` for any enum literal. There is no stream declaration and the App keeps no random state:
the game stores its `Rng`s in the World, so they are part of the snapshot and the hash. The App saves only `ticks` and
`seed` (the `gk.app` state), so a restored run continues exactly: same seed and ticks give the same hash.
`app.writeSnapshot`, `writeSnapshotAlloc`, `restore`, `restoreWith` and `hash` wrap the functions above;
`writeSnapshotAllocWith(gpa, extra)` is `writeSnapshotAlloc` with more state entries after `gk.app` (any name but `gk.app`).
`app.restore` is all or none: an image without a well-formed `gk.app` state is `BadImage`, and any failure changes
nothing. With `on_field_error = .default` only the failed fields reset, and the rest restores.

`ctx.world(W)` returns the App's World as `*W` for helpers that get only a Ctx: `W` is checked against the World's type id and a wrong type, or a Ctx with no World, panics. `Headless.context` sets it; the engine clears it in the Ctx behind a `draw` or `present` hook, which read the World const instead ([engine.md](engine.md)).

`ext: ?*const Ext` is how a host App lets a hook reach what the core cannot name, without the core naming host types:
`Ext = struct { ptr: *anyopaque, get: *const fn (ptr, id: TypeId) ?*anyopaque }`, and `ctx.get(T)` returns the object
the host registered under `typeId(T)` (a comptime-unique key), or null. A type with a `State` declaration stands for that
state (`ctx.get(Plugin)` is a `?*Plugin.State`). A plain headless run has no extension unless `Options.ext` gives one
(`.{ .ext = &ext }`), so `ctx.get` is null there unless it does; the engine host App sets it to reach its plugins and the host
context ([engine.md](engine.md)). `Options.hz` overrides the game's `config.hz`, and `app.context()` is the Ctx the
next hook call gets (a fresh value each time).

## Performance

Budgets, checked by the bench steps (the snapshot ones in ReleaseFast): `col()` within 10 percent of a hand-written SoA
loop; `rows()` at most 1 ns per entity in release (GKIT-D41); in Debug, `rowsOf` under 10 ns and `rows()` under 20 ns per entity; at
10k entities a snapshot write under 5 ms, a restore with migration under 10 ms and a hash within 1.5x of the write. Measured on a loaded 20-thread
machine (a 248-byte entity, ns per entity): `col()` equals the hand SoA loop (0.2 to 0.4), `rows()` and `rowsOf` take
0.7 to 0.9 in ReleaseFast (2.2 to 4x the vectorised column loop, inside the 1 ns budget), and 9.5 and 19.6
in Debug.

Snapshot timings (`world-bench`, same entity, median of nine runs, quiet machine under `gk-bench-lock`; the 10k row
carries the budgets, the other sizes only report):

| Entities | Bytes | Write | Restore | Restore + migration | Hash before | Hash now |
|---:|---:|---:|---:|---:|---:|---:|
| 1k | 248 KB | 0.08 ms | 0.10 ms | 0.13 to 0.18 ms | 0.44 ms | 0.09 ms |
| 10k | 2.48 MB | 0.8 ms | 1.05 ms | 1.5 to 1.8 ms | 4.43 ms | 0.85 ms |
| 100k | 24.8 MB | 8.3 ms | 15.6 ms | 21 to 23 ms | 44.8 ms | 8.2 ms |

The hash is a persisted value and did not change, only its speed (GKIT-41): about 5x faster in ReleaseFast, within 10
percent of the write, about 3 GB/s. std's `XxHash3` was the cost, not the field walk: its block loads compile to a
byte-by-byte loop in Zig 0.17.1 and run at 0.6 GB/s, so `src/world/xxh3.zig` is the same function with vector loads.

Wall clock moves with machine load; user-space instruction counts do not (GKIT-D94). Instructions per snapshot byte of
a 10k world, median of nine runs on one pinned P-core (`perf_event_open`, instructions and cycles on the `cpu_core` PMU;
1k and 100k agree to three digits):

| Build | Hash before | Hash now | Write |
|---|---:|---:|---:|
| ReleaseFast | 33.12 ins/B, 22.3 M cycles | 6.89 ins/B, 4.5 M cycles | 6.38 ins/B, 3.8 M cycles |
| Debug | 88.5 ins/B, 58.4 M cycles | 80.3 ins/B, 57.5 M cycles | 65.5 ins/B, 47.6 M cycles |

Debug runs the same scalar code either way (the vector loads only help an optimised build), so its hash gains about
10 percent; wall-clock Debug timings taken on a loaded machine are not comparable between runs.

The dense view is timed by combat-bench `world-siege` (2048 enemies, 1200 ticks, best of 7 passes, ReleaseFast,
2026-12-01): enemies in a Table cost 1.09x the plain arrays through the dense view in the columns layout and 1.12x in
the rows layout, against 1.37x (`col()` searches) and 1.65x (`rows()` searches) through the checked forms; a `List`
costs 0.95x (rows) to 1.37x (columns). In a full-scan micro sweep over 2048 rows, the nested `nextRun()` form matches
the array loop (0.55 ns per row against 0.55), `dense().next()` takes 0.68 and `rowsOf` 0.95. In Debug the dense view
still checks the version at every `next()`, so it gains less (2.06x the arrays against 2.85x for `rows()` at 480
enemies).
