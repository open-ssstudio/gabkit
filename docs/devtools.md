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
// Until attach hands the Dev to the host, a failure frees it here. `ctx.dev` is `void` without agent control.
errdefer if (comptime host.devtools.enabled) {
    if (ctx.dev == null) game.dev.deinit();
} else game.dev.deinit();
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

With the engine App none of this is needed: `engine.devtools` owns the `Dev`, attaches it and sets `Frame.top` to the overlay in its `draw` (docs/engine.md). It also draws the failed-build banner there. A game that builds its own frame calls `dev.buildBanner(size)` (null while the last dev build is good) and pushes the returned `bars` and `text` quads over its UI (docs/dev-loop.md "What the game shows").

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

### Toggle keys

F1 shows and hides the dev tools. A game that needs F1 for itself, or a laptop where F1 is a media key, picks others:
`dev.init(ctx.gpa, .{ .toggle_keys = &.{ .f1, .ctrl_p } })`. The keys are `.f1` to `.f12`, `.ctrl_p`, `.ctrl_d`, `.ctrl_k`
and `.ctrl_e`, up to four at once. The list replaces F1, so name `.f1` to keep it; an empty list is `error.NoToggleKey`, since the tools could not be shown
again. `dev.setToggleKeys` changes it later. The keys arrive through the host's own event path, so the game needs no SDL event filter. The File menu and the
hotkeys hint show the first key. The backtick, Ctrl+S, Ctrl+F and F3 stay as they are. F8 saves a play-test mark (`Options.mark_key`, "Play-test mark"), unless it is a toggle key.

### Dev tools by touch

A phone has no F1. Hold three fingers still on the screen for 0.6 seconds and the dev tools open, in a layout made for
fingers. The same gesture closes them. It is on by default in every build that has the dev tools, needs no
`app.Config.fingers`, and works on a touch screen of a desktop too. A game that holds three still fingers in its own play,
or does not want the gesture, sets it:

```zig
try game.dev.init(ctx.gpa, .{ .touch_open = .{ .fingers = 4, .hold = 0.8, .slop_mm = 4 } }); // four fingers, 0.8 s
try game.dev.init(ctx.gpa, .{ .touch_open = null });                                          // no gesture
```

`fingers` is 2 to 5, `hold` is in seconds and `slop_mm` is how far a finger may drift (millimetres, from the screen's DPI).
A bad value is `error.InvalidTouchGesture`.

**What does not open them.** The gesture needs exactly `fingers` fingers down, all within the slop of where they landed,
for the whole hold, counted from the last landing. A finger that lifts, drifts, or one more that lands spoils the attempt
until every finger is up. So a one-finger tap, a long press, a drag, a pinch and a three-finger swipe never open the
tools. The mouse and a pen are not fingers here.

**What the game sees.** Until the gesture completes the fingers reach the game as usual: the first is a `pointer_down`,
every one is an `Event.finger` (with `Config.fingers`). When it completes the game gets a `pointer_cancel` and a `cancel`
for each held finger, the same as a focus loss, and then nothing more of those fingers until all are lifted: not their
moves, their ups, or a finger that lands in between. A game that must not even see the start of the hold sets a gesture
with more fingers than its own play uses.

**While the tools are open** a finger over a window, a strip or an open menu belongs to the dev tools. The game gets no
`pointer_*` for it, and an `Event.finger` for it is `captured` (also a second finger, which never raised `pointer_*`
anyway). A finger on the game, away from every window and strip, is the game's as before.

**The touch layout.** The dev UI is drawn at a zoom so that its controls fit a finger: `Options.touch_ui` is `.auto` (the
touch layout on Android and iOS, and on any device where the gesture opened the tools; F1 on a desktop keeps the desktop
layout), `.always` (to see the phone layout on a desktop, for example with `--gk-device`) or `.never`. `Options.touch_scale`
is the zoom (device pixels per dev UI pixel, 1 to 16); null takes the screen's DPI divided by 100, between 1 and 4, which
makes the 24 px menu bar about 6 mm tall on a phone, but never so large that the canvas is under 340 px wide (a 1080 px
portrait phone gets 3.2, which is 4.7 mm at 400 DPI, so that the Console's filter row and the Tunables window fit), nor
that half the screen's height is under 240 px of canvas (a 1080 px tall landscape phone gets 2.25), so that the Console
prompt still fits above the keyboard. A desktop at 96 DPI stays at 1. In the touch layout:

- The toolbar has a close button at its left end (the tooltip says "Close the dev tools"). File > Close dev tools works too.
- A window's resize band is 10 px each side of its edge instead of 3 and 2, so a finger can grab it. Drag a window by its
  title bar as before (it starts after 5 px, which is 5 zoomed pixels).
- Scroll by dragging: the Tunables grid and the game windows (a drag past 10 px scrolls with inertia and does not click the
  row under the finger), the Console log, the World list and the Profiler's call tree (a drag past 6 px scrolls them a row
  at a time, dragging down shows what is above). A tap on a row, a button or a field does what a click does.
- A tap on a text field shows the on-screen keyboard. While it is up the dev UI shrinks to the part of the screen above it,
  so the Console prompt stays in sight, and grows back when it goes. The layout you arranged is not touched: a window the
  smaller area pushes in is only drawn and hit-tested inside it, goes back where you put it when the area grows (unless you
  moved it meanwhile), and the saved layout keeps your rectangle. This holds for the zoom too.
- The toolbar is about 480 canvas pixels of buttons, and a portrait phone is 340 wide, so the buttons past Bookmarks (the
  Quality list, Capture, Save and the Console) are cut off there. Everything on the toolbar is also in the menus (Save in
  File, the windows in View, Capture in Tools), or use landscape. The Profiler is 360 wide at the least, a little more than
  that canvas.

**Without a touch screen.** `.always` with `touch_scale` shows the layout on a desktop with the mouse. A game with
`Config.fingers` can run the gesture from a script or live: `gk-ctl finger down 0 300,300`, `finger down 1 400,300`,
`finger down 2 500,300`, then `wait-frames 45`. The gesture cancels those fingers when it fires (the host forgets the
agent's fingers as on a focus loss), so there is no `finger up` to send. Under a fixed step the hold counts whole frames,
so the run is the same on every machine. A game without `Config.fingers` cannot script fingers, and
uses F1.

**Device check (not yet run on a device).** On a phone with a dev build of a game that attaches the dev tools:

1. Hold three fingers on the game for a second. The tools open in a large layout, and the game only cancels its touch.
   Lift the fingers: the game does not react to the lift.
2. Tap and drag in the game with one and two fingers, and swipe with three: the tools stay closed.
3. Open the tools. Read the menu bar, the toolbar and a Tunables row with a thumb: every target is easy to hit (about 6 mm).
4. Tap the close button: the tools close. Open them again with the gesture, and close them with the gesture too.
5. Drag the Tunables grid up and down with a finger, then the Console log, then open World and drag its list.
6. Drag a window by its title bar and resize it by an edge with one finger.
7. Tap the Console, tap its prompt: the keyboard comes up and the Console stays above it. Type `help`, press Enter, dismiss
   the keyboard.
8. Touch a value row and the game at once with two fingers: the game gets only the touch that is not on the tools. This needs
   a game with `Config.fingers`, which is what reports the second finger as an `Event.finger`.
9. Rotate the phone with the tools open.

### Game windows

`dev.window(name, options, context, callback)` adds a window of the game's own to the shell. One call adds one panel; the
callback fills it with rows each time it runs:

```zig
try game.dev.window("director", .{ .title = "Director", .rows = 12 }, &game, drawDirector);

fn drawDirector(game: *Game, rows: *gk.Rows) void {
    rows.text("Wave {d} of {d}", .{ game.wave, game.waves });
    rows.value("Spawn rate", &game.rate);                           // bool, integer, float or enum
    rows.valueIn("Boss chance", &game.boss, .{ .min = 0, .max = 1, .step = 0.05 });
    if (rows.button("Skip wave")) game.skipWave();                    // true once, on the run after the click
}
```

`name` keys the layout file (letters, digits and underscores, at most 32 bytes) and `title` is shown in the title bar and
the View menu. Call `window` after `init` and before the shell first opens; it returns `error.TooLate` after that,
`error.DuplicateWindow` for a name in use (the built-in `tunables`, `profiler`, `world` and `console` included),
`error.InvalidWindowName` and `error.TooManyWindows`. A game has at most 8 windows; the shell's four built-in ones and the Bookmarks and
Motions windows make 14 of the 16 a layout holds.

The window allocates its row buffer once when you call `window` (`options.rows` slots of at most 64) and nothing later.
The callback runs only while the window is open and unfolded, at most ten times a second, and at once after input in the
window. Rows past the capacity become a last row that says how many were cut. A text row is cut at 96 bytes and a label at
40, on a character boundary. Dragging a number, typing an exact value or flipping a check writes the game's value at the
next frame boundary, before ticks, and counts as a change of the run for `onTouch` and the rewind history, like a console
command. A value the game changes itself shows on the next run; the panel writes only the rows whose text or value changed.

`context` and the pointers given to `value` must stay valid as long as the dev tools can run the callback, until the game quits,
like the pointers of `tune.register`. The rows are filled again on every run, and the pointers are renewed at each run. An
edit is applied right after the callback has run once more, to the row it was made on: it is dropped when that row's label or
pointer is no longer the same, so a game that rearranges its rows while you type does not write into another value, and
when its window has been closed or folded since. A button's click waits for the run after the edit, so it sees the new value. Numbers
have no range unless you give one (`valueIn`; an integer is held to its type's limits), and a range that is not finite, whose
`min` is not below its `max` or that holds no whole number for an integer is ignored. An integer typed into a row is exact up to 64 bits; dragging goes through a 32-bit
float, so on a very large integer drag in steps or type the value.

Without `-Dagent-control`, `dev.window` is an empty function: it allocates nothing, never refers to the callback, and the
callback and everything it uses are left out of the build. The rows are kept for the dev tools only, so a game keeps its
state in its own fields and does not read it back from the rows.

### Motions window

`dev.addMotions(name, &bank)` lists a `gk_motion` bank in the dev tools, like LitMotion's Motion Tracker: the Motions
window (View > Motions) shows each live motion, sequence and item on one line, with its handle, debug name, shape, kind,
phase, time, loops, value and the UI node and property it drives, and `gk-ctl get motions` returns the same as JSON
(docs/motion.md "Debugging"). Call it after `init` and before the dev tools first open, like `window`; the first bank adds
the window in a slot of its own, so the game keeps all 8 of its windows (`error.TooLate` and `error.DuplicateWindow`
as for `window`; a game window named `motions` is taken). Up to `motion_list.max_banks` (4) banks, each with its own name
(`error.DuplicateMotionBank`, `error.TooManyMotionBanks`; `error.MotionBankNameTooLong` past 32 bytes). The bank and the name must stay at their addresses until the
game quits. A bound motion names its node when the screen is registered with the agent (`ctx.agent.addScreen`). The
window shows 64 lines; past them it only counts the rest, and the last line says how many were left out. `gk-ctl get
motions` stops a bank's list, or the list of banks, short of the 56 KiB reply with `"truncated": true`. Without `-Dagent-control` the call does nothing.

## Shell and floating windows

The dev tools draw as a thin shell (menu bar, toolbar, status bar) and four floating windows: **Tunables**,
**Profiler**, **World** and **Console**. Each window is an instance of GabKit UI's `Window` control (see
[ui-stack.md](ui-stack.md#window-floating-windows)): a title bar with the title, a collapse button and a close
button, and a body the dev tools fill. Everything renders into one window-sized transparent target that the host
composites over the game, so the game's own text engine and UI are unaffected.

| Key | Action |
|---|---|
| **F1** (or `toggle_keys`), or three fingers held still ("Dev tools by touch") | Show or hide everything: the strips and every open window; over the Console shown alone, close it |
| **`** (backtick) | Open or close the Console window (a folded Console unfolds); with the shell closed it opens the Console alone over the game |
| **Ctrl+S** | Save overrides (while the shell or the Console is visible) |
| **Ctrl+F** | Open and raise the Tunables window and focus its search field |
| **Esc** | Leave a text field; a Console opened alone over the game closes |
| **Up/Down**, **Tab** | Console command history and completion |
| **PageUp/PageDown**, wheel | Scroll the console log |

**Windows.** Drag a window by its title bar (it starts after 5 px of movement, so a click does not move it). Resize
it from any edge or corner (a few pixels each side of the frame line); it keeps a minimum size and stays inside the area
between the menu bar and the status bar. The collapse button, or a double click on the title bar, folds a window to its
title bar and unfolds it. The close button closes it; reopen it from the **View** menu. A press anywhere on a window
raises it and marks it focused (a blue line on its title bar). The first-run layout puts Tunables at the right
(340 px wide, the full height between the strips), the Console along the bottom (35% of the height, beside Tunables
on a window at least 900 px wide, else under it) and leaves Profiler and World closed. Opened, the Profiler sits at the
left, below Tunables' search row where it reaches under Tunables, 473 px tall so its whole content shows (less only
where the canvas is shorter); on a short canvas it reaches over the Console. World sits past the Profiler's right edge
when there is room, else below the Profiler, or below the Console's filter row when the room above the Console is too
short. Profiler and World start in front of Tunables and the Console. At 960x640, 1920x1080, 540x1080 and 2560x1440 no
window covers another's title bar or control row whichever of Profiler and World is in front, except the Profiler over
the Console's title bar where both do not fit (960x640). The Console shown alone over the game is not opened in the
layout, and showing, raising or folding it there does not rewrite the layout file. Until you move, resize or fold a
window the layout follows the window size.

**Docking.** Windows float until you drop them somewhere; the empty middle of the screen always stays the game.

- Drop a window with its title bar over another window's title bar to make them **tabs**: the tabs replace the title in
  the shared title bar, the dragged window is the shown tab, and the group is one frame (one rectangle, one fold, one close
  per tab). Press a tab to show it; drag a tab out of the bar to make it a window again. Closing a tab leaves the group,
  and a group left with one window is a plain window.
- Drop a window within 40 px of the left, right or bottom edge of the area to **snap** it into a column or strip, shown by
  a highlight while you drag. The left and right columns run the height between the strips and the bottom strip fills the
  width between the columns; windows on one edge share it equally in the order they were snapped. The first window on an
  empty edge sets how far the column reaches in or how tall the strip is; dragging a docked window's inner edge resizes the
  whole column or strip. A column takes at most half the width (the right one leaves the game a quarter of the width or
  160 px), the bottom strip at most 60% of the height. On a narrow canvas (540 px) two columns shrink below their
  windows' minimum width, and the bodies clip, rather than squeeze the game; a window too short for its share of a column
  overlaps its neighbour instead of leaving the screen. The columns follow the canvas: a resize lays them out again from the stored
  sizes, not from pixel positions. Dragging a docked window by its title takes it off the edge, back to the size it had.
- A press goes to the game only outside every window, so the free middle between the columns takes game input as before.
- Not supported: splits inside a column, a window dropped in the middle of another, and more than one OS window.

- The **menu bar** has File (save, reset all, close), View (a check per window, the game's own windows included, Fade idle
  windows, Window opacity, Reset layout), Tools (pause, step, speed, capture, clear log) and Help (hotkeys). **Window opacity** steps the
  focused window (every window when none has the focus) through 100, 85, 70 and 55%; **Fade idle windows** dims every
  window the pointer is not over to 55% of its opacity.
- The **toolbar** stays a strip: play or pause, step one frame, **Back** and **Live** (the rewind history of an engine
  game, docs/dev-loop.md "Rewind"; Shift+Back goes back one image), speed, the quality tier dropdown (Auto, Low, Medium,
  High), profile capture, save, a button for the Console window, and the build slot at the right. The status bar adds
  the history line (`hist 30 s | 3410 / 3600 | IN HISTORY`) when the game has one.
- **Tunables** keeps search over paths and docs, `*` and a reset button on changed rows, per-group reset, exact entry
  and colour editors. **World** browses the game's World by path (below). **Profiler** needs `-Dprofiler`; it
  does not open without it. Its frame-time graph and thread timeline are rect lists in its own body (`setRects` on two
  nodes: one bar per history sample, one per timeline event up to the profiler's 512), so they clip to the window and a
  window in front covers them like any other content, and a redraw re-emits two display commands without a layout
  pass. Following the latest frame, the window redraws for a newer frame at most four times a second of real time; a
  pin, a hover, a click, a scroll, a control or a resize redraws it at once, and a pinned frame costs nothing while
  nothing changes. Its own cost shows as zones under `frame.devtools`: `devtools.update` (with `devtools.draw`, the
  Profiler's redraw), `devtools.layout` (layout and display list) and `devtools.render` (the dev UI's draw).
- The **status bar** shows frames per second, frame time, Work, Wait and GPU milliseconds and allocations of the latest
  profiler frame (when built with `-Dprofiler`; Work, Wait and `GPU~` as in the [Profiler window](#profiler-window)), the
  last panel message, and the hotkeys. It refreshes four times a second of host `dt`. With `-Dprofiler`, frames per second and frame time average the profiler's measured frame times since the
  last refresh; without it they come from the host's frame `dt`, which under a fixed step is the tick.
- The **Console** window holds the log and the prompt; see below.

**Layout file** (the format is in [formats/window-layout.md](formats/window-layout.md)). Every window's rectangle, folded state, stacking order, visibility, opacity and dock, the idle fade and
whether you arranged the layout persist in `devtools-windows.json`, next to the overrides file (the overrides file
itself stays tunables-only). The file is a version-3 JSON object, `{"version":3,"customized":true,"idle_fade":1,
"dock_sizes":[320,320,240],"windows":[{"name":"tunables","x":620,"y":52,"w":340,"h":566,"collapsed":false,"z":1,
"visible":true,"opacity":1,"dock":"right","group":0,"active":true,"slot":0},...]}`. `dock` is `float`, `left`, `right` or
`bottom`, `slot` the order on an edge, `group` the tab group (0 for none) and `active` the shown tab, and `dock_sizes` how
far the left and right columns reach in and how tall the bottom strip is. A version-2 file is read as an all-floating
layout and rewritten as version 3 at the next change. Unknown windows and fields are skipped, out-of-range values clamp to
the window, and a damaged group is repaired (a group needs two open windows and one shown tab). Windows of the game are
keyed by name: one the game no longer registers is skipped, one the file does not know starts closed at its default place.
Up to 6 KiB is read; a file that is larger, not a version-2 or version-3 layout or has more than 16 windows leaves the
defaults in place and logs one warning, as does a
read error other than a missing file. Such a file is kept: window changes do not overwrite it until you pick
**View > Reset layout** or save (Ctrl+S). It is written atomically when a
drag or resize ends or a window opens, closes, folds or comes to the front, and read once at the first boundary. A saved
Profiler that is open in a build without `-Dprofiler` opens closed. The previous dock's `devtools-layout.json` is
ignored; delete it.

**Input rules.** The shell draws over the game, and the game is always fullscreen: it never resizes or letterboxes for
the strips or the windows. A press goes to the topmost window under the pointer (the whole rectangle, however
transparent the window is: at 30% opacity a press inside still goes to the window, and only presses outside every window
rectangle reach the game; a tab or a docked window counts as a window), else to a strip, else to the game. A press on the game blurs the windows and the shell's
fields. Keyboard events go to the dev UI only while a control has the keyboard focus (a text field, a list, a slider)
or a menu is open, like ImGui: a focused window with no focused field leaves the arrows, Space, Enter and Esc to the
game, whatever the pointer hovers. The wheel and hover follow the same rectangles. The toggle keys, the backtick and
F3 stay editor keys whatever has focus.

**Quality and build slots.** `dev.onQuality(context, callback)` (the context pointer first, then `fn (@TypeOf(context), u8) void`)
is called on the host thread when the toolbar's dropdown changes to a different tier (0 Auto, 1 Low, 2 Medium, 3 High);
`dev.quality_tier` holds the current value, and a game that changes the tier itself calls `dev.setQuality(tier)`, which
clamps it to that range and notifies the callback only for a real change. `dev.setBuildStatus(number, state, detail)` fills the build slot at the right of
the toolbar: `.none` shows "no dev build" (dim), `.building` "build N running", `.ok` "build N ok", `.failed`
"build N failed: detail" in red, where `detail` (at most 48 bytes, for example `file:line`) is shown only for a failure.
Under the `zig build dev` watcher the host fills the slot itself from `.gk-dev/status.zon` (the watcher passes its path in
`GK_DEV_STATUS`; see [dev loop](dev-loop.md#what-the-game-shows)): `building` while a build runs, `failed` with the first
error as `file:line: message`, and a failed or finished build also writes one `build` line to the console log. A game that
runs without the watcher can still call `setBuildStatus` itself.

- **Pause**, **Step** and **Speed** use the same clock as live agent control. The panel keeps receiving input with
  the simulation paused. **Pause** interrupts an active live `step N` and leaves the game paused. The live reply reports
  the ticks completed before the interruption.
- In the console, use `set fog.density 0.6`, `get fog.density`, `reset fog`, or `reset *`. Use `save` to write the
  override file. Compound values use JSON arrays, colours use channels in 0-1, and enum names can be bare or quoted.
  Tab completes and a failed line suggests the nearest name ("Console completion"). `mark NOTE` saves a play-test mark; `bookmark save|jump|delete|list` works on named states ("Bookmarks").
- Typed commands accept positional arguments, for example `give_xp 500`, or a JSON object. Zig reflects parameter
  types. Use `.args` for names in JSON and help. The default name for a single parameter is `n`, and multiple
  parameters use `arg1`, `arg2` and so on. The only pointer type accepted in an argument is `[]const u8`. Its bytes are valid only during the
  callback. Copy the bytes if the game needs to retain them. Arguments containing whitespace use JSON quotes.
  A returned error is shown in the console or in the agent reply.

### Console completion

The prompt ranks what you could mean as you type and lists it above the prompt, best match nearest it, with the usage of a
game command on top (`spawn_foe kind:Kind count:u16  Add foes`) and `N more` when the list is longer than eight. The matching
is fuzzy and ignores case: `gg` finds `give_gold`, `fden` finds `fog.density`, and a match that starts the name or begins
a word (after `.`, `_`, `-` or a capital) ranks higher. It completes

- the command name, including the built-ins and the game's commands (`help` takes the game's commands only);
- the path after `set`, `get` and `reset`, and the value after `set PATH` for an enum or a bool;
- every argument of a game command whose type is an enum (the names) or a bool (`true`, `false`). Other argument types
  show only the usage line.

**Tab** puts the chosen entry in place of the word you are typing and adds a space. While you type, **Up** and **Down**
move the choice (Up goes up the list, to the worse matches). With an empty prompt, or right after a recalled line, they
walk the command history as before. **Enter** runs the line as typed.

A command that fails with `UnknownCommand`, `UnknownPath`, `InvalidEnumTag` or `InvalidValue` (an unknown name, an unknown
tunable path, or a value that is not in the list) logs the error and then one line, `Did you mean: spawn_foe grunt 1`, with
the nearest known word put in place. Other failures get no suggestion, and a World path that does not exist logs the
World's own message. It matches by letters in
order for words of three characters or more, and by a few edits (a swapped or missing letter) for the rest.
`Dev.commands.hints` and `Dev.commands.didYouMean` hold the matching if a game draws its own prompt. They use fixed
buffers, so typing allocates nothing. The hints cover tunable paths and enum values, not World paths or the keys of a
JSON argument.

### Console log

The log is a fixed ring of 256 entries (`logs.Ring`, no allocation after attachment). Each entry has a time (SDL ticks,
shown as `mm:ss.mmm`), a severity (`info`, `warn`, `error`), a category (`tune`, `cmd`, `agent`, `game`, `engine`,
`build`) and up to 192 bytes of text. An identical line (same severity, category and text) right after the newest entry
raises its count (`x3`) instead of adding a row. The Console's header has severity toggles with counts, a category
dropdown and a search field (it matches the text and the category name); errors are red and warnings amber. The
Console window's close button, the backtick or the **Console** entry in the View menu hides it, and Esc in the prompt
leaves the prompt.

```zig
dev.log("loaded level 3");                       // info, category game
dev.logAs(.warn, .engine, "texture atlas 87% full");
dev.setBuildStatus(41, .failed, "src/waves.zig:42");
```

`dev.log` and `dev.logAs` run on the host thread. The built-ins log their own results under `tune`, `cmd` and `agent`.
Lines from other threads go through a small lock-protected inbox that the host thread drains at the frame boundary.
Other sources write to it too: live shader reload (`host/src/shader_reload.zig`, category `engine`) adds an error line when
a shader fails to compile or build (file, line and message; the old shader keeps drawing) and an info line when it reloads again,
whether or not the game routes `std.log` through `host.agent.logFn`, and the watcher's build results arrive under `build` (above).
`std.log` is captured by `host.agent.logFn`: a game opts in with
`pub const std_options: std.Options = .{ .logFn = host.agent.logFn };`. Scopes `tune`, `agent` and `build` map to those
categories, other scopes to `game` (default) or `engine`; `err` and `warn` levels map to error and warning. Agents read
the same entries with the `log` action and the `log.recent` query, see
[agent control](formats/agent-control.md#dev-tools-log-action-and-logrecent-query).

The host reserves override storage at attachment. It creates the UI surface, text atlas and capacity-sized buffers
on the first open and reuses them on later opens, so opening, closing and drawing allocate nothing per frame (the
profiler's allocation counter stays at zero with the shell and the windows open). The grid recycles the visible
widgets. If creating or updating the surface fails, the host logs the error once and disables the overlay for the rest
of the run.

## World panel and World commands

An engine game (`engine.Loop`) with the dev tools on gives the dev tools a window onto its World, by path
(docs/world.md "Paths"). A game with no World leaves the window with one line saying so.

- **World window**: one node at a time. The first row is the World's own fields; a branch (struct, array, table, list)
  opens on a click, `Up` goes to the parent, and the path shows above the rows. Leaves show their live value, read every
  frame the window is open and rewritten only when the text changes (no allocation). A table or list is paged: `<` and `>`
  (and the wheel) move by a page, the range reads `1-14 of 5000`, and no more rows are drawn than fit the window, so a
  table of ten thousand costs one page. A row that goes away (a despawned entity) returns the window to its parent with
  a note. Editing goes through the same write as `world.set`: a bool flips on a click; any other editable leaf puts
  `set PATH VALUE` in the console prompt and focuses it, so the typed value is checked and applied like any console write.
- **Console**: `get PATH` and `set PATH VALUE` take a World path when it is not a tune path (a tune row of that name
  wins); `spawn TABLE {json}` and `despawn PATH` work over the same paths. `spawn` and `despawn` are not reserved, so a
  game command of that name takes precedence. Writes apply at the next frame boundary and are refused while a hook
  failure is held (`gk-ctl resume` first); an out-of-range or unknown value
  is logged as an error and nothing changes.
- **Tune by type**: a World field whose type declares `pub const tune` (the same declaration `host.tune.register` reads)
  appears in the Tunables window with no registration, at the field's path (`battle.haze`). The walk covers plain
  struct fields; tables, lists, arrays, unions and packed structs are not walked (a packed struct has no addressable
  fields, so it cannot be registered by pointer; a packed type that declares `pub const tune` is a compile error).
  Packed structs are still listed, read and written by path in the World window and the console. A game does not register its World fields by hand
  any more; one it did register keeps its registration, and a full registry logs a warning and the launch goes on. The reset value is the type's own field default, not
  the World initializer's value.
- Agent and script side: `gk-ctl world ...`, `wait-until world`, `expect world` (docs/host.md, Agent control).

## Play-test mark

Play-testing is playing the game, cheating and tuning to judge a mechanic, so the dev tools have one step for "this felt
wrong, here". **F8** (when no toggle key is F8), the console command `mark NOTE...` and `gk-ctl mark NOTE...` each save a
mark: one folder with everything about the moment.

```
artifacts/playtest/20261210-140322-too-fast-on-wave-3/
  mark.json     the note, the UTC time, the frame and tick, and what else was saved
  shot.png      the next frame drawn
  state.gkimg   the rewind history as a repro file (the same file as `gk-ctl history save`)
  tunables.txt  the tunables that differ from their defaults: `path: default -> current`, one per line
```

The folder is under the capture directory, `artifacts/` unless the game runs with `--gk-out DIR`, then `DIR/playtest/`.
Its name is the UTC time, then the words of the note (lowercase, at most 32 bytes); a second mark in the same second adds
`-2`. `mark.json` is one JSON line:

```json
{"note":"too fast on wave 3","time_utc":"2026-12-10T14:03:22Z","frame":5210,"tick":3410,"offset":91234,"shot":"shot.png","state":"state.gkimg","tunables":"tunables.txt","tunables_changed":2}
```

`state` is `null` and `state_error` says why when no state was saved: `NoHistory` for a game without the rewind history
(history is on under `zig build dev` and `--gk-listen`; `--gk-history SECONDS` turns it on anywhere). A mark never fails
for that reason. `tick` is the tick the game was at: the history's cursor, so a mark taken while paused in history records
where you were, and the head when live. `offset` is where the cursor is in the history's log, which names the moment exactly (a
tick is several records, the tick then its frame, events and edits); a bookmark jump uses it. A repro file opens at its oldest image,
so after `--gk-restore FILE` run `gk-ctl replay-to TICK` (console `replay TICK`) to reach the moment (docs/dev-loop.md "Rewind
and replay").

`shot` names the PNG when the mark asked for one and is `null` when it did not: a shot already waiting for the frame (a
script's, or `gk-ctl shot`) keeps its place. The host writes the PNG when it draws the next frame, in the engine's frame capture
(`captureFrame`, which an engine game has; a game with its own host callbacks calls it), so a game without it has no
`shot.png`. A screenshot taken with the dev shell open shows the shell, so press F8 with the tools hidden for a clean
picture.

A note is cut at 512 bytes (on a character boundary). The console line holds 192 bytes in all, so a longer note goes through `Dev.mark`
or `gk-ctl mark`; `gk-ctl mark` answers `NoteTooLong` when the request is over 2 KiB.

`dev.init(gpa, .{ .mark_key = .f9 })` moves the key, `.{ .mark_key = null }` turns it off. A game can call `dev.mark(note)`
itself, from a button, and gets the folder back. A game command named `mark`, registered before or after the dev tools
attach, takes the console name; the key and `gk-ctl mark` keep working. The mark command and key only record and save: they
change no game state, so the history does not cut and `onTouch` does not run. `gk-ctl mark` calls the `playtest.mark`
action, whose reply is `{"ok":true,"dir":"...","state":true}` (docs/formats/agent-control.md).

## Bookmarks

A bookmark is a named state you can jump back to: "the wave before the boss", "just before the desync". It is the rewind
history written to a file (a repro file, docs/formats/history.md) and opened again in the running game. The **Bookmarks**
button in the toolbar opens the window; the console and `gk-ctl` do the same:

```
bookmark save before-boss      save the run as world/before-boss.gkimg (no name: bm-DATE-TIME)
bookmark jump before-boss      open it in place, at the moment it was saved
bookmark delete before-boss
bookmark list
gk-ctl bookmark [list | save [NAME] | jump NAME | delete NAME]
```

The window lists what is on disk under the capture directory (`artifacts/` unless the game runs with `--gk-out DIR`):

- **Bookmarks**: `world/NAME.gkimg`, the files `gk-ctl history save NAME` writes and the **Save bookmark** button makes. A
  button save also writes `world/NAME.bookmark.json`, `{"tick":3410,"offset":91234}`: the tick the game was at and the cursor's
  position in the history's log, so a bookmark comes back to that exact moment, saved live or in history. (The position matters:
  a tick is several log records, and the head is after the last one.) A file from `history save` has no such file, and `history
  save NAME` deletes an older one of the same name, so it opens at the head of its log.
- **Play-test marks**: the `state.gkimg` of each mark folder (F8, "Play-test mark"), opened at the mark's `tick` and `offset`.

Click a bookmark to jump to it. **Save as...** puts `bookmark save ` in the console prompt for a name; **Delete mode** (a
button) makes the next clicks delete instead (a mark is never deleted from here: it is a record, so remove its folder by hand);
**Refresh** scans the folders again, which the window also does after a save, a delete and a mark (a file another process
writes needs the button: `gk-ctl history save`, or a game's own save). The list holds the 64 newest files, newest first.

**A jump happens in place.** The World, the tick and the seed become the file's, and the history starts again from it, replayed
to the saved moment. A state saved while paused in history comes back paused in history, with the file's recorded inputs after
it: **Play** branches there, **Live** (or `gk-ctl replay-to head`) replays the recorded run to its end. A state saved live, or a
file with no position, is at the head of its run, so the jump ends live and paused: there is no future to branch from, and the
game's `restored` hook has run, as when any replay reaches the head. The history before the jump is gone, so save a bookmark first if you want to come back. State a game keeps outside
the World, and the plugins' (audio voices are stopped), is not in the file, as with a rewind ("Rewind", docs/dev-loop.md).
It needs the rewind history to be on, which it is under `zig build dev` and `--gk-listen` (`--gk-history SECONDS` turns it
on anywhere).

**A file from another build says so.** Before it offers a file the window reads its header and compares it with the running
game, and each row says what it found:

| The file | Row says | A jump |
|---|---|---|
| Same World layout, same game build | nothing | opens |
| Same World layout, another game build number (a game that stamps one into its images; engine games leave it 0) | "another build number: it opens, the run may differ" | opens; replay then does not check the World against the saved one |
| Another World layout (a field or table changed) | "from another build: its World differs, no load" | refused, nothing changes. `game --gk-restore FILE` at start migrates what it can |
| Not a World image this build reads | "not a World image this build reads" | refused, nothing changes |
| A layout signature longer than the part of the file the window reads (256 KiB) | "not checked: opening decides" | opens, or is refused at once with the layout sentence |
| A history inside that is damaged, or longer than this run's log ring | nothing: the header is fine | refused with a sentence, nothing changes |

The checks run before the World is touched, so a refused jump leaves the run exactly as it was. Once a file is accepted it is
opened, and a replay that then stops early is not an error: after a code edit the game's tick hook may fail inside the recorded
run. The window, the log and `gk-ctl` report a warning with the reason ("opened at tick N, but the replay to its saved moment
stopped: ..."), and the game is at the file's World as far as the replay got, paused in history. The layout check is the
type signature the image carries, not a build number, so a rebuild that did not touch the World's types still opens its
old bookmarks.

`Dev.bookmarkSave(name)`, `bookmarkJump(name)` and `bookmarkDelete(name)` are the same calls for a game's own button. The
window is one of the nine game windows the dev tools make room for: a game keeps its 8 (`dev.window`). `gk-ctl bookmark`
calls the `playtest.bookmark` action (`{"op":"list|save|jump|delete","name":"..."}`); a refusal is `{"ok":false,"error":"<sentence>"}`.

## Cheats for play-testing

A game gets judged by playing it, and a mechanic is hard to judge when reaching the interesting moment takes ten minutes.
When you build a mechanic, register the commands and tunables that jump to it, in the same change. A game that wired them
early (resss05 registers its cheats in `src/cheats.zig`; resss04 registers 20 commands and 22 multipliers) is the one
the owner can play-test the day the mechanic lands.

| Kind | Register | Typical names |
|---|---|---|
| Resources | A command with the amount | `give_gold N`, `give ITEM N`, `grant REWARD` |
| Progress | A command with the target | `set_level N`, `set_stage STAGE`, `open PAGE` |
| Time | A command that moves the game clock or the wave timer | `skip_time SECONDS`, `set_time T` |
| Content | A command with an enum argument, so completion lists the names | `spawn KIND N`, `offer`, `grant` |
| Outcome | A command with no argument | `win`, `lose` |
| Switches | A tunable bool read by the rules | `cheat.god_mode`, `cheat.one_hit_kills` |
| Feel | A tunable multiplier with a range and a doc | `cheat.damage_taken`, `cheat.gold_gain`, `cheat.enemy_speed` |

Three habits keep them safe and replayable.

- **A command writes the World itself.** The handler runs at the frame boundary on the host thread, and the rewind history
  compares the World's hash before and after it: a command that changed the World is a cut (the log restarts from an image
  taken after it), so rewind, replay, `history verify` and a mark's `state.gkimg` all include the cheat. A command that only
  records a request in plugin state and lets a tick apply it leaves no trace in the World at the command, so the history
  never logs the request and a replay of the same ticks does not reproduce the cheat. Keep what the tick applies in the
  World, or write the World in the handler. A command inside a replay is undone (the World is the past); `Play` branches
  first.
- **Switches and multipliers live in the World**, as a struct field registered with `host.tune.register(dev, "cheat",
  &world.knobs)`. A tunable whose value is in the World is a cut when it changes, so a replay uses the value the run had;
  a tunable in plugin state is not logged, so a replay reads whatever it holds now. Either way it shows in the Tunables
  window, survives a restart in `tune/overrides.json` and appears in a mark's `tunables.txt`.
- **Everything is development only**: the commands exist only under `host.devtools.enabled` (the calls are empty stubs
  without agent control), and a game with other tunables outside the World marks the run non-replayable with `dev.onTouch`.

The example's World has `gold`, `level`, `clock`, `foes`, `outcome` and `knobs` fields. The plugin keeps a pointer to the
World, which `ctx.world(World)` gives it in `start`.

```zig
const engine = host.engine;

pub const Kind = enum { grunt, brute, boss };

/// Switches and multipliers the rules read as `world.knobs`: they show in the Tunables window.
pub const Knobs = struct {
    god_mode: bool = false,
    damage_taken: f32 = 1,
    gold_gain: f32 = 1,
    pub const tune = .{
        .damage_taken = .{ .min = 0, .max = 10, .step = 0.1, .doc = "Damage the player takes." },
        .gold_gain = .{ .min = 0, .max = 100, .step = 0.5, .doc = "Gold earned." },
    };
};

pub const World = struct {
    gold: u32 = 0,
    level: u8 = 1,
    clock: f32 = 0,
    foes: u16 = 0,
    outcome: enum { playing, won, lost } = .playing,
    knobs: Knobs = .{},
};

/// A plugin: add it after `engine.defaults`. The commands write the World at the frame boundary.
pub const Cheats = struct {
    pub const State = struct { world: *World = undefined };

    pub fn start(s: *State, ctx: *engine.Ctx) !void {
        s.world = ctx.world(World);
        const dev = &ctx.get(engine.devtools).?.dev;
        try host.tune.register(dev, "cheat", &s.world.knobs);
        try dev.command("give_gold", giveGold, s, .{ .doc = "Add gold", .args = &.{"amount"} });
        try dev.command("set_level", setLevel, s, .{ .doc = "Jump to a level", .args = &.{"level"} });
        try dev.command("skip_time", skipTime, s, .{ .doc = "Move the clock on", .args = &.{"seconds"} });
        try dev.command("spawn_foe", spawnFoe, s, .{ .doc = "Add foes", .args = &.{ "kind", "count" } });
        try dev.command("win", win, s, .{ .doc = "Win this fight" });
        try dev.command("lose", lose, s, .{ .doc = "Lose this fight" });
    }

    fn giveGold(s: *State, amount: u32) void {
        s.world.gold +|= amount;
    }
    fn setLevel(s: *State, level: u8) void {
        s.world.level = level;
    }
    fn skipTime(s: *State, seconds: f32) void {
        s.world.clock += seconds;
    }
    fn spawnFoe(s: *State, kind: Kind, count: u16) void {
        _ = kind;
        s.world.foes +|= count; // the game's own spawn call goes here
    }
    fn win(s: *State) void {
        s.world.outcome = .won;
    }
    fn lose(s: *State) void {
        s.world.outcome = .lost;
    }
};
```

In the game: `pub fn plugins(app) !void { try app.add(engine.defaults); try app.add(Cheats); }`. Rules read `w.knobs.god_mode`,
`w.knobs.damage_taken` and `w.knobs.gold_gain`.

In the console, `spawn_foe ` then lists `grunt`, `brute` and `boss`, and `spawn_foe gurnt 1` answers with
`Did you mean: spawn_foe grunt 1`. A game with host callbacks registers the same with its own `Dev`
(`game.dev.command(...)`, "Game setup"). The code is compiled by the `engine headless: devtools play-test cheats` tests in
`host/src/engine/headless_test.zig`, and the second one runs the cheats with the history on, then `history verify`, a
rewind and replay, and a mark. The `gabkit` skill's recipe 19 carries the same example for agents.

## Overrides

**Ctrl+S** or **Save** (toolbar, Tunables tab or File menu) atomically writes a flat JSON object (format v1) to `tune/overrides.json`. For registered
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

## Profiler window

Open the **Profiler** window (View menu) to view recent frame times. Click a column of the graph to pin its frame, or
select **Follow latest** to resume following the newest one. The selected frame shows its hardware counters, render
counters, memory allocation activity, a per-thread timeline and a call tree, and the submit-to-fence GPU estimate
(`GPU~`). The headline shows the frame's
delivered time (the next frame's `frame_ns`; the newest frame shows its callback span, marked `(span)`), then, in milliseconds,
**Work** (CPU time without the wait; it includes FENCE, the GPU-sync and slot-reuse fence waits) and **Wait** (time blocked in
the swapchain acquire or the presenting submit: vsync, compositor or GPU back-pressure, zone `host.present.wait`). Read `GPU~` next
to Wait to tell a GPU-bound frame from an idle one. The line under it shows the frame's hardware counters (Linux `perf_event`, see
[the frame profiler](host.md#frame-profiler)): instructions per cycle, then branch, L1 data and last-level cache misses as a
percentage of branches, L1 data loads and last-level references. `~` marks counts the kernel scaled from multiplexed counting,
`N/A` a counter or the whole line (`HW counters N/A`) the frame did not count. Hover a timeline zone for its name and duration.
Scroll the timeline if there are more lanes than fit.

The **call tree** shows one thread of the selected frame: the main thread until you click another thread's name left of
the timeline. Each row is a zone, its children the zones it encloses, and zones of the same name under the same parent
are merged into one row: **Total** is their summed time, **Self** the total minus the children's, **Calls** how many
zones were merged. Children are ordered by total, largest first. The first two depths and the hottest path (the child
with the most work at each level, wait left out) start expanded; click a row with an arrow to expand or collapse it. A
toggle is kept by the row's name path, so it holds while frames change. The present wait (`host.present.wait`) is a
row of its own marked `(wait)`: idle time, not work. Hover a row to highlight its zones on the timeline. The window's
height sets how many rows show; scroll the wheel over the tree for the rest.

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
console input and agent commands. It checks saving and hot reload, opens and closes both surfaces, drags a window by its
title bar and resizes it from an edge, folds and unfolds one, closes one with its button and reopens it with Ctrl+F,
checks that a press inside a semi-transparent window never reaches the game while one beside it does, opens the
Profiler from hidden and checks that its frame is drawn at its state rectangle, pins a profiler frame, verifies a
120-frame panel capture with `gk-prof summary`, and closes the Profiler with its visible close button. It writes `artifacts/dt1/panel.png`,
`console.png`, `folded.png`, `translucent.png` and `profiler.png`, checks that keyboard focus leaves the Tunables search
when you press on the game or close the window, and fails when the profiler's busiest-frame allocation count with the
shell or the windows open (also during the drag and resize, and with the Profiler's plots and call tree drawing) exceeds the closed one (measured after a 90-frame warm-up,
where the game allocates nothing; a missing profiler fails the check).
The check also opens the demo's own window (`dev.window`), clicks its button, drops the Profiler on it as a tab, snaps
Tunables, the Console and World to the left, bottom and right edges, drops the game window on the Console's tab, and after
each step checks that every open window is inside the area and drawn where its state says, that the columns leave the
game its room and that the free middle hits no window. It writes `tabs-check.png`, `snapped-check.png` and
`mixed-check.png`.
`zig build horde-devtools -- --check --devtools-shots 1920x1080` writes the shell and
window screenshots (including `world-root-*.png` and `world-crates-*.png`, the World window on a small demo World, and
`game-window-*.png`, `tabs-*.png`, `snapped-*.png` and `mixed-*.png` for the game window, tabs and docks) at that window size to `artifacts/devui`, runs the same docking checks and makes the same allocation check. The
four standard sizes are 960x640, 1920x1080, 540x1080 and 2560x1440. `zig build horde-devtools-bin`
installs the Debug executable for `--gk-listen` sessions.
`zig build horde-devtools -- --check --devtools-shots 1080x2400 --devtools-touch 3.2` shows the touch layout at a phone's size
and zoom: it opens the shell with the three-finger gesture (scripted `finger` steps), shows the Profiler, World and the game
window, and closes the tools with the same gesture. It writes `artifacts/devui/touch-*.png`.
