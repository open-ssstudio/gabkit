# World: game state, snapshots and the replay hash

Read this when you design game state, add a table or a system, write saves or snapshots, compare runs by hash, or
test rules headless.

<!-- pending: e1-world -->
`gabkit.world` (module `gk_world`; doc `docs/world.md`, image format `docs/formats/world-image.md`) is the headless game
state layer: typed tables and lists with generational ids, snapshot and restore with migration, a world hash and a
headless App. No SDL, no I/O, no allocation per tick.

Until it is merged, keep state in plain structs and fixed arrays with the same rules (plain data, ids not pointers,
`gabkit.Rng` in the state), and save with `gabkit.save`.

## A World

A World is a plain struct of containers and fields. Every field needs a default, so `.{}` is a valid empty World. A
large World belongs on the heap (the headless App allocates it).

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

Allowed field types: integers of 1 to 64 bits, floats, bool, enums, `@Vector`, arrays, optionals, structs, tagged
unions, `FixedString(n)`, packed-struct flags, table `Id`s, `gabkit.Rng`, and containers above row level. A row may not
hold a container. Slices and pointers are rejected at comptime with the field's path.

## Table and List

| Call | Meaning |
|---|---|
| `add(value) error{CapacityExceeded}!Id` | Add a row; a freed slot is reused with a new generation |
| `remove(id) bool` | False for a stale id |
| `get(id) ?Row`, `read(id) ?T` | Field pointers, or a copy; null for a stale id |
| `idAt(index) ?Id` | Id of the live row in a slot |
| `rows()`, `rowsOf(.{ .a, .b })` | Iterate live rows: `while (it.next()) \|u\| u.hp.* -= 1;` |
| `.with(.{ .burning = true })`, `.without(...)` | Filter an iterator by the row's packed-struct `flags` |
| `col(.field)` | A whole column as a slice (columns layout, the default) |
| `count()`, `capacity()`, `clear()`, `stats()` | Housekeeping |

`List(T, cap)` is dense with `push`, `swapRemove(index)`, `clear`, `len()`, `get`, `read`, `col`, `rows`, `rowsOf`. No
ids; indices move on `swapRemove`.

- A reference to another row is its `Id`, never a pointer. Resolve it with `get(id)` each tick and treat null as
  "gone". A row cannot hold an `Id` of its own table (a comptime dependency loop); keep such a link in another table or
  list whose rows hold the ids, as `Shot.from` does in the recipe.
- A full container returns `error.CapacityExceeded`; nothing reallocates behind your back. Decide per call site: drop
  the event this tick, or fail the run.
- Removing the current row during iteration is allowed. Rows added during an iteration are not visited by it.
- A system is a plain function over the World (`fn move(w: *World, dt: f32) void`); `tick` calls systems in a fixed
  order.

## Snapshot, restore, hash

```zig
const image = try world.snapshot.writeAlloc(gpa, &w, .{ .game_build = 7 });
var report: world.RestoreReport = .{};
_ = try world.snapshot.restore(gpa, image, &w, &report);
const h = world.hash(&w); // u64; ignores capacity and layout
```

- Restore is all or nothing; on failure the World is untouched and `report.failedPath()` names the field.
- Migration is by field name: a new field takes its default, a removed field is dropped, `pub const renamed = .{ .new =
  "old" }` renames, numbers convert when they fit. Other type changes fail with `error.TypeChanged`.
- Capacity is image state: a runtime container restores to the saved capacity (or the live one when larger).
  `world.snapshot.restoreWith(gpa, image, &w, &report, .{ .max_container_bytes = n })` caps what an image may allocate
  (default 512 MiB); past it, `error.RestoreBudgetExceeded`.
- Same seed and same ticks give the same hash. Use it in tests, replays and desync checks.

## Headless App

```zig
var app = try world.App.headless(gpa, .{ .seed = 42 }, Game); // Game has World, start, tick, optional config
defer app.deinit();
try app.tick(600);
const h = app.hash();
const image = try app.writeSnapshotAlloc(gpa);
```

`app.restore(image, &report)` restores World, seed and tick count, so a restored run continues exactly.
`world.Ctx` gives `seed`, `ticks`, `hz`, `dt`, `time`, `rng(.name)` and `get(T)`. `rng(.name)` returns a fresh `Rng` by
value; store it in the World so it is part of the snapshot and hash.

Checks in GabKit: `zig build test-world`, `zig build world-bench`.
<!-- /pending -->
