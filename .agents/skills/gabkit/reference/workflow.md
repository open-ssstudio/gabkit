# Agent workflow: build, drive, look, tune

Read this when you build and run the game as an agent: waiting for a build, driving the game with scripts or `gk-ctl`,
using the dev UI and tunables, taking screenshots, running the shot gate, or editing shaders, screens and assets live.
Each section gives the command and what output proves success.

## Build and wait

On main, build with `zig build` (or the game's own step) and read the summary. Use the build settings in `build.zig`;
never add `-Doptimize` or feature flags per command. Run heavy builds through the machine's build gate if it has one.

<!-- pending: d0-dev-profile -->
With `host.addGame`, run one watcher per worktree in the background and wait on it after each batch of edits:

```sh
zig build dev                      # in the background: watch, rebuild, relaunch the game
.gk-dev/gk-dev wait src/rules.zig src/main.zig   # every file you wrote, created or deleted
```

| Output | Exit | Means |
|---|---|---|
| `{"ok":true,"build":13,"errors":[],...}` | 0 | A build that includes your edits succeeded; the game was relaunched if the binary changed |
| `{"ok":false,...,"errors":[{"file":...,"line":...,"message":...}]}` | 1 | That build failed; fix the listed errors |
| `{"timeout":true,...}` | 2 | No build with your edits finished in time (`--timeout SECONDS`, default 120) |

- Never trust a status older than your edits; `wait` compares file times for you. Do not `touch build.zig` to force a
  build.
- `zig build dev -- --clean` discards the dev cache when an incremental build looks wrong. Arguments after a second
  `--` go to the game: `zig build dev -- --clean -- --gk-listen`.
- One watcher per build root; a second one exits. Stop it by its PID when you are done. Leave nothing running.
- `.gk-dev/status.zon` holds `build`, `ok`, `errors`, `bin`, `started`, `finished`, `building`.
<!-- /pending -->

## Drive the game with a script

```sh
game --gk-script flows/shop.zon --gk-headless --gk-out artifacts/shots
```

- Exit 0: every step passed. Exit 2: a step failed (stderr: `script <file> step <n> (<kind>): <reason>`), the script did
  not parse, a flag is invalid, or the Debug allocator found a leak. Exit 1: a startup or runtime failure (no GPU).
- `--gk-headless` renders offscreen (lavapipe on Linux). A script implies a fixed step; `--gk-fixed-step HZ` sets one
  without a script.
  `--gk-seed N` sets `ctx.agent_seed`. `--gk-record flows/draft.zon` records play into a script.
- Steps: `wait_frames`, `wait_seconds`, `tap`, `long_press`, `drag`, `hover`, `wheel`, `key`, `key_raw`, `text`,
  `wait_until`, `expect` (`.visible`, `.text`, `.budget`), `shot`, `call`, `log`, `capture`, `quit`. Format:
  `docs/formats/agent-script.md`.
- The game must register its screens (`ctx.agent.addScreen(null, &screen)`), call `host.agent.captureFrame(ctx,
  &drawer, display)` after presenting, and give every node a script touches a stable name. Expose values with
  `ctx.agent.registerQuery(name, game, fn)` and actions with `ctx.agent.register(name, game, fn)`.
- Prefer node paths over coordinates. A passing script is not a visual check: open the shot.

## Drive a running game (gk-ctl)

Build `gk-ctl` once in a GabKit checkout or worktree: `cd host && zig build gk-ctl` (it lands in `host/zig-out/bin`).
Start the game with `--gk-listen` (Debug builds), then:

```sh
gk-ctl wait-ready                 # blocks until the game answers
gk-ctl tree --depth 3             # UI node paths
gk-ctl tap Shop/Buy               # also: long-press, drag, hover, wheel, key, text
gk-ctl expect text Shop/Gold 120  # assert
gk-ctl shot artifacts/shop.png    # capture the presented frame
gk-ctl query gems                 # a registerQuery value
gk-ctl pause                      # then: gk-ctl step 10, gk-ctl speed 4, gk-ctl resume
gk-ctl logs 50                    # the game's recent log lines
gk-ctl run flows/shop.zon         # a whole script against the live game
gk-ctl quit
```

Exit codes: 0 ok, 1 usage, 2 an error reply, 3 no connection. The game's discovery file is in its `--gk-out`
directory (default `artifacts`); pass `--dir` when it differs.

## Dev UI and tunables

Built when the host option `agent-control` is on (Debug). The game opts in with a `gk.Dev` (see the tunable recipe).

| Key | Does |
|---|---|
| F1 | Show or hide the dev panel |
| backtick | Console: `set fog.density 0.6`, `get fog.density`, `reset fog`, `reset *`, `save`, `help`, game commands |
| Ctrl+S | Save overrides to `tune/overrides.json` (`--tune-file PATH` for another file) |

- A tunable is a field of a struct with `pub const tune = .{ .field = .{ .min, .max, .step, .unit, .doc } }`,
  registered with `gk.tune.register(&dev, "group", &settings)`. The game reads its own fields; the host applies edits
  at the frame boundary before ticks.
- From an agent: `gk-ctl set combat.damage_scale 1.5`, `gk-ctl get tune`, `gk-ctl call tune.save`, and game commands
  with `gk-ctl call give_xp 500`. A script uses `.{ .call = .{ .name = "tune.set", .args = "fog.density 0.6" } }`.
- A tuned rules value changes the run: mark it non-replayable in an `dev.onTouch` callback when replays matter.

<!-- pending: devui-shell -->
With `devui-shell` merged, the dev UI is a thin shell and four floating windows (Tunables, Profiler, World, Console).
F1 shows or hides everything; backtick opens the Console alone; Ctrl+F focuses the Tunables search; Esc leaves a text
field.
<!-- /pending -->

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

## Live shader reload

For a custom material registered with `host.addMaterialShader` (see [rendering.md](rendering.md)), in a Debug desktop
build: watch the source with `host.shader_reload.Reload` (recipe in [recipes.md](recipes.md)), run the game, edit the
`.frag` and save.

- Success: the frame changes within about a second; `gk-ctl get shaders` shows no `error`.
- Failure: the old shader keeps drawing; the log, `diagnostic()` and `gk-ctl get shaders` give file, line and message.
- Only sprite materials (custom and the built-in one) reload; post, 3D and UI pipelines do not yet.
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

See [performance.md](performance.md): `gk-ctl profile`, captures, `gk-prof`, budgets.
