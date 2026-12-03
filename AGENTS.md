# GabKit agent guide

Rules for agents working **on** GabKit. Claude Code reads this through the `@AGENTS.md` import in `CLAUDE.md`; Codex
and opencode read it directly. A game that **uses** GabKit reads the consumer skill
[`.agents/skills/gabkit/SKILL.md`](.agents/skills/gabkit/SKILL.md) instead. The machine-wide doctrine
(`~/.config/opencode/AGENTS.md`) still applies; where the two overlap on workflow, the doctrine wins.

## What this is

GabKit is the Zig rewrite of Hexpion's C# framework GabCore, with no engine dependency. Games put all their rules in
Zig on GabKit; a host only renders, plays audio, samples input and binds platform SDKs. Consumers: **resss02**
(`~/ws/idle-001`, Zig logic, SDL3 host) and **snkrx** (`~/ws/snkrx-inspr`; its Zig game is on GabKit UI and the SDL3 host since 2026-11-19, and its C#
game stays as the parity reference on the C ABI and GabKit.Mono until snkrx deletes it). New games use an SDL3 host drawing through SDL's GPU API only (`docs/architecture.md` §2).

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
| Text engine internals: atlas, caches, fonts, fallback, licences, how bundled fonts are regenerated | `docs/text.md` |
| Gum-format runtime (`gum/`, used only by snkrx's C# parity reference) | `docs/gum-runtime.md` |
| Frame-by-frame sprites: sprite-bake, scale, `anim` players, host sprite loading | `docs/anim.md` |
| Particle effects: `.zon` format, modules, `particles.System`, hot reload, `fx-preview`, particles vs Effekseer | `docs/particles.md` |
| Localization: Lokate GabKit output, `gk-loc-bake`, `Catalog`, generated key enums, `gk_ui.LocBridge`, pseudo-locale | `docs/loc.md` |
| In-app purchase order coordinator (`gk_store`): wire contract, what the server must verify, fake store | `docs/store.md` |
| Account auth protocol core (`gk_auth`): session machine, PKCE, identity linking, wire contract | `docs/auth.md` |
| Motion: tween, punch, shake, sequences, UI binding (`gk_motion.Motions`, `Screen.applyMotions`) | `docs/motion.md` |
| Dev loop: build profiles (dev, release), `zig build dev` watcher, `.gk-dev/status.zon`, `--clean`, platform notes | `docs/dev-loop.md` |
| Shared entity parts (`gk_parts`): Body, Sprite, Health, Status, Lifetime, Steering, Hitbox | `docs/parts.md` |
| Touch controls (`gk_touch`): sticks and buttons from `Event.finger`, layout, ownership, edges, exclusion regions | `docs/touch.md` |
| Asset bake: asset root, import settings, ids, packs, `gk_assets`, incremental cache, `addAssets` | `docs/assets.md` |
| On-disk formats (config blob, save, recording, `.uib`, sprite set, locale blob, store order table, asset pack, pipeline cache) | `docs/formats/*.md` |

One home per fact: change the owning doc and link to it. If a doc disagrees with the code, the code wins; fix the doc in
the same change. A module the catalog has not built is "to port"; never describe an API that does not exist.

## Layout

| Path | What |
|---|---|
| `src/<module>/` | One named module per directory (`foundation`, `hash`, `rng`, `collections`, `numeric`, `io`, `config`, `save`, `flow`, `sequencing`, `motion`, `parts`, `ui_policy`, `touch`, `loc`, `anim`, `particles`, `store`, `auth`); `src/root.zig` is the umbrella `gabkit` |
| `src/abi/` | The C ABI: the only place `export fn` appears |
| `tools/bake`, `tools/bindgen` | Config baker CLI (`gk-bake`); generator of `gabkit.h` and `GabKit.g.cs` |
| `tools/loc-bake` | Localization baker (`zig build loc-bake`, `gabkit.addLocCatalog`): Lokate GabKit output to `.gkloc` blobs per locale, a typed key module and a missing-cell report |
| `tools/sprite-bake` | Sprite set baker (`zig build sprite-bake`, `gabkit.addSpriteSet`): frames or sheets to `.gkss`, atlas pages, typed Zig ids |
| `tools/asset-bake` | Unified incremental asset baker (`zig build asset-bake`, `gabkit.addAssets`): textures, audio, fonts, sprites, configs, loc, particles, UI to `.gkpack` packs, typed ids and generated sources; runtime in `src/assets` (`gk_assets`) |
| `tools/render-bench` | Device GPU benchmark (separate package) |
| `tools/combat-bench` | Combat performance gate (separate package): a portrait battle and a 480-enemy siege through the real UI and host drawer; `zig build check` (headless: goldens, zero allocation, caps) and `zig build bench` (RTX 3060 timing against `baselines/`) |
| `mono/` | GabKit.Mono (C# for MonoGame hosts) and its pixel-conformance app |
| `gum/` | Gum-format UI runtime, a separate package (baker, layout, raylib backend, bench, shot) |
| `ui/` | GabKit UI, a separate package: `src/` format, bake and runtime; `src/text/` the shaped text engine (`gk_ui_text`); `src/controls/` the controls (`gk_ui_controls`: `Controls`, `TextInput`); `render/` raylib backend and shaders; `tools/` importer, shot, bench, font pack, text demo |
| `host/` | SDL3 host package: callbacks, input, SDL GPU drawer, offscreen tools, example, the horde and army sprite demos, the motion demo (`tools/motion-demo.zig`, sources in `tools/motion/`), the shared Dear ImGui tool shell (`tools/imgui/`), the `anim-edit` sprite animation editor on it, the particle preview (`tools/fx-preview.zig`, example effects in `tools/fx/`), the UI controls gallery (`tools/controls-demo.zig`, sources in `tools/controls/`) the editor widgets demo (`tools/dataviews-demo.zig`, sources in `tools/dataviews/`) and the editor skin demo (`tools/editkit-demo.zig`, sources in `tools/editkit/`, icons from `tools/editkit-icons.zig`) |
| `tests/csharp/`, `scripts/` | C# smoke test; `csharp-smoke.sh`, `mono-conformance.sh` |

`gk_ui` core imports only std, `gk_hash`, `gk_motion` (easing and the `Motions` bank, which pulls in `gk_rng` and
`gk_numeric` for `dmath`) and `gk_ui_text_api`. raylib appears only in `render/` directories and tools,
behind a build option. HarfBuzz, FreeType, libunibreak and zstd appear only in `gk_ui_text`.

## Build and verify

Zig **0.17.1**. Build settings live in the build files: never vary `-D` options, `-O` modes or env per command, apart
from the release steps listed below, which every agent runs identically. Every build goes through `~/ws/bin/gk-build-gate`
(two machine-wide slots); a single warm step such as one `test-<module>` may use its fast lane `gk-build-gate --small`
(own slot, 4G cap).

### Stages (owner GKIT-D141)

Verify cheapest first. A later stage never runs per feature; each runs once per release, after the one before it passes.

| Stage | When | What runs |
|---|---|---|
| 1. Feature | each branch | The dev watcher (`zig build dev`, below) or a desktop build, plus only the steps covering the change: `test-<module>`, the touched package's own `test-*` step, and for visual work a desktop demo or `zig build shot` and `check-shots` where the package has a shot gate. Code that only exists on Android or iOS (JNI, Vulkan-on-Mali paths, platform bridges) uses `zig build cross` or an APK as its feature check. Nothing else: no full suite, `cross`, APK or bench |
| 2. Merge | after review | The feature merges into the current release branch `release-<version>` (worktree `~/ws/gabkit-release-<version>`); the reviewer reruns only the feature's steps |
| 3. Integration | every planned feature merged | The full suite below, once, on the release branch, desktop; fixes batched, then only the steps covering them |
| 4. Profile | after 3 | Desktop profiling and the combat bench (`check`, then `bench`); fix what is clearly expensive |
| 5. Emulator | after 4 | One Android build with x86_64 opted in, run on an x86_64 emulator: it starts, draws and takes input |
| 6. Device | after 5 | The arm64 build on the owner's phone and the device check (`host/tests/consumer/CHECK.md`) |
| Release | after 6 | Merge the release branch into `main`, tag `v<version>`, open the next `release-<version>` from it. `main` is always the last verified release |

A task whose result is a measurement (an optimisation) runs the combat bench or its own bench as its stage-1 check.

Full suite (stage 3), plus single steps for stage 1:

```bash
zig build test --summary all                 # root: every module (headless)
zig build test-<module>                      # one module
zig build test-sprite-bake                   # sprite baker: import, pack, scale
zig build test-asset-bake                    # asset baker: scan, cache, packs, incremental e2e, build helper
cd ui && zig build test-assets               # asset bake with a UI bundle (ui-bake)
cd host && zig build test --summary all      # SDL3 host, GPU drawer, agent control, tools
cd host && zig build test-anim-edit            # animation editor: manifest model, project discovery, pivots, headless UI shot and sessions
cd host && zig build test-android-build      # Android packaging helpers' unit tests (profile rules, ABIs): the stage-1 check for Android build changes
cd host && zig build test-android-gradle     # Android app builders (Gradle project, APK, symbols)
zig build test-package                      # release tarball (scripts/package.py) built from file:// in an empty cache: templates/minimal desktop (release and `dev-build`) and, with an Android SDK, the APK
zig build cross                              # libgabkit for Android (arm64, x86_64, armv7; API 29) and iOS, plus a compile-only Debug host with agent control for Android and iOS
cd gum && zig build test --summary all       # Gum runtime (test-core: no GL window)
cd ui && zig build test --summary all        # GabKit UI: format, bake, runtime, importer
cd ui && zig build test-text --summary all   # text engine and Unicode conformance
cd ui && zig build cross                     # text engine for Android and iOS
scripts/csharp-smoke.sh                      # C# against the real library
scripts/mono-conformance.sh [--bench]        # GabKit.Mono vs Gum.MonoGame pixels or per-frame cost (needs a GL desktop)
```

Profile (stage 4): `cd tools/combat-bench && zig build check` (headless replays, goldens, zero allocation, caps; no GPU)
and `zig build bench` (GPU timing on the RTX 3060 against `baselines/`, `VK_DRIVER_FILES` unset).

`test-package` in CI: pass `-Dpackage-android=yes` (the default `auto` silently skips the APK when `~/Android/Sdk/build-tools` is
missing; with `yes` a partial SDK, one without build-tools for example, fails hard), have network (every lazy dependency
is fetched into an empty cache) and expect about 1.3 GB of output under `zig-out/test-package/` while it runs. On success
the script deletes `cache`, `global-cache` and `stage` there and keeps the tarball and the log. `scripts/package.py pack`
refuses a tree with uncommitted or untracked changes under the shipped paths and stages only git-tracked files; `test`
(and `pack --allow-dirty`) warns instead.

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
- **Bindings are generated** (`zig build bindings`), never hand-written; never `[DllImport]` with marshalling.
- **Text:** no emoji or colour fonts, ever (no COLR/CBDT/sbix, no colour atlas); text symbols such as © ™ ♥ must
  render.
- **GabCore** (`~/ws/snkrx-deps/GabCore`) is read-only: never edit, commit, switch branches, pull or clean it.
- Comments only for non-obvious constraints. Do not touch unrelated code.

## After a merge to `main`

snkrx builds against this checkout's `zig-out` (bindings, desktop and Android libraries), which is not in git. After a
merge that touches `src/abi`, `mono/`, `gum/` or the cross targets, rebuild in `~/ws/gabkit`, then tell snkrx:

```bash
zig build abi bindings -Doptimize=ReleaseSafe
(cd gum && zig build -Doptimize=ReleaseSafe)
zig build cross
```

## Parallel work

- One git worktree per job, beside the main checkout, made with `~/ws/bin/gk-worktree-new <job> release-<version>`: it
  creates `~/ws/gabkit-<job>` on branch `<job>` from the release branch, links the large git-ignored inputs from the main
  checkout (`gum/artifacts`, `artifacts/packages`, `artifacts/nuget-http-cache`; read through those links, never write
  through or delete them) and seeds each `.zig-cache` from the warmest worktree, so the first build is incremental.
- Scratch output goes under the package's `artifacts/` (`ui/artifacts/`, `gum/artifacts/` in the main checkout only), never
  `/tmp` or the agent scratchpad (RAM-backed here; GKIT-D140).
- Remove the worktree after its branch merges (`git worktree remove`, then delete the branch).

## Git

- Remote `origin` is `gabins123/gabkit`. Features merge into the current `release-<version>` branch; only a verified
  release merges into `main` (stages above). The main checkout `~/ws/gabkit` stays on `main`. Commit or push only when asked.
- One-line commit messages. Never stage `artifacts/`, `zig-out/`, `.zig-cache/` or anything secret.
