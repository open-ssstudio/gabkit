# GabKit agent guide

Rules for agents working **on** GabKit. Claude Code reads this through the `@AGENTS.md` import in `CLAUDE.md`; Codex
and opencode read it directly. A game that **uses** GabKit reads the consumer skill
[`.agents/skills/gabkit/SKILL.md`](.agents/skills/gabkit/SKILL.md) instead. The machine-wide doctrine
(`~/.config/opencode/AGENTS.md`) still applies; where the two overlap on workflow, the doctrine wins.

## What this is

GabKit is the Zig rewrite of Hexpion's C# framework GabCore, with no engine dependency. Games put all their rules in
Zig on GabKit; a host only renders, plays audio, samples input and binds platform SDKs. Consumers: **resss02**
(`~/ws/idle-001`, Zig logic, SDL3 host) and **snkrx** (`~/ws/snkrx-inspr`; its Zig game is on GabKit UI and the SDL3 host since 2026-11-19). New games use an SDL3 host drawing through SDL's GPU API only (`docs/architecture.md` §2).

## Sources of truth

| Fact | Owner |
|---|---|
| Rules: logic in Zig, async for I/O only, host boundary, determinism, comptime, compatibility, testing, layout | `docs/architecture.md` |
| Every GabCore system: verdict, status, consumers | `docs/port-catalog.md` |
| GabKit UI (gkui): format, layout, text, states, editor, milestones U1–U7, open questions | `docs/ui-stack.md` |
| SDL3 shell, SDL GPU drawer, shader artifacts and mobile host | `docs/host.md` |
| Engine App and plugins (`host.engine`): game module contract, plugin hooks, default plugins, errors | `docs/engine.md` |
| Visual regression gate: approved shots per scene and tier, `check-shots`, `approve-shots`, `shot-diff` | `docs/shot-gate.md` |
| Effects, opt-in (`.effekseer = true`; GabKit particles are the default): Effekseer renderer, external layer, GPU particles, unsupported-feature check, hot reload, Unity concept map | `docs/effects.md` |
| 3D scenes (`gpu.Scene3d`): PBR, lights, shadows, volumetric and ground fog, ambient occlusion, depth of field, costs on a tiler | `docs/3d.md` |
| Text engine internals: atlas, caches, fonts, fallback, licences, how bundled fonts are regenerated | `docs/text.md` |
| Frame-by-frame sprites: sprite-bake, scale, `anim` players, host sprite loading | `docs/anim.md` |
| Impostors (`gk_impostor`, optional): far-away enemies as pre-rendered cards, `zig build impostor-bake`, `addImpostors`, the runtime effect, limits | `docs/impostors.md` |
| Particle effects: `.zon` format, modules, `particles.System`, hot reload, `fx-preview`, particles vs Effekseer | `docs/particles.md` |
| Localization: Lokate GabKit output, `gk-loc-bake`, `Catalog`, generated key enums, `gk_ui.LocBridge`, pseudo-locale | `docs/loc.md` |
| In-app purchase order coordinator (`gk_store`): wire contract, what the server must verify, fake store | `docs/store.md` |
| Account auth protocol core (`gk_auth`): session machine, PKCE, identity linking, wire contract | `docs/auth.md` |
| Calendar clock (`gk_clock`): day numbers, trusted time, clock set back, `Event.clock`, `Config.clock` | `docs/clock.md` |
| Device settings (`gk_save.Settings`, `engine.settings`): volumes, vsync, haptics, language outside the World save | `docs/device-settings.md` (format: `docs/formats/save.md` "Device settings") |
| Motion: tween, punch, ring, shake, sequences, playback control, callbacks, groups, debug names and the Motions window, UI binding (`gk_motion.Motions`, `gk_motion.Group`, `Screen.applyMotions`) | `docs/motion.md` |
| Scenes and prefabs: `*.scene.zon` source, instances, variants, overrides, game components, the scene bake and its checks, `gk_scene` read API, `instantiate`, hot reload `diff`, `host.scene.Draw` | `docs/scene.md` |
| CI on GitHub Actions: triggers, jobs (`test-all`, `cross`, `test-package` on tags), what it skips, pinned Zig, NDK and action SHAs, cache | `docs/ci.md` |
| Dev loop: build profiles (dev, release), `zig build dev` watcher, `.gk-dev/status.zon`, `--clean`, platform notes | `docs/dev-loop.md` |
| Shared entity parts (`gk_parts`): Body, Sprite, Health, Status, Lifetime, Steering, Hitbox | `docs/parts.md` |
| Touch controls (`gk_touch`): sticks and buttons from `Event.finger`, layout, ownership, edges, exclusion regions | `docs/touch.md` |
| Asset bake: asset root, import settings, ids, packs, `gk_assets`, incremental cache, `addAssets`, sealing (encrypted pack entries, `pack-key`) | `docs/assets.md` |
| On-disk formats (config blob, save, recording, `.uib`, sprite set, locale blob, store order table, asset pack, pipeline cache, scene, material layout) | `docs/formats/*.md` |

One home per fact: change the owning doc and link to it. If a doc disagrees with the code, the code wins; fix the doc in
the same change. A module the catalog has not built is "to port"; never describe an API that does not exist.

## Layout

| Path | What |
|---|---|
| `src/<module>/` | One named module per directory (`foundation`, `hash`, `rng`, `collections`, `numeric`, `io`, `config`, `save`, `flow`, `sequencing`, `motion`, `parts`, `ui_policy`, `touch`, `loc`, `anim`, `particles`, `store`, `auth`, `clock`, `impostor`: the impostor manifest types, `scene`: baked scenes read headless); `src/root.zig` is the umbrella `gabkit` |
| `src/abi/` | The C ABI: the only place `export fn` appears |
| `tools/bake`, `tools/bindgen` | Config baker CLI (`gk-bake`); generator of `gabkit.h` |
| `tools/loc-bake` | Localization baker (`zig build loc-bake`, `gabkit.addLocCatalog`): Lokate GabKit output to `.gkloc` blobs per locale, a typed key module and a missing-cell report |
| `tools/sprite-bake` | Sprite set baker (`zig build sprite-bake`, `gabkit.addSpriteSet`): frames or sheets to `.gkss`, atlas pages, typed Zig ids |
| `tools/impostor-bake` | Impostor baker (`zig build impostor-bake`, `gabkit.addImpostors`): a glTF model to colour and normal atlases, a `.zon` manifest and a typed Zig module; the runtime is the host's optional `gk_impostor` (`docs/impostors.md`) |
| `tools/asset-bake` | Unified incremental asset baker (`zig build asset-bake`, `gabkit.addAssets`): textures, audio, fonts, sprites, configs, loc, particles, UI, scenes to `.gkpack` packs, typed ids and generated sources; runtime in `src/assets` (`gk_assets`); `scene_bake.zig` flattens `*.scene.zon` (`docs/scene.md`) |
| `tools/render-bench` | Device GPU benchmark (separate package) |
| `tools/combat-bench` | Combat performance gate (separate package): a portrait battle and a 480-enemy siege through the real UI and host drawer; `zig build check` (headless: goldens, zero allocation, caps) and `zig build bench` (RTX 3060 timing against `baselines/`) |
| `ui/` | GabKit UI, a separate package: `src/` format, bake and runtime; `src/text/` the shaped text engine (`gk_ui_text`); `src/controls/` the controls (`gk_ui_controls`: `Controls`, `TextInput`); `render/` raylib backend and shaders; `tools/` bake, shot, bench, font pack, text demo |
| `host/` | SDL3 host package: callbacks, input, SDL GPU drawer, offscreen tools, example, the horde and army sprite demos, the motion demo (`tools/motion-demo.zig`, sources in `tools/motion/`), the shared Dear ImGui tool shell (`tools/imgui/`), the `anim-edit` sprite animation editor on it, the particle preview (`tools/fx-preview.zig`, example effects in `tools/fx/`), the UI controls gallery (`tools/controls-demo.zig`, sources in `tools/controls/`) the editor widgets demo (`tools/dataviews-demo.zig`, sources in `tools/dataviews/`) and the editor skin demo (`tools/editkit-demo.zig`, sources in `tools/editkit/`, icons from `tools/editkit-icons.zig`) |
| `host/tools/perf2d.zig`, `host/tests/perf2d` | The 2D post, lights and shadows measurement (`zig build perf2d-smoke` on the desktop; the phone app and `run.sh` in `tests/perf2d`; `docs/host.md` "2D post, lights and shadows on a Mali-G57") |
| `.agents/skills/` | Agent skills shipped with the repo: `gabkit` (a game that uses GabKit) and `mockup-to-gk-ui` (a design mockup to `.ui.zon`, proved by `ui-shot --rects` against the board's rectangles; `tools/board.mjs`, `gkzon.py`, `rectdiff.py`) |
| `suite/` | The full suite as one build graph (`zig build test-all`, `zig build cross`; see Build and verify) |
| `scripts/` | `package.py`, the release tarball packer behind `test-package` |

`gk_ui` core imports only std, `gk_hash`, `gk_motion` (easing and the `Motions` bank, which pulls in `gk_rng` and
`gk_numeric` for `dmath`), `gk_dmath` and `gk_rng` (clip rings, wobbles and shakes) and `gk_ui_text_api`. raylib appears only in `render/` directories and tools,
behind a build option. HarfBuzz, FreeType, libunibreak and zstd appear only in `gk_ui_text`.

## Build and verify

Zig **0.17.1**. Build settings live in the build files: never vary `-D` options, `-O` modes or env per command, apart
from the release steps listed below, which every agent runs identically. Every build goes through `~/ws/bin/gk-build-gate`
(two machine-wide slots, 7.5G each; `--wide` takes both at 14G for a cold `suite` run or an Android APK); a single warm step such as one `test-<module>` may use its fast lane `gk-build-gate --small`
(own slot, 4G cap).

### Stages (owner GKIT-D141)

Verify cheapest first. A later stage never runs per feature; each runs once per release, after the one before it passes.

| Stage | When | What runs |
|---|---|---|
| 1. Feature | each branch | The dev watcher (`zig build dev`, below) or a desktop build, plus only the steps covering the change: `test-<module>`, the touched package's own `test-*` step, and for visual work a desktop demo or `zig build shot` and `check-shots` where the package has a shot gate. Code that only exists on Android or iOS (JNI, Vulkan-on-Mali paths, platform bridges) uses `zig build cross` or an APK as its feature check. A change to a module that `ui/` or `host/` imports (`gk_hash`, `gk_motion`, `gk_numfmt`, `gk_rng`, `ui/src/text_api.zig`, `rich*.zig`, `gum_style.zig`) also runs that package's `test`. Nothing else: no full suite, `cross`, APK or bench |
| 2. Merge | after review | The feature merges into the current release branch `release-<version>` (worktree `~/ws/gabkit-release-<version>`); the reviewer reruns only the feature's steps |
| 3. Integration | every planned feature merged | `test-all`, `cross` and `test-package` below, once, on the release branch, desktop; fixes batched, then only the steps covering them. Then the API and documentation pass (doctrine) over every public module the release changed: Zig doc comments written as public developer documentation |
| 4. Profile | after 3 | Desktop profiling and the combat bench (`check`, then `bench`); fix what is clearly expensive |
| 5. Emulator | after 4 | One Android build with x86_64 opted in, run on an x86_64 emulator: it starts, draws and takes input |
| 6. Device | after 5 | The Android arm64 build on the owner's phone and the device check (`host/tests/consumer/CHECK.md`). iOS is experimental (GKIT-D226): its compile check in `cross` is the release gate, and an iPhone run happens only when an iOS task asks for one |
| Release | after 6 | Merge the release branch into `main`, tag `v<version>`, open the next `release-<version>` from it. `main` is always the last verified release |

A task whose result is a measurement (an optimisation) runs the combat bench or its own bench as its stage-1 check.

Stage 3 is three commands, run once on the release branch (`suite/` builds the core, `ui/` and `host/` as one graph with one
cache, so a tool shared by several packages compiles once):

```bash
cd suite && zig build test-all -j10 --summary all   # every package's tests: core modules, bakers, abi, 3d, ui, text, assets, host, anim-edit, Android Gradle checks
cd suite && zig build cross -j10 --summary all      # compile checks (Debug) for Android arm64 and x86_64 and iOS: libgabkit, the text engine, the SDL host with agent control
zig build test-package --summary all             # the packed release tarball, from the repo root (required before the tag: here, or CI's test-package started by hand on the release branch; GKIT-98)
```

Run both through `gk-build-gate --wide`. `-j10` keeps a cold cache (a fresh `suite/.zig-cache`) under 11G (measured when that was the wide lane's cap): the default 20 jobs was killed twice at start.
`test-all` builds the bakers' own Zig code (`gk-sprite-bake`, `gk-loc-bake`, `gk-asset-bake`) in Debug, because it only runs
them on small fixtures (`tool_optimize` in the root `build.zig`; a game's build still gets ReleaseSafe). The C and C++
libraries they link, the text engine and the determinism and world-hash tests stay optimised. `cross` is Debug for the same
reason: it checks that the code compiles for the device and nothing consumes its output; pass `-Dcross-optimize=safe` to a
package's own `zig build cross` for libraries to ship.

`-j` caps only the suite's own graph. The nested `zig build` children (the consumer builds in the host `cross`, `ui/tests/consumer`,
the Android Gradle checks) use default jobs in their own caches; the cold `cross -j10` (6m41, 182 steps) and cold
`test-all -j10` (12m32, 612 steps) both stayed under 11G with that, as measured on this machine.

Release-mode compile coverage in stage 3 is `test-android-gradle` inside `test-all`: it builds the Android host with LLVM
ReleaseSafe from a path checkout. The bakers' ReleaseSafe compile (what a game's build uses) is first exercised by a game build
at stage 5; stage 3 builds them in Debug.

Single steps for stage 1, each from its own package:

```bash
zig build test-<module>                      # one module
zig build test-sprite-bake                   # sprite baker: import, pack, scale
zig build test-asset-bake                    # asset baker: scan, cache, packs, incremental e2e, build helper
cd ui && zig build test-assets               # asset bake with a UI bundle (ui-bake)
cd host && zig build test-android-build      # Android packaging helpers' unit tests (profile rules, ABIs): the stage-1 check for Android build changes
cd ui && zig build test-text --summary all   # text engine and Unicode conformance
cd host && zig build test --summary all      # SDL3 host, GPU drawer, agent control, tools
cd host && zig build test-anim-edit          # animation editor: manifest model, project discovery, pivots, headless UI shot and sessions
cd host && zig build test-android-gradle     # Android app builders (Gradle project, APK, symbols)
```

Profile (stage 4): `cd tools/combat-bench && zig build check` (headless replays, goldens, zero allocation, caps; no GPU)
and `zig build bench` (GPU timing on the RTX 3060 against `baselines/`, `VK_DRIVER_FILES` unset).

CI (`.github/workflows/ci.yml`, `docs/ci.md`) runs `test-all`, `cross` and, on a `v*` tag, `test-package` on GitHub-hosted runners
after a push to a `release-*` branch or a tag. It skips the Android Gradle checks that need an SDK, so those stay a local stage 3
step. The commands above remain the way to run stage 3 on this machine.

`test-package` (the release tarball, `scripts/package.py`, built from `file://` in an empty cache: templates/minimal desktop
in release and `dev-build`) runs in CI on tags (GKIT-98), but a tag is public, so stage 3 still runs it before tagging: locally, or by starting CI's job by hand on the release branch. It checks that the shipped
`.paths` are complete, which `test-android-gradle` (a path checkout) does not. Run it from the root of a committed tree: it
needs network (every lazy dependency is fetched into an empty cache) and about 1.3 GB under `zig-out/test-package/` while it
runs; on success the script deletes `cache`, `global-cache` and `stage` there and keeps the tarball and the log.
`scripts/package.py pack` refuses a tree with uncommitted or untracked changes under the shipped paths and stages only
git-tracked files; `test` (and `pack --allow-dirty`) warns instead. The template's tarball APK check was dropped (GKIT-97);
`test-android-gradle` covers the host APK from the path checkout, not from the tarball.

- Tests are hermetic: they pass in a fresh clone with only the Zig global cache. Test data is committed (small) or a
  pinned `build.zig.zon` dependency, never a file in a git-ignored folder.
- `check-shots` (stage 1 for visual work in a package with a shot gate: `host/`, the horde demo; `host/tests/consumer`):
  look at any diff image under `zig-out/shots/diff/`. Never run `approve-shots`: the owner approves a new look
  (`docs/shot-gate.md`).
- Visual changes end with renders (`zig build shot`, the text demo, or conformance) that a person looks at. A passing
  test is not a visual check.
- Performance claims cite `zig build bench` / `text-bench` medians (ReleaseFast) and bytes per frame. A CPU before/after is
  measured in user-space instruction counts (`host/src/hw_counters.zig`, the profiler `hw` scopes; GKIT-D94); wall-clock
  numbers and GPU timing need the bench lock (`~/ws/bin/gk-bench-lock`).
- **Dev loop (agent rule).** Run one watcher per worktree: `zig build dev` in the game or fixture's build root (for the
  consumer fixture, `host/tests/consumer`), in a background process, never through the build gate. Your compile check, after
  a batch of edits: `.gk-dev/gk-dev wait FILE...` (every file you wrote; `--timeout SECONDS`, default 120). It takes `save_time`
  = the newest of those files' modification and status-change times + 10 ms (never a later `date`: that is after the build that has your edit),
  waits for `.started > save_time` and `.building == false` in `.gk-dev/status.zon`, and prints `{"ok","build","errors"}`
  (exit 0 ok, 1 build failed, 2 timeout). A build running when you saved never qualifies. On a timeout the edit was outside the
  watched roots or the watcher is down or busy (`docs/dev-loop.md`): never trust an older status. There is no
  touch-`build.zig` fallback. Do not run one-shot dev-profile builds. The watcher also relaunches the game when its binary
  changed. Stop it by PID when done. `zig build release` is the clean LLVM build (`docs/dev-loop.md`).
- **Combat bench** (stage 4, or the stage-1 check of a per-frame optimisation: host rendering, UI layout, draw and text,
  anim, sequencing and similar hot paths). Cite the numbers against `baselines/`; it is in no default or root test step. A
  change that slows a frame on purpose re-records the baseline (`zig build bench -- --record`) in the same commit, with the
  reason in the message; a legitimate change to the replay outcome edits `src/golden.zig` the same way. A hardware adapter
  with no baseline fails (`--record` it, or `--no-gate`); software adapters run for correctness only.

## Rules

- **Game rules never live here.** GabKit is game-agnostic: schemas, balance, screens and content stay in each game.
- **Zero allocation per tick and per frame** once warm. Exceptions: allocation inside third-party code, and zero that
  would cost a lot of CPU time. List each exception with its reason; prove the rest with a counting allocator.
- **Determinism:** randomness is GabKit's `Rng`, never `std.Random`; no wall clock in logic; float and RNG goldens are
  the contract (`docs/architecture.md` §4, §8).
- **Expected failures are error returns** with diagnostics; assertions are for internal invariants.
- **Formats are versioned** and documented in `docs/formats/`; a layout change bumps the version and its doc.
- **The C header is generated** (`zig build bindings` writes `gabkit.h`), never hand-written.
- **Text:** no emoji or colour fonts, ever (no COLR/CBDT/sbix, no colour atlas); text symbols such as © ™ ♥ must
  render.
- **GabCore** (`~/ws/snkrx-deps/GabCore`) is read-only: never edit, commit, switch branches, pull or clean it.
- Comments only for non-obvious constraints. Do not touch unrelated code.

## Parallel work

- One git worktree per job, beside the main checkout, made with `~/ws/bin/gk-worktree-new <job> release-<version>`: it
  creates `~/ws/gabkit-<job>` on branch `<job>` from the release branch, links the large git-ignored inputs from the main
  checkout (read through such links, never write through or delete them) and seeds each `.zig-cache` from the warmest worktree, so the first build is incremental.
- Scratch output goes under the package's `artifacts/` (`ui/artifacts/` in the main checkout only), never
  `/tmp` or the agent scratchpad (RAM-backed here; GKIT-D140).
- Remove the worktree after its branch merges (`git worktree remove`, then delete the branch).

## Git

- Remote `origin` is `open-ssstudio/gabkit`. Features merge into the current `release-<version>` branch; only a verified
  release merges into `main` (stages above). The main checkout `~/ws/gabkit` stays on `main`. Commit or push only when asked.
- **GabKit owns the rain** (`host/src/env3d/rain.zig`, `host/src/gpu/wet3d.zig` and the wet-ground code in `pbr.frag`;
  `docs/3d.md` "Rain", owner decision GKIT-D221). Rain changes go into the current `release-<version>` branch like any other
  feature, and resss04 reviews the desktop look. A pull request from resss04 into that branch is still reviewed and merged by GabKit.
- One-line commit messages. Never stage `artifacts/`, `zig-out/`, `.zig-cache/` or anything secret.
