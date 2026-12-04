# Common pitfalls

Read this before a review of game code on GabKit, or when something works but feels wrong. Each entry is a mistake
seen in games built on GabKit, and the right way. The rules behind them are in [conventions.md](conventions.md).

## The ones seen most

| Mistake | Why it hurts | Right way |
|---|---|---|
| Seeding a run from OS entropy (`std.crypto.random`, `process.io.random`, the time) and ignoring the engine seed | Scripts, shots and bug reports stop repeating; replays cannot be checked | `ctx.rng(.name)` from the engine's seed (`--gk-seed`, the script `.seed`); with host callbacks, `ctx.agent_seed orelse <entropy>` for a new run only. A loaded save keeps its stored RNG |
| `std.process` `gpa` or `std.heap.page_allocator` (or `c_allocator`) for game data | The profiler cannot see the allocation, so per-frame growth passes every `allocs` budget | `engine.appOf(ctx).gpa` (engine; `engine.Ctx` has no `gpa`), `ctx.gpa` (host callbacks), or an `Allocator` parameter in rules |
| `page_allocator` inside rules code | A hidden global allocator in the sim; every call is a syscall-sized page | Take an `Allocator` parameter; allocate at load |
| Presentation `dt` from `SDL_GetTicksNS` | Ignores pause, `gk-ctl speed`, fixed step and suspend; shots stop repeating | `ctx.frame_dt` or `Frame.dt` (engine); `ctx.frame_dt` on `host.app.Context` |
| Feeding a real-time `dt` into rules | Replays, rewinds and the hash diverge | Rules use `ctx.dt`, the fixed step |
| A local copy of a GabKit feature (a tuning catalog, a script runner, a private `--seed` / `--shot` flag and offscreen loop, a hand-built shader pipeline) | It forks the engine, misses fixes and drifts from the agent tools | Use the GabKit feature (`host.tune`, `--gk-script`, `--gk-seed`, `host.addMaterialShader`); if it lacks something, change GabKit |
| An `ArrayList` of per-tick events (damage numbers, hits) that grows with `append` every frame | An allocation per frame and, if nothing drains it, unbounded growth | `world.List(T, cap)` or a fixed ring sized at load; drop or merge when full |
| `stage: *const Stage` or a slice of config held in battle or World state | Not plain data: it cannot be saved, hashed or restored, and dangles after a reload | Store the stage id and look the config up when needed |
| A borrowed pointer field that is valid "only inside step" | The same, and easy to read after it dies | Pass it as an argument to the systems that need it |
| No `AGENTS.md` in the game repo (or no `CLAUDE.md` that imports it) | Agents in the game repo never see the GabKit rules, the build gate or this skill | Add `AGENTS.md` with the game's rules and build commands, and a one-line `CLAUDE.md`: `@AGENTS.md` |

## Determinism

| Mistake | Right way |
|---|---|
| `std.Random` anywhere in rules | `gabkit.Rng`, state stored in the World |
| Reading the wall clock in meta code | The client passes `now` in |
| Iterating a `std.AutoHashMap` in rules | `std.ArrayHashMap` or sorted keys |
| A `ctx.rng(.name)` call per tick | Call it once in `start` and keep the `Rng` in the World; each call restarts the stream |
| An eased camera (or any smoothed presentation value) left easing after a fast-forward or a seek | Snap it to its target when drawing begins, or the first drawn frames show the ease catching up |
| Advancing presentation clocks (animation time) on a script's frame 0 | Frame 0 is a warm-up frame; skip the advance there, or every later frame is shifted by one |
| Counting ticks by counting frames | A frame is not a tick: a frame can run no tick (for example a pick or input step that takes none). Count ticks in the tick |
| Reading `host.power.status()` (thermal, battery, headroom) in `tick` or storing it in the World | It is device state: read it in `frame` or `draw` and change only presentation (quality, particle counts, the frame cap); a replay or rewind would diverge |

## Allocation

| Mistake | Right way |
|---|---|
| Setting UI text without capacity | `reserveText` at load, then `set(.text, ...)` per frame does not allocate |
| Rules that pick a global allocator | Take an `Allocator` parameter |
| A list of frame commands rebuilt into new memory each frame | Storage you own and reuse; the engine `Frame` lists are fixed capacity |

## State

| Mistake | Right way |
|---|---|
| A hand-written structural hash with a skip list | World tables and `gabkit.world.hash` |
| A World field without a default | Every field needs one; the comptime check names it (`missing default value`) |
| A fixed `[N]T` World array whose slots past the game's length are `undefined` (or `= undefined` on a table-sized buffer) | The codec writes and hashes all N slots: the hash depends on garbage, and in Debug and ReleaseSafe a bool, enum or union slot panics with `invalid tag 0xaa ... undefined memory in the World?`. Give the field a default that fills every slot (`= @splat(.{})`), or use a `List` or table |
| A custom save migration step that tests `value == .integer` or `.float` | A loaded save holds every number as `.number_string`, so the test never matches, compiles fine, and the save is quarantined. Read with `gabkit.save.intOf(T, v)` / `floatOf(T, v)`, write with `setNumber(arena, slot, x)` |
| `applyApp` (or `Ctx.setClock`) from a hook other than `start` | It panics: another hook's Ctx is a copy the App drops. Load in `start`, or on the App, or pass `.clock = false` to load the World alone |
| Duplicating a constant (the tick rate) in client and rules | One owner; the client reads it from the rules |
| Restoring an untrusted save with the default 512 MiB budget on a phone | `restoreWith(..., .{ .max_container_bytes = <a few times the real need> })` |
| A live-restart World field that holds an id `start` took (a new `hero: Id` set from `add` in `start`) | After the restore the field keeps `start`'s id, but the table holds the image's rows: the id can name another entity or none | Set ids into restored containers in a plugin's `ready` hook, which sees the restored World |

## Build and dependencies

| Mistake | Right way |
|---|---|
| A second `b.dependency("gabkit", .{ .mesh = true, ... })` next to the host's, then patching `import_table` | Take modules from the host's builder (`dep.builder.dependency("gabkit", ...)` with the host's arguments); add a missing option to GabKit |
| Importing `gk_scene3d` from one instance and `host.scene3d` from another | One source per module: `host.scene3d` |
| Building `gk-ctl` from GabKit's internal files in the game's `build.zig` | `host.addGame` gives `zig build gk-ctl -- ARGS` and `zig build gk-ctl-bin` |
| Branching on the exit code of `zig build gk-ctl -- ...` | It maps every failure to 1; run `zig-out/bin/gk-ctl` (from `gk-ctl-bin`): 2 failed step or expect, 3 no game |
| The test step includes a module that imports `gk_host` | `zig build test` holds rules only; client tests get their own step |
| A test step that depends on a bake that writes into `src/` | Generate into the build cache (`addWriteFiles`, a run step output) |
| Varying `-Doptimize` or feature flags per command | `host.addGame` profiles; one shared cache |
| Calling `b.option` or `b.step` inside `addGame`'s `create_game` | Declare options in `build()` before `addGame` and keep them in a file-level `var` (it is called twice; a second `b.option` panics) |
| Two `addAssets` calls with one cache name and different source, packs, `ui_bake` or baker | Build error (`... used in this build by a call with different settings`): pass a distinct `.cache_name`. The same call per profile in `create_game` is fine: it shares one bake. An explicit `.ui_bake` or `.baker` must be the same path in both profiles: build it once in `build()` and keep it in a file-level `var` |
| `-Deffekseer` or `-Dprofiler` on the command line, or a second host dependency for them | `addGame`'s `.host = .{ .effekseer = true, .profiler = true }` |
| A step added after `addGame` that reads a dev-build input without `dependOn(game.marker)` | Add the dependency, or `gk-dev wait` can pair your edit with an older build |
| Release assets installed only by the default install step | Also `game.release_step.dependOn(...)`, so `zig build release` into a clean prefix runs |
| Running `zig build` outside the project's build gate | Use the gate for every build; only the `zig build dev` watcher runs outside it |

## Generated files and shaders

| Mistake | Right way |
|---|---|
| Editing generated bindings, packs, generated `.ui.zon` or compiled shaders | Change the source or spec and rebuild |
| Shaders compiled by a hand script with env vars, `.spv` committed by hand | `host.addMaterialShader`: ABI checked, live reload works |
| Writing generated Zig into `src/` with a side-effect step | Generate into the build cache |

## Errors

| Mistake | Right way |
|---|---|
| `mixer.play(...) catch unreachable` | It fails `error.InvalidVoice` for a NaN or infinite volume, pitch or pan, or a pitch <= 0 (finite volume and pan are clamped), and `error.UnknownClip` for a bad clip id: check tuned values, drop the sound and log once |
| `bufPrint(...) catch unreachable` into a small buffer | Size the buffer for the worst case, or handle `error.NoSpaceLeft` |
| `if (!list.add(x)) unreachable` after a capacity check elsewhere | Handle `error.CapacityExceeded` where the add happens |
| Writing to 3D instance or billboard lists without a capacity check | Check capacity; drop or merge extras |
| Matching removed error names (`error.BadMagic`, `error.UnsupportedVersion`) from the loaders `docs/migrations/0.1.0.md` section 3 lists (loc, store, anim sets, `gk_assets` packs, mesh, GKAN, VAT, texture header, agent discovery) | `error.CorruptData`, `error.VersionMismatch` there. World snapshots keep their own set (`error.BadImage`, `error.UnsupportedVersion`, ...); `ui/` too |

## Engine internals

| Mistake | Right way |
|---|---|
| Setting `gpu.Guard` flags or other host globals by hand | Use the public API; if one is missing, it is a GabKit task |
| Waiting for a `rewound` hook, or trusting plugin state (an index of units, UI motions) after a rewind | There is no hook: state derived from the World is not rewound. Rebuild it from the World, or read the World each frame |
| A tunable a game registers by hand into a table row or list storage, then expects a rewind to hold it | A World tunable must be a plain World field (the engine registers those); in history it waits until Play branches |
| Calling `gk-ctl tap`, `key` or `run FLOW.zon` while the game is rewound, or a `world set` before the replay | Input is `wrong_state` in history, and `resume` and `world set`, `spawn` or `despawn` branch and drop the future the carried log holds. Run `replay-to head` first |
| `addGame` in a build that already has a `check` step | Configure-time panic (a duplicate step name). `.check_step = null`, then `my_check.dependOn(game.check)` |
| A global (`var dev_game: ?*Game`) so dev command handlers can reach the game | `dev.command(name, handler, context, opts)` and `dev.onTouch(context, callback)` pass the context |
| Hand-duplicating rules parameters into a tune struct | Put the `tune` hints on the rules' own settings struct (plain data, no host import needed) |
| Re-parsing argv because the host removes `--gk-*` flags in place | `engine.args(ctx)` with the engine App; the `argv` `init` gets with callbacks |
| `if (engine.host(ctx) != null)` around tunable registration | Not needed: the devtools plugin is inert headless and `register` works there |
| Unwrapping `ctx.get(Plugin).?` in rules that also run under `gabkit.world.App.headless` | `ctx.get` is optional and null there: `if (ctx.get(P)) \|s\| ... else <default>` |
| Pushing `dev.frame(hc)` through `f.layer` in an engine game, or writing the World from `draw` through `f.ctx.world` | `engine.devtools` draws the overlay itself (`f.top`); `draw` reads the World with `f.readWorld(World)` (const) |
| Drawing `Filter.sharp` without `drawer.enableSharp()` at boot | The frame fails with `error.SharpNotEnabled`; call it once at boot or on a loading screen, never inside `frame` |
| A pixel-art game snapping its camera to its own height constant after applying a graphics preset | `low` caps the world height, so the snap no longer matches and the camera jitters; read `drawer.postPixelScale(w, h)` |
| Freeing a post effect without `drawer.forgetEffect(owner)` | Forget it first (a frame effect: `releaseFrameEffect`), or the warm registry calls freed memory |
| Calling an API from a doc or memory without checking it exists | Read the source; a missing API is "GabKit: to port" |

## Verification

| Mistake | Right way |
|---|---|
| Timing a CPU change in wall milliseconds on a loaded machine (other builds running, no bench lock) | Compare `instructions` per item from the profiler counters (median of several runs); wall-clock only under the project's bench lock, and report the load ([performance.md](performance.md)) |
| Treating a passing build or a clean bake as done | Render and read the PNG |
| Running `zig build approve-shots` | Only the owner approves; report the diff image instead |
| No profiler zones in game systems | `host.profiler.zone("game.<system>")` in each heavy system |
| Trusting a build status older than your edit | `.gk-dev/gk-dev wait FILE...` |
| Leaving a game, a watcher or `zig build` running | Stop what you started, by PID |
