---
name: gabkit
description: Use before writing or changing game code that runs on GabKit - adding GabKit to a build, the game loop (the engine App and plugins, or host.app callbacks), World tables, determinism, saves and snapshots, allocation and performance rules, code conventions, tunables, the dev UI, profiler, the dev loop (zig build dev, gk-dev wait, gk-ctl), rewind and replay of a bug, screenshots and the shot gate, live shader and UI reload, GabKit UI screens (and, in the separate mockup-to-gk-ui skill, turning a mockup into them), sprites and the sharp pixel-art filter, hit flash, particles, tweens and motion, tooltips, 3D and post effects, graphics presets (low, medium, high), impostor crowds, loc, store and auth, or deciding whether a change belongs in GabKit or in the game.
---

# Using GabKit from a game

GabKit is a Zig 0.17.1 engine, consumed as a Zig package. A Zig game calls it directly. The C ABI (`gabkit.h`) exists for hosts in
other languages. Paths below such as `docs/` and `templates/` are relative to a GabKit checkout
(`<gabkit checkout>`); the release tarball also ships them under `gabkit/`. Changing GabKit itself follows its
`AGENTS.md`, not this skill.

This file routes. Each topic has a reference file under `reference/`; its first line says when to read it.

## Read before you call

1. The reference file for your task (table below), and [reference/conventions.md](reference/conventions.md) before
   you write game code.
2. For a module: `docs/architecture.md` (the rules) and the module's row in `docs/port-catalog.md`.
3. The module's source (`src/<module>/`, `host/src/`, `ui/src/`) for the exact API. Never call or describe an API that
   is not there. A module the catalog has not built is "GabKit: to port" in the game's docs.
4. Bumping GabKit across a breaking change: the file under `docs/migrations/` for every release between your pin and the
   target (`0.2.2.md` today; `0.2.1.md`, `0.2.0.md`, `0.1.3.md`, `0.1.2.md`, `0.1.1.md` and `0.1.0.md` are history); each section has a `grep` for the call sites.

## Where to read

| Task | Read |
|---|---|
| Add GabKit to a game, a new game, `host.addGame` profiles, build options, Android, other-language hosts | [reference/setup.md](reference/setup.md) |
| Which module does what; host and UI packages | [reference/modules.md](reference/modules.md) |
| Game loop: the engine App, plugins, `Ctx`, `Frame`, tick and frame time; host callbacks | [reference/game-loop.md](reference/game-loop.md) |
| Game state in World tables, snapshots, World saves, restore budgets, replay hash, what rewind needs | [reference/world.md](reference/world.md) |
| **Code conventions**: the rules for game code on GabKit, each with its reason and source | [reference/conventions.md](reference/conventions.md) |
| Common pitfalls: mistakes games on GabKit have made, and the right way | [reference/pitfalls.md](reference/pitfalls.md) |
| Profiler zones, Work and Wait, hardware counters, budgets, captures, the combat bench | [reference/performance.md](reference/performance.md) |
| Agent loop: `zig build dev`, `gk-dev wait`, live restart, rewind and replay, gk-ctl, scripts, capture, dev UI windows, tunables, console, shots, effect gallery (preview scenes, scrub the clock, stills), live reload | [reference/workflow.md](reference/workflow.md) |
| Copy-ready code (19 recipes): new game, rules and tests, World table, save, engine plugin, UI screen, tunable, zone, shot, asset, material, text prewarm, sprite writer, baked glyphs, run resume, rewind and replay, touch controls, play-test cheats and tunables | [reference/recipes.md](reference/recipes.md) |
| GabKit UI: `.ui.zon`, bake, screens, text, controls, rect lists, windows, motion, tooltips | [reference/ui.md](reference/ui.md) |
| Turn a design mockup (Claude Design board, HTML/CSS) into `.ui.zon` screens and prove it matches (board render, `ui-shot --rects`, rectangle diff): the separate skill [mockup-to-gk-ui](../mockup-to-gk-ui/SKILL.md) | [../mockup-to-gk-ui/SKILL.md](../mockup-to-gk-ui/SKILL.md) |
| Drawing: sprites and the sharp pixel-art filter, particles, Effekseer, materials, post effects and their hooks, lighting, 3D, graphics presets, impostor crowds | [reference/rendering.md](reference/rendering.md) |
| Localization, purchases, accounts, saves, audio, ads, analytics, Crashlytics, power, thermal, frame cap, haptics | [reference/services.md](reference/services.md) |

Copy-ready recipes 13 to 16 in [reference/recipes.md](reference/recipes.md) cover text prewarm, the sprite column writer,
baked glyph atlases and run resume (World saves).

## Before you write your own

Games have re-implemented these. Check the table, and `docs/port-catalog.md`, before you write a pool, a tween, an easing
function, a flash timer or a tooltip box. A game that needs more than the system does asks GabKit for the feature
(rule 7); it does not fork the system.

| You want | GabKit has | Read |
|---|---|---|
| Hit sparks, bursts, dust, auras, coin fountains, shock rings, a stream behind an emitter you move with `setPosition` | `gabkit.particles`: an `Effect` in `.zon`, `System.play`, `step`, `emit`, drawn by `host.particles`; inside a UI screen a node with `.particles` (`gk_ui_fx`). Presentation only, never rewound. Particles do not face their velocity, collide or draw ribbons | `docs/particles.md` (recipes, "Limits"), [reference/rendering.md](reference/rendering.md) |
| A sprite flashing on a hit | `flash` (colour plus a 0..255 weight) on `gpu.Sprite`; `SpriteInstance.flash` in a `Layer.sprites` crowd; `gpu.Material.flash` when the sprite has a material | `docs/host.md` "Drawing and uploads" (`Sprite.flash`), "Sprite materials" |
| UI motion: a state change, an authored moment (popup, reveal, level-up), a tween from code | Three tools, chosen in `docs/motion.md` "Which tool when": `.transitions` for a state change, a clip (`.clips`, `Screen.play`) for an authored moment with fixed ends, `Motions` for values the game decides at run time | `docs/motion.md` "Which tool when", [reference/ui.md](reference/ui.md) |
| A tween, punch, shake or sequence; an easing curve | `gabkit.motion.Motions` (`Spec.tween`, `punch`, `shake`); `gabkit.motion.evaluate(ease, t)` for a curve you read yourself; springs and screen shake in `gabkit.ui_policy.spring` and `shake`; `dev.addMotions` and `Options.debug_name` to see live motions (`gk-ctl get motions`) | `docs/motion.md`, [reference/ui.md](reference/ui.md) |
| A tooltip, with nested cards, hover, focus, touch and long-press | The Global tooltip: `controls.setTooltipCards`, `setTooltipSource`. GabKit owns triggers, placement and nesting | `docs/ui-stack.md` "Global tooltip (U12)", `host/tools/tooltip-demo.zig` |

## The rules that matter most

These hold everywhere. [reference/conventions.md](reference/conventions.md) has each rule's reason and source.

1. **Layering.** Rules modules import only `std` and the `gabkit` core package, never `gk_host`, SDL or a platform
   SDK, so `zig build test` runs them headless. `zig build test` proves that headless closure only.
2. **Randomness, in a replay game.** A game that replays, rewinds, verifies on a server or keeps golden runs (a
   *replay game*) draws only from `gabkit.Rng` seeded by the engine (`ctx.rng(.name)`, from `--gk-seed` or the script
   seed), kept in the World. Never `std.Random`, OS entropy or the time. Other games may use any generator;
   `gabkit.Rng` is still the cheap default and keeps seeded scripts and bug reports repeatable.
3. **Time, in a replay game.** Rules use `ctx.dt` (the fixed tick). Presentation uses `ctx.frame_dt` / `Frame.dt`.
   Never `SDL_GetTicksNS` or a wall clock in rules; meta code that needs real time takes `now` as an argument. Other
   games may run rules on `ctx.frame_dt` too. Whether a game is a replay game is its own choice, recorded in its
   technical doc; the engine forces neither rule and a game that ignores them pays nothing for them.
4. **Zero allocation per tick and per frame** once warm. Allocate at load through the host's counted allocator:
   `engine.appOf(ctx).gpa` in an engine game, `ctx.gpa` with host callbacks; rules code takes an `Allocator`
   parameter. Never `page_allocator` or `process.gpa` in game logic.
   Fixed caps are sized so they are never reached; growth on a rare event (load, open a screen) and KB to MB reserved up
   front are fine ([conventions.md](reference/conventions.md) "Allocation details").
5. **State is plain data.** World types hold no pointers, slices or allocators, and every field has a default, every
   slot of a fixed array included (never `undefined`: the codec writes and hashes all of it). Refer to rows and config
   by id.
6. **Errors** are error unions and optionals. Assertions check internal invariants only.
7. **Engine changes go in GabKit.** Never copy a GabKit feature into the game; change GabKit and consume it.
8. **Build settings live in `build.zig`** (`host.addGame` gives the dev and release profiles). Never vary
   `-Doptimize`, `-D` options or env per command. Run every build through the project's build gate if it has one.
9. **A passing build is not a visual check.** Render the screen and read the PNG.
10. **Measure CPU in instruction counts.** Wall-clock moves with machine load; compare instructions per item from the
    profiler counters, and time wall-clock only on a quiet machine under the project's bench lock
    ([reference/performance.md](reference/performance.md)).
11. **Live restart keeps the World.** Build World-derived state and ids into restored containers in a plugin's `ready`
    hook, never in `start` ([reference/world.md](reference/world.md)).
12. **Wire the cheats when you build a mechanic.** Register the console commands and tunables that reach it (give, set
    level, skip time, spawn, win, lose, god mode, multipliers) in the same change, so it can be play-tested at once
    (recipe 19; `docs/devtools.md` "Cheats for play-testing"). A command writes the World itself and the switches live
    in the World, or the history loses the cheat on replay. F8 or `gk-ctl mark NOTE` then saves a note, shot, state and
    changed tunables in one folder.

## Verify in the game

| What | How | Proof |
|---|---|---|
| Compile check while editing | `zig build dev` once in the background, then `.gk-dev/gk-dev wait FILE...` | exit 0; 1 lists the errors ([workflow.md](reference/workflow.md)) |
| Rules | `zig build test` (headless, no SDL) | test summary, exit 0 |
| A flow | `game --gk-script flow.zon --gk-headless --gk-out DIR` | exit 0; exit 2 names the failed step |
| A running dev build | `zig build dev -- -- --gk-listen`, then `zig-out/bin/gk-ctl wait-ready`, `tree`, `tap PATH`, `shot FILE` (install it with `zig build gk-ctl-bin`) | exit 0; 2 a failed step or expect, 3 no game |
| The look | read the PNG; `zig build check-shots` when the game has a gate. A UI clip: `gk-ctl ui clip seek NAME 0.4` then `gk-ctl shot`, or `ui-shot ... --clip NAME --frames 8` for a contact sheet ([ui.md](reference/ui.md)) | no `FAIL` line, exit 0 |
| Frame cost | `gk-ctl profile capture 120 --out f.gkprof` (written to `<--gk-out dir>/f.gkprof`, default `artifacts/`), then `zig build gk-prof -- summary artifacts/f.gkprof` ([performance.md](reference/performance.md)) | zones within budget, no allocations (`allocs:TAG` names which tag) |
| Where the GPU time goes, per pass | `gk-ctl gpu` (build with `-Dprofiler=true`; on a phone `gk-ctl --adb PACKAGE gpu`), or `host.gpu.gpu_timing.stats()`: passes slowest first with median and p90 over 120 frames, and the passes' total against the frame's GPU span | `passes` rows (`label`, `median_ms`, `p90_ms`); a tiler times whole passes only (`docs/host.md` "GPU pass timing") |
| A CPU change, before and after | The same script or bench on both builds with the profiler on; compare `instructions` per item with `gk-prof diff` (`delta_p50`) ([performance.md](reference/performance.md)) | fewer instructions per item; wall time only under a bench lock |
| A bug, replayed on fixed code | `gk-ctl history verify` once, `gk-ctl rewind -300`, edit, save, `gk-ctl replay-to head` (recipe 17) | `deterministic: true`; `diverged` names the first interval that changed |
| A deterministic capture | `game --gk-script flow.zon --gk-headless --gk-capture DIR`, or `media_start` / `media_stop` steps | same seed, same PNG frames and `audio.wav` bytes |

`zig build gk-ctl -- ARGS` is the convenience form; it maps every failure to exit 1. Device behaviour, GPU drivers and
60 fps need a device run. After pulling a newer GabKit: rebuild, rerun the tests and re-render the screens.
