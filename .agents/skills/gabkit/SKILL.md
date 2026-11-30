---
name: gabkit
description: Use before writing or changing game code that runs on GabKit (resss02, resss03, resss04, snkrx or a new game) - adding GabKit to a build, the game loop (host.app callbacks or the engine App and plugins), World tables, determinism, saves and snapshots, allocation and performance rules, tunables, the dev UI, profiler, gk-ctl, screenshots and the shot gate, live shader and UI reload, GabKit UI screens, sprites, particles, 3D, loc, store and auth, or deciding whether a change belongs in GabKit or in the game.
---

# Using GabKit from a game

GabKit is a Zig 0.17.1 engine, consumed as a Zig package. A Zig game calls it directly. The C ABI and GabKit.Mono exist
only for hosts in other languages (snkrx today). The repository is `~/ws/gabkit`. Changing GabKit itself follows its
`AGENTS.md`, not this skill.

This file routes. Each topic has a reference file under `reference/`; its first line says when to read it.

## Read before you call

1. The reference file for your task (table below).
2. For a module: `docs/architecture.md` (the rules) and the module's row in `docs/port-catalog.md`.
3. The module's source (`src/<module>/`, `host/src/`, `ui/src/`) for the exact API. Never call or describe an API that
   is not there. A module the catalog has not built is "GabKit: to port" in the game's docs.

Some features live on branches not yet merged into GabKit main. Text that depends on one is fenced with a
`<!-- pending: BRANCH -->` comment. Before you use it, check the branch is merged: `git -C ~/ws/gabkit branch --merged main`
lists it. If it is not, use the main-branch path the same file gives.

| Marker | What it adds |
|---|---|
| `e1-world` | `gabkit.world`: tables, lists, snapshot images, world hash, `App.headless` |
| `e2-app` | `host.engine`: the engine App with plugins, `Frame`, `engine.headless` |
| `d0-dev-profile` | `host.addGame`, the dev and release profiles, `zig build dev`, `gk-dev wait` |
| `devui-shell` | The dev UI as floating windows (Tunables, Profiler, World, Console) |
| `hw-counters` | CPU hardware counters in the profiler |

## Where to read

| Task | Read |
|---|---|
| Add GabKit to a game, a new game, build options, Android, snkrx (C#) | [reference/setup.md](reference/setup.md) |
| Which module does what; host and UI packages | [reference/modules.md](reference/modules.md) |
| Game loop: callbacks, tick and frame, `Ctx`, plugins | [reference/game-loop.md](reference/game-loop.md) |
| Game state in World tables, snapshots, replay hash | [reference/world.md](reference/world.md) |
| Conventions: layering, determinism, allocation, errors, layout, data formats, GabKit or game | [reference/conventions.md](reference/conventions.md) |
| Profiler zones, budgets, captures, the combat bench | [reference/performance.md](reference/performance.md) |
| Agent loop: build and wait, gk-ctl, dev UI, tunables, screenshots, shot gate, live reload | [reference/workflow.md](reference/workflow.md) |
| Copy-ready code: new game, table and system, save, UI screen, tunable, zone, shot, asset, material, test | [reference/recipes.md](reference/recipes.md) |
| GabKit UI: `.ui.zon`, bake, screens, text, controls, motion, tooltips | [reference/ui.md](reference/ui.md) |
| Drawing: sprites, particles, Effekseer, materials, post and lighting, 3D | [reference/rendering.md](reference/rendering.md) |
| Localization, purchases, accounts, saves, audio | [reference/services.md](reference/services.md) |
| Mistakes games have made, and the right way | [reference/pitfalls.md](reference/pitfalls.md) |

## The rules that matter most

These hold everywhere. [reference/conventions.md](reference/conventions.md) has the reasons and details.

1. **Layering.** Rules modules (`logic`, `meta`, `sessions` or the game's names for them) import only `std` and the
   `gabkit` core package. They never import `gk_host`, SDL or a platform SDK, so `zig build test` runs them headless.
   Keep host modules out of the test step.
2. **Randomness** is `gabkit.Rng`, never `std.Random`, OS entropy or a platform random in rules. Seed a run from
   `ctx.agent_seed` when it is set (`--gk-seed`), so scripts and shots repeat.
3. **No wall clock in rules.** Time comes from the tick (`dt`, tick count). Meta logic that needs real time (offline
   earnings) takes `now` as an argument from the caller.
4. **Zero allocation per tick and per frame** once warm. Allocate at load and on state changes, and reserve capacity
   then. Allocate through `ctx.gpa` so the profiler counts it.
5. **State is plain data.** No pointers, slices or config pointers in saved or hashed state: store ids and indices.
6. **Errors** are error unions and optionals. Assertions check internal invariants only. No `catch unreachable` on
   anything an input, a file or a tunable can make fail.
7. **Data in files.** Content in `.zon`, screens in `.ui.zon`, strings through `gk_loc`, art through the asset bake.
   Never edit generated files (bindings, packs, compiled shaders): change the source and rebuild.
8. **Engine changes go in GabKit.** A reusable feature, fix or format is changed in the GabKit repo, never copied into
   the game. Game rules, content, balance and screens never go into GabKit. GabKit is plugin-first: the core offers
   extension points and defaults, and a game customises through them.
9. **Build settings live in `build.zig`.** Never vary `-Doptimize`, feature flags or env vars per command: agents share
   one build cache, and a changed setting rebuilds every dependency. The one exception is `-Dregenerate-materials=true`,
   a one-off that writes compiled shaders into the source tree ([workflow.md](reference/workflow.md)).
10. **A passing build is not a visual check.** Render the screen (a script `shot`, `gk-ctl shot`, `check-shots`) and
    read the PNG.

## Verify in the game

| What | How | Proof |
|---|---|---|
| Rules | `zig build test` (headless, no SDL) | test summary, exit 0 |
| A flow | `game --gk-script flow.zon --gk-headless --gk-out DIR` | exit 0; exit 2 names the failed step |
| A running build | `game --gk-listen`, then `gk-ctl wait-ready`, `gk-ctl tree`, `gk-ctl tap PATH`, `gk-ctl shot FILE` | `gk-ctl` exit 0 |
| The look | read the PNG; `zig build check-shots` when the game has a gate | no `FAIL` line, exit 0 |
| Frame cost | `gk-ctl profile capture 120 --out f.gkprof`, then `gk-prof summary f.gkprof` | zones within budget, no allocations |

`zig build test` proves the headless closure only. Device behaviour, GPU drivers and 60 fps need a device run. After
pulling a newer GabKit: rebuild, rerun the tests and re-render the screens.
