# Game loop

Read this when you write the game's entry point, its tick or frame, handle input or lifecycle events, or decide
between the host callbacks and the engine App.

Two shapes exist. On GabKit main a game is a `host.app.Callbacks(Game)` struct. The engine App (`host.engine`, pending
`e2-app`) wraps the same host loop with a World, plugins and a `Frame`; use it once merged.

## Fixed tick and frame (both shapes)

- The host accumulates elapsed time in integer nanoseconds and calls `tick` with `1 / hz` seconds. `Config.hz` defaults
  to 60. Ticks above `Config.max_catch_up` (default 5) are dropped.
- `frame` runs once per display frame with `alpha`, the fraction of a tick since the last one, for interpolation. Draw
  `prev + (cur - prev) * alpha`, or extrapolate from velocity.
- The host pauses ticks and frames while the app is backgrounded, minimized or occluded. In `.background` (an event)
  finish saving and pause audio before returning.
- Rules change only in `tick`. `frame` reads state and draws; it never advances the simulation.
- Run the rules at the rate the design says. If the display rate is higher, set `hz` to the rules rate and interpolate
  in `frame`; do not run a private accumulator inside a 60 Hz tick.
- `frame` gets no `dt`. Presentation time (cosmetic animation) is the tick count plus `alpha` over `hz`, so pause,
  speed and `--gk-fixed-step` apply. Reading SDL's clock instead bypasses all three.

## Host callbacks (main)

```zig
pub const config: host.app.Config = .{ .title = "mygame", .width = 540, .height = 1080, .hz = 30 };
pub fn init(game: *Game, ctx: *host.app.Context, argv: [][*c]u8) !void
pub fn event(game: *Game, ctx: *host.app.Context, event: host.app.Event) !void
pub fn tick(game: *Game, ctx: *host.app.Context, dt: f32) !void
pub fn frame(game: *Game, ctx: *host.app.Context, alpha: f32) !void
pub fn quit(game: *Game, ctx: *host.app.Context) void
```

- Desktop `main` calls `host.app.Callbacks(Game).run(argc, argv)`; mobile exports with
  `host.app.Callbacks(Game).exportMobile()` in a `comptime` block. Copy both from `templates/minimal/src/main.zig`.
- Set `pub const panic = host.crash.panic;` in the root file.
- `init` fills every field and releases partial work with `errdefer`. `quit` runs after a successful `init`.
- Set `ctx.stop = true` to exit (the template does it on `.back`).
- `Context` fields a game uses: `ctx.gpa` (the game allocator; the profiler counts it), `ctx.device`, `ctx.window`,
  `ctx.metrics` (`ctx.metrics.apply(&tree)` for UI), `ctx.agent` (scripts and live control), `ctx.agent_seed` (the
  `--gk-seed` or script seed), `ctx.agent_active`, `ctx.dev` (dev tools, when built).
- `frame` presents with `drawer.present(ctx.window, display)`. Skip the frame on `error.SwapchainUnavailable`. After
  presenting, call `host.agent.captureFrame(ctx, &drawer, display)` so scripts and `gk-ctl shot` can capture.
- The `Config` fields beyond the basics (`hover_and_wheel`, `secondary_button`, `input_policy`, `asset_root`,
  `profiler_key`, `max_catch_up`) are documented on `host.app.Config` in `host/src/app.zig`.

<!-- pending: e2-app -->
## Engine App (`host.engine`)

The game module declares what it needs. Every function except `main` is optional.

```zig
const engine = @import("gk_host").engine;
pub const config: engine.Config = .{ .title = "mygame", .width = 360, .height = 640, .hz = 30 };
pub const World = struct { ... };                                 // plain data, every field with a default
pub fn plugins(app: *engine.App) !void { try app.add(engine.defaults); }
pub fn start(world: *World, ctx: *engine.Ctx) !void { ... }       // once, after plugins start
pub fn tick(world: *World, ctx: *engine.Ctx) !void { ... }        // fixed rate
pub fn frame(world: *World, ctx: *engine.Ctx) !void { ... }       // per display frame, before draw
pub fn draw(world: *const World, f: *engine.Frame) !void { ... }  // read-only World
pub fn event(world: *World, ctx: *engine.Ctx, ev: engine.Event) !void { ... }
pub fn quit(world: *World, ctx: *engine.Ctx) void { ... }
pub fn main(init: std.process.Init) !void { return engine.main(@This(), init); }
comptime { engine.exportMobile(@This()); }                        // exports nothing on desktop
```

- `engine.Ctx` is `gabkit.world.Ctx`: `seed`, `ticks`, `hz`, `dt`, `time`, `alpha`, `ctx.rng(.name)` (a stream seeded
  from the run seed and the name), `ctx.get(Plugin)` (a plugin's state, or null).
- Helpers: `engine.host(ctx)` (the `host.app.Context`, null headless), `engine.args(ctx)`, `engine.quit(ctx)`,
  `engine.appOf(ctx)`.
- The seed is `--gk-seed` or the script `.seed`, else `engine.default_seed` (0). Only an undriven build without agent
  control takes an OS seed. Store `Rng` state in the World (`world.rng = ctx.rng(.combat)` in `start`).
- Because `tick` takes a `gabkit.world.Ctx`, the same function runs under `gabkit.world.App.headless` in a rules test
  with no host (see [recipes.md](recipes.md)).

### Plugins

A plugin is a struct with optional `name`, `State` (fields need defaults), `transient`, and hooks `start`, `ready`,
`tick`, `frame`, `draw`, `present`, `event`, `deinit`. Add with `app.add(P)`; swap a default with
`app.replace(Old, New)`. A second add fails with `error.PluginAlreadyAdded`. Each hook is a profiler zone
`engine.<hook>.<plugin>` (the game's are `engine.<hook>.game`).

| Default | Gives |
|---|---|
| `engine.render` | The `gpu.Drawer`; presents `f.display()` and captures for the agent |
| `engine.ui` | The text engine and up to 8 screens: `try ctx.get(engine.ui).?.attach(ctx, &screen, .{ ... })`, `detach` |
| `engine.audio` | `try ctx.get(engine.audio).?.open(.{ .clips = ..., .voices = ... })` |
| `engine.assets` | Asset root and packs |
| `engine.devtools` | `ctx.get(engine.devtools).?.dev`, initialised only with a window |
| `engine.agent` | Scripts and live control |
| `engine.profiler` | Zones and overlay |

Game state that belongs to no table, such as tuned values, can be a plugin's `State`: `app.add(Tuning)` and read it
with `ctx.get(Tuning)`. The tunable recipe in [recipes.md](recipes.md) does this.

### Frame

`draw` fills an `engine.Frame`: `f.clear`, `f.solid(x, y, w, h, color)`, `f.world(...)`, `f.layer(...)`, `f.screens`,
`f.over(...)`, `f.text`, `f.alpha`, `f.size`, `f.ctx`. Capacities are fixed (`pub const frame_capacity:
engine.FrameCapacity` overrides them). `docs/engine.md` "Frame" has the table.

### Failures

A hook that returns an error under `--gk-listen` pauses the run (`gk-ctl resume` continues); otherwise it ends the run.
With the profiler built in, a line at the bottom of the window names the hook, the plugin and the error.

### Checks (in GabKit `host/`)

`zig build test-engine`, `zig build engine-smoke`, `zig build engine-example`. The reference game is
`host/example/engine/game.zig`.
<!-- /pending -->
