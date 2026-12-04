# Module map

Read this to find which GabKit module does a job, and which package and import name it lives under. The API itself is
in the module's source and its doc; the "Doc" column names the file under `docs/`.

## Core package (`gabkit`, no SDL)

Import the umbrella `gabkit` (`core.module("gabkit")`) and reach modules as `gabkit.<name>`. Rules code may use all of
these except `io` (the sim never does I/O; the client or meta layer does). Each is also a module of its own, `gk_<name>`.

| `gabkit.` | Does | Doc |
|---|---|---|
| `Rng` (`rng`) | The deterministic RNG (a default state, so it can be a World field before it is seeded): `init`, `below`, `range`, `float01`, `chance`, `shuffle`, `fork`, `save`/`load` | `architecture.md` |
| `foundation` | Status codes, error detail (`Error`, `fromError`), bit and integer helpers, the plain-data walk `plain.walk` (behind World and parts validation) | `architecture.md` |
| `hash` | Fixed hash algorithms for fingerprints (`Fnv64`, `fnv64`, `hashValue`) | |
| `collections` | Generational handle pools, `LeasePool`, `FixedString` (std covers lists and maps) | |
| `numeric`, `dmath` | Stat and resource stores, big-number display, deterministic `Vec2`; fixed IEEE-754 maths for replay | `numeric-dmath.md` |
| `numfmt` | Locale-aware number formatting, no allocation | `loc.md` |
| `io` | The runtime's `std.Io`, I/O tickets, atomic file writes (never in the sim) | |
| `config` | Config blobs (content baked from `.zon`) | `formats/config-blob.md` |
| `save` | Versioned save files; the World as a save module (`WorldModule`, `putApp` / `applyApp`) and the number helpers for custom steps (`intOf`, `floatOf`, `setNumber`) | `formats/save.md`, `formats/world-save.md`, `world.md` "Saves" |
| `flow` | Tick-driven state machines, stage events, badges, time scale | |
| `sequencing` | Column storage, recordings, clip scheduling, speed-up governor | `formats/recording.md` |
| `motion` | Easing, paths, the `Motions` tween bank | `motion.md` |
| `parts` | Shared entity parts | `parts.md` |
| `ui_policy` | Presentation policy shared by hosts: input, buttons, tooltip, safe area, navigation | |
| `touch` | Touch sticks and buttons from `Event.finger`: `Pad` (a World field), `Layout`, `Viewport` | `touch.md` |
| `anim` | Frame-by-frame sprite players and sets | `anim.md` |
| `particles` | Gameplay particle effects (`.zon`), simulation | `particles.md` |
| `assets` | Baked asset packs (`Pack`, typed ids) | `assets.md` |
| `loc` | Localization catalogs | `loc.md` |
| `mesh`, `scene3d`, `gkan` | 3D mesh blobs, 3D maths and scene table, skeleton clips | `3d.md` |
| `impostor_layout` | The manifest types of a baked impostor set (`Layout`, `Clip`, `validate`), shared by `impostor-bake` and `gk_impostor` | `impostors.md`, `formats/impostor.md` |
| `store` | IAP order coordinator (no I/O) | `store.md` |
| `auth` | Auth protocol core (no I/O) | `auth.md` |
| `world` | World tables and lists, snapshot images and restore budgets, `world.save` (the saved view), paths and queries by text, world hash (XXH3), `memory.copy` / `copyWhole`, `diff`, `App.headless` | `world.md` |

## Host package (`gk_host`, SDL 3.4)

Import `@import("gk_host")`. Only client code imports it, never rules.

| `host.` | Does | Doc |
|---|---|---|
| `engine` | The engine App: plugins, `Ctx`, `Frame`, `engine.headless`, defaults (render, ui, audio, assets, devtools, agent, profiler) | `engine.md` |
| `app` | `Callbacks(Game)`, `Context`, `Config`, `Event`; the SDL main loop with a fixed tick (the engine runs on it) | `host.md` "App callbacks" |
| `gpu` | `Drawer`, `Frame`, `Layer`, materials, post, lighting, `Layer.scene3d` | `host.md` |
| `ui`, `text` | GabKit UI runtime (`gk_ui`) and the shaped text engine | `ui-stack.md`, `text.md` |
| `assets`, `asset_pack` | Files beside the binary or in the APK; opening `.gkpack` files; `asset_pack.GlyphAtlases` (baked glyphs per locale) | `host.md`, `assets.md` |
| `agent` | Scripts, `--gk-*` flags, live control, `captureFrame`, queries | `host.md` "Agent control" |
| `devtools`, `tune`, `console` | Dev UI shell and windows, tunables, commands, console log | `devtools.md` |
| `profiler` | CPU zones, Work and Wait, hardware counters (`profiler.hardware`, `hw_counters.zig`), overlay, captures | `host.md` "Frame profiler", "Hardware counters" |
| `audio` | Mixer, clips, voices, buses | `host.md` |
| `particles` | Draws `gabkit.particles` systems | `particles.md` |
| `efk` | Effekseer (only with `.effekseer = true`) | `effects.md` |
| `ui_reload`, `asset_reload`, `shader_reload` | Hot reload of `.ui.zon`, assets, material shaders (Debug) | `host.md` |
| `store`, `ads`, `credentials`, `identity`, `share`, `keyboard`, `safe_area`, `input` | Platform glue | `host.md`, `store.md`, `ads.md`, `auth.md` |
| `crash` | `crash.panic` for `pub const panic` | `host.md` |
| `scene3d`, `mesh` | The same modules the core has, shared with the host | `3d.md` |

Other modules of the host package: `gk_devtools` (`dep.module("gk_devtools")`: the dev tools API, `Dev`, `tune`),
`gk_env3d` (`dep.module("gk_env3d")`: optional 3D environment effects such as the interaction field, ground fog, rain) and
`gk_impostor` (`dep.module("gk_impostor")`: optional crowds of far-away enemies drawn as pre-rendered cards; baked by
`zig build impostor-bake` or `gabkit.addImpostors`, see `impostors.md`).

## UI package (`gabkit_ui`)

| Module | Does | Doc |
|---|---|---|
| `gk_ui` | `.ui.zon` format, bake, runtime tree, layout, emit, hit testing (`host.ui` is this module) | `ui-stack.md` |
| `gk_ui_text` | The text engine (`host.text`) | `text.md` |
| `gk_ui_controls` | Buttons, toggles, lists, text input, tooltips, floating `window` sets over a `Screen` | `ui-stack.md` |
| `gk_ui_fx` | UI particles | `ui-stack.md` "UI particles" |

## Not in GabKit

A system in a game's design that is not in the tables above is "GabKit: to port". Check `docs/port-catalog.md`: its
verdict column says whether the module is built, planned, optional or dropped. iOS glue for ads is still to port.
