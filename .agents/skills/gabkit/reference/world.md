# World: game state, snapshots and the replay hash

Read this when you design game state, add a table or a system, write saves or snapshots, rewind, compare runs by hash,
or test rules headless. Rewind itself is [workflow.md](workflow.md) and recipe 17; this file holds what the World must
be for it to work.

`gabkit.world` (module `gk_world`; doc `docs/world.md`, image format `docs/formats/world-image.md`) is the headless game
state layer: typed tables and lists with generational ids, snapshot and restore with migration, a world hash and a
headless App. No SDL, no I/O, no allocation per tick. The engine App ([game-loop.md](game-loop.md)) runs on it.

## A World

A World is a plain struct of containers and fields. Every field needs a default, so `.{}` is a valid empty World. A
large World belongs on the heap (the headless App and the engine allocate it).

A `.runtime` table must be started (and resized) with the allocator its owner frees it with: the App's. That is the
`gpa` passed to `world.App.headless`, and `engine.appOf(ctx).gpa` in an engine game; `App.deinit` releases runtime
containers with it, so another allocator leaks or frees foreign memory.

Rules code has no allocator of its own (`world.Ctx` carries none, and rules never call `appOf`), so a rules `start` cannot
start a `.runtime` table. Start it from the code that owns the App: a rules helper that takes an `Allocator`, called from
the engine game's `start` with `engine.appOf(ctx).gpa`, and in rules tests on `app.world` with the `gpa` given to
`App.headless`. Rules that must run with no client at all keep comptime capacities.

```zig
const world = gabkit.world;
pub const World = struct {
    units: world.Table(Unit, 1024) = .{},              // comptime capacity
    shots: world.List(Shot, 256) = .{},
    pets: world.TableOf(Pet, .runtime, .{}) = .{},     // runtime capacity: start(gpa, n), resize(gpa, n)
    rng: gabkit.Rng = .{},
    kills: u32 = 0,
};
```

Allowed field types: integers of 1 to 64 bits, floats, bool, enums (non-exhaustive ones too, such as a typed id
`enum(u16) { _ }`), `@Vector`, arrays, optionals, structs, tagged unions, `FixedString(n)`, packed-struct flags, table
`Id`s, `gabkit.Rng`, and containers above row level. A row may not hold a container. Slices and pointers are rejected at
comptime with the field's path (`World.units.Unit.name: []const u8`).

**Every slot of the World must be defined.** The snapshot, the hash, the live restart's size and write passes, the rewind
images and the save writer read all of the World. A fixed `[N]T` field is written and hashed in full, all N slots, so a
slot left `undefined` (0xaa in Debug) makes the hash depend on garbage, and a bool, enum or tagged union holding it is not
a legal value: Debug and ReleaseSafe panic with `gk_world: invalid tag 0xaa in union game.Row.Kind; undefined memory in the
World? ...` (`codec.invalidValue` is the check; ReleaseFast compiles it out, so there the hash silently depends on garbage).
Give the field a default that fills every slot (`cells: [64]Cell = @splat(.{})`), or use a `List` or table, which write
only live rows. The panic is a symptom: the fix is the initialisation. `docs/world.md` "A World".

The check is GabKit's one plain-data walk, `gk_foundation.plain.walk` (also behind `gk_parts`): a field without a
default is a compile error (`missing default value`), and so is any type that is not plain data. Config is not part of
the World: store its id (`stage: StageId`), never `*const Stage`.

## Table and List

| Call | Meaning |
|---|---|
| `add(value) error{CapacityExceeded}!Id` | Add a row; a freed slot is reused with a new generation |
| `remove(id) bool` | False for a stale id |
| `get(id) ?Row`, `read(id) ?T` | Field pointers, or a copy; null for a stale id |
| `idAt(index) ?Id` | Id of the live row in a slot |
| `rows()`, `rowsOf(.{ .a, .b })` | Iterate live rows: `while (it.next()) \|u\| u.hp.* -= 1;` |
| `.with(.{ .burning = true })`, `.without(...)` | Filter an iterator by the row's packed-struct `flags` |
| `it.index()`, `it.id()`, `it.removeCurrent()` | Slot and id of the row just returned, and its removal; take them from the iterator, never from a second walk |
| `dense()`, `denseOf(.{ .a, .b })` | Same rows and `Row`s as `rows()`/`rowsOf` with no per-row checks; only for loops that add and remove nothing (`removeCurrent` allowed) |
| `d.nextRun()`, `d.row(i)` | The dense view as runs of live slots: `while (d.nextRun()) \|run\| for (run.start..run.end) \|i\| { const e = d.row(i); ... }`, the fastest Table walk |
| `col(.field)` | A column slice up to the high-water mark, **free slots included** (they hold defaults); for live rows iterate `rows()` / `rowsOf` |
| `count()`, `capacity()`, `clear()`, `stats()` | Housekeeping |

`List(T, cap)` is dense with `push`, `swapRemove(index)`, `orderedRemove(index)`, `retain(ctx, keep)`, `truncate(n)`, `clear`, `len()`,
`get`, `read`, `col`, `rows`, `rowsOf`, `items()`, `mut()`. No ids; indices move on `swapRemove` (the last row fills the
gap). Its iterator has `index()` and `removeCurrent()` (the moved-in last row is visited next).

- `orderedRemove(i)` shifts later rows down (O(n) memmove); `retain(ctx, keep)` compacts in one pass, calling
  `keep(ctx, row) bool` per row in order (`row` is `*T` in the rows layout, a mutable row of field pointers in the columns
  layout; `{}` when no ctx) and returns the count removed. Both keep push order, in either layout.
- `truncate(n)` keeps the first `n` rows (no allocation): the end step of a manual compaction loop over `mut()` / `rows()`
  that writes kept rows forward. Not allowed during a `rows()` walk, like `retain`; `clear` likewise.
- `items()` / `mut()` give the live rows as `[]const T` / `[]T` (rows layout only; a compile error in the columns
  layout): `for (list.mut()) |*e| ...`. Valid until the next push, remove, `retain`, `truncate`, `clear`, `resize` or restore.
- `T` may be a tagged `union(enum)` or a `packed struct`: always stored whole (layout option ignored), `get` / `rows()` /
  `retain` hand out `*T`, `col` and `rowsOf` do not compile. Snapshots and migration work as for such a type in a field.

Choosing a container and a walk:

- No stable ids needed: `List` (the fastest container; `rowsOf` or `col` loops). Ids that survive removals: `Table`.
- Table hot sweeps that add and remove nothing (searches, per-entity updates): the dense view, the nested `nextRun()`
  form for full scans. Debug and ReleaseSafe panic if the table changes under it; release does not check, and there a
  violation skips rows or yields removed or newly added ones, so a loop that adds rows or removes rows other than the
  current one must use `rows()`/`rowsOf`.
- No iterator, checked or dense, survives `release` or a snapshot restore during its loop.
- Cleanup passes: `rowsOf(.{.hp})` or `denseOf(.{.hp})` with `it.removeCurrent()`, never `idAt` plus `remove` in a
  second walk.

- A reference to another row is its `Id`, never a pointer. Resolve it with `get(id)` each tick and treat null as
  "gone". A row cannot hold an `Id` of its own table (a comptime dependency loop); keep such a link in another table or
  list whose rows hold the ids, as `Shot.from` does in the recipe.
- A full container returns `error.CapacityExceeded`; nothing reallocates behind your back. Decide per call site: drop
  the event this tick, or fail the run.
- `rows()`/`rowsOf`: removing the current or a later row during iteration is allowed. Rows added during an iteration
  are not visited by it. The dense view allows neither, except `removeCurrent()`.
- A system is a plain function over the World (`fn move(w: *World, dt: f32) void`); `tick` calls systems in a fixed
  order.
- `world.memoryReport(&w, out)` lists each container's bytes, live rows and capacity.

## Snapshot, restore, hash

```zig
const image = try world.snapshot.writeAlloc(gpa, &w, .{ .game_build = 7 });
var report: world.RestoreReport = .{};
_ = try world.snapshot.restoreWith(gpa, image, &w, &report, .{ .max_container_bytes = 16 << 20 });
const h = world.hash(&w); // u64, XXH3-64 (seed 0); ignores capacity and layout
```

- The hash is a persisted value (golden runs, desync checks, server verification): its function does not change
  between GabKit versions, only its speed (GKIT-41: a bit-identical XXH3 with vector block loads, ~5x faster in
  ReleaseFast, about the cost of a snapshot write). Hash once per check, not per tick, on a big World.
- `world.memory.copy(gpa, &dst, &src)` copies one World of a type into another without the codec (a history image, a
  scratch World for a what-if); it allocates only when a runtime container's capacity differs.
  `world.memory.copyWhole` is the all-or-nothing form: on `OutOfMemory` `dst` is unchanged (the rewind uses it).
- `world.diff(&a, &b, skip, &out)` lists differing leaf values as paths (`units#12.hp`), at most `out.len`
  (`world.max_differences` is 32); no allocation, about one hash. Equal hashes mean no differences.

- Restore is all or nothing: it builds the restored World on the side and swaps it in only on success. On failure the
  World is untouched and `report.failedPath()` names the field. At its peak it holds the live World plus the restored
  one, not two copies at live capacity.
- The report lists `added`, `dropped`, `renamed` and `converted` paths; `report.isClean()` is true when none of them
  happened (the image matched the World exactly).
- Migration is by field name: a new field takes its default, a removed field is dropped, `pub const renamed = .{ .new =
  "old" }` renames, numbers convert when the value fits (`error.OutOfRange` otherwise), enums map by name, arrays and
  text may grow, `X` to `?X` keeps the value. Other type changes fail with `error.TypeChanged`; a damaged image is
  `error.BadImage`, never a panic. The full `world.snapshot.RestoreError`: `BadImage`, `TypeChanged`, `OutOfRange`,
  `UnknownVariant` (an enum or union tag the World no longer has), `CapacityExceeded`, `RestoreBudgetExceeded`,
  `OutOfMemory`, `UnsupportedVersion` (an image format version this build cannot read).
- Capacity is image state: every runtime container restores to exactly the capacity it was saved with, so a restored
  or rewound run fails `CapacityExceeded` where the saved one did. Call `resize` after a restore for more room. A
  container inside an optional or union that the image lacks comes out unstarted; `start` it.
- `world.snapshot.RestoreOptions` (for `restoreWith`; `restore` uses the defaults):
  - `max_container_bytes` (default 512 MiB): the budget for the container storage an image may ask for. Past it,
    `error.RestoreBudgetExceeded` and nothing changes. A mobile game sets it near its real need: a tiny damaged image
    can otherwise make a restore reserve close to the budget before it is refused.
  - `max_type_bytes` (default 1 MiB): the largest type section accepted; past it, `error.BadImage`.
  - `on_field_error` (`.fail` by default): `.default` makes a field that cannot migrate take its default and land in
    `report.reset`, instead of failing the restore (the live restart uses it).
  - `lacking` (`.start_like` by default): how what the image lacks is filled. `.start_like` is exact (a rewind, a
    save load). `.take` is the live restart: the image overwrites only what it holds, so a field new in this build
    keeps what `start` gave it (an `Rng`, a sized container). Games rarely set it; `docs/world.md` has the rules. After
    a `.take` restore, an id that `start` took into a container the image holds is stale: set such ids in a game plugin's
    `ready` hook (the game module has no `ready`), which sees the restored World.
- Same seed and same ticks give the same hash. Use it in tests, replays and desync checks.

## Saves: a file players keep

The binary snapshot above is for one build (rewind, replay, dev tools, tests). A save file players keep is the World's
**saved view** as the `world` module of a `gabkit.save` document: JSON matched by name, so it survives new builds.
Recipe 16 has the complete flow; the calls:

- Mark the World: `pub const save = .{ .battle, .units };` (or `.all`; a name that is not a field, a World without `save`,
  and a saved id whose table is not saved are compile errors). `save_skip = .{.path_cache}` on a nested type leaves a
  field out. Derived state stays out and is rebuilt after a load.
- `const RunSave = gabkit.save.WorldModule(World, .{ .version = 1 });` then `doc.putApp(RunSave, ctx)` (the World and the
  App clock `gk.app`: ticks and seed) or `doc.putWorld(RunSave, &world)`; `try doc.applyApp(RunSave, ctx, &report, .{})`
  in the game's `start` or on a headless App, `applyWorld(RunSave, gpa, &world, &report, .{})` for the World alone. Loads
  are all or nothing and `report.failedPath()` names the field.
- Numbers in a custom migration step are `.number_string`: use `gabkit.save.intOf(T, v)`, `floatOf(T, v)` and
  `setNumber(arena, slot, x)`, never `value == .integer` (recipe 16). Module data nests at most 61 levels (`Doc.max_depth` is 64
  with the envelope's three); `put` and `putText` return `PutError`.
- Bump `version` when the saved shape changes and commit `RunSave.lockEntry()` in the shape lock. Docs: `docs/world.md`
  "Saves", `docs/formats/world-save.md`, `docs/formats/save.md`.

## Rewind: what the World owes it

A dev build of an engine game keeps a rewind history (workflow.md, recipe 17): a ring of World images and a log of ticks,
frames, events and World edits. For a replay to repeat the run, everything that decides the next tick must be in the World
or come from `ctx` (`ctx.rng`, `ctx.dt`); `gk-ctl history verify` checks it. Also: every World slot is defined (above);
a tunable that lives in the World is a plain field; there is no `rewound` hook, so state derived from the World is
rebuilt by you, not rewound; and a dev-tools write to the World is undone while in history.

## Paths: read and write a World by text

`gabkit.world.path` addresses a World by field path: `battle.wave`, `units#12.hp`, `units#12@3.flags.burning` (`@3`
checks the generation), `grid[4].cost`. `get`, `set`, `find`, `spawn`, `despawn`, `count`, `list` take the World, a path
and a `Diag` that names what went wrong. `set` converts like migration: out of range is an error, never a clamp; enums
and flag bits by name. `find units where hp < 20 and flags.burning` supports `and`, `< <= == != >= >` and bare bools,
and returns at most 100 ids. In an engine game the same grammar is live: `gk-ctl world get|set|find|spawn|despawn|count|
list|snapshot save|load NAME|hash`, script steps `.{ .wait_until = .{ .world = .{ .path = "battle.wave", .op = .ge,
.value = 3 } } }` and `.{ .expect = .{ .query = "boss_alive" } }` (register it: `try engine.worldQuery(ctx, world,
"boss_alive", fn)` in `start`; `fn (*const World, Arg) bool` takes an enum, integer, bool or `[]const u8` argument:
`.query = .{ .name = "rune_ready", .arg = .fire }`), console `get`/`set`/`spawn`/`despawn`, and the World window. Writes land at a frame
boundary; over the agent they exist only with agent control (dev builds) and are refused with `wrong_state` while a
hook failure is held. Full reference: `docs/world.md` "Paths".

## Headless App

```zig
var app = try world.App.headless(gpa, .{ .seed = 42 }, Game); // Game has World, start, tick, optional config
defer app.deinit();
try app.tick(600);
const h = app.hash();
const image = try app.writeSnapshotAlloc(gpa);
```

`app.restore(image, &report)` and `app.restoreWith(image, &report, options)` restore World, seed and tick count, so a
restored run continues exactly. `world.Ctx` gives `seed`, `ticks`, `hz`, `dt`, `time`, `alpha` and `frame_dt` (both 0
headless), `rng(.name)` and `get(T)` (null in a plain headless run unless `Options.ext` gives an extension).
`rng(.name)` returns a fresh `Rng` by value; store it in the World so it is part of the snapshot and hash.

Checks in GabKit: `zig build test-world`, `zig build world-bench`.
