# Setup: adding GabKit to a game

Read this when you start a new game, add GabKit to a build, change the game's `build.zig`, build for Android, or work
on snkrx (C#).

## Start from `templates/minimal`

`templates/minimal` in GabKit is the thing to copy: a complete game whose `build.zig` uses `host.addGame` on desktop
(the dev and release profiles, the watcher, `gk-ctl`) and `host.addMobileApp` / `host.addAndroidApk` for Android, and
whose `.gitignore` already ignores `.gk-dev*/`. Copy it, rename `.name`, take the fresh `.fingerprint` the first build
prints, then split rules from the client ([recipes.md](recipes.md) recipes 1 and 2). Its `src/main.zig` is a small
`host.app.Callbacks` game; a new game's loop is the engine App ([game-loop.md](game-loop.md)), and its allocations go
through `ctx.gpa` ([conventions.md](conventions.md) rule 8), not the template's `c_allocator`.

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
.dependencies = .{ .gabkit_host = .{ .path = "../gabkit/host" } },
```

Set `.minimum_zig_version = "0.17.1"`. `zig build test-package` in GabKit packs a tarball and builds the template from
it. `host/tests/consumer` is a consumer that uses the path form.

## `host.addGame`: the desktop profiles

```zig
const game = host.addGame(b, .{ .name = "mygame", .target = target, .create_game = createGame });
b.installArtifact(game.release); // the default step installs the release profile
```

| Profile | Mode | Dev tools and agent control |
|---|---|---|
| dev | Debug, Zig's own backend on Linux x86_64 (LLVM Debug elsewhere) | on |
| release | ReleaseSafe (`.release_optimize = .fast` for ReleaseFast), LLVM | off |

- Steps: `dev` (the watcher), `dev-build`, `release`, `gk-ctl`, `gk-ctl-bin` ([workflow.md](workflow.md)).
- `GameOptions`: `.name`, `.target`, `.create_game`, `.dependency` (default `"gabkit_host"`), `.release_optimize`,
  `.step_prefix` (a second game in one `build.zig`: `"tool-"` gives `tool-dev`, state in `.gk-dev-tool`).
- The result `Game` has `.dev`, `.release` (compile steps), `.dev_dependency`, `.release_dependency` (each profile's
  host package: `module("gk_devtools")`, `builder.dependency("gabkit", ...)`), `.dev_build`, `.marker`,
  `.release_step` and `.dev_bin` (the install dir of the dev binary).
- `create_game(b, dep, target, optimize)` is called once per profile, so twice. It returns the game's root module with
  its own imports; `addGame` adds `gk_host` from `dep` and panics if any module imports another `gk_host`. It must not
  declare `b.option` or `b.step`: read options before `addGame` and capture them.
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

The host package has these options. They default to on for Debug only (`addGame`'s dev profile turns agent control
on). Set them on the dependency in `build.zig` when a profile needs another value; never per command.

| Option | Turns on |
|---|---|
| `agent-control` | `--gk-listen`, `gk-ctl`, dev tools (`gk_devtools`), live shaders (desktop only) |
| `profiler` | `host.profiler` zones, overlay, hardware counters, `gk-ctl profile`, budgets; off, every call is a no-op |
| `ui-hot-reload` | `host.ui_reload` |
| `asset-hot-reload` | `host.asset_reload`, `gk-ctl push` |
| `effekseer` | `host.efk` (default off) |

Code that uses a feature checks its flag at comptime: `host.profiler.enabled`, `host.ui_reload.enabled`,
`host.asset_reload.enabled`, `host.shader_reload.enabled`, `host.devtools.enabled`.

## Android

`host.addAndroidApk(b, dep, .{ .optimize, .native_step, .create_game, .assets, .identity })` builds a signed debug APK
for both ABIs. `create_game` gets `host.AndroidApkModules` and returns the game module built against
`modules.gk_host`. See `templates/minimal/build.zig` and `docs/host.md`.

## C# games (snkrx)

- Rules stay in C#; coarse services run in Zig behind the C ABI. Reference GabKit.Mono (`mono/GabKit.Mono`), which carries
  the generated bindings (`GabKit.g.cs`). Never hand-write P/Invoke.
- The game builds against `~/ws/gabkit/zig-out` (bindings, desktop library, `zig-out/cross/android/<abi>/libgabkit.so`).
  After a GabKit merge those are rebuilt in the GabKit checkout; if bindings look stale, ask the GabKit side to rebuild
  rather than editing generated files.
- Gum-format screens bake with `gum/scripts/snkrx-bake.sh` (its header documents `SNKRX_TEXT_SCALES`,
  `SNKRX_EXTRA_TEXTURES` and `--cs-namespace`).
- snkrx is being ported to Zig and SDL3; GabKit.Mono is legacy.
