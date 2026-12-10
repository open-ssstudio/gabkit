# Code conventions for games on GabKit

Read this before you write or review game code on GabKit: state, systems, randomness, time, allocation, errors, build
files, or deciding where a piece of code goes. Each rule is one line, then why, then where it comes from. "GabKit
`AGENTS.md`" is the GabKit repo's own rule file; the others are under its `docs/`. Mistakes that broke these rules in
real games are in [pitfalls.md](pitfalls.md).

## The rules

| # | Rule | Why | Source |
|---|---|---|---|
| 1 | **World types are plain data**: no pointers, slices or allocators; a default on every field | Snapshot, restore, rewind, the hash and migration walk the bytes; a pointer cannot be saved or compared, and `.{}` must be a valid empty World | `world.md` "A World"; `gk_foundation.plain.walk` (`src/foundation/plain.zig`) rejects them at comptime |
| 2 | **Refer by id, never by pointer**: rows by table `Id`, config (stages, items) by its id, looked up when needed | A pointer into the World or into config dangles after a restore and is not plain data; a stale `Id` returns null instead | `world.md` "Table" (`get(id) ?Row`, generations) |
| 3 | **Replay games: randomness is `gabkit.Rng` seeded by the engine**: `ctx.rng(.name)` in `start`, stored in the World. Never `std.Random`, OS entropy or the time | Draw order is part of the replay and server-verification contract; a seed from `--gk-seed` or the script makes scripts, shots and bug reports repeat | `architecture.md` §4; GabKit `AGENTS.md` "Rules"; `engine.md` "The game module" (seed rules) |
| 4 | **Replay games: rules use `ctx.dt`; presentation uses `ctx.frame_dt` / `Frame.dt`.** Never `SDL_GetTicksNS` or a wall clock in logic | `dt` is the fixed step, so replays and rewinds stay deterministic; `frame_dt` respects pause, fixed step and suspend, an SDL clock does not | `engine.md` "Frame" (`f.dt`); `world.md` "Headless App" (`Ctx`); `architecture.md` §4 |
| 5 | **Meta code that needs real time takes `now` as an argument** from the client | The sim never reads a clock, the filesystem or an `Io`, so headless tests and the server can run it | `architecture.md` §4 and §5 |
| 6 | **Zero allocations per tick and per frame** once warm: allocate at load or on a rare event, reserve capacity then, use fixed lists (sized never to fill) for per-tick events | Allocation in a frame is a stall on a phone and hides growth bugs; the profiler flags it (`alloc_violation`) | GabKit `AGENTS.md` "Rules"; `host.md` "Frame profiler" (Memory); `engine.md` "Default plugins" (`allocs == 0`) |
| 7 | **Prove zero allocation**: a script budget `.metric = "allocs", .op = .eq, .value = 0`, a `--check` run (as `cd host && zig build horde -- --check` does), or a rules test on a failing allocator | A claim without a counter is a guess; exceptions (third-party code, zero that costs a lot of CPU) are listed with their reason | GabKit `AGENTS.md` "Rules"; `host.md` "Frame profiler" (budgets) |
| 8 | **Allocate through the host's game allocator**: `engine.appOf(ctx).gpa` in an engine game, `ctx.gpa` on `host.app.Context` with callbacks, an `Allocator` parameter in rules code. Never `std.heap.page_allocator` or `process.gpa` in game logic | It is the profiler's counting allocator, so budgets see the allocation; global allocators hide it. `engine.Ctx` has no `gpa`, and `appOf` panics in a plain `gabkit.world.App.headless` run, so rules never call it | `host.md` "Frame profiler" ("Use `ctx.gpa` for game-owned allocations"); `host/src/engine/app.zig` (`App.gpa`, `appOf`) |
| 9 | **Expected outcomes are error unions and optionals**, not panics or `catch unreachable`; assertions check internal invariants only | Data, files, tunables and players can make any of them fail; a panic kills a phone session and release correctness cannot depend on asserts | GabKit `AGENTS.md` "Rules" ("Expected failures are error returns") |
| 10 | **Rules modules import only `std` and `gabkit`**, never `gk_host`, SDL or a platform SDK; client code owns presentation | Keeps `zig build test` headless and lets the server link the same rules | `architecture.md` §2 and §4 ("The same code verifies on the server") |
| 11 | **`zig build test` proves the headless closure only** | It runs no GPU, driver, device or frame-rate path; those need a script with `--gk-headless`, shots and a device run | `architecture.md` §8 and §10 |
| 12 | **No local copies of GabKit features**: change GabKit (in a GabKit worktree, per its `AGENTS.md`) and consume it | A copy forks the engine, misses fixes and splits types; GabKit is plugin-first, so customise through plugins, replaced defaults, materials and hooks | GabKit `AGENTS.md` "Rules" ("Game rules never live here", the reverse holds too); `engine.md` "Plugins" (`app.replace`) |
| 13 | **Build settings live in `build.zig`**: `host.addGame` gives the dev and release profiles; never vary `-Doptimize`, `-D` options or env per command | Agents and the reviewer share one build cache; a changed setting rebuilds every dependency | `dev-loop.md` "Profiles"; GabKit `AGENTS.md` "Build and verify" |
| 14 | **Run every `zig build` of a GabKit consumer through the project's build gate**, if it has one; the `zig build dev` watcher is the exception (long-running, never gated) | Parallel agents building GabKit's C dependencies can exhaust memory; the gate caps each build | The game's own `AGENTS.md` (GabKit's docs define no build gate; GabKit `AGENTS.md` "Build and verify" names the watcher as the exception) |
| 15 | **Compile-check with `.gk-dev/gk-dev wait FILE...`**, never a status older than your edit | Only a build that started after your save read it | `dev-loop.md` "The agent rule" |
| 16 | **When bumping GabKit, read every `docs/migrations/<version>.md` between your pin and the target** and run each section's `grep` over the game | Breaking changes ship without compatibility adapters: an unmigrated call stops compiling or fails at run time | `migrations/` (each file's intro) |
| 17 | **Data lives in files**: content in `.zon`, screens in `.ui.zon`, strings through `gk_loc`, art through the bake; never edit generated output | Agents read and diff text; generated files are rebuilt from their source | `architecture.md` §10 ("Data is text; art stays art") |
| 18 | **Every persisted format carries a version**; a layout change bumps it with a migration | Saves outlive builds | GabKit `AGENTS.md` "Rules" ("Formats are versioned") |
| 19 | **A passing build or test is not a visual check**: render and read the PNG | Most visual regressions compile | `architecture.md` §10 ("Every visual feature has a shot command") |
| 20 | **Show a CPU change in instruction counts**, per item, median of several runs; time wall-clock only on a quiet machine under the project's bench lock | Wall time moves with load and other builds; user-space instructions do not (GKIT-D94). A claim without a counter or a stated load is a guess | [performance.md](performance.md) "Compare two builds"; `docs/world.md` "Performance"; `host/src/hw_counters.zig` |
| 21 | **World-derived state and ids into restored containers are built in a plugin's `ready` hook**, never in `start` | A live restart runs `start` first and then restores the image over the World, so a table id or slice taken in `start` can name another row afterwards | `engine.md` "Live restart"; `dev-loop.md` "Live restart with state"; `world.md` `RestoreOptions.lacking` |
| 22 | **Every slot of the World is defined**: a default on every field, `@splat(.{})` on a fixed array, never `undefined` | The codec reads and hashes all N slots of a `[N]T`; an undefined bool, enum or union is not a legal value and panics in Debug and ReleaseSafe (`invalid tag 0xaa ...`), and in release the hash silently depends on garbage | `world.md` "A World"; `docs/world.md` "A World" (`codec.invalidValue`) |
| 23 | **Register the cheats and tunables of every mechanic in the change that adds it**: commands for give, set level, skip time, spawn, win and lose; tunables for god mode and multipliers. A command writes the World itself and the switches are World fields, so the rewind history cuts and replays the cheat | A mechanic nobody can reach in seconds is not play-tested, and the owner judges feel by playing it | `docs/devtools.md` "Cheats for play-testing"; [recipes.md](recipes.md) recipe 19 |

Where each rule bites: rules 1 to 5, 8, 10 and 22 shape the rules modules; 6 and 7 every per-frame path; 12 to 16 the build and
the GabKit dependency; 17 and 18 data; 11, 19 and 20 how you prove a change. When a rule has to bend, write the reason
next to the code that bends it.

## Layering

```text
client  ->  sessions  ->  meta  ->  logic  ->  GabKit core (gabkit)
  |
  +-> gk_host (SDL, GPU, UI, audio, agent, dev tools, engine)
```

- `logic` (the simulation), `meta` (progression, economy) and `sessions` (runs, attempts), or the game's names for
  them, import `std` and `gabkit` only.
- Rules never call presentation. Presentation reads rules state and drains rules events (a fixed-size list the rules
  write each tick).
- The test step contains rules modules only. Client tests (an `engine.headless` run, shader checks) get their own step.
- A module that projects rules state for drawing (camera maths, screen positions) belongs to the client; if it imports
  `gk_host` (even for `host.scene3d`), it is not a rules module.

## Determinism details

Rules 3 and 4 and this section bind a *replay game*: one that replays, rewinds, verifies results on a server or keeps
golden runs. A game that does none of these may use any random generator and run rules on frame time; what it gives up
is `--gk-record` replays, rewind, deterministic script and shot goldens, and server verification. Live restart and
snapshots still work, because they copy state rather than recompute it. Decide once per game and write it in the game's
technical doc.

- Derive independent streams by name (`ctx.rng(.loot)`, `ctx.rng(.combat)`) or with `rng.fork()`. A loaded save or
  replay keeps its stored RNG state.
- No unordered hash map iteration in rules: `std.ArrayHashMap` (insertion-ordered) or sorted keys.
- Rewind and replay (recipe 17) hold a game to the same rule: everything that decides the next tick is in the World or comes
  from `ctx`. A global, the wall clock or a platform random makes `gk-ctl history verify` fail. State derived from the
  World (an index, UI motions) is not rewound (there is no `rewound` hook) and a World tunable must be a plain World field.
- Floats stay strict: never `@setFloatMode(.optimized)` in sim code. Use `gabkit.dmath` for sin, cos and pow in
  anything a replay or the server checks.
- Cosmetic randomness on the client (debris, sparks) may use its own `gabkit.Rng` seeded from the tick and an entity
  id. It never feeds back into rules.

## Allocation details

- Per-tick event lists (damage numbers, hits, sounds) are `world.List(T, cap)` or fixed rings. An `ArrayList` that
  grows inside a tick allocates per tick, and grows without bound if nothing drains it.
- UI text and lists: `reserveText` / `reserve` at load, then sets do not allocate.
- Rules functions that allocate take an `Allocator` parameter; they never pick a global one.
- Zero allocator calls per frame; a scratch or frame arena reset each frame counts as zero.
- A fixed cap is fine only when sized so it is never reached in practice (GKIT-D101). Never pick a small cap a game can hit;
  reserving KB to MB of RAM up front is acceptable on a modern device.
- Growth on a rare event (attach, load, opening a screen or level) is fine when the trade-off is good.
- Allocation inside third-party code is not counted against a dependency. Any other exception gets a comment with the reason.

## Errors

- A stale id is `null`; a full table is `error.CapacityExceeded`. Decide per call site: drop the event, or fail.
- External failures (file, network, input, a bad tunable value) are errors; catch them where you can recover or add
  context, otherwise return them.
- No `catch unreachable` on calls whose failure depends on data: audio voices with tuned volume, `bufPrint` into a
  short buffer, table adds. Clamp, drop and log once, or return the error.
- Engine hook errors pause the run under `--gk-listen`; that is a debugging aid, not error handling.

## Naming and file layout

- Zig style: `snake_case` file names (a file that is one struct is `TitleCase.zig`), `camelCase` functions,
  `TitleCase` types, `snake_case` fields, variables and constants.
- One module per directory: `src/logic/root.zig` exposes the module's public names; files beside it are internal.
- Name tick systems after what they do (`move`, `resolveHits`) and call them in a fixed, visible order from `tick`.
- Keep a value in one place: the tick rate is the rules' `hz`, and the client's `config.hz` reads it from there.
- Generated files (UI bindings, asset ids, packs, compiled shaders) are build outputs in the cache, not committed
  sources. Compiled material shaders are the one exception (`-Dregenerate-materials=true`).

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
| Saves | World state | `gabkit.world.snapshot`, `gabkit.save` | rules |

## GabKit or game

| It is | It lives in |
|---|---|
| Game rules, schemas, balance, content, screens, strings | the game |
| Reusable by a second game: a container, a format, a UI feature, a host piece, a fix | GabKit, changed in the GabKit repo |
| Rendering, audio, input, platform SDK glue | the GabKit host |

- Never vendor, copy or fork GabKit code into the game, and never reach into its internal files from the game's build
  (`dep.path("src/...")`). A GabKit gap you work around in the game is a GabKit task: note it at the workaround.
- Never touch GabKit's private state (`gpu.Guard` flags, module-level globals). If you need it, the API is missing.
- A game-side module that proves useful is promoted to GabKit later.
