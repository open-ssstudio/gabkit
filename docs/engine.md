# Engine App and plugins (`host.engine`)

A game declares a World and plain functions; the engine owns the World, runs the fixed tick and the frame, and keeps
every engine feature's state in plugins. Code: `host/src/engine/`; example: `host/example/engine/`. Status: E2a, joined
to the World layer (E1, [world.md](world.md)): the Loop runs on `gabkit.world.App.headless`, which holds the World, the
seed and the tick count and does snapshot, restore and hash, and every hook takes the one core context
`gabkit.world.Ctx`. The old `host.app.Callbacks(Game)` still works and is unchanged; ports of the existing examples and
the horde demo, the deletion of `Callbacks`, and moving the remaining hidden globals into plugin state are E2b.

## The game module

```zig
const engine = @import("gk_host").engine;

pub const config: engine.Config = .{ .title = "units", .width = 360, .height = 640, .hz = 30 };
pub const World = struct { rng: engine.Rng = .{}, units: [24]Unit = @splat(.{}) };   // or engine.world.Table(...)

pub fn plugins(app: *engine.App) !void { try app.add(engine.defaults); }   // optional: this is the default
pub fn start(world: *World, ctx: *engine.Ctx) !void { world.rng = ctx.rng(.units); }
pub fn tick(world: *World, ctx: *engine.Ctx) !void { ... }                  // fixed rate, plain calls
pub fn frame(world: *World, ctx: *engine.Ctx) !void { ... }                 // optional, once per frame
pub fn draw(world: *const World, f: *engine.Frame) !void { ... }            // optional; const World
pub fn event(world: *World, ctx: *engine.Ctx, ev: engine.Event) !void { ... } // optional
pub fn restored(world: *World, ctx: *engine.Ctx) !void { ... }              // optional, after the World was put back from an image
pub fn quit(world: *World, ctx: *engine.Ctx) void { ... }                   // optional, before plugins deinit

pub fn main(init: std.process.Init) !void { return engine.main(@This(), init); }
```

- `engine.main` also takes `std.process.Init.Minimal`, for a hardened build whose `main` returns `void` (docs/host.md "Hardened builds").
- `config` is `host.app.Config` itself and must be a `const` (the host reads it at comptime). The run seed, `ctx.seed`,
  is `--gk-seed` or the script's `.seed`; with neither it is `engine.default_seed` (0), and `engine.headless` uses
  `HeadlessOptions.seed`, also 0 by default. Only a build without agent control (`-Dagent-control`, default off outside
  Debug) that nothing drives (no seed, no script, no `--gk-record`) takes 8 bytes from the OS instead: it logs them
  (`pass --gk-seed N to repeat this run`) and reports them in `gk-ctl get engine` (`seed_source` is `entropy`). The
  seed in use is written back to the agent, so `--gk-record` always saves `.seed`. The engine keeps no generator of
  its own and never uses `std.Random`: the only engine randomness is the GabKit `Rng` each `ctx.rng(.name)` seeds from
  `ctx.seed`, which the game keeps in the World (see Ctx). A replay game draws only from these; any other game may use
  what it likes (GKIT-D85).
- `config.render` (optional) is the `gpu.Drawer`'s options (`host.gpu.Options`: `linear`, `max_quads`, the atlas sizes, ...):
  `pub const config: engine.Config = .{ .title = "..", .render = .{ .linear = true } };`. The Loop copies it into the App
  and `engine.render` passes it to `Drawer.init`; leaving it out is `.{}`, as before. A game that replaces `engine.render`
  reads it from `engine.appOf(ctx).render_options`. `host.app.Callbacks` games ignore it.
- `config.fixed_step` (optional, `?u16`, a rate in Hz like `--gk-fixed-step`) is the tick rate a run that forces a fixed step
  uses instead of `hz`: `--gk-script`, `--gk-record` and `--gk-capture` (a bench or shot game that scripts at another rate than it
  plays at, for example `.hz = 30, .fixed_step = 60`). The core App then ticks at it (`ctx.hz`, `ctx.dt`), and
  `--gk-fixed-step N` still wins over it. Live play, and a run that forces no step, keep `hz`; `null` (the default) keeps
  the old rule of `hz`. Zero is `error.InvalidAppConfig`.
- `pub const frame_capacity: engine.FrameCapacity = .{ .world = 8192 }` (optional) sizes the frame's lists; see Frame.
- A mobile build exports the SDL callbacks with `comptime { engine.exportMobile(Game); }` (it exports nothing on desktop, so it needs no guard), so it never names
  `Callbacks`.
- The World is any struct of gk_world containers and plain fields with a default for every field (checked at comptime
  by the registry). The core App allocates it from the gpa, so it stays put, and `start` runs on the freshly defaulted
  World. Keep each `Rng` in the World (`world.rng = ctx.rng(.units)` in `start`): it is then part of the snapshot.
- `tick` runs `Config.hz` times a second with the host's catch-up, pause and time-scale rules (`host/src/app.zig`
  `advance` is unchanged and drives `Loop` through its `Callbacks` contract). Nothing is scheduled: the game calls
  its own functions in the order it writes them.
- `engine.main(Game, init)` runs the host's `Callbacks` over the engine's loop, with the exit code handled as in `example/agent.zig`.

## Ctx

There is one type, `engine.Ctx = gabkit.world.Ctx`, and every hook takes `*engine.Ctx`: `start`, `tick`, `frame`,
`event`, `quit` and the plugin hooks. The same `tick` function therefore runs under `gabkit.world.App.headless` (a plain
test or simulation) and under the engine, and gives the same World hash from the same seed and tick count. Fields:
`ctx.seed`, `ctx.ticks` (completed; inside a tick, its index), `ctx.hz`, `ctx.dt` (fixed tick seconds), `ctx.time`
(`ticks / hz`) and `ctx.alpha` (interpolation factor, 0 to 1: set before `frame`, 0 in `start`, `tick` and headless) and `ctx.frame_dt` (real seconds since the previous drawn frame, set with `alpha`, 0 elsewhere; see Frame).
`ctx.rng(.stream)` returns a `gk.Rng` by value seeded `ctx.seed ^ fnv64(@tagName(stream))` (GabKit's FNV-1a 64, GKIT-D42),
so the same seed and name give the same sequence and different names are independent; keep it in the World, where its
state belongs. The core App saves only ticks and seed (`gk.app`, 16 bytes).

Plugin and host access goes through the Ctx's `ext`, which the engine fills (the core names no host type):

- `ctx.world(Game.World)` is `*Game.World`, the World the Loop owns, for plugins and helpers that get only a Ctx. The
  engine plugins stay World-agnostic; a game's own plugin names its `World`. The type is compared by type id and a wrong
  one panics (in every build). The pointer is set before the plugins' `start` hooks, so it works in every hook that takes
  a `*Ctx`, and under `engine.headless` and a plain `gabkit.world.App.headless` too. In `draw` and `present` the World is
  read-only: the Ctx behind `f.ctx` has the pointer cleared (`f.ctx.world(W)` panics there), and the const view is
  `f.readWorld(W)`, a `*const W`, so a `draw` or `present` hook cannot write the simulation. (`Frame.world` is taken: it
  pushes a draw command under the UI.) A plugin `deinit` after a failed launch
  also sees the World (a failed `start` or `ready` tears the plugins that started down before the World is freed), so
  `ctx.world(W)` works in every `deinit`. The World is whatever the failed `start` left in it.
- `ctx.get(Plugin)` is `?*Plugin.State` (null for a stateless plugin, one that was not added, and in a plain gk_world
  headless run, which has no plugins). `Frame.get(Plugin)` is the same but panics when the plugin was not added.
- `engine.host(ctx)` is `?*host.app.Context` (window, device, input, agent), null when stepping without a window. It is
  not available in a plain gk_world headless run.
- `engine.args(ctx)` is argv after the host's `--gk-*` flags (empty in a plain gk_world run); `engine.quit(ctx)` ends the
  run at the next frame boundary (it does nothing in a plain gk_world run, which has no App); `engine.appOf(ctx)` is the engine App (for plugins).

## Plugins

A plugin is either a struct type or a function `fn (app: *engine.App) !void` that adds others (`engine.defaults`).
`app.add(plugin)` runs at every start; the call order is the hook order, always the plugins first and the game last.
There is no scheduler and no query injection (GKIT-D22). A game swaps one plugin for its own with
`app.replace(Old, New)` (the new one takes the old one's place, before the plugins start):

```zig
pub fn plugins(app: *engine.App) !void {
    try app.add(engine.defaults);
    try app.replace(engine.render, MyRender);   // MyRender.present reads f.display() and draws it
}
```

`add` refuses a plugin twice (`error.PluginAlreadyAdded`), and `replace` refuses an absent `Old` (`PluginNotAdded`).

A plugin struct has an optional `pub const name` (zone and log name; default `@typeName`), an optional
`pub const State` and optional hooks. State is created with `.{}`, so every field needs a default; it lives in memory
the App owns and is freed after the plugin's `deinit`. Without a `State`, hooks drop their first parameter.
`pub const transient = true` marks state that `start` rebuilds. Plugin state is never in a World image: a live restart
(below) is a new process, so every plugin's `start` and `ready` run again. `start` sees the World before any restore (the
fresh one the game's `start` is about to fill), and a restore overwrites whatever a plugin wrote to the World there;
`ready` always sees the final World, fresh or restored. So World-derived plugin state (an index of units, pointers or
slices into `List` or `Table` storage) belongs in `ready`, never in `start`.

| Hook | Signature (with State) | When |
|---|---|---|
| `start` | `(*State, *Ctx) !void` | Once, plugins in order, then the game's `start`. Sees the World before any live-restart restore; build World-derived state in `ready` |
| `ready` | `(*State, *Ctx) !void` | Once, after the game's `start` and after a live-restart restore, so it sees the final World (the dev tools attach here, after the game registered its settings) |
| `tick` | `(*State, *Ctx) !void` | Every fixed tick |
| `frame` | `(*State, *Ctx) !void` | Every frame, before drawing |
| `draw` | `(*State, *Frame) !void` | Every frame, plugins first, then the game's `draw`; the World is read with `f.readWorld(W)` (const); the ui plugin only reserves its screens' layers here and paints them after the game's `draw`, on frames that present, so a `draw` that calls `f.skipPresent()` pays for no screen layout or paint |
| `present` | `(*State, *Frame) !void` | After the game's `draw`, unless a `draw` called `f.skipPresent()` for this frame (no acquire, no present, no vsync wait, no shot; for benchmarks). The glyph uploads the Loop captured after the game's `draw` (`f.text`) are kept by the render plugin's drawer for the next frame that presents (`Drawer.holdText`), also when a held failure of the render plugin's present skips it, so text drawn after such a frame still shows; a game that replaced the render plugin holds them itself |
| `event` | `(*State, *Ctx, Event) !void` | Every host event, plugins first, then the game's `event` |
| `after_event` | `(*State, *Ctx, Event) !void` | The same event after the game's `event`, plugins in reverse order: a plugin acts on what the game's handler just did (`engine.audio` pauses after a game that paused itself, `engine.saves` writes what the handler put in the World). A failure is the event's failure (see Errors) |
| `deinit` | `(*State, *Ctx) void` | At shutdown, after the game's `quit`, in reverse order, for every plugin whose `start` passed or that has none (so a plugin with only a `deinit` is torn down); after a failed launch, for the plugins that had started |

`ready`, `present` and `after_event`, and the game's `quit` and `restored`, are additions to the spec's hook list; see `Hook` in `app.zig`.

The game's optional `restored(world, ctx)` runs when its World was just put back from an image, so state that mirrors the outside
world (fingers that are held, the window size) is stale. It runs:

- after a live restart or `--gk-restore`, once, after the plugins' `ready` hooks and after the rewind history started and took the
  image's carried history (`engine.host(ctx)` has the current metrics). What it changes sits behind a cut record, so a repro saved in
  history still replays. If the carried history is in history, it does not run then: Play's branch runs it. A headless run with
  `options.restore` calls `Loop.finishRestart` after `startHistory` for the same effect;
- after `Loop.restore` and `restoreWith`;
- when the rewind history goes live again: Play in history (the branch), or any replay that starts in history and reaches the head
  (`replay-to`, stepping across the head, a rewind to the head).

It does not run for a rewind or a replay that stays in history: that World is the log's own past, and the logged events bring the
state back exactly. Plugins have no such hook. It may change the World; in the history a run that changed the World is followed by a cut (an
image at the head), so the log stays exact; one that changed nothing takes no image. A replay that goes live while a failure is held
waits: the hook runs at the resume, before its cut. An edit made in history is logged first, then the hook. A failure depends on where it ran:

- in a live restart it ends the launch (the error is logged, like a failed `ready`);
- under live agent control (`--gk-listen`, no script) it is held like any other hook's failure (`restored hook of game failed`,
  `gk-ctl resume` clears it);
- everywhere else after a restore, a branch or a replay it is logged and swallowed, since those calls have no error to return (and a
  held run with nobody to resume it would hang a script). It still sets `App.aborted`, so saves stay off.

`pad.restored(viewport)` of `gk_touch` is its use ([touch.md](touch.md#after-a-restore)).
`engine.appOf(ctx).past` is true only while a logged event is being replayed (rewind history, below): a plugin that acts on the
outside world (audio, saves, a network call) does nothing then, because the event already happened once. `engine.appOf(ctx).inHistory()`
is true while the World is held in the past at the history cursor. A live lifecycle event arriving then is real (audio pauses, caches
trim) but the World is not the game's current one, so `engine.saves` skips it.
`Hook` ordering and the plugin table are in `host/src/engine/app.zig`; each hook runs inside a profiler zone named
`engine.<hook>.<plugin>` (`engine.<hook>.game` for the game).

## Errors

A hook returns `!void`. Failures of `start` and `ready` fail the launch. For the running hooks (`tick`, `frame`, `draw`,
`present`, `event`, `after_event`) the run depends on who is watching:

- **Under live agent control without a script** (`--gk-listen`; decided when the failure happens): the first failure is held in `app.failure` and the
  agent's own pause state is set, so ticking stops and `gk-ctl hello` says `paused` and names the failure.
  `gk-ctl resume` clears the failure and runs on with the World as it is; there is no separate resume command. `gk-ctl
  get engine` reports `paused` and the failure (`docs/formats/agent-control.md`). `gk-ctl step n` does not count a tick
  that failed or was skipped. While held, `tick`, the `frame` hooks and the game's `frame` are skipped and the game's
  events are not delivered (lifecycle events still are; agent and dev-tool events never pass through the game), but
  `draw` (on the const World), `present` and the overlays keep running, so the window, shots and the profiler work.
  A `draw` hook that failed is left out of the frame and is not retried until the failure is cleared. With the
  profiler built in, one line along the bottom of the window names the hook, the plugin and the error.
- **Anywhere else** (`--gk-script`, no live control, headless, release): the error ends the run. It is logged first
  with the hook, the plugin and the error name (`engine: tick hook of game failed: Boom`) and the host exits with a
  failure code. A script run therefore fails on a failing hook even when it has no step that notices.
- **A live `gk-ctl run` script** (started under `--gk-listen`) fails with the failure text, `step N (hook): tick hook of
  game failed: Boom`, and the reply is `ok:false`; the game keeps running. A failure that is already held when the
  script starts fails it the same way.

With a host window the rule is read from the agent at failure time. `App.pause_on_error` is the same choice for runs
without a host (tests set it) and `app.resumeRun()` clears a held failure. Every failure line keeps the hook, the plugin and the error, whatever the name length.

## Default plugins

`engine.defaults` adds, in this order, each over its existing subsystem API; with no host window (tests) they do nothing
(`engine.saves` needs a window or a `root` to write at all).

| Plugin | State and behaviour |
|---|---|
| `engine.render` | The `gpu.Drawer`. `present` calls `Drawer.present` on `f.display()` and then `agent.captureFrame`. A swapchain that is gone skips the frame; atlas exhaustion quits. `low_memory` releases the drawer's grown per-slot buffers (`Drawer.trim`: paint table, sprite instances, particles; the next frame that needs them makes them once; `trim_on_low_memory`). In live builds it owns the shader reloader, `ctx.get(engine.render).?.shaders` (a game never makes its own `Reload`); a game that watched pipes (`watchPipes`) calls `unwatchPipes(&pipes)` before it frees them while running, and the loop unwatches all of them before the game's `quit` (docs/host.md "Live shaders"). Replaceable (`app.replace`) |
| `engine.ui` | The text `Engine` (built from the bundled fonts unless the game sets `text_options`, see below; no styles yet: `engine.addStyle`) and the screen stack: `try ctx.get(engine.ui).?.attach(ctx, &screen, .{ .textures = &table, .load = loadFn })` paints the screen texture-first (paint table and the texture table the game fills, `load` runs after each paint to make the textures resident) over the ones attached before (any number: the list grows on attach, 16 are reserved), and registers it with agent control (the top first); `detach(ctx, &screen)`. A screen that names materials (its `.materials`, docs/ui-stack.md "Materials") draws them with no option: at the first paint that has one the plugin finds each preset's shader in the render plugin's drawer (register custom shaders, and `enableMaterials` for the built-ins, before that paint; a missing or changed shader fails the paint with `error.MissingMaterialShader` or `error.MaterialLayoutMismatch`), and every frame it fills `UiLayer.materials` from the paint (docs/host.md "Materials on UI nodes"). The texture table and the screen must outlive their attachment (detach before freeing them). The plugin does not poll controls: a game plays a feel's haptic id in its own `Controls.poll` loop with `if (e.kind == .cue) host.haptics.play(e.haptic);` (docs/host.md "Haptics"); the same goes for clip cues, played with `host.ui_cues.play(&screen, ctx, soundFn)` after `Screen.step` (docs/ui-stack.md "Cue keys"). **Stepping:** the plugin's `frame` hook calls `Screen.step(ctx.frame_dt)` on every attached screen, before the game's `frame`, so state transitions, clips (a looping one included) and text effects move with no game code, and the game's `frame` reads that step's clip events (`pollClipEvent`) and cues (`host.ui_cues.play`). A screen the game steps itself is attached with `.step = false`: stepping it both ways would play it twice as fast, so the choice is made once, at `attach`, and the plugin logs a warning when a screen it steps was also stepped outside it (or had its text-effect clock moved forward, as `setFxClock` can) since its last step. Stepping is on by default (owner decision GKIT-D294). Because the step comes before the game's `frame`, it also comes before a game's `applyMotions` there: when a state transition and a bound motion write the same property and the order matters, step the screen yourself after `applyMotions` with `.step = false` (docs/motion.md "UI binding"). It does not step during the replay of a logged frame (`App.past`) nor while the World is held in rewind history, where no `frame` hook runs, and it steps without a window too. **Determinism:** screens are presentation, outside the World, and `frame_dt` is the presentation clock (capped at `host.app.max_frame_dt`, the fixed step under a fixed-step agent run). A clip the game poses from its World (`play`, `pause`, then `seek` to a time computed from the World every frame) is paused, and `step` never advances a paused clip, so replay, rewind and skip show the exact pose whether the plugin steps the screen or not; `.step = false` is only for a game that calls `Screen.step` itself. **Reduced motion:** `attach` and every paint call `screen.setReducedMotion(host.accessibility.reducedMotion())`, so the plugin owns that switch for its screens (docs/host.md "Reduced motion"). **Fonts and text options:** `State.text_options` (`host.text.Options`: `assets`, `default_fonts`, `font_root`, `atlas`, `interface_language`, `text_scale`, `raster_threads`, ...) is what `start` builds the text engine from, so a game picks its fonts without replacing the engine: set it in `plugins` after `add` (`app.get(engine.ui).?.text_options = .{ .assets = &my_fonts }`, where `app.get` is the same lookup as `ctx.get`) and then add its styles in the game's `start`. What the options point at (font asset lists and bytes) must outlive the run. Unset, it is `.{}`, the bundled fonts, exactly as before. `low_memory` trims the text engine (`Engine.trim`: unpinned dynamic atlas pages and layout scratch above the reserve; `trim_on_low_memory`; docs/ui-stack.md "Text engine") |
| `engine.audio` | Nothing until the game calls `ctx.get(engine.audio).?.open(.{ .clips = .., .voices = .. })`, which opens the `Mixer`; it closes at shutdown. **Lifecycle:** at `background` it pauses the mixer and at `foreground` resumes it (`pause_in_background`, default on), only when the mixer was running and this plugin paused it: a mixer the game never started, or paused itself (in its own `event`, which runs first), stays the game's, so a game that pauses in its own handler needs no change. `low_memory` frees the finished streams (`reclaim_on_low_memory`). Replays (`App.past`) never pause, resume or reclaim; a live lifecycle event in history does, since it is real. Set the State fields in `plugins` after `add` to opt out |
| `engine.assets` | `read`, `readInto`, `size`, `exists` over the root the host opened from `Config.asset_root` |
| `engine.devtools` | `start` makes the `Dev` registry, so the game registers settings in its `start` (`host.tune.register(&ctx.get(engine.devtools).?.dev, ..)`); `ready` attaches; `draw` sets `f.top` to the dev overlay (the panel and console, when open). Its `draw` also puts the failed-build banner (a red bar along the bottom with the first error, until the next good build; docs/dev-loop.md "What the game shows") into `f.above`. It has no hooks without `-Dagent-control`, so it costs nothing there. The overlay is composed last, over the UI and `above`, wherever the plugin sits in the order, so `engine.defaults` needs no special place for it; a game with its own plugin that also sets `f.top` puts devtools after it. A game that already pushes `dev.frame(hc)` through `f.layer` can keep doing so (it is not drawn twice: `display()` skips `f.top` when `layers` holds the same layer) but should delete that push to get the overlay over its UI screens. Inert headless (`engine.headless`): the registry is made so `register` works and tunables can be read, and nothing attaches (no panel, overrides file, console or agent bridge), so a game needs no headless guard. In its `start` a game also adds its own dev windows (`ctx.get(engine.devtools).?.dev.window(name, options, context, callback)`) and picks the keys that show the tools (`dev.setToggleKeys(&.{ .f1, .ctrl_p })`), see docs/devtools.md "Game windows" and "Toggle keys" |
| `engine.agent` | Registers the `engine` query (ticks, seed and its source, pause state, the held failure) next to the game's own commands |
| `engine.profiler` | Plots `engine.ticks` and puts the profiler overlay (`Config.profiler_key`, `gk-ctl profile show`) over the UI, under the dev overlay (`f.top`) |
| `engine.saves` | Writes the game's save on `background`, `terminating` and at quit (before the game's `quit`); see "Saves" below. Nothing is written unless the game declares `Save` or registers a writer |

Not in `engine.defaults`, add with `try app.add(engine.thermal)`: `engine.thermal` caps the frame rate to 30 fps at `.severe`
thermal status or worse and restores the game's cap at `.light` or better (`.moderate` holds). It reads `host.power.status()` in
`frame` only, never `tick`, and writes nothing to the World (docs/host.md "Device power and thermal").

`engine.gallery` (dev builds; in any other build it is `add` and nothing else) is the effect preview program: a game adds scenes in
`start` and the plugin runs one at a time on a clock the developer can pause, scrub and step, with keys, `gk-ctl gallery` commands and
a still per scene for the shot gate. It never writes the World (a scene that keeps state keeps it in its own `userdata`), so the rewind history and `history verify` see
the same World with or without it, and its frame and event hooks do nothing while the history replays a logged frame or event. Add it with `try app.add(engine.gallery)` (docs/dev-loop.md "Effect gallery").

**Device settings (`engine.settings`).** `engine.settings.load(Settings, ctx)` and `save` keep volumes, vsync, haptics and the like in
`device/<id>.json` under the saves root, outside the World save ([device-settings.md](device-settings.md)). A driven run (`Context.driven`: script, recording or given seed), and a headless run
without a saves root, touch no disk.

**Saves (`engine.saves`).** A game opts in by declaring `pub const Save = engine.save.WorldModule(World, .{ .version = 1 })` in its
module (docs/world.md "Saves"; a `Save` that is not that module for the game's `World` is a compile error); the Loop then wires the
plugin to it. Loading stays the game's decision, in its `start`, after it built the new World. **Catch the error, never `try` it, and
decide what a failure means for the player:**

```zig
const saves = ctx.get(engine.saves).?;
const loaded = saves.load(ctx) catch |err| blk: {
    std.log.warn("save not loaded: {s}", .{@errorName(err)});
    tellPlayerTheSaveCouldNotBeLoaded(ctx, err);   // or copy <prefs>/saves/run.json aside
    saves.clearLoadFailure();                      // the game has decided: automatic saves resume
    break :blk false;                              // start fresh
};
```

`load` returns false when nothing was loaded (a missing save, a driven or live run, the plugin off, a corrupt save: the store has
already moved a corrupt file aside as `.corrupt-<n>` and tried `.bak`, so the first background of the new run writes a fresh save).
The World and the clock are replaced all or nothing. A save that is newer than this build (`VersionMismatch`), does not apply, or
cannot be read returns its error and leaves the new World; a `try` there would fail the launch on every run. That failure also sets
`load_failed`: automatic saves stop, so the first background of the new run does not push the player's file out. The game's decision
is the call that ends it: tell the player, or copy the file aside, and then `clearLoadFailure()` (or `saveNow`). After that the old
file survives one more save as `<slot>.json.bak` and is gone after the next (a newer-build file is set aside by that first save as
`.newer-<n>`). The first skipped save is logged once with the reason.

The plugin writes on `background` (`on_background`), `terminating` (`on_terminating`) and at shutdown (`on_quit`), through the atomic
`Store.save` of the serialized document (a temporary file, fsync, rename: the previous save survives a kill), synchronously in the
event callback and under `host.watchdog.allowStall`, in `SDL_GetPrefPath(Config.org, app name)/saves/<slot>.json` (`slot`, default
`run`); a save over 250 ms is logged. It writes in the `after_event` hook, so what the game's own `background` handler put in the
World is in the save. Plugins added before `engine.defaults` run their `after_event` after it (reverse order), so what such a plugin
writes in the same event is not in that save; add them after `engine.defaults`. The quit save runs from `Loop.teardown`, before the
game's `quit` and before any plugin is torn down, so a `setWriter` fill may read any plugin; what the game writes in `quit` is not
in it, and the background and terminating saves cover that. A save is skipped when the document equals the last one written (World
and clock, by hash): background then terminating with no change writes once, while an event or `frame` hook that wrote the World
without a tick is saved. It also skips: a run with no window (unless `State.root` names a directory, which tests use), a driven run
(script, recording, `--gk-seed`, `--gk-restore`), `App.live` (the `zig build dev` watcher's image decides the start), `App.past` and
`inHistory()`, a failed `tick`, `frame`, `event` or `after_event` hook (`App.aborted`, set held or not: the World may be half-mutated,
so a save would keep that; a `draw` or `present` failure, a lost device, still saves) and a failed load. A failed automatic save is
logged and kept in `last_error`; the game goes on with the previous save. `saveNow(ctx)` writes a checkpoint on demand (the same
skips, except it ignores `load_failed` and clears it, and it never skips an unchanged document), `setWriter(userdata, fill)` fills a `save.Doc` yourself for a game with its own
envelope, and `useWorld(Module, .{ .slot = .. })` picks the module in `plugins`. Opt out by setting `enabled`, `on_background`,
`on_terminating` or `on_quit` in `plugins` after `add`, or by leaving the plugin out (`engine.defaults` includes it). A save written in
the game's own `event` or `quit` code (the older recipe) keeps working; delete it when moving to the plugin, or the quit saves twice.

**Signed saves.** `saves.sign = true` in `plugins` (off by default) makes the plugin write signed saves ([formats/save.md](formats/save.md)
"Signed saves") and report how far the save it loaded can be trusted: `ctx.get(engine.saves).?.trust` is `verified`, `first_seen`,
`suspect` or `unchecked`. It detects edits and never changes or blocks a load: every parseable save loads with the same data. Turn it
on one release after the release that ships a build that reads v2, because an older build answers `VersionMismatch` to a signed file.
The key lives in the platform's secure storage ([host.md](host.md) "Save signing key"). Android is automatic, and the game needs
`.maven.glue.credentials = true`. On iOS the plugin uses no key storage until the game ships `GkCredentials.swift` and sets
`saves.key_backend = host.credentials.nativeKeyBackend()` in `plugins` (the plugin never references the iOS symbols otherwise, so a
game without that file still links). Without a key store, and on desktop, saves stay v1 and `trust` stays `unchecked`.

The order is fixed. `load` (or `prepareSigning(ctx)`) runs first, in `start`, before the game's own saves: on a device with no key it
makes one in memory, signs every save already on disk (`Store.adopt`) and stores the key last, so a crash in between just repeats the
work. Every load of that launch is `first_seen`. A save never makes a key: it uses the key that exists and writes plain v1 without
one. So a game that never calls `load` (it starts a new run each launch, or it uses `setWriter`) must call `prepareSigning(ctx)` in
`start`, or its saves stay unsigned. No other save may be in flight then: `adopt` rewrites files in place. If the storage cannot be read right now, the plugin never makes a new key: that launch saves
plain v1 and `trust` is `unchecked`, so an honest player can be `suspect` later. Do not punish on `suspect` alone. A file `adopt`
cannot read or write is retried on one more launch, then the key is stored anyway and that file loads as `suspect`. The key is not part
of any snapshot and never logged; its Zig copy is zeroed in `deinit` (Java and the OS may hold copies until they are collected).
Rolling back to an older genuine save is not detected.

**Zero allocation, with exceptions.** The per-tick and per-frame rule (docs/architecture.md) holds once warm, except: the background,
terminating and quit saves and `saveNow` (the document, its bytes and the store are made for the write and freed; a save is rare and
the app is about to stop or the game chose the moment), the
regrowth of caches after a `low_memory` trim (the text engine's pages and the drawer's buffers are made again by the first frame that
needs them: that is what the trim was for), and the profiler, which charges an event's allocations to the next frame.

**The World by path (docs/world.md "Paths").** `Loop.init` (not a plugin, so it does not depend on `engine.agent` being added)
wires the World to the host: the `world.*` actions of live control and scripts (`gk-ctl world get|find|count|list|hash|snapshot`,
and the dev-only writes `set|spawn|despawn|snapshot load`), the World conditions of `wait_until` and `expect`, the dev tools'
World window and console `get`/`set`/`spawn`/`despawn`, and tune by type. `engine.worldQuery(ctx, world, "name", fn)` adds a
named condition for `wait_until`/`expect` (`fn (*const World) bool`, or `fn (*const World, Arg) bool` with `Arg` an enum, an
integer, a bool or `[]const u8`, called as `.{ .query = .{ .name = "rune_ready", .arg = .fire } }`; a bad, missing or surplus arg
fails the step and names the query and the type it takes); call it from `start`. A World field whose type declares `pub const tune` joins the
Tunables window by itself, so a game no longer registers its World fields with `host.tune.register`; a field it did register
by hand keeps that registration (docs/devtools.md). Without `-Dagent-control` only the read actions and conditions exist.
All of this is registered once per process, after the game's `start` and any live-restart restore: the restore writes into
the same World, so `ctx.world`, the tunables' field pointers and the `worldQuery` conditions follow the restored World.

Render, the text engine and the audio mixer allocate through `host.profiler.CountingAllocator` views tagged `render`,
`text` and `audio` (and `host.efk` counts Effekseer's allocator hooks under `effects`), so a script's `allocs` budget and
`gk-ctl profile` see their growth (steady-state frames allocate nothing: `engine-smoke` checks `allocs == 0`, `efk-demo
--check` checks the Effekseer hooks).

The host keeps what it did before: lifecycle, the pointer and key routing, the fixed-step clock, agent scripts and live
control, dev tools time controls and the profiler frames all stay in `app.zig`; plugins do not duplicate them.

## Frame

`Frame` is what `draw` fills, in storage the Loop allocates at setup (never in a frame) and binds before any `draw`
hook, so plugin order does not matter and `render` can be replaced. Fields: `f.ctx`, `f.alpha`, `f.dt`, `f.size` (drawable
pixels), `f.clear`, and fixed-capacity lists that fail with `error.CapacityExceeded` when full and log one warning at
80%:

| List | What | Default capacity |
|---|---|---|
| `f.below`, `f.world(w)`, `f.solid(..)` | World commands under everything | 4096 |
| `f.layers`, `f.layer(gpu.Layer)` | Explicit layers in push order: several world layers, sprites, particles, offscreen, post brackets, 3D scenes | 16 |
| `f.screens` | UI screens (`gpu.UiLayer`: commands, paint table, texture table), bottom to top; the ui plugin fills it, a game with its own UI pushes here | 8 |
| `f.above`, `f.over(w)` | World commands over the UI and the layers, under the dev overlay `f.top` (the profiler overlay, the failure line) | 4096 |
| `f.effects` | Frame effects (screen wipes), after the last layer | 4 |

The `engine.ui` screens paint after the game's `draw` and before the glyph capture, and not on a frame that called `f.skipPresent()`. Its layers are reserved in `screens` during the plugins' `draw` hooks, so the order below holds, but they are empty until the game's `draw` has returned. A game's own `draw` edits to a screen therefore show in the same frame.

On screen the order is `below`, `layers`, `screens`, `above`, then `f.top` (the dev tools overlay, one optional layer; `engine.devtools` sets it); `f.display()` composes it into the `gpu.Frame` the drawer
takes (always as `layers`, so it carries the paint table, textures and effects), and `f.text` is the shared glyph atlas.

`f.get(Plugin)` is `ctx.get(Plugin).?` (it panics when the plugin was not added, and is a compile error for a plugin without a `State`). `f.readWorld(W)` is the game's World, const.

`f.text_engine` is the ui plugin's text engine, set by the Loop before any `draw` hook runs, so every plugin and the game can lay out text
of their own (`host.WorldText`, [host](host.md#world-text)) with or without screens attached. It is null without a host window (headless
runs, tests) and when the ui plugin is not added, so check it. The Loop captures the engine's glyph uploads into `f.text` once per frame,
after the game's `draw` and before `present` (and before the skipped-frame hold above), so every glyph laid out in the frame, by the
screens or by the game, reaches the drawer in that frame. The Loop captures only while `f.text` is null, so a game that replaced the ui
plugin and sets `f.text` itself is unaffected.

`f.dt` is the real time in seconds since the previous drawn frame, for UI animation and other presentation work (a game need
not read `SDL_GetTicksNS`). It equals `ctx.frame_dt`, which the game's and the plugins' `frame` hooks see (a UI tween advances
there; `tick` sees 0, like `alpha`). A game that replays or rewinds (a replay game) never uses it for rules: those use
`ctx.dt`, the fixed step, so replays and rewinds stay deterministic. Other games may (GKIT-D85). It is 0 on the first frame and after a suspend or a minimised stretch, capped at `host.app.max_frame_dt`
(0.25 s) after a stall, and not scaled by `gk-ctl` time controls (it keeps running while the game is paused). Under a fixed
step (`--gk-fixed-step`, and `--gk-script`, `--gk-record` and `--gk-capture`, which force one at `Config.fixed_step` or `hz`; not a live `gk-ctl run`) it is the fixed step
from the first frame on, so such a run sees the same value on any machine. Headless runs draw no frames
(`engine.headless` has no frame call); a frame built without a host gets 0, and the loop-level tests pass any `dt` they like.

Capacities are the game's: `pub const frame_capacity: engine.FrameCapacity = .{ .world =
8192, .overlay = 4096, .layers = 16, .screens = 8, .effects = 4 }`. Using `draw` for anything but filling the frame is
a mistake: the World is const (`world: *const World`, `f.readWorld(W)`).

## Stepping without a window

```zig
var h = try engine.headless(Game, gpa, .{ .seed = 7 });   // start has run; plugins that need a window stand down
defer h.deinit();                                          // game quit, plugin deinit, free
try h.tick(600);                                           // stops early when the game called engine.quit(ctx)
h.hash(); h.world(); h.ticks();                            // gabkit.world.hash, *const World, ticks done
const image = try h.writeSnapshotAlloc(gpa);               // World + ticks + seed (gk.app); h.restore(image, &report)
try h.restoreWith(image, &report, .{ .max_container_bytes = 8 << 20 });   // the same under a restore budget
```

That handle is the whole headless surface; the loop behind it is not public (`HeadlessOptions` is `.seed` and `.hz`: the
tick rate, the game's `Config.hz` when null). Its World, seed, tick count, snapshot, restore and hash are
`gabkit.world.App.headless`'s (the Loop holds one), so an image written here restores in a plain gk_world headless App
of the same World and the other way round: there is one headless path. A restore replaces the World, the tick count and
the seed; plugin state is not in the image. It builds the restored World on the side and swaps it in only on success,
so any failure leaves the World, ticks and seed as they were. `restore` uses the default `gabkit.world.snapshot.RestoreOptions`;
`restoreWith(image, &report, options)` sets them: `max_container_bytes`, the restore budget for the containers the image
sizes (512 MiB by default; past it, `error.RestoreBudgetExceeded`, and the report names the container), and
`max_type_bytes`, the largest type section accepted (1 MiB by default; past it, `error.BadImage`). A mobile game sets
the budget near its real need (docs/world.md). While a tick failure is held, `writeSnapshotAlloc` returns `error.TickHeld`:
the failed tick's partial effects (the plugins before the failing hook, and the game's own writes before its error) stay in
the World until `resume` runs that tick again, so plugins before the failing hook tick twice for that tick. `hash` still
answers and includes those partial effects. It is how `host/example/engine/game.zig` tests;
`src/engine/headless_test.zig` reaches the loop for lifecycle, failure and frame tests.

## Live restart

Under `zig build dev` a game on this App restarts into a new build with its World (docs/dev-loop.md "Live restart with
state"; `host/src/engine/live.zig`): in a desktop build with agent control the Loop announces itself to the watcher, polls
the status file at the host's frame boundary (`boundary`, an optional `host.app.Callbacks` hook the host calls before
anything else in a frame, even while minimized), and when asked writes `writeSnapshotAllocWith` plus a `gk.live` state (the
window rectangle and the game's name) and stops with exit code 76. With `--gk-restore IMAGE` every launch still runs the
plugins' `start`, then the game's `start` (it sizes containers and registers agent queries, tunables and UI, once per
process, so they survive a restart), then restores the image over the World with `on_field_error = .default` and `lacking =
.take`, then runs the `ready` hooks (GKIT-D82). The restore overwrites the World data `start` wrote; the tick count, the
seed and every `Rng` kept in the World continue from the image. The image overwrites only what it holds: a field new in
this build (an `Rng`, an id, a container) keeps the value `start` gave it, a runtime container saved unstarted is the one
`start` made, and one `start` sized larger than the saved one keeps that size (docs/world.md, `lacking`, lists the
exceptions). An id or pointer that `start` took into a container the image holds is not valid after the restore: the
container now holds the image's rows, so the id can name another entity. Set those in `ready`. A plugin's `start` sees the World before the restore and
anything it writes there is overwritten; World-derived plugin state belongs in `ready`, which sees the restored World. A
restore that fails changes nothing (restores are all or nothing), so the game goes on with the fresh World its `start`
made at the launch seed, and the log says why. The fields the restore reset are logged, put in the dev console and shown
on the overlay for 10 s. F5 or `gk-ctl
fresh` (`engine.fresh`) asks the watcher for a fresh World. While a tick failure is held under live control, the restart
image is the World before that tick (GKIT-D69), not the partial one `writeSnapshotAlloc` refuses to write: the rewind
history rebuilds it (live: its newest image, replayed through the log to the failed tick; in history, when the tick
failed in a replay: the World at the cursor, and the restart keeps carrying the log with the failed tick), and the
restart encodes that, at the tick count before the failed tick (docs/dev-loop.md). With history off the image is the World as the failure left it.

## Rewind

A dev build on desktop keeps a rewind history of the World (docs/dev-loop.md "Rewind"): one image a second and a log
of ticks, frames, events and World edits, so `gk-ctl rewind T` puts back any tick of the last 30 s and `gk-ctl
replay-to head` runs the logged inputs forward, also on changed code after a live restart. It is on under the `zig
build dev` watcher or with `--gk-listen` (not for scripts), `--gk-history SECONDS` sets it per run, and
`Config.history` per game (`null`: off). Release and device builds compile it out.

What it asks of a game: everything that decides the next tick lives in the World and comes from `ctx` (the `Rng` from
`ctx.rng`, the time from `ctx`), never from a global, the wall clock or a platform random; then a replay is exact, and
`gk-ctl history verify` checks it. The `frame` hooks are replayed with the logged `alpha` and `frame_dt`, so a `frame`
that writes the World is fine. There is no hook after a rewind: state a plugin or the game derived from the World (an
index, UI motions, particles) is not rewound and may be stale until it is rebuilt; the audio plugin stops its voices
on a rewind and mutes replay (stopping what the replay started). In history the game's `event` sees no event, lifecycle
ones included (plugins still get those: `App.past` is true for a logged event the replay delivers again, so audio and saves stay
still; a live one arrives as real, with `App.inHistory()` true, so audio pauses and caches trim but nothing saves the past World;
the latest resize and foreground state reach the game once the run is live), a
dev-tools command that writes the World is undone and a World tunable waits for the branch.

## Not yet

- Plugin-state snapshots and registry hooks (agent paths over the World shipped in E4: "The World by path" above).
- E2b: porting the examples and horde, deleting `Callbacks(Game)`, moving the hidden globals (drawer guard flags,
  profiler `global`, assets root, crash state) into plugin state.
- The failure line is drawn by the profiler overlay path (profiler builds); the dev tools console drawer takes it over
  when it lands.

## Check

```bash
cd host
zig build test-engine        # plugin contract, ordering, errors, headless hash and zero allocation, the example World
zig build engine-smoke       # the example headless under example/scripts/engine.zon: no allocation per frame, a shot, quit
zig build engine-example     # build host-engine-example; run it with no arguments for a window
```
