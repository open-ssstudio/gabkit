# Engine App and plugins (`host.engine`)

A game declares a World and plain functions; the engine owns the World, runs the fixed tick and the frame, and keeps
every engine feature's state in plugins. Code: `host/src/engine/`; example: `host/example/engine/`. Status: E2a.
The old `host.app.Callbacks(Game)` still works and is unchanged; ports of the existing examples and the horde demo,
the deletion of `Callbacks`, and moving the remaining hidden globals into plugin state are E2b. The World module
(`gk_world`: `Table`, `List`, registry, snapshot, headless App) is E1 and is not wired in yet; see "Not yet".

## The game module

```zig
const engine = @import("gk_host").engine;

pub const config: engine.Config = .{ .title = "units", .width = 360, .height = 640, .hz = 30 };
pub const World = struct { rng: engine.Rng = .{ .s = @splat(0) }, units: [24]Unit = @splat(.{}) };

pub fn plugins(app: *engine.App) !void { try app.add(engine.defaults); }   // optional: this is the default
pub fn start(world: *World, ctx: *engine.Ctx) !void { world.rng = ctx.rng(.units); }
pub fn tick(world: *World, ctx: *engine.Ctx) !void { ... }                  // fixed rate, plain calls
pub fn frame(world: *World, ctx: *engine.Ctx) !void { ... }                 // optional, once per frame
pub fn draw(world: *const World, f: *engine.Frame) !void { ... }            // optional; const World
pub fn event(world: *World, ctx: *engine.Ctx, ev: engine.Event) !void { ... } // optional
pub fn quit(world: *World, ctx: *engine.Ctx) void { ... }                   // optional, before plugins deinit

pub fn main(init: std.process.Init) !void { return engine.main(@This(), init); }
```

- `config` is `host.app.Config` itself and must be a `const` (the host reads it at comptime). The seed is `--gk-seed`
  or the script's `.seed`, else `engine.default_seed` (0): `ctx.seed`.
- The World is any struct with a default for every field. `Loop(Game)` holds it, in memory the host's state owns;
  `start` runs on the freshly defaulted World.
- `tick` runs `Config.hz` times a second with the host's catch-up, pause and time-scale rules (`host/src/app.zig`
  `advance` is unchanged and drives `Loop` through its `Callbacks` contract). Nothing is scheduled: the game calls
  its own functions in the order it writes them.
- `engine.main(Game, init)` is `Callbacks(Loop(Game)).run`, with the exit code handled as in `example/agent.zig`.

## Ctx

`ctx.seed`, `ctx.dt` (fixed tick seconds), `ctx.ticks` (completed; inside a tick, its index), `ctx.time` (`ticks * dt`),
`ctx.alpha` (valid in `frame`), `ctx.args` (argv after the host's `--gk-*` flags), `ctx.host` (`?*host.app.Context`,
null when stepping without a window), `ctx.get(Plugin)` (a plugin's `State`; a plugin that was not added panics),
`ctx.quit()`, and `ctx.rng(.stream)`: a `gk.Rng` seeded from the run seed and the stream name (FNV-1a of the name
xor the seed). It returns a fresh generator; keep it in the World, where its state belongs.

## Plugins

A plugin is either a struct type or a function `fn (app: *engine.App) !void` that adds others (`engine.defaults`).
`app.add(plugin)` runs at every start; the call order is the hook order, always the plugins first and the game last.
There is no scheduler and no query injection (GKIT-D22).

A plugin struct has an optional `pub const name` (zone and log name; default `@typeName`), an optional
`pub const State` and optional hooks. State is created with `.{}`, so every field needs a default; it lives in memory
the App owns and is freed after the plugin's `deinit`. Without a `State`, hooks drop their first parameter.
`pub const transient = true` marks state that `start` rebuilds (recorded for restore and reload, E3).

| Hook | Signature (with State) | When |
|---|---|---|
| `start` | `(*State, *Ctx) !void` | Once, plugins in order, then the game's `start` |
| `ready` | `(*State, *Ctx) !void` | Once, after the game's `start` (the dev tools attach here, after the game registered its settings) |
| `tick` | `(*State, *Ctx) !void` | Every fixed tick |
| `frame` | `(*State, *Ctx) !void` | Every frame, before drawing |
| `draw` | `(*State, *Frame) !void` | Every frame, plugins first, then the game's `draw` |
| `present` | `(*State, *Frame) !void` | After the game's `draw` |
| `event` | `(*State, *Ctx, Event) !void` | Every host event |
| `deinit` | `(*State, *Ctx) void` | At shutdown, after the game's `quit`, in reverse order, for started plugins only |

`ready` and `present`, and the game's `quit`, are additions to the spec's hook list; see `Hook` in `app.zig`.
`Hook` ordering and the plugin table are in `host/src/engine/app.zig`; each hook runs inside a profiler zone named
`engine.<hook>.<plugin>` (`engine.<hook>.game` for the game).

## Errors

A hook returns `!void`. Failures of `start` and `ready` fail the launch. For the running hooks (`tick`, `frame`, `draw`,
`present`, `event`) `App.pause_on_error` decides: release builds end the app (the error goes to the host's crash path);
dev builds (`-Dagent-control`, the default for Debug) keep the error in `app.failure` and stop ticking, frames and
drawing, with the World kept. `gk-ctl call resume` (the agent plugin) or `app.resumeRun()` clears it. Every failure is
logged with the hook and plugin name in the console and in the crash report's log lines. `gk-ctl get engine` answers
`{"ticks":N,"seed":N,"paused":bool,"failure":{"hook","plugin","error"}}`. The dev overlay does not show the error yet.

## Default plugins

`engine.defaults` adds, in this order, each over its existing subsystem API; with no host window (tests) they do nothing.

| Plugin | State and behaviour |
|---|---|
| `engine.render` | The `gpu.Drawer` (libc allocator) and fixed buffers for `Frame` (4096 world commands, 2560 over the UI). First `draw` hook binds them; `present` calls `Drawer.present` and `agent.captureFrame`. A swapchain that is gone skips the frame; atlas exhaustion quits |
| `engine.ui` | The text `Engine` (no styles yet: `engine.addStyle`) and the attached screen: `try ctx.get(engine.ui).attach(ctx, &screen)` paints it each frame and registers it with agent control; `detach` |
| `engine.audio` | Nothing until the game calls `ctx.get(engine.audio).open(.{ .clips = .., .voices = .. })`, which opens the `Mixer`; it closes at shutdown |
| `engine.assets` | `read`, `readInto`, `size`, `exists` over the root the host opened from `Config.asset_root` |
| `engine.devtools` | `start` makes the `Dev` registry, so the game registers settings in its `start` (`host.tune.register(&ctx.get(engine.devtools).dev, ..)`); `ready` attaches. Empty without `-Dagent-control` |
| `engine.agent` | Registers the `resume` command and the `engine` query |
| `engine.profiler` | Plots `engine.ticks` and puts the profiler overlay (`Config.profiler_key`, `gk-ctl profile show`) over everything |

The host keeps what it did before: lifecycle, the pointer and key routing, the fixed-step clock, agent scripts and live
control, dev tools time controls and the profiler frames all stay in `app.zig`; plugins do not duplicate them.

## Frame

`Frame` is what `draw` fills: `f.ctx`, `f.alpha`, `f.size` (drawable pixels), `f.clear`, and fixed-capacity lists under
and over the UI: `f.world(gpu.World)`, `f.over(gpu.World)`, `f.solid(x, y, w, h, color)`, all failing with
`error.CapacityExceeded` when the plugin's buffer is full. `f.get(Plugin)` is `ctx.get`. The UI paint is set by the
ui plugin (`f.ui`). Using `draw` for anything but filling the frame is a mistake: the World is const.

## Stepping without a window

`Loop(Game).setup(gpa, null, &.{}, seed, dt)` runs `start` with no host; `tickN(n)`, `hash()` (`gk_hash.hashValue` over
the World), `teardown()`. It is how `host/example/engine/game.zig` and `src/engine/headless_test.zig` test. The logic-only
headless App of `gk_world` replaces this for builds without SDL.

## Not yet

- The `gk_world` pieces: the engine-owned World memory kept across restarts, registry hooks, snapshot and restore,
  and `ctx.rng` as registered streams. Waiting on E1 (`e1-world`).
- E2b: porting the examples and horde, deleting `Callbacks(Game)`, moving the hidden globals (drawer guard flags,
  profiler `global`, assets root, crash state) into plugin state.
- The failure view in the dev overlay.

## Check

```bash
cd host
zig build test-engine        # plugin contract, ordering, errors, headless hash and zero allocation, the example World
zig build engine-smoke       # the example headless under example/scripts/engine.zon: no allocation per frame, a shot, quit
zig build engine-example     # build host-engine-example; run it with no arguments for a window
```
