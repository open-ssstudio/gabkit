# Dev tools

The SDL host exports `gk_devtools`. Use `@import("gk_devtools")` or the equivalent `gk_host.devtools` namespace. A
game opts in with a `Dev` at a stable address. The existing `-Dagent-control` option controls compilation. It defaults
to on for Debug, and the host's default ReleaseFast tools leave it off. The Profiler tab also needs `-Dprofiler`.

## Game setup

```zig
const gk = @import("gk_devtools");

const Fog = struct {
    density: f32 = 0.5,
    tint: [3]f32 = .{ 1, 1, 1 },

    pub const tune = .{
        .density = .{ .min = 0, .max = 2, .step = 0.01, .unit = "/m", .doc = "Ground fog density." },
        .tint = .color,
    };
};

// In the game's init, after initializing its fields at their final addresses.
try game.dev.init(ctx.gpa, .{});
errdefer if (ctx.dev == null) game.dev.deinit();
game.dev.declareGroups(&.{"combat", "scene"});
try gk.tune.register(&game.dev, "fog", &game.fog);
try game.dev.command("give_xp", giveXp, &game, .{ .doc = "Grant experience.", .args = &.{"n"} });
game.dev.onTouch(&game, markRunNonReplayable);
try game.dev.attach(ctx);

// In frame(), append the optional layer after the game's UI and post brackets.
if (game.dev.frame(ctx)) |overlay| {
    layers[count] = overlay;
    count += 1;
}
```

Initialize the `Dev` field with `.{}` and call `dev.init(ctx.gpa, .{})` before registering game settings. A game
that only uses the built-ins can call `attach` directly. SDL app teardown releases the attached dev tools. If
initialization fails before attachment, release the dev tools with `dev.deinit()`. After attachment, `dev.deinit()`
asserts: call `dev.detach(ctx)` first (the host does both at shutdown), because `ctx.dev` and the agent bindings point at the
instance.

The game reads its own settings directly. The host applies edits at the boundary before ticks. The registered
pointers and callbacks must remain valid until the game quits. `onTouch` takes a context pointer and a `fn (*T) void` and runs after a
successful game command or a batch of edits that changed live settings. With agent control off, setup calls are
no-ops and `frame` returns null.

Field initializers supply reset values, including values supplied by an enclosing initializer. A field without one uses
its value at registration. Reflection supports floats, integers up to 128 bits, bools, enums, arrays and Zig vectors
with two to four float components, and structs with `x/y/z/w` float components. Other plain structs form nested
groups, producing paths such as `fog.noise.speed`. A `.color` hint marks a float RGB/RGBA array or a colour struct
with colour channels, including GabKit UI's byte RGBA. `.skip` excludes a field. Dragging and stepping use bounds
inferred from the default's magnitude and the field's type wherever a min or max hint is absent. Exact entries,
console, agent and file writes clamp to declared bounds and the field's own range. Byte colour channels accept
normalized values from 0 to 1. A clamp is reported.

The registry holds 1,024 leaves by default, including render and audio built-ins. Set
`dev.init(ctx.gpa, .{ .tune_capacity = 2048 })` to change that limit for the session. The registry allocates its row
storage once. A registration that would exceed the limit returns `error.TooManyTunables` and logs the requested
total and capacity. The override file limit stays at 64 KiB and the `get tune` reply limit stays at 56 KiB, including
live-control framing. The number of rows that fit depends on the encoded paths and values. An oversized reply returns
`reply_too_large`. Register up to 48 game commands within the agent's command capacity. The console built-ins `set`,
`get`, `reset`, `save` and `help` are reserved, as are `tune.set`, `tune.reset` and `tune.save`; registering one is a
compile error.

## Panel and console

- **F1** toggles the docked panel. Search matches dotted paths and field docs. An asterisk marks a changed field.
  **R** resets a row or its group. Use **Reset all** for the entire registry. Hover shows the field's documentation.
  Tab moves through controls, number fields support keyboard steps and mouse scrubbing, and clicking a value opens
  exact text entry. The colour swatch opens a numeric RGB or RGBA editor. Keyboard navigation goes to the panel
  while a panel control has focus or the mouse is over the panel.
- **Pause**, **Step tick** and **Speed** use the same clock as live agent control. The panel continues receiving
  input with simulation paused. **Pause** interrupts an active live `step N` and leaves the game paused.
  The live reply reports the ticks completed before the interruption.
- **Backtick** opens the console. Use `set fog.density 0.6`, `get fog.density`, `reset fog`, or `reset *`.
  Use `save` to write the override file. Compound values use JSON arrays, colours use channels in 0–1, and enum
  names can be bare or quoted.
  **Tab** completes command names, tunable paths and enum values. **Up/Down** recalls command history. Scroll the log
  to see earlier output. Games can add a line with `dev.log(bytes)` from the host thread.
- Typed commands accept positional arguments, for example `give_xp 500`, or a JSON object. Zig reflects parameter
  types. Use `.args` for names in JSON and help. The default name for a single parameter is `n`, and multiple
  parameters use `arg1`, `arg2` and so on. The only pointer type accepted in an argument is `[]const u8`. Its bytes are valid only during the
  callback. Copy the bytes if the game needs to retain them. Arguments containing whitespace use JSON quotes.
  A returned error is shown in the console or in the agent reply.

The host reserves override storage at attachment. It creates the editkit surface, text atlas and capacity-sized
panel buffers on the first open and reuses them on later opens. The grid recycles the visible widgets. Value changes
update the affected properties, and a search or new registration rebuilds the list. The composite layer can go over
a game that uses its own UI text engine.
If creating or updating the surface fails, the host logs the error once and disables the overlay for the rest of the run.

## Overrides

**Ctrl+S** or **Save** atomically writes a flat JSON object (format v1) to `tune/overrides.json`. For registered
paths it writes current non-default values and removes paths at their defaults. It carries forward every unregistered
member from the existing file, preserving the spelling of its key, its value, and the order among those members.
Save uses compact JSON if the pretty form would exceed 64 KiB. A malformed file returns `InvalidOverrides`. An
unloaded edit or a detected editor race returns `OverridesChanged` and leaves the file in place. The host reloads it
at the next frame boundary.

Pass `--tune-file PATH` or `--tune-file=PATH` to use another file. Loading happens at the first frame boundary
after attachment, before the game's tick and draw. The host uses the same path for saving. If the game never
attaches, the host warns at shutdown.

The first load edits only paths present in the file. On reload the desktop watcher resets an omitted path if the
previous load or save supplied its value. Late registrations, including audio rows, receive matching values from the
cached document. Invalid entries leave their fields in place, and malformed documents preserve the cache.
Invalid entries are logged when matched. Unresolved paths are logged at a frame boundary, once per path for each
change in document content. Call `dev.declareGroups(&.{"combat", "scene"})` before the first frame to suppress
unknown-path logs for settings you expect to register later. Prefixes match on a dot boundary, so `combat.damage`
matches `combat` and `combat_ui.scale` still logs. When rows under a declared prefix register, their saved values apply
and remaining unknown paths under that prefix, such as a misspelled `combat.dammage`, are reported once. Register a declared group's rows
before the next frame boundary, or its not-yet-registered saved keys are reported while it is partly registered. The call replaces the declaration list.
Keep the slice and strings valid until replacement or shutdown.

Saving updates the cache and skips changed fields with non-finite values, logging each skipped path.
`try dev.exportDiff(path)` writes `path: default -> value` for changed rows.

```json
{
  "fog.density": 0.6,
  "fog.tint": [0.8, 0.9, 1.0]
}
```

Opt-in adds the host's `bloom`, `grade`, `dof`, `fog` and `lights2d` settings. A registered game path takes
precedence over the corresponding group. Edited leaves apply to render settings for features the game already uses.
For built-ins the default mode passes through each authored value. The displayed default freezes at the
first authored render value observed for the group. An explicit override forces its value across affected instances and is saved even if it matches that
reference. Reset restores per-instance authored values. For an SDL mixer created in the app, `audio.master.gain_db` and
the first 64 buses (`audio.bus0.gain_db` and so on) register as available. An audio row's displayed default is the
game's requested gain at registration. Audio edits use the mixer's gain ramp and reset restores the game's
current requested gain.

## Agent control

```sh
gk-ctl call give_xp --json '{"n":500}'
gk-ctl set fog.density 0.6
gk-ctl get tune
gk-ctl call tune.reset fog
gk-ctl call tune.save
gk-ctl help tune.set
```

`get tune` returns current values keyed by dotted path. Tool help reports the typed command's arguments and docs
via the same `Agent.Spec` as the scene editor. `set` maps to `tune.set`, which also accepts a JSON object with
`path` and `value` fields. The live reply gives the value staged for the field and a `clamped` boolean. A
`--gk-script` can use the same command names.

```zon
.{ .call = .{ .name = "tune.set", .args = "fog.density 0.6" } }
```

## Profiler tab

Open **Profiler** to view recent frame times. Click a column to pin its frame, or select **Follow latest** to
resume following the newest one. The selected frame shows a per-thread timeline, a table ordered by exclusive zone
time, render counters, memory allocation activity and the submit-to-fence GPU estimate (`GPU~`). The headline shows the frame's
delivered time (the next frame's `frame_ns`; the newest frame shows its callback span, marked `(span)`), then, in milliseconds,
**Work** (CPU time without the wait; it includes FENCE, the GPU-sync and slot-reuse fence waits) and **Wait** (time blocked in
the swapchain acquire or the presenting submit: vsync, compositor or GPU back-pressure, zone `host.present.wait`); the wait is
idle time, so the table leaves it out. Read `GPU~` next to Wait to tell a GPU-bound frame from an idle one. Hover a timeline zone for
its name and duration. Scroll the timeline if there are more lanes than fit.

The spike threshold controls the line on the chart, **Arm spike** and **Pause on spike**. **Capture 120** writes a
120-frame capture, and **Arm spike** waits for a frame over the threshold and keeps its lead-up. Both use the
[existing profiler capture format](host.md#frame-profiler) and write under `--gk-out` (default `artifacts`).
**GPU sync** waits on the GPU fence and changes the timing it measures.

## Migrating from 256-row tune

- Call `dev.init(ctx.gpa, .{})` (or with `.tune_capacity`) before the first registration.
- Register every page on one `Dev` and never swap pages. Save keeps keys it does not own, so one page no longer erases
  another.
- Use `dev.declareGroups` for groups that register later, and register a declared group's rows before the next frame
  boundary.
- Call `dev.detach(ctx)` before `dev.deinit()` instead of clearing `ctx.dev` by hand. It removes the agent bindings and
  clears `ctx.dev` only if it still points at this instance, so a pointer you already cleared is fine. `deinit` asserts
  that nothing is attached and resets the `Dev`, so `init` and `attach` work again afterwards.
- `Registry.capacity` is now `Registry.default_capacity` (1,024); the running limit is `dev.registry.storage.len`.
- `Cache.values` is gone, and `Cache.loadFile` takes no byte buffer. The cache keeps a parsed document of its own.
  Read live values from the registry rows (`registry.find(path).?.value()`) and saved ones from the override file.
- `save` and the other console built-ins are reserved command names.

## Checks

From `host/`, use `zig build test-devtools` for reflection, overrides, typed commands, registry specs, built-ins and
the warm allocation check. `zig build horde-devtools -- --check` drives the real app callbacks using a startup file,
console input and agent commands. It checks saving and hot reload, opens and closes both surfaces, pins a profiler
frame, and verifies a 120-frame panel capture with `gk-prof summary`. It writes `artifacts/dt1/panel.png`,
`console.png` and `profiler.png`. `zig build horde-devtools-bin`
installs the Debug executable for `--gk-listen` sessions.
