# Code conventions on GabKit

Read this before you design a module, add state, write a system, handle an error, add a file format or decide where a
piece of code goes. The rules come from `docs/architecture.md` and from the review history of GabKit and its games.

## Layering

```text
client  ->  sessions  ->  meta  ->  logic  ->  GabKit core (gabkit)
  |
  +-> gk_host (SDL, GPU, UI, audio, agent, dev tools)
```

- `logic` (the simulation), `meta` (progression, economy) and `sessions` (runs, attempts) import `std` and `gabkit`
  only. Never `gk_host`, `gk_ui`, SDL or a platform SDK.
- `client` owns presentation: drawing, UI screens, audio, input mapping, dev tools.
- Rules never call presentation. Presentation reads rules state and drains rules events (a fixed-size list the rules
  write each tick).
- The test step contains rules modules only, so `zig build test` builds no SDL and runs anywhere. Put client tests (a
  headless engine run, shader checks) in their own step.
- A module that projects rules state for drawing (camera maths, screen positions) belongs to the client. If it imports
  `gk_host` (even for `host.scene3d`), it is not a rules module.

## Determinism

- Randomness: `gabkit.Rng` only. Store each stream in the state (`world.rng`, `battle.rng`), so saves, snapshots and the
  hash carry it. Derive streams by name (`ctx.rng(.loot)` with the engine) or with `rng.fork()`.
- Seeds: a new run takes the seed from, in order, the game's own replay or save, `ctx.agent_seed` (`--gk-seed`, the
  script `.seed`), then entropy. Never ignore `ctx.agent_seed`: scripts and shots stop repeating.
- Time: rules read `dt` and the tick count only. No wall clock, no filesystem, no `std.Io` in the sim. Meta code that
  needs real time (offline earnings, daily resets) takes `now` as an argument from the client.
- Iteration order: no unordered hash map iteration in rules. Use `std.ArrayHashMap` (insertion-ordered) or sorted
  keys.
- Floats stay strict: never `@setFloatMode(.optimized)` in sim code. Use `gabkit.dmath` for sin, cos and pow in
  anything a replay or the server checks.
- Cosmetic randomness on the client (debris, sparks) may use its own `gabkit.Rng` seeded from the tick and an entity
  id. It never feeds back into rules.

## State is plain data

- No pointers, slices or allocator-owned memory in saved, hashed or snapshotted state. Store ids, indices and
  `FixedString(n)`.
- Config (content tables) is read-only data looked up by id. A battle keeps the stage id, not `*const Stage`.
- A borrowed pointer that lives only inside one tick is a function argument, not a field.
- Prefer World tables (pending `e1-world`) over hand-written arrays for entity sets: ids with generations, snapshot,
  hash and migration come with them.

## Allocation

- Zero allocations per tick and per frame once warm. Allocate at load, at run start and on state changes (opening a
  screen, entering a stage), and reserve capacity then: `reserveText`, `ensureTotalCapacity`, fixed lists.
- Event lists that a tick fills (damage numbers, hits, sounds) are fixed-capacity rings or `List(T, cap)`. An
  `ArrayList` that grows inside a tick is an allocation per tick.
- Allocate through `ctx.gpa`, the allocator the host gives. It is the profiler's counting allocator, so the per-frame
  `allocs` budget sees it. `process.gpa`, `page_allocator` and `c_allocator` hide allocations from the profiler.
- Rules functions that allocate take an `Allocator` parameter; they never pick a global one.
- Exceptions are third-party code and cases where zero costs a lot of CPU; list each with its reason in a comment.
- Prove it: a script step `.{ .expect = .{ .budget = .{ .metric = "allocs", .op = .eq, .value = 0, .frames = 60 } } }`,
  `gk-ctl expect allocs '<=' 0`, or a rules test that runs warm ticks with `std.testing.failing_allocator`.

## Errors and assertions

- Expected outcomes are error unions and optionals: a stale id is `null`, a full table is `error.CapacityExceeded`.
- External failures (file, network, input, a bad tunable value) are errors; catch them where you can recover or add
  context, otherwise return them.
- `std.debug.assert` checks internal invariants and preconditions. Release correctness must not depend on it.
- No `catch unreachable` on calls whose failure depends on data: audio voices with tuned volume, `bufPrint` into a
  short buffer, table adds. Clamp the value, drop the event and log once, or return the error.
- Hook errors in the engine App pause the run under `--gk-listen`; that is a debugging aid, not error handling.

## Naming and file layout

- Zig style: `snake_case` file names (a file that is one struct is `TitleCase.zig`), `camelCase` functions
  (`fn applyDamage`), `TitleCase` types, `snake_case` fields, variables and constants.
- One module per directory: `src/logic/root.zig` exposes the module's public names; files beside it are internal.
- Name tick systems after what they do (`move`, `resolveHits`), and call them in a fixed, visible order from `tick`.
- Keep a value in one place: the tick rate is the rules' `hz`, and the client reads it from there.
- Generated files (UI bindings, asset ids, packs, compiled shaders, baked content) are build outputs in the cache, not
  committed sources. If a generator must write into the tree, mark the file generated in its header and never edit it.

## Data formats

| Data | Source | Built by | Read by |
|---|---|---|---|
| Content, balance | `.zon` | `@import` at comptime, or `gabkit.config` blobs | rules |
| Screens | `.ui.zon` | `host.gabkit_ui_build.addUiBake` | `ui.Project`, typed bindings |
| Strings | Lokate's GabKit export | `host.gabkit_build.addLocCatalog` | `gk_loc` |
| Art, audio, meshes | files in the asset root, `.import.zon` sidecars | `host.gabkit_build.addAssets` | `host.asset_pack`, typed ids |
| Sprite animation | PNG frames or sheets, `.anim.zon` | `host.gabkit_build.addSpriteSet` | the set module |
| Particles | `.zon` effects | `@import` with `particles.Effect` | `gabkit.particles` |
| Custom shaders | `.frag` | `host.addMaterialShader` | `gpu.Drawer.registerMaterial` |
| Saves | game state | `gabkit.save`, World snapshots | rules |

Every persisted format carries a version. Changing a format is a versioned change with a migration.

## GabKit or game

| It is | It lives in |
|---|---|
| Game rules, schemas, balance, content, screens, strings | the game |
| Reusable by a second game: a container, a format, a UI feature, a host piece, a fix | GabKit, changed in the GabKit repo |
| Rendering, audio, input, platform SDK glue | the GabKit host |

- Need something GabKit lacks? Make the change in GabKit (a worktree of the GabKit repo, per its `AGENTS.md`), then
  consume it. Never vendor, copy or fork GabKit code into the game, and never reach into its internal files from the
  game's build (`host.path("src/...")`).
- GabKit is plugin-first: the core offers extension APIs and defaults, and a game customises through them (a plugin, a
  replaced default, a material, a hook). A game-side module that proves useful is promoted to GabKit later.
- A GabKit gap you work around in the game is a GabKit task: note it where the workaround is and report it.
- Never touch GabKit's private state (`gpu.Guard` flags, module-level globals) from the game. If you need it, the API is
  missing.
