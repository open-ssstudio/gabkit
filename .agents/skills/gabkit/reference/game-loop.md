# Game loop

Read this when you write the game's entry point, its tick, frame or draw, handle input or lifecycle events, use
tick or frame time, or write a plugin. Contract: `docs/engine.md`; reference game `host/example/engine/game.zig`.

Two shapes exist. **New games use the engine App** (`host.engine`): the engine owns the World, runs the fixed tick and
the frame, and keeps engine features in plugins. The older `host.app.Callbacks(Game)` struct still works and is
unchanged; GabKit plans to remove it (E2b in `docs/engine.md`).

## Fixed tick and frame (both shapes)

- The host accumulates elapsed time in integer nanoseconds and calls `tick` with the fixed step `1 / hz`. `Config.hz`
  defaults to 60. Ticks above `Config.max_catch_up` (default 5) are dropped.
- A game that scripts, records or captures at another rate than it plays at sets `Config.fixed_step` (`?u16`, Hz): a
  script, `--gk-record` or `--gk-capture` run ticks at it instead of `hz`; `--gk-fixed-step N` still overrides it.
- `frame` runs once per display frame with `alpha`, the fraction of a tick since the last one, for interpolation. Draw
  `prev + (cur - prev) * alpha`, or extrapolate from velocity.
- The host pauses ticks and frames while the app is backgrounded, minimized or occluded. In `.background` (an event)
  finish saving and pause audio before returning.
- Rules change only in `tick`. `frame` and `draw` read state and present; they never advance the simulation.
- `hz` is the tick rate, not the frame rate. `Config.frame_cap_hz` (`?u16`) caps frames: null is 60 on Android and iOS and the
  display rate on desktop; `0` on mobile keeps the uncapped swapchain pacing; `host.power.setFrameCap(hz)` changes it at
  run time. `try app.add(engine.thermal)` drops to 30 fps at `.severe` thermal status or worse (`docs/host.md` "Device
  power and thermal").
- Run the rules at the rate the design says. If the display rate is higher, set `hz` to the rules rate and interpolate;
  do not run a private accumulator inside a 60 Hz tick.

## Two clocks: `dt` and `frame_dt`

| Value | Is | Use it for |
|---|---|---|
| `ctx.dt` (engine; `dt` argument of a callbacks `tick`) | The fixed tick step in seconds | Rules. Replays, rewinds and the hash depend on it |
| `ctx.frame_dt`, `Frame.dt` (engine); `ctx.frame_dt` on `host.app.Context` | Real seconds since the previous drawn frame | Presentation: UI tweens, cosmetic animation |

- Never read `frame_dt` in `tick`. In the engine App it is 0 there; with host callbacks the ticks run before the host
  sets it, so `tick` sees the previous frame's value.
- `frame_dt` is 0 on the first frame and after a suspend, capped at `host.app.max_frame_dt` (0.25 s) after a
  stall, and not scaled by `gk-ctl` time controls. Under a fixed step (`--gk-fixed-step`, scripts, `--gk-record`) it is
  the fixed step, so scripted runs repeat on any machine.
- Never read `SDL_GetTicksNS` or another clock for either. Never feed `frame_dt` into rules.

## Engine App (`host.engine`)

The game module declares what it needs. Every function except `main` is optional.

```zig
const engine = @import("gk_host").engine;
pub const config: engine.Config = .{ .title = "mygame", .width = 360, .height = 640, .hz = 30 };
pub const World = struct { ... };                                 // plain data, every field with a default
pub fn plugins(app: *engine.App) !void { try app.add(engine.defaults); }  // this is the default
pub fn start(world: *World, ctx: *engine.Ctx) !void { ... }       // once, after plugins start
pub fn tick(world: *World, ctx: *engine.Ctx) !void { ... }        // fixed rate
pub fn frame(world: *World, ctx: *engine.Ctx) !void { ... }       // per display frame, before draw
pub fn draw(world: *const World, f: *engine.Frame) !void { ... }  // read-only World
pub fn event(world: *World, ctx: *engine.Ctx, ev: engine.Event) !void { ... }
pub fn quit(world: *World, ctx: *engine.Ctx) void { ... }
pub fn main(init: std.process.Init) !void { return engine.main(@This(), init); }
comptime { engine.exportMobile(@This()); }                        // exports nothing on desktop
```

- `engine.Ctx` is `gabkit.world.Ctx`: `seed`, `ticks`, `hz`, `dt`, `time`, `alpha`, `frame_dt`, `ctx.rng(.name)`, and
  `ctx.get(Plugin)`, which is **optional**: `?*Plugin.State`, null for a plugin not added, a stateless one, and in a
  plain `gabkit.world.App.headless` run. Unwrap it (`orelse` a default) in rules code that also runs headless.
- `ctx.world(World)` returns `*World` (the type is checked, a wrong one panics): for a game plugin or helper that
  gets only a Ctx. Engine plugins never name the World. In `draw` and `present` the World is const: use
  `f.readWorld(World)` (`*const World`; `f.ctx.world` panics there). Works headless too.
- `engine.Ctx` has no allocator. Allocate through `engine.appOf(ctx).gpa` (the host's counted game allocator with a
  window, the `engine.headless` allocator without); `appOf` panics in a plain `gabkit.world.App.headless` run, so
  rules code takes an `Allocator` parameter instead.
- Helpers: `engine.host(ctx)` (`?*host.app.Context`, null without a window; its `agent` registers queries), `engine.args(ctx)` (argv after the host's
  `--gk-*` flags), `engine.quit(ctx)` (ends the run at the next frame boundary), `engine.appOf(ctx)`.
- Because `tick` takes a `gabkit.world.Ctx`, the same function runs under `gabkit.world.App.headless` in a rules test
  with no host, and gives the same hash from the same seed and tick count.
- `Config.history` (`?HistoryConfig`: `.seconds`, `.max_bytes`, `.log_bytes`; `null` turns it off) sizes the dev rewind
  history, which `frame` hooks take part in: they replay with the logged `alpha` and `frame_dt`, so a `frame` that writes the
  World is fine, but one that reads a global or the clock is not. In history the game's `event` is not called, there is no
  `rewound` hook, and a held tick failure restarts from the World before the failed tick ([workflow.md](workflow.md),
  recipe 17).

### Seed

- The run seed `ctx.seed` is `--gk-seed N` or the script's `.seed`; with neither it is `engine.default_seed` (0).
  `engine.headless` takes `.seed` (default 0).
- Only a build without agent control that nothing drives (no seed, no script, no `--gk-record`) takes 8 bytes of OS
  entropy; it logs `pass --gk-seed N to repeat this run` and `gk-ctl get engine` reports `seed_source` `entropy`.
- The engine keeps no generator. `ctx.rng(.name)` returns a `gabkit.Rng` by value seeded from `ctx.seed` and the
  name; store it in the World (`world.rng = ctx.rng(.combat)` in `start`) so snapshots and the hash carry it.

### Plugins

A plugin is a struct with optional `name`, `State` (every field needs a default), `transient`, and hooks `start`,
`ready`, `tick`, `frame`, `draw`, `present`, `event`, `after_event` (after the game's `event`, plugins in reverse order;
`engine.appOf(ctx).past` is true for a replayed or held event: do nothing outside the World then), `deinit`; or a function `fn (app: *engine.App) !void` that adds
others (`engine.defaults`). Add with `app.add(P)`; swap a default with `app.replace(Old, New)`. A second add fails
with `error.PluginAlreadyAdded`, replacing an absent one with `error.PluginNotAdded`. Plugins run first, the game last,
in add order. Each hook is a profiler zone `engine.<hook>.<plugin>` (the game's are `engine.<hook>.game`).

| Default | Gives |
|---|---|
| `engine.render` | The `gpu.Drawer` (options from `config.render`, e.g. `.render = .{ .linear = true }`); presents `f.display()` and captures for the agent (PNG frames under `--gk-capture`). `f.skipPresent()` skips the present hooks for one frame (benchmarks). Releases its grown frame buffers on `.low_memory`. Replaceable |
| `engine.ui` | Its own text engine (`.engine`, null without a window) and any number of screens (the list grows on attach; 16 are reserved): `try ctx.get(engine.ui).?.attach(ctx, &screen, .{ .textures = &table, .load = loadFn })` paints the screen and registers it with agent control; `detach(ctx, &screen)` before freeing the screen or table. Trims its unpinned atlas pages and layout scratch on `.low_memory`. **Create screens with the plugin's engine, never your own** (another engine's glyphs are not in the atlas the plugin uploads: `present hook of render failed: BadAtlasId`). Recipe 12 |
| `engine.audio` | `try ctx.get(engine.audio).?.open(.{ .clips = ..., .voices = ... })`. Pauses the mixer on `.background` and resumes on `.foreground` by itself (only what it paused: a game that pauses the mixer in its own handler keeps control; opt out with `pause_in_background = false` in `plugins`); `.low_memory` frees finished streams. Do not also pause in your own code |
| `engine.saves` | Writes the game's `pub const Save = engine.save.WorldModule(World, .{})` on `.background`, `.terminating` and quit, atomically, skipped in driven runs, under the dev watcher, in replays and the history view, after a failed tick, frame or event hook and when nothing changed. Load in `start` and catch the error (never `try`): a corrupt save is just "nothing loaded"; a newer-build, non-applying or unreadable one stops the automatic saves until the game tells the player or copies the file aside and calls `clearLoadFailure()`. Nothing is saved without a `Save` (or `useWorld` / `setWriter`). Recipe 16 |
| `engine.assets` | `read`, `readInto`, `size`, `exists` over `Config.asset_root` |
| `engine.devtools` | `ctx.get(engine.devtools).?.dev`: register tunables in the game's `start`; `ready` attaches them; `draw` puts the dev overlay on top (`f.top`, composed last, so do not push `dev.frame(hc)` yourself). Inert headless: registration works, nothing attaches, no guard needed |
| `engine.agent` | The `engine` query (ticks, seed and its source, pause state, held failure) |
| `engine.profiler` | `engine.ticks` plot and the overlay |

Opt-in, not in `defaults`: `engine.thermal` (frame cap 30 at `.severe`, restored at `.light`; `app.add(engine.thermal)`).

Render, text and audio allocate through counting allocators tagged `render`, `text` and `audio`, so steady frames show
`allocs == 0` in a budget. Game state that belongs to no table, such as tuned values, can be a plugin's `State`:
`app.add(Tuning)` and read it with `ctx.get(Tuning)`. Recipe 5 in [recipes.md](recipes.md) does this.

### Frame

`draw` fills an `engine.Frame` from storage allocated at setup: `f.clear`, `f.solid(x, y, w, h, color)`, `f.world(...)`
(under everything), `f.layer(gpu.Layer)`, `f.screens`, `f.over(...)` (over the UI), `f.effects`, plus `f.ctx`,
`f.alpha`, `f.dt`, `f.size` (drawable pixels), `f.text`, `f.text_engine` (the ui plugin's text engine, for text the game lays out in `draw`; the Loop captures the glyphs after `draw`), `f.top` (the dev overlay layer, drawn last), `f.readWorld(World)` and `f.get(Plugin)` (panics when not added). Lists are fixed
capacity, fail with `error.CapacityExceeded` and warn at 80%; size them with `pub const frame_capacity:
engine.FrameCapacity = .{ .world = 8192, .overlay = 4096, .layers = 16, .screens = 8, .effects = 4 }`.

### Failures

A hook that returns an error under live control (`--gk-listen`, no script) pauses the run: `gk-ctl hello` says
`paused` and names it, `gk-ctl resume` runs on with the World as it is, and `draw` keeps running so shots and the
profiler work. Anywhere else (scripts, headless, release) it ends the run with the hook, plugin and error logged.
`start` and `ready` failures fail the launch.

### Without a window

```zig
var h = try engine.headless(Game, gpa, .{ .seed = 7 });   // start has run; window plugins stand down
defer h.deinit();
try h.tick(600);
_ = h.hash(); _ = h.world(); _ = h.ticks();
const image = try h.writeSnapshotAlloc(gpa);                // World + ticks + seed
try h.restoreWith(image, &report, .{ .max_container_bytes = 8 << 20 });
```

No frames are drawn headless. An image written here restores in a plain `gabkit.world.App.headless` of the same World,
and the other way round. Checks in GabKit `host/`: `zig build test-engine`, `engine-smoke`, `engine-example`.

## Host callbacks (`host.app.Callbacks`)

```zig
pub const config: host.app.Config = .{ .title = "mygame", .width = 540, .height = 1080, .hz = 30 };
pub fn init(game: *Game, ctx: *host.app.Context, argv: [][*c]u8) !void
pub fn event(game: *Game, ctx: *host.app.Context, event: host.app.Event) !void
pub fn tick(game: *Game, ctx: *host.app.Context, dt: f32) !void
pub fn frame(game: *Game, ctx: *host.app.Context, alpha: f32) !void
pub fn quit(game: *Game, ctx: *host.app.Context) void
```

- Desktop `main` calls `host.app.Callbacks(Game).run(argc, argv)`; mobile exports with
  `host.app.Callbacks(Game).exportMobile()` in a `comptime` block (see `templates/minimal/src/main.zig`).
- Set `pub const panic = host.crash.panic;` in the root file.
- `init` fills every field and releases partial work with `errdefer`. `quit` runs after a successful `init`. Set
  `ctx.stop = true` to exit.
- `Context` fields a game uses: `ctx.gpa` (the game allocator; the profiler counts it), `ctx.frame_dt`, `ctx.device`,
  `ctx.window`, `ctx.metrics` (`ctx.metrics.apply(&tree)` for UI), `ctx.agent`, `ctx.agent_seed` (`--gk-seed` or the
  script seed; seed a new run with it), `ctx.dev` (dev tools, when built).
- `frame` presents with `drawer.present(ctx.window, display)`, skips the frame on `error.SwapchainUnavailable`, then
  calls `host.agent.captureFrame(ctx, &drawer, display)`.
- Multi-touch: `Config.fingers = .{}` delivers `Event.finger` (`input.Finger`: slot `id`, `phase`, `pos`, `pressure`, `device`,
  `captured`) for every contact beside the UI pointer's `pointer_*`; `ctx.fingers.active()` lists the held ones,
  `ctx.setFingerCapture` says which contacts UI owns. Off (null) by default; docs/host.md "Fingers". A stick and buttons on top of them: `gabkit.touch` (recipe 18, docs/touch.md).
- Other `Config` fields (`hover_and_wheel`, `secondary_button`, `input_policy`, `asset_root`, `profiler_key`,
  `max_catch_up`) are documented on `host.app.Config` in `host/src/app.zig`.
