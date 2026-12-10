# Agent workflow: build, drive, look, tune

Read this when you build and run the game as an agent: the dev loop and its compile check, driving the game with
scripts or `gk-ctl`, using the dev UI and tunables, taking screenshots, running the shot gate, or editing shaders,
screens and assets live. Each section gives the command and what output proves success. Contract: `docs/dev-loop.md`,
`docs/host.md` "Agent control", `docs/devtools.md`.

## The dev loop (`host.addGame` games)

A desktop game whose `build.zig` calls `host.addGame` ([setup.md](setup.md)) has two fixed profiles, **dev** (Debug,
Zig's own x86_64 backend on Linux, dev tools and agent control on) and **release** (LLVM ReleaseSafe, nothing
dev-only), and these steps:

| Step | Does |
|---|---|
| `zig build dev` | The watcher: rebuilds on save, relaunches the game when its binary or installed files changed, writes `.gk-dev/status.zon` |
| `zig build dev-build` | One dev build into `dev/bin` under the prefix (the watcher uses `.gk-dev/out`); agents wait on the status file instead |
| `zig build check` | Compile-only dev build (`-fno-emit-bin`): every error, no binary; the fastest check. `GameOptions.check_step` renames it, or is `null` for a game with its own `check` (then `my_check.dependOn(game.check)`) |
| `zig build release` | The release profile into `zig-out/bin` (the clean LLVM build CI and the reviewer use) |
| `zig build gk-ctl -- ARGS` | Builds gk-ctl from the GabKit dependency and runs it from the build root; every failure is exit 1 |
| `zig build gk-ctl-bin` | Installs `zig-out/bin/gk-ctl`; run that binary for scripted loops and exit codes |
| `zig build gk-prof-bin` | Installs `zig-out/bin/gk-prof`, so a loop does not rebuild per call |
| `zig build gk-prof -- ARGS` | The offline profiler on a capture, from the build root: `summary artifacts/f.gkprof` ([performance.md](performance.md)) |

**One watcher per worktree**, started once in the background, never through the build gate (it is long-running):

```sh
zig build dev                         # background; or: zig build dev -- -- --gk-listen  (args after the 2nd -- go to the game)
.gk-dev/gk-dev wait src/rules.zig src/main.zig   # after each batch of edits: every file you wrote, created or deleted
```

| Output of `wait` | Exit | Means |
|---|---|---|
| `{"ok":true,"build":13,"errors":[],...}` | 0 | A build that started after your last save succeeded; the game was relaunched if it changed |
| `{"ok":false,...,"errors":[{"file":...,"line":...,"column":...,"message":...}]}` | 1 | That build failed; fix the listed errors |
| `{"timeout":true,"build":...,"building":...}` | 2 | No such build finished in time (`--timeout SECONDS`, default 120) |
| usage text, or `cannot read the modification time ...` | 64 | Bad arguments (no file, unknown flag), or a file and its directory are unreadable |

- `wait` takes `save_time` = the newest of each file's `max(mtime, ctime)` + 10 ms and waits for `.started > save_time`
  and `.building == false`. Never compare against a later `date`: that is after the build that has your edit. A build
  running when you saved never qualifies.
- On a timeout the edit was outside the watched roots, in a directory created since the last configure, or the
  watcher is down or busy: never trust an older status. There is no touch-`build.zig` fallback (editing `build.zig`
  restarts the nested build, and `wait` answers that build).
- A step you add after `addGame` that reads a file the dev build reads must `dependOn(game.marker)`, or `wait` can pair
  your edit with a build that read the file earlier.
- **The game runs from a per-build copy** (`.gk-dev/out/dev/bin/.gk-run-NAME-BUILD`, a reflink where the filesystem has them),
  never from the install path, so the next build can replace the install path while the game runs. It sits beside the
  install path, so `../assets` and files beside the binary still resolve; it is deleted when the game exits. The
  relaunch watches the whole install tree (`dev/bin` and `dev/assets`), so a rebaked pack relaunches the game.
- `zig build dev -- --no-run` (or `gk-dev --no-run`) builds, watches and writes `status.zon` but never starts the game:
  use it when you only want compile checks, or when you start the game yourself.
- Do not run one-shot `zig build` for the dev profile. `zig build dev -- --clean` restarts from an empty dev cache when
  an incremental build looks wrong. One watcher per build root; a second exits. Stop it by PID when you finish.
- `.gk-dev/status.zon` holds `.build`, `.ok`, `.errors` (`.file`, `.line`, `.column`, `.message`), `.bin`,
  `.finished`, `.started` (wall-clock ns), `.restart` and `.building`.
- The watcher starts the game with `GK_DEV_STATUS` set to that file. A dev-profile game shows `build N running`, `build N
  ok` or `build N failed: file:line: message` in the dev toolbar's build slot, and logs results under the console
  category `build`; outside the watcher it shows `no dev build`.
- Runtime files (saves, logs) go under `SDL_GetPrefPath` or `.gk-dev/data`, never beside the dev binary (`game.dev_bin`).
- **Live restart with state** (engine games, `dev-loop.md` "Live restart with state"): a rebuild restarts the game at the
  same tick with its World migrated to the new type; the watcher passes `--gk-restore .gk-dev/restart/NAME.gkimg`. The
  log lists every field the restore reset (`live restore: PATH reset to its default`), added, dropped or converted; the
  overlay shows the resets (`docs/migrations/0.1.0.md` section 6). Every launch runs the game's `start` first (registrations survive a restart), then the image
  overwrites only what it holds: a new field (or a container `start` sizes) keeps what `start` gave it. Build
  World-derived plugin state, and ids into restored containers, in a plugin's `ready` hook (the game module has none),
  which sees the restored World. `gk-ctl fresh` (or F5 in the game) starts a fresh World. After a crash the next start repeats the same image; a
  held tick failure restarts from the World before that tick, rebuilt from the rewind history (with history off the image
  holds the failed tick's partial effects and the log warns). gk-ctl re-attaches by itself (new discovery file).
- **Rewind** (engine games, `dev-loop.md` "Rewind", `formats/history.md`; on under `zig build dev` or `--gk-listen`,
  `--gk-history SECONDS` elsewhere, `Config.history = null` per game off): the last 30 s of the World can be put back and
  replayed. Recipe 17 in [recipes.md](recipes.md) is the whole bug loop.
  - `gk-ctl rewind T` (or `-N` ticks; the console's `rewind T`, the toolbar's **Back**) pauses **in history**;
    `gk-ctl step N` replays ticks from the log; `gk-ctl replay-to T|head` (console `replay [T]`) replays forward, paused;
    `gk-ctl resume` (or Play, or **Live** to go to the head) leaves history. `get engine` has `history {on, from, head,
    cursor, in_history}`.
  - **In history only `draw` runs.** Input steps (`tap`, `key`, `text`, `run FLOW.zon`, ...) reply `wrong_state`. `resume`,
    a headless tick and a World edit that applied (`gk-ctl world set|spawn|despawn`, the World panel) **branch**: the
    future after the cursor is dropped and `resume` replies `branched_at`.
  - **Dev-tools writes do not branch.** A game command that changes the World is undone (the World goes back to the
    cursor's); a World tunable waits and applies when Play branches. The carried log is never dropped by them. A game that
    wants a tuned value to take effect in a replayed run must branch first.
  - **No `rewound` hook.** Plugin and game state derived from the World (an index, UI motions, particles) is not rewound:
    rebuild it, or expect it stale after a rewind. Audio is muted in replay and stops the voices a replay started.
  - **A World tunable must be a plain World field** (a struct beside the tables; `pub const tune` on its type): the
    engine registers those. A tunable a game registers by hand into container storage (a table row, a list) is only caught
    by the World hash when it applies. Settings outside the World (audio, render) never touch history.
  - The bug loop: rewind to before the bug, fix the code, save (the live restart carries the cursor World and the log),
    then `gk-ctl replay-to head`: the old inputs run on the new code. The reply's `diverged` names the first interval
    where the run changed (`by: "hash"`; `check_skipped` says why when a World type changed or a repro came from another
    build); `--stop-on-diverge` stops there, a logged edit that no longer applies stops it (`stopped`).
  - Run `gk-ctl history verify` once per game: `deterministic: false` means the game reads state outside the World (a
    global, the clock, a platform random), and `mismatch.paths` name the fields. `replay-to T --check` does the same
    against each image it passes. `gk-ctl history diff T` compares an image with now; `gk-ctl history [--hashes]` shows
    the window.
  - `gk-ctl history save NAME` writes `<--gk-out dir>/world/NAME.gkimg` (every image and the whole log). Another session
    opens it with `game --gk-restore FILE --gk-listen` (paused at the oldest image; the dev binary from `zig build
    dev-build`) and runs `replay-to head`, on that build or a fixed one.

Without `addGame` (Android, older games), build with the game's own steps and read the summary. Use the settings in
`build.zig`; never add `-Doptimize` or feature flags per command. Run heavy builds through the machine's build gate if
it has one.

Android has the same two profiles as two apps in `build.zig`: `host.addAndroidApp(b, dep, .{ .profile = .dev, .host = .{ ... }, ... })`
next to the release app (its own application id and `symbols_dir`). The dev APK is debuggable with live control on; drive it with
`gk-ctl --adb PACKAGE COMMAND` (or `zig build <step> -- COMMAND` on a step wired to `app.gk_ctl`): `wait-ready`, `shot FILE`, `profile 60`.
It needs `adb` and a debuggable build (`run-as` reads the discovery file); `ANDROID_SERIAL` picks the device. A release app refuses
agent control and capture. A dev app builds arm64-v8a only (a phone; add `.abis = &.{ .arm64_v8a, .x86_64 }` to run it on an emulator), a release app both. There is no watcher: rebuild, reinstall and relaunch. `docs/host.md` "Android dev loop".

## Drive the game with a script

```sh
game --gk-script flows/shop.zon --gk-headless --gk-out artifacts/shots
```

- Exit 0: every step passed. Exit 2: a step failed (stderr: `script <file> step <n> (<kind>): <reason>`), the script did
  not parse, a flag is invalid, or the Debug allocator found a leak. Exit 1: a startup or runtime failure (no GPU). An
  engine hook that returns an error ends a script run with a failure exit, logged as `engine: tick hook of game failed:
  <Error>`.
- `--gk-headless` renders offscreen (lavapipe on Linux). A script implies a fixed step; `--gk-fixed-step HZ` sets one
  without a script. `--gk-window WxH` (64..16384) sets the starting window size, so headless shots are WxH (a layout
  check at another size). `--gk-seed N` sets the run seed. `--gk-record flows/draft.zon` records play into a script.
- Steps: `wait_frames`, `wait_seconds`, `tap`, `long_press`, `drag`, `hover`, `wheel`, `finger_down`, `finger_move`, `finger_up`, `finger_cancel`, `fingers`, `pinch` (need `Config.fingers`), `key`, `key_raw`, `text`,
  `wait_until`, `expect` (`.visible`, `.text`, `.budget`, `.world`, `.query`; a World query registered with `engine.worldQuery`
  takes an optional argument: `.query = .{ .name = "rune_ready", .arg = .fire }`), `shot`, `call`, `log`, `capture`,
  `media_start`, `media_stop`, `quit`. Format:
  `docs/formats/agent-script.md`.
- A game that scripts or benches at another rate than it plays at sets `Config.fixed_step` (Hz): `--gk-script`,
  `--gk-record` and `--gk-capture` then tick at it, and `--gk-fixed-step N` still overrides it.
- Video and audio of a run: `.{ .media_start = .{ .dir = "clips/a" } }` ... `.media_stop` in a script, or `--gk-capture DIR`
  for the whole run, write `frame_000000.png`, ... (every drawn frame; `.every = N` keeps each Nth) and `audio.wav`
  (the mixer, mixed offline at the fixed step) under `--gk-out`. Same seed, same bytes. Start it before the sound starts;
  the render plugin (or your `captureFrame` call) draws the images. Capture and `--gk-record` are compiled by the `capture`
  host option (Debug default, off in release; `.host = .{ .capture = true }` keeps it); without it they exit 2. Details: `docs/host.md` "Capture video and audio".
- With the engine App, the `engine.ui` plugin registers attached screens with agent control and `engine.render`
  captures the frame. With host callbacks, register each screen (`ctx.agent.addScreen(null, &screen)`) and call
  `host.agent.captureFrame(ctx, &drawer, display)` after presenting. Give every node a script touches a stable name.
- Expose values with `agent.registerQuery(name, game, fn)` and actions with `agent.register(name, game, fn)`, where
  `agent` is `ctx.agent` on `host.app.Context` (callbacks) or `engine.host(ctx).?.agent` in an engine game (null
  without a window, so guard it: `if (engine.host(ctx)) |hc| try hc.agent.registerQuery(...)`). An engine game never
  calls `addScreen`: `engine.ui` attach registers its screens.
  A failing action writes its reply with `host.agent.Agent.writeFailure(w, code, message, hint)`.
- A phone layout on desktop: `--gk-device iphone_x[:landscape]` (window size, safe and gesture insets, DPI of a phone preset;
  see `device_presets.zig` for the names) or `--gk-safe-area L,T,R,B` in window points, with `--gk-headless` for a shot. Live:
  `gk-ctl call device NAME`, `gk-ctl call safe_area L,T,R,B`; `gk-ctl get metrics` shows `safe` and `safe_source`. The layout
  check for a notch is a shot at `iphone_x` and `iphone_x:landscape`, not only the default window.
- Prefer node paths over coordinates. A passing script is not a visual check: open the shot.

## Drive a running game (gk-ctl)

Start the dev game listening (`zig build dev -- -- --gk-listen`; add `--gk-headless --gk-fixed-step 60` without a
display) or any Debug build with `--gk-listen`. In a game repo run `zig build gk-ctl-bin` once, then from the build
root:

```sh
zig-out/bin/gk-ctl wait-ready                 # blocks until the game answers
zig-out/bin/gk-ctl tree --depth 3             # UI node paths
zig-out/bin/gk-ctl tap Shop/Buy               # also: long-press, drag, hover, wheel, finger down|move|up|cancel N TARGET, pinch CENTER FROM TO, key (key F1, key escape), text
zig-out/bin/gk-ctl world get battle.wave      # also: set, find, count, list, spawn, despawn, snapshot save|load, hash
zig-out/bin/gk-ctl expect text Shop/Gold 120  # assert
zig-out/bin/gk-ctl expect query rune_ready fire  # a World query (engine.worldQuery), with its argument when it takes one
zig-out/bin/gk-ctl shot artifacts/shop.png    # capture the presented frame (any size up to 64 MiB of PNG)
zig-out/bin/gk-ctl query gems                 # a registerQuery value
zig-out/bin/gk-ctl get engine                 # engine App: ticks, seed and seed_source, paused, the held failure
zig-out/bin/gk-ctl pause                      # then: step 10, speed 4, resume
zig-out/bin/gk-ctl rewind -120                # back 120 ticks, paused in history; replay-to head, history verify (above)
zig-out/bin/gk-ctl logs 50                    # the game's recent log lines
zig-out/bin/gk-ctl run flows/shop.zon         # a whole script against the live game
zig-out/bin/gk-ctl quit
```

- Exit codes: 0 ok, 1 usage, 2 an error reply (a failed step or expect), 3 no game or no reply. `zig build gk-ctl --
  ARGS` maps all of them to 1 and pays a configure per call.
- `gk-ctl key NAME` takes `app.Key` names (`escape`, `enter`, ...) and, sent as raw keys, `f1` to `f24`, `up`, `down`,
  `pageup`, `pagedown`, `insert`, `tab` and `space`, in any case; a script's `key_raw` step takes the SDL keycode and modifier bits instead.
- A failed reply carries `error`, `code` and `hint`; branch on `code` (`not_found`, `expect_failed`, `unauthorized`,
  ...), never on the text (`docs/formats/agent-control.md`).
- The discovery file is in the game's `--gk-out` directory (default `artifacts`); pass `--dir` when the game ran from
  another directory. In a GabKit checkout, `cd host && zig build gk-ctl` builds the same client.
- An engine hook that fails under `--gk-listen` pauses the run instead of ending it: `gk-ctl hello` says `paused` and
  names the failure, `gk-ctl resume` runs on.

## Dev UI and tunables

Built when the host option `agent-control` is on (the dev profile; Debug by default). With the engine App the
`engine.devtools` plugin owns the `Dev`; with host callbacks the game owns one (recipes in [recipes.md](recipes.md)).

The dev UI is a thin shell (menu bar, toolbar, status bar) and four floating windows: **Tunables**, **Profiler**,
**World** (browse and edit the engine game's World by path: fields, tables and lists, one node at a time) and **Console**. It draws over the game, which stays fullscreen.

| Key | Does |
|---|---|
| F1 | Show or hide the shell and every open window (`dev.init(gpa, .{ .toggle_keys = &.{ .f1, .ctrl_p } })` picks others, no SDL event filter needed) |
| backtick | Open or close the Console (alone over the game when the shell is closed) |
| Ctrl+S | Save overrides to `tune/overrides.json` (`--tune-file PATH` for another file) |
| Ctrl+F | Raise Tunables and focus its search |
| Esc | Leave a text field; close a Console shown alone |

- Windows drag by the title bar, resize from any edge, fold and close; View reopens them. Drop a window on another's title
  bar to make tabs, or within 40 px of the left, right or bottom edge to snap it into a column that follows the canvas;
  the free middle stays the game and a press reaches it only outside every window. The layout persists in
  `devtools-windows.json` beside the overrides file (version 3; a version-2 file reads as all floating).
- **A window of your own:** `try dev.window("director", .{ .title = "Director", .rows = 12 }, &game, draw)` after `init`
  and before the shell first opens, with `fn draw(game: *Game, rows: *gk.Rows) void` calling `rows.text("Wave {d}", .{n})`,
  `rows.value("Rate", &game.rate)` (bool, integer, float or enum; `rows.valueIn(label, ptr, .{ .min, .max, .step })`) and
  `if (rows.button("Skip")) ...` (true once after the click). Up to 8 windows and 64 rows each, allocated once. The callback
  runs only while the window is open, at most 10 times a second or at once after input, so keep the state in your own
  fields. Without `agent-control` the call is an empty stub that never refers to the callback. Not for ImGui-style
  immediate layouts: rows only.
- The toolbar has pause, step, speed, **Back** (one tick; Shift: one image) and **Live** when the rewind history is on,
  the quality tier (`dev.onQuality(context, callback)`), capture, save and the build slot. The status bar shows fps,
  frame time, Work, Wait, `GPU~` and allocations, and `hist 30 s | 3410 / 3600 | IN HISTORY` while rewound.
- The **Console** log is a ring of 256 entries with categories `tune`, `cmd`, `agent`, `game`, `engine`, `build`. Write
  to it with `dev.log(text)` or `dev.logAs(.warn, .engine, text)`; route `std.log` there with
  `pub const std_options: std.Options = .{ .logFn = host.agent.logFn };`. Shader reload errors land there too.
- Console commands: `set fog.density 0.6`, `get fog.density`, `reset fog`, `reset *`, `save`, `help`, and game
  commands registered with `dev.command(name, handler, context, .{ .doc, .args })` (the handler's first parameter is
  the context pointer: `docs/migrations/0.1.0.md` section 1), and with the rewind history `rewind T` and `replay [T]`.
- A tunable is a field of a plain struct with `pub const tune = .{ .field = .{ .min, .max, .step, .unit, .doc } }`
  (`.color`, `.skip` also), registered with `host.tune.register(&dev, "group", &settings)` before the dev tools attach.
  In an engine game a World field whose type declares `pub const tune` joins the Tunables window with no registration
  (the walk covers plain struct fields, not tables, lists, arrays, unions or packed structs; a packed type with `tune` is
  a compile error).
  The game reads its own fields; the host applies edits at the frame boundary before ticks.
- From an agent: `gk-ctl set combat.damage_scale 1.5`, `gk-ctl get tune`, `gk-ctl call tune.save`, `gk-ctl call give_xp
  500`. A script uses `.{ .call = .{ .name = "tune.set", .args = "fog.density 0.6" } }`; it needs no `--tune-file` (the
  edit stays in memory and applies at the next frame boundary), and a script that calls `tune.*` where the dev tools are
  not attached fails with a message that says so.
- **Play-test mark**: F8, the console command `mark NOTE...` and `gk-ctl mark NOTE...` save one folder,
  `artifacts/playtest/<UTC time>-<note words>/`, with `mark.json`, `shot.png`, `state.gkimg` (the rewind history as a repro
  file; `gk-ctl history save` writes the same file) and `tunables.txt` (the changed tunables). Use it to hand a person or
  another agent "this felt wrong, here". `mark.json` has the tick; after `--gk-restore`, `replay-to` it. `docs/devtools.md` "Play-test mark".
- **Bookmarks**: `gk-ctl bookmark save NAME` (or the toolbar's Bookmarks window, or the console's `bookmark save NAME`) names a state;
  `gk-ctl bookmark jump NAME` reopens it in place, paused in history, so a mechanic can be tried again from the same moment.
  A file from another build's World layout says so and does not load. `docs/devtools.md` "Bookmarks".
- **Console completion**: the prompt lists fuzzy, case-insensitive matches for command names, tunable paths, enum values and
  the enum or bool arguments of game commands; Tab takes one; a failed line logs `Did you mean: ...`.
- **Cheats for play-testing**: when you build a mechanic, register the commands and tunables that reach it (give, set level,
  skip time, spawn, win, lose, god mode, multipliers) in the same change, writing the World in the handler: [recipes.md](recipes.md) recipe 19.
- A tuned rules value changes the run: mark it non-replayable in `dev.onTouch(context, callback)` when replays matter.
- Under `engine.headless` the devtools plugin is inert: `register` works and tunables can be read, nothing attaches,
  so the game needs no headless guard.

## Screenshots and the shot gate

- One-off: a script `shot` step (`.{ .shot = "title.png" }`, written under `--gk-out`) or `gk-ctl shot FILE`.
- Gate: `host.addShotGate` (see [recipes.md](recipes.md)) adds two steps.

```sh
zig build check-shots     # render each scene headless, compare with shots/approved/<tier>/<scene>.png
```

| Result | Means |
|---|---|
| no output, exit 0 | every scene matches |
| `FAIL <tier>/<scene>: N of M pixels over delta E ...` | changed; read `zig-out/shots/diff/<tier>/<scene>.png` (pink = changed) and `zig-out/shots/current/<tier>/<scene>.png` |
| exit 2, missing approved shot | a new scene or tier; the owner approves it |

- `zig build approve-shots` copies the current renders over the approved set. Only the owner runs it; an agent never
  does.
- Renders run on lavapipe (`GK_REQUIRE_SOFTWARE_GPU=1` makes a render fail on any other device), so they repeat.
- A script scene's `shot` step must be named `<scene>.png`. Files the game reads at run time go in `.assets` or `.inputs`,
  or the render is not re-run when they change.

- A game with effects (particles, beams, bolts) adds the engine's `gallery` plugin (dev builds only) and a gate for its stills:
  see "Effect gallery" below.

## Effect gallery

Preview an effect at one moment of its life: `try app.add(engine.gallery)`, then in `start`
`try ctx.get(engine.gallery).?.add(.{ .name = "sparks", .length = 1.6, .still = 0.35, .userdata = &fx, .draw = drawFx })`. `draw(userdata, f, t)`
draws the scene at the gallery's clock time `t` into the frame; with `particles.stateless.emit(..., t, ...)` and `gpu.Beam` or
`gpu.Bolt` with `.time = t` it is a pure function of `t`, so a still is exact. A scene that keeps state gives `init` and `tick` too
(the plugin rebuilds it for any time; keep its state in `userdata`, the plugin never writes the World, and `init(userdata)` and
`tick(userdata, t)` take no `Ctx`). No `length` wraps at 600 s, which suits a looping effect; `still` is inside `length`. The plugin is compiled out of release
builds (`add` stays, so no guard). A scene name has no `/` or `..`: it is the file name of its still.

- Window keys: Left and Right (scene), Space (pause), `,` and `.` (step a frame), Down and Up (scrub), Home (restart), H (hide the text).
  `--gallery-scene NAME --gallery-time T --gallery-paused` start on a scene.
- `gk-ctl gallery list | scene NAME|next|prev | time T | step [N] | pause | resume | show NAME [T] | shot [PATH] | shots [DIR]`
  (a game started with `--gk-listen`). `gallery shots` shows every scene at its `still` time twice, with another time between, writes
  `DIR/SCENE.png` and fails (exit 2) when the two stills of a scene differ.
- Gate: `host.addShotGate(b, dep, .{ .exe = dev_exe, .name = "gallery", .scenes = host.galleryShotScenes(b, &.{ "sparks", "bolt" }),
  .tiers = &.{.{ .name = "gallery" }} })` adds `check-shots-gallery`; the owner approves a new scene list with `approve-shots-gallery`,
  an agent never does. Details: `docs/dev-loop.md` "Effect gallery", `docs/shot-gate.md` "Gallery stills".
- Example: `cd host && zig build gallery-demo` (seven scenes, source `host/tools/gallery-demo.zig`).
- A UI clip as stills: `.scenes = host.clipShotScenes(b, .{ .clip = "intro", .times = &.{ 0, 0.1, 0.4 } })` in a gate of its own (`.name`) makes one
  scene per time, each a script of the `clip` step (`.{ .clip = .{ .action = .seek, .name = "intro", .at = 0.1 } }`, which poses the clip and holds it
  paused), a `wait_frames`, and the `shot`. A new clip needs the owner's `approve-shots-NAME`. Look first with `gk-ctl ui clip seek intro 0.1` and
  `gk-ctl shot`. `docs/shot-gate.md` "Clips as stills".

## Live shader reload

For a sprite material (custom ones from `host.addMaterialShader`, and the built-in one), a post effect's `FullscreenPipes` or
GabKit's own post, 3D and UI shaders, in a dev desktop build (live shaders are compiled out on Android, iOS and release): in
an engine game the render plugin already watches every material whose `NAME.frag` sits beside its compiled folder; for the
rest use `host.shader_reload.Reload` (recipe in [recipes.md](recipes.md)), run the game, edit the `.frag` and save.

- Post effect: `ctx.get(engine.render).?.shaders.watchPipes(&pipes, "path/to/effect.frag")` where the effect is set up.
- GabKit's shaders: `...shaders.watchBuiltins(.{ .post = true, .scene3d = true, .ui = true })`.

- Success: the frame changes within about a second; the console logs `name: reloaded in N ms`; `gk-ctl get shaders`
  shows no `error`.
- Failure: the old shader keeps drawing; the console, the log, `diagnostic()` and `gk-ctl get shaders` give file, line
  and message.
- Not reloaded: the fog compute shaders, environment, impostor and Effekseer shaders, vertex layouts, sampler or uniform counts.
- Commit the compiled outputs with `zig build -Dregenerate-materials=true` once the look is final (this one option is
  meant to be passed per command: it writes the compiled shaders into the source tree).

## UI hot reload

Debug builds with `host.ui_reload` load screens from the `.ui.zon` sources ([ui.md](ui.md)). Edit a `.ui.zon`, save, wait
about two seconds, then `gk-ctl expect` or `gk-ctl shot`. A failed bake keeps the old screen and logs `ui_reload:` with
the file, line and field.

## Asset hot reload

With `host.asset_reload` (Debug), an edited file under the asset root is rebaked and reloaded without a restart. On a
device: `gk-asset-bake SRC OUT && gk-ctl push OUT/main.gkpack`. Details: `docs/assets.md` "Hot reload (A3)".

## Profiling

See [performance.md](performance.md): the Profiler window, `gk-ctl profile`, captures, `gk-prof`, budgets.
