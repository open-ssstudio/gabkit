# Setup: adding GabKit to a game

Read this when you start a new game, add GabKit to a build, change the game's `build.zig`, build for Android, or work
on snkrx (C#).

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

Set `.minimum_zig_version = "0.17.1"`. `templates/minimal` is a complete game that fetches the tarball; `zig build
test-package` in GabKit packs a tarball and builds the template from it. `host/tests/consumer` is a consumer that uses
the path form.

## Getting modules in `build.zig`

```zig
const host = @import("gabkit_host");                       // the host package's build.zig: helpers below
const dep = b.dependency("gabkit_host", .{ .target = target, .optimize = optimize });
const gk_host = dep.module("gk_host");                      // the host: app, gpu, ui, text, agent, profiler, ...
const gk_devtools = dep.module("gk_devtools");              // tunables, commands, console
// The core and UI packages come from the host's own builder, with the host's own arguments, so there is one copy of
// each module in the binary:
const core = dep.builder.dependency("gabkit", .{ .target = target, .optimize = optimize });
const gabkit = core.module("gabkit");                       // umbrella: gabkit.Rng, gabkit.save, ...
const ui_dep = dep.builder.dependency("gabkit_ui", .{ .target = target, .optimize = optimize, .renderer = false, .text = true });
```

Use `core.module("gk_rng")` and the other single modules only when a module must not see the umbrella. Never call
`b.dependency("gabkit", ...)` a second time with other options (`.mesh = true` and so on): it builds a second copy whose
types differ from the host's, and you end up patching import tables. Ask for the option on the host dependency, or add
it to GabKit.

Build helpers on the imported host build script:

| Helper | Does |
|---|---|
| `host.addMobileApp(b, gk_host, game)` | Android shared library for a game module |
| `host.addAndroidApk(b, dep, .{ ... })` | Signed APK; `create_game` builds the game per ABI |
| `host.addMaterialShader(b, dep, .{ ... })` | A custom material: compiled shader module plus live reload source |
| `host.addShotGate(b, dep, .{ ... })` | `check-shots` and `approve-shots` steps |
| `host.gabkit_build.addAssets(b, core, .{ ... })` | Asset bake: packs and typed ids |
| `host.gabkit_build.addSpriteSet(b, core, .{ ... })` | Sprite set bake |
| `host.gabkit_build.addLocCatalog(b, core, .{ ... })` | Loc catalog and typed keys |
| `host.gabkit_ui_build.addUiBake(b, ui_dep, .{ ... })` | `.ui.zon` to `.uib` plus typed bindings |
| `host.addGame(b, .{ ... })` | Dev and release profiles plus the watcher (pending, below) |

## Host build options

The host package has these options. They default to on for Debug only. Pass them on the dependency in `build.zig` when
a profile needs another value; never per command.

| Option | Turns on |
|---|---|
| `agent-control` | `--gk-listen`, `gk-ctl`, dev tools (`gk_devtools`), live shaders |
| `profiler` | `host.profiler` zones, overlay, `gk-ctl profile`, budgets; off, every call is a no-op |
| `ui-hot-reload` | `host.ui_reload` |
| `asset-hot-reload` | `host.asset_reload`, `gk-ctl push` |
| `effekseer` | `host.efk` (default off) |

Code that uses a feature checks its flag at comptime: `host.profiler.enabled`, `host.ui_reload.enabled`,
`host.asset_reload.enabled`, `host.shader_reload.enabled`, `host.devtools.enabled`.

## A new game today (main)

Copy `templates/minimal` and rename it. Its `build.zig` makes an executable on desktop and `host.addMobileApp` for
Android; its `src/main.zig` is a `host.app.Callbacks(Game)` game. On Linux the template sets `exe.use_lld = true` and
`exe.use_llvm = true`. Give the game a fresh `.fingerprint` (Zig prints the value to use on the first build).

Split the code before it grows: a rules module (imports `gabkit` and `std`) with its own test step, and the game module
(imports `gk_host` and the rules). [recipes.md](recipes.md) has the build file.

<!-- pending: d0-dev-profile -->
## A new game with `addGame` (dev profile)

`host.addGame` gives a desktop game two fixed profiles and a watcher, so edits rebuild and relaunch in under a second.

| Profile | Mode | Dev tools and agent control |
|---|---|---|
| dev | Debug, Zig's own backend on Linux x86_64 | on |
| release | ReleaseSafe (`.release_optimize = .fast` for ReleaseFast), LLVM | off |

Steps: `zig build release`, `zig build dev` (the watcher), `zig build dev-build` (one dev build into `dev/bin`).
Options: `.name`, `.target`, `.create_game`, `.release_optimize`, `.step_prefix` (a second game in one `build.zig`).
The result has `.release`, `.dev`, `.dev_build`, `.dev_bin`, `.marker`, `.dev_dependency`, `.release_dependency`.

- `create_game` is called once per profile, so twice. It must not declare `b.option` or `b.step`: read options before
  `addGame` and capture them.
- `addGame` adds `gk_host` to the game module itself and panics if any module imports another `gk_host`. Take
  `gk_devtools` and the core package from the `dep` the callback gets.
- A step you add after `addGame` that reads a file the dev build reads must `dependOn(game.marker)`.
- Add `.gk-dev*/` to `.gitignore`.
- Android and iOS do not use `addGame` (it panics for them); keep `addMobileApp` and `addAndroidApk`.

The full contract is `docs/dev-loop.md`; the agent side is in [workflow.md](workflow.md).
<!-- /pending -->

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
