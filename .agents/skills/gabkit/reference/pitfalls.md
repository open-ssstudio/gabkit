# Pitfalls

Read this before a review of game code on GabKit, or when something works but feels wrong. Each entry is a mistake a
game or an agent has made, and the right way.

## Determinism

| Mistake | Right way |
|---|---|
| `std.Random`, OS entropy or `process.io.random` in rules | `gabkit.Rng`, state stored in the game state |
| Seeding a run from entropy and ignoring `ctx.agent_seed` (seen in resss04) | A new run seeds with `ctx.agent_seed orelse <entropy>` (resss03 `src/client/main.zig:228`); a loaded save or replay keeps its stored RNG state. Scripts and shots then repeat |
| A private `--seed`, `--shot`, `--record` or `--capture` flag and an own offscreen loop | The host's `--gk-seed`, `--gk-script` with a `shot` step, `--gk-record`, `--gk-headless`, `--gk-out` |
| Reading the wall clock in meta code | The client passes `now` in (resss03 does this right) |
| Frame time from `SDL_GetTicksNS` for presentation | Tick count plus `alpha` over `hz`, so pause, speed and fixed step apply |
| Iterating a `std.AutoHashMap` in rules | `std.ArrayHashMap` or sorted keys |

## Allocation

| Mistake | Right way |
|---|---|
| An `ArrayList` of per-tick events (damage numbers) that grows with `append` (seen in resss03) | A fixed ring or `List(T, cap)` sized at init |
| `process.gpa`, `page_allocator` or `c_allocator` for game data (both games) | `ctx.gpa`: the profiler counts it and flags per-frame allocations |
| Rules that pick a global allocator | Take an `Allocator` parameter |
| Setting UI text without capacity | `reserveText` at load, then `set(.text, ...)` per frame does not allocate |

## State

| Mistake | Right way |
|---|---|
| `stage: *const Stage` or a slice of setups kept in battle state (seen in resss03) | Store the stage id; look the config up when needed |
| A borrowed pointer field valid "only inside step" (seen in resss04) | Pass it as an argument to the systems that need it |
| A hand-written structural hash with a skip list | World tables and `gabkit.world.hash` (pending `e1-world`) |
| Duplicating a constant (the tick rate) in client and rules | One owner; the client reads it from the rules |

## Build and dependencies

| Mistake | Right way |
|---|---|
| A second `b.dependency("gabkit", .{ .mesh = true, ... })` next to the host's, then patching `import_table` | Take modules from the host's builder (`dep.builder.dependency("gabkit", ...)` with the host's arguments); add a missing option to GabKit |
| Importing `gk_scene3d` from one instance and `host.scene3d` from another | One source per module: `host.scene3d` |
| Building `gk-ctl` from GabKit's internal files in the game's `build.zig` | Build it in GabKit: `cd host && zig build gk-ctl`; ask GabKit to export it if the game needs it |
| The test step includes a module that imports `gk_host` (both games) | `zig build test` holds rules only; client tests get their own step |
| A test step that depends on a bake that writes into `src/` | Generate into the build cache (`addWriteFiles`, a run step output) |
| Varying `-Doptimize` or feature flags per command | Profiles in `build.zig` (`addGame` when merged); one shared cache |
| Hard-coding `use_llvm`/`use_lld` without a reason | Keep the template's Linux lines; note why in a comment if you add more |
| Calling `b.option` or `b.step` inside `addGame`'s `create_game` | Read options before `addGame` and capture them (it is called twice) |
| A step added after `addGame` that reads a dev-build input without `dependOn(game.marker)` | Add the dependency, or `gk-dev wait` can pair your edit with an older build |

## Generated files and shaders

| Mistake | Right way |
|---|---|
| Editing generated bindings, packs, `.ui.zon` from a generator, or compiled shaders | Change the source or spec and rebuild |
| Shaders compiled by a hand script with env vars, `.spv` committed by hand (seen in resss04) | `host.addMaterialShader`: ABI checked, live reload works |
| Writing generated Zig into `src/` with a side-effect step | Generate into the build cache |

## Errors

| Mistake | Right way |
|---|---|
| `mixer.play(...) catch unreachable` with tuned volume or pitch (seen in resss04) | Clamp the values; on `error.InvalidVoice` drop the sound and log once |
| `bufPrint(...) catch unreachable` into a small buffer | Size the buffer for the worst case, or handle `error.NoSpaceLeft` |
| `if (!list.add(x)) unreachable` after a capacity check elsewhere | Handle `error.CapacityExceeded` where the add happens |
| Writing to 3D instance or billboard lists without a capacity check (seen in resss03) | Check capacity; drop or merge extras |

## Engine internals

| Mistake | Right way |
|---|---|
| Setting `gpu.Guard.compose_open` or other host globals by hand (seen in resss04) | Use the public API; if one is missing, it is a GabKit task |
| A local tuning catalog beside `host.tune.register` | Register settings structs with `tune` hints; one registry |
| Hand-duplicating rules parameters into a tune struct | Put the `tune` hints on the rules' own settings struct (plain data, no host import needed) |
| Re-parsing argv because the host removes `--gk-*` flags in place | Read the game's own flags from what the host leaves; use `engine.args(ctx)` with the engine App |
| Registering engine dev tools in a headless run | Guard with `engine.host(ctx) != null`; headless registration fails with `error.DevtoolsNotInitialized` |
| Calling an API from a doc or memory without checking it exists | Read the source; a missing API is "GabKit: to port" |

## Verification

| Mistake | Right way |
|---|---|
| Treating a passing build or a clean bake as done | Render and read the PNG |
| Running `zig build approve-shots` | Only the owner approves; report the diff image instead |
| No profiler zones in game systems (both games) | `host.profiler.zone("game.<system>")` in each heavy system |
| Trusting a build status older than your edit | `gk-dev wait FILE...` (pending `d0-dev-profile`) or a fresh build |
| Leaving a game, a watcher or `zig build` running | Stop what you started, by PID |
