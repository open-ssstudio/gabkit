# Setup: adding GabKit to a game

Read this when you start a new game, add GabKit to a build, change the game's `build.zig`, build for Android, or host
GabKit from another language.

## Start from `templates/minimal`

`templates/minimal` in a GabKit checkout (or `gabkit/templates/minimal` in the unpacked release tarball) is the thing to copy: a complete game whose `build.zig` uses `host.addGame` on desktop
(the dev and release profiles, the watcher, `gk-ctl`) and `host.addMobileApp` / `host.addAndroidApk` for Android, and
whose `.gitignore` already ignores `.gk-dev*/`. Copy it, rename `.name`, take the fresh `.fingerprint` the first build
prints, then split rules from the client ([recipes.md](recipes.md) recipes 1 and 2). Its `src/main.zig` is a small
`host.app.Callbacks` game that allocates through `ctx.gpa`; a new game's loop is the engine App
([game-loop.md](game-loop.md)), which allocates through `engine.appOf(ctx).gpa` ([conventions.md](conventions.md) rule 8).

Also add to the game repo an `AGENTS.md` (its build commands, build gate, rules modules, and a pointer to this skill)
and a one-line `CLAUDE.md` containing `@AGENTS.md`.

## The package

Zig rejects `..` paths inside a fetched package, and the host and UI packages reach the core that way, so the repository
itself is not fetchable by URL. A game fetches the **release tarball** as one dependency named `gabkit_host`. The tarball
(`scripts/package.py pack`) is rooted at `host/`, with the core in `gabkit/` and the UI in `ui/`.

```sh
zig fetch --save=gabkit_host <url of the GabKit release tarball>
```

In a GabKit checkout (local development, sibling repos), point the dependency at `host/` with a path:

```zig
.dependencies = .{ .gabkit_host = .{ .path = "<gabkit checkout>/host" } }, // relative to the game's build root
```

Set `.minimum_zig_version = "0.17.1"`. `zig build test-package` in GabKit packs a tarball and builds the template from
it. `host/tests/consumer` is a consumer that uses the path form.

## `host.addGame`: the desktop profiles

```zig
const game = host.addGame(b, .{ .name = "mygame", .target = target, .create_game = createGame });
b.getInstallStep().dependOn(game.release_step); // the default step installs the release profile
game.installAssets(b, baked); // baked packs into `assets` and `dev/assets` (`baked` from `addAssets` in `createGame`)
```

| Profile | Mode | Dev tools and agent control |
|---|---|---|
| dev | Debug, Zig's own backend on Linux x86_64 (LLVM Debug elsewhere) | on |
| release | ReleaseSafe (`.release_optimize = .fast` for ReleaseFast), LLVM | off |

- Steps: `dev` (the watcher; `-- --no-run` never starts the game), `dev-build`, `check` (compile-only, `-fno-emit-bin`), `release`, `gk-ctl`, `gk-ctl-bin`, `gk-prof`, `gk-prof-bin` ([workflow.md](workflow.md)).
- The dev game runs from a per-build copy beside the install path, never from it. `game.installAssets(b, baked)` installs the baked `*.gkpack` into `dev/assets` and `assets` (asset root `"../assets"`; docs/dev-loop.md "Assets").
- `GameOptions`: `.name`, `.target`, `.create_game`, `.dependency` (default `"gabkit_host"`), `.release_optimize`,
  `.step_prefix` (a second game in one `build.zig`: `"tool-"` gives `tool-dev`, state in `.gk-dev-tool`; it prefixes `dev`,
  `dev-build`, `check`, `release`, `gk-ctl`, `gk-ctl-bin`, `gk-prof` and `gk-prof-bin`), `.check_step` (`?[]const u8`,
  default `"check"`: the compile-only step's name; `null` registers no top-level step, for a game with its own `check`, which
  then does `my_check.dependOn(game.check)`), `.host` (the host build options for both profiles, below).
- The result `Game` has `.dev`, `.release` (compile steps), `.dev_dependency`, `.release_dependency` (each profile's
  host package: `module("gk_devtools")`, `builder.dependency("gabkit", ...)`), `.dev_build`, `.marker`,
  `.release_step`, `.check` (the compile-only step, also when `check_step` is `null`) and `.dev_bin` (the install dir of
  the dev binary), and the method `installAssets`.
- `create_game(b, dep, target, optimize)` is called once per profile, so twice. It returns the game's root module with
  its own imports; `addGame` adds `gk_host` from `dep` and panics if any module imports another `gk_host`. It must not
  declare `b.option` or `b.step`: declare them in `build()` before `addGame` and keep the values in a file-level `var`
  the callback reads (the template's `build_options`). `addAssets` in it is fine: the second profile's identical call
  shares the first one's bake.
- Files the game reads beside its binary are installed twice: into `.bin` with `game.release_step.dependOn(...)` (so
  `zig build release` into a clean prefix runs), and into `game.dev_bin` with `step.dependOn(game.marker)` and
  `game.dev_build.dependOn(...)`. The template shows both.
- Android and iOS do not use `addGame` (it panics for them); keep `addMobileApp` and `addAndroidApk`.

Contract: `docs/dev-loop.md`.

## Getting modules in `build.zig`

```zig
const host = @import("gabkit_host");                       // the host package's build.zig: helpers below
const dep = b.dependency("gabkit_host", .{ .target = target, .optimize = optimize }); // or the dep create_game gets
const gk_host = dep.module("gk_host");                      // the host: app, engine, gpu, ui, text, agent, profiler, ...
const gk_devtools = dep.module("gk_devtools");              // tunables, commands, console
// The core and UI packages come from the host's own builder, with the host's own arguments, so there is one copy of
// each module in the binary:
const core = dep.builder.dependency("gabkit", .{ .target = target, .optimize = optimize });
const gabkit = core.module("gabkit");                       // umbrella: gabkit.Rng, gabkit.world, gabkit.save, ...
const ui_dep = dep.builder.dependency("gabkit_ui", .{ .target = target, .optimize = optimize, .renderer = false, .text = true });
```

Use `core.module("gk_rng")` and the other single modules only when a module must not see the umbrella. Never call
`b.dependency("gabkit", ...)` a second time with other options (`.mesh = true` and so on): it builds a second copy whose
types differ from the host's, and you end up patching import tables. Ask for the option on the host dependency, or add
it to GabKit.

Build helpers on the imported host build script:

| Helper | Does |
|---|---|
| `host.addGame(b, .{ ... })` | Desktop dev and release profiles, the watcher, `gk-ctl` steps (above) |
| `host.addMobileApp(b, gk_host, game)` | Android shared library for a game module |
| `host.addAndroidApk(b, dep, .{ ... })` | Signed APK; `create_game` builds the game per ABI |
| `host.addMaterialShader(b, dep, .{ ... })` | A custom material: compiled shader module plus live reload source |
| `host.addShotGate(b, dep, .{ ... })` | `check-shots` and `approve-shots` steps |
| `host.gabkit_build.addAssets(b, core, .{ ... })` | Asset bake: packs and typed ids |
| `host.gabkit_build.addSpriteSet(b, core, .{ ... })` | Sprite set bake |
| `host.gabkit_build.addLocCatalog(b, core, .{ ... })` | Loc catalog and typed keys |
| `host.gabkit_ui_build.addUiBake(b, ui_dep, .{ ... })` | `.ui.zon` to `.uib` plus typed bindings |

`host.examples` is for GabKit's own fixtures (no stability promise); a game never calls it.

## Host build options

The host package has these options; each defaults to on for Debug builds only (`effekseer` defaults off).
`host.addGame` owns the host dependency's arguments: the dev profile is Debug with `agent-control` on, so every row
below except `effekseer` is on there; the release profile (ReleaseSafe or ReleaseFast) has them all off. `GameOptions.host`
changes them for both profiles, never a `-D` flag: `.host = .{ .effekseer = true, .profiler = true }`. Its fields are
`effekseer` (default false), `profiler`, `capture`, `agent_control`, `check_revision`, `asset_hot_reload` and `ui_hot_reload` (`null`, the default,
keeps the profile's default; dev always has agent control on), and for the dev profile only `history_seconds` (the rewind
depth, default 30) and `history_mb` (the ring's cap, default 256; the host's `-Dhistory-seconds` / `-Dhistory-mb`). `.host = .{ .profiler = true, .capture = true, .agent_control = true }` keeps all three dev tools in release. Builds outside `addGame` (Android, tools) set
them on their own `b.dependency` call in `build.zig`, never per command.

| Option | Turns on |
|---|---|
| `agent-control` | `--gk-listen`, `gk-ctl`, dev tools (`gk_devtools`), live shaders (desktop only) |
| `profiler` | `host.profiler` zones, overlay, hardware counters, `gk-ctl profile`, budgets; off, every call is a no-op |
| `capture` | `--gk-capture`, `--gk-record`, the live `record` command and the `media_start` / `media_stop` steps; off, they exit 2 or fail the script load with `capture is not compiled into this build` (shots stay) |
| `ui-hot-reload` | `host.ui_reload` |
| `asset-hot-reload` | `host.asset_reload`, `gk-ctl push` |
| `check-revision` | The drawer checks that a UI or sprite layer's revision advanced whenever its contents changed (fingerprints every layer each frame) |
| `effekseer` | `host.efk` (default off) |

Code that uses a feature checks its flag at comptime: `host.profiler.enabled`, `host.ui_reload.enabled`,
`host.asset_reload.enabled`, `host.shader_reload.enabled`, `host.devtools.enabled`.

## Android

`host.addAndroidApk(b, dep, .{ .optimize, .native_step, .create_game, .assets, .identity })` builds a signed debug APK
for both ABIs (a `profile = .dev` app: arm64-v8a only unless `.abis` says otherwise). `create_game` gets `host.AndroidApkModules` and returns the game module built against
`modules.gk_host`. See `templates/minimal/build.zig` and `docs/host.md`.

- Android games are immersive by default (`.identity.system_bars = .immersive`: bars hidden until a swipe, drawing behind the
  cutout); `.visible` is the opt-out. `ctx.metrics.safe` covers the bars, cutout and mandatory gestures but **not the
  back-gesture strips**: for an edge drag read `host.gestures.insets()` and call `host.gestures.setExclusion(rects)` (drawable
  pixels, at most 8; Android honours the bottom 200 dp per edge, see `applied()`; cleared on a drawable size change, so set them
  again in `.resized`). Do not call `SDL_SetWindowFullscreen` on Android. `docs/host.md` "System bars, cutout and gesture
  exclusion".
- SDL's game thread has an 8 MB stack (ART's default is about 1 MB): still keep frames far below that. `Config.init_flags`
  drops `SDL_INIT_GAMEPAD`/`SDL_INIT_JOYSTICK` on Android until GKIT-78.

## Other-language hosts

A host in another language calls coarse GabKit services through the C ABI, using the generated `gabkit.h` (never
hand-written declarations; never edit the generated header). GabKit ships no bindings for a specific language. New games
are Zig. The header comes from `zig build bindings` (`zig-out/bindings/gabkit.h`); the libraries from `zig build abi` and
`zig build cross` (`zig-out/cross/android/<abi>/libgabkit.so`, arm64-v8a and x86_64 only; Debug by default, `-Dcross-optimize=safe` for libraries to ship).
