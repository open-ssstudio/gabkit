# GabKit SDL host

The `host/` package exports `gk_host`. A game imports it for SDL callbacks, platform input and the SDL GPU
drawer. Game rules, saves, tweens and sequencing stay in the game and GabKit core. The drawer accepts world
layers and the same `gk_ui.draw.Command` stream used by the raylib tools.

## App callbacks

A game defines `pub const config: host.app.Config` and five methods.

```zig
pub fn init(game: *Game, ctx: *host.app.Context, argv: [][*c]u8) !void
pub fn event(game: *Game, ctx: *host.app.Context, event: host.app.Event) !void
pub fn tick(game: *Game, ctx: *host.app.Context, dt: f32) !void
pub fn frame(game: *Game, ctx: *host.app.Context, alpha: f32) !void
pub fn quit(game: *Game, ctx: *host.app.Context) void
```

The desktop entry point calls `host.app.Callbacks(Game).run(argc, argv)`. A mobile entry point calls
`Callbacks(Game).exportMobile()` at comptime. The Android build helper compiles SDL's main-callback shim.
Initialize game fields in `init` and release partially created resources with `errdefer`. `quit` runs after successful
initialization, before the shell releases the window and GPU device. Set `ctx.stop` to exit.

Elapsed time is accumulated in integer nanoseconds scaled by the configured tick rate. `tick` receives
`1 / hz` seconds (`Config.hz`; a run that scripts, records or captures ticks at `Config.fixed_step` instead when the game sets it, and `--gk-fixed-step` overrides both). The shell drops whole ticks above `max_catch_up` and keeps the fractional remainder for
interpolation. Foreground frames begin with a cleared clock after a background transition: a suspend sets the clock's
previous time and the frame time to unset, so the resume frame runs no tick and has `frame_dt` 0, however long the app
was away (the rig test "time away holds" in `app.zig` pins it). Game time, the tick count and the World therefore hold
while away. On the SDL main thread, `.background`, `.low_memory` and `.terminating` run inside the event callback. In
`.background`, finish saving and pause game audio before returning (a game on the engine App gets both from the
`engine.saves` and `engine.audio` plugins, docs/engine.md). iOS may stop running frame callbacks
as soon as the event returns. If a lifecycle event ever arrives off the main thread, SDL first drains
queued input on that thread; the shell then defers those events to the next main-thread callback or
shutdown. This is defensive: SDL 3.4 sends lifecycle events on the main thread on Android, iOS and
desktop, so it only happens if the game pumps or pushes events from another thread. Order is best
effort: deferred events can run before older events the main thread had already peeked. Its preallocated
queue holds 64 events, with up to 1024 bytes of SDL-owned strings and 32 string pointers per event.
Excess input logs a warning. If the queue fills, the shell delivers coalesced lifecycle signals after the queued input. SDL user-event
pointers still follow the game's own lifetime rules. The shell cancels active input on suspension and
pauses ticking and drawing while backgrounded, minimized or occluded. Preserve SDL GPU resources across
suspension. SDL's Android backend owns surface and swapchain recovery. With
`SDL_HINT_ANDROID_BLOCK_ON_PAUSE=0`, SDL continues delivering low-memory notifications while paused and
leaves audio pause and resume to the game. The paused loop wakes roughly every 116 ms (SDL's 100 ms
Android pump wait plus the shell's 16 ms delay). Handle
`error.SwapchainUnavailable` by skipping presentation until a swapchain image is available. Creation, acquisition
and submission failures return errors with details in `SDL_GetError()`. SDL 3.4 exposes neither the swapchain image count nor
recreation, so `present` reports what it can observe. `Stats.swapchain_generation` steps when the
acquired extent changes and after a failed or empty acquire. `Stats.swapchain_images_seen` counts the
distinct swapchain textures acquired in the current generation. SDL's Vulkan backend returns one
stable texture per image, so the count rises to the image count once each image has been presented.
Metal reuses one texture, so it stays at 1. A recreation at the same size is invisible unless SDL
returns new textures. A strict allocation gate can wait until the images-seen count has stopped
rising within an unchanged generation. A failed GPU device ends the example.

**Frame rate, screen and audio.** `Config.hz` is the tick rate, not the frame rate. Frames are paced by the swapchain,
and by the frame cap: `Config.frame_cap_hz` defaults to 60 on Android and iOS and to the display rate on desktop
("Device power and thermal"), so a 120 Hz phone no longer draws 120 frames a second. The screen stays awake for the
whole app lifetime (SDL keeps `FLAG_KEEP_SCREEN_ON`). The host does not pause audio in the background
(`ANDROID_BLOCK_ON_PAUSE=0` above): a game on `host.app.Callbacks` pauses its own mixer in `.background` and resumes it in
`.foreground`; a game on the engine App with `engine.audio` gets that from the plugin (docs/engine.md "Default plugins").

`ctx.metrics` holds window coordinates, drawable pixels, display scale and pixel density. Pass
`ctx.metrics.apply(&tree)` to `ui.layout.ensure` for the screen's declared scaler and drawable-pixel
safe insets. `ctx.metrics.applyWithScaler(&tree, scaler)` gives a host override precedence over the
document. See [Canvas scaler](ui-stack.md#canvas-scaler) for sizing and full-bleed layers.
`metrics.safe` is the platform's safe area, or on desktop the fake one from `--gk-safe-area` or `--gk-device` (`ctx.safe_override`,
re-applied on every fetch, so a real SAFE_AREA_CHANGED keeps it). On Android it is what a system bar, the display cutout, a
mandatory gesture or the tappable element takes; the back-gesture strips are not in it ([System bars, cutout and gesture
exclusion](#system-bars-cutout-and-gesture-exclusion)).
Refresh drawable-sized targets on `.resized`. Pointer positions are drawable pixels.
The shell tracks one active mouse or finger and passes its gestures through `ui_policy.input.Tracker`.
A game can hit-test a press and set
`ctx.pointer.handled`. If the input policy configures a hold time, `.long_press` fires once during the hold.
SDL back-key presses become `.back`. Call `ctx.startText(area, cursor)` and `ctx.stopText()`
for a field. The optional IME area uses SDL window coordinates. Committed text and preedit ranges arrive as
`.text` and `.editing`. Event slices and raw SDL events are valid only during the callback.
See [Text input and the soft keyboard](#text-input-and-the-soft-keyboard) for keyboard types, editing keys and
the keyboard inset.

### Pointer device

`ctx.pointer_device` (`.mouse` or `.touch`) is the device of the latest `pointer_down`, `pointer_move`, `pointer_up` or
`hover`; read it inside the event. It is set only for the pointer that is delivered: a second finger, or a mouse while a
finger is down, is dropped and changes nothing. A finger and a scripted touch are `.touch`, and so is a pen
(`SDL_PEN_MOUSEID`: it taps like a finger and a feel should not show hover for it, so a hovering pen delivers no `hover`
event at all; its contact is a `.touch` pointer). SDL's touch pseudo mouse
(`SDL_TOUCH_MOUSEID`) is dropped, so a mouse event is a real mouse. A game with `gk_ui_controls`' `Config.auto_device`
passes it to `Controls.pointerDownAs` so the controls follow the device.

### Calendar clock

`Config.clock = .{}` delivers `Event.clock` with the device's clocks (wall, boot, zone) for a `gk_clock.Calendar`. A driven run
gets a fixed sample instead. Everything about it is in [clock.md](clock.md).

### Fingers

Set `Config.fingers = .{}` to receive `Event.finger`, one event per contact change, and to keep `ctx.fingers`. It is off
by default (`null`), and then every path above, the event log and the allocation behaviour are exactly as before:
there is no `.finger` event and a second finger is dropped. The legacy `pointer_*` events stay: they follow the one
contact that is the UI pointer, and `.finger` follows all of them.

```zig
pub const Finger = struct { id: u8, phase: FingerPhase, pos: Vec2, pressure: f32 = 1, device: Device, captured: bool };
// FingerPhase = down, move, up, cancel; Device = mouse, touch (ui_policy.input)
```

- `id` is a slot from 0 to 9, the lowest free one when the contact goes down, stable until its `up` or `cancel`, then
  reused. At most `input.max_fingers` (10) contacts are tracked; an eleventh is not delivered as a finger and logs one
  warning. `pos` is in drawable pixels, like pointer events. `pressure` is SDL's for a finger and 1 for the mouse and
  scripts. There is no timestamp: a game counts ticks.
- Order: for a contact that is the UI pointer, its `pointer_*` event comes first, then its `.finger`. `.finger` skips
  the dev tools; a press they consumed is `captured`, and so is a finger that lands on the dev UI while another contact is
  the pointer. The dev tools' own touch gesture (`docs/devtools.md` "Dev tools by touch") sees every touch before the game does.
- `const held = ctx.fingers.active(); for (held.slice()) |f| ...` lists the contacts held now (a fixed table, no allocation;
  keep the `active()` result in a variable, `slice()` points into it). It is for presentation: derive
  game state from `Event.finger`, which the rewind history logs (appended after `.sdl`, so the tags of the other events
  keep their numbers; a `switch` over `Event` without `else` needs the new case).
- The left mouse button is a finger with `device = .mouse` unless `FingerConfig.mouse = false`. A pen is a `.touch`
  finger (its `SDL_PEN_TOUCHID` events; its mouse events only drive the UI pointer).
- `captured` is decided once at the contact's down: the dev tools consumed the press, or `ctx.setFingerCapture(userdata,
  claims)` (`fn (?*anyopaque, Vec2) bool`, `clearFingerCapture()`) returned true, or, with no predicate, the contact is
  the UI pointer and the game set `ctx.pointer.handled` in its `pointer_down`. A captured finger is still delivered, and
  stays captured until it ends.
- `FingerConfig.ui_pointer`: `.first_contact` (the default) keeps today's rule, the first contact is the UI pointer and
  the others never raise `pointer_*`. `.captured` lets only a finger the predicate claims become the UI pointer, so a
  joystick finger never blocks a UI tap; without a predicate it is `.first_contact`. A press over the dev tools panel
  always takes the UI pointer, and a pen's mouse press is held to the same predicate (SDL sends it before the pen's touch).
  A pen is asked twice, once per SDL event.
- Suspend, minimize, occlusion and focus loss cancel every held contact (after the legacy `pointer_cancel`, one
  `.finger` with `phase = .cancel` each, lowest slot first).
- SDL sends no event when a touch device is removed, so a finger on it ends only with its own `up` or `cancel` (or a
  focus loss).
- `--gk-record` records the legacy pointer only. Scripts and `gk-ctl` drive fingers with the `finger_down`,
  `finger_move`, `finger_up`, `finger_cancel`, `fingers` and `pinch` steps (see "Agent control"); an agent finger enters
  under a reserved contact id, so it never mixes with a real one, and a scripted `tap` is also a finger contact.

### Mouse hover, wheel and cursors

Set `Config.hover_and_wheel = true` to receive three more events; it is off by default and games that leave it off see
exactly the old events (mouse motion without a button is dropped, and wheel and window-leave stay raw `.sdl`).
`.hover` is mouse motion with no button down, in drawable pixels. `.hover_leave` is the mouse leaving the window.
`.wheel` has the pointer position (drawable pixels), `dx` and `dy` in SDL notches exactly as SDL reports them
(positive `dy` is away from the user, positive `dx` right; when the user chose natural scrolling SDL has already negated
both, so moving content by them follows the user's setting) and `flipped`, which says SDL did so. Read `flipped` only when
the physical direction matters, such as a zoom. `ctx.setCursor(.arrow | .hand | .text | .resize_ew |
.resize_ns | .move)` shows an SDL system cursor; each is created on first use and freed at shutdown, and a platform
without one keeps the current cursor. Scripts and live control inject them with the `hover` and `wheel` steps, only into a game that set the flag; for any
other game the step fails with "did not opt in".
`gk_ui_controls.Controls.hover`, `hoverLeave` and `wheel` take these events; the controls gallery
(`tools/controls-demo.zig`) is the example. The gallery also shows the text input wiring for a long single-line
field and a multi-line notes box: it routes SDL text, editing and key events to whichever of its `TextInput`s is
focused, maps Page Up and Page Down to `Key.page_up` and `page_down`, and passes the Ctrl modifier so Ctrl+Enter
submits the notes (`docs/ui-stack.md` section 6, text input). The U4d widgets need one more input from the host: call `Controls.setPointerMods` with the held Shift and Ctrl before
pointer events (Ctrl and Shift clicks in a multi-select list, Shift scrubbing a number field); the demo reads
`SDL_GetModState`. Page Up and Page Down are ordinary `Key`s and also drive lists, sliders and number fields. The U4e tree view
also takes `Key.f2` (rename) and a mouse drag of a row: map `SDLK_F2` as `tools/dataviews-demo.zig` does (`zig build
editor-widgets-demo`; `test-dataviews-agent` drives it headless).

Set `Config.secondary_button = true` to receive `Event.secondary_down` (the right mouse button went down, drawable
pixels, `Controls.openContextMenu(items, x, y)` takes it); it is off by default and the right button is dropped
otherwise. Touch never raises it, and the agent script has no right-button step. Cursor shapes for splitter dividers
come from `Controls.cursorHint()` (`resize_ew`, `resize_ns` or null): call it after each pointer and hover event and
map it to `ctx.setCursor`. Set `Config.alt_tap = true` to receive `Event.alt_tap`: Alt went down and came up with no
other key, pointer press or window focus loss in between (the raw key events still arrive as `.sdl`); the app maps it
to `gk_ui_controls.Key.alt` for the menu bar. The menu bar also takes `Key.f10` and `Mods.alt`; Ctrl combinations go through `Controls.shortcut` before `key` and typed letters through `menuChar` while
a menu is open. `tools/editkit-demo.zig` is the example: the editor skin, nested splitters, menus, a context menu and a
colour picker.

## UI editor

`zig build ui-editor -- [PROJECT_DIR | FILE.ui.zon] [--doc NAME] [--palette FILE.json] [--loc DIR] [--font-map FILE.zon] [--copy-to DIR] [--scratch DIR]`
opens a GabKit UI project (`tools/ui-editor.zig`, panels in `tools/ui-editor/*.ui.zon`, design in
[ui-stack.md section 7](ui-stack.md#7-editor)). A file argument opens its directory as the project with that document
selected.

- **Edits go straight to disk** (write on commit, no Ctrl+S). Undo and redo: the Edit menu, Ctrl+Z, Ctrl+Shift+Z or
  Ctrl+Y, 200 steps. Writes keep the file's mode and write through a symlink to its target.
- **Structure** (U6a): Edit > Add Child (Container, Sprite, Text) and Add Component Instance... (a picker of the project's
  other components), Duplicate (Ctrl+D), Delete (Del), Rename (F2, over the tree row), Move Up and Move Down; the same
  items open from a right click on a hierarchy row, and a row drags into, before or after another. The selection
  follows the new or moved node; every operation is one labelled undo step. Refused with a console message: the root,
  a move into the node's own subtree, a duplicate sibling name, a node that a state or exposure of the document
  addresses by path, a mounted child, and every node under `.generated = true` (generated by a spec: change the spec); a node that only holds a generated
  node cannot be deleted, duplicated, renamed or re-parented either, but can be reordered among its siblings. Dropping a
  row into a node makes it the node's first child. A component instance is named after the last `/` segment of the
  component (`Kit/ItemCell` gives `ItemCell`, a `.` becomes `_`), made unique among its siblings.
  File > New document writes `NewScreenN.ui.zon` (1280 x 720, a root only) and opens it. Selecting an instance lists its
  overrides; editing a property writes an override and Reset removes it.
- **States** (U6b): the right dock's States tab lists the document's own categories, states and patches. +Cat, +State, Rename
  (F2), Dup and Del (Delete) act on the selected row while that tab is showing; a click on a state row previews it (the
  `(default)` row clears the preview), and the transition grid below edits the selected category's or state's duration, delay
  and ease (Reset removes the authored transition). While a state is previewed and "Record edits into the previewed state" is
  on, inspector edits, drags and resizes write that state's patch, and the status bar says `recording into cat.state`; with
  it off they edit the base. A state that an undo or reload removed stays the target, marked gone, and refuses edits until
  another state is picked. The slider scrubs the transition from the previous state to the previewed one; Play and Stop
  drive it; while a scrub is active the inspector is read-only (Stop makes it editable) and a canvas press ends it. The selection and the scrub are editor-only. Refusals (a state a selection names, a generated node) are
  console messages. No new agent commands: `smoke.zon` drives the tab with taps.
- **Assets** (U6c): the Pick button (the "⋮" beside a texture, a tint or a text value) opens a popup with a search field, a list
  and a preview; Up, Down, Page Up and Page Down move the highlight, **Enter or a click writes**, Escape closes without writing.
  Texture: the project's `.png` files, written relative to the document's `.asset_root`; a nine-slice also shows its slice lines
  and a Border field (Enter writes the shared `border`). Tint: the palette's names (written as the name, not hex; the row shows
  it; a click on the swatch still takes hex). Text: a loc key (the source text is searched too); Style is a dropdown of the font
  map. A key the catalog lacks and a style the font map lacks are flagged in the inspector and the console. View > Language
  previews the source, each translation, `pseudo`, `length` (+35%) and the bare keys on the canvas (32 menu items at most:
  past that translations are left out, said in the console); it is never written and resets on reopen. Where the editor looks: the palette is `--palette` or `<project>/palette.json` (`{ "name": "#RRGGBB" }`),
  the font map `--font-map` or `<project>/fonts.zon`, the loc source `--loc DIR` or `<project>/loc/` (a loc-bake source with
  `languages.json` and CSVs, baked in process, or a directory of `.gkloc` files); File > Reload reads them again. A missing
  one leaves its picker off with a console line. `--shot` takes `--shot-node PATH`, `--shot-pick texture|palette|key` and
  `--shot-lang CODE|pseudo|length|keys` to show a node, a picker and a language, and `--shot-timeline` to show the Timeline tab
  on the first clip with a block selected and Rec on. `tools/ui-editor-testdata/assets` is a small sample project (textures,
  palette, font map, loc source) that the checks and the shots use; `tools/ui-editor-testdata/timeline` is the timeline's
  (a chest whose clip drops, opens and reveals an item).
- **`--copy-to DIR`** edits a copy. Every copy holds a `.ui-editor-copy` marker; an existing DIR is replaced only when it
  holds that marker, an empty directory is reused, and anything else is refused (`CopyDestinationNotEmpty`), as are a
  file, a symlink, a DIR equal to, inside or containing the project, and a DIR equal to or containing the working
  directory or `$HOME`. Copies made before the marker existed must be deleted once by hand. With no project the editor copies `tools/dataviews` to
  `<scratch>/ui-editor-default` (scratch defaults to `artifacts/scratch-editor`) once and reuses that copy on later runs,
  so a plain run never edits tracked files and keeps its edits; delete the copy to start from the sample again. The status
  bar says when the open project is a copy. A `..` through a directory that does not exist is refused.
- **`--check`** runs the headless checks (inspector edits, structure and state operations with undo, previews, recording, scrub against the runtime's own blend, refusals and a document built
  from File > New document, the asset pickers with a screen built from them, atomic writes, copies, 0 bytes per warm frame for drags, previews, scrubs, menus and the picker); **`--shot FILE.png`** renders the editor on a copy.
- **Agent commands** (agent control, below): `snapshot` stores the open document's file text and `expect_snapshot`
  fails unless the file still equals it; `pick_texture` (args: a node path) selects it and opens its texture picker; `zig build test-ui-editor-agent` drives `tools/ui-editor/smoke.zon` on a copy in
  `artifacts/ui-editor-agent-project`.
- Known gaps: zoom scales the 1x render (text blurs above 100%); the previewed document runs without Controls; no HSV colour
  picker in the grid (palette names from a list, or type hex); text overflow is not outlined in the language preview; the loc
  rich-tag name table is empty (a key that uses `<icon=...>` or custom tags falls back to its baked source);
  `tools/editkit` opens only through `--editkit=DIR` because its icon atlas is generated.

Source-breaking changes of the editor widgets (U4e): `gk_ui_controls.Key` gained `f10` and `alt`, `Mods` gained `alt` (a
third bit, so code that packs it as two bits changes), and `host.app.Event` gained `secondary_down` and `alt_tap` (both
opt-in: `Config.secondary_button`, `Config.alt_tap`; a `switch` without an `else` prong needs the new cases).

Source-breaking changes of an earlier release: `gk_ui_controls.Key` gained `tab`, `space`, `up`, `down`, `page_up` and `page_down`, and
`host.app.Event` gained `hover`, `hover_leave` and `wheel` (and `agent.Input`, `agent.Step` and the live `Cmd`
gained `hover` and `wheel`). A `switch` over any of them without an `else` prong needs the new cases; games that
do not set `hover_and_wheel` never receive the new events.

For physical sizing, `Metrics.screen_dpi` accepts a calibrated drawable DPI supplied by the platform
integration. Set it on a copy of the current metrics before calling `apply`, or supply
`View.screen_dpi` directly each time the view is rebuilt. SDL's portable window metrics give a scale
estimate. GabKit multiplies `SDL_GetWindowDisplayScale` by 160 on Android (the Android density baseline), 163 on iOS (the iPhone
point-density baseline), and 96 on desktop (the logical DPI baseline). SDL already combines window
pixel density and display content scale, so multiplying by `pixel_density` again would count it twice.
These estimates follow platform UI scaling and can differ from panel DPI, for example on iPads or
desktops with a custom scaling preference. A missing SDL scale leaves DPI unset so that the document's
`fallback_screen_dpi` applies.

## Scene editor

`zig build scene-edit -- --root DIR` opens the in-memory scene editor for static and animated glTF models. See [Scene editor](scene-edit.md) for the controls, art roots, and headless checks.

Apps that handle right and middle mouse drags can set `Config.raw_mouse_buttons` to receive those buttons' press and release events through `Event.sdl`.

## Text input and the soft keyboard

`ctx.startTextWith(.{ .type, .capitalization, .autocorrect, .multiline, .area, .cursor })` starts text input
with a keyboard flavour. `type` is `text`, `name`, `email`, `username`, `password_hidden`,
`password_visible`, `number`, `number_password_hidden` or `number_password_visible`; they map to
`SDL_TEXTINPUT_TYPE_*`. A null `capitalization` keeps SDL's default for the type. `multiline` chooses the
IME's Enter key (newline versus done); Enter always arrives as `.key.enter`, never as a newline in `.text`, and
whether it hides the keyboard follows `SDL_HINT_RETURN_KEY_HIDES_IME`. Calling it while input is active
restarts input, so a changed type takes effect. The area is set before the start because Android places its
input view from it. `ctx.setTextArea(rect, cursor)` changes the area without restarting input, but Android
applies the rect only at the next keyboard show; a live move works on desktop IMEs. The plain
`startText(area, cursor)` keeps SDL's defaults and raw keys.

After `startTextWith`, and until `stopText` or a plain `startText`, KEY_DOWN for an editing key arrives as
`.key = .{ .key, .shift, .ctrl, .alt, .repeat }` instead of `.sdl`; key repeats are delivered with `repeat`
set. Keys are `left`, `right`, `home`, `end`, `backspace`, `delete`, `enter`, `escape`, and `select_all`,
`copy`, `paste`, `cut` (Ctrl or Cmd with A, C, V, X, and no Alt so AltGr typing is not a shortcut).
`ctrl` is true for Ctrl or Cmd, the line jump modifier; `alt` is Alt or Option, the word jump modifier on
macOS. Every other key, and every key after a plain `startText` or while no text input is active, stays a
raw `.sdl` event, so games that use plain `startText` and raw KEY_DOWN keep working. `.back` is unchanged.
`ctx.clipboardText(out)` copies the clipboard text into a caller buffer, cut at a UTF-8 boundary, and frees SDL's
string; `ctx.setClipboardText(text)` writes it.

`.keyboard_shown` and `.keyboard_hidden` mirror `SDL_EVENT_SCREEN_KEYBOARD_SHOWN` and `_HIDDEN`.
`.keyboard_inset` carries the keyboard height in drawable pixels measured from the window bottom (the
navigation bar is inside it), and `ctx.keyboard_inset` holds the latest value. It is 0 on desktop. Metrics and
`apply` do not include it: a game moves its focused field itself, for example
`@min(y, ctx.metrics.pixels[1] - ctx.keyboard_inset - field_height)`, or raises a layout's bottom safe inset to
`@max(safe[3], keyboard_inset)`. The shell compares the value once per iteration, only while text input is
active or an inset is showing, and sends the event on change.

SDL does not report the keyboard height, so on Android the generated `MainActivity` measures it. On API 30
and newer it listens for `WindowInsets.Type.ime()` on the SDL layout and stores the bottom inset in
`MainActivity.gkKeyboardBottom`; `host/src/keyboard.zig` reads that static field through JNI, so no native
method has to be registered before the library loads. The activity sets `SOFT_INPUT_ADJUST_NOTHING` on API 30
and newer: the fullscreen, edge-to-edge window makes `adjustResize` unreliable, and the default would let the
system pan the window on top of the game's own move. On Android 10 (API 29) there are no typed insets: the
system pans the window, the inset stays 0 and no `.keyboard_inset` event fires, so games must not lift
their content there.

On iOS `host/src/ios_bridge.m` registers for UIKit's `UIKeyboardWillChangeFrameNotification` and `UIKeyboardWillHideNotification`
when the library loads, and keeps the visible keyboard height in points (the part of the keyboard's end
frame, converted into the key window's coordinates and clipped to it). An empty frame, or a floating keyboard that does not reach the
window's bottom, gives 0. `host/src/keyboard.zig` reads it, multiplies by the window's pixel density and reports the same event and field as
Android, so a game moves its field the same way on both. SDL's own UIKit code also pans the view when the text area
(`setTextArea`) is under the keyboard. A game that lifts its field by `keyboard_inset` and updates the text area then no longer
gets that pan, because the area is already clear of the keyboard.

`zig build consumer` builds `example/mobile.zig`, which has a bar near the bottom: tap it to open a name
keyboard, type to widen the highlight (committed text and keys go to the log), and watch the bar lift clear of
the keyboard.

## Crash reports

Set `Config.org`, `Config.app_name` and `Config.app_version` to the game's stable preference-path identity
and release version. The defaults are `GabKit`, the window title, and `unknown`. Add
`pub const panic = host.crash.panic;` at the game's executable root. The Android `addMobileApp` entry point
forwards this declaration from the game module. On desktop Linux, set the executable's `build_id = .sha1`,
`use_llvm = true` and `use_lld = true` to emit a GNU build ID with Zig 0.17.1. Set
`root_module.omit_frame_pointer = false` on game modules for a longer fatal-signal trace. The Android
helper applies these settings to its linked app.

The first failure during a run writes `crash/last.tmp` beneath `SDL_GetPrefPath(org, app)` and renames it to
`last.txt` after the write completes. At startup, the shell moves any `last.txt` to `previous.txt`.
In game init, `host.crash.pending(&buf)` reads `previous.txt` into the supplied buffer and returns null
if it is missing, unreadable, or larger than the buffer. Reserve `host.crash.max_report_bytes` bytes.
Call `host.crash.clear()` after consuming the report to delete `previous.txt`. SDL log output feeds the
ring automatically. A custom logger can call `host.crash.log(line)`.

The plain-text v2 report includes the app image's GNU build ID and ELF load bias (`load-base`, zero for
fixed-address executables), OS, CPU, ABI, app version, failure kind and message, and a fault address when
the kernel supplies one. On Windows, `load-base` is the PE image base. On macOS, it is the Mach-O slide.
On ELF hosts, `modules` lists the app image and each image referenced by a captured frame. Each row
contains the module index, mapped start, exclusive end, load bias, build ID and name. The shell snapshots
up to 512 images at crash setup and refreshes the snapshot after GPU device creation. Games
can call `host.crash.refreshModules()` after loading or unloading shared libraries. The report includes a
truncation marker if more images were found. Names are limited to 192 escaped bytes. GNU build IDs up to
20 bytes are emitted as hex. Text fields use `\xNN` escapes for non-ASCII bytes, backslashes and control characters.

The `stack` section lists each raw hexadecimal address followed by its module index or `?` if the module
is unknown. Signal traces start with the saved program counter on x86-64 and arm64, followed by the link
register on arm64. The app thread also walks frame pointers. Panics and callback errors capture a Zig stack
trace on a best-effort basis. The `logs` section holds up to 16 recent lines, truncated to 192 bytes each.
A concurrent log write can leave the log section empty.

Linux and Android capture SIGSEGV, SIGBUS, SIGILL, SIGFPE, SIGABRT and SIGTRAP. The first faulting
thread writes the report and hands off to the prior signal action. It returns for repeating synchronous
faults so the instruction faults again with its original context. It re-raises SIGABRT, asynchronously
sent signals and x86-64 SIGTRAP, where `int3` advances the saved PC. This lets Zig's desktop debug handler
print its trace and Android's native crash handler produce tombstones. A thread waits up to about two
seconds for a concurrent handler or report writer before chaining its own signal. If you call
`host.crash.init()` directly, call `host.crash.deinit()` on the same thread.
Windows and macOS report panics and callback errors. The reporter cannot capture OS OOM kills. A game thread that stops
running frames is the freeze watchdog's (below); an ANR of Android's UI thread is Crashlytics' (Android 11 and newer; see
"Firebase (Analytics and Crashlytics)"), and the way a run ended reaches Crashlytics on the next launch (`GkExit`).

Without Firebase, `host.exit_info` (`Config.exit_info`, on by default) reads the newest exit of the main process since the last launch from
`ApplicationExitInfo` at start (Android 11 and newer), logs it, and answers `gk-ctl get exit`; docs/analytics.md "Vendor kills and ANRs". It is one binder call on
the main thread before the first frame. Measured on a Mali-G57 phone (Xiaomi, Android 16, `dev.gabkit.devrun`, 2026-12-07, six launches, the log line `GabKit exit info read`): 2.9 to 5.6 ms, median about 4.1 ms, once per launch and never per frame. `Config.exit_info = false` skips it.

`host.crash.forward` (`?*const fn (kind, message, lines) void`) is called after a panic or callback-error report is on
disk, with the failure kind, the message and the log ring. It is never called from a signal handler. With the Firebase
glue, `host.firebase` sets it to put the message in the Crashlytics key `gk_panic` and the ring in the Crashlytics logs;
otherwise it stays null. `host.crash.buildId()` returns the app image's GNU build ID as hex.

Match each frame's module build ID to its unstripped symbols. Run
`llvm-symbolizer --obj <module> --adjust-vma=<base> <address>` with that module's load bias from the table.
For the Android app image, use `<symbols>/<abi>/libmain.so` from the APK build's symbols directory (`.symbols_dir`,
default `zig-out/symbols`; "Android APK" below). For a return
address at a function boundary, symbolize the preceding instruction. Android tombstones can also be
decoded with `ndk-stack -sym <symbols>/<abi>`.

### Freeze watchdog

`host.watchdog` notices a game thread that stops reaching `iterate`: a busy loop, a deadlock, a driver call that never
returns. Android sees none of these as an ANR, because SDL's game thread is not the UI thread. `Config.watchdog`
(`host.watchdog.Config`) holds `enabled = true`, `threshold_ms = 5000` and `max_reports = 3` (reports per session); it is
on in every build, release included, and off for `--gk-script` and `--gk-headless` runs. The shell starts it after the
game's `init` and stops it first thing in `quit`; a game on `host.app.Callbacks` or the engine App does nothing else.

The game thread's cost is `host.watchdog.beat()` at the top of `iterate`: one atomic store. A paused game (live control,
`gk-ctl pause`, a scripted capture's wait) still runs `iterate`, so it keeps beating. A thread polls every 250 ms on
the monotonic clock and fires once per stall, re-arming only after the beat moves. Not a freeze:

- the background, once the game thread has handled SDL's background event; it re-arms on resume, after a warm-up. SDL
  3.4 on Android queues the pause from the UI thread and delivers it on the game thread, so a freeze that runs on into
  the background is still reported (and one that starts while the app is in the background is not);
- the first 3 frames after start and after each resume (a stuck first frame is not caught);
- a poll that comes more than 2 polls late (device suspend, the cached-app freezer, SIGSTOP, a debugger stopping every
  thread) resets the baseline. So a freeze under heavy memory thrashing, which also delays the watchdog's polls, may go
  unreported;
- a debugger attached (`TracerPid` in `/proc/self/status`), or a fatal crash report being written: the stall is not
  reported and does not count;
- `host.watchdog.allowStall(ms)`: a one-shot grace on top of the threshold for the rest of the frame it is called in,
  before a known long synchronous load. Several calls in one frame keep the largest grace.

On Linux and Android the watchdog takes the game thread's stack: it sends the thread the first real-time signal nobody
handles (from `SIGRTMIN`; with none free, reports carry no stack), whose handler (`SA_ONSTACK | SA_RESTART`) walks the
thread's frames like a fatal signal's trace (saved PC, LR on arm64, then frame pointers within the thread's stack) and
publishes them. The watchdog waits at most 100 ms; a signal still pending when it stops is discarded. It also
reads the thread's state (`R` running, `S` sleeping, `D` uninterruptible) from `/proc/self/task/<tid>/stat`, and its
`wchan`. Windows and macOS report without a stack.

The report is text in the watchdog's own 4 KiB buffer, so a freeze never takes the one fatal report of the run:
`GabKit freeze report v1`, the crash header's lines (build ID, load base, OS, CPU, ABI, app version), `kind: freeze`,
`stalled-ms`, `frame` (the beat count), `scene`, `thread-state`, `wchan`, then `stack` and `modules` as in a crash report
(symbolize them the same way). The line `GabKit freeze: game thread stalled N ms at frame F (scene S, thread R, wchan W)`
goes into the crash report's log ring, then `forward` runs, then the line and the report are logged outside SDL's log
functions (whose lock the frozen thread may hold): to logcat (tag `GabKit`, one entry for the line, the header, the
stack and the modules, as logcat cuts an entry at about 4 KB) or to stderr. When the thread runs again the watchdog
logs `GabKit freeze ended` the same way. `host.watchdog.setScene(name)` names the scene (64 bytes; `host.firebase.setScene` calls it).
`host.watchdog.forward` (`?*const fn (host.watchdog.Event) void`) is called on the watchdog thread with each reported
freeze (message, stack, frames as `module+0xOFFSET BUILD`, the report) and its recovery; with the Firebase glue it sends
them to Crashlytics ("Firebase (Analytics and Crashlytics)"), otherwise it stays null and desktop only logs.

To check it, an agent-control build registers `gk.freeze` (`gk-ctl call gk.freeze seconds=8`; also `8` or
`--json '{"seconds":8}'`, 1 to 25, inside gk-ctl's default 30 s reply timeout): the game thread busy-spins in
`host.watchdog.freezeFor` without a frame.
`host.firebase.testFreeze(seconds)` does the same in dev and beta builds. The thread and the buffers are made once at
start; nothing allocates per frame.

### Sharing a report

Call `host.share.text(title, body)` from a running host to queue the system share sheet: Android's chooser, or on iOS a
`UIActivityViewController` (`host/src/ios_bridge.m`). On iOS the body is the shared text and the title is the subject that mail-like
targets use. The sheet opens over the top view controller; on an iPad it is a popover with no arrow in the middle of the screen.
The same 32 KiB limit holds on iOS, and `error.ShareUnavailable` also covers a missing view controller. The rest of this section
describes Android.
The generated `MainActivity` sends both UTF-8 strings as inline `text/plain` on the UI thread.
The combined 32 KiB UTF-8 input limit leaves room in the shared oneway Binder budget (about
512 KiB). Android sends the body twice per Binder hop, as UTF-16 in both `EXTRA_TEXT` and
`ClipData`. A full 16 KiB crash report fits inline, so the APK needs no file provider.
Success means the UI thread accepted the request. The activity logs and skips the launch if
it has yet to resume, is paused, or is finishing or destroyed. It also logs exceptions thrown
while opening the chooser.
`error.ShareUnavailable` covers invalid UTF-8, oversized input, a missing activity bridge, and
failures while queuing. Desktop returns `error.Unsupported`. Games can offer Copy using
`SDL_SetClipboardText`; its argument is a NUL-terminated UTF-8 string.

Offer the share sheet for crash reports in dev and beta builds only (owner decision, GKIT-65); the report itself is
written in every build. With the Firebase glue, `host.firebase.offer_crash_share` is false on the `release` channel (null without the glue);
release players' crashes reach Crashlytics instead.

### Hardened builds

A release build can be hardened so that its binary does not tell a reader how the game works. Set it on the release profile:
`host.addGame(b, .{ ..., .host = .{ .harden = true } })`, or the same field of `addAndroidApp`'s `host`. It is off by default and
for release only, and for ELF targets (Linux and Android), because `gk-crash` reads those. Combining it with `agent_control`,
`profiler`, `capture`, `asset_hot_reload` or `ui_hot_reload` is a configure error: they carry World paths and command names, or
link every error name. Debug and the dev profile are never hardened.

What it removes from the binary:

- World field names that a save does not keep. Saved field, variant and enum names stay: they are in the save format.
  The World actions and tunables of live control are compiled out, because they are what link the field paths
  (a game that calls `restore` itself brings names back).
- Error names. An error prints as `E<code>`, a panic that unwraps an error says `attempt to unwrap error: E<code>`,
  and a crash report's `message` is `E<code>`.
- Host log text. Use `host.log.line(level, c_format, .{args})` instead of `SDL_Log`, and `host.log.scoped(.name)` instead of
  `std.log.scoped(.name)`. A hardened build drops info and debug lines and prints a warning or an error as
  `W 0x<call address> <arguments>` (or `E ...`), so log a failure as `.warn` or `.err`, never as info. Pass an error as
  `host.log.errorText(err)`, never as `@errorName(err)` or `{t}`: the name would stay in the binary. Your own `std.log` and
  `@panic` strings are yours to keep or to move to `host.log`. A function that wraps `host.log` with its own format and
  arguments must be `inline`, or every line through it decodes to the wrapper.
- Symbols and line tables. On desktop Linux `zig build release` installs a stripped binary in `zig-out/bin` and the full one in
  `zig-out/symbols/`. An Android APK already ships stripped libraries and archives the full ones in `symbols/<abi>/`.

The game's root file must say so, and the build stops with a message if it does not: its own panic handler, no std segfault
handler (both of std's would link error names and the stack printer), and a `main` that takes `std.process.Init.Minimal` and
returns `void`. With `std.process.Init`, or with an error return, std's start code prints an error by its name, and that links
the name of every error in the program. On Android the generated entry takes `panic` and `std_options` from the game's root.

```zig
pub const panic = @import("gk_host").crash.panic;
pub const std_options: std.Options = .{ .enable_segfault_handler = false };
pub fn main(init: std.process.Init.Minimal) void {
    engine.main(Game, init) catch |err| {
        host.log.line(.err, "start failed: %s", .{host.log.errorText(err).ptr});
        std.process.exit(1);
    };
}
```

A panic also prints `panic: <message> at 0x<address>` on standard error. The address is raw: decode the crash report with
`gk-crash`, not this line.

What it does not do: it does not stop a reader from disassembling the code, it does not hide strings of SDL, Zig's standard library
or other C libraries, and it does not hide your own game's other strings (asset names, UI text, JSON keys). It also does not change
the World image or the save format. A few host texts remain: the script runner's messages and flag hints (`--gk-script`), the
`std.debug.print` lines for bad flags in `app.zig`, and the names of a few errors that `ui` reports as literals. World table and list
capacity warnings are already off outside Debug unless `Opts.warn` is set, so a hardened build keeps none of them. The Android
library still exports every global symbol (SDL's, and the host's); trimming them to what SDL and JNI look up needs a version
script and a start check on a device, and is not done.

When this was added, the test fixture (Linux x86_64, ReleaseSafe) measured as follows: plain 56.3 MB, 310677 strings, 19739
symbols and 24 of the fixture's unsaved names; hardened 55.5 MB, 304969 strings, 19423 symbols; the installed stripped copy of the
hardened build 11.4 MB with no symbol and none of those names (a plain build stripped the same way still held 17).

To decode a crash report, keep the unstripped binary of every build you ship (the build ID in the report names it) and run

```
zig build gk-crash -- report.txt zig-out/symbols/<game>
```

`gk-crash` checks the build ID and prints the report again with each stack address and each warning or error line resolved to a
function, file and line, and each `E<code>` followed by its error name (`E12 (error.OutOfMemory)`). A call that was inlined shows
as a chain, innermost first: `log.line (log.zig:61) <- run (game.zig:91)`. The error names come from the unstripped binary's
debug information, so the same binary must decode the report. For an Android build use `symbols/<abi>/libmain.so`. `gk-strip` is
the ELF stripper that `addGame` runs; `zig objcopy` does not work in Zig 0.17. It drops the section headers, so a tool that rewrites
binaries (`patchelf`, for one) may refuse the stripped file; patch the unstripped one before it is stripped.
`zig build test-harden` in the host package builds a hardened fixture and checks all of this: no unsaved field, error or log name
in the stripped binary, the saved names still there, and a forced panic, SIGSEGV and callback failure that decode to the right
error and line (also for a log line in tail position and one through a wrapper), and a report of another build refused.
`zig build test-harden-window` runs the stripped fixture's engine under a script in a hidden window, so it needs a GPU.

## Pre-init

Set `Config.pre_init` to a function accepting `*const host.app.PreInitContext` to configure SDL before
the host makes its first SDL calls. The context supplies the config and command-line arguments. The hook
can install `SDL_SetMemoryFunctions`, register a log callback, or set hints. An error stops startup.
`Config.init_flags` requests extra SDL subsystems through `SDL_Init(SDL_INIT_VIDEO | config.init_flags)`. On Android
the host drops the flags of every subsystem SDL's Android build compiles out first (camera, sensor)
and logs one line naming them (`app.platformInitFlags`): `SDL_Init` would fail with, for example, "SDL not built with camera
support". The mask comes from the same list that disables them in the SDL build (`sdl_android.disabled_subsystems`), so
the two cannot drift. Joystick, gamepad and haptic are built on Android, so `SDL_INIT_GAMEPAD` passes (see "Gamepads on Android").
On Android, SDL's `nativeSetupJNI` can allocate with libc `malloc` before the hook, and `nativeQuit` can
free those blocks through the installed callbacks. Wrap SDL's original allocation functions. A custom
`free` must accept libc blocks, as the fixture's counting wrappers do.

## Agent control: scripted runs

Every game on the host is drivable from the command line: a `.zon` script injects taps (by UI node path), keys
and text, waits for conditions, asserts on UI state and takes screenshots, deterministically and headless, and
the process exits non-zero when a step fails. Part 1 (this section) runs a script to completion. Part 2,
[live control](#agent-control-live-gk-ctl), attaches to a running game over a socket (`gk-ctl`) and reuses the step
vocabulary below, one step at a time through the same state machine (`host.agent.Agent`).

### Flags

The host parses these before the game sees `argv` and removes them from it, so a game never handles `--gk-*`.
An unknown `--gk-*` flag exits with code 2.

| Flag | Effect |
|---|---|
| `--gk-script <file.zon>` | Run the script (format below). Implies a fixed step at `Config.fixed_step`, or `Config.hz` when that is unset. |
| `--gk-headless` | Offscreen video and dummy audio: no window is shown. On Linux it also selects Mesa lavapipe (a software Vulkan driver) when `VK_DRIVER_FILES` and `VK_ICD_FILENAMES` are unset and its ICD is installed, because the offscreen window's swapchain needs a headless-capable device and pixels then match on every machine. Needs the offscreen video backend, which the Linux desktop build includes. On macOS, Metal needs a Cocoa window, so headless runs use the Cocoa driver with a hidden window at one pixel per point (no Retina doubling, so scripted coordinates match other platforms); `sdl.GK_HEADLESS_VIDEO_DRIVER` names the driver per platform. |
| `--gk-fixed-step <hz>` | One tick per frame of exactly `1/hz` seconds, whatever the wall clock says; simulated time is `frame / hz`. Wins over `Config.fixed_step` and `Config.hz`. |
| `--gk-seed <u64>` | Exposed as `ctx.agent_seed`; overrides the script's `.seed`. Decimal or `0x` hex. |
| `--gk-window <W>x<H>` | Starting window size in points, replacing `Config.width` and `Config.height` for the first window; works with `--gk-headless`, so scripted shots and `gk-ctl shot` come out at that size. Decimal integers 64 to 16384 around a lowercase `x`; anything else exits 2. Android and iOS log a warning and ignore it (the window is the screen). Kept in release builds. See Shots for HiDPI. |
| `--gk-safe-area <L>,<T>,<R>,<B>` | Fake safe insets in window points (four finite numbers, zero or more), replacing the platform's safe area in `ctx.metrics.safe`. Anything else exits 2. Android and iOS log and ignore it. Kept in release builds. See [Fake safe area and device presets](#fake-safe-area-and-device-presets). |
| `--gk-device <NAME>[:landscape]` | A phone preset: window size, safe insets, gesture insets and screen DPI. An explicit `--gk-window` or `--gk-safe-area` wins over the preset's. An unknown name exits 2 and lists the valid names. Android and iOS log and ignore it. Kept in release builds. See [Fake safe area and device presets](#fake-safe-area-and-device-presets). |
| `--gk-record <out.zon>` | Record real input as a script, written at shutdown. Implies a fixed step (see Recorder). Needs `-Dcapture` (on in Debug, off in release): without it the flag exits 2 with `capture is not compiled into this build; -Dcapture or HostOptions.capture`. |
| `--gk-capture <dir>` | Write every drawn frame as a PNG and the mixer's output as a WAV into `<dir>` (relative to `--gk-out`) for the whole run, warm-up frame included. Implies a fixed step. Needs `-Dcapture` (on in Debug, off in release): without it the flag exits 2 with the same message as `--gk-record`. See [Capture video and audio](#capture-video-and-audio). |
| `--gk-out <dir>` | Where shots land (default `.`; a shot path is relative with no `..` component), and where the live-control discovery file goes (`artifacts` by default). |
| `--gk-listen[=port]` | Listen for `gk-ctl` on `127.0.0.1` (see [live control](#agent-control-live-gk-ctl)). |
| `--gk-history <seconds>` | The rewind history's depth for this run, on or off whatever the default (0 turns it off). Engine games, builds with agent control only; a release build rejects it (exit 2). The default is on under `zig build dev` or with `--gk-listen` and off for scripts, at `HostOptions.history_seconds` (30) within `history_mb` (256); see [dev-loop.md](dev-loop.md#rewind). |
| `--tune-file PATH` | In a development build, use this file for startup overrides, hot reload and saving. See [Dev tools](devtools.md). |

```sh
cd host && zig build agent-smoke     # headless smoke run of example/agent.zig; exit 2 on a failed step
zig-out/bin/mygame --gk-script flows/upgrade.zon --gk-headless --gk-out artifacts/shots
```

Exit codes: 0 when the last step finishes (or `quit` runs); 2 when a step fails, the script does not parse or
validate, the script file cannot be read, a flag is invalid, or the Debug game allocator finds a leak at shutdown;
1 for ordinary startup or runtime failures (no GPU).
A failed step prints one line to stderr: `script <file> step <n> (<kind>): <reason>`, with `n` counted from 1.
A script that does not parse prints `file:line:column: error: ...`; one that parses but cannot run prints
`script <file> step <n>: <reason>`; both exit 2 before any window exists.

### Script format

The file contract (fields, validation, versioning) is [formats/agent-script.md](formats/agent-script.md).

```zon
.{
    .version = 1,             // optional; absent means 1, any other value is rejected
    .seed = 7,                // optional; ctx.agent_seed
    .max_frames = 36000,      // optional; the run fails if not finished by then
    .steps = .{
        .{ .tap = .{ .path = "Button" } },
        .{ .expect = .{ .text = .{ .path = "Counter", .equals = "1" } } },
        .{ .shot = "after-tap.png" },
        .quit,
    },
}
```

`Script` and `Step` are in `host/src/agent/script.zig` (`host.agent.Script`). Steps run in order. The first frame is
a warm-up; steps start on frame 1. A step that injects input takes at least one frame (a tap takes two: press, then
release), so the next step sees what the game did with it. Non-input steps (`expect`, `log`, `call`, finished waits)
run in the same frame as their predecessor.

A **target** is `.{ .path = "A/B" }` (the centre of that node's rect) or `.{ .x = 10, .y = 20 }` (drawable pixels, so
coordinates recorded at 2x pixel density do not replay at 1x; prefer paths).
A path resolves in the registered screens (below) through `Tree.find`, relative to the screen root, reads the
node's rect, maps canvas to drawable pixels with the screen's layout (`ui.layout.canvasToDevice`: scale and
letterbox margins included) and fails if the node is missing, invisible, has no area, is clipped away at its centre
(`not hittable at its centre (clipped)`), or another unrelated node
is drawn over its centre (`"A" is covered at its centre by "B"`). With several screens, register them front to back:
the first registered screen is hit-tested first, a node of a screen in front covers the target (that screen's bare
root does not), and the recorder names the frontmost screen's node. The mapping uses the `screen.view` the game last
set, so keep it current every frame as the examples do.

| Step | Meaning |
|---|---|
| `.{ .wait_frames = n }` | The next step starts `n` frames later. |
| `.{ .wait_seconds = s }` | `round(s * hz)` frames at the fixed step. |
| `.{ .tap = target }` | Pointer down, then up one frame later at the same point. |
| `.{ .long_press = .{ .target = t, .frames = 30 } }` | Down, hold, up `frames` frames after the down (default 30). The shell reports `.long_press` only if the game set `Config.input_policy.long_press_time` (the default 0 disables it) and `frames / hz` reaches it; the hold is noticed before the release in the same frame. |
| `.{ .drag = .{ .from = a, .to = b, .frames = 10 } }` | Down at `a`, a move per frame along the line, up at `b` after `frames` frames. The game sees what the tracker classifies: a 10-frame drag at 60 Hz is a swipe (`.swipe`, under 0.5 s), not a `.drag`; use more frames for a slow drag. |
| `.{ .hover = target }` | The mouse at the target with no button down: delivers `Event.hover`. Only for a game with `Config.hover_and_wheel`; otherwise the step fails with "did not opt in". |
| `.{ .wheel = .{ .target = t, .dx = 0, .dy = -3 } }` | Delivers `Event.wheel` at the target with exactly these `dx`, `dy` (SDL's sign) and `flipped = false`. Same opt-in rule. |
| `.{ .finger_down = .{ .finger = 0, .at = t } }`, `.{ .finger_move = .{ .finger = 0, .to = t, .frames = 1 } }`, `.{ .finger_up = .{ .finger = 0 } }`, `.{ .finger_cancel = 0 }` | A finger the script holds across steps (agent index 0 to 9), delivered as `Event.finger`. Only for a game with `Config.fingers`; otherwise the step fails with "did not opt in". A finger still down when the script ends (passed, failed, timed out) is cancelled, once; fingers a live command holds are not. A focus loss or background cancels the agent's fingers too, so the next `finger_down` works; a `finger_down` with no free slot fails the step. |
| `.{ .fingers = .{ .frames = 10, .tracks = .{ .{ .finger = 0, .from = a, .to = b }, ... } } }` | Up to 10 fingers moving in lock step (a track with `.from` goes down there on the first frame, `.up = false` leaves it down). |
| `.{ .pinch = .{ .center = c, .from = 80, .to = 240, .frames = 10 } }` | Fingers 0 and 1 `from` px apart on a horizontal line through `c`, spread to `to` px apart, then lifted. |
| `.{ .key = .{ .key = .backspace, .shift = false, .ctrl = false, .alt = false } }` | An editing key: the host's `app.Key` (`left right home end backspace delete enter escape select_all copy paste cut`). Injected as the SDL key-down (with its scancode) that `mapKey` maps back, so it is a `.key` event after `startTextWith` and a raw `.sdl` event otherwise; the key-up arrives on the next frame. `SDL_GetKeyboardState` is not updated by injection. |
| `.{ .key_raw = .{ .code = 0x61, .mod = 0 } }` | An SDL keycode and `SDL_Keymod` bits, as a raw `.sdl` key-down event (or `.key` when `mapKey` claims it), released on the next frame. |
| `.{ .pad = .connect }`, `.{ .pad = .disconnect }`, `.{ .pad = .{ .button = .south } }`, `.{ .pad = .{ .axis = .{ .axis = .left_x, .value = 1.0 } } }` | The agent's gamepad, delivered as `Event.sdl` gamepad events (host.md "Gamepads"). A button goes down and up one frame later; an axis (-1 to 1) stays until the next one. Any pad step plugs the pad in first. |
| `.{ .text = "hello" }` | One committed-text event (`.text`), at most 1023 bytes. Like SDL, only while text input is active: without a prior `startText` or `startTextWith` the step fails. |
| `.{ .wait_until = .{ .visible = "P", .timeout_frames = 600 } }` | Waits until the condition holds, failing at the timeout (default 600). Exactly one of `.visible`, `.hidden`, `.exists` (paths) or `.text_equals = .{ .path, .equals }`. `hidden` also holds for a missing node. |
| `.{ .wait_until = .{ .world = .{ .path = "battle.wave", .op = .ge, .value = 3 }, .timeout_frames = 600 } }` | Waits for a World field (engine games; docs/world.md "Paths"). `.op` is `.eq .ne .lt .le .gt .ge` (default `.eq`); `.value` is a number, `true`/`false` or an enum name (`.value = "dogs"`) or a flags field's names (`.value = "burning|frozen"`: exactly those bits, with `.eq` or `.ne`); leave `.op` and `.value` out for a bare bool (`.{ .path = "units#3.flags.burning" }`). The timeout message names what it saw: `battle.wave is 2, expected >= 3`. |
| `.{ .wait_until = .{ .query = "boss_alive" } }` | Waits for a named World condition the game registered with `engine.worldQuery(ctx, world, "boss_alive", fn (*const World) bool)`. A query registered as `fn (*const World, Arg) bool` takes its argument: `.{ .query = .{ .name = "rune_ready", .arg = .fire } }`. `Arg` is an enum (`.arg = .fire` or `"fire"`), an integer, a bool or a `[]const u8` (`.arg = "boss"`). A missing, surplus or unreadable `.arg` fails the step at once: `query "rune_ready": arg must be an enum name (fire\|ice), got .lava`. A false answer reads `query "rune_ready" with arg .ice is false`. |
| `.{ .expect = .{ .text = .{ .path = "P", .equals = "3" } } }` | Fails now unless it holds. Forms: `.visible`, `.not_visible` (invisible or missing), `.exists`, `.text`, `.world` and `.query` (as in `wait_until`, failing now instead of waiting). The message names what it saw: `text of "Counter" is "0", expected "9"`. |
| `.{ .shot = "a.png" }` | A PNG of the frame this step runs in (see Shots). |
| `.{ .media_start = .{ .dir = "clip", .every = 1, .video = true, .audio = true } }` | Starts writing every drawn frame as `clip/frame_000000.png`, ... and the mixer's output as `clip/audio.wav` (see [Capture video and audio](#capture-video-and-audio)). Takes no frame: the next step starts in the same frame, and this frame is the capture's first. Fails when a capture is already running or the run has no fixed step. |
| `.media_stop` | Ends the capture and closes the files; the frame before this step's is the last one captured. A run that ends with a capture open ends it. Fails without a running capture. |
| `.{ .call = .{ .name = "reset", .args = "" } }` | Runs a command the game registered; an error fails the step. |
| `.{ .log = "msg" }` | Prints `script <file>: msg` to stderr. |
| `.quit` | Ends the run successfully. |

`text` reads a node's literal string, or its key through the active locale; rich text nodes have no readable text.
`expect` runs before that frame's tick, so it sees the state after the previous frame.

### What a game does

Nothing, to be driven by coordinates. To use paths, shots and commands it registers three things, all no-ops
when no script runs:

```zig
// init: let scripts address the screen by node path. The name is optional; with one, paths start "Name/...".
try ctx.agent.addScreen(null, &screen);            // front to back; removeScreen(&screen) before destroying it
try ctx.agent.register("reset", game, resetFn);    // fn (userdata: ?*anyopaque, args: []const u8) anyerror!void

// frame(), after drawer.present(...): captures when a script asked for a shot this frame.
host.agent.captureFrame(ctx, &drawer, display);   // the same gpu.Frame that was presented
```

Also on the context: `ctx.agent_seed: ?u64` (seed the game's RNG with it when set) and `ctx.agent_active: bool`
(a script, recording, fixed step or live control is on). The game cannot otherwise tell scripted input from real input: the host
synthesises the same `Event` values through the same paths. Pointer input is delivered in drawable pixels through the
shell's pointer tracker (gestures and `ctx.pointer` work) under a reserved pointer id that no real mouse or finger
has; keys and text enter as SDL key and text events. Under a fixed step every pointer event, scripted or real, is
stamped with the simulated frame time, so long presses and gesture classes are deterministic.

### Fake safe area and device presets

A desktop window has no notch, so a phone layout never shows its safe insets there. Two flags fake them, for the live game
and for shots alike (`--gk-headless` works too):

```bash
cd host && zig build store-demo
zig-out/bin/host-store-demo --gk-device iphone_x            # 375x812 points, 44 top, 34 bottom
zig-out/bin/host-store-demo --gk-device iphone_x:landscape  # 812x375, 44 left and right, 21 bottom
zig-out/bin/host-store-demo --gk-window 360x400 --gk-safe-area 0,48,0,34 --gk-headless --gk-script example/scripts/scroll.zon --gk-out artifacts/phone
```

- `--gk-safe-area L,T,R,B` is in window points, like `--gk-window`. `Metrics.withSafeOverride(raw, override)` (pure) turns
  them into drawable pixels (points times pixels per point) and clamps them inside the window, so `ctx.metrics.safe` and
  every layout see them. The host applies it at every `Metrics` fetch (start, resume, resize and a real SAFE_AREA_CHANGED),
  so the fake area stays whatever the platform reports. There is no `Config` field: a shipped build never fakes it unless
  its command line says so. Android and iOS log a line and ignore both flags. A fake area logs
  `gk: fake safe area 0,44,0,34 (--gk-device iphone_x)` at start.
- `--gk-device NAME[:landscape]` takes a preset from `host/src/device_presets.zig`: `iphone_x`, `iphone_xs_max`,
  `pixel3xl_landscape_left`, `pixel3xl_landscape_right` (the `SimDevice` table of the C# `SafeArea`, converted from Unity's
  bottom-left origin: bottom = y, top = height - y - rect height). A preset gives the window size in points (the real
  screen over its scale: 375x812 for `iphone_x`), the safe insets, the gesture insets (approximate: no phone has been captured for them yet;
  replace them from `gk-ctl get metrics` on a device) and the DPI (163 per point on iOS, 160
  on Android, times the window's pixels per point, so layouts in dp or points size as on the phone). `--gk-window` and
  `--gk-safe-area` win over the preset's size and insets; the rest of the preset stays.
- `ctx.safe_override: ?SafeOverride` holds the active fake: `.insets`, `.gesture` (the device's gesture insets in window points,
  zero without a device; `host.gestures.insets()` reads them on desktop, the values are approximate) and `.device`.
- `gk-ctl get metrics` reports the window, drawable size, density, scale, `safe` in drawable pixels, `screen_dpi`,
  `safe_source` (`platform`, `safe_area` or `device`), `device`, `gesture` and `device_window`. Read it on a phone, then copy the numbers
  into `--gk-safe-area` (divide the pixels by `pixels / window`) to reproduce its layout on desktop.
- In builds with agent control, `gk-ctl call safe_area L,T,R,B` and `gk-ctl call device NAME[:landscape]` change the fake
  live: they set the override (`safe_area` keeps the device's gesture insets and DPI), `device` also resizes the window, then
  the host refetches the metrics and delivers `.resized` after the agent step, on the normal frame path. `off` or `none` to either
  returns to the platform's safe area (the window keeps its size). A bad value is an error reply, with the valid form in
  `gk-ctl logs`. A window that does not take the preset's size (maximized, tiled, larger than the screen) logs a warning at
  start and fails `device` with `WindowNotResized` (the override still applies); `get metrics` shows the real `window` beside
  `device_window`, the preset's.

The shot gate takes a tier for it: `.{ .name = "phone", .args = &.{ "--gk-device", "iphone_x" } }`
([shot-gate.md](shot-gate.md#phone-tiers)).

### Shots

`captureFrame` renders the presented `gpu.Frame` again into an offscreen target the size of the drawable and writes
a PNG (the host-shot path: `Offscreen`, `Drawer.render`, `writePng`). A shot is the drawable's size, so
`--gk-window WxH` with `--gk-headless` gives a WxH PNG (headless runs use one pixel per point, also on macOS); a
desktop window on a HiDPI display has a drawable larger than WxH. A `shot` step fails the run when the game did
not call it that frame. Parent directories of the path are created. Two exceptions to the zero-allocation-per-frame
rule: shots allocate (only on frames that shoot), and a recording appends to its list per event. Everything else a
running script allocates nothing once loaded (a test runs every step kind on a counting allocator that also backs
the script arena, and `zig build test-shell` repeats the shell's zero-SDL-allocation measurement while a script injects
gestures and keys), and an inactive agent costs a branch per frame. Layout a `Screen` does for `read` or `hitTest` is the
game's own cost, the same as drawing it.

To gate a game's shots against approved ones, see the [visual regression gate](shot-gate.md).

### Capture video and audio

`--gk-record` records input. To record what the game looks and sounds like, use the `media_start` and `media_stop` steps
(a region of a script) or `--gk-capture DIR` (the whole run). They write, into the directory (created when missing;
relative to `--gk-out` like a shot):

- `frame_000000.png`, `frame_000001.png`, ...: every drawn frame (`.every = N` keeps each Nth), 8-bit RGB at the
  drawable's size, written by the shot path (`captureFrame` re-renders the presented frame offscreen). A game that does not
  call `host.agent.captureFrame` writes no images; an engine game's `engine.render` does. Frames are numbered by images
  written, so `ffmpeg -framerate HZ/N -i frame_%06d.png` plays them at the right speed.
- `audio.wav`: the mixer's output, 16-bit stereo 48 kHz PCM (`.audio = false` and `.video = false` leave either out).

```zon
.steps = .{
    .{ .media_start = .{ .dir = "clips/battle" } },   // before the sound starts
    .{ .tap = .{ .path = "Fight" } },
    .{ .wait_seconds = 4 },
    .media_stop,
    .quit,
},
```

```sh
game --gk-script flows/battle.zon --gk-headless --gk-out artifacts
ffmpeg -framerate 60 -i artifacts/clips/battle/frame_%06d.png -i artifacts/clips/battle/audio.wav -pix_fmt yuv420p battle.mp4
```

**Determinism.** The files depend on the script, the seed, the game and the build, never on the wall clock: two runs give
byte-identical PNGs (on lavapipe, as for shots) and a byte-identical WAV (`zig build test-agent` checks both for the
example). The audio is mixed offline: from `media_start` the host takes the game's mixer (the first one opened on the
thread while no other was open, `audio.primaryMixer()`) off its device, so the audio thread does not run and the game's `resume` is deferred to
the end of the capture. At the end of each frame the host mixes exactly `48000 / hz` samples with `Mixer.renderOffline` (a
whole number for each frame: `(i + 1) * 48000 / hz - i * 48000 / hz`, so the WAV is `frames * 48000 / hz` samples long
at any step rate), applying the commands the game queued in that frame. A sound the game started in a frame is audible
from that frame's samples. Start the capture before the sound begins: audio the device already mixed in real time before
`media_start` is not deterministic, as always. With no mixer open the WAV is silence of the same length; a mixer opened
mid-capture is mixed from then on when it becomes the primary one. Only the primary mixer is captured: any other
mixer keeps playing on its device in real time and is not in the WAV, nor does the capture pause it, at the start or the end. Each capture frame covers one host frame, whatever
ticks it ran (a paused or fast game still gets `48000 / hz` samples a frame); a frame the game does not draw writes no image.

**Allocation and throughput.** The audio buffers are allocated at `media_start` and the video buffers (an offscreen
target, the readback and the PNG encoder) at the first drawn frame, so a warm frame allocates nothing through the Zig
allocator (SDL opens one file per image, a few small libc allocations). The PNG is written with `std.compress.flate`
(zlib, fastest level, Up filter) into a preallocated buffer, so it is deterministic and allocation-free. Writing blocks
the game thread: nothing is dropped and no frame is reordered. Measured on the host: encoding a 1080 x 2160 frame
takes about 17 ms in ReleaseFast (a flat UI compresses to about 100 KB) plus the offscreen render and readback; a Debug
build takes about 0.35 s a frame at that size, the cost of an unoptimised flate, so capture long clips with an optimised
build or at the 540 x 1080 default. The WAV is 192 KB per second of audio. A capture of a script that fails still closes
its files and keeps what it wrote.

**Failures.** A capture that cannot start (an unwritable directory, no fixed step, a device that will not pause for
offline mixing) fails `media_start`, or exits 2 for `--gk-capture`. A write that fails mid-run (a full disk) ends the
capture, and fails the script at its current step with `media capture failed: ...`; with `--gk-capture` and no script
it prints `gk: capture failed: ...`, stops the run and exits 2. Closing the files can fail too: that fails `media_stop`,
and a capture still open at the end of the run fails the exit code. The WAV header is patched every 120 frames, so a
run that crashes mid-capture leaves a WAV that plays up to its last patch (the samples after it are in the file but
past the size the header states).

**Build profile.** Capture and recording are compiled by the `capture` build option (`-Dcapture=true/false`;
`HostOptions.capture` in `addGame`): on in Debug, off in ReleaseSafe, ReleaseFast and ReleaseSmall, so `addGame`'s dev profile
has them and the release profile does not unless the game sets `.host = .{ .capture = true }` (`.host = .{ .profiler = true, .capture = true, .agent_control = true }` keeps every dev tool in a release binary: [dev-loop.md](dev-loop.md)). Off, none of the code is
compiled (the `Media` and `Recorder` state is not even in `host.agent.Agent`), `--gk-capture` and `--gk-record` exit 2
with `capture is not compiled into this build; -Dcapture or HostOptions.capture`, a script or live `gk-ctl run` with a
`media_start` or `media_stop` step fails to load (`script <file> step <n>: media_start: capture is not compiled into this
build; ...`), and the live `record` command fails with code `unsupported`. Scripts, shots, `--gk-window` and the rest of agent
control do not depend on it. With it on, a script, `--gk-record` or `--gk-capture` still forces the fixed step as before.

Live control (`gk-ctl run`) accepts the same steps when the game runs under a fixed step; without one `media_start` fails.
A capture a live script started ends with that script (finished, failed or cancelled), so the game's audio and frame rate
return to normal; `gk-ctl` has no command to start one outside a script.

### Recorder

`--gk-record out.zon` writes what the user did as a script, with `.version = 1`. A press and release becomes the
step for the class the shell's pointer tracker gave the finished press, the one the game saw: `tap` (an 80 ms
press that stayed put is a tap), `long_press`, or `drag` for a swipe or drag (end points and duration are kept, not
the path; the end points are coordinates, so replay keeps the distance and direction). Tap and long-press targets are node paths when the frontmost node under the point is unique and registered, else coordinates.
Keys become `key` (editing keys) or `key_raw`, committed text becomes `text`, a real gamepad becomes `pad` steps (`connect`, `disconnect`, `button_down`, `button_up`, `axis`; every real pad records onto the single agent pad, so two pads replay merged and one pad's disconnect unplugs the agent pad), idle frames become `wait_frames`; key
repeats and bare modifier presses are not recorded. Replay runs one input step per frame at least, so two inputs
recorded in the same frame replay a frame apart; otherwise a recording replays the same input at the same frames.
Steps do not nest: a key typed while a press is held is written before that press. Edit the result by hand to add `expect` and `shot` steps.

Recording runs on frame time (it implies `--gk-fixed-step` at `Config.fixed_step`, or `Config.hz`), so a replay sees the same game time. The
game then advances one tick per presented frame: record on a display that refreshes at `Config.hz`, or the game runs
fast while you play. The file is written at shutdown; a crash or panic loses the recording. Coordinate targets
are drawable pixels: they replay only at the same window size and pixel density.

### Determinism contract

With `--gk-headless --gk-fixed-step` (implied by `--gk-script`, `--gk-record` and `--gk-capture`) a run depends only on the script, the seed, the game
and the build: one tick per frame at `1/hz`, simulated pointer time, no wall clock. Two runs with the same seed give
byte-identical shots on lavapipe (`zig build test-agent` checks this for the example and checks that another seed
differs). A game owns the rest: it must seed its RNG from `ctx.agent_seed`, read time only from `dt`, and keep
non-deterministic sources (wall clock, threads, network) out of what a script checks.

### For agents: verify a flow

1. Register the screens and commands the flow needs (above). Give every node a script touches a stable name.
2. Write `flows/<name>.zon`: wait for the screen (`wait_until .visible`), act (`tap`, `text`, `key`), assert
   (`expect`), and `shot` the end state. Prefer paths over coordinates.
3. Run it headless: `game --gk-script flows/<name>.zon --gk-headless --gk-out artifacts/shots`. A non-zero exit
   prints the step and the reason; fix the game or the script and rerun.
4. Look at the shot. A passing script is not a visual check.
5. To start from real play, `--gk-record flows/draft.zon`, play the flow, then add `expect` and `shot` steps.

The reference is `example/agent.zig` with `example/scripts/smoke.zon`; `tests/agent.zig` runs it as a child process
(exit codes, failure messages, shot determinism) and unit tests cover parsing, target resolution, step timing and
the recorder round trip.

## UI hot reload

`host.ui_reload` is the SDL glue for `ui.HotReload` ([ui-stack.md](ui-stack.md#hot-reload) has the contract). It exists
for desktop development: the host option `-Dui-hot-reload` defaults to on for Debug and off otherwise, and naming
`host.ui_reload.Reload` in a build without it is a compile error, so guard a game's use with
`if (comptime host.ui_reload.enabled)` and load the embedded `.uib` otherwise.

```zig
var reload = try host.ui_reload.Reload.init(gpa, io, .{ .dir = "ui" });          // bakes the sources now
try reload.createScreen(ctx, gpa, null, &screen, "Main", options, rebind, game); // create + reloader + agent control
// in tick(dt):  _ = reload.tick(dt);   // looks at the files about once a second
// rebind(userdata, screen, report): reserve capacities, re-add runtime items, re-register textures, push dynamic data
```

`createScreen` creates the screen from the current project and registers it with the reloader and with
`ctx.agent.addScreen` (`addScreen` registers one made by hand; every screen created from `project()` must be
registered, or a swap leaves it borrowing the freed project). A reload swaps the `Screen` in place, so the agent keeps
the same pointer and no re-registration is needed. The callback gets `report.structure_changed` when node paths
shifted (rebuild cached ids, `TextInput`s and bound controls; call `Controls.rebind()` for the controls, which carries
checked, selected tab, scroll offset, enabled flags and focus over by node path), `textures_changed`, `texture_table_changed` and `fonts_changed`; the
`textures_changed` and `fonts_changed` also arrive without a swap (`Outcome.assets_changed`). `diagnostic()` is the text of the last failed
reload for an overlay (the example tints the background). The reference is `example/reload.zig`, a screen loaded from
`example/ui/Reload.ui.zon`; `zig build test-reload` copies the sources to a scratch directory, runs the example
headless with `example/scripts/reload.zon`, edits the copy once the first shot exists, and checks the script saw the new
text, kept its tap count, and shot a different frame (it skips without a GPU, like `test-agent`).

### For agents: edit a layout live

1. Run the game from a Debug build with its source directory in `Options.dir` (the example takes it as its first
   argument), plus `--gk-script` or live control if you want to drive it.
2. Edit the `.ui.zon` and save. Wait about two seconds: the poll interval plus the bake.
3. Read back (`expect` a node's text, or a shot) and look at the shot. A reload that fails keeps the old screen: look for
   `ui_reload:` in the game's log, fix the named file, line and field, save again.
4. A report with `bindings_stale` means typed bindings need a rebuild; `fonts_changed` and `textures_changed` mean the
   engine or GPU textures need the game's attention.

## Asset hot reload

`host.asset_reload` keeps baked assets current while a game runs ([assets.md](assets.md#hot-reload-a3) has the per-kind
behaviour). It is the asset-pack companion of [UI hot reload](#ui-hot-reload) and shares its gating: the host option
`-Dasset-hot-reload` defaults to on for Debug and off otherwise, naming `host.asset_reload.Reload` in a build without it
is a compile error, and the live `push` command is compiled out with it, so guard a game's use with
`if (comptime host.asset_reload.enabled)` and load the pack the usual way otherwise.

```zig
var assets = try host.asset_reload.Reload.init(gpa, .{
    .io = io, .source = "assets", .baker = "gk-asset-bake", .out = "baked",   // null source: push only
    .drawer = &drawer, .mixer = mixer, .on_reload = onReload, .userdata = game,
});
const hero = try assets.watchTexture(ids.Texture.hero.id());                  // *TextureSlot: .texture, read each frame
const sheet = try assets.watchSpriteSheet(gk_anim.SpriteSet, ids.SpriteSet.walker.id(), false, .{}); // .sheet, .set
const config = try assets.watchBlob(Constants, ids.Constants.balance.id(), .config_constants);     // *Constants
const loc = try assets.watchBlob(gk_loc.Catalog, gk_assets.localeId(ids.Loc.ui.id(), "en"), .loc_blob);
const click = try assets.watchClip(ids.Audio.click.id(), .{});                // audio.ClipId, stable
const music = try assets.watchMusic(ids.Audio.music.id(), .{ .loop = true }); // *MusicSlot: .stream changes on reload
assets.attachUi(&ui_reload);       // ui_reload.Reload: ticked from the same call
try assets.attachAgent(&ctx.agent); // `get assets`, and live `gk-ctl push`
// in tick(dt), before reading slots:  _ = assets.tick(dt);
```

- **Where it runs.** `tick` runs on the game thread outside the compose window (it asserts that). The watcher polls the
  source folder once a second of `dt`, bakes (a blocking subprocess; a change usually costs tens of milliseconds, a
  cold bake more), reads the pack and applies it. The poll allocates nothing after the first; a `source` that contains
  the bake's `out` or cache folder ignores them (they are not inputs). Without `source` nothing polls; `gk-ctl push` queues a verified pack
  that the next `tick` applies. One reload applies per `tick`, and none while a texture swap of the last one is still
  landing.
- **Load through the reloader.** `watchTexture` and `watchSpriteSheet` load the texture as a `reloadable` deferred token
  (`TextureOptions.reloadable`): it draws as a solid until the first frame boundary, like any texture requested mid-frame,
  and keeps its handle for good. `watchMusic` opens the stream with `copy = true` so it never depends on pack memory.
- **Queued, never direct.** `reloadPack(bytes)` (a pack from the game's own transport) and a `push` only queue the pack,
  and `reloadNow()` only forces the next poll; `tick` applies one reload per call and none while a sprite sheet is still
  landing, so a double press of a "reload now" key cannot overlap two reloads. A pack queued over an unapplied one
  replaces it.
- **Loc and `LocBridge`.** A catalog slot (`watchBlob(gk_loc.Catalog, ...)`) is replaced in place and keeps the game's
  `setLogging` and `setLogBuffer` settings, but a `gk_ui.LocBridge` holds its own parsed copy of the language: call
  `bridge.switchTo(catalog_slot, tag, rtl)` from `on_reload` (the slot already holds the new catalog), as the example
  does. Screens localized by hand with `Screen.setLocale` follow the same rule.
- **Failure keeps the old.** A bake that fails, a pack that does not verify, a blob that does not load or a watched asset
  that is gone leaves every slot as it was; `diagnostic()` returns the text (also logged as `asset_reload:` and shown in
  `get assets`), and the next good reload clears it. A texture or audio decode that fails after the pack was accepted keeps
  that one asset's old data, leaves its diagnostic, and counts in `Report.failed`.
- **Frame-boundary swaps.** Textures and sprite sheets swap after the frame that uploads them; blob slots change in
  `tick`, before the frame composes. A game that caches a derived value (a laid-out string, an index) refreshes it when
  `assets.generation` changes, or from `on_reload`, which gets the changed ids.
- **Lifetime.** Re-read slots each frame. A blob view is valid until the second reload after the one that created it
  (the pack before the current one is kept); a game's own copy of a `Drawer.Texture` keeps its old size after a
  size-changing reload, which is why the slot is the thing to read.
- **Audio.** Clip and music reloads need a running audio device (`mixer.@"resume"()`): the audio thread applies them.
  `Mixer.clipGeneration(clip)` says how many landed. A full command ring or no free stream slot retries on a later
  `tick`.
- **Not covered.** Particles (`*.fx.zon` has its own `particles.Watcher`), fonts and UI bundles baked into the pack are
  follow-ups; payload-level (not whole-pack) pushes are not built.

`gk-ctl push PACK [--name FILE]` uploads a baked pack over live control ([agent-control.md](formats/agent-control.md#push));
`zig build assets-push` bakes `example/hot/assets` and pushes it to a running `hot-reload-example`. The reference is
`example/hot_reload.zig` (a texture, a three-frame sprite sheet and its clip, a clip, a music track, a constant and a loc
string, with a `.ui.zon` screen reloaded by the same watcher): run `zig build hot-reload-example -- --gk-listen=0` and
edit `host/example/hot/assets`. `zig build test-hot-reload` copies the sources to a scratch folder, runs the example
headless, edits each kind and checks shots and `get`/`expect` replies, breaks a PNG and a config and checks the old ones
stay, then starts a push-only game and pushes a changed pack with `gk-ctl` (it skips without a GPU).

## Agent control: live (gk-ctl)

Part 2 of agent control: an agent attaches to a **running** game and inspects and drives it, with the same
step vocabulary as scripts. The game listens on a loopback socket when started with `--gk-listen`; the `gk-ctl`
command-line client sends one command per call (`gk-ctl tap Shop/Claim`) and prints the reply as JSON. A live
command runs through the same executor as the scripted step of that name (`Agent.beginLive` / `runLive` call the
code `pump` uses), so it injects through the real input path, honours `edit_keys` and the text-input check, resolves
paths and refuses covered or clipped targets exactly as a script does. The wire contract is
[formats/agent-control.md](formats/agent-control.md).

```sh
game --gk-listen --gk-headless --gk-fixed-step 60 --gk-out artifacts &   # prints: gk: live control on 127.0.0.1:41207, discovery ...
gk-ctl wait-ready                  # polls for the discovery file and a hello
gk-ctl tree --depth 2              # what is on screen
gk-ctl query Shop/Gems             # {"ok":true,...,"visible":true,"rect":{"x":..},"text":"120"}
gk-ctl tap Shop/Claim
gk-ctl get gems                    # a value the game registered
gk-ctl shot out.png                # a PNG, saved next to you
gk-ctl quit
```

### Starting and building

| | |
|---|---|
| `--gk-listen` / `--gk-listen=PORT` | Listen on `127.0.0.1` (port 0, the default, picks a free one). Off unless given. Works with or without `--gk-fixed-step`, `--gk-headless` and `--gk-script`; after a script ends the game stays up and `quit` ends it. |
| `-Dagent-control=true/false` | Build option of `host/build.zig`. Default: **on for Debug only**; off for ReleaseSafe, ReleaseFast and ReleaseSmall, because games ship ReleaseSafe (Android included) and shipping builds must carry none of it. When off, `--gk-listen` exits 2 with a message and no live-control code or socket shim is compiled in. A ReleaseSafe development build, or an Android or iOS development build, passes `-Dagent-control=true` (a game that depends on the host passes it like any option). |
| `-Dcapture=true/false` | Build option of `host/build.zig`. Default: **on for Debug only**. When off, `--gk-capture`, `--gk-record`, the live `record` command and the `media_start` / `media_stop` steps are not compiled and are refused (see [Capture video and audio](#capture-video-and-audio)); shots and the rest of agent control stay. A ReleaseSafe or ReleaseFast development build passes `-Dcapture=true`. |
| `-Dprofiler=true/false` | Build option of `host/build.zig`. Default: **on for Debug only**. When off, the frame profiler compiles to nothing: no ring, no timers, no overlay quads; `gk-ctl profile` and budget `expect`s report that it is not compiled in. A ReleaseSafe or ReleaseFast development build passes `-Dprofiler=true`. See Frame profiler. |

When listening starts the host writes `<out>/gk-ctl/<name>-<pid>.zon` (port, token, pid, name; `<out>` is `--gk-out`,
`artifacts` by default) with mode 0600 and removes it on a clean exit. Only `127.0.0.1` is bound; a client needs the
128-bit token from that file (first message of each connection; wrong or missing: error reply and disconnect). Anyone
who can read the file, or run as you, can drive the game, and `run`, `record` and `shot` make it read and write the paths
they are given: this is a development facility, not a remote interface. The file is created fresh (an older file or a
link at that name is replaced, not written through) with mode 0600 on POSIX; on Windows it inherits the folder's access
list. A missing or wrong token, any failure before the first valid token (a line that is not JSON, one that is too
long) and 5 seconds without a token get an error reply where there is one and close the connection.
One client at a time; a second connection is told so and closed, except that a client which has shut down its sending
side (as `printf ... | nc -N` does) is first served: every line it sent is answered and the replies are sent before the
connection ends. If such a client may be gone rather than waiting (its long command still runs), a new connection takes
its place and the command is cancelled, so an abandoned command never holds the slot. That is inherent to loopback TCP: another local user
can connect first and hold the slot (they cannot drive the game without the token, but they can keep you out until
they disconnect; the 5 second token limit bounds it).

### `gk-ctl`

`zig build gk-ctl` (in `host/`) installs `zig-out/bin/gk-ctl`, a std-only client that shares only `wire.zig` with the host.
A game built with `host.addGame` runs it in its own repo as `zig build gk-ctl -- COMMAND [ARGS]` (the step is built from the
GabKit dependency and runs from the build root, where `zig build dev` runs the game, so `artifacts` resolves without
`--dir`; [dev-loop.md](dev-loop.md)). That step reports every failure as exit 1; an agent or script that branches on exit
codes runs the binary `zig build gk-ctl-bin` installs (`zig-out/bin/gk-ctl`) from the build root. A release build has the
live-control server only with `HostOptions.agent_control = true` (`-Dagent-control=true` in the host package); the dev profile always has it.
`zig build cross` also compile-checks it and the socket shim `net.c` for Windows (`x86_64-windows-gnu`) and macOS
(`aarch64-macos`), compile only: nothing runs there.

```
gk-ctl [--dir DIR] [--game NAME] [--pid PID] [--port PORT --token TOKEN] [--timeout S] COMMAND [ARGS]
```

It reads `DIR/gk-ctl/*.zon` (`DIR` is the game's `--gk-out`, default `artifacts`), tries the newest file first
(`--game` matches the name, `--pid` the process) and moves to the next when a port refuses; `--port`/`--token` skip
discovery. A file whose token the game refuses, or whose process no longer exists (POSIX), is skipped for the next one.
The process check is a `kill(pid, 0)` in gk-ctl's own PID namespace: a game in another one (a container) looks dead
and is skipped, so reach it with `--port` and `--token`.
`--timeout S` (default 30) bounds the connection and every wait for a reply, so a game that stops answering ends in
`gk-ctl: no reply within S s (raise --timeout)` and exit 3 instead of a hang. A command that takes game time gets that
time on top, at the game's frame rate (a `hello` first tells it): `wait-frames`, `wait-seconds`, `wait-until` (its
`--timeout-frames`, default 600), `long-press`, `drag` and `step`, so `--timeout 1 wait-frames 120` works at 60 Hz. `run`
has no known length and waits up to 600 s unless `--timeout` is given. For `wait-ready` it is the total time to wait. Numbers are checked and sent as parsed
(`+5` is 5, `inf` and `nan` are usage errors). It prints the reply line and exits 0 for `"ok":true`, 2 for an error
reply, 3 when no game can be reached or answers in time, and 1 for a usage error.

| Command | Sends |
|---|---|
| `hello`, `commands`, `pause`, `resume`, `quit` | the command (`quit` ends the game with exit code 0, or 2 when a `--gk-script` it ran had failed) |
| `cancel` | stops the running command (it gets the error `cancelled`; a press it holds is cancelled, never released, so it completes no tap, drop or long press). A command is also cancelled when its client is replaced, see below |
| `tap PATH` / `tap X Y` | `tap` at a node path or drawable pixels (`long-press` likewise, `--frames N`) |
| `drag FROM TO [--frames N]` | each end a path or `X,Y` |
| `finger down N TARGET`, `finger move N TARGET [--frames F]`, `finger up N`, `finger cancel N`, `pinch CENTER FROM TO [--frames F]` | the finger commands (N is 0 to 9; a `finger down` stays down after the reply, so the next `gk-ctl` call can move or lift it); an error reply when the game did not set `Config.fingers` |
| `hover PATH` / `hover X Y`, `wheel PATH\|X,Y DX DY` | `hover` and `wheel` (`DX DY` are `Event.wheel`'s values); an error reply when the game did not set `hover_and_wheel` |
| `key NAME [--shift] [--ctrl] [--alt]`, `key-raw CODE [--mod M]`, `text WORDS...` | input. `NAME` is an editing key (`left right home end backspace delete enter escape select_all copy paste cut`, a `key` event) or, case-insensitively, `f1` ... `f24`, `up`, `down`, `pageup`, `pagedown`, `insert`, `tab` or `space`, which gk-ctl sends as the `key_raw` of that SDL keycode (`key F1` is `key-raw 1073741882`; the flags become `SDL_KMOD_LSHIFT/LCTRL/LALT`) |
| `pad connect`, `pad disconnect`, `pad button NAME`, `pad axis NAME VALUE` | the agent's gamepad (`NAME` is a position name such as `south` or `dpad_down`; axes are `left_x left_y right_x right_y left_trigger right_trigger`, `VALUE` -1 to 1). Same as the script `pad` step |
| `wait-frames N`, `wait-seconds S`, `wait-until visible\|hidden\|exists PATH`, `wait-until text PATH EQUALS` | waits (`--timeout-frames N`) |
| `wait-until world WORLD_PATH [OP VALUE]`, `wait-until query NAME [ARG]` | waits for a World field (`wait-until world battle.wave '>=' 3`, a bare path is a bool) or a registered World query (`wait-until query rune_ready fire`; ARG goes over the wire as JSON `"arg"`: a number, `true`/`false` or a string, so a string query cannot be given a numeric-looking text) |
| `expect visible\|not-visible\|exists PATH`, `expect text PATH EQUALS`, `expect world WORLD_PATH [OP VALUE]`, `expect query NAME [ARG]` | assertions |
| `world get PATH`, `world set PATH VALUE`, `world find TABLE [where] CONDS...`, `world spawn TABLE [JSON]`, `world despawn PATH`, `world count PATH`, `world list [PATH] [--offset N] [--limit N]`, `world snapshot save\|load NAME`, `world hash` | the World by path (docs/world.md "Paths"); each is the `world.*` action, so `call world.get` works too. Writes land at the next frame boundary and an out-of-range value is an error. Snapshots are files `<out>/world/<name>.gkw`. `set`, `spawn`, `despawn` and `snapshot load` are development-only (registered only with `-Dagent-control`, and refused with `wrong_state` while a hook failure is held); the reads, `snapshot save` and the World conditions exist wherever scripts run (a build without `-Dagent-control` refuses `snapshot load` with `wrong_state`) |
| `expect METRIC OP VALUE [--frames N] [--agg avg\|max\|p95\|last]` (or `expect METRIC<VALUE`) | a performance budget over the frame profiler's recent frames (`expect frame_ms '<' 16.6`); see Frame profiler |
| `profile [N]`, `profile show\|hide\|toggle\|gpu-sync-on\|gpu-sync-off` | the newest N profiler frames (default 30) and the overlay and GPU sync switches; `profile gpu-passes-on\|gpu-passes-off\|gpu-passes-split-on\|gpu-passes-split-off` the per-pass GPU timing and its debug split ([GPU pass timing](#gpu-pass-timing)) |
| `ui clip list [--on PATH]`, `ui clip play NAME [--at S] [--speed X] [--on PATH]`, `ui clip seek NAME S [--on PATH]` | UI clips of the registered screens (`ui-stack.md` "Clips"): `list` the clips that play on their own with their length and, for a running one, its state and time; `play` starts one (with the game's time); `seek` poses it at a time and holds it paused, so `shot` after it shows that frame. `--on` is the root node of a component instance or item, for its document's clips. The same as the `clip` script step. A clip as a set of stills for the shot gate: [shot-gate.md](shot-gate.md#clips-as-stills) |
| `query PATH`, `tree [PATH] [--depth N]`, `get NAME`, `logs [N]` | looking. `get power` is the battery and thermal status (below, "Device power and thermal"); `get metrics` is the window, drawable and safe metrics and where the safe area comes from ([Fake safe area](#fake-safe-area-and-device-presets)); `get gpu` (also `gk-ctl gpu`) is the Vulkan pipeline cache's loaded and saved bytes ([Pipeline cache](#pipeline-cache)) and the per-pass GPU time list ([GPU pass timing](#gpu-pass-timing)); `get locale` is the device's preferred languages ([Device language](#device-language)); `get gestures` is the back-gesture strips, the held exclusion rects and what the platform keeps of them ([gestures](#system-bars-cutout-and-gesture-exclusion)) |
| `call NAME [ARGS...]`, `log WORDS...` | the game's command, a log line. The host registers `safe_area L,T,R,B` and `device NAME[:landscape]` on desktop ([Fake safe area](#fake-safe-area-and-device-presets)) |
| `step N`, `speed X` | time (below) |
| `shot [FILE]` | the PNG, decoded into `FILE` on your side; no `FILE` prints the base64 reply. `--remote PATH` has the game write `PATH` instead |
| `record start PATH`, `record stop` | `--gk-record` without a restart |
| `run FLOW.zon` | reads the script here and runs it in the game; replies when it ends |
| `raw '{JSON}'` | any request object; the token is added |
| `wait-ready [--timeout S]` | polls until a discovery file answers `hello` (default 30 s); exit 3 on timeout |

### Time: pause, step, speed

Frames always advance (commands run on frame boundaries, `query` and `tap` work while paused); the game's ticks are
what `pause` stops. `step N` requires a paused game and requests `N` ticks of `1/hz`, one per frame.
It leaves the game paused and replies with the number of ticks completed. The reply comes after the last tick
or when **Pause** in the dev tools panel interrupts the step. `speed X` (0.1 to 8) scales the clock: without a fixed step it
multiplies real time, with one it is ticks per frame (the fraction carries over); the shell never runs more than
`Config.max_catch_up` ticks in a frame, which caps both.

With `--gk-fixed-step` the run is deterministic as in scripted runs: injected and real pointer events carry simulated
frame time. Without it frames advance at the wall-clock pace of the host, the game runs on real time, and injected
pointer events are stamped with the real clock (like a real finger; the part 1 assertion that injected input needs a fixed
step now also accepts live control). Counts of frames are then not counts of ticks, and a `long_press` of `frames`
frames only reaches the game's `long_press_time` if the frames take that long: use a fixed step for gesture timing and
for recordings (`record start` reports `"fixed_step"`). Headless hosts sleep 1 ms per frame while listening, so an
idle game does not spin a core.

### What a game does

Nothing to be inspected and driven by paths. Optionally, next to `ctx.agent.register`:

```zig
// init: `get gems` answers with the JSON this writes. fn (userdata: ?*anyopaque, w: *std.Io.Writer) anyerror!void
try ctx.agent.registerQuery("gems", game, gemsJson);   // a value, not text: w.print("{d}", .{game.gems})
// `logs`: SDL_Log is captured while listening; a game with its own logger passes lines in, or routes std.log:
host.agent.logLine(line);
pub const std_options: std.Options = .{ .logFn = host.agent.logFn };
```

`ctx.agent_active` is also true while listening. The game cannot tell live input from scripted input. While a
`--gk-script` runs, live commands wait in the socket and run after it ends.

### Costs

Not listening: a null check per frame. Listening: the loop polls the socket once per frame and allocates nothing
after startup, idle or while running commands (a counting-allocator test runs every step kind and the live-only
commands over a real socket). Startup allocates 336 KiB once (line, command, JSON scratch and output buffers;
no threads), plus a 48 KiB static log ring. Exceptions, as for scripts: `run` parses a script, `record` appends to a list, and a shot renders and
writes a PNG; a shot returned in the reply allocates its 1.4 MiB reply buffer once, on first use, and removes the
temporary `gk-ctl/shot-<pid>.png`. `logs` reads a 48 KiB static ring.

### For agents: explore and drive a running game

1. Start it: `game --gk-listen --gk-headless --gk-fixed-step 60 --gk-out artifacts &` (without `--gk-headless` a
   window opens; either works).
2. `gk-ctl wait-ready` (exit 3 means it never came up; read the game's stderr). In a game repo run the installed `zig-out/bin/gk-ctl` (`zig build gk-ctl-bin`) when you branch on exit codes: `zig build gk-ctl -- ...` maps every failure to 1.
3. Explore: `gk-ctl tree --depth 3`, then `gk-ctl query <path>` for rects and text, `gk-ctl commands` for what the
   game registered and `gk-ctl get <name>` for its values.
4. Drive: `tap`, `text`, `key`, `call`, and check with `expect` or `query` / `get`. An error reply names why
   (`covered at its centre`, `not visible`, `text input is not active`). To hold the game still while you look,
   `pause`, then `step N`.
5. Look: `gk-ctl shot look.png` and open the PNG. A passing `expect` is not a visual check.
6. Keep a flow: `gk-ctl record start flows/draft.zon`, do it, `gk-ctl record stop`, then add `expect` steps and
   run it with `gk-ctl run flows/draft.zon` (or headless with `--gk-script`).
7. `gk-ctl quit`.

The reference is `example/agent.zig` (registers `counter`, `reset`); `tests/agent_live.zig` drives it over the socket
(`zig build test-agent-live`), and unit tests in `control.zig` and `protocol.zig` cover parsing, the garbage-input
robustness, the one-client and token rules and the allocation measurement.

Not verified here: Windows (Winsock) and macOS builds of the socket shim, and `gk-ctl --adb` on a device. On a device the
game's discovery file is in its own storage: a dev-profile Android app is driven with `gk-ctl --adb PACKAGE` ([Android dev
loop](#android-dev-loop-dev-profile)); for another app forward the port yourself (`adb forward tcp:P tcp:P`) and pass `--port P
--token T`.

## Assets

Use `host.assets.read(allocator, path)` at load time and free its returned slice with that allocator.
`readInto(path, buf)` fills caller-owned storage and returns the byte count. `size(path)` returns the byte
count without reading the contents, and `exists(path)` reports whether that succeeds. Use slash-separated
relative file paths. Absolute paths, drive prefixes, empty segments, and `.` or `..` are rejected.
Errors include `InvalidPath`, `NotFound`, `TooLarge` and `Io`.

All four functions can run concurrently on any thread. Initialize on the app thread and publish
that initialization to the readers before they start. Finish all reads before calling `deinit`
on the app thread. Each call opens its own file or Android asset handle. Give concurrent calls
separate destination buffers and use an allocator that supports the way you share it.

On desktop, an empty `Config.asset_root` uses `SDL_GetBasePath()` (the directory of the executable; under `zig build dev` the game runs
from a copy in the install directory, so it is still the install directory). A game built with `host.addGame` sets `"../assets"` and
installs its packs with `Game.installAssets` ([dev-loop.md](dev-loop.md) "Assets"). Set it to an executable-relative
subdirectory or an absolute directory. Use a trusted desktop asset tree because the operating system can
follow symlinks during file lookup. On Android the root is an optional prefix inside the APK's `assets/`.
SDL 3.4.20's `SDL_IOFromFile` checks internal storage before opening the relative path through
`Android_JNI_FileOpen` and `AAssetManager_open`. The host resolves the asset manager through SDL's
Android JNI and activity APIs at startup, then uses the same native asset API directly for APK-only
reads. APK contents stay in the package. `readInto` uses no GabKit allocation. On Android, opening and
decompressing an asset can allocate inside the platform library, so read packaged files during load.
The mobile consumer requests `fixture/message.txt` at startup and logs its contents when packaged.

### CPU image decoding

Use `host.image.decodeCpu(allocator, bytes)` to decode an encoded PNG or JPEG on a loading worker.
The call is synchronous and can run concurrently on any thread, before `SDL_Init` or after
`SDL_Quit`. Keep the input bytes valid until the call returns. An asset read must finish before
asset deinitialization, but a decode of already-owned bytes can finish later.

The returned `Decoded` contains `width`, `height` and tightly packed `rgba` (four bytes per
pixel, row stride `width * 4`). The decoder uses the caller's allocator for scratch and output.
`rgba` starts inside a larger allocation, so release it only with `decoded.deinit(allocator)`, never
with `allocator.free(decoded.rgba)`, and copy it to move ownership into another container. Use an
allocator that supports how you share it across threads.

The decoder sniffs signatures and checks both headers before decoding. Each side can be up to
`image.max_side` (16,384) pixels and the image can contain up to `image.max_pixels` (32 Mi)
pixels; larger images return `UnsupportedImage`, as do Apple CgBI PNGs. PNG chunk CRCs are checked.
Inflation writes into a buffer of the exact filtered scanline size (including Adam7 passes) plus
slack of up to the filtered size or 64 KiB, whichever is smaller, so trailing zlib data is accepted
as it is by SDL and libpng while a DEFLATE bomb cannot grow the buffer. More extra output than that
is `ImageDecode`. PNG samples expand to RGBA8, retaining the high byte of 16-bit channels.
Gamma, sRGB and ICC metadata do not transform the decoded samples. RGBA is straight
(non-premultiplied) alpha, matching the bytes accepted by `Drawer.loadRgba`. The drawer copies
those bytes for upload and applies the selected blend mode during drawing.

The private stb instance enables PNG and JPEG from memory and is shared with `decodeJpeg` and
`loadJpeg`. Its JPEG patches make these `ImageDecode` where stock stb returns a partial or
uninitialized image: a scan that ends before its last MCU (even with an EOI marker after it), a
restart interval without its restart marker, an image component no scan covers, and a component
repeated in a sequential JPEG. `STBI_NO_THREAD_LOCALS` disables stb's option TLS, and
`STBI_NO_FAILURE_STRINGS` prevents writes to its global failure reason. The allocator bridge uses a
separate thread-local pointer scoped to the call. No SDL calls or SDL allocator are involved.

## Drawing and uploads

1. Load encoded PNG bytes supplied by the host with `Drawer.loadPng` (SDL 3.4's `SDL_LoadPNG_IO`), or use
   `loadRgba`. Keep a texture slice indexed by the UI model's texture table. The caller releases textures.
2. Call `Screen.collect` on every screen sharing the text engine. After all screens have collected
   glyphs, call `Text.capture(engine)` once and pass that snapshot as `Frame.text`. Set each UI layer's
   `canvas_scale` from its tree when using the SDF scale override. Single-screen frames use
   `Frame.ui_canvas_scale`. The drawer copies the snapshot
   and retries queued uploads in order if preparation or submission fails. Submit each snapshot
   once. If the drawer returns `error.UploadQueueAllocation`, retry the same snapshot before
   the next capture. An allocation failure after queuing leaves the snapshot with the drawer.
   A snapshot whose frame is then not rendered (the engine's `Frame.skipPresent`) must still reach the drawer: pass it to
   `Drawer.holdText`, which queues it for the next frame that renders and joins held rows of a page that it overlaps or touches
   into one band, so any number of skipped frames holds at most a page of pixels, and allocates nothing once warm. The engine's render plugin does this itself, for a skipped present and for a
   held failure of its present.
3. Pass UI and world command slices to `Frame.layers` in paint order. Each UI layer has its own
   texture table and balanced clips. Adjacent compatible runs can batch across layers. Call
   `Drawer.present` to draw directly to the window's swapchain. Positive world sprite rotation is
   clockwise on screen, in radians around the destination center after applying per-axis scale.
   `Sprite.pivot` moves that point: it is a fraction of `dst`, `.{ 0.5, 0.5 }` (the centre) by default, so
   `.{ 0.5, 1 }` turns and scales the sprite about the middle of its bottom edge, and `.{ 0, 0 }` about its top left
   corner. The pivot point stays where it is on screen. A game that places a sprite by its feet or a hinge sets the
   pivot instead of moving `dst` by hand. A negative `Sprite.scale` component mirrors the sprite about the pivot on the
   corresponding axis. Both triangle windings are drawn. Set `Sprite.snap = true` to round the scaled minimum
   corner to the nearest target pixel, with ties toward positive infinity (the scaling is about the pivot). The scaled size is
   preserved. With rotation or shear, snapping rounds the destination origin before transforming.
   UI commands carry the affine computed from [UI paint transforms](ui-stack.md#6-states-controls-animation),
   whose rotation is counterclockwise in degrees. Solid quads use a reusable white texture.
4. For screenshots, call `Drawer.render` with a same-device RGBA8 `Offscreen`. `readRgba` takes a caller-owned
   slice and waits on a fence. `writePng` makes an opaque PNG for comparison with `ui-shot`.
   An `.offscreen` layer switches to a separate same-device target mid-frame. It clears to opaque
   black by default. Set `clear = null` to load its existing contents; `Offscreen.init` clears a new
target to transparent black, so a first load never reads undefined memory. Following layers use that
   target's pixel coordinates. Use `.main` to resume the primary target
   and preserve earlier primary layers. The first primary pass applies `Frame.clear`.
   `Offscreen.asTexture()` borrows a color attachment for sprites in a later pass on the same
   device. Keep the offscreen alive and release it with `Offscreen.deinit`. Each pass stores
   its output before the next one starts, so sampling before a target's first pass uses its
   prior contents. Sampling the active attachment returns `error.TextureFeedback`.
   Offscreen passes accumulate premultiplied RGB and coverage alpha. Additive sprites contribute
   RGB and preserve coverage alpha. Sample the result with `.premultiplied_alpha` to composite it
   or `.replace` to copy it. Supply premultiplied colors for translucent clears and replacement
   writes when the target will be composited.

UI quads and nine-slices use the raylib backend's triangle order. Rotated commands carry an affine
that applies to every vertex, including each nine-slice piece and the italic offsets on glyphs.
Nine-slice destination borders round to pixels on the unrotated path, including axis-aligned
reflections. Both paths use the accumulated minimum absolute paint scale for the border size.
`Options.linear` sets the default sampler. A sprite can override it with `Sprite.filter` (`point`, `linear` or
`sharp`, see [Sharp sprites](#sharp-sprites)), and a UI layer can supply one optional filter per draw command through
`UiLayer.filters`; a UI node's own `filter` sits below it ([UI node fill, filter and tile](#ui-node-fill-filter-and-tile)). Nested clips
intersect and restore the enclosing clip. Texture, sampler, clip and pipeline changes split
batches in paint order, as do render pass and index chunk boundaries. Bitmap glyphs sample single-channel coverage with point filtering on unrotated nodes and bilinear filtering in rotated subtrees. SDF glyphs use bilinear
sampling and the compositing math described in [the text contract](text.md). Outline and shadow
lengths are interpreted in canvas pixels. Each glyph command supplies the atlas scales for effects
and antialiasing. Rich glyph commands include the composited tint, top and bottom horizontal offsets
for synthetic italic, and the SDF weight offset. Inline icons use regular texture quads and
underline or strike use the white texture. When a text engine reports a uniform SDF raster em,
the runtime uses it to keep adjacent glyphs of the same size and effects in one raylib batch.

Use `Drawer.loadImage(bytes, options)` to detect PNG or JPEG by signature and upload RGBA8.
For PNG, it uses the CPU decoder with short-lived scratch. Only an `ImageDecode` failure, such as a
bad chunk CRC, falls back to SDL; size limits, Apple CgBI PNGs (`UnsupportedImage`) and allocation
failures are returned. `loadPng(bytes)` uses SDL directly, and `loadJpeg(bytes, options)` explicitly selects
JPEG.
The JPEG decoder supports eight-bit grayscale and three-component baseline and progressive images.
CMYK and 12-bit JPEGs return `UnsupportedImage`, as do unknown signatures. Recognized images that
fail to decode return `ImageDecode` through `loadImage`. Register the uploaded texture's dimensions
and handle with the runtime UI texture registry and renderer to use it in a sprite.

Use `Drawer.loadImageArray(pages, options)` for encoded PNG, JPEG or ASTC pages, or
`Drawer.loadRgbaArray(pages, options)` for raw RGBA8 pages with their row pitches.
`loadImageArray` and `loadSpriteSet` use only the CPU decoder for PNG and JPEG and return its decode errors
directly. All pages of one array must be the same kind, else `error.MixedTextureFormats`.
Pages become zero-based layers in input order. Layers take the largest width and height
in the array, with transparent black padding to the right and below smaller pages. Keep source
rectangles in page pixels. Set `Sprite.layer` to select a page. Regular 2D textures and UI texture
commands use layer zero. The layer limit is the smaller of the device limit and 65,536. Exceeding
it returns `error.TextureArrayCapacity`. Submitting an out-of-range layer returns
`error.InvalidTextureLayer`. Release the array once
with `Drawer.releaseTexture`. For baked animation sets, see
[`Drawer.loadSpriteSet`](anim.md#load-step-and-draw).

JPEG reduces packaged size. A decoded 1080 × 2340 RGBA8 texture still uses about 10 MB of GPU
memory before mipmaps. ASTC pages stay compressed in GPU memory (8 bits per texel at 4x4) and are
sampled as they are. ETC2 is not supported: SDL GPU has no ETC2 format.

ASTC pages are `.astc` files in the standard ARM layout: a 16-byte header (magic `13 AB A1 5C`, block
x, y, z, then x, y, z size as 24-bit little-endian), followed by one 16-byte block per footprint. The
loaders recognise them by the magic. The header must describe a 2D image (z of 1 for block and size),
one of the LDR footprints SDL has a format for (4x4, 5x4, 5x5, 6x5, 6x6, 8x5, 8x6, 8x8, 10x5, 10x6, 10x8,
10x10, 12x10, 12x12; linear `ASTC_*_UNORM`), a size within the PNG limits, and the file must be exactly the
header plus every block. A bad header returns `ImageDecode` or `UnsupportedImage`; nothing is read
past the file. Every page's width and height must be multiples of its block size
(`error.InvalidTextureSize`), which the baker guarantees. Pages of different sizes share
one layer size, the largest, and a smaller page fills the top left of its layer; unlike PNG, the rest of
that layer is not cleared. `TextureOptions.mips` with ASTC returns `error.AstcMips`: SDL cannot generate
mips for compressed formats. The blocks are uploaded without CPU decoding, one transfer-buffer slice per
layer.

`Drawer.supportsAstc(block)` reports whether the GPU can sample a 2D array in that footprint. Most
desktop GPUs cannot, lavapipe included, so there it is false and loading ASTC pages returns
`error.UnsupportedTextureFormat` (checked before any GPU allocation, so nothing leaks). A game picks the
files first and keeps the PNG pages as the fallback:

```zig
const pages = if (Set.astc_block) |b| (if (drawer.supportsAstc(b)) astc_pages else png_pages) else png_pages;
```

World textures can opt into mipmaps with
`Drawer.loadRgbaWithOptions(pixels, width, height, pitch, .{ .mips = true })`. The drawer uploads
level zero and generates the remaining levels in the same GPU submission. World sprites keep their
point or linear filter within a level and interpolate linearly between levels. UI commands sample
level zero, including when they share a texture with a world sprite. The same `.mips` option is
available through the encoded-image and array loaders. Each layer gets its own mip chain. Regions
can bleed into adjacent cells or into the padding of their own layer at lower levels. Pad each cell
for the intended minification. Re-uploading level zero requires regenerating the mip levels.

On Android, the SDL GPU path uses Vulkan 1.1 on Mali, including devices that also expose GLES.
Mip generation uses linear blits on RGBA8 UNORM and requires source blit, destination blit, and
linear sampling support for that format. The drawer sets both SDL texture usage flags,
`SAMPLER` and `COLOR_TARGET`. SDL handles the Vulkan transfer usage. The rectangular Vulkan path
clamps each dimension to at least one texel when generating the smaller levels.

Set `Sprite.blend` or the solid command's `blend` to select straight alpha, premultiplied alpha,
additive, additive with premultiplied input, or replacement. Premultiply both texture and tint RGB
for premultiplied modes. Straight alpha, premultiplied alpha and both additive modes share one
sprite pipeline. A run consisting entirely of straight-alpha sprites uses fixed-function blending
to preserve pixel rounding. A compatible sprite of another common mode switches the whole run
to the shared pipeline, so straight sprites in a mixed run may differ by up to 1 LSB on some GPUs
(none on lavapipe; at most 1 LSB on an RTX 3060). Replacement, reverse subtraction and each channel write use dedicated
pipelines. The drawer initializes these pipelines and the glyph pipeline for the primary target
format and initializes a different swapchain format on first use.

`Sprite.flash` mixes the tinted sample toward the supplied RGB using `flash.a / 255` as the
weight. Zero disables the effect. The sample alpha times tint alpha still determines coverage.
Straight-alpha input mixes in straight RGB before coverage is applied. Premultiplied input
mixes in premultiplied RGB, so the shader multiplies the flash RGB by the combined coverage.
Both additive modes add the resulting coverage-weighted RGB to the destination and preserve its
alpha. Straight-input flash in replacement, reverse subtraction and channel-only modes mixes
the raw tinted RGB across the whole quad, including transparent texels. Use
`Sprite.premultiplied_input = true` with premultiplied texture and tint for atlas frames in those
modes, or when copying a premultiplied offscreen texture with an opaque white tint. The shader
then weights the flash RGB by the combined coverage. The flag is valid only in these modes.
Replacement writes source coverage alpha. Reverse subtraction and channel-only writes preserve
destination alpha.

For many animated sprites, submit the world commands in paint order, for example sorted by
increasing ground-contact y with a stable tie-breaker. Use one atlas array and one sampler
per draw scope. Layer, source rectangles, tint, flash, snapping, scale and rotation can vary within a
draw. The four common blend modes can share a draw. Changing to or between replacement, reverse
subtraction and channel-only writes splits the draw. Texture changes, clip changes, passes and
index chunk boundaries also split runs.

The PostFx path can use `replace` for filtered scale copies, `reverse_subtract` for the bloom
threshold, channel-only writes for chromatic offsets, `additive` for glow, and
`premultiplied_alpha` for vignette and screen flash. Shockwave UV distortion needs a custom shader.

The drawer creates one R8 array per glyph mode on first use. Page IDs map to stable array layers, and
a smaller bitmap page occupies the top left of its layer. The layer counts in the options are initial
capacities. On demand the drawer grows the array at a frame boundary, copies existing layers on the
GPU, and logs the first growth. Growth doubles the layer count up to `Options.max_atlas_layers` (default
64, 64 MiB for 1024² pages) or the device limit, whichever is lower; the old array stays alive until the
copy is submitted, so peak memory is about 1.5× the new array. If a page needs a layer beyond that cap,
the drawer returns `error.AtlasCapacity` with a diagnostic in `SDL_GetError()`; if the GPU cannot allocate
the larger array, it returns `error.TextureCreation`. Treat both as fatal configuration errors: raise or
lower the cap, or use fewer or smaller pages.
The drawer retains valid uploads from that snapshot. Use one text engine per drawer per frame,
shared by every text layer. Glyph commands carry engine-local atlas IDs. A glyph from another
engine returns `error.BadAtlasId` for a missing ID and may sample the wrong glyph if the ID
collides. Give each engine its own drawer and atlas uploads.

The three fenced slots each hold vertex staging and a device vertex buffer. The atlas uses one
reusable GPU upload buffer and a retained CPU queue for retrying snapshots. Set `upload_bytes` to
zero to defer allocation of the default-size buffer until the first upload or boot warm-up. Normal
copy batches fit the configured byte limit and region table. Boot warm-up can retain a larger
staging buffer to fit a full snapshot in a single mapping. A large update can span batches, with a fence wait before
reusing the buffer. The final batch can share the draw submission. Geometry grows at the frame
boundary and uses bounded index chunks. Adjacent layers on the same target share a render pass.
Offscreen switches reserve pass records at the frame boundary and share the same vertex upload.
Set `UiLayer.revision` on the first layer of `Frame.layers` to retain that layer's prepared runs
and vertex prefix. Advance a caller-owned revision whenever `Screen.collect().changed` is true
or texture table or filter contents change. This covers in-place patches and viewport changes
at the same target size. Advance it when reusing backing storage for another list. All build modes
check slice identities and hash texture table and filter contents. Debug also fingerprints commands
on cache hits, as does any build made with `-Dcheck-revision=true` (the instance fingerprints of sprite layers too;
the option defaults to on for Debug and off otherwise, and costs nothing when off; the combat bench's `check` turns it on). A stale revision can draw stale geometry. An unchanged prefix stays resident in each
fenced slot, which stages and uploads the suffix. Later layers can extend the same draw run. Resize,
atlas replacement, and vertex buffer growth rebuild the prefix. Keep collecting screens and
handing off atlas uploads on cache hits. The cache retains command positions and uses the
existing vertex buffers.
Texture, scissor and paint order are preserved. Default and Forge settings both reserve 15.5 MiB
of host-visible GPU transfer capacity (7.5 MiB vertex staging plus 8 MiB atlas staging). This
excludes the CPU queue, assets and readback.

For a [paint table](ui-stack.md#paint-tables), pass `display.list.paint_table` into
`UiLayer.paint_table`. The drawer remaps local slots into one read-only vertex storage buffer per
fenced frame slot. This uses one Vulkan 1.1 storage-buffer binding and supports 65,535 dynamic slots
plus identity at slot zero (48 bytes each, 3 MiB maximum per table). A storage buffer keeps the
table within Vulkan's guaranteed buffer range without relying on large uniform arrays. Each vertex
packs its u16 slot in the high half of the atlas-layer or sprite-mode word. The vertex stride stays
80 bytes. Identity vertices bypass the lookup. Paint tables copy independently of the cached vertex
prefix, so a warm first layer can submit only its table. `Stats.vertex_upload_bytes` and
`Stats.paint_upload_bytes` report the two transfers. CPU and GPU capacity grow at frame boundaries
and the three GPU slots reuse their allocations after their fences signal.

### No GPU work mid-frame

The drawer never creates a GPU texture or submits a command buffer while the game is composing its frame. Creating a
texture is not "just an allocation": SDL 3.4.20's Vulkan backend records a layout barrier in a command buffer of its own
and submits it (`vkEndCommandBuffer` + `vkQueueSubmit`) inside `SDL_CreateGPUTexture`, a second submit inside a frame
that is being built. On a Mali device a game crashed with `SIGSEGV` in `vkEndCommandBuffer` while a texture loaded
lazily during compose reached `SDL_CreateGPUTexture`. **The per-texture submit is our hypothesis for that fault, not a
confirmed diagnosis** (no Mali reproduction exists in this repository). Two measures act on it: the compose-window rule
below, and the [SDL Vulkan patch](#sdl-vulkan-patch), which removes the submit from texture creation.

The **compose window** is the host's `Game.frame` callback: `app.zig` opens it before the call and `Drawer.present`
closes it (the frame is composed). The **frame boundary** is `present`/`render` and `warm`, and everything inside them
(`renderTarget`, `warm`) runs under a boundary marker that lifts the check. The rule: inside the window, a texture load never reaches the
GPU. The window and boundary state are **per thread** (`threadlocal`): only the thread composing the frame is held to the
rule: another thread has its own, closed window, so GPU work it does through SDL directly is eager and not counted.

| Path | Where it can run | What it does now |
|---|---|---|
| `loadImage`, `loadPng`, `loadJpeg`, `loadRgba*`, `loadRgbaArray`, `loadImageArray`, `loadSpriteSet`, ASTC loaders, a pack's `loadTexture` | game code, so the compose window | **Deferred.** In the window the loader copies the pixels, returns a valid `Texture` at once and queues the creation and upload; `present`/`render` creates it, uploads it and generates its mips inside the frame's own command buffer. Outside the window (boot, `Game.init`, tick) it is eager as before |
| `loadSpriteSheet` region table | game code | Region table upload deferred the same way; the sheet's pages follow the texture row |
| Glyph atlas arrays (create, grow, copy), atlas upload batches | frame boundary only | Unchanged: created before the frame's command buffer; a growth copy or an oversized upload batch keeps its own boundary submit |
| `Drawer.warm`, `flushLazy` | boot | The sanctioned synchronous path: creates and uploads everything pending with its own command buffer and waits. `flushLazy` asserts it is not called in the compose window |
| `Offscreen.init`, `Offscreen.readRgba` | outside the window | Explicit synchronous APIs: illegal inside the window (counted as a violation, a panic in Debug). Create targets up front; read back after `present` |
| `Offscreen.deinit`, `releaseTexture`, `releaseSpriteSheet` | anywhere | Release only. Safe at any time: SDL refcounts a resource per command buffer and the drawer releases after the fences |
| Effekseer (`-Deffekseer`) | `Manager.reserve` / `prepare` / `warm` | Its effect textures go through the drawer loaders (deferred like any other) and Effekseer holds a drawer `Texture`, resolved at every draw. Its GPU particle data textures are created in `Manager.reserve`, which the drawer runs before it acquires the frame's command buffer, through `Device` (counted by the guard). Its one-time index buffer upload and `Manager.warm` still submit on their own, through `Device`: warm it at boot |

**Drawer loaders are drawer-thread only.** The pending-texture pool is the drawer's own state: call `loadX`,
`releaseTexture`, `resolve` and `flushLazy` from the thread that owns the drawer (the game thread). A background
worker that needs a texture decodes on its own (`host.image`) and hands the pixels to the game thread, which loads them.

What a deferred handle is: the `Texture` returned inside the window is a drawer token (its `handle` is a placeholder
pointer, not an SDL texture) and is valid for drawer APIs only: `Frame` layers, `releaseTexture`, `Drawer.resolve`.
Never hand `texture.handle` to SDL; `drawer.resolve(handle)` returns the real handle once the texture exists (the
solid white texture until then, and for good when its creation failed). A token belongs to the drawer that issued
it: Debug builds assert on one passed to another drawer, release builds do not check (a caller bug). A pack texture
loaded inside a frame is such a token too (see [assets.md](assets.md)).

**The pool is unbounded.** Tokens are addresses of entries in fixed-size blocks (128 each) that the drawer allocates as
needed and never moves or frees until `deinit`, so a token's address is stable for its lifetime and nothing caps the
number of live deferred textures (a game that loads three hundred textures in one frame gets three hundred). Chosen over
generation tokens because a handle must stay a pointer-sized `*SDL_GPUTexture`-typed value in every existing signature.
Growing the pool allocates (outside a measured warm frame). A staging buffer sized for the frame's lazy bytes is reused
and each texture is copied once from the pixels the loader owns; offsets in it are 16-byte aligned (ASTC uploads need a
block-aligned start).

**Failures.** A creation that fails at the boundary (out of GPU memory, an unsupported format) does not fail the
`present`: the texture is marked failed, counted in `Counters.failures`, logged with SDL's error, and draws as the solid
white texture. `drawer.textureFailed(texture)` reports it. A burst whose staging buffer cannot be created (or is
over 4 GiB) fails the same way: the textures of that burst are marked failed, so `present` recovers on the next frame
instead of failing every frame. Only a lost device fails the frame (below). A frame uploads its deferred textures
before its external layers prepare, so a compute step may sample one.

Counters and the assertion: `gpu.gpu_counters` (`device.Counters`) counts command buffers acquired, submits, textures
created (and their bytes), `failures` and `violations`, the GPU creates and submits attempted inside the compose window
outside a frame boundary, plus a texture created while one of the drawer's own frame command buffers is open. The
counters are atomic. Each violation counts always; in Debug (`gpu.Guard.panic_on_violation`, default true) it also
panics at the call, naming the call. The combat bench's `bench` replays with the compose window open around the frame
build and fails on a non-zero count. A normal deferred frame costs one command buffer and one submit; with the patch
below SDL adds none of its own for texture creation (`GK_GetVulkanQueueSubmits`).

API compatibility: loader signatures are unchanged. Semantics that changed: a texture requested inside the compose
window is created at the next present, so a handle from `Drawer.loadX` there is a token until then (see above), and
`Offscreen.init`/`readRgba` inside the window are errors. Nothing changed outside the window.

### GPU failures and device loss

Every failed create, submit, wait or swapchain acquire logs SDL's error (`SDL_GetError`) and increments
`Counters.failures` (`device.Health.failed`). When the message names a lost device (`VK_ERROR_DEVICE_LOST`, or Metal's
"device lost" / "removed"), `Health.markLost` logs one clear line (`GPU device lost during <call>: no further GPU calls
will be made; restart the app`) and every later `Device` call returns `error.DeviceLost` without touching SDL, so a dead
device is not driven further (a crash report then holds the first failure, not the thousandth). `Health.lost()` tells a
game. Recovery is a restart: the host does not recreate a device. Bookkeeping after a submit (fence tracking, resident
byte counts, `finish` for external layers) always runs before a wait, so a `gpu_sync` wait that fails after a submit
cannot leave the frame half accounted.

### SDL assertions in debug builds

SDL's default assertion handler prompts on stdin or in a message box, which hangs a test or a `--check` / `--shot` /
`--video` run that nobody answers (SDL GPU debug mode asserts on a viewport or scissor outside the target, for one). In
debug builds `Device.init` calls `gpu.device.failFastAssertions()`, which installs one handler for the process: when
the video driver is `offscreen` or `dummy`, or no window is visible (macOS headless runs use hidden Cocoa windows), it
logs the failed condition, file and line to stderr and aborts; with a window visible it defers to SDL's default, so an
interactive debug run still shows the box (a debug run whose windows are all hidden aborts instead). Release
builds leave SDL's handler alone.

### SDL Vulkan patch

`host/third_party/sdl-vulkan/patch.zig` patches SDL's Vulkan backend at build time (desktop in `build.zig`, Android in
`sdl_android.zig`) with four independent edits to `SDL_gpu_vulkan.c`: the texture-creation change below, the
[pipeline cache](#pipeline-cache) (about 90 added lines; SDL passes `VK_NULL_HANDLE` for the pipeline cache, a `TODO` in
the pinned source), the per-pass timestamp queries of [GPU pass timing](#gpu-pass-timing) and the swapchain extent of the
[surface scale](#surface-scale) (Android only). The texture edit makes `SDL_CreateGPUTexture` stop acquiring and submitting a command buffer: the initial layout
transition is queued, and `VULKAN_Submit` records every queued transition into a small preamble command buffer that goes
into the same `vkQueueSubmit`, ahead of the submitted buffer. Queue order then initialises a texture before any buffer
that uses it, whichever thread created or used it and in whichever order buffers were acquired; a cancelled buffer takes
nothing. The preamble ends a command buffer at submit time, never mid-frame. The edit works on exact text of the pinned
source, is guarded by a hash of the whole file, and **panics the build if either changed** (a different SDL needs a new
review). `GK_GetVulkanQueueSubmits()` counts SDL's queue submits and `GK_GetVulkanPendingInitialTransitions()` the
textures still waiting; `tests/drawer.zig` shows 24 creates of mixed kinds cost zero submits, the first submit costs one,
and creation after acquire, cancel and out-of-order submit all keep their data. Reason, behaviour and limits (a texture
sampled by one buffer while another, not yet submitted buffer on another thread writes it first is not ordered; Vulkan
only; untested on Mali) are in `host/third_party/sdl-vulkan/README.md`. The patch is defence in depth next to the
compose-window rule, not a replacement for it: a texture created mid-frame is still a wasted allocation spike.

### Pipeline cache

SDL 3.4.20's Vulkan backend creates every graphics and compute pipeline with `VK_NULL_HANDLE` as the pipeline cache and
has no property or API to supply one, so a driver recompiles all of them on every launch (resss04 measured about a minute
of CPU in the Mali-G57 `mali-compiler` thread). The [SDL Vulkan patch](#sdl-vulkan-patch) gives the renderer one
`VkPipelineCache`, created right after the logical device, used for every `vkCreateGraphicsPipelines` and
`vkCreateComputePipelines`, destroyed with the device. Four exports reach it: `GK_SetVulkanPipelineCacheSeed(data, size, driver_version)`
(the previous run's driver bytes, set before `SDL_CreateGPUDevice`), `GK_GetVulkanPipelineCacheLoadedBytes(device)` (the seed size
the cache was created with, 0 when none or rejected) and `GK_GetVulkanPipelineCacheData(device, out, size, driver_version)`
(`vkGetPipelineCacheData`), and `GK_GetVulkanPipelinesCreated(device)` (an atomic count of the pipelines created, for the warm rule below). The patch checks the blob's header (`VkPipelineCacheHeaderVersionOne`: length, version 1, vendor
id, device id, `pipelineCacheUUID`, and the seed's `driverVersion`) against the physical device and drops a mismatch, so a blob from another GPU or driver
is never handed to Vulkan; if `vkCreatePipelineCache` fails the renderer runs uncached as before. File handling stays in
the host (`src/gpu/pipeline_cache.zig`), so no path lives in SDL.

- **Where.** `pipeline-cache.bin` in the app's cache directory. Desktop: `SDL_GetPrefPath(config.org, app name)`, the platform
  data directory next to crash reports and saves. Android: `Context.getCodeCacheDir()` (`src/code_cache_android.zig`, raw JNI
  like `power_android.zig`), which Android neither backs up nor keeps across an app update. The host app passes it as
  `Device.Options.pipeline_cache_dir` with the app version as `pipeline_cache_build`; `Device.init()` (tools, tests) has no cache.
- **File.** The driver's bytes sit in a GabKit envelope (magic, version, payload length, `driverVersion`, XXH64 digest, build
  identity), [formats/pipeline-cache.md](formats/pipeline-cache.md). It is verified before the driver sees a byte, because
  Vulkan requires `initialDataSize` to equal what the driver returned: a truncated, padded, torn or foreign file is ignored
  (the driver's own 32-byte header says nothing about the rest). A file from another build is deleted (the build identity is the executable's GNU build id
  plus `Config.app_version`), so the cache is rebuilt after each build or update and never grows across builds. At startup the
  host also deletes `pipeline-cache.bin.*.tmp` files an interrupted save left behind. If the cache directory is unavailable the
  host logs one line and runs uncached.
- **Load.** Before the device exists the file is read (payload cap 32 MB, inclusive on load and save) and the envelope
  verified; the patch then also checks vendor id, device id, `pipelineCacheUUID` and `driverVersion` against the GPU. Any
  mismatch is ignored with one log line and never fails startup.
- **Save.** Three triggers, one writer. (1) **Warm:** once per frame, after the game's frame call, `Device.tickPipelineCache()` reads the
  patch's pipeline counter (one atomic load) and compares it to the last frame. When it has not moved for `pipeline_cache.warm_frames`
  (120, about 2 s at 60 Hz) frames and differs from the value at the last request, it wakes the `gk-pcache` worker thread, which
  does the save; the frame thread does nothing else (no write, no fsync, no allocation after the first request starts the worker, which has a 1 MiB stack).
  A save that is still running postpones the next request to the frame after it. After that the rule stays quiet until a new
  pipeline appears and the counter settles for 120 frames again, so a session saves once after load, then once more after each
  new scene's pipelines. 120 frames is long enough for a scene change to finish its compiles, and short enough that an app
  killed in the foreground keeps what it compiled. A save that comes too early costs one extra write, never a wrong file. (2)
  `Device.savePipelineCache()` on background (`DID_ENTER_BACKGROUND`, the last chance on Android), after the game's own
  `.background` handler, and (3) at quit under a 5 s watchdog grace (the watchdog is already suspended in the background). Both
  run on the main thread and wait for a warm save that is running (one mutex), then write if the cache grew. `Device.deinit` joins
  the worker before the device is destroyed, so no `vkGetPipelineCacheData` races the destruction.
  Every save skips the write when the size equals the last load or save: change detection is by size only (pipelines the loaded
  cache already held bump the counter but not the size, so the first warm save after a load usually writes nothing). It writes
  through `gk_io.files.writeAtomic` (temporary file, fsync, rename, directory sync), so a kill during the write leaves the
  previous file whole. A failure, or `VK_INCOMPLETE` because the driver grew the cache between the size query and the read, is
  logged and ignored. The Vulkan spec
  makes a pipeline cache internally synchronized and lists no host-synchronization requirement for `vkGetPipelineCacheData`, so
  reading it on the worker while the frame thread creates pipelines is legal.
  Prior art: Godot saves on a worker after the cache grew by 3 MB (too coarse for this device's 0.2 to 1.4 MB caches); Unreal
  saves after N new PSOs plus a debounce; Roblox saves at a steady state with a temporary file and rename; Unity leaves the timing
  to the app; Android gives `onStop` as the last reliable hook. GabKit takes the worker, the debounce, the atomic file and the
  final flush at quit.
- **Off.** Metal (no patch exports are linked there), a headless video driver (`offscreen`, `dummy`: tests, tools, scripted
  runs, so a run never depends on an earlier one) and `Device.init()`.
- **Evidence.** One log line each, `loaded N bytes` or `ignored ...` at startup and `saved N bytes in T ms`, as `gk pipeline cache: ...`; `gk-ctl get gpu` answers `{"pipeline_cache":{"enabled","loaded_bytes","saved_bytes","saves"}}`.
  `loaded_bytes` 0 on a run that had a file means the driver or GPU changed.
- **Tests.** `src/gpu/pipeline_cache.zig` (the warm rule as a pure function, `saveLocked` against a fake driver: write, skip, growth,
  incomplete read, no temporary file left, a half-written temporary removed beside a readable old file; envelope round trip; truncated, padded, torn, wrong-version and other-build files;
  the inclusive cap; atomic replace) and `tests/drawer.zig` ("the pipeline cache is saved, loaded by the next device, and a
  foreign or other-driver file is ignored") on a real Vulkan device: the first run saves, the next device on the same GPU loads
  the same byte count (a failure if that GPU cannot be created again; the test only skips on a driver such as lavapipe that
  keeps nothing in the cache), then a file with only another `driverVersion`, another GPU's header and a non-header blob load 0
  bytes. Files that are torn, flipped or from another build are rejected before any device exists and are covered by the unit
  tests. An offscreen process stops seeing the hardware GPU after about a dozen Vulkan instances, so the device test keeps to
  five devices and checks the hit second. `zig build test-pipeline-cache` runs them.

### GPU pass timing

SDL 3.4.20's GPU API has no timestamp queries, so the [SDL Vulkan patch](#sdl-vulkan-patch) adds them (GKIT-93): the profiler's
`GPU~` is a fence time (submit to signal, queueing and presentation included), while this answers "what costs GPU time per frame",
pass by pass, like a CPU profile. It is written for a phone (Mali, Vulkan) and verified on desktop Vulkan only; on a device it is unverified. `gk-ctl gpu`
(`get gpu`) answers a list of the frame's GPU passes, slowest first, with a median and a p90 over the last 120 frames. A real reply of a desktop run
(`crowd-demo --fog --ao --bench --gpu-passes`, RTX 3060, uncapped, the `pipeline_cache` member left out; taken when the four AO passes shared one `ao` label, which now are `ao_depth`, `ao_horizon`, `ao_blur_x`, `ao_blur_y` and `ao_up`; `busy` 0.74 means the GPU was busy for that share of each frame interval):

```json
{"gpu_timing":{"enabled":true,"state":"on","reason":"","scene_split":false,"frames":120,"window":120,"lost":0,"dropped_passes":0,"period_ns":1.0000,"valid_bits":64,"frame_ms":{"median":1.194,"p90":1.283},"passes_ms":{"median":1.194,"p90":1.283},"gap_ms":{"median":0.000,"p90":0.001},"interval_ms":1.617,"busy":0.738},
"passes":[
  {"label":"scene3d","median_ms":0.461,"p90_ms":0.499,"count":1.00,"frames":120},
  {"label":"ao","median_ms":0.268,"p90_ms":0.291,"count":4.00,"frames":120},
  {"label":"shadow","median_ms":0.207,"p90_ms":0.223,"count":1.00,"frames":120},
  {"label":"fog_inject","median_ms":0.100,"p90_ms":0.103,"count":1.00,"frames":120},
  {"label":"bloom","median_ms":0.038,"p90_ms":0.041,"count":5.00,"frames":120},
  {"label":"ui","median_ms":0.035,"p90_ms":0.038,"count":1.00,"frames":120},
  {"label":"upload","median_ms":0.030,"p90_ms":0.032,"count":1.00,"frames":120},
  {"label":"resolve","median_ms":0.030,"p90_ms":0.032,"count":1.00,"frames":120},
  {"label":"fog_integrate","median_ms":0.025,"p90_ms":0.025,"count":1.00,"frames":120}]
}
```


- **Mechanism.** The patch keeps one `VkQueryPool` of timestamp queries per host frame slot (`gpu_timing.slots` = 3, the drawer's frame slots, 130 queries
  each). `GK_GpuTimingBegin(cmd, slot)` attaches a slot to the frame's command buffer right after it is acquired: it resets the
  slot's queries with `vkCmdResetQueryPool` (core Vulkan 1.0, recorded in the buffer outside any pass, so a Mali on 1.1 needs no host
  reset) and writes the first timestamp; it refuses (false) while another command buffer is recording into or submitting that slot, and a cancelled
  frame frees its slot (`VULKAN_Cancel`, before anything there can fail). `GK_GpuTimingAbandon(device, slot)` frees the slot of a frame whose fenced submit failed (the
  drawer calls it); `GK_GpuTimingInit` again also clears every slot. What stays: after a device loss the timing is `failed` and off until the next device,
  and a submit that fails inside SDL without the drawer seeing it (a frame without a swapchain image is never timed, so it does not count) can refuse its slot until a re-attach. From then on SDL's own `BeginRenderPass`, `BeginComputePass` and `BeginCopyPass` write a
  bottom-of-pipe timestamp before the pass (ahead of SDL's layout barriers) and its `End` counterpart writes one after it (after the
  transitions), so every pass of that buffer is bracketed without the drawer listing them; `VULKAN_Submit` writes the last one. Nothing is
  written inside a render pass. `GK_GpuTimingLabel(cmd, id)` names the passes begun from then on (the drawer and the 3D renderer
  call `gpu_timing.scope(cmd, .shadow)` around theirs; an unlabelled pass is named by its kind, `render`, `compute` or `copy`).
  `GK_GpuTimingRead(device, slot, ...)` returns a submitted slot's durations in nanoseconds
  (`vkGetQueryPoolResults` with availability, no wait, converted with `timestampPeriod` and masked to the queue family's
  `timestampValidBits`). Only the command buffer the drawer submits for the frame is timed: uploads, the 3D mesh load and other
  command buffers are not, and a blit (not a pass) lands in the gap. `Device.Options.gpu_timing` creates the pools, and `Drawer.Options.gpu_timing` makes one drawer follow its frames: the slots and the statistics are process-wide, so only the drawer that presents the game's frames sets it (the engine's does; a tool panel's drawer, an offscreen `render` and every other drawer leave it off, and a game on `host.app` callbacks sets it on its own). At init the
  host checks the queue family's `timestampValidBits` (the real test: `timestampComputeAndGraphics` is not required) and the period, and on any failure logs one line
  (`gk gpu timing: off: <reason>`) and stays off (`get gpu` shows `state` `unsupported` and the `reason`).
- **Reading results never stalls.** The drawer reads a slot only after that frame's fence has signalled (the non-blocking
  `SDL_QueryGPUFence` at the start of each present, or the slot-reuse wait it already does), so the results are there; a slot whose
  results are missing after its fence signalled is skipped and counted in `lost` (a frame that was cancelled or failed before it was submitted is never read, so it is not counted). A Vulkan error reading them (device loss)
  turns the timing off (`state` `failed`) until the next device.
- **Fixed capacity.** A frame has 63 passes plus one shared pair labelled `other`: `other` is a span, not a sum: it runs from the start of the first pass past the cap to the end of the frame, so it also holds any work between those passes; the
  frame still totals correctly, `dropped_passes` counts them and the host logs a warning once. The rolling statistics
  (`gpu_timing.Store`) hold 120 frames per label in fixed arrays: no allocation in the frame or in a read.
- **How to read the list.** Each row is one label: `median_ms` and `p90_ms` are over the frames that had it, of that label's summed
  time in the frame; `count` is how many passes of it the frame has (a bloom chain is several); `frames` is in how many of the window's frames it
  ran (a shadow pass that refreshes every few frames shows fewer). `gpu_timing.frame_ms` is the span from the frame buffer's first to its last
  timestamp; `passes_ms` is the sum of the passes in it; `gap_ms` is the difference: work outside any pass (a blit) and any time the queue sat idle between passes (SDL's own barriers sit inside a pass's pair). Because every timestamp waits for the earlier work (bottom of pipe), the first
  one also absorbs the previous frame when the GPU is behind. On a presenting frame the first colour pass and `frame_ms` also include the swapchain acquire
  wait (the pass waits at the colour-attachment-output stage for the image), so quote offscreen or vsync-off numbers for a pass's cost. `interval_ms` is the
  median start-to-start time of consecutive timed frames (every frame the drawer renders has a sequence number, and an interval is taken only between two
  consecutive ones: a frame that was not collected, was read late or fell in a switch off and on never stretches it) and `busy` is `frame_ms` over it: with a frame cap or vsync, a `busy` well under about 0.5 means the GPU
  sat idle most of the time and may have downclocked, so every row is inflated (an RTX measured at 210 MHz under a 60 Hz cap read about 8.5 times high): quote
  uncapped runs (`gk-ctl profile gpu-sync-on` or `uncap-on` presents uncapped and `clock` shows the NVIDIA clock, or the phone GPU's devfreq clock when an app may read it: [dev-loop.md](dev-loop.md) "Measuring GPU time"). The labels:

  | Label | Pass |
  |---|---|
  | `upload` | the frame's copy pass: vertices, paints, instances, atlas pages, deferred textures, 3D buffers |
  | `ui`, `offscreen`, `world`, `light2d` | the 2D passes: the primary target (UI and sprites), an offscreen target, the post chain's world target, the 2D light target |
  | `resolve`, `bloom`, `dof`, `post_fx`, `upscale`, `frame_fx` | the post composite (grade, tonemap), the built-in bloom and depth of field, game post effects, the scaling pass before the `final` effects, the frame stage |
  | `scene3d`, `shadow`, `occlusion` | a 3D scene's main pass; the shadow atlas; the top-down occlusion map |
  | `ao_depth`, `ao_view`, `ao_horizon`, `ao_blur_x`, `ao_blur_y`, `ao_up` | the ambient occlusion's depth prepass, view depths, horizon search, blur along x, blur along y and upsample (one label each, so a phone shows the split) |
  | `fog_inject`, `fog_integrate` | the volumetric fog's two compute passes |
  | `scene_fx` | environment effects drawn after a scene's main pass (ground fog, rain, water): one label for all of them |
  | `fog_shape` | the `MOTION` ground fog's bake (GKIT-102): its shape and lighting drawn once per frame into a world-space target, inside the span of `scene_fx` |
  | `field_upload`, `field_sim` | the interaction field's step (`Field3d`, read by the ground fog): the crowd's copy pass, and one simulation pass per substep (1 to 4, more when frames are slow) with the crowd's discs drawn inside it. Before GKIT-102 these showed as `render` and `copy` |
  | `render`, `compute`, `copy`, `other` | a pass nobody labelled, by kind; passes past the per-frame cap |

- **Tilers: pass granularity only.** A tile-based GPU (Mali, Adreno, Apple) runs all draws of a render pass together per tile, vertex
  work of the whole pass first and fragment work after, so a timestamp between two draws inside one pass measures nothing useful, and
  the patch writes none. The unit is the whole render, compute or copy pass. On a tiler an overlapping pass pair (the vertex work of one
  pass running under the fragment work of the one before) is charged to whichever timestamp sees it, so read the list as a ranking and the
  total as exact, not each row to the microsecond.
- **Split mode (approximate).** `gk-ctl profile gpu-passes-split-on` makes a 3D scene's main pass end and restart between its opaque draws and its
  blended draws (billboards sort with the blended ones), so they get the labels `scene3d_opaque` and `scene3d_blended` instead of
  `scene3d`. The ground fog and other scene effects are already passes of their own (`scene_fx`). The split stores the colour and depth
  targets after the first pass and loads them in the second, which on a tiler is real bandwidth and a restart: the frame is slower and the two
  numbers are approximate. It exists to find which half of a scene is the cost; switch it off for any number you quote.
- **When it is on.** The timestamp pools exist when the profiler is compiled in (`-Dprofiler`, on in Debug) and the video driver is
  not headless: the same gate as the other GPU measurements, because the list belongs to the profiler (its overlay shows the slowest
  four, `GPU scene3d 8.60 MS`). It costs 130 query resets and about two timestamp writes per pass per frame. A release build for a
  phone measures with `-Dprofiler=true`. At run time `gk-ctl profile gpu-passes-off` and `gpu-passes-on` (`gpu_timing.enabled`)
  stop and resume recording; `profile` shows `gpu_passes` and `gpu_passes_split`. Off for good: Metal (iOS, macOS: the patch is not linked and the code
  is dead at compile time), a headless video driver (`offscreen`, `dummy`; tests that want it pass `.gpu_timing = true`) and a GPU
  that cannot take timestamps.
- **`gk-ctl gpu` / `get gpu`.** `{"pipeline_cache":{...},"gpu_timing":{"enabled","state","reason","scene_split","frames","window","lost","dropped_passes","period_ns","valid_bits","frame_ms":{"median","p90"},"passes_ms":{...},"gap_ms":{...},"interval_ms","busy"},"passes":[{"label","median_ms","p90_ms","count","frames"},...],"present":{"mode","uncapped","uncap_enabled","measuring","active"},"clock":{"source","state","mhz","max_mhz",...}}`,
  `passes` slowest first. For a phone, `gk-ctl --adb PACKAGE gpu`; in a game `host.gpu.gpu_timing.stats()` gives the same numbers (`row`,
  `ranked`, `frameSummary`).
- **Desktop sample.** `zig build crowd-demo -- --fog --ao --bench --gpu-passes` (or `--ground-fog`) renders the scene headless with timing on and prints the `get gpu` reply.
- **Tests.** `src/gpu/gpu_timing.zig` (the rolling median and p90, label table, window, saturation, JSON) and
  `tests/gpu_timing.zig` on a real Vulkan device (`zig build test-gpu-timing`): a lit, shadowed, fogged 3D scene under 2D quads is rendered
  for 46 frames, and every labelled pass is present and positive, the passes of every frame add up to no more than its span, nothing allocates once warm,
  the switch stops recording (and leaves no command buffer marked), the split mode renames the two halves and changes no pixel, a second drawer on the
  device leaves the slots and the statistics alone, and a 90-pass frame folds into `other`. The step also runs the live-control test, which drives the `gpu_passes_*` actions.

### Soft masks

A UI layer's `mask_table` (`display.list.mask_table`, next to `paint_table`) carries the masks of
[Soft masks](ui-stack.md#soft-masks). Each frame the drawer resolves every entry to a `softmask.Level` (the inverse of its
paint slot's current pose composed with the emit affine, four knots per axis, flags for invert, textured and array) and
appends it to a frame-level table, so a moving mask changes only its pose and the cached vertices stay. A command's two mask
references go into the run (`batch.Run.mask`); a mask change breaks the run.

Masked runs use `Set.masked` pipelines with shaders `sprite-mask.frag`, `sprite-mask-array.frag` and `glyph-mask.frag`
(shared code in `shaders/mask.glsl`; no vertex shader change, the fragment uses `gl_FragCoord`). They bind five samplers (the
sprite, then a 2D and an array sampler per mask level, with 1x1 white dummies for unused ones) and a fragment uniform block at set 3. A mask texture is
sampled with the linear sampler, at layer 0 of an array texture (a mask must be a plain texture or sit on layer 0). A UI node's material draws under a mask through its own masked variant ([Materials on UI nodes](#materials-on-ui-nodes)). The mask pipelines and the dummy array texture are built lazily, at the first frame boundary (the top of `render`, `present` or `warm`) whose frame has a masked UI layer, never mid-frame; a game without masks pays for neither. A game with masks calls `Drawer.prepareMasks()` at a loading screen (a frame boundary, outside `Game.frame`; it fails with `error.MasksPreparedWhileComposing` inside the compose window) so the first masked frame does not compile pipelines on a phone. A run without a mask
takes the old pipelines and bytes, so unmasked frames, shots and draw digests are unchanged. The frame digest includes mask data only for masked runs. **A host must forward `list.mask_table`** with `list.commands` (`UiLayer.mask_table`, or `Frame.ui_mask_table` in the flat form): the emitter always gives masked commands their references, and a missing table fails the frame with `error.BadMaskRef`. Hits are never alpha-tested.
After editing `shaders/*.frag` (or `shaders/env3d/*`, the optional `gk_env3d` module's, with their own `shaders/env3d/SHA256SUMS`), run `zig build shaders -Dregenerate-shaders=true` and commit the spv, msl and `SHA256SUMS`.

**Optional modules of the host package.** The host package also exports `gk_env3d` ([Environment module hooks](3d.md#environment-module-hooks)): the interaction field and the ground fog, and `gk_impostor` ([impostors.md](impostors.md)): far-away enemies as pre-rendered cards. Each is built only for a game that imports it. The renderer reaches it through `gpu.hooks3d` (a scene's `effects`, `Drawer.prepareSceneEffect`) and never imports it; a game adds `exe.root_module.addImport("gk_env3d", dep.module("gk_env3d"))` beside `gk_host`.

### Sharp sprites

Pixel art drawn at its own resolution has two bad choices once it is scaled by a fraction. `point` gives each art pixel
a whole number of screen pixels, so at 2.5x the columns come out two and three pixels wide in turn, and the art
shimmers when it moves. `linear` blends every pixel into its neighbours and looks blurry. `Filter.sharp` keeps each art
pixel flat and even and smooths only about one screen pixel at each pixel edge:

```zig
const hero: gpu.Sprite = .{
    .texture = atlas,
    .src = .{ .x = 0, .y = 0, .w = 16, .h = 16 },
    .dst = .{ .x = x, .y = y, .w = 16 * 2.5, .h = 16 * 2.5 },
    .tint = white,
    .filter = .sharp,
};
```

`SpriteLayer.filter` and `UiLayer.filters` take it too. The default stays `Options.linear`, so a game opts in per sprite,
layer or UI command.

Call `Drawer.enableSharp()` once at boot or on a loading screen, as with `enableMaterials`. It builds the pipelines
(see Cost below) in every target format the drawer has and in every one it creates later. A game that never calls it
pays nothing, and drawing a `.sharp` sprite, sprite layer or UI command then fails the frame with
`error.SharpNotEnabled`. Calling it inside `Game.frame` fails with `error.SharpEnabledWhileComposing`. A texture's own filter in an asset pack is still only nearest or linear, and games choose `sharp`
when they draw.

How it works: the fragment shader moves the sampling position inside each art pixel so that most of the pixel reads
its own centre, and a band one screen pixel wide around each pixel edge reads between two centres. The maths is the one
of the pixel-art upscale (`post.zig`, `reference.sharpBilinear`), applied to each texture axis. The size of the band
comes from the screen-space derivatives of the texture position, so scaling, rotation and flipping all work, and a sprite
that moves by fractions of a pixel keeps its look. At 1x on whole pixels the result equals `point`.

- **Below 1x.** When an art pixel covers less than a screen pixel there is nothing to keep flat, and `sharp` is plain
  bilinear, the same as `linear`. A texture with mips picks its level the way `linear` does, so shrinking is
  no noisier than with `linear`. The pixel tests compare `sharp` with `linear` at 0.37x, 0.5x, 0.8x and 1x.
- **Atlases.** The sampling position stays between the centres of the first and last texel the sprite's source
  rectangle touches, so a sprite never shows the region next to it in the atlas, whatever the scale, rotation or flip.
  A source rectangle with fractional edges reads the texels it touches, and one smaller than a texel reads its one texel. A test draws each quarter of a
  four-colour texture on its own, as a 2D texture and as an array page, and every pixel keeps its quarter's colour.
  The outer edge of the sprite is not smoothed (the quad edge is a hard pixel edge, as with `point`). Texels outside
  the sprite's rectangle are never read, so the art needs no padding for `sharp`. Mips still mix regions at their
  coarser levels, as they do for `linear`.
- **Edges and alpha.** Colour and coverage blend together like `linear`. Use premultiplied textures (or let the
  colour of transparent texels match their neighbours) to avoid dark fringes.
- **Cost.** `point` and `linear` keep their own shaders and pipelines, so they draw the same pixels at the same cost
  as before. A `sharp` fragment adds the screen-space derivatives, a handful of arithmetic and the texture size query,
  and reads the texture once with explicit gradients. It adds six pipelines per target format when `enableSharp` runs:
  four for world sprites (a plain or an array texture, each in the premultiplied and in the straight blend) and two for
  sprite layers. Nothing allocates per frame. On a Mali-G57, 500 sprites at 2.5x cost the same with all three filters (6.2 to 6.5 ms of GPU time).

Where it applies. `sharp` needs a vertex stage that carries the sprite's bounds, so some paths draw `point` instead.
This is a documented fallback, not an error, and it keeps the art crisp at whole-number scales. With a texture that has
mips the fallback keeps the mips. `point` can shimmer when the art is drawn smaller than its size, so pick `.linear`
for a path that falls back and is drawn below 1x.

| Path | `.sharp` draws |
|---|---|
| World sprite, `straight_alpha`, `premultiplied_alpha`, `additive`, `additive_premultiplied`; plain or array texture; tint, flash, flip, rotation, `snap` | sharp |
| `SpriteLayer` (instanced), the same blends | sharp |
| UI quads and nine-slices through `UiLayer.filters`, or a node's `filter` | sharp, when not under a soft mask |
| A UI node's `filter = .sharp` before `Drawer.enableSharp` | `point`, logged once ([UI node fill, filter and tile](#ui-node-fill-filter-and-tile)) |
| A UI tile (`Node.tile`) | `point` |
| A sprite or layer with a material (`Sprite.material`, `SpriteLayer.material`) | `point` |
| A tiled sprite (`Sprite.tile`, [below](#tiled-sprites)) | `point` |
| A UI command under a soft mask | `point` |
| `ParticleLayer` and UI particles | `point` |
| `replace`, `reverse_subtract` and the channel blends | `point` |
| `scene3d.Billboard.filter` (3D billboards) | `point` |

`zig build sharp-demo` draws the same pixel art with `point`, `linear` and `sharp` side by side at 2.5x
(`--scale S` for another, `--out DIR` for the folder, default `artifacts/sharp`), and `zig build test-sharp` runs the
reference maths and the pixel tests against a CPU model of the shader at 1x, 2x, 2.5x and 3.3x.

### 2D shapes

`gpu.World.shape` draws a circle, ring, arc, line, capsule, ellipse or rounded rectangle from one quad and one fragment shader
(`shaders/shape.frag`), with no texture and no atlas. It is for the shapes a game used to bake into an atlas or build from
sprites: ground shadows, range rings, health bars, progress arcs, lasers, panels. Call `Drawer.enableShapes()` once at boot or
on a loading screen, like `enableSharp`. Without it a frame that holds a shape fails with `error.ShapesNotEnabled`, and calling
it inside `Game.frame` fails with `error.ShapesEnabledWhileComposing`.

```zig
try f.world(.{ .shape = .disc(at, 20, red) });
try f.world(.{ .shape = .ring(at, 40, 3, gold) }); // outer radius; the stroke goes inward
try f.world(.{ .shape = .arc(at, 40, 4, start, sweep, gold) });
try f.world(.{ .shape = .line(a, b, 2, white) }); // also .capsule(a, b, radius, c) and .ellipse(at, rx, ry, c)
var card: gpu.Shape = .rect(r, 8, top);
card.gradient = .{ .vertical = bottom }; // or .horizontal, or .radial
try f.world(.{ .shape = card });
```

The other fields of `gpu.Shape`: `stroke` (a band inside the edge: an outline of a rectangle, ellipse or capsule), `corner`,
`rotation` (rectangles and ellipses), `dash = .{ .on, .off, .shift }` (lines, capsules and rings; the gap adjusts so whole
dashes fit, and `shift` slides them; dots are a line with `round_caps` and `on = 0`, and a dash with no length and flat ends
draws solid), `round_caps` (lines and arcs), `additive`, and `pixel`. A `stroke` as wide as the half size of a disc, line,
rectangle or ellipse fills it. Linear gradients do not apply to
arcs. A line, a capsule and a rectangle share one distance field, so a capsule with a `stroke` is an outline. Positions and
sizes are in the units of `Sprite.dst`, and the colour is straight alpha like a sprite's `tint`.

**Edges.** By default the edge is smooth: the shader measures the distance to the edge and covers one pixel of the target, so
it is anti-aliased by exactly one pixel at any scale. `pixel` is the size of one art pixel in target pixels (2.5 for a game at
2.5x). With it the shape is drawn as blocks: every pixel is snapped to the centre of its art pixel and covered fully or not at
all, and the shape's centre moves to the middle of an art pixel, so a moving shape steps from block to block. The grid is the
target's own, anchored at its top left corner. A rotated line, arc, rectangle or ellipse in pixel mode is drawn on its
bounding box, which shades more pixels than the shape needs.

**Cost.** A shape is one quad (320 bytes of vertices) and one run with its neighbours: shapes in a row share a draw, and each
switch between sprites and shapes starts another. The shader reads no texture. A smooth arc draws only the box of its wedge,
and a large thin ring still shades its empty middle. A frame of shapes allocates nothing once warm. The pipeline is built per
target format, like the sharp pipelines.

**Verifying.** `zig build test-drawer` runs `tests/shape2d.zig`: every kind against a CPU reference (exact distances, polar
angles for arcs, 16 x 16 samples for ellipses), the pixel look, one quad each, the opt-in and zero allocation.
`zig build world2d-demo` renders every shape smooth and pixel at 1x and 2.5x at 720 x 1600 and 1080 x 1920 into
`artifacts/world2d/`; `--check` asserts the pixels. Scenes live in `tools/world2d/`, one file per feature. The Metal shader is
generated by `scripts/shaders.sh` from the same source and has not been run.

**Migration (for the 0.2.0 notes).** `gpu.World` has a new variant `shape`. An exhaustive `switch` over `gpu.World` without an
`else` stops compiling: add a `.shape` prong, or an `else`. Drawing a shape needs `Drawer.enableShapes()` once at boot, otherwise
the frame fails with `error.ShapesNotEnabled`. Find call sites with
`grep -rn 'gpu\.World\|\.solid =>' --include=*.zig . | grep -v zig-pkg`.

### Beams, lightning and polylines

`gpu.Beam`, `gpu.Bolt`, `gpu.AimLine` and `gpu.Polyline` (`src/gpu/beam2d.zig`) are helpers, not a new `gpu.World` variant. Each
one fills a slice you give it with ordinary `gpu.Shape`s, and you put those in the world list. Nothing is stored between
frames, nothing allocates, and an exhaustive `switch` over `gpu.World` keeps compiling. `enableShapes()` is needed, as for any shape.
Each type has a `max_shapes` constant, and `emit` expects a slice that long. A shorter one is a mistake: debug builds fail an assertion, and release builds keep the first shapes that fit. The glow is written before the core, so a short slice loses the core.

```zig
var buf: [gpu.Bolt.max_shapes]gpu.Shape = undefined; // the biggest of the four
// A glowing beam: a core with round ends over a soft additive glow. `glow_scale` is the glow's width over the core's.
const beam: gpu.Beam = .{ .from = a, .to = b, .width = 4, .core = white, .glow = orange, .time = now,
    .scroll = .{ .color = white, .on = 6, .off = 10, .speed = 40 } }; // pulses run from a to b; leave `scroll` out for none
for (beam.emit(&buf)) |s| try f.world(.{ .shape = s });
// Lightning. The shape follows from `seed` and `time` alone: the same inputs give the same bolt on every frame and every replay.
const bolt: gpu.Bolt = .{ .from = a, .to = b, .width = 3, .core = white, .glow = blue, .seed = entity_id, .time = now, .rate = 20 };
for (bolt.emit(&buf)) |s| try f.world(.{ .shape = s });
// An aim line: dashes that march toward the target, and a ring around it.
const aim: gpu.AimLine = .{ .from = a, .to = b, .width = 3, .color = red, .on = 8, .off = 8, .speed = 26, .time = now,
    .start_gap = 12, .end_gap = 22, .target_radius = 16 };
// A polyline through points, with joins, a width taper and a colour change along it.
const path: gpu.Polyline = .{ .points = pts, .width = 8, .width_end = 2, .color = green, .color_end = blue, .join = .miter, .round_caps = false };
```

**Beam.** Three kinds of shape. The glow is two additive bands that fade out toward their outer edges (the strength is a tent
across the width, with the glow colour's alpha as the peak), plus a dimmer soft disc just past each end that rounds the glow off (`glow_caps = false` turns them off).
`scroll` adds dashes in a band 1.8 times the core's width, running with `time`. A beam is at most 6 shapes. With `pixel` set the
glow is one flat band at half strength and the end discs are left out.

**Bolt.** Recursive midpoint displacement: the middle of the line is pushed to the side, then the middle of each half, with half
the push each round (`detail` rounds, 1 to 5, so up to 32 segments). Every push is a hash of `seed`, the time step
(`floor(time * rate)`) and the point index. There is no random generator and no state, so a still frame and a replay show the
same bolt, and the shape holds for `1 / rate` seconds between changes (`rate = 0` holds one shape). Points never move along the
line, so a bolt never doubles back, and none is farther from the straight line than twice `jitter` times the length. `taper` is
the width at `to` over the width at `from`. `Bolt.points` gives the points, for sparks or a hit mark at the end. Give each
bolt its own `seed` (an entity id) so two bolts in one frame differ. A bolt is at most `Bolt.max_shapes` (129) shapes; a time before zero gives bolts of its own, and a NaN or huge time is held to a step limit; the
default `detail = 3` is about 33.

**AimLine.** A dashed line (or dots with `dots = true`) whose dashes slide by `time * speed`, so the game owns the clock and the
line is the same on a replay. The gap adjusts so whole dashes fit (see `Dash`), so the dashes stretch a little while the line's length changes.
`start_gap` and `end_gap` keep the line off the shooter and the target. The ring's dashes slide with the line's.

**Polyline.** One shape per segment, plus a disc at each round corner or cap, at most `Polyline.max_points` = 64 points (`Polyline.max_shapes` = 128).
Joins: `.round` (the default; with round caps it is a chain of capsules, one shape per segment), `.miter` (a sharp outer
corner, round when the turn is sharper than `miter_limit`, default 2 as in Godot's `Line2D`; zero, negative or NaN makes every corner round) and `.none` (the segments just
meet). Width and colour change along the length in whole steps per segment, so a taper needs enough points to look smooth.
The shapes are separate, so a translucent or additive polyline is brighter where they overlap at a corner. Use an opaque
colour for lines with corners. The beam and bolt glow is additive by design and its bands overlap only a little at a bend.

**Verifying.** `zig build test-drawer` runs the helper tests in `tests/shape2d.zig` (determinism, bounds, joins, caps, a pixel
check of the beam's glow, zero allocation). `zig build world2d-demo` renders the `beams` scene, smooth and pixel at 1x and 2.5x,
into `artifacts/world2d/beams-*.png`; `--check` asserts that every row drew.

### Tiled sprites

A world `Sprite` can repeat its texture over its `dst` and scroll it, so a game ships one small tile instead of a
pre-tiled picture. Set `Sprite.tile`:

```zig
const floor: gpu.Sprite = .{
    .texture = stone,                                   // its own texture, drawn whole
    .src = .{ .x = 0, .y = 0, .w = 32, .h = 32 },       // the whole texture
    .dst = .{ .x = 0, .y = 0, .w = 480, .h = 320 },
    .tint = white,
    .tile = .{ .repeat = .{ 480.0 / 64.0, 320.0 / 64.0 }, .scroll = .{ time * 0.1, 0 } },   // 64 pixel tiles, moving right
};
```

`repeat` is how many times `src` appears across `dst` on each axis. It is a count and not a tile size, so the game picks
the pixel size of one tile with `dst.w / repeat[0]`, which stays whole when the art is scaled by a whole number.
`scroll` is a number of tiles. The pattern moves right and down as it grows (also with a negative repeat count), it wraps, and only its fraction is used, so a
counter that runs for hours does not lose precision. `Tile{}` (repeat 1, scroll 0) is no tiling at all: the sprite
draws exactly as before, with the same samplers and pipelines.

Tiling is done by the texture sampler, which repeats instead of clamping, so it costs nothing in the fragment shader and
works with `point`, `linear`, mips, flips (a negative `src.w` or repeat count), tint, flash, rotation, shear and every
blend. The drawer has a repeating twin for each of its four sprite samplers. The trade-off is what the sampler can wrap:

- **A whole texture only.** The sampler wraps at the edge of the texture, not at the edge of a region, so `src` must be
  the whole texture (a mirrored source is fine). A tile inside an atlas fails the frame with `error.InvalidSpriteTile`.
  Wrapping inside a region would need a shader that cannot blend across the region's edge with `linear`, and a second set
  of pipelines for every blend, so it is left out. Give a tile texture its own texture, or its own array page.
- **No material.** A material's shader clamps to the region (see [Sprite materials](#sprite-materials)), so a tiled
  sprite with one is `error.InvalidSpriteTile` as well. A material that repeats its own second texture is
  `Material.cracks`.
- **`sharp` draws `point`.** The sharp shader clamps to the region too. Use `linear` for a tile drawn below 1x.
- **`linear` wraps.** At the tile's edge a linear filter blends in the texel on the opposite side, which is what a
  seamless tile needs.

`error.InvalidSpriteTile` is also returned for a repeat count or a scroll that is infinite or not a number. A repeat count
of zero is allowed: it shows one texel stretched, so a bar can grow from nothing. `zig build sprites-demo` draws a floor tile, repeated and scrolled
(`artifacts/sprites/tile.png`).

### UI node fill, filter and tile

A UI node can carry a `fill`, a `filter` and a `tile` (`docs/ui-stack.md`, "Fill, filter, tile and paint pivot"), and the drawer
draws them from the fields of the `Quad` and `NineSlice` commands. A filter is a `Sprite.filter`, and a tile uses the
repeating samplers and the repeating run of a tiled sprite ([above](#tiled-sprites)).

- **Filter.** `gpu.Filter` is `ui.schema.Filter`, so a node can name one. A command draws with the entry of
  `UiLayer.filters` when that is not null, else with the node's own `filter` (a node takes its nearest ancestor's when it
  has none), else with `Options.linear`. A change of filter splits the run, like a change of texture. `sharp` needs
  `Drawer.enableSharp`: a node that asks for it before that draws `point` and the drawer logs it once, so a bundle
  authored for sharp art still shows; an entry of `UiLayer.filters` that asks for it still fails the frame with
  `error.SharpNotEnabled`. `enableSharp` drops the cached UI geometry, so the nodes already drawn as `point` are drawn
  `sharp` from the next frame.
- **Tile.** The command's `src` is a window onto the whole texture that runs past it: its size is the repeat count and
  its origin the wrapped scroll. The drawer draws it as one piece with the repeating samplers, whatever the window, so a
  window of exactly one repeat is still a tile and a scroll through it patches the cached geometry in place. It needs the
  same things as a tiled sprite: a texture the node uses whole and no soft-mask shape. `point` and `linear` repeat, with
  the blend at the seam that `linear` gives a tiled sprite, and `sharp` draws `point`. A window with a value that is not
  finite fails the frame with `error.InvalidSpriteTile`.
- **Fill.** A filled command draws as `ui.fill.pieceCount` quads (`Batch.piece`): four per sprite and 36 per nine-slice
  for a radial fill, one and nine for a bar. The count does not depend on the amount, because the cached geometry
  patches a command in place only while its vertex count stays, so a moving amount is a patch and not a rebuild. The
  quads that a given amount does not need have no area. A radial piece is not a rectangle: it has its own corners and
  texels, cut from the cell, so an amount of 1 draws the cell exactly and a sweep samples the same texels as the
  unfilled sprite. A fill on a tile keeps the repeating sampler.

The checks are `zig build test-drawer` (the tests named for UI fill, tile and filter) and `zig build sprites-demo`, which
draws the picture (`artifacts/sprites/ui-nodes.png`).

### Instanced sprite layers

`Layer.sprites` draws a `SpriteLayer`: a `SpriteSheet` (the texture array from `Drawer.loadSpriteSheet`
plus its region table as a read-only storage buffer uploaded once) and a slice of 16-byte `SpriteInstance`
records. `loadSpriteSheet` is `loadSpriteSet` plus that upload and expects `set.regions` to be the 28-byte
`gk_anim.Region`. The CPU writes no vertices. `sprite-instanced.vert` has no vertex input. It reads the
region table and the slot's instance buffer from vertex storage slots 0 and 1, so one `6 * n` vertex draw
(`SDL_DrawGPUPrimitives`) renders a layer. The layer's constants (target-pixel origin and scale, inverse
texture size, tint, flash colour, snap, blend code, first instance, region count) go in one vertex uniform
pushed for that draw. The shader reproduces `SpriteSet.quad` followed by `Batch.quad` for the unrotated
case, including a flip and `snap` rounding, and feeds the unchanged `sprite-array.frag` or
`sprite-straight-array.frag` (blend code in `mode.x`, page in `mode.w`, flash in the flat `flash` output).
It adds two pipelines, premultiplied-over and straight-over, with no vertex input state.

A sprites layer becomes one run in the same list as the vertex runs, so it follows paint order and shares the
render pass and offscreen handling of its neighbours. A vertex run never merges into it, and after its draw the
encoder restores the view transform uniform and the paint buffer for later vertex runs. The blend must be
`straight_alpha`, `premultiplied_alpha`, `additive` or `additive_premultiplied`, the sheet texture must be an
array, and `origin` and `scale` must be finite. The drawer checks only these, in O(1). A region index past the
table clamps to its last entry in the shader. An empty `instances` slice draws nothing and is not an error.
`Stats.quads` counts instances, `Stats.draws` counts the layer's draw, and `Stats.instance_upload_bytes`
reports the instance transfer.

**Draw cost floor.** `Stats.draws` counts runs, and the batcher (`Batch.nextRun`) has already merged adjacent quads with
the same state (pipeline, texture, sampler, clip) into one run; `Drawer.encode` also skips a bind that repeats the
previous run's. What is left is one SDL draw per run, about 0.3 to 0.4 us each (SDL has no command replay). A frame of
alternating textures, such as the text stress scenes (a one-quad `sprite_point` run between about 270-index
`glyph_linear` runs), cannot merge further, so a merge or skip-unchanged pass in `encode` finds nothing to save; the
levers are fewer distinct states (atlas them) and fewer runs, not cheaper encoding of the same runs.

Each fenced frame slot owns one instance storage buffer and its staging buffer, grown to a power of two at
frame boundaries like the paint table. All sprites layers of a frame append to that buffer in order, and each
draw gets its base. `SpriteLayer.revision` works like `UiLayer.revision`: a slot keeps the leading sprites
layers it already holds with the same revision, slice pointer and length (at most `max_resident` = 8), and
stages and copies only the layers after the first mismatch, null revision or growth. Put static layers, such as
decor, before a per-frame crowd layer with a null revision, so the crowd alone uploads each frame. A slot
catches up the first time it meets a new revision, so a changed revision uploads once on each of the three
slots over three frames.
Mutating instances in place without a new revision can alternate old and new contents between frames, because
slots that already hold the revision keep their copy; Debug fingerprints resident instances and panics. Leave the revision null for data that
changes every frame, which stages `16 * n` bytes. Warm accepts a boot frame with sprites layers. Zero
allocation per frame holds once warm.

#### Writing instances in bulk

The drawer copies `SpriteLayer.instances` to the GPU as it is, so the CPU cost of a crowd is the loop that writes the
16-byte records. `gpu.writeSprites` (`host/src/gpu/sprites.zig`) writes them straight from the columns a game keeps
(`World` table `col()` slices, or plain arrays), one 16-byte store per sprite and no per-sprite call:

```zig
const n = gpu.writeSprites(instances, .{
    .x = table.col(.x), .y = table.col(.y), .scale = table.col(.scale),
    .region = table.col(.frame),
    .flags = std.mem.sliceAsBytes(table.col(.flip)), // a bool column: true is 1, which is SpriteInstance.flip_x
    .flash = table.col(.flash),
    .live = std.mem.sliceAsBytes(table.col(.alive)), // free Table slots hold defaults: skip them
}, .{ .order = sorted }); // optional: the rows in a y-sort or visibility order
layers[k] = .{ .sprites = .{ .sheet = sheet, .instances = instances[0..n] } };
```

- `SpriteColumns`: `x` and `y` are required and `x.len` is the row count. `scale`, `region`, `flags`, `flash` and `live`
  may be empty: an empty column repeats `SpriteWrite.defaults` (`scale` 1, the others 0) for every row, and an empty
  `live` keeps every row. `live` is a byte per row; a zero byte drops the row, and the rows after it close the gap.
- `SpriteWrite.order` writes rows in the given order (a gather: the columns are read at `order[j]`, and the output holds
  `order.len` sprites at most). `SpriteWrite.offset` is added to `x` and `y` (a drop shadow is the same columns with
  `.offset = .{ 0, 2 }` and `.defaults = .{ .region = shadow }`).
- `writeSpritesSplit(out, .{ .mask = dying, .out = other }, cols, opts)` writes the rows whose `mask` byte is non-zero to
  `other` and the rest to `out`, for a second layer with its own material; it returns `.{ .len, .split_len }`.
- The result equals the hand-written loop row by row (the same bits, in the same order). `out` must hold every row, live
  or not (`x.len`, or `order.len`): the loop stores each record before it knows whether to keep it.
- A column or output slice that is too short panics (`writeSprites: ...`) in every build mode, so a short `out` is never a
  heap overrun. An `order` entry past `x.len` is checked in Debug only and is memory unsafe in Release. An empty
  `SpriteSplit.mask` splits nothing: every row goes to `out`.
- The `horde` demo keeps its enemies in a row-per-enemy struct for the simulation, and `update` writes one render row
  (and its sort key) beside each entity as it changes, so `build` only calls the writer (three calls: shadows, bodies,
  dying). That costs about 61 instructions per entity in `update`, for 1.13x fewer instructions in `build` at 400 to
  1000 enemies and 3.03x fewer at 10,000 (user-space instruction counts; `build` + `update` together is about 15%
  higher at 400 to 1000 and 35% lower at 10,000). The writer pays off most when the columns already exist (written by
  the sim, or `Table.col()` slices); a game with a row-struct simulation that has no other reason to keep columns
  can write `SpriteInstance` directly in the loop it already runs.

For in-place command changes in the first layer, advance `UiLayer.revision` by one and pass
`Screen.collect().patched` or `Screen.collectPaint(true).patched` into `UiLayer.patched`. Leave the span
null when rebuilding the command list, changing shared textures or filters, or when the span no
longer covers the edits since the last submitted frame. A changed texture table or filter hash
forces a rebuild even when a span is supplied. The drawer re-prepares the commands in
the span and updates their vertex range when per-command quad counts, scissors and run bindings
remain compatible. Otherwise it prepares and uploads the whole first layer. Each fenced slot
accumulates pending vertex ranges until its next submission. The drawer keeps paint order and
caches the visible runs when a paint table stays stationary.

Call `Drawer.warm(.{})` during boot on the thread that submits frames, after creating the drawer
and before presenting. Pass a representative `WarmOptions.frame` with its drawable width and height
and the text snapshot you would submit for a normal frame. The default exercises one solid quad, a
paint-table entry, and a scratch atlas upload. Warm renders the primary passes into a retained
one-pixel target using the supplied dimensions for preparation and clipping. Supply
`WarmOptions.target` to render to an existing primary attachment and use its dimensions. Warm
renders every offscreen layer into its actual target. Targets passed through `.target` or
`.offscreen` may be overwritten according to the frame's clears and draws. Warm submits the frame
several times (four command buffers on Vulkan, five on Metal), so an offscreen layer without a
clear accumulates the boot draws that many times. Warm waits for in-flight frames and can also run
after presentation starts. With `window` set and no `width`/`height`, warm prepares and clips at the
window's drawable size.

Pass the claimed `WarmOptions.window` to initialize cached drawable metrics and warm the real
swapchain pipelines. The drawer caches pixel size on first use of a window and updates it from
`SDL_EVENT_WINDOW_PIXEL_SIZE_CHANGED`. If that event is disabled or a global SDL event filter is
installed, the drawer queries pixel sizes directly. That check runs at present time, so after
re-enabling the event or removing a filter, the first present can prepare at the previous size;
the next frame recovers. The cache holds one window: a drawer that alternates between windows
re-registers its watch on every switch and allocates. Presenting reads SDL's event filter, which
takes SDL's event-watch lock, so an event watch callback must never wait for the render thread. If the window is unavailable at boot, pass its
`WarmOptions.swapchain_format` when known. With both options omitted, warm reuses any existing
swapchain set. A swapchain with the RGBA8 offscreen format shares the offscreen pipelines. Warm binds
the sprite blend and straight-alpha pipelines for both texture types, plus the shared bitmap/SDF
glyph pipeline. The binds use compatible
attachments and require no draws. The real swapchain images still need their per-image framebuffer
cache. On Vulkan, start a zero-allocation window after one full cycle of swapchain images at
startup and after each swapchain recreation.

For a boot frame smaller than the peak workload, set `WarmOptions.textures` to cover the peak
number of distinct textures in one command buffer. Count all world sprite and UI table textures,
offscreen targets, one main color target, the two atlas arrays, the solid texture, plus four spare
entries for transient textures such as a scratch upload. Count each texture once, even when it is
sampled and rendered to in different passes. This is also the default formula, using the boot frame
rather than the peak. Each glyph mode uses one array texture for all its atlas pages. Warm tracks
the boot frame's textures and fills remaining entries with one-pixel textures.

Set `WarmOptions.render_targets` to the peak number of distinct color targets used together on
Vulkan. The default is the boot frame's distinct offscreen targets plus the primary target and one
spare. Warm opens LOAD passes on retained one-pixel attachments to reach the requested tracking
count. It also binds the drawer's four samplers. The drawer fits within Vulkan's starting GPU
buffer capacity. Metal counts transfer buffers in the same array and warms it through the boot
uploads and draws. Descriptor pools, upload tracking and attachment caches still depend on the
commands exercised by the boot workload.

SDL 3.4.20's Vulkan backend acquires command buffers from a per-thread LIFO pool. Submission checks
earlier fences after acquiring the new fence and adds the current buffer to the submitted list after
cleanup. On Vulkan the drawer reserves four command buffers before submitting, covering its three
fenced slots and one auxiliary submission such as a readback or atlas copy. It stages each vertex
slot and holds all fences through one wait. Metal's fence wait leaves completed buffers in the
submitted list, so a GPU-bound ring can hold all three slots plus the new buffer; there the drawer
reserves five, doubling SDL's Metal pool to eight, and uses one device wait. The drawer then records
and cancels into the next four Vulkan buffers or all eight Metal buffers, including any older boot
copies recycled during the wait. Warm releases the temporary resources and drains Vulkan's
deferred destruction before returning.

Vulkan starts each tracking array at four entries: GPU buffers, GPU buffers in pending transfers,
textures, textures in pending transfers, samplers, graphics and compute pipelines, framebuffers,
and uniform buffers. Metal starts the buffer and texture arrays at four and the uniform buffer
array at zero. Metal has no tracking arrays for samplers or pipelines. Both backends deduplicate
by pointer, grow by one entry when full, and reset counts while retaining capacity on recycle.
Exceeding a warmed tracking peak does not cause a crash. SDL reallocates space for one pointer
per new peak on each pooled command buffer independently. Exceeding capacity by `k` entries
can cost up to `k × pool depth` small reallocations over later frames.

The host GPU test warms a shared shaped engine and redraws four screens interleaved with world
sprites for 64 measured frames, including scroll, paint-table and text changes. It checks UI, text engine and
drawer allocations, and counts SDL allocation calls and requested bytes through `SDL_SetMemoryFunctions`. The test also checks atlas upload retries and
growth with controlled glyph data. The tracking regression alternates a single glyph with all eight
pipelines, both glyph modes and 16 sprite textures for 64 frames across all three fenced slots,
with zero SDL allocation calls. A Vulkan bind-only check also exercises two pipeline sets, an extra
pipeline and raised sampler and buffer capacities on all four command buffers. The host test checks
the full pixels after drawing a low-resolution target,
resuming the primary attachment and sampling the low-resolution texture at two offsets. That path
also runs for 64 warm frames with zero drawer bytes and zero SDL allocation calls. Allocation
counts for swapchain presentation are outside the automated test. The GPU portion skips if a Vulkan or Metal device is unavailable.
The world-sprite regression draws 1,000 sprites from one atlas in one draw and checks drawer
and SDL allocations across 64 warm frames. It also checks pixel readback for flash, both mirror
axes and pixel snapping, and reports Debug preparation and command encoding time for one warm frame.
The Linux callback-shell fixture separately installs counting SDL allocators through `pre_init`, requests
dummy audio, and runs the real app loop with offscreen video. In a measured run it recorded 669 startup
allocation calls (242,523 requested bytes) and zero calls and bytes over 64 warm frames. Startup totals
depend on the SDL backend and environment. The warm measurement skips when Vulkan is unavailable or the
device cannot claim the offscreen window's swapchain.

Run `zig build shot -- --world-benchmark` in `host/` to time 5,000 sprites across four blend
distributions. It reports draw count and CPU time for preparation, encoding and submission.
Fence waits run outside the measured interval.

### 2D camera and world view

`host.View2d` and `host.Camera2d` (`host/src/gpu/view2d.zig`) map the canvas your game draws in, or a world seen through a camera,
to window pixels. They are presentation only: no allocation, no clock, and the simulation never reads them. A tap goes the other
way. Map it with `toWorld` and give the world point to the simulation as a command.

```zig
const screen: host.View2d = .fit(hc.metrics.pixels, .{ 480, 800 }, .{}); // or .cover; options: anchor, insets
var cam: host.Camera2d = .init(.{ 480, 800 }, seed); // once, in the game's state
cam.bounds = .{ .x = 0, .y = 0, .w = 960, .h = 1600 };
cam.move(.{ -drag[0], -drag[1] }); // stays inside the bounds
cam.shake(6, 0.2); // canvas units, seconds
cam.punch(0.05); // grows the picture 5 percent, then springs back
cam.step(f.dt); // once per frame
const v = cam.view(screen);
const tap = v.toWorld(.{ p.x, p.y }); // v.inside(p) is false on the bars
try f.world(v.sprite(hero)); // hero.dst is in world units
const bars = screen.bars();
for (bars.slice()) |r| try f.solid(r.x, r.y, r.w, r.h, black);
```

- `fit` shows the whole canvas and leaves bars. `cover` fills the window and crops the canvas. `anchor` (0 to 1 on each axis)
  places the canvas in the free space, and `insets` (left, top, right, bottom, in pixels) keep space for a safe area or a dock.
  `area` is the rectangle that shows the world. `bars()` is everything else, including the insets.
- `Camera2d.init(canvas, seed)` looks at the middle of the canvas. At zoom 1 with no shake the view equals `screen`. Pass the same
  canvas to `fit` and to `init`, and only canvas units to `v.*`.
- `bounds` is a world rectangle that the part of the world the window shows may not leave. With `fit` that is the canvas. With `cover`
  it is less than the canvas, and the camera reaches the edges of the bounds. Call `view` once a frame (it learns how much the window
  shows) and `move` and `lookAt` clamp with it. Where the bounds are smaller than the view, the camera centres on them. Shake and
  `offset` may leave the bounds. `move` and `lookAt` ignore a value that is not a number, and the punch total stays within 10.
- `fit` puts the canvas origin on a whole pixel, so `area` and `bars()` meet on pixel edges. The scale stays exact.
- `offset` is a shake your game computed, in canvas units. `comfort` (0 to 1) scales `offset`, shake and punch together, so 0 is a
  calm camera for a reduced-motion setting.
- Shake uses `ui_policy.shake.Shake` at 30 Hz and the camera's own `Rng`, so the same seed shakes the same way. The punch is a
  spring (`ui_policy.spring.advance`, stiffness 300, damping 18). There is no smooth follow: call `move` or `lookAt`.
- For pixel art set the sprite's `snap`, or use `Filter.sharp`. Both work on the mapped sprite.

`zig build world2d-demo` renders the camera scene at 720x1600, 1080x1920 and 1600x900 to `host/artifacts/world2d/`. `zig build
world2d-demo-check` asserts its pixels. Other features add a scene file under `host/tools/world2d/`.

### World text

`host.WorldText` (`host/src/world_text.zig`) draws numbers and short labels that follow a world point: damage and healing pops, hit
points over an enemy, a word over a boss. It is presentation only. Your plugin or view state owns one, the simulation never reads it,
and it uses the `View2d` you already draw the world with.

```zig
var text: host.WorldText = try .init(gpa, .{ .pops = 64, .labels = 96, .glyphs = 2048 }); // once; `format` is optional
const hit: host.WorldText.Look = .{ .style = damage, .color = gold, .outline = .{ .width = 2, .color = ink } };
text.pop(.{ .at = pos, .value = 120, .target = enemy_id, .look = hit }); // when the hit lands
text.step(world_dt); // once per frame, in the time the game world runs at
text.label(.{ .at = head, .value = hp, .look = small }); // this frame only
if (f.text_engine) |te| try f.layer(try text.layer(te, v)); // in the game's draw; null without a window
```

- **Setup.** Add `host.WorldText.layout_class` to the classes of `Engine.reserveText` (the engine is `engine.ui`'s `State.engine`) and warm
  the digits, the prefix and any words with `Engine.prewarmSet`. Then every number is laid out in a reserved slot and `layer` allocates
  nothing, which `test-world-text` checks with a counting allocator. Without the class it still works but may allocate.
- **Items.** `at` is a world point and the number is centred on it. An item holds a `value` (written by `Config.format`, plain decimal
  by default) or up to 24 bytes of `text`. Longer text is cut at a character boundary. `Look.prefix` (up to 8 bytes) goes before a value.
- **Look.** Sizes are the style's size in world units, scaled by `scale`. Defaults: `life` 0.6 s, `pop` 1.6 easing to 1 over `pop_time`
  0.15 s, `rise` 24 units, `fade_from` 0.6 of the life, `merge` 0.25 s. `outline` and `shadow` are SDF effects in world units, so they keep
  their width while the number pops. They cost nothing extra: the glyph shader draws them in the same quad, within the atlas's 6 texel
  spread (about 3 units at size 24). A bitmap style ignores them. `inside` slides a number sideways to stay inside the area.
- **Merging and lanes.** Hits on the same nonzero `target` with the same `style`, `color`, `scale` and `prefix` inside `merge` seconds of the last
  one add up in one number (so a heal never adds into a hit, nor a crit into a normal hit), which moves to the new point and starts its life again, so a steady stream stays one number. A hit that cannot merge takes
  the lowest free lane of its target, one line above the lanes below it. Target 0 never merges and has no lane. A text pop never merges.
- **Pool.** `pops` is the number of live pops. A new pop in a full pool replaces the oldest. `age` starts a pop partway through its
  life; an age that is negative or not a number is refused. `labels` is how many labels one frame holds; `layer` forgets them. A label without an `age` is steady: full size, opaque and
  still. With an `age` it moves like a pop of that age, so a game can keep deriving the motion from its own fight events.
- **Drawing.** `layer` returns one `gpu.Layer`, clipped to `v.area`. `f.layer` puts it above the `f.world` art and below the screens
  (the HUD). A glyph is one quad. The commands live in the struct, so `glyphs` caps what one frame draws, and a glyph past it is dropped
  and counted in `dropped_glyphs`. A number that lies wholly outside the area draws nothing.
- **Engine.** `Frame.text_engine` is the text engine of the ui plugin, set by the Loop before any `draw` hook, with or without screens attached. It is null without a window, so check it. The Loop
  captures the glyph uploads once after the game's `draw` ([engine](engine.md)), so text laid out there has its glyphs on the first frame.

`zig build world2d-demo` renders the scene `tools/world2d/text.zig`: pops at four ages, a merged hit, three lanes, an outline over a
bright panel, a shadow, a prefix, labels and the edges, through a camera, at 720x1600 and 1080x1920.

### Sprite materials

A **material** is a fragment shader plus a 64-byte parameter block. It applies to a `Sprite` (`Sprite.material`, a
pointer), to a whole `SpriteLayer` (`SpriteLayer.material`, by value) or to a whole instanced `ParticleLayer`
(`ParticleLayer.material`, by value, [below](#particle-layer-materials)); null or `.default` is today's sprite shader,
bit for bit. Materials are opt-in and a game that never asks pays nothing: no pipelines, no table, no extra
uniform. They are for what a colour tint cannot do (flash, outline, dissolve, palette swap), not for per-pixel
lighting.

```zig
try drawer.enableMaterials();                       // at init or warm, never mid-frame: builds the built-in pipelines
const hit = gpu.Material.flash(.{ .r = 255, .g = 255, .b = 255, .a = 255 }, 0);
layers[1] = .{ .sprites = .{ .sheet = sheet, .instances = crowd, .material = hit } };  // per-instance amount: SpriteInstance.flash
world[i] = .{ .sprite = .{ .texture = t, .src = s, .dst = d, .material = &frozen } };   // *const Material, must outlive render
```

**Built-ins** (`gpu.Material.*`; `weight` is the instance's 8-bit `SpriteInstance.flash` / `Sprite.flash.a`, 0 to 1):

| Constructor | Effect | Parameters |
|---|---|---|
| `flash(color, amount)` | mixes toward `color.rgb`, coverage kept | `amount + weight`, clamped; the classic hit flash |
| `tint(color, .multiply \| .add)` | multiplies by `color` (rgb and alpha), or adds `color.rgb * color.a` clamped to coverage | fully applied at 1; `weight` mixes it in on top of that |
| `outline(color, width)` | a ring of `color.a` coverage around the sprite | `width` in texels, 0 to 4 (8 taps per whole texel of ring, `max_outline`, only for pixels the sprite does not fully cover); the quad grows by `ceil(width)` texels |
| `dissolve(threshold, edge, edge_width, cell)` | hides pixels whose noise is below the threshold; those within `edge_width` above it take `edge` | `threshold + weight`, clamped: 0 shows all, 1 none; noise is a blocky integer hash of `cell` texels (same on every GPU) |
| `palette(lut, row)` | looks the pixel's red channel up in row `row` of the LUT texture, coverage kept | the LUT is the material's second texture |
| `grayscale(amount)` | mixes toward Rec. 709 luma | `amount + weight` |
| `glow(color, core, soft, amount)` | a soft glow outside the sprite that follows its alpha | `core` texels at full strength, then `soft` texels of falloff, up to 16 in all; `amount + weight` scales it; the quad grows by `ceil(core + soft)` texels |
| `cracks(pattern, damage, ink, edge, offset)` | tiling crack mask over the opaque pixels | a pattern texel of value v shows once `damage` is above `1 - v`; `ink` on the crack, `edge` one texel right and down; the weight is ignored |

An outline and a dissolve read the atlas **clamped to the sprite's region** (texel fetches, exclusive of the region's
upper edge), so a neighbour in the atlas never bleeds in, whatever the sprite's filter. The region comes from the instanced vertex shader (`sprite-instanced.vert` built with `GABKIT_MATERIAL`, output `region`) or, for a world
sprite, from `quad.vert`'s `shadowColor` slot, which `Batch.quad` fills for a material sprite. `outline` needs room: a
non-zero `Material.pad` grows the sprite's quad (and source rectangle) by that many texels on all sides, so pack the
atlas with at least that much padding around the frames. The growth is applied before the pixel snap, so toggling the
pad can move a snapped, non-integer-scaled sprite by one pixel; keep the pad constant for a sprite. A sprite outside its own region draws as transparent.

**Room for a glow.** `Material.pad` is how many texels the quad grows by. It was limited to 4, the widest outline, and a
glow needs about 9, so `max_pad` is now 16 (an outline still stops at 4, `max_outline`). A larger pad is more pixels to
shade: a transparent pixel in the grown border costs the material's full taps, so pad only as far as the glow reaches
(`glow` sets it from `core + soft`). The pad works on world sprites, sprite layers and particle layers alike. Ask for
more than `max_pad` through `Material.custom` and the frame fails with `error.InvalidMaterial`.

**`glow` cost.** The glow measures how much of a disk of radius `core + soft` around each pixel the sprite covers. It reads
the sprite's alpha at 32 points of that disk, spread evenly by area (each turned by the golden angle from the one before,
so none line up), and a point counts for less the nearer the rim: it weighs 1 - r * r, with r its share of the reach, so a thin part
entering at the rim does not make the glow pop. The spiral starts at an angle that depends on the pixel (hashed from the screen
position, so it does not crawl when the sprite moves). That turns the streaks a fixed pattern gives on thin parts, such as a horn,
into fine grain. Each read is one `textureGather`, which fetches the 2 x 2 texels around the point and filters them
bilinearly in the shader, so the glow changes smoothly as the sprite moves instead of flickering as taps cross texel edges. For a
straight edge the covered share is known for every distance, so dividing by the share at `core` gives full strength out to
`core` texels and a smooth fall to nothing at the reach. Corners, holes and thin parts take the share they really have, so
the glow follows the shape and is never a round halo: it rounds off a little at a convex corner and a thin horn glows less than a
body, as with any blur. **32 gathers for each pixel the sprite does not cover, whatever the reach**, and none for a pixel it covers
fully, or when the glow has no strength, so a card-sized sprite pays only along its border and in the grown quad. That is cheap
beside a blur pass but not free on a fragment-bound phone: draw the glow on the few sprites that need it (the one selected, the one
about to strike), keep `core + soft` as small as the art allows because the grown quad is more pixels to shade, and measure on
the device. A large reach spreads the 32 points thin, so over 12 texels the grain gets coarser. The tint only fades the
glow: a sprite that fades out takes its glow with it, and the glow never shows behind the sprite's body. Texels are the sprite's own:
at 3x the glow is 3 times as wide on screen. As with an outline, it never reads past the sprite's region in an atlas. The gather is
unverified on Metal (the MSL is generated). `zig build sprites-demo` draws a blob in the game's glow colours
(`artifacts/sprites/glow.png`).

**`cracks`.** One greyscale pattern serves every sprite. It is read nearest, wraps, and is laid over the sprite in the
sprite's own texels with its centre on the centre of the sprite's region (the centres of region and pattern both rounded down to a texel), moved by `offset`: give each sprite its own
offset (its board position, say) so neighbours do not crack alike. A pattern texel with value v (the red channel, 0 to 1)
shows once `damage` is above `1 - v`, so a mask of 255 for early cracks and 128 for heavy ones makes two stages from one
number. `0` shows nothing, `0.25` the early cracks, `0.75` both; to follow health pass `1 - health`, and for stages at two
thirds and one third pass the stage's own value, not the health. Cracks are drawn only where the sprite is opaque, in
proportion to its alpha, so the silhouette does not change. The cost is two texel fetches on a pixel the sprite covers
and none elsewhere. A hit flash must not draw cracks, so unlike the other built-ins `cracks` ignores the weight in
`flash.a`. `zig build sprites-demo` draws a blob with the glow colours and with three damages (`artifacts/sprites/glow.png`,
`cracks.png`).

A world sprite with a material must use a premultiplied-over or straight-over blend (`premultiplied_alpha`,
`straight_alpha`, `additive`, `additive_premultiplied`); anything else fails the frame with
`error.UnsupportedMaterialBlend`. An unregistered id, or a straight blend on a custom material without a straight
variant, fails with `error.UnknownMaterial`; more than 255 distinct materials in one frame fails with
`error.TooManyMaterials`.

**Custom materials** in a consumer game (`host/tests/consumer` is the worked, tested example):

1. Write `NAME.frag` in your own repo (GLSL 450). Include the prelude and read the sprite through it:
   ```glsl
   #version 450
   #extension GL_GOOGLE_include_directive : require
   #include "material.glsl"
   layout(set=3,binding=0,std140) uniform Params { vec4 a; vec4 b; vec4 cell; };   // up to 64 bytes, vec4 members
   void main() {
       vec4 c = materialSource();                  // premultiplied, tinted, masked to the region
       /* edit c; materialTexel(), region, flash.a (the weight), auxTexture, materialAlphaAt(texel) are available */
       pixel = materialResult(c);                  // converts for the blend (additive, straight)
   }
   ```
   `material.glsl` ships with GabKit (`host.materialPreludePath(dep)` in a build script, `host/shaders/material.glsl` on
   disk). Do not copy it: the build adds its directory with `-I`. `host/tests/consumer/materials/stripes.frag` is a small
   consumer-owned example, `host/shaders/custom/checker.frag` GabKit's own test shader.
2. Compile it with `host/scripts/shaders.sh GLSLANG_SRC SPIRV_CROSS_SRC --material NAME.frag --out DIR` (or set
   `GABKIT_GLSLANG` and `GABKIT_SPIRV_CROSS` to built tools and drop the two source arguments). It writes eight variants
   into `DIR` (`NAME.frag`, `NAME-array.frag` for atlas array pages, `NAME-straight.frag`, `NAME-straight-array.frag` for
   the straight-alpha blend, `NAME-masked-straight.frag` and `NAME-masked-straight-array.frag` for a UI node under a
   soft mask, and `NAME-glyph-straight-array.frag` and `NAME-glyph-masked-straight-array.frag` for a UI text's glyphs,
   each as `.spv` and `.msl`), `NAME.abi` (the `GABKIT_MATERIAL_ABI` it was built against), `NAME.layout.zon`
   (the parameter block at set 3, binding 0, from SPIR-V reflection: [formats/material-layout.md](formats/material-layout.md))
   and `SHA256SUMS`. Each artifact embeds a hash of the source, `material.glsl` and anything they include. Commit `DIR`: a
   normal build needs no shader tools. The MSL is generated, **unverified on Metal**.
3. In the game's `build.zig`, turn `DIR` into an importable module (`gabkit` is `b.dependency("gabkit_host", ...)`):
   ```zig
   const stripes = host_build.addMaterialShader(b, gabkit, .{
       .name = "stripes", .compiled = "materials/compiled", .source = b.path("materials/stripes.frag"), .samplers = 1,
       .regenerate = b.option(bool, "regenerate-materials", "Recompile materials/*.frag") orelse false,
   });
   game.addImport("stripes_material", stripes);
   ```
   The module has `name`, `abi`, `desc(host.gpu.MaterialDesc)` and, from `NAME.layout.zon`, `layout`, `Params` (an extern
   struct of the parameter block with the shader's own member names and offsets, padding included) and `layout_hash`
   (which `desc` puts in `MaterialDesc.layout_hash`). `host_build.materialLayout(stripes)` is the layout file, for
   `UiBakeOptions.material_layouts`, so screens may name the shader ([Materials on UI nodes](#materials-on-ui-nodes)). A
   `compiled` folder made before layout files existed still builds: it has `layout_hash = null` and no `Params` until it is
   compiled again, and one made before the glyph variants existed builds without them (its text draws plain). Without
   `-Dregenerate-materials` the checked-in
   outputs are embedded as they are; with it the build runs `shaders.sh --material` first (built tools from the two
   environment variables above, else GabKit's pinned glslang and SPIRV-Cross are fetched and built) and writes into `DIR`.
4. Register once at init or warm and build the material per use:
   ```zig
   const id = try drawer.registerMaterial(stripes.desc(gpu.MaterialDesc));
   const m = gpu.Material.custom(id, stripes.Params{ .tint = .{ 1, 0, 0, 1 } }, 0, null);   // params: extern struct, <= 64 bytes
   ```
   Pass `params` as a named `extern struct`. An anonymous literal of constants, such as `.{ .box = [4]f32{ 56, 64, 6, 0 } }`,
   has `comptime` fields that hold no bytes, so `custom` refuses it at compile time instead of sending zeros.
   `registerMaterial` **copies** the shader bytes, so the slices need not outlive the call. It fails with
   `error.MaterialAbiMismatch` when `desc.abi` is not `gpu.material_abi` (a shader compiled before an ABI change: re-run step
   2), `error.InvalidMaterial` (`samplers` not 1 or 2), `error.TooManyMaterials` (more than 15 per drawer),
   `error.MaterialRegisteredWhileComposing`, or the pipeline-creation error; every failure logs the material's `name` and
   leaves nothing registered. Prove your own material with a `--check` or test that draws it, as
   `host/tests/consumer/src/material_check.zig` does (`zig build consumer-material-check` in `host`).

**Live shaders** (`host.shader_reload`, dev builds only). Edit the `.frag` of a registered material, of a post effect or of
GabKit's own post, 3D and UI shaders, and the running game follows without a restart. It is compiled in with live control (`host.devtools.enabled`, the DevTools switch: Debug by
default) on a desktop target (Linux, Windows, macOS), so a release build and the Android and iOS hosts contain none of it
and never spawn a process. Guard the use with `if (comptime host.shader_reload.enabled)`.

```zig
shaders: if (host.shader_reload.enabled) host.shader_reload.Reload else void,   // a field of the game
// in init, inside `if (comptime host.shader_reload.enabled) { ... }`:
game.shaders = try .init(gpa, .{ .drawer = &game.drawer });
try game.shaders.watchMaterial(.{ .id = id, .source = "materials/stripes.frag" });   // error.FileNotFound for a wrong path
try game.shaders.watchBuiltin(false);                                  // optional: shaders/sprite-material.frag
try game.shaders.attachAgent(&ctx.agent);                              // `gk-ctl get shaders`
game.shaders.driveFromHost();                                          // the host ticks it, also while paused
// in quit: game.shaders.deinit()
```

- A poll (every `poll_ms`, default 100) stats up to 8 watched files in turn (`polls_per_tick`), so a source with many includes
  is seen a few rounds later, not all at once. An entry watches its source, `material.glsl` for a material, and the files it
  includes, through other includes, up to 64 files (looked up beside the includer, then in `host/shaders`, as the compiler
  does; a new include is watched after the next successful compile). A change runs `scripts/shaders.sh --material` (the pinned glslang and SPIRV-Cross) as a child process on a
  worker thread, then `Drawer.reloadMaterial` rebuilds that material's pipelines in every pipeline set at the next frame
  boundary, outside the compose window. Ids, parameter blocks and draws in flight are untouched; SDL frees the old
  pipelines when the GPU is done. The sampler count is the registered material's.
- An engine game uses the plugin's reloader, `ctx.get(engine.render).?.shaders`, and never creates its own (one per process). If the
  agent's query table is full, `get shaders` is missing and the engine logs a warning; the reload still works.
- `driveFromHost()` makes the host call the reloader at every frame boundary, before the game's `tick`. Live control freezes
  the game's `tick` while paused, so without it a paused frame would wait for the resume; look development on a paused
  frame needs it. Without it, call `tick()` from the game's `tick`.
- Sprite materials: the game's custom ones and the built-in one. In the engine the render plugin owns the reloader
  (`ctx.get(engine.render).?.shaders`, started with the drawer and driven by the host) and watches every registered material
  that knows its source: `addMaterialShader` records `NAME.frag` beside the compiled folder when that file exists (live builds
  only), so an engine game needs no reload code for its materials.
- A game's own post effect: `shaders.watchPipes(&pipes, "src/shaders/grade.frag")` for the `hookpost.FullscreenPipes` the effect
  builds from. The source is a plain `.frag` compiled as `shaders.sh --fragment SRC --out DIR` (glslang with `-I host/shaders`
  and the source's folder, then SPIRV-Cross to Metal). When it compiles, the pipes build from it instead of the shader the
  effect's `ensure` is given, at the next frame boundary that lists the effect (`Drawer.refreshEffects`); the pipes keep the
  old pipeline until the new one builds, and a rebuild that fails is not tried again until the next reload. `pipes` must outlive the
  reloader or be given to `unwatchPipes`, which (like `deinit`) sends them back to the shader their `ensure` is given. A fragment shader
  that changes its sampler or uniform counts needs a restart.
- GabKit's own shaders: `shaders.watchBuiltins(.{ .post = true, .scene3d = true, .ui = true })` watches the sources of those
  groups (asked from `scripts/shaders.sh --list`, with their includes). A change compiles every shader built from that source
  (`--artifact NAME`) and `Drawer.reloadBuiltins` rebuilds the sprite, UI, text, post, lighting and 3D pipelines in every set,
  all or nothing, then releases the old ones (SDL frees them when the GPU is done). Post effects built from a built-in shader
  (the bloom, depth of field, frame copy, the light contributors, a game's `FullscreenPipes`) refresh at the next boundary, a post
  effect a frame lists only now and then the next time it is listed. The depth of field rebuilds all its pipelines or none, and
  a failed rebuild never turns it off. Sources edited together, or through a shared include, compile in one job and rebuild the
  pipelines once; `shaders.sh --artifact` builds up to 4 rows at a time (`GABKIT_SHADER_JOBS`). Built-in code reads its shader
  through `host.builtinShader("name")`: the embedded pair in a release build, an override table in a live build. Not covered: the
  fog compute shaders, the environment, impostor and Effekseer shaders, vertex layouts, and changes to sampler or uniform counts.
- A compile error, or pipelines that fail to build, change nothing: the old shader keeps drawing. The error (file, line,
  message; for a failure of `shaders.sh` or SPIRV-Cross the tool's first stderr line) is logged, returned by `diagnostic()`
  (the newest failure no later reload has resolved) and by `gk-ctl get shaders` (`error`, and per material), and cleared by
  the next successful reload of that material. While the dev tools are attached the failure is also an error line in the
  dev console log (category `engine`, cut to 192 bytes with a `...` marker), and a reload that lands again an info line
  (`name: reloaded in N ms`), so a broken shader shows in the game window; there is no on-screen banner. One overall deadline of 30 s covers the whole compile, reading its output included (printing does not
  extend it): on expiry the compile's process group is killed and `shader compile timed out after 30 s` is reported. The
  compiler's output is capped at 64 KiB per stream.
- The compile runs in a process group of its own on Linux and macOS. Quitting while it runs (or the timeout) kills the whole
  group, TERM then KILL, so neither `sh` nor glslang or SPIRV-Cross outlive the game. A host killed by a signal cannot do that
  (no `PR_SET_PDEATHSIG`: `std.process` has no pre-exec hook, and it fires on the death of the spawning thread, not the
  process). On Windows the kill is best effort: only the compile's own process (`sh`) is killed, within 50 ms, by the
  worker thread, and a glslang or SPIRV-Cross it started may outlive the game. One reloader per process (`driveFromHost`
  asserts it). The wait after the output pipes close is not bounded separately.
- Nothing allocates per frame while nothing changes (`horde --check` counts 0 with the reloader idle). A reload allocates at the
  boundary.
- Tools: `Options.glslang` / `spirv_cross`, else `GABKIT_GLSLANG` and `GABKIT_SPIRV_CROSS` (built executables), else the tools
  `addMaterialShader` built under the build cache (`gabkit-shader-work`), else those under `host/artifacts/shader-build`.
  The host directory is `Options.host_dir`, else `GABKIT_HOST_DIR`, else the package root the build recorded (an absolute path, resolved at configure time, so the game
  runs from any directory; the build cache's path, where `addMaterialShader` leaves the tools, is resolved by the build's
  `cache-root` step), so a consumer needs no environment variable. Compiled artifacts land in `Options.work_dir`, else
  `gk-live-shaders` in that build cache, so the reload runs from any directory and writes nothing under the working
  directory (only a build that recorded no cache falls back to `.zig-cache/gk-live-shaders` there). With no `scripts/shaders.sh` there the reloader logs one warning and does nothing; `init`
  never fails for it, so a Debug game always starts.
- `scripts/shaders.sh` is a table of every GabKit shader (`--list` prints its rows `NAME SOURCE`, tab separated). `--artifact NAME
  --out DIR` builds the named rows into `DIR` with the same bytes a full run commits; the digest test checks the committed files
  against the same table.
- Run `shaders.sh` before committing a live-edited source whose compiled files are committed (the host's own
  `shaders/sprite-material.frag`, or a game's `addMaterialShader` output): the live reload compiles into a scratch folder
  (`Options.work_dir`, by default under the build cache) only, and the shader digest test flags stale committed artifacts.
- Linux/Vulkan (SPIR-V) is the verified target. The MSL variants are produced and handed over the same way, **unverified on Metal**.
- Example: `zig build shader-live-example` in `host` runs `example/shader_live.zig`; edit `example/shader_live/live.frag`.

**ABI.** `GABKIT_MATERIAL_ABI` in `material.glsl` is the contract between a compiled material and the host: the varying
locations, the parameter block at set 3 binding 0, the sampler slots, the `region` semantics and the helper names. It is
bumped on any change that would make an older compiled shader draw wrongly; the host compares it at registration.

**Palette** reads its LUT through a nearest sampler (never the sprite's filter), derives the LUT's size from the texture
itself and picks row `row`: `palette(lut, row)`. **Dissolve** uses the same noise pattern on every path; edge pixels may
differ at non-integer scales. **Outline** is the
heaviest built-in (8 taps per whole texel of width, each a texel fetch), and the six built-ins share one uber shader, so
every built-in pays for the branch it does not take only in registers; a game that needs a cheaper cut-down shader of its
own can register one as a custom material.

**Pipelines.** Material pipelines have their own vertex shader variants (`quad-material.vert`,
`sprite-instanced-material.vert`, the same sources built with `GABKIT_MATERIAL`: region bounds and padding), so the
default sprite pipelines and their shaders are unchanged by materials. `enableMaterials` and `registerMaterial` build
every material pipeline (world and instanced, array and plain, premultiplied and straight) for the drawer's format and the swapchain format if one is set (the particle-layer variants are separate and opt-in, [below](#particle-layer-materials));
`pipelinesForFormat` and `warm` rebuild them for a new format inside the frame boundary. A pipeline created while the
compose window is open counts as a violation (`Guard.pipelineCreation`), so a frame that uses a material for the first
time creates nothing. The built-ins share one uber shader (`sprite-material.frag`, kind in the block's `p0.w`), so the
six of them cost one pipeline group, not six; each custom material is another group.

**Batching.** A material change is a run break in `batch.zig` like a texture or blend change: consecutive sprites with
equal materials merge, whatever their per-instance weights (a hundred sprites with the same flash material and a
hundred different flash weights are one draw); alternating two materials is one draw each. A sprites layer is always
its own run. Materials are compared by value (`Material.eql`: shader, parameters, padding, texture), so two copies of
the same material merge. The frame interns them in a table of 256 preallocated entries (an open-addressing hash
index, cleared only when the frame used a material), so a warm frame allocates nothing and interning is O(1). Sort a crowd by material (one pass per material) rather than by depth alone if the number of runs matters;
`tools/combat-bench` draws its siege that way.

The demos use a material only where the default path cannot: `zig build horde` dissolves dying enemies (`--no-materials`
fades them instead; `--legacy` has no sprite layers and implies it), its hit flash is the default path's `flash`; `zig build
army` tints its decor with the layer's own `tint`; the combat bench's `siege (materials)` pass draws chill and flash on
the default path and adds an additive charge tint and an outline as materials.

**Instance layout.** Unchanged: `SpriteInstance` is 16 bytes before and after (x, y, scale as `f32`; region `u16`,
flags `u8`, flash `u8`). With a material the `flash` byte is the per-instance weight and the only per-instance
parameter. Per-instance colour or a second parameter would need a 24-byte instance (not done). The layer's material
rides in the layer's constants (`sheet.w` is the pad in texels, 0 for the default) and the fragment uniform.

**Digest and profiler.** `Drawer.frameDigest` hashes a draw's material id, parameters, padding and texture only when it
is not the default, so frames without materials keep their digests (the combat-bench relay and siege goldens did not
move). `FrameStats.material_switches` (`Stats.material_switches`, `gk-ctl profile`, budget metric
`material_switches`) counts draws whose material differs from the previous draw's, the default included.

**Not done (follow-ups).** A noise texture for dissolve (the hash is blocky by design); per-instance colour. The MSL
outputs are generated and unverified. Custom shaders reload live in dev builds ("Live shaders" above), and a particle
layer takes a material ([below](#particle-layer-materials)).

### Materials on UI nodes

A sprite, nine-slice or text node can draw with a material: glow, scrim, liquid, a sheen or any registered custom shader
on a node of a UI screen. The
screen names it ([ui-stack.md](ui-stack.md#materials)): a preset in the document's `.materials`, a node's `.material`, and
clip tracks `.@"material.NAME"`. The host turns each frame's material table into draw materials with `gpu.UiMaterials`:

```zig
// once, after registering the custom shaders the screens name (and enableMaterials for the built-ins)
var materials = try gpu.UiMaterials.init(gpa, &drawer.materials, project.model.materials);
// each frame, with the layer
const painted = try screen.collectPaint(true);
.{ .ui = .{ .commands = painted.list.commands, .paint_table = painted.list.paint_table, .mask_table = painted.list.mask_table,
            .materials = try materials.fill(gpa, painted.list, textures, @floatCast(screen.runtime.fx_clock)), .textures = textures } }
```

`engine.ui` does this itself: it resolves a screen's presets in the render plugin's drawer at the first paint that has a
material (and again after a hot reload swaps the screen's tree) and fills `UiLayer.materials` every frame. Headless, with
no drawer, the layer gets no materials, since nothing draws. A shader the drawer has not registered fails with
`error.MissingMaterialShader`, and one whose parameter block differs from the layout the screen was baked against
(`MaterialDesc.layout_hash`) with `error.MaterialLayoutMismatch`; both log the material and shader names.
`UiMaterials.initPlain` is the viewer's form (the UI editor uses it): such a preset is logged and draws as the plain sprite.

A live shader reload reads the `NAME.layout.zon` that `shaders.sh --material` writes beside the shader and passes its hash
to `Drawer.reloadMaterial`; without a usable file the registered hash stays. Every registration or reload moves
`Registry.generation`, and the next `UiMaterials.fill` resolves the presets again: a preset whose shader now has another
block draws plain, logged, until the screens are baked again (a UI hot reload with the layout files watched does that).

`CommandList.material_table` has one entry per node that draws with a material: the preset and the node's own 64-byte
block with `node_size` filled. `UiMaterials.fill` writes `time` (a float member of that name), picks the preset's second
texture (`.texture` in the screen, `Model.textures[preset.texture]`, null while not resident: the game's loader makes it
resident like a sprite's) and builds each material with `gpu.materialFromBlock`, which applies a built-in's clamps and
padding (an outline or glow whose width a clip animates keeps room around the sprite). `Quad.material`,
`NineSlice.material` and `Glyph.material` are the one-based entry. `UiLayer.materials` (or `Frame.ui_materials` in the
flat form) stays the drawer's input, so a game may still build it by hand. The drawer draws the node's quads like world
sprites with that material, with the straight-alpha blend, so a material needs its straight variants. What the node's
sprite does, the material does:

- **One surface per node.** Every quad of the node gets the node's rectangle as its `region`, in that quad's texels: a
  nine-slice's nine cells (`batch.Batch.nodeRegion` maps the node's rectangle through each cell's scale), a tiled sprite's
  one window quad (its source already runs past the texture and wraps), the pieces of a fill (they already share the whole
  sprite's cell) and each glyph (`Glyph.node`, the text node's rectangle in device pixels). So
  `(materialTexel() - region.xy) / (region.zw - region.xy)` is the position in the node, 0 to 1, and a sheen
  (`host/shaders/custom/sheen.frag`, `host.shaders.sheen`) crosses a button, a strip or a line of text once. For a plain
  sprite the region is its source rectangle, as before. A nine-slice cell's taps outside its own texels read the
  neighbouring cell or the atlas (`materialAlphaAt` is cut to the node, not to the cell), so an outline or glow around a
  nine-slice follows the node's outer edge, not each cell's. The ABI (`GABKIT_MATERIAL_ABI` 1) does not change.
- **Padding.** A sprite grows by the material's padding on every side, a nine-slice only on its outer edges (its inner
  cells stay where they are). Tiles, fill pieces and glyphs take no padding: a glow there stays inside the node's quads.
  On a tile window, `materialAlphaAt` wraps a texel past the texture into it, as the tile's sampler does.
- **Text.** Glyph atlases hold coverage or a signed distance in their red channel, so a text draws with two more variants
  of the shader, built with `-DMATERIAL_GLYPH` (`NAME-glyph-straight-array` and `NAME-glyph-masked-straight-array`). In
  them `materialSource()` is the glyph as the text shader draws it (the fill in the tint over the outline, an SDF's
  softness and weight applied, no shadow), `materialFetch()` is white with the fill's coverage, and `materialAlphaAt()` is
  the drawn alpha at any texel (filtered, and cut to the glyph's own cell of the atlas rather than to the region, which is
  the whole text; the cell comes in at location 7, in the slot a sprite's flash takes, and a glyph's `flash` is zero). The material vertex
  stage takes the glyph's outline as whole numbers a float holds exactly (colour in 24 bits, alpha and the width in
  1/256 texel) in the slot a sprite leaves zero. A shader compiled before the variants existed draws sprites as before and
  its text plain, logged once (`Registry.supportsGlyph`); a material the drawer has not registered fails as it does on a
  sprite. The built-in glow reads a glyph's shape for its halo, cut to the glyph's cell. Rich-text icons and underlines
  draw plain. The glyph pipelines are built lazily, like the particle-layer ones: at the first frame boundary whose frame
  has a glyph with a material (until then a frame with a material table looks through its commands for one), or by
  `Drawer.prepareTextMaterials` at a loading screen, and from then on for every later material and format. A game with no
  material on a text builds none.

- **Paint pose.** The quad is the node's own, so a paint pivot, rotation and scale (`setPaintTransform`, a scroll) move
  the material with it. A material with padding (a glow) grows the quad about the node's centre before the pose applies,
  so the glow turns with the sprite.
- **Soft masks.** A node under a soft mask is clipped and faded by it exactly as a plain sprite node is, a glow's
  padding included, for a rectangle, a sprite, a nine-slice and a nested mask, hard (alpha 1) or soft. Nothing in a custom
  shader's source changes: `shaders.sh --material` builds two more variants of it with `-DMATERIAL_MASKED`
  (`NAME-masked-straight` and `-array`), where `materialResult()` multiplies the result's alpha by `softMask()`, the same
  function the sprite mask shader uses, and the mask block and samplers sit after the material's own (set 3 binding 1,
  set 2 bindings 2 to 5). `GABKIT_MATERIAL_ABI` stays 1: an older compiled shader still draws, and a mask over it fails the
  frame with `error.UnmaskableMaterial` until it is compiled again (`-Dregenerate-materials` in a game build). A shader
  that returns before `materialResult` skips the mask, as it skips the blend conversion.
- **Cost.** The masked variant adds the mask's own work to the material's: one texture sample for a textured mask level
  (two for two nested textured masks, as for a plain masked sprite), none for a rectangle mask, and none for a fragment
  the material leaves transparent (the padding of a glow outside its reach). The masked pipelines of a material are built
  lazily, two per material and pipeline set (three once the text material pipelines exist): at the first frame boundary whose frame has a masked UI layer with a material
  table (the top of `render`, `present` or `warm`), or by `Drawer.prepareMaskedMaterials` at a loading screen, and by
  `registerMaterial` once they exist. A game with masks and no UI materials builds none, and neither does one with materials
  and no masks.
- **Draw runs.** A layer with a material table is prepared fresh each frame and never serves as the cached first layer
  (like a layer with particles), because material runs index the frame's own table. Materials break runs as they do for
  world sprites (`Stats.material_switches`): neighbouring sprites whose material, parameters, padding and texture are the
  same bytes draw in one run, so nodes that share a preset batch, and a node with its own value starts a run of its own.
  A shader with a `node_size` member gets each node's own size in its block, so nodes of different sizes split runs too.
  `zig build material-bench` (512 sprites, user instructions per frame, ReleaseFast, this machine): no material 399,695
  to prepare in 1 draw; one shared preset 34,339 to fill and 505,194 to prepare, still 1 draw; 64 nodes with values of
  their own 568,971 and 128 draws (each override splits the run around it); every node animated in eight interleaved
  phase groups 718,462 to write and paint, 767,379 to prepare and 512 draws. None allocates once warm. The drawer compares
  a sprite's material with the previous one before hashing it, which took the shared case from 704,972 and the overrides
  case from 713,506; when every neighbour differs (the animated case) the compare costs about 3 % more than hashing alone.
  The same 512 nodes as nine-slices cost 2,978,897 to prepare plain and 3,307,178 with one shared preset (about 11 %
  more: the region of each of the nine cells), and as two-glyph texts 824,885 plain and 1,025,616 with the preset (about
  24 % more: the material per glyph, the style packing and the glyph's cell); a shared preset adds no draw to either. A frame holds at
  most 255 distinct materials (`gpu.max_frame_materials` less the default): a UI quad past them draws with the plain
  sprite shader. The warning is logged once and again only after a frame that fit, so a screen that stays over the limit
does not log every frame, and the frame goes on. Values per instance (one run for any values) are not done
  in 0.3.0 (owner, GKIT-D289): the material ABI stays as it is, so a screen that animates many nodes to different values
  pays one run per node and keeps them under 255 distinct blocks.
- **Limits.** Sprites (plain, tiled, filled), nine-slices and text take a material; rect lists, solids and 3D views draw
  without one. A slot past the table fails with `error.BadMaterialRef`. The bake refuses a material on a node without a
  sprite, nine-slice or text, and the reader refuses a `.uib` that has one. A material draws with the point or linear
  filter, never `sharp`.
  The second sampler (`Material.texture`) is nearest and unmipped, as for world sprites.

Tests: `host/tests/drawer.zig` draws a glow and the custom checker shader under rectangle, hard and texture masks (2D and
array), upright and rotated, and compares them with the unmasked frame scaled by the mask's coverage and with the plain
sprite, checks the frame digest with and without an unused table, and counts allocations over warm frames. It also
draws the sheen on a nine-slice, a tiled strip, radial and bar fills and two glyphs and compares each with the sheen on
one plain sprite of the same rectangle. `zig build mask-demo -- --materials out.png` shows the glow, scrim and liquid
cases; `-- --material-kinds DIR` writes `sheen-25.png`, `sheen-50.png` and `sheen-75.png`, the sheen at three phases on
a nine-slice button, a tiled strip, a radial fill, a nine-slice bar fill and a line of text.

### UI particles

`UiLayer.particles` (`?[]const UiParticles`) draws the effect nodes of a UI layer: a `.particles` command
(`draw.Particles`: node index, the affine from node-local pixels to device pixels, tint, paint slot, mask references) takes
the `UiParticles` entries whose `node` matches, at the command's place in draw order. An entry is
`{ node, sheet, blend, filter, instances }` with `ParticleInstance` records in node-local canvas pixels from the node's
rectangle centre. `host.particles.uiParticles(out, scratch, fx.batches(), set, sheet, diag)` fills them from `gk_ui_fx`
batches, splitting each by blend like `particleLayers` (see [ui-stack.md](ui-stack.md#ui-particles)).

The particle vertex shader has no paint-slot table, so the drawer places the instances on the CPU
(`src/gpu/uiparticles.zig`): it composes the paint slot's current pose with the command's affine, moves every instance
through it, scales it by `sqrt|det|` and adds `atan2(yx, xx)` to its rotation (`atan2(-yx, -xx)` for a mirroring pose,
det < 0). The `ParticleLayer` then has origin 0 and scale 1, and its tint carries the node's alpha times the slot colour
(premultiplied for the premultiplied blends). Shear and the mirror itself are not drawn. The entries must be **sorted by
`node`** (`Fx.batches()` is): the drawer finds a command's entries by binary search, so a frame costs commands times log
entries, not commands times entries; a Debug build asserts the order. A command whose slot is past `paint_table` fails the frame with `error.BadPaintSlot`; a
command without a list entry draws nothing.

Each entry is a draw run of its own (`Stats.draws`), under the current scissor, and the run carries the command's mask
references. Masked particle runs use two more `Set.masked` pipelines (slots 3 and 4 of seven): premultiplied and
additive blends use `sprite-mask-shared.frag` (the sprite mask scales every channel by the coverage), straight alpha reuses
`sprite-mask-array.frag`, both behind `sprite-particle.vert`. They are built lazily and apart from the sprite and glyph mask pipelines
(`Set.initMaskedParticles`): at the first frame boundary whose frame has a masked UI layer that also lists particles, or by
`Drawer.prepareMasks`. A game with masks and no UI particles never builds them. Slots 5 and 6 are the premultiplied sprite on a 2D and on an array texture (`sprite-mask-premul.frag` and `sprite-mask-shared.frag`; the coverage scales all four channels), built with the straight ones by `Set.initMasked` and chosen by `maskedFor` for a run that is not `straight_only` on the alpha pipeline: a UI 3D view's quad stays masked. A frame without particle commands
takes none of this: commands, runs, digests and shaders are as before.

A layer with a non-empty particle list is prepared fresh every frame, because the instances change (its cached head prefix
is skipped; a layer whose list is null or empty keeps it, so pass an empty slice on a frame with nothing alive). The drawer reserves the instance storage and the CPU scratch at frame
boundaries from the lists' lengths, so a warm frame allocates nothing. Native build, CPU per frame with 2,000 live particles
over 50 nodes (`uiparticles-demo --bench`, columns `sim` / `adapt` / `tree` / `render`; `render` includes the drawer's
prepare): 36 + 18 + 0.2 + 18 us; the same 2,000 particles in one `System` through `particleLayers` cost 12 + 38 + 0 + 10 us,
the price of per-node systems, per-node poses and masks (`tree` is the UI tree's own work and has no counterpart).
Check: `cd host && zig build uiparticles-demo -- --check` (also in `zig build test`); the drawer tests are in `tests/drawer.zig`
("UI particles ...").

### Instanced particle layers

`Layer.particles` draws a `ParticleLayer`: the same `SpriteSheet` as a sprites layer and a slice of 32-byte
`ParticleInstance` records, so rotated, tinted, fading and stretched particles cost one `6 * n` vertex draw instead of
one `gpu.World` quad each. The army path (`SpriteInstance`, 16 bytes, `sprite-instanced.vert`) is unchanged.

```zig
pub const ParticleInstance = extern struct {
    x: f32, y: f32,      // pivot anchor, layer units
    scale: f32,          // > 0; the horizontal scale, and the vertical one when scale_y is 0
    rotation: f32 = 0,   // radians, clockwise positive in y-down target pixels
    region: u16,         // clamped to the last region by the shader
    flags: u8 = 0,       // bit 0 = flip_x, as SpriteInstance
    pad: u8 = 0,
    tint: u32 = 0xffff_ffff, // straight RGBA, red in the low byte (ParticleInstance.packColor)
    scale_y: f32 = 0,    // 0 = same as scale (a zeroed record stays uniform); negative flips vertically
    reserved: u32 = 0,
};
```

`ParticleLayer` has `sheet`, `instances`, `origin`, `scale`, `blend`, `filter`, `tint` and `snap` with the meaning they
have in `SpriteLayer`, plus a `material` ([below](#particle-layer-materials)); it has neither `flash` nor `revision`. `spriteLayer`'s validation applies: the blend must be
`straight_alpha`, `premultiplied_alpha`, `additive` or `additive_premultiplied`, the sheet texture an array, `origin`
and `scale` finite; an empty slice draws nothing. Blend is per layer, so a frame that mixes blends draws one particle
layer per blend, in paint order.

`sprite-particle.vert` has no vertex input. It builds each corner from the region record, flips (mirrors the quad
and its texture coordinates about the anchor), scales by `(scale, scale_y)`, then rotates about the pivot anchor, and it
feeds the same fragment shaders as the sprites layer (blend code in `mode.x`, page in `mode.w`; the flash output is
zero). The instance tint is straight: the shader premultiplies it when the layer blend is premultiplied
(`premultiplied_alpha`, `additive_premultiplied`) and multiplies the result by `ParticleLayer.tint`, which the owner
premultiplies as for sprites. The region lookup, clamp and snap code is textually identical to
`sprite-instanced.vert` (the shader build has no include step that would leave the army shader's artifacts untouched),
so keep the two in step. With rotation 0 the quad matches `sprite-instanced.vert` exactly, including edge snapping;
with a rotation, `snap` rounds the pivot anchor to a whole pixel and the quad then turns about it unsnapped (within half
a pixel of the unsnapped position; this is not `Batch.quad`'s rounding of a rotated sprite's top-left corner). It adds
two pipelines, premultiplied-over and straight-over, beside the instanced pair, created in `Set.init` so warm covers them.

#### Particle layer materials

`ParticleLayer.material` (default `.default`) draws the layer through a built-in or registered custom material, the
same ones sprites use ([Sprite materials](#sprite-materials)); `host.particles.View.material` passes it through
`particleLayers`. The default is byte-identical to a layer without the field: it keeps `sprite-particle.vert`, whose
artifacts did not change.

- **Shader contract.** A material layer uses `sprite-particle-material.vert`, a copy of the particle vertex shader that also
  writes the material ABI's `region` varying (location 4) and grows the quad by `Material.pad` texels like
  `sprite-instanced.vert` built with `GABKIT_MATERIAL`. It feeds the *same* material fragment shaders as sprites,
  so the ABI (`material_abi`, 1) did not change, no consumer shader needs recompiling, and `shaders.sh --material` output
  stays valid. The blend code in `mode.x` and the page in `mode.w` are the sprite ones.
- **Per-instance values.** `ParticleInstance.tint` is the material's *source tint* (straight RGBA, premultiplied by the
  shader for the premultiplied blends, times `ParticleLayer.tint`), like a sprite's tint. The low byte of
  `ParticleInstance.reserved` (0..255) is the per-instance amount that `SpriteInstance.flash` is for sprites: a material
  mixes it into its own `amount` / `threshold`; the remaining 24 bits stay 0. The default shader ignores `reserved`.
  `host.particles` writes 0 there, so a layer-wide material amount works as is, and a game that fills its own records
  can drive a per-particle flash or dissolve. The flash colour of a built-in comes from the material, as for a sprite layer.
- **Pipelines (opt-in).** The particle variants (two per material shader: premultiplied-over and straight-over) are not built
  by `enableMaterials` or `registerMaterial`: a game that never draws a material on a particle layer creates none of them. They
  are built, like the soft-mask pipelines, at the first frame boundary (the top of `render`, `present` or `warm`) whose frame
  has a particle layer with a non-default material, in every pipeline set the drawer has (rgba, HDR, swapchain), never
  mid-frame, so that frame has no violation either. A game that does this calls `Drawer.prepareParticleMaterials()` at a
  loading screen (a frame boundary, outside `Game.frame`; it fails with `error.ParticleMaterialsPreparedWhileComposing`
  inside the compose window; idempotent; a no-op on a headless drawer) so the first such frame compiles nothing. Once
  they are built, every later `registerMaterial`, `pipelinesForFormat` and `warm` keeps building them for the new
  material or format. If the GPU refuses them at that first frame boundary, the drawer logs once, stops retrying and draws
  particle layers with the default shader (like the RGBA8 fallback of a refused HDR set); a later successful
  `prepareParticleMaterials` builds them and turns the materials back on. `prepareParticleMaterials` itself returns the error.
  A game sees the fallback instead of only the log: `Drawer.materialParticlesFailed()` is true while the latch is set (check
  it at a loading screen, after the first frame or `prepareParticleMaterials`), `Stats.particle_material_fallbacks` counts the
  particle layers that drew with the default shader that frame, and `Drawer.retryParticleMaterials()` clears the latch so the
  next frame boundary with a material particle layer tries the build again (it latches again if the GPU still refuses).
  `gpu_counters.pipelines_created` counts the pipelines the drawer's sets create, which is what the tests
  use to show that an unused feature builds nothing.
- **Errors and limits.** Alpha-family blends only: another blend fails with `error.UnsupportedSpriteBlend`, as for any
  particle layer; an unregistered id, or a straight blend on a custom material without a straight variant, fails with
  `error.UnknownMaterial` as for sprites. A non-default material layer breaks
  a run like a sprite layer and counts a switch in `Stats.material_switches`; the frame digest includes the material of
  such a layer only, so frames without one digest as before. UI effect nodes (`UiParticles`) always draw the default.

Particles change every frame, so there is no residency: each slot owns a second storage buffer (`particles`) with its
staging buffer, grown to a power of two at frame boundaries, and every frame stages all particle layers back to back,
each draw getting a base in 32-byte records. Sprite layers keep their own 16-byte buffer, their leading resident layers
and `max_resident`/`revision`/Debug fingerprint checks exactly as before; a frame with both uploads both buffers.
`Stats.quads` counts particles too, `Stats.draws` counts one draw per layer, and `Stats.particle_upload_bytes` reports
`32 * n` (separate from `instance_upload_bytes`). Zero allocation per frame holds once warm, with this contract: warm
with a particle layer at the peak particle count (pass it in `WarmOptions.frame`). The particle buffer grows to a power of
two at a frame boundary, and the growth allocates through SDL, so a frame with more particles than warm saw allocates
once per slot. Warm reserves all three slots, creates the particle pipelines and tracks the sheet's texture.

## Render targets and post-processing

Opt-in post-processing for the world: the world layers draw into an off-screen **world target**, an optional chain
(bloom, colour grade, vignette, flash) reads it, and one final pass writes the screen and then draws the UI **on top,
crisp**. A game that never calls `enablePost` gets byte-identical output, no extra pass and no extra texture: the
`Layer.post_world` and `Layer.post` markers are then no-ops (the combat-bench relay, siege and siege-materials goldens
and the horde and controls-demo shots did not move).

```zig
try drawer.enablePost(.{ .quality = drawer.defaultPostQuality() }); // at boot; builds the pipelines
// every frame:
const layers = [_]gpu.Layer{
    .post_world,                                   // from here, world layers draw into the world target
    .{ .world = scene },                           // any world layers: world, sprites, particles, material runs, Effekseer
    .{ .post = .{                                  // the chain; everything after it is drawn on the screen
        .bloom = .{ .threshold = 0.7, .intensity = 0.6 },
        .grade = .{ .lut = lut, .strength = 0.8 },
        .vignette = .{ .intensity = 0.5 },
        .flash = .{ .color = white, .amount = kill_flash },
    } },
    .{ .ui = hud },                                // UI, text and overlays: not post-processed
};
```

**API** (`gpu.PostQuality`, `PostConfig`, `PostParams`, in `host/src/gpu/post.zig`):

| | |
|---|---|
| `Drawer.enablePost(PostConfig) !void` | Builds the post pipelines (the composite for every swapchain format, the bloom passes for RGBA8) and sets the tier. Boot-time: it returns `error.PostEnabledWhileComposing` inside the compose window. Repeating it only sets the tier |
| `Drawer.setPostConfig(PostConfig) !void` | Changes tier or overrides. Safe at any time (it touches no GPU object); the targets follow at the next frame boundary. `error.PostNotEnabled` before `enablePost` |
| `Drawer.postConfig()`, `Drawer.defaultPostQuality()` | The current config; the host's default pick for this GPU (below). `enablePost` itself defaults to `.medium`: **the game applies the default pick**, nothing applies it for you |
| `PostConfig{ quality, scale, bloom_mips, effects }` | A tier plus optional overrides: `scale` (0.25 to 1, the world target as a fraction of the drawable; every tier is 1), `bloom_mips` (0 to 6; 0 turns bloom off), `effects` (`bloom grade vignette flash`) |
| `Layer.post_world`, `Layer.post: PostParams` | Bracket the world layers. They must pair, are not nested, and only the main pass may contain them (`error.PostUnpaired`, `PostNested`, `PostNotOnMain`, `PostLayerOrder`: no `.offscreen` or `.main` layer inside). Several groups per frame share the targets, but each composite is opaque and full-screen: it covers everything drawn before it, UI between the groups included |
| `PostParams{ bloom, grade, vignette, flash }` | Plain data, filled per frame; allocation free. Every effect is neutral at its defaults, so `.{}` is a plain copy |
| `HeadlessDrawer.enablePost/setPostConfig` | The CPU half only: the same validation, pass count and digest, no GPU |

Effect parameters (all values 0 to 1 unless noted):

| Effect | Parameters | Notes |
|---|---|---|
| bloom | `threshold` 0.8, `knee` 0.3, `intensity` 0 (off), `scatter` 0.7 | A soft-threshold prefilter on the brightest channel, then a dual-filter chain: a 5-tap bilinear down pass to each mip (the first one with the prefilter), an 8-tap tent up pass with an additive blend. Intensity 0 skips every bloom pass |
| grade | `lut`, `strength` | A strip LUT, a plain 2D texture N x N wide and N high (256 x 16 or 1024 x 32; N from 2 to 64; `error.BadLut` otherwise, also for an array texture; N is read from the live texture, so a reloaded LUT may have another N): slice = blue, row = green, column in the slice = red, blends the two nearest blue slices. Load it as any texture (`loadRgba` or `loadImage`): `.reloadable = true` makes a hot reload of the LUT file just work. Strength 0 or no LUT skips it |
| vignette | `intensity`, `radius` 0.55, `softness` 0.45, `color` | Darkens (or tints) towards the edges: `smoothstep(radius, radius + softness, d) * intensity` with `d` = distance from the centre, 1 at the corners |
| flash | `color`, `amount` | `mix(colour, flash.color, amount)` over the whole world, for hits and kills |

**Chain order** (fixed): world layers into the world target; bloom prefilter and down passes (n levels); bloom up passes
(n - 1); then one **fused composite** that adds the bloom, applies the grade, the vignette and the flash, and writes the
screen with alpha 1 as a vertex-less fullscreen triangle inside the main pass. The UI layers after `.post` draw in that
same pass, so the UI costs no extra pass or target. Pipelines are built at `enablePost` (and when a new swapchain format
appears), never mid-frame.

**Quality tiers (provisional until measured on a low-end device).** A tier fixes the bloom depth and the effects that
run; the world target is the drawable's size at **every** tier (a smaller target makes sprite worlds visibly soft, so
`PostConfig.scale` is an explicit game choice, 0.25 to 1). `PostConfig` overrides any of the three. The mip count is also
capped at log2 of the smaller world-target side; level `i` is the previous level halved and rounded up.

| Tier | World target | Bloom mips | Effects | Passes per frame | `post_passes` | Resident targets at 1080 x 2400 |
|---|---|---|---|---|---|---|
| `off` | none (the world draws to the screen as before) | 0 | none | 1 | 0 | 0 |
| `low` | 1.0 x drawable | 0 | grade, vignette, flash | 2 (world, main) | 1 | 9.9 MiB (10.37 MB) |
| `medium` | 1.0 x drawable | 3 | bloom and the three above | 7 (world, 3 down, 2 up, main) | 6 | 13.1 MiB (13.77 MB) |
| `high` | 1.0 x drawable | 5 | all | 11 (world, 5 down, 4 up, main) | 10 | 13.2 MiB (13.82 MB) |

The memory is the RGBA8 world target (10.37 MB) plus the bloom levels (540 x 1200, 270 x 600, 135 x 300, 68 x 150,
34 x 75: 3.40 MB for three, 3.45 MB for five), all counted in `Drawer.residentBytes` and released when the tier goes
to `off`. Bloom intensity 0 drops the bloom passes (`medium` and `high` then have 2 passes) but keeps the textures.
The counts are tested.

**Default pick and override (provisional).** `Drawer.defaultPostQuality()` reads the GPU name (SDL has no memory or
tier query) and parses model numbers: software rasterizers (llvmpipe, lavapipe, SwiftShader) give `low`; **Mali**
`Mali-Gnn` gives `medium` from G76 up (G76 to G79) and from G610 up (G610, G710, G715, G720, ...), `low` before that
(G31, G51, G52, G57, G68, G71, G72, G510, the T series), and Immortalis gives `medium`; **Adreno** 720 and up (7xx
above 719, 8xx) gives `medium`, 6xx and older and the entry 7xx parts (700 to 719: 702, 710, ...) give `low`; PowerVR
and VideoCore give `low`; NVIDIA, Radeon, Apple and Intel Arc give `high`; anything unknown gives `medium`. The parser
is unit-tested on representative device strings (`post.zig`). The game calls it once at boot and may override it from
its own settings. A game that wants one setting for post, lights and 3D, with a player override, uses [Graphics presets](#graphics-presets). **Tiers never switch automatically during a run**: a mid-run switch is the game's `setPostConfig`,
and it only costs the target recreation at the next frame boundary (a change of scale or mip count recreates them).

**Targets and the frame boundary.** The target size is `drawable x scale` (rounded, at least 1; the tiers' scale is 1); the logical
coordinate space and every layer's coordinates are unchanged, and scissors are scaled outwards so a clip never shrinks.
The world target and the bloom mips are created, resized or released only **outside the compose window** (the R1 guard
counts 0 violations): in `render`/`present` before the command buffer opens, in `warm`, and for the first post frame
and a changed swapchain format or resize. Call `warm` with a post frame to create them at boot. The textures are RGBA8
(`assumed`: RGBA16F would need an `SDL_GPUTextureSupportsFormat` check and doubles the bandwidth; bloom therefore clips
at 1.0 and quantizes to 8 bits per level). They count in `Drawer.residentBytes`. R2 sprite materials, particle layers and
Effekseer layers draw into the world target like any world layer; the world target is internal (a game cannot sample it;
`Layer.offscreen` is still the general off-screen target). **Post follows one output size**: there is one target set,
sized to the last output rendered, so a game that renders post frames to two outputs of different sizes alternately
recreates it every frame (the drawer logs this once, after three consecutive recreations).

**Effekseer in a bracket.** The world target is `R8G8B8A8` whatever the swapchain format, and the effects layer draws
with pipelines keyed by the target format. A game that uses post warms its effects for `R8G8B8A8` (the default of
`Manager.warm`) and, only if an effects layer also draws after `.post` on a BGRA swapchain, for the swapchain format
too (`.format`); otherwise the first post frame creates the pipelines mid-frame. An effects layer in a bracket is
covered by `host/tests/efk_render.zig` (full and half scale, built with `-Deffekseer=true`).

**Colour space.** The same as the swapchain today: UNORM, non-sRGB, display-encoded values blended as they are. Every
post operation (threshold, blur, add, LUT lookup, vignette, flash) works on those encoded values; a grade LUT is authored
in display space. Nothing converts to or from linear.

**World versus UI.** Post applies only to the layers between `.post_world` and `.post`. Layers after `.post` (UI, text,
overlays, the profiler overlay) draw on the screen at full resolution and are never filtered, graded or flashed. A frame
that draws its UI first for the drawer's cached-geometry prefix (the combat-bench siege HUD) loses that cache in a post
frame, because the HUD must come after `.post`; the bench's `siege_post` row includes that cost.

**Per-frame cost and the Redmi budget.** Post replaces the screen write of the world with one world-target write, then
the passes below. The bloom levels are small (a level is a quarter of the previous one); the world pass and the
composite are the full-resolution cost, and **the tiers do not shrink the world pass**, so even `low` adds a full-screen
write and a full-screen composite read to the frame. With a typical 1080 x 2400 phone (2.6 Mpx drawable):

| Pass | Pixels | Taps | Expectation on a Mali-class GPU (an estimate, not measured on the Redmi) |
|---|---|---|---|
| world pass | scale^2 x drawable | as today | the world cost as today, plus a tile store to a texture instead of to the swapchain |
| bloom down 0 (prefilter) | scale^2 / 4 x drawable | 5 | the heaviest bloom pass |
| bloom down 1..n-1 | halves each level | 5 | small beyond level 1, but each pass has a fixed tile load/store cost on a tile-based GPU |
| bloom up i | the level's size | 8 + additive blend | read-modify-write: about twice a down pass at the same size |
| composite | full drawable | 1 world + 1 bloom + 2 LUT = 4 | one full-screen pass with 4 fetches and mediump maths; the vignette and flash add ALU only |

The shaders keep to mediump-friendly maths (`#version 310 es`, `mediump` colour, `highp` for coordinates and the LUT
lookup). Each extra pass also costs a tile flush on a tile-based GPU, which is why the tiers cut bloom levels first.
The tier table and the default pick above stay provisional, but the passes are now priced on a Mali-G57 phone
([2D post, lights and shadows on a Mali-G57](#2d-post-lights-and-shadows-on-a-mali-g57)). Measured on
this machine, GPU-bound frame time of horde (400 enemies, 720 x 1440): on the RTX 3060 the target plus composite is
under 0.02 ms at every tier, bloom adds 0.05 ms (`medium`) and 0.10 ms (`high`), and grade, vignette and flash add 0.01
ms or less. On lavapipe (a CPU rasterizer, noisy, no meaning for a phone) the bloom chain costs 6 to 7 ms at `medium`
and `high`. For a pass on a machine without GPU timestamps, price it **differentially**: draw the same frozen frame with the
pass on and off under `gk-ctl profile gpu-sync-on`, which is what `horde --check --post` does.

**Profiler.** `FrameStats.post_passes` (`Stats.post_passes`, the `post_passes` field of `gk-ctl profile`, budget metric
`post_passes`) counts the bloom and composite passes, so `gk-ctl expect post_passes '<=' 6` pins a tier's cost. The
world pass is not counted (it is the pass the frame would have had anyway). Bloom passes count one draw each, and the
composite counts as one draw.

### 2D post, lights and shadows on a Mali-G57

Measured with `tools/perf2d.zig` (GKIT-115.33) on a Redmi phone (Mali-G57, Vulkan, 720 x 1600, 33 to 34 degrees C on the battery sensor, thermal status 0).
The scene is a resss-sized load: a ground of 720 tile sprites, 250 moving alpha sprites, 40 glows that feed the bloom, up to 48
moving point lights and 40 shadow-casting boxes. Each row is the median GPU time of 130 frames rendered back to back (a frame per 60 Hz tick leaves
the GPU idle and inflates every pass), taken from the per-pass timing. Runs differ by about 0.5 ms, so read a difference under 0.5 ms as noise.

| Variant | GPU frame (ms) | Passes (ms) |
|---|---:|---|
| no post, no lights | 4.1 | scene 3.9 |
| post `low` (grade, vignette) | 7.5 | world 3.8, composite 3.6 |
| post `medium` | 13.5 | bloom 5.5 (5 passes), composite 3.9, world 3.9 |
| post `high` | 13.5 | bloom 5.6 (9 passes), composite 3.8, world 3.8 |
| post `medium` HDR | 17.7 | bloom 6.7, composite 6.1, world 3.8 |
| post `medium`, world 360 tall (pixel-art mode) | 3.1 | composite 1.3, bloom 0.8, world 0.4, resolve 0.3 |
| lights only, 0 lights | 5.4 | main pass 5.1 (the world and the multiply), light pass 0.2 |
| lights only, 24 lights | 6.3 | main pass 5.1, light pass 1.1 |
| lights only, 24 lights with shadows | 8.4 | main pass 5.1, light pass 3.2 (2 passes) |
| lights only, 48 lights (32 shadowed) | 10.0 | light pass 5.0 (2 passes), main pass 4.9 |
| post `medium` and 24 shadowed lights | 17.7 | bloom 5.7, world 4.8, composite 3.7, light pass 3.2 |
| post `medium` HDR and 24 shadowed lights | 22.1 | bloom 6.3, composite 5.6, world 4.6, light pass 3.0 |
| post `high`, lights `high`, 24 shadowed lights | 19.8 | bloom 7.1, world 4.7, composite 3.9, light pass 3.8 |

What the ablations say (all with the same scene):

- **A lit frame with post off used to cost a world pass and a plain copy of it.** The copy to the output cost 2.1 to 2.6 ms, so those four rows read
  7.8, 8.4, 10.8 and 12.5 ms. The lit world now draws straight to the output (see [2D lighting](#2d-lighting)): the same pixels, byte for byte on
  the phone, for 2.4 ms less in every row.
- **The chain is texture-tap and bandwidth bound.** The phone does about one full-screen texture tap per nanosecond per
  pixel. A plain copy composite costs 2.4 ms (read and write 4.6 MB each), the LUT grade adds 0.8 ms (two taps), the vignette 0.07 ms,
  the bloom tap 1.7 ms, the light multiply about 1.0 ms. A pass with almost no pixels still costs 0.2 to 0.3 ms.
- **Bloom is the largest single cost.** `bloom_mips` 1, 2, 3 and 5 give 10.1, 13.1, 13.5 and 13.5 ms in the frame. The level 0 up pass (8 taps, read-modify-write, 0.3 Mpx) costs about 2.5 ms and the
  prefilter 1.6 ms. Changing the chain changes the look, so none of this was touched.
- **Shadows cost about 3 times a plain light.** 8 lights add 1.0 ms and 24 add 2.0 ms for the shadow lookup (3 taps at `medium`), and a moving
  light adds the atlas copy pass, 0.2 ms. On the CPU a moving light costs about 60 us in `accept`; a static scene costs nothing.
- **The light target scale matters most among the light settings**: 24 lights cost 1.0 ms at scale 0.5 and 0.4 ms at 0.25.
- **A smaller world is the big lever**: post `medium` at world scale 0.5 is 7.9 ms against 13.5. It is a look change, so it stays the game's
  choice (`PostConfig.scale`, `pixel_height`).
- **The HDR composite** read 8.4 ms before GKIT-115.33 and reads 6.1 ms now (the frame fell from 19.5 to 17.7 ms): neutral 2D tonemap skips the gamma round trip for
  pixels under its shoulder (see [HDR post](#hdr-post)). The rest of the HDR cost is the RGBA16F world (double the bytes read) and the
  NaN scrub.

**Run it.** Desktop: `cd host && zig build perf2d-smoke -- [--mode all|N,N] [--out DIR]` (headless, writes a PNG per variant). Phone: `cd host/tests/perf2d && zig build`
writes `zig-out/dev.gabkit.devrun.apk` (an existing test application id, Fast build with the profiler on, arm64), and `tests/perf2d/run.sh APK [all|N,N] [DIR]`
installs it, runs it and collects the rows, the PNGs and the phone's temperatures. Two runs of the same build give the same PNG bytes, so
a changed pixel shows up as a different file.

**Example and tests.** `zig build horde -- --post [off|low|medium|high]` (window, `--shot FILE.png`, `--video`) draws
additive bright quads on hit enemies that bloom, a grade and a vignette over the field, a flash on a kill and the HUD on
top, crisp; `zig build horde -- --check --post` runs every tier (zero allocation per frame once warm, the pass counts
above, the differential GPU times and draws). `host/tests/post.zig` compares the vignette, flash, grade (identity,
inverted and channel-rotated LUTs, strength) and a CPU model of the whole bloom chain against the GPU pixels, and tests
the UI-after-post rule, the scaled target, target creation and resize at the boundary (including the first post frame),
the tier pass counts, post-off identity, the LUT hot reload and zero allocation. The combat-bench `siege_post` golden is
the siege replay at `medium` (`Rig.usePost`); its baseline field is optional like `siege_materials`. The HUD of a post
frame is drawn after the composite, so it cannot be the cached head-UI prefix and re-uploads its geometry every frame
(about 41 KB per frame in the siege): moving the prefix after the composite is a follow-up, not done.

**2D lighting** (R4) builds on this target and bracket: see [2D lighting](#2d-lighting).

**HDR, tonemap, posterize, pixel-art mode and grain (G3-0)** are in [HDR post](#hdr-post) below.

**Not done.** Automatic tier switching; MSL outputs are
generated and **unverified on Metal**; the head-UI prefix after the composite.

### 2D effects on a phone

`devrun` mode `fx2d` (GKIT-116.19, source `host/tools/devrun/fx2d.zig`) is the worst case of a 2D effects game made only from GabKit's own pieces, so a phone
pass has something real to measure. One frame holds 63 blocks (33 wear a material: cracks, an outline, and two custom shaders in `host/tools/devrun/fx2d/`, an
ember edge `heat.frag` and a ward shell `ward.frag`), 30 shots with stretched additive comet trails, 30 critical hits (stretched pill sparks, a ring and a glow, all
`host.particles.shapes`), 3 beams, 4 lightning bolts, 2 aim lines and 2 polylines, 63 block counts and 30 damage numbers as `host.WorldText` labels with an age,
a reward flight of 8 icons with its counter, and 128 sprite debris pieces on the instanced `ParticleLayer`. Every part is a pure function of the clock, so
a frame is the same on any run. The material alternation is on purpose: the blocks are drawn in painter order, so each material block is its own run.

`fx2d` is a timed job (offscreen, one row per variant). `fx2d-live` presents to the real window in portrait, and `gk-ctl --adb dev.gabkit.devrun call fx2d.set KEY=VALUE ...` changes
`blocks`, `trails`, `crits`, `debris`, `materials`, `beams`, `text`, `reward` (0 or 1), `labels` (how many block numbers the text draws; unset, one per block), `kinds` (materials allowed: 1 heat, 2 cracks, 4 outline, 8 ward) and `scale`. `get fx2d` reports the
counts and the scene's own build time. The profiler scopes `fx2d.build`, `fx2d.particles`, `fx2d.beams`, `fx2d.text` and `fx2d.blocks` split the scene's CPU.

**Phone** (Redmi, Mali-G57, Vulkan, 720 x 1600, battery 34.5 to 35 degrees C, `gk-ctl gpu` 120-frame medians after 240 settled frames, presented with vsync, taken before `uncap-on` worked on the phone, so the clock was down:
[dev-loop.md](dev-loop.md#measuring-gpu-time)). `CPU` is the profiled frame CPU (build, prepare, staging, encode); `submit` is another 2.0 ms on this phone for any frame, an empty one
included, so it is not a cost of the scene. The GPU `busy` ratio is 0.3 to 0.4, so the clock is down: read a difference under 0.5 ms as noise. A profiler build now presents with MAILBOX
after `gk-ctl profile uncap-on`, which keeps the Mali busy and its clock up (this scene: `busy` 0.99 and a GPU frame of 5.5 ms instead of 6.0 in 0.2.2 stage 6; another OEM compositor may still pace MAILBOX); new phone rows should say whether they ran with it.

| Variant | GPU (ms) | CPU (ms) | Draws | Vertices | Copied (KB) |
|---|---:|---:|---:|---:|---:|
| the full scene | 6.3 | 4.9 | 59 | 5,500 | 436 |
| materials off (every block default) | 6.4 | 4.3 | 4 | 5,500 | 434 |
| no particles, shapes or beams (blocks, text, debris) | 4.6 | 2.2 | 58 | 1,000 | 82 |
| no text | 6.5 | 4.1 | 58 | 4,200 | 335 |
| no debris | 6.1 | 4.5 | 58 | 5,400 | 423 |
| 63 blocks, default material | 2.5 | 0.7 | 1 | 250 | 20 |
| 63 blocks, the four materials | 4.0 | 1.6 | 56 | 280 | 22 |
| 63 blocks, heat only (9 blocks) | 3.0 | 1.0 | 19 | 250 | 20 |
| 63 blocks, cracks only (10 blocks) | 2.9 | 1.1 | 21 | 250 | 20 |
| 63 blocks, outline only (13 blocks) | 3.3 | 1.1 | 26 | 250 | 20 |
| 63 blocks, ward only (6 blocks) | 2.7 | 0.9 | 13 | 280 | 22 |
| 30 trails alone | 1.8 | 2.2 | 1 | 2,540 | 199 |
| 30 crits alone | 3.1 | 1.6 | 1 | 720 | 57 |
| beams alone | 3.0 | 1.1 | 1 | 690 | 54 |
| 128 debris alone (instanced) | 1.2 | 0.7 | 1 | 0 | 4 |
| the text alone (63 block numbers, variant `text only`) | to measure on the phone | to measure on the phone | | | |
| an empty frame (clear only) | 0.6 | 0.5 | 0 | 0 | 0 |

The `text only` variant drew nothing before 0.3.0 (its labels came from blocks, crits and the reward flight, all off), so the former "text alone" row was an empty frame: it read 0.6 to 0.7 ms, the same as the clear. The variant now draws the block numbers alone (`Options.labels`), and its row waits for a phone run.

Rows are not additive: the GPU floor of a busy frame is above an empty one. **Desktop** (RTX 3060, offscreen 720 x 1600, under `gk-bench-lock`): the full scene is 0.08 ms GPU,
0.21 ms wall p50, 0.05 ms prepare, 0.02 ms encode and 0.11 ms to build, 59 draws, 5,488 vertices, 433 KB copied.

What the scene says:

- **It fits a 60 Hz frame.** 6.3 ms GPU and 4.9 + 2.1 ms CPU leave about 9 ms of a 16.7 ms frame, so a game with this load has room at 60 Hz on this phone (a hotter phone clocks lower).
- **The CPU is build and prepare, in about equal parts.** The scene's own build is 2.4 ms (particles 1.0, text 1.1, beams 0.15, blocks 0.02), prepare 1.1 ms for 1,500 quads, encode 1.0 ms. A shape costs
  one 80-byte vertex (320 bytes a quad, 436 KB a frame); one stateless particle costs about 2 us and one world-text label about 10 us. None of them is waste to remove.
- **A material run costs one draw and one uniform push.** The 55 extra draws of the block materials cost 0.67 ms of encode (about 12 us each) and 1.5 ms of GPU against plain blocks.
  Blocks that do not overlap can be drawn grouped by material, which brings 56 draws down to a handful: a game choice, since GabKit keeps painter order.
- **Shapes and beams are fill bound, not vertex bound.** 30 crits (a glow and a ring each, about 720 vertices) cost 3.1 ms GPU, more than 30 trails with three times the vertices.
  The quads are tight and oriented, so the overdraw is the glow and ring areas themselves.
- **The outline material read its taps under opaque pixels.** `sprite-material.frag` ran 8 taps per ring for every pixel of the sprite, where a covered pixel gets no ring. It now skips them when
  the pixel is opaque (the glow already did). Pixels are identical (every scene shot and the drawer tests match byte for byte). On the phone, 63 blocks with the outline on 13 of them went from 4.6 to 3.1 ms GPU
  in the outline-only variant of an interleaved A, B, A, B install run (4.5, 4.7 before and 3.1, 3.1 after), all four materials from 5.0 to 4.0 ms, and the full scene from 6.6 to 6.3 ms (6.59, 6.55 before and 6.24, 6.29 after).
  CPU did not change.

### HDR post

Everything here is opt-in and neutral at its defaults: a game that sets none of it gets the RGBA8 chain above, byte for
byte (horde default, `--post`, `--lights`, `--lights --post`, controls-demo and mask-demo shots and the combat-bench
relay, siege, siege_materials, siege_post and siege_lit goldens are unchanged; the frame digest hashes the new data
only when it is in use).

```zig
try drawer.enableLighting(.{ .quality = .medium });
try drawer.enablePost(.{ .quality = .medium, .hdr = true, .pixel_height = 360 }); // at boot: builds the RGBA16F pipelines too
// every frame, inside the post bracket:
.{ .post = .{
    .exposure_ev = 0,                                 // stops; scales the world and the bloom before the tonemap
    .tonemap = .auto,                                 // .auto (= neutral_2d with HDR, none without), .none, .neutral_2d, .pbr_neutral, .agx, .agx_punchy
    .bloom = .{ .threshold = 0.6, .knee = 0.3, .intensity = 1.2 },
    .posterize = .{ .levels = 12, .dither = 0.9 },    // levels per channel (2 to 256); dither 0 to 1 of the 8 x 8 Bayer pattern
    .grain = .{ .strength = 0.012, .seed = frame_index },
    .subpixel = .{ cam_x - @floor(cam_x), cam_y - @floor(cam_y) },
} },
```

**HDR world target.** `Config.hdr = true` makes the world target, the bloom levels and the light target RGBA16F, so
values above 1 survive until the tonemap: stacked additive sprites, lights that brighten, emissives. Only the `medium`
and `high` tiers run it (`low` drops it like it drops bloom). The drawer asks `SDL_GPUTextureSupportsFormat` for
RGBA16F as a colour target and as a sampler; a GPU that cannot do both **falls back to RGBA8**: the request is accepted,
the targets and pipelines stay RGBA8, lights clamp at 1 again, and `Tonemap.auto` is `none`. `Drawer.hdrActive()` says
what the last frame got. Vulkan makes linear filtering and blending of RGBA16F mandatory and Metal always has them, so
the fallback is for unusual drivers; it is tested by forcing `drawer.post.support` off. A GPU that accepts the format but
refuses the RGBA16F pipelines takes the same road: `enablePost` / `setPostConfig` / the frame boundary log once, mark
RGBA16F unsupported and the game keeps rendering in RGBA8 (the build never fails the call; the test forces it with
`Drawer.fail_hdr_build`).

Building the HDR pipelines costs a second pipeline set (sprites, glyphs, instanced, particles, materials, masks, lights
and the bloom chain, all in RGBA16F). They are built at `enablePost`, or at `setPostConfig` when the game is not
composing, or at the next frame boundary when `setPostConfig` was called while composing; never mid-frame, and nothing
is built for a game that never asks for HDR. Registered materials and masks are added to the HDR set as they are to the
others. `warm` binds the set on its own 1 x 1 RGBA16F target.

**Effekseer in an HDR world.** Effekseer builds its pipelines lazily per target format, so an effects layer inside the
post bracket would create its first RGBA16F pipeline mid-pass (an R1 violation). The drawer cannot warm another module's
layer, so the game does, once, after `enablePost` and before the first frame:
`manager.warm(effects, .{ .format = drawer.postWorldFormat() })` (RGBA16F when HDR is granted, RGBA8 after a fallback).
Effects layers after the `post` layer draw on the screen and want the screen's format as before, so a game with both warms
both formats.
With `manager.listenFormats()` (docs/effects.md) the drawer's format listener does this warm at the frame boundary after HDR turns on, and for the swapchain's format once it is known. The Effekseer renderer reports a pipeline it creates mid-frame to the guard (`Guard.pipelineCreationLazy`: it
counts in `gpu_counters.violations` but never panics, inside the compose window and while the frame's command buffer
records, which is where `Drawer.present` draws external layers after it has closed the window). `host/tests/efk_render.zig`
(built with `-Deffekseer=true`) draws an effect in an HDR world and checks that no pipeline is created and nothing counted
when warmed, and that the same frame without the warm creates one and counts one, both with the window open and with only
the recording flag set.

**UI particles and masks in HDR.** The unmasked UI particle pipelines are part of every pipeline set, so they exist in the
RGBA16F set from the start. The masked ones (`Set.initMaskedParticles`) are built lazily for the RGBA8 set at the first
frame boundary with a masked particle command, and the same call builds them for the RGBA16F set when it exists (and
`buildHdr` builds them when masked particles were already in use). A UI layer with particles inside a `post_world` bracket
draws through them like any other layer; `host/tests/drawer.zig` checks plain and masked particles in an HDR bracket
against the RGBA8 one.

**Brightening lights.** With HDR the light target is RGBA16F and not clamped, so `lit = albedo x (ambient + sum of lights)`
and a sum above 1 brightens past the albedo (a light with `intensity` 2.6 does). Without HDR the multiply is as it was in
R4: the target clamps at 1 and a light cannot brighten. Sprite (cookie) lights carry their intensity in an 8-bit tint, so
under HDR an intensity above 1 draws the cookie again for each whole step plus the remainder (additive blending sums
them; at most 8, one extra draw per step); without HDR it clamps at 1. The light pass and the multiply are otherwise unchanged; set
`exposure_ev` to put the overall level where you want it.

**Tonemap.** All of them run on linear light: the (display-encoded) world value is decoded with gamma 2.2, mapped, and
encoded again. They are written from the published descriptions, not copied:
- `neutral_2d` (what `auto` is under HDR): Khronos PBR Neutral without its toe offset. The offset (0.04, a Fresnel term of
  PBR specular) darkens every colour of sprite art, which has no specular; without it the curve is the identity below
  the shoulder start (0.76 in linear light, 225 as an encoded byte) and only the highlights roll off towards white and
  desaturate a little. So an unlit sprite looks as it does without HDR, and a light that pushes it over 1 compresses
  instead of clipping.
- `pbr_neutral`: the exact Khronos PBR Neutral (the formula in the Khronos PBR Neutral Tone Mapper specification),
  offset included: for 3D, where the term belongs.
- `agx` and `agx_punchy`: an AgX-style pipeline after Troy Sobotka's AgX (the published inset matrix, a log2 encode over
  -12.47 to +4.03 stops, our own two-segment sigmoid with the 0.18 -> 0.5 pivot, the inverse as outset matrix; punchy adds
  power 1.35 and saturation 1.4). Close to Blender's AgX, not identical (the contrast curve differs). It maps 1.0 to
  about 0.74 and lifts the shadows, so it wants `exposure_ev` around +0.5 to +1 for sprite art.
- `none` clamps (the legacy behaviour).

What each does to a grey, as bytes (display value in, byte out; `reference` in `src/gpu/post.zig` has the same maths and
the tests compare GPU pixels with it):

| display in | none | `neutral_2d` | `pbr_neutral` | `agx` | `agx_punchy` |
|---|---|---|---|---|---|
| 64 | 64 | 64 | 37 | 82 | 55 |
| 128 | 128 | 128 | 117 | 135 | 108 |
| 191 | 191 | 191 | 184 | 167 | 144 |
| 225 (the `neutral_2d` shoulder) | 225 | 225 | 220 | 179 | 158 |
| 255 (white) | 255 | 241 | 239 | 188 | 169 |
| 1.5 (383) | 255 | 251 | 251 | 215 | 202 |
| 4.0 | 255 | 255 | 255 | 255 | 255 |

Pure white sprite pixels (255) end at 241 under `neutral_2d`: the curve has to leave room above them for HDR values, so
whites dim by 5 percent, and it only approaches 1 (+0.08 EV gets white to about 242 and +0.5 EV to about 247, never back to 255). `none`
keeps white exact; take it where white must stay white.

**Non-finite values.** The composite and the bloom prefilter scrub the HDR world first: NaN becomes 0 and values clamp
to 65000 (4096 for bloom, so the additive up chain cannot overflow RGBA16F). A material that outputs Inf or an
overflowing light sum (RGBA16F tops out at 65504) therefore shows as white, or black for NaN, and never spreads as black
squares through the bloom mips. NaN and Inf are found by their bit patterns (`floatBitsToUint`), not `isnan()`: SDL
compiles Metal shaders with fast-math, which may assume no NaN and fold `isnan()` away. The bloom prefilter for an RGBA16F
world is its own shader (`post-down-first-hdr.frag`, the same source with `-DHDR`), and the composite takes the scrub and
highp path only when the world is RGBA16F, exposure is set or a tonemap is on (`Params` `grade.w`, `look`): an RGBA8 world
with none of those runs the legacy mediump code exactly as before, so every 2D game keeps its bytes (checked on an RTX
3060: horde `--post`, `--post medium`, `--post high --lights high`, `--lights --post`, the controls and mask demos are
identical to the previous host). The uniform block and the tonemap maths are `highp`, so a frame-index seed or `2^ev` does
not lose precision on a mobile GPU that loads `mediump` uniforms as fp16.

**Composite order.** bloom add (the world plus the bloom level), then exposure, then tonemap, colour grade
LUT (display space, so existing LUTs keep working), vignette, flash, grain, posterize + dither, output. The grade,
vignette and flash parameters are the ones above, unchanged. `Grade.nearest` snaps to the nearest LUT cell (a palette
LUT then maps every pixel to one palette entry) and `Grade.dither` offsets the lookup by the Bayer pattern first.

**Posterize and dither.** `levels` per channel, optionally with an 8 x 8 Bayer ordered dither (`dither` 0 to 1 scales
how much of the pattern offsets the rounding). The pattern is a function of the pixel in the pass it runs in, never of
time or the camera, so it does not swim. `Posterize.origin` shifts it; add the camera's whole position in low-res
pixels (mod 8 is enough) to pin it to the world instead of the screen. Posterize 8 to 32 levels with a dither around 0.5
to 1 is the pixel-art look.

**Film grain.** `Grain.strength` is the peak-to-peak amplitude in 0..1 colour units, added before the posterize; the
noise is a lowbias32 hash (Chris Wellons, public domain) of the pixel and `seed`, so a frame is reproducible from its
frame index. One hash per pixel; `low` has no grain.

**Pixel-art mode.** `Config.pixel_height = 360` (16 to 8192; not together with `scale`) makes the world target that tall
(the width follows the drawable's aspect and is rounded up to cover it: 640 x 360 visible texels for 1920 x 1080, 162 x 360
for 1080 x 2400) plus **one overscan texel on the right and the bottom** (641 x 361 and 163 x 361), and adds one pass. The
world and light passes draw in a logical size larger than the drawable by that texel (layer units stay drawable pixels), so
a layer drawn past the right or bottom edge of the screen is in the target. The chain then runs at the low-res size into an RGBA8 look target (the **resolve** pass, the composite shader), so
posterize and dither work on low-res pixels, and the primary pass only draws the **sharp-bilinear upscale**: inside a
texel it reads the texel's centre (nearest, integer scale gives crisp pixels), across the seam it blends over exactly one
screen pixel, so non-integer scales stay sharp without shimmer. World layers still draw in drawable pixels (layer units),
like at any `Config.scale`; `drawer.postPixelScale(w, h)` returns the layer units per low-res pixel
(`post.pixelScale(config, w, h)` without a drawer; it is the logical size over the target size, a hair off
`out / visible` when the scale is not a whole number, which is the number to snap the camera to). The mode is off when the drawable is not taller than `pixel_height`.

**Sub-pixel camera.** Snap the camera to a whole number of low-res pixels (draw the world relative to
`floor(camera)`) and pass `camera - floor(camera)` as `Params.subpixel`, in low-res pixels: the upscale slides the image
by it (0 to 1, clamped; positive moves the picture left and up, and the overscan texel is what it slides into view, so the edges show
real picture and never a repeat), so a slow pan moves smoothly instead of in jumps of one low-res pixel,
and the dither stays on the low-res grid. The demo's `--check` pans a block by a quarter pixel per step through several
snap boundaries and asserts its world position stays within 0.6 screen pixels (it measures 0.00), and that blocks entering
through the right and bottom edges sit where the camera says, to a pixel (the overscan). Lights positioned in
the same snapped space move with it. Normal-mapped sprite lights (`nearestLights`) compare against `gl_FragCoord` and
are not handled in pixel-art mode, like under `Config.scale` below 1.

**Tiers and cost.** The tiers stay as the table above; HDR, grain and pixel-art mode add to them:

| Tier | HDR | Bloom | Posterize / tonemap | Grain | Extra passes and memory |
|---|---|---|---|---|---|
| `off` | no | no | no | no | none |
| `low` | no (dropped) | no | yes | no | +1 resolve pass in pixel-art mode |
| `medium` | opt-in | 3 levels | yes | yes | RGBA16F world and bloom levels take 2x the bytes of RGBA8; +1 resolve pass in pixel-art mode and one RGBA8 look target of the world's size |
| `high` | opt-in | 5 levels | yes | yes | as `medium` |

**Cost of the tonemap.** Neutral 2D (the `auto` tonemap of an HDR world) is the identity below its shoulder, so the composite returns a pixel whose brightest channel is under 0.88 (encoded) without the gamma round trip of six `pow` calls. Pixels above it take the full path. The result is the same to a rounding step: on the phone scenes 34 and 113 of 1,152,000 pixels differ, by 1 of 255 in one channel.

Posterize, tonemap, exposure and grain are branches on uniforms inside the one composite pass: zero extra passes, a few
ALU operations (the AgX path has one `log2`, three `pow` and two 3 x 3 products per pixel; PBR Neutral a division).
RGBA16F halves the fill rate of the world pass on bandwidth-bound mobile GPUs and doubles the tile store, which is why
the low tier drops it. A 360-tall world is much cheaper than a full-size one (a 1080-tall drawable is 9x fewer world
pixels at 360), so the pixel-art mode is a net saving on every tier that uses it. The Mali-G57 prices are in [the 2D passes on a phone](#2d-post-lights-and-shadows-on-a-mali-g57); on
the demo (1280 x 720, 640 x 360 world, three lights per 210 texels, medium) lavapipe renders a frame in about 20 ms.
The RTX 3060 bench is the owner's.

**Example and tests.** `zig build hdr-demo -- --shot FILE.png` renders one frame (t = 3 s) of `--variant NAME` and one
`FILE-<variant>.png` per variant (`ldr`, `hdr-none`, `hdr-neutral2d` (the default, `auto`), `hdr-neutral`, `hdr-agx`,
`hdr-agx-punchy`, `hdr-neutral2d-clean`): a dark stone hall, torches, crystals and orbs with brightening lights, emissives that bloom,
posterize 12 + dither + grain at 360 px tall. `--video FILE.mp4 --seconds S` pans the camera at 9 low-res pixels a second
at 60 fps. `--check` (wired into `zig build test`) asserts the headless pass counts and digests, that HDR lights brighten
the frame past the LDR path, the tonemaps, posterize levels, the smooth pan, and zero allocation and zero new targets
per frame. `host/tests/post.zig` compares the GPU pixels with CPU references for values above 1 through every tonemap, the
brightening light sum, posterize levels and the Bayer dither, the sharp-bilinear positions across a texel seam at
sub-pixel offsets, dither stability under a sub-pixel shift, grain determinism, the RGBA8 fallback, config validation, the
boundary rule for HDR set while composing, the overscan edges, `auto` against LDR for unlit art, the Inf and NaN scrub, the
failed-build fallback, materials and masks registered after HDR, HDR toggled off and on, cookie lights above 1, and zero
allocation. The unit tests in `src/gpu/post.zig` cover tier gating,
sizes, the Bayer matrix and the formulas.

**3D.** This is the first step of G3 (real 3D, milestone G3-0 of the G3 roadmap): the 3D renderer will draw
into the same HDR world target and go through this chain, so a 3D game and a 2D game share tonemap, grade and
pixel-art upscale (G3-1 did this: [3D scenes](#3d-scenes)).

### Post-processing hooks

Hook functions fail with two closed error sets, never `anyerror`: `accept` with `hook.AcceptError` (`error{OutOfMemory}`, the payload write) and `ensure`, `resize`, format `notify` and an external layer's `reserve`, `prepare`, `draw` with `hook.Error` (the GPU creation and submission names, `EffectUnavailable`, `EffectFailed`; `hook.narrow(err)` maps any other name onto `EffectFailed` and logs it once). The names are listed in `host/src/gpu/hook.zig`.

**External layers** (`gpu.ExternalLayer`, docs/effects.md): the optional `VTable.reserve_frame(owner, ExternalLayer.ReserveFrame)` runs in place of `reserve`
after the frame slot's fence was waited. `ReserveFrame` is `{ device, drawer_id, slot }`: the drawer's SDL device, its identity (`gpu.DrawerId`, the
`Drawer.id` that `Drawer.init` hands out from a process-wide counter, never reused within a run; compare it with the one the owner was bound to) and the
frame slot. **Breaking:** it took `(owner, *const Drawer, frame_slot)`. Migrate `drawer.device.handle` to `frame.device`, a stored `*const Drawer` to its
`Drawer.id` compared with `frame.drawer_id`, and `frame_slot` to `frame.slot` (docs/migrations/0.1.0.md, section 5).

A game or a module (like `gk_env3d`) adds fullscreen passes to the post chain without the renderer importing it: `PostParams.effects` lists
`gpu.PostEffect`s (`{ owner, settings, tag, vtable, stage, order }`). Nothing is added to the renderer for an effect; an empty list (the default) adds no pass, no
target, no digest value, and the frame is byte for byte what it was. The renderer's own bloom and depth of field are effects of this API too (below), and a game
can replace the composite ("Replace the composite", at the end of this section).

**Stages.** The chain is the world pass, **`hdr_scene`** (the built-in depth of field first, then the game's effects, the built-in bloom last), **`hdr_pre_composite`**, the composite,
**`ldr`**, the pixel-art upscale (or, with a `final` effect, the upscale or copy to the drawable's size), **`final`**, then every layer after the bracket (the UI), then the **frame** stage ([Frame transitions](#frame-transitions)).

| Stage | Reads and writes | Why there |
|---|---|---|
| `hdr_scene` | the world colour, world target size, RGBA16F (HDR) or RGBA8 | before the built-in bloom (it has the last `order` of the stage), so the bloom follows a distortion or a tint; after the built-in depth of field (the first); not seen by the 2D lights' multiply (inside the world pass) |
| `hdr_pre_composite` | the same | after the bloom's passes, before the composite: the composite (exposure, tonemap, grade, vignette, flash, grain, posterize) still applies |
| `ldr` | the tonemapped RGBA8 picture at the drawable's size (the low-res world's size in pixel-art mode) | after the composite; the composite then draws into the RGBA8 look target in place of the primary target, at the same size and with the same grain and dither as without effects, and the primary pass copies it 1:1 |
| `final` | RGBA8 at the drawable's size | the post bracket's final world image: after the pixel-art upscale, below any UI layer drawn after the bracket (the UI is not in it). Outside pixel-art mode it shares the `ldr` targets; in pixel-art mode a scaling pass runs first. The frame stage below is the one that sees the UI |
| `frame` (`Stage.frame`) | RGBA8 (or the swapchain's format) at the drawable's size: the whole frame, UI included | after the last layer; listed on `Frame.frame_effects`, not on `PostParams.effects` (see [Frame transitions](#frame-transitions)) |

Within a stage effects run by `order` (lower first), then list position. The composite stays one fused pass; effects run around it, never inside it.

**Targets.** The drawer owns the ping-pong targets per format and size and creates them only for a stage that has an effect: the world target and a
partner of its format (`hdr_*`), the look target and an RGBA8 partner (`ldr`, and `final` outside pixel-art mode; at the drawable's size, or the low-res
world's in pixel-art mode), two drawable-sized RGBA8 targets (`final` in pixel-art mode). An effect reads
`PassParams.input` and writes `PassParams.target`, never the same texture, and writes every pixel. A target made
for a stage stays while the stage is used or nothing is (an effect that comes and goes does not rebuild them); a change of mode (pixel-art toggled) releases the
ones no stage needs any more. `PassParams.format` and `format_slot` follow the targets actually used and are authoritative over `AcceptParams.format_slot`.
An effect with targets of its own (the bloom's levels) makes them in `resize`, below.

**Lifetime.** `PostParams.effects` and the settings its effects point to are read during the `render` or `present` call that takes the layers (while
composing), and not after: they need to outlive that call only, like `Scene3d.effects`. The payload `accept` writes is kept by the drawer for the frame
(a `warm` frame draws it again). It is plain data (no pointers or handles): the digest hashes its bytes.

**The module.** A module declares `pub const Settings`, and `accept`, `ensure`, `draw`; `hookpost.vtableOf` checks the declarations at compile time
and builds the vtable (`hookpost.effect(M, owner, settings, stage, order)` is the list entry).

- `accept(owner, settings, *const AcceptParams, PayloadWriter) !bool`: while composing, CPU only. Sanitize the settings (clamp, replace non-finite
  values, guard every division and normalize the shader does), write the record with `PayloadWriter.put`, return false to draw nothing.
- `ensure(owner, *const EnsureParams) !void`: called from `Drawer.preparePostEffect`; build the pipelines for the format slots in `EnsureParams.formats`
  (`hookpost.FullscreenPipes` keeps one per slot). Never called while a frame records.
- `draw(owner, payload, *const PassParams) bool`: while encoding, outside a pass. Open a pass on the target (`hookpost.begin`), draw, return true;
  return false when it could not (the chain keeps its texture).
- Optional `resize(owner, *const ResizeParams) !void`: at the frame boundary (`Drawer.ensurePost`, and `preparePostEffect` when it is given a drawable), after the
  post targets are made, for every effect the frame accepted: `size`, `format` and `format_slot` of the stage's picture (the numbers `draw` will get), `hdr`,
  `pixel_art`, the drawable's size. Make, resize or release the effect's own textures here (compare with what you hold: it is called every frame); GPU creation is
  allowed (it is the boundary), and `draw` creates nothing. Its textures are the effect's: it releases them in its own `deinit`. A **`size` of `{ 0, 0 }` means release**:
  it is sent once, when the drawer releases the post targets, to the effects the frame lists. That is post going off (or the off tier) with no 2D lights on: while 2D lights stay on, the world target is kept, and so are the effects' textures. An effect that only declines in `accept`
  (an intensity that touches 0, a pulse, a fade) keeps its textures, so nothing is freed and made again at gameplay boundaries. An owner that stops listing its effect,
  or a game that drops its post layers when post goes off (so no effect is listed on the release frame), releases in its own `deinit`. Release must be idempotent (it can come twice when the effect is listed twice, and after a `deinit`). A game-owned `Bloom` releases on it. `ResizeParams.settings` is the effect's settings of the frame. A game effect whose
  `resize` fails is logged once and skipped for the frame (counted in `Stats.post_effects_skipped`), never a failed `present`; so is the built-in depth of field when its half-size textures cannot be made (it logs and skips the blur), and only the built-in bloom's failures stay errors.
- Optional `pub const passthrough = true`: the effect keeps the chain's picture. Its `draw` writes targets of its own, `PassParams.target` is `input` (never write a
  texture you also read: `beginOn` asserts it), the chain does not advance, and no second target is made for it. The bloom is one. Only the `hdr_*` stages have a
  picture to keep: `preparePostEffect` refuses a passthrough effect at `ldr` or `final` (`error.PassthroughOffWorld`) and a frame drops it from the chain (the frame is the one without it) and counts it in `Stats.post_effects_skipped`.
- `PayloadWriter.declarePasses(n)` (in `accept`): the render passes `draw` records, when more than one (counted in `Stats.passes`, `post_passes`, `draws`);
  default 1.

**Passes, depth, the bloom slot.** `hookpost.beginOn(p, texture, load)` opens a pass on a texture of the effect's own (`Load` is `.dont_care`, `.load` or
`.{ .clear = rgba }`; `begin(p)` is `beginOn(p, p.target, .dont_care)`) and counts it in `PassParams.ctx.passes`; one effect records as many as it declared. A `load` pass
on a level it wrote before blends onto it (`FullscreenPipes.blend`, `hookpost.additive_blend`). `PassParams.depth` is the scene depth of a `hdr_*` effect at the world
target's size when **the effect's own bracket's** 3D scene kept it, for depth of field, soft particles or `Scene3d.keep_depth` (read-only; null in another bracket of the frame and otherwise: check it). `hookpost.publishBloom(p, texture, intensity)` fills the **bloom
slot**: the composite adds that texture, once, at that intensity, as it adds the built-in bloom's level 0 (the last effect to publish wins, and publishing is for the `hdr_*`
stages). The built-in bloom comes last in `hdr_scene`, so it stands down (draws nothing, records no pass) when an effect before it has published; the GPU stats count what was
recorded (a headless drawer's counts are predictions: it cannot see the bloom stand down). An effect that wrote no slot leaves the composite without a bloom.

**The built-in bloom and depth of field.** `PostParams.bloom` and `Scene3d.dof` are sugar: while composing the drawer appends the effects of `host/src/gpu/defaults/bloom.zig`
(`gpu.bloom_effect.Bloom`, `hdr_scene`, `order` maxInt, `passthrough`: the prefilter and downsamples, the additive upsamples, then `publishBloom` of level 0; it
declares `2 * levels - 1` passes, as the fixed chain had) and `defaults/dof.zig` (`gpu.dof_effect.Dof`, `hdr_scene`, `order` minInt: over the world colour and the
scene depth, writing the chain's partner target: one pass at the `high` level, three at `medium` and four at `low`, with two half-size targets of its own for those two, docs/3d.md "Depth of field"). They import only the public hook files (`hook.zig`, `hookpost.zig`; a test enforces it), draw the same shaders with the same
numbers and give the same picture byte for byte, and are not counted in `Stats.post_effects`, `post_effects_skipped` or the digest (their settings are in it already).
Their pipelines and targets follow the same rules: the bloom's with `enablePost`, the depth of field's with `prepareDof` or its first frame; `resize` follows the
drawable, `Config.scale`, `Config.pixel_height` and HDR at the boundary. The bloom's levels are sized from the tier (`Config.bloom_mips`) whenever post is on, so a bloom
that fades in later finds them made (and `warm` covers it); they are freed when the tier, `Config.effects.bloom` or the off tier drops the bloom. `Drawer.warm` binds the
built-ins' pipelines, then calls the `warm` hook of every registered game effect (below, "Warm").

**Retune or replace.** To retune, keep `PostParams.bloom.intensity` at 0 and put a `gpu.bloom_effect.Bloom` of your own in `effects` with your `Settings` (a game-owned
`Bloom` is the sugar, byte for byte: the identity test). To replace, leave the intensity at 0 and put your own effect in `effects` that publishes the bloom slot:
`gpu.post_examples.QuickBloom` is a one-level bloom with a texture of its own made in `resize`, a prefilter pass and `publishBloom`. Keeping `PostParams.bloom.intensity` above 0 as well changes nothing: the built-in bloom stands down for the effect that published first. A game-owned `Bloom` is
**not tier-gated**: it matches the sugar only when its `Settings.levels` is the tier's count (`postfx.mipCount`), and the stats count its declared passes as given.

The depth of field is retuned or replaced the same way. Leave `Scene3d.dof` null and set **`Scene3d.keep_depth`** on the bracket's scene: the scene keeps its depth for
the bracket's `hdr_*` effects (`PassParams.depth`) and no built-in effect is added (docs/3d.md "Depth of field"). To retune, list a game-owned `gpu.dof_effect.Dof` whose
`Settings.uniform` is **`gpu.dof_effect.uniformFor(camera, settings, size, .{ .target = drawer.worldLayerPixels(w, h), .viewport = scene.viewport })`**: the scene's
`camera`, a `Dof3d`, the world target's physical size (`drawer.worldPixels(w, h)`, what `AcceptParams.size` will be) and where the scene sits in the layer units it draws
in. It is the function the sugar uses, so the picture is the sugar's byte for byte (the identity test). To replace, list your own effect that reads `PassParams.depth`.

```zig
var dof: gpu.dof_effect.Dof = .{};                       // the game owns it: dof.deinit(device) at shutdown
var settings: gpu.dof_effect.Dof.Settings = .{};          // stable address: the effect reads it when the frame composes
const fx = [_]gpu.PostEffect{dof.effect(&settings)};
// the uniform follows this frame's camera and drawable size: set it before preparing, so the half-size targets of `my_dof.quality` are made then,
// and again every frame before composing. One level per owner per frame: do not list one `Dof` in two brackets with different levels.
settings.uniform = gpu.dof_effect.uniformFor(camera, my_dof, drawer.worldPixels(w, h), .{ .target = drawer.worldLayerPixels(w, h) });
try drawer.preparePostEffect(fx[0], .{ .drawable = .{ w, h } }); // once, at a frame boundary (again after a resize)
// layers: .post_world, .{ .scene3d = .{ .camera = camera, ..., .keep_depth = true } }, .{ .post = .{ .effects = &fx } }
```

`uniformFor` depends on the camera and the drawable size, so compute it each frame from that frame's `camera`, `w` and `h`; a uniform kept from
an earlier frame blurs by the old camera. `keep_depth` is dropped outside a `post_world` bracket and when post-processing is off (a lights-only
bracket), so the effect then gets no depth.

**Prepare.** `try drawer.preparePostEffect(effect, .{ .drawable = .{ w, h } })` at a frame boundary (`error.PostPreparedWhileComposing` while composing) builds the
HDR pipelines when the config asks for HDR, runs `ensure` and makes the stage's targets for a drawable of that size (`.{}`: they are made at the first
frame that draws the effect, at its boundary). Call it again after the swapchain format is known if the first call ran before the window's first frame. An
effect that was not prepared is skipped and counted (`Stats.post_effects`, `Stats.post_effects_skipped`), never created while a frame records.

**Warm.** An effect module may declare `pub fn warm(self, hookpost.WarmParams) hookpost.Error!void` (`VTable.warm`, optional). `preparePostEffect` and
`prepareFrameEffect` register an effect that has one, by owner and vtable (the same pair again is a no-op; an effect without `warm` takes no entry), in a fixed registry
of `Drawer.effect_registry_capacity` (32) entries, allocated with the drawer and never grown. `Drawer.warm` then calls each registered effect's `warm` once in every pass
where it binds the built-in effects' pipelines: one per format slot (RGBA8, the swapchain's when it is not RGBA8, the HDR world's once HDR is on) of every command buffer
it warms, so SDL tracks the effect's resources on each pooled buffer as it does the built-ins'. `WarmParams` is that open pass on a 1 x 1 target, its `format` and
`format_slot`, and a nearest clamped `sampler`: bind the slot's pipelines (`FullscreenPipes.bindAll(p.pass, p.format_slot)`) and sample your own textures; draw nothing,
create nothing, leave the pass open. An error from `warm` fails `Drawer.warm`. **The game calls `drawer.forgetEffect(owner)` before it frees a post effect it prepared**
(it removes every entry of that owner; a no-op for an owner never registered; `Drawer.deinit` needs nothing). For a frame effect `releaseFrameEffect` is enough: it
forgets the owner's warm entries too. A prepare that fails (`ensure`, a reserve, `resize`) leaves no warm entry it added, so an effect whose prepare failed may be
freed at once (a frame effect still needs its `releaseFrameEffect`, since the drawer remembers it to retry `ensure`). Neither `forgetEffect` nor a prepare may run
inside a `warm` hook (a debug assertion). `FullscreenPipes.bindAll(p.pass, p.format_slot)` binds what the slot was built for and does not check it against
`p.format`: after a swapchain format change, `ensure` the effect for the new format (prepare it again) before `warm`.

**Errors and limits.** `error.EffectRegistryFull`: `preparePostEffect` or `prepareFrameEffect` of a 33rd distinct (owner, vtable) with a `warm` hook. Nothing of the
call is done (no `ensure`, no frame-effect entry); `forgetEffect` an owner you no longer use. A pair already registered always prepares.

```zig
const gpu = host.gpu;
var shock: gpu.post_examples.Shockwave = .{};
defer shock.deinit(device);
const settings: gpu.post_examples.Shockwave.Settings = .{ .center = .{ 0.4, 0.5 }, .radius = 0.2, .strength = 0.04 };
const list = [_]gpu.PostEffect{shock.effect(&settings, 0)};
try drawer.preparePostEffect(list[0], .{ .drawable = .{ w, h } }); // once, at a frame boundary
// each frame: layers = .post_world, the world layers, .{ .post = .{ .effects = &list } }
```

**Cost.** One fullscreen pass per effect (`passes` and `post_passes` count them; a frame with `ldr` or `final` effects adds the composite's
resolve into the look target, and `final` in pixel-art mode a scaling pass). A tile-based GPU pays a load and a store of the target per
effect: keep a chain short, and fold what can be folded into one shader. The digest adds the effects' records only when the frame has some.

**Examples and tests.** `gpu.post_examples` (`host/src/gpu/post_examples.zig`) is a shockwave distortion (`hdr_scene`), a scanline tint (`ldr`) and the one-level
`QuickBloom` that claims the bloom slot, written against `hookpost` only; copy one as the pattern of an effect. `zig build hdr-demo -- --shockwave [--shot FILE.png]` draws them over the HDR demo,
and `--shockwave --check` asserts them. `host/tests/post_hooks.zig` (with `host/tests/modkit.zig`, the kit for module-hook tests) covers the empty list
against none (including `post.created` and `post.bytes()`), stage and order sorting, the pass count by stage, the digest, prepare (`ensure`, idempotence,
the HDR format slot, targets by mode), the skip stat, zero allocation over 64 warm frames, sanitized settings, the Metal bindings of the effect shaders, and a
copy-only effect that must read back byte for byte as the frame without it in every stage, for a plain, an RGBA8, a pixel-art and a `scale = 0.5` post, and with depth of field. The replaceable depth of field: a game-owned `Dof` under `keep_depth` against the `Scene3d.dof` sugar (lens, band and plane, in every mode), and a depth-reading effect
under `keep_depth` with no built-in (the depth offered, the one-per-frame refusal, nothing outside a bracket, the digest). The warm hook: the registry (dedup by owner and
vtable, no entry without `warm`, the 33rd refused with nothing done, `forgetEffect`) and `Drawer.warm` calling each registered effect once per warm pass.
It also holds the built-in effects: a game-owned `Bloom` against the sugar in every mode, the `QuickBloom` replacement and its skip when unprepared, the levels following the
drawable, `Config.scale` and HDR with zero allocation over 64 warm frames, the up passes' accumulation on a flat field, and the import check of `defaults/`.

#### Frame transitions

`Frame.frame_effects` (`[]const gpu.FrameEffect`, default empty) is a stage **after the last layer**: it sees the finished frame, UI included, which no `PostParams` effect can
(`final` stops at the end of the post bracket). It is made for screen transitions (a wipe from the old screen to the new one) and any whole-frame effect (a flash, a
vignette, a screen-space distortion). A `FrameEffect` is `{ owner, settings, tag, vtable, order: i16 }`, built with `hookpost.frameEffect(M, owner, settings, order)`; `M` is
an effect module exactly as above (`Settings`, `accept`, `ensure`, `draw`; `PassParams.input` is the frame so far, `target` what to write, `size` the drawable's, `format_slot`
rgba8 or swapchain). Written against the public hook files only, like the bloom.

**Placement and targets.** With a non-empty list (or a queued capture) the layers draw into a **frame target** at the drawable's size in the primary target's format (the
swapchain's format for `present`, RGBA8 for `render(Offscreen)`). The format slot follows the **format**, not the output kind: an RGBA8 swapchain (SDL's Vulkan fallback, common on Android) has no
swapchain slot of its own and takes the RGBA8 slot, as the composite override does. The effects run by `order` (lower first), then list position, each reading what
the one before wrote; the last writes the primary or swapchain target, every pixel, and effects in between ping-pong between the frame target and a partner. Any effect that gives up
(returns false, or is skipped as below) leaves the chain's picture unchanged, and if nothing wrote the target a pixel-exact copy does, so **the output is always written**. The
targets are created only for a frame that uses the stage, at the frame boundary (`Drawer.prepareFrameEffect` or the start of the frame; `warm` does not make them), kept while the stage is used, and
released when no output kind uses the stage any more. A target a prepare call made waits for its first use. The partner is made for a chain of two or more effects (the frame's own count,
or `FrameHint.chain` at prepare), not for one. **Release is per output kind:** a window's `present` and an `Offscreen`'s `render` each remember the frame their last use of the stage was on, and an unused frame
releases the targets unless the other kind used them on the frame before, so `present` with a wipe interleaved with `render(Offscreen)` without effects keeps them. A kind that stops rendering is not
waited for beyond that one frame: the first frame that does not use the stage (of either kind) after it releases the targets. A pattern of presents with several offscreen renders between them therefore
remakes the targets at each present (at the boundary, never mid-frame): give the wipe a frame of its own in such a loop, or keep the effect on every frame of one kind. Two kinds using the stage at different sizes or formats (an `Offscreen` is RGBA8, a window has the swapchain's) still remake them for each other. A drawable with no pixels (a minimised window) has
no stage: its effects are skipped and counted, its captures dropped and counted. With an empty list and no capture there is no target, no pass, no digest value, and the frame
is byte for byte what it was (the identity test and the 31-shot comparison). `present` and `render(Offscreen)` share the path; a `HeadlessDrawer` takes the same list, hashes the records and
counts `Stats.frame_effects` for the effects that accept (it predicts no passes).

**The frame snapshot.** `drawer.prepareSnapshot(slot, .{ w, h })` (slots `0` to `gpu.snapshot_slots - 1`, `error.BadSnapshotSlot` past that) makes an RGBA8 texture at a frame boundary (R1: nothing is created while a
frame records), `drawer.captureFrame(slot)` asks for the frame **at the end of the next frame**: the layers' picture, before the frame effects, so a transition's "old screen" is exactly what the
player saw (`error.SnapshotNotPrepared` for a slot with no texture). It is written by a render pass with the renderer's pixel-exact copy shader, not a texture-to-texture copy, so a BGRA swapchain
format is not reinterpreted. A snapshot is RGBA8 UNORM, so it is exact for the default RGBA8 and BGRA8 UNORM drawables; a game that sets an sRGB or 10-bit swapchain itself gets a copy through that
format (an sRGB frame target is sampled decoded to linear, a 10-bit one quantized to 8 bits), not the pixels the screen showed. `drawer.releaseSnapshot(slot)` is the game's to call (and `Drawer.deinit` releases what is left); the drawer never frees a snapshot on its own. Effects get the
snapshots in `PassParams.snapshots` (`null` for a slot that is empty, never captured or not the frame's size), so a custom effect reads the old picture the same way the built-in does.
The headless drawer has the same calls (`prepareFrameEffect`, `releaseFrameEffect` as a no-op, `prepareSnapshot`, `captureFrame`, `releaseSnapshot`) and answers the same errors; it only tracks which slots are prepared.

**Resize.** The frame target follows the drawable's size and format at every frame boundary (it is remade there, never mid-frame). A snapshot keeps the size it was made at. When the drawable's size
differs from a snapshot's, the snapshot is **not offered**: an effect that needs it is skipped and counted (`Stats.frame_effects_skipped`), the live frame shows, and a capture still pending for it
is dropped and counted (`Stats.frame_captures_skipped`). The game decides what a resize means for a running transition (usually: end it); to continue, call `prepareSnapshot(slot, new_size)` again
(it replaces the texture, its capture gone) and `captureFrame` again. An effect that was not prepared (`prepareFrameEffect`, `error.PostPreparedWhileComposing` while composing),
or whose snapshot was released, is likewise skipped and counted, never created while recording.

**Prepared effects and the swapchain's format.** `prepareFrameEffect` registers the owner (`Drawer.frame_effect_capacity`, 16, at once; `error.FrameEffectRegistryFull` beyond; the same address again
replaces the entry; an effect with a `warm` hook also takes an entry of the warm registry, "Warm" above, and `error.EffectRegistryFull` when it is full), and at every later boundary (`present`, `warm`) the drawer calls the owner's `ensure` again when the **swapchain's format** changed (and only then: turning HDR on or off does not, since the frame stage is never drawn in the HDR slot), as it does for composite overrides: a wipe prepared before
the first present (the format is not known yet) or after a format change is built at that boundary, never while recording. A failing `ensure` is logged once per owner and format set and the effect is skipped
and counted. `EdgeWipe.draw` also gives up (skipped and counted) when its pipeline was built for another format than the target's. **The owner calls `drawer.releaseFrameEffect(owner)` before it is freed**
(its `deinit` cannot reach the drawer; a no-op for an owner never prepared).

**Hook rules on this stage.** `VTable.resize` is called at the boundary with the frame's size (`ResizeParams.stage == .frame`) for each effect the frame accepts, and by `prepareFrameEffect` when given a drawable;
it is never sent the release (a size of 0): a frame effect frees what it made in its own `deinit`. A `resize` that fails skips the effect for the frame and counts it. `VTable.passthrough` is refused
(`prepareFrameEffect` returns `error.PassthroughOffWorld`; a frame skips the effect and counts it): the stage has no picture to keep. A `draw` that returns false counts in `Stats.frame_effects_skipped`.
`Stage.frame` is not valid on `PostParams.effects`: `preparePostEffect` returns `error.FrameStageEffect` and a post frame skips such an effect and counts `Stats.post_effects_skipped`.
**Breaking:** `hookpost.Stage` has a new member, `frame`, so a consumer's exhaustive `switch` on it needs a prong.

**Stats and digest.** `Stats.frame_effects`, `frame_effects_skipped`, `frame_captures`, `frame_captures_skipped` and `frame_passes` (the stage's render passes: the captures', the effects' and the last copy;
not in `Stats.passes`). `Stats.texture_bytes_resident` includes the frame targets, not the snapshots (the game's, `4 * w * h` bytes each). The digest adds the effects' tag, order and records only when the list is non-empty.

**`EdgeWipe`** (`gpu.edgewipe_effect.EdgeWipe`, `host/src/gpu/defaults/edgewipe.zig`, `host/shaders/post-edgewipe.frag`; `EdgeWipe.order` is **0**: lower orders run before it, so a vignette at
order 10 is drawn over the transition, a flash at -10 is part of the picture the wipe reveals). It imports the public hook files only (a test enforces it). `Settings`:

| Field | Meaning |
|---|---|
| `progress` | 0 to 1, live frame over the snapshot (`reverse` false: 0 is the snapshot, 1 the live frame) or the snapshot over the live frame (`reverse` true: 0 is the live frame). The game's value, not eased here |
| `snapshot` | the slot of the other picture |
| `angle_deg` | the edge's direction of travel, clockwise from "left to right" (0 left to right, 90 top to bottom); the edge is perpendicular |
| `amplitude_px`, `wavelength_px`, `phase` | a procedural sine wave on the edge (amplitude 0 is a straight edge); animate `phase` for a travelling wave |
| `band_px`, `band_color`, `band_strip` | a band on the revealing layer's edge, solid colour or the owner's `strip` texture (the game's, the strip repeats along the edge, its height spans the band; `band_color`'s alpha is its opacity) |
| `shadow_px`, `shadow_alpha` | a soft drop shadow of the revealing layer onto the one below, quadratic falloff |

Every setting is sanitized in `accept` (NaN and infinities fall back to the default, ranges are clamped). The edge's travel includes the wave's, the band's and the shadow's room, so progress 0 and 1 show the snapshot
and the live frame **exactly** (byte for byte), and at 0.5 with a straight edge at angle 0 the left half is the live frame and the right half the snapshot.

**Easing is the game's job.** Drive `progress` from a GabKit motion (`motion.ease` names) and pass the eased value each frame: the result-screen sequence of
[ui-motion-standard.md](ui-motion-standard.md) is "Wipe out 0.15 in_out_quad" (progress 0 to a sliver) then "Band open 0.30 out_cubic" (from the sliver to 1). The frame that calls `captureFrame` must still draw the **old** screen
(the capture is taken at the end of that frame); the new screen, with the wipe listed, starts on the **next** frame. Drive `progress` until it reaches 1, then drop the effect and `releaseSnapshot`.

```zig
var wipe: gpu.edgewipe_effect.EdgeWipe = .{};
var wipe_settings: gpu.edgewipe_effect.EdgeWipe.Settings = .{ .band_px = 12, .band_color = .{ 1, 0.9, 0.5, 1 }, .shadow_px = 36 };
const wipe_fx = wipe.effect(&wipe_settings);
// at a frame boundary, once (before or after the first present: the drawer builds it for the swapchain's format at its boundary):
try drawer.prepareFrameEffect(wipe_fx, .{ .drawable = .{ w, h } });
try drawer.prepareSnapshot(0, .{ w, h });
try drawer.captureFrame(0);
// this frame still draws the OLD screen: its end is captured into snapshot 0
// from the next frame on, draw the NEW screen with the wipe listed:
wipe_settings.progress = eased;           // the game's motion
const frame: gpu.Frame = .{ .layers = layers, .frame_effects = &.{wipe_fx} };
// when done: drawer.releaseSnapshot(0); drawer.releaseFrameEffect(&wipe); wipe.deinit(device);
```

`zig build hdr-demo -- --frame-wipe [--shot FILE.png | --video FILE.mp4 --seconds S | --check]` runs it over the HDR demo (`--check` asserts progress 0, 0.5 and 1, the band and the shadow, the capture frame's
identity, the skip when the snapshot is released, and zero allocation); `host/tests/frame_transitions.zig` covers the identity, the pixels, the chain order, the failure paths, the resize, the lifecycle, the present path (a window's swapchain format, an RGBA8 swapchain in the RGBA8 slot), the registry
and the format change, the per-kind release, the partner target, `resize` and `passthrough` on the stage, zero allocation over 64 warm frames and the sanitized settings.

#### Replace the composite

`PostParams.composite` (a `gpu.Composite`, default `null`) replaces the fused composite draw of its bracket, for instance with a custom tonemap. It is one draw in the
pass the built-in composite draws in (the primary pass, or the resolve pass into the RGBA8 look target when an `ldr` or `final` effect follows or in pixel-art mode), so
the pass and draw counts, the targets and the order of the chain do not change. With `composite == null` the frame is byte for byte what it was (pixels, digest, stats).

**The module.** `Composite{ owner, settings, tag, vtable }`, made with `gpu.Composite.of(M, owner, settings)`; `M` declares `Settings`, `accept`, `ensure` and `draw`
(`hookpost.CompositeVTable`, checked at compile time like an effect's).

- `accept(owner, settings, *const CompositeAccept, PayloadWriter) !bool`: while composing, CPU only; the same rules as an effect's (sanitize, write a plain record, return
  false to decline). `CompositeAccept` carries the picture's `size`, `format` and `format_slot`, `look` (drawn into the look target), `hdr`, `pixel_art`, and the frame serial.
  An `accept` that returns an error is a skipped override, not a failed frame: the record is rolled back, the failure is logged once per drawer, and the renderer's
  composite draws.
- `ensure(owner, *const EnsureParams) !void`: build the pipelines for the format slots. The composite is drawn in the RGBA8 slot (the look target, and an RGBA8 primary
  target such as an `Offscreen`) or the swapchain slot (the primary pass on a swapchain whose format is not RGBA8); the HDR slot is never asked (the composite writes LDR),
  so toggling HDR asks nothing again.
- `draw(owner, payload, *const CompositeParams) bool`: while encoding, inside the open pass, nothing created. `CompositeParams` has the open `cmd` and `pass`, the `format`
  and `format_slot` of the target, `size`, the world colour `source` (exposure not applied), the `bloom` slot (null when no bloom), the `lut` (null with no grade), a 1x1 `solid`,
  `builtin` (`hookpost.CompositeLook`), `hdr`, `pixel_art`, `look`, `frame` (the serial: keep your own time in `Settings`), and the shared `linear` and `nearest` samplers.
  `builtin` is the renderer's own resolved values for the bracket as a **named, sanitized record** (every float finite and in range): `exposure` (a linear factor), `tonemap`
  (`.auto` resolved), `bloom_intensity`, `vignette` (colour, intensity, radius, end), `flash`, `grade` (strength, LUT size, nearest, dither), `grain`, `posterize` (steps, dither,
  origin) and the tier's `effects` flags. Reuse what you like and drop the rest; it is not the layout of any shader's uniform, which stays internal.
  `hookpost.drawFullscreenComposite(p, &pipes, uniform_bytes)` binds the slot's pipeline, the source, the bloom or the solid texture and the lut or the solid texture
  (the first 1 to 3 samplers the pipeline declares), pushes the uniform and draws the fullscreen triangle. Return false when nothing was drawn (a `draw` that bound
  state and then returns false leaves the renderer's composite to draw over it: the pass is rebound from scratch).

**Fallbacks, never failures.** A composite that was not prepared, whose pipeline is missing or built for another format than the target's, whose `accept` declines or fails,
or whose `draw` returns false draws the built-in composite instead, and the frame counts it in `Stats.composite_overrides_skipped` (a drawn override is `Stats.composite_overrides`).
An override on a bracket the renderer does not composite (post off, or the off tier with 2D lights only) is dropped, not offered, and counted the same way.

**Prepare and release.** `try drawer.prepareComposite(composite, .{ .drawable = .{ w, h } })` at a frame boundary (`error.PostPreparedWhileComposing` while composing,
`error.PostNotEnabled` without post) runs `ensure` for the RGBA8 and swapchain slots and registers the owner. A `HeadlessDrawer` has the same `prepareComposite` and `releaseComposite` and only registers (there is nothing to build), so its digest, and the skip it counts, are a GPU drawer's: an unprepared or released override is the absent frame on both. The registry has a fixed capacity,
`Drawer.composite_capacity` (16) owners, allocated with the drawer and never grown: a 17th owner is `error.CompositeRegistryFull`; preparing a known owner again always
works. At every later boundary (`warm`, `present`) the drawer calls the owner's `ensure` again when the swapchain's format changed; a failing `ensure` there is logged once
per owner and format set, never a failed `present`, and the frames fall back. `prepareComposite` returns an `ensure` error to its caller, like `preparePostEffect`.
Preparing the same owner address again replaces what was remembered (including its `ensure`, if the module type changed).

**The owner must call `drawer.releaseComposite(owner)` before it is freed**: the drawer keeps the pointer to call `ensure` at those boundaries. `ReinhardComposite.deinit(device)`
releases the example's GPU objects but cannot reach the drawer, so it does **not** release the registration; the game calls `releaseComposite` first (it is a no-op for an owner that
was never prepared or is already released, and a frame that still lists a released override draws the renderer's composite). This keeps `deinit` independent of the drawer's lifetime.

**Digest.** The digest adds the override's bracket index, tag and record only when the frame has one, so moving an override to another bracket is another frame. It hashes the
record `accept` wrote and **nothing `draw` reads**: `CompositeParams` (the sources, `builtin`, the frame serial) is not in the digest. Anything that changes the pixels must therefore
go through the record written in `accept`, or two frames that differ would hash alike (the renderer's own values it reuses are in the digest through their own params).

**Example.** `gpu.post_examples.ReinhardComposite` (`host/shaders/post-composite-reinhard.frag`) is an extended Reinhard on linear light with a white point from its
`Settings` (sanitized with `clampFinite`), times the built-in exposure, plus the bloom slot, with the built-in vignette and flash; it drops the grade, grain and posterize.
Its Metal source has the uniform at `buffer(0)` and no storage buffer. `zig build hdr-demo -- --composite [--shot FILE.png]` draws it over the HDR demo, and
`--composite --check` asserts it (drawn once, the picture changed, a flat region against the curve's CPU reference). `host/tests/composite_hook.zig` covers the absent override
against none in every mode, the CPU reference, the unprepared, declining, failing-`accept`, failing-`ensure` and give-up-after-binding fallbacks, the look-target path (pixel-art and
an `ldr` effect), two brackets and the digest's bracket, format-slot rebuilds, the registry (release, address reuse, capacity), post off, and zero allocation and creation over 64 warm frames.

## Format listener

`drawer.addFormatListener(.{ .owner = owner, .notify = notify })` tells a module when the renderer's colour format slots change, so it can build its per-format pipelines at the
frame boundary instead of on the first frame that needs them (`efk.Manager.listenFormats` is the Effekseer one). `notify(owner, *const hook.FormatChange)` gets `formats[slot]` (the
format now), `previous[slot]` (what this listener last heard; invalid before the first build) and `changed` (bit `1 << slot`; `slotChanged`, `slotBuilt`) for the slots `hook.slot_rgba8`,
`slot_swapchain` and `slot_hdr`:

| Slot | Format | When it changes |
|---|---|---|
| `slot_rgba8` | RGBA8 on a GPU drawer, invalid on a headless one | never |
| `slot_swapchain` | the swapchain's, invalid until a frame presents (or `warm` is given) a window whose format is not RGBA8 (an RGBA8 swapchain draws in the RGBA8 slot) | invalid to the format; to another format when the swapchain's changes; never back to invalid |
| `slot_hdr` | RGBA16F while the world pass renders in it (post on, HDR asked for and granted), else invalid | invalid to RGBA16F when HDR turns on, back to invalid when HDR or post turns off (the fallback to RGBA8 too), again on the next turn on; the format never changes with a resize |

**Two mechanisms, one rule.** `EnsureParams.formats` (polled by `ensure`) says which formats the drawer has *built*: its HDR slot is set once the RGBA16F pipelines exist and stays set,
because pipelines are never torn down and a module's cache keyed by it stays valid. The listener says which format the world pass renders in *now*, so its HDR slot can go back to
invalid. The listener is optional and additive: `ensure` stays the source of truth and nothing may need a listener to be correct; the listener is a pre-warm hint that only moves creation
off the first frame. A module using both keeps its pipelines when a slot goes invalid (the slot may return, and `ensure` still names the sticky format), or, if it releases them, updates the record
its `ensure` compares against so the next `ensure` rebuilds.

- **When.** Inside `Boundary` (creation allowed, the rules of `ensure`), never while a frame records and never from inside another `notify`: at `warm` and `present` (after the scene3d pipelines
  are ready for the format, so a `notify` sees the drawer as `ensure` does), at `render`'s post-target step before encoding, and at once from `enablePost` and `setPostConfig` called
  between frames. A config set while composing, or from a draw callback while the command buffer records, is heard at the next boundary (the notify is skipped while `frame_recording`, and
  adding is refused then). `enableLighting` changes no slot. Adding notifies once at once with the current formats (`previous` invalid, `changed` every built slot), so a late listener is warmed.
- **Cost.** One comparison of the three formats per boundary with or without listeners (a presented frame has two: `present` and the post targets), no allocation, no call and the same
  output as before when nothing changed. A headless drawer has no formats: the listener is registered and never notified.
- **Registry.** `Drawer.format_listener_capacity` (16) listeners in a fixed array; a 17th is `error.FormatListenerRegistryFull`; adding the same owner address again replaces the entry (and
  is told the current formats again). Adding is refused while composing or recording (`error.FormatListenerWhileComposing`) and from inside a `notify` (`error.FormatListenerWhileNotifying`:
  refused, not queued). **The owner calls `removeFormatListener(owner)` before it is freed** (idempotent). Removing from inside a `notify`, its own or another's, is allowed and release-safe:
  the entry is marked, not called again, and dropped when the round ends.
- **Failures.** A `notify` error is logged once per owner and format set and never fails a frame. The listener's last-heard formats stay as they were, so the next change reports every slot
  it did not receive (`changed` includes them); nothing retries without a change.
- The composite override registry (`prepareComposite`) keeps its own refresh at `warm` and `present`: it is built for the RGBA8 and swapchain slots only, with its own `ensure`
  contract and a per-owner failure record, and a headless registry, so it is not a listener.

`host/tests/format_listener.zig` covers the add notification, the swapchain slot (an offscreen `warm` with another format, and a windowed present), HDR on, off and on again, a config set while
composing, removal, capacity and replacement, a failing `notify` (the failed slots reported again), re-entrancy (remove another listener, remove itself, a refused add), a config set from a draw callback, the HDR fallback, the headless drawer and zero allocation and creation over 64 warm frames; `host/tests/efk_render.zig` the Effekseer listener
(none created mid-frame after HDR turns on, also for a config set while composing, against the same scenario without it creating one; a failed warm retried; either order of `warm` and `listenFormats`; the live random stream untouched).

## 2D lighting

Opt-in lighting for the world: a low-resolution **light target** is cleared to the game's ambient colour, lights add into
it, and the world is multiplied by it before bloom. With `post` `Config.hdr` the light target is RGBA16F and the sum of the
lights is not clamped, so lights brighten past the albedo ([HDR post](#hdr-post)); without it the target clamps at 1. The chain is: world layers, the lights layer (the multiply), emissive
layers, then bloom and the composite. A game that never calls `enableLighting` gets
byte-identical output, no extra pass, target or pipeline: `Layer.lights` is then a no-op, apart from the bracket checks
below (the combat-bench relay, siege,
siege-materials and siege-post goldens, the controls-demo shots and the horde default, `--legacy` and `--post` shots did
not move; `host/tests/lighting.zig` has the identity test).

```zig
try drawer.enableLighting(.{ .quality = drawer.defaultLightQuality() }); // at boot; builds the pipelines
// every frame, lights inside the post bracket; layers before them are lit, layers after them are emissive:
const layers = [_]gpu.Layer{
    .post_world,
    .{ .world = scene },                                      // lit: the ground, the sprites, the enemies
    .{ .lights = .{
        .ambient = .{ .r = 30, .g = 40, .b = 84, .a = 255 },  // the light that reaches everything; white leaves the world as is
        .point = point_lights[0..n],                          // []const gpu.PointLight: pos, radius, color, intensity, falloff
        .sprites = cookies[0..m],                             // []const gpu.SpriteLight: any texture or region, additive
        .origin = .{ ox, oy }, .scale = s,                    // the camera of the world layers
    } },
    .{ .world = sparks },                                     // emissive: drawn unlit on the lit world, and they bloom
    .{ .post = params },                                      // the chain, or the neutral composite when post is off
};
```

- **Lights are world data.** Positions, radii and sizes are in the same units as the world layers; `origin` and `scale`
  are their camera (pixel = origin + p * scale), so lights move with the world. The arrays are plain slices the game fills
  each frame; the drawer copies what it needs while the frame is prepared and keeps no reference. Nothing allocates per
  frame once warm.
- **Point light**: additive colour `color * intensity * (1 - d / radius) ^ falloff` (0 flat disc, 1 cone, 2 default soft
  glow). One row of lights is one run, so many lights cost one draw. **Sprite light**: any texture or region (a window's
  shaft, a lantern shape, a beam) with position, size, rotation, colour and intensity (0 to 1: a sprite light is a
  tint, so it cannot overdrive), drawn additively like a sprite. As for a point light only `color.rgb` and `intensity`
  scale it and `color.a` is ignored; the cookie's own alpha is its mask (set `premultiplied` for premultiplied texels).
- **Light range.** The RGBA8 target clamps the light sum to 1 per channel. With HDR, RGBA16F preserves values above 1, so
  the multiply can brighten the scene past its original albedo. The normal-mapped material can also brighten a pixel
  relative to its flat lighting.
- **Emissive layers.** The `lights` layer's place in the bracket is where the multiply happens: sparks, projectiles,
  Effekseer fire and in-world damage numbers go after it, so the ambient does not darken them and they still go through
  bloom and the grade. Everything before it, effects included, is lit.
- **Targets and pipelines are created at the frame boundary**, never inside the compose window (the first lit frame
  included: 0 R1 violations); the light target is its own struct (`gpu/light.zig`), created, resized and released like
  the post targets; `enableLighting` builds the light pipelines (RGBA8, the world target's format) and the composite per
  swapchain format. At tier `off` the pipelines still exist but no target or pass does. RGBA8 unless `Config.hdr` is on,
  so the sum of all lights clamps at 1 per channel; with HDR the light target is RGBA16F and lights brighten
  ([HDR post](#hdr-post)).
- **With post off.** At post tier `off` (or no `enablePost`) nothing reads the world, so a lit bracket draws straight to the output: the
  light pass runs first, then the world, the multiply and the layers after the `lights` layer go into the primary pass. There is no
  world pass and no composite (the composite was a plain copy that cost 2 to 3 ms on a Mali-G57, see
  [2D post, lights and shadows on a Mali-G57](#2d-post-lights-and-shadows-on-a-mali-g57)). The colour is the same, within the rounding
  of the old copy. The alpha is the world's own, as in an unlit frame; the old composite wrote 1. A bracket that holds a `scene3d` layer keeps the world target (its depth of field, depth and pixel grid belong to it), and so does a
  bracket after something else drew to the output. At the other tiers the chain is unchanged and bloom sees the lit image.
- **One lit group per frame**, in the post bracket. `error.LightsNotInPost` (a lights layer outside `post_world` ...
  `post`), `LightsRepeated` (a second lights layer, or a second lit group), `InvalidLight` and `InvalidLightLayer` (non-finite values, a radius or size at or below 0, a negative
  intensity or falloff, a scale at or below 0), `LightingNotEnabled` (`setLightConfig` before `enableLighting`) and
  `LightingEnabledWhileComposing` come back as errors before anything is drawn. Once lighting is enabled the layer and value checks run at **every** tier,
  so a frame that is valid at one tier stays valid when a settings menu switches tier.
- **Materials and effects keep working in the lit world**: R2 materials, Effekseer layers (lit before the lights layer,
  emissive after it; `host/tests/efk_render.zig` draws both with `-Deffekseer=true`), the LUT hot reload and several post
  groups per frame (the other groups are unlit).

**Composite: a multiply run, not a fourth sampler.** The light target is drawn in its own pass, recorded when the bracket
opens (the drawer looks ahead for the lights layer) and so encoded before the world pass. The multiply is then a **run of
the world pass at the lights layer's place**: a fullscreen triangle sampling the light target with the
blend `DST_COLOR * src` (`dst = 0`), so the lit world is what the world target holds and bloom, grade and the rest read
it unchanged. A fourth composite sampler would instead multiply in the final pass, after bloom: bloom would then ignore
the lights and a lit-but-dark scene would bloom as if it were bright; and the fused composite would read a second texture on every post tier, lit or not. The run costs no extra pass and no extra load or
store of the world target: on a tiler it happens while the world tile is still in tile memory, and the only new traffic
is one read of a low-resolution texture (bilinear). Cost: **one pass** (the light pass, with one store of the small
target) over the post tier's count, plus one draw for the multiply and one per run of point lights.

**Tiers.** Provisional: no device has priced them, and `defaultLightQuality` follows the post tier's per-GPU pick
(`post.pickQuality`).

| Tier | Light target (of the world target) | Lights per frame | Normal maps | At 1080 x 2400 | Passes, post off | Passes with post |
|---|---|---|---|---|---|---|
| `off` | none | 0 | no | 0 | 1 | post tier's |
| `low` | 0.25 | 32 | no | 270 x 600, 0.65 MB | 2 | post tier's + 1 |
| `medium` | 0.5 | 64 | no | 540 x 1200, 2.6 MB | 2 | post tier's + 1 |
| `high` | 0.5 | 128 | yes | 540 x 1200, 2.6 MB | 2 | post tier's + 1 |

Passes with post off are the light pass and the primary pass (the lit world draws straight to the output); a bracket with a `scene3d`
layer still adds the world pass and the composite's main pass, which is 3. A direct frame makes only the light target; a frame that keeps a world pass makes the world target, full size at post tier
`off` (10.4 MB at 1080 x 2400), once, and frames that alternate with a direct one keep it. `Config` overrides the tier's `scale` (0.125 to 1), `max_lights` (up to 1024)
and `normal_maps`. Lights over the cap are dropped and counted (`lights_dropped`); lights wholly off the target are
culled and not counted.

**Cost per pass on a mobile tiler.** Priced on a Mali-G57 in
[2D post, lights and shadows on a Mali-G57](#2d-post-lights-and-shadows-on-a-mali-g57): at 720 x 1600 the multiply costs
about 1.0 ms, 24 overlapping lights about 1.0 ms more, and shadows about 2 ms on top of that. The fragment shaders use
`mediump`-safe maths with one texture tap (the multiply) or none (point lights). Measured on the desktop RTX 3060
(combat-bench `siege_lit`, medium, 600 x 960): about 0.36 ms per frame against 0.29 ms for the unlit siege and 0.38 ms for `siege_post`.

**Normal maps (high only, optional).** `host.shaders.lit_normal` (registered with `Drawer.registerMaterial`, two samplers; `gpu.normalMaterial` builds the
sprite's material) is an R2 sprite material (`shaders/custom/lit-normal.frag`) that reads a normal map as the material's second texture and shades by the ratio of the normal-aware light to the flat
light, so the flat multiply of the light target still lights the sprite and a flat normal changes nothing. It takes the
three strongest lights plus the ambient in the 64-byte parameter block (`nearestLights` picks them from the frame's
point lights); a game uses it only when `Drawer.normalMapsOn()`, and draws the plain sprite otherwise.
`gpu.nearestLights(layer, at, strength)` takes the frame's `LightLayer` and the sprite's position in layer units, and
carries the lights to world-target pixels the way the drawer does (`origin` and `scale`); the shader compares them with
`gl_FragCoord`. Each light keeps its own falloff (radius in whole pixels up to 4095 and falloff in quarter steps share
one float, to fit the 64 bytes). Limits: three lights, non-array textures, no shadowing; the normal does not follow the
sprite's rotation or flip; a post `Config.scale` below 1 or an offscreen target changes the `gl_FragCoord` space, which
is not handled (the default world scale is 1 at every tier). `nearestLights` returns a parameter block, and each distinct block is its own interned
material: one draw per distinct block and an error past `materials.max_frame_materials` (256) per frame, so share one
block per cluster of sprites (the lights nearest the cluster) rather than computing one per sprite.

### Light contributors and point shadows

`LightLayer.contributors: []const gpu.LightContributor` defaults to empty. An empty list keeps the original
point-light pipeline, pass list, pixels and digest. At tier `off` lighting runs no contributors. A module declares
`Settings` and builds its entry with `gpu.hooklight.contributor(Module, owner, settings, order)`.

- `Drawer.prepareLightContributor(item, hint)` registers the owner and calls `ensure` at a boundary. Prepare up
  to 16 owners per drawer, with at most one entry per owner per frame. Release each owner with
  `releaseLightContributor(owner)` before freeing it. The game owns the textures and pipelines it creates and
  releases them on the same device.
- `ensure(owner, *const EnsureParams) !void` gets the RGBA8 slot and the RGBA16F slot once the drawer builds its
  HDR pipelines. The HDR slot stays valid across HDR toggles. Build or cache pipelines there.
  Optional `resize(owner, *const ResizeParams) !void` runs at a boundary for each accepted entry with the target's
  physical extent and format. Cache size-dependent resources there.
- `accept(owner, settings, *const AcceptParams, PayloadWriter) !bool` is CPU only and runs before swapchain
  acquire. Return false when there is no work. A module may write up to 256 bytes including alignment padding.
  The drawer passes that record to both encoding callbacks and hashes it alongside the tag and order.
  `AcceptParams` provides the target size, format, logical extent, quality, layer points and camera. World positions
  map to physical light texels as `(origin + pos * scale) * target_scale`.
- Optional `preLight(owner, settings, Payload, *const PreLightParams) ?PreLightResult` runs before the target
  opens. It can record work on auxiliary targets and use its bounded scratch transfer to upload to a prepared
  texture or buffer. Reserve `PrepareHint.scratch_bytes` at prepare. Each of the three fenced frame slots has a
  reusable transfer that retains its high-water capacity until drawer teardown. The first successful publisher of `PointOcclusion` supplies the polar atlas for the built-in
  point batch. `AcceptParams.points()` iterates the points in atlas row order after culling and the lighting tier cap.
- `draw(owner, Payload, *const PassParams) ?u32` receives the open light pass after the built-in points and
  sprites. Bind the module's pipeline and return its draw count. Use `hooklight.additive_blend` for additive light,
  or declare another blend when preparing the pipeline. Return zero for a pre-light-only contribution. Both
  encoding stages run by increasing `order` and preserve list order on ties.
- Optional `finish(owner, submitted: bool) void` follows GPU submission for entries whose pre-light callback
  ran. Use it to commit upload cache state when the drawer obtains a submission fence. When `submitted` is false,
  retry cached uploads on the next frame that needs them.
- Invalid or unprepared entries and callback failures increment `Stats.light_contributors_skipped`. A failed
  pre-light stage suppresses that entry's draw. Validate before recording GPU commands, which cannot be undone
  by a callback.

To enable the built-in module, submit closed world-space polygons (either winding) or axis-aligned boxes.
Keep the owner in heap or static storage for a stable address and to keep its roughly 84 KiB of atlas and segment
storage off the stack.

```zig
const shadows = try allocator.create(gpu.shadow2d.Shadow2d);
defer allocator.destroy(shadows);
shadows.* = .{};
const walls = [_]gpu.Occluder2d{
    .{ .shape = .{ .box = .{ .min = .{ 20, 8 }, .max = .{ 24, 40 } } } },
};
const settings: gpu.shadow2d.Shadow2d.Settings = .{ .occluders = &walls };
const shadow = shadows.contributor(&settings);
defer shadows.deinit(device);
try drawer.prepareLightContributor(shadow, gpu.shadow2d.Shadow2d.hint);
defer drawer.releaseLightContributor(shadows);
// Each frame, set LightLayer.contributors = &.{shadow} on the lit bracket.
```

One row of a **512 × 32 RGBA8 polar atlas** holds the nearest opaque depth, the nearest translucent depth and its
opacity. Bins divide the unit diamond from +X towards +Y. CPU rasterization and shader lookup use the same
projection, `y / (|x| + |y|)` on the right half with quadrant offsets on the left. Both depths fit in a texel,
so a nearer translucent hit preserves a farther opaque blocker.
The first 32 visible, tier-eligible points get rows in layer order. Further points use the base point pipeline
and increment `Stats.shadow_lights_dropped`. The shader skips all atlas taps for empty rows.
Shadows attenuate each point's own contribution, so ambient, other points and sprite cookies keep theirs.

Low uses one tap. Medium and high take up to three and five, respectively. A conservative bin from inside an
opaque polygon uses the centre tap only. When filtering a soft bin, the shader ignores taps whose opaque depth
is more than 1/512 of the light radius farther than the centre depth. If the centre sees an opaque hit and the
fragment lies beyond that interval, the point contributes zero. This prevents PCF from seeing past thin walls
when neighbouring bins jump to a farther surface. The high-tier regression at full light-target resolution samples
every outside pixel centre of a room of four 1-unit boxes with a light 10 units from the nearest wall. Each
outside sample is limited to 2% of the corresponding bare light. The bound is for that fixture. Other
geometry can have gaps or miss a bin centre, and bilinear reconstruction can blend across boundaries at reduced
light-target resolution. Translucent walls use the nearest translucent hit. With `casts_onto_itself = false`,
exit edges let light reach the occluder's interior up to its first exit.

Non-finite vertices invalidate their polygon, and non-finite opacity is transparent. The module considers the
first 128 submitted shapes and spends up to 512 segments on whole polygons. `Stats.shadow_occluders_dropped`
counts submissions past the shape cap. `Stats.shadow_segments_dropped` counts edges in candidate polygons skipped
because the remainder of the segment budget cannot fit them. The module logs each cause once per owner. Use
simple polygons. Sprite lights would need their own shader and row mapping. Normal-map selection keeps its
three-light approximation.

Each row is keyed by the accepted occluder geometry and material flags plus that point's world position and
radius. `accept` rasterizes changed rows before swapchain acquire, and `preLight` uploads the span from the lowest
to the highest dirty, populated row in one copy with the fenced scratch transfer; clean rows inside the span are
rewritten from their CPU copy. A static scene uploads **0 B/frame** once warm. The atlas uses 65,536 GPU bytes, with
2,048 transfer bytes per row in the span (at most 65,536 B and one copy pass per frame) and 196,608 B reserved across
three transfer slots. The module adds zero render passes and at most one draw when a batch spans the row budget.

Lavapipe (llvmpipe, LLVM 22.1.8), `lighting-demo` at 640 × 384 with five boxes and a 320 × 192 medium light
target. The timings are medians of 31 alternating A/B samples, each timed through its frame fence.

| Point lights | Draws, bare/shadowed | Render passes, bare/shadowed | Extra upload per frame | Bare (ms) | Shadowed (ms) |
|---|---:|---:|---:|---:|---:|
| 5 | 5 / 5 | 3 / 3 | 0 B | 1.217 | 1.416 |
| 32 | 5 / 5 | 3 / 3 | 0 B | 1.963 | 3.234 |

Both cases showed 0 bytes allocated by the drawer after warm-up. These are end-to-end software Vulkan timings;
the Mali, Adreno and Metal costs still need device runs.

**Determinism and profiling.** The frame digest covers the lights and the ambient (only when lights are present, so
existing digests are unchanged). `Stats` and the profiler carry `light_passes`, `lights`, `lights_dropped`,
`light_contributors_skipped` and both shadow geometry drop counters. See `gk-ctl profile` and budget expects like
`post_passes`. The `host.drawer.light` zone includes child zones for the contributors' `accept`, `preLight` and
`draw` phases during frame preparation and encoding.

**Example and tests.** `zig build horde -- --lights [off|low|medium|high]` (window, `--shot FILE.png`, `--video`, with or
without `--post`) draws the horde at night: a dark ambient, the hero's lantern, six flickering torches and a glow on each
struck enemy, with the sparks after the lights so they glow; `zig build horde -- --check --lights [--post]` runs every tier (with `--post`, at the post tier given or `medium`) and prints the light count, light-target size, passes
and draws (and the differential GPU time of the lights, which on lavapipe is only an order of magnitude). `host/tests/lighting.zig`
compares the point-light falloff, sprite lights, ambient, multiply and bloom order against a CPU model of the GPU pixels
and tests identity with lighting off, the boundary rule (including the first lit frame), tiers, validation, the digest,
the normal map (and its lights under a layer camera), emissive layers after the lights and zero allocation. The combat-bench `siege_lit` golden is the siege replay at `medium` (`Rig.useLights`);
its baseline field is optional like `siege_post`. The dedicated demo runs as
`zig build lighting-demo -- --shadows` for five moving lights, `--shadows --shot FILE.png` for a fixed capture,
and `--check` with or without `--shadows` for numeric pixel checks and, with shadows enabled, fenced A/B timings.
Use `zig build test-lighting` for the focused host suite.

## Graphics presets

A game gets a low, medium or high level for the player's device, and the player can override it. The level is a set of
**ceilings**: it lowers an effect's level, shrinks a budget or switches an effect off. It never turns on an effect the game
does not use and never raises a value the game chose, so `high` hands the game's own settings back and a game that does not
use the API renders exactly as before. The code is `host/src/gpu/preset.zig`: plain data and small functions, no GPU
objects, no state, no allocation. The checks are `zig build test-preset`.

```zig
// Game state: the preset, the game's fog and the effects array live here, not on the stack. The effect points at `fog`
// until `Drawer.render` has returned.
preset: gpu.GraphicsPreset,
fog_asked: env3d.GroundFog3d,   // what the game wants
fog: env3d.GroundFog3d,         // this frame's limited copy
effects: [1]gpu.SceneEffect3d,
ground_fog: env3d.GroundFogEffect,

// At boot, and again whenever the player changes the level: the preset, the post chain, then the prepare calls with
// the limited values (see "Changing the level while the game runs").
preset = drawer.graphicsPreset(settings.graphics);   // gpu.GraphicsSetting: auto, low, medium or high
try drawer.enablePost(preset.postConfig(.{ .quality = .high, .hdr = true, .pixel_height = 620 }));
try drawer.prepareLights(.{ .shadows = preset.shadows(my_shadows), .skinned = true });

// Every frame: the values the game wants, through the preset.
var effects: []const gpu.SceneEffect3d = &.{};
if (fog_asked.limited(preset)) |limited| {              // null at low: the effect is left out
    fog = limited;
    self.effects[0] = ground_fog.effect(&fog);
    effects = &self.effects;
}
.scene3d = .{
    .shadows = preset.shadows(my_shadows),           // null at low
    .ao = preset.ao(.{ .quality = .high }),          // null at low, at most .low at medium
    .dof = preset.dof(my_dof),
    .fog = preset.fog(my_fog),
    .soft_particles = preset.softParticles(true),
    .effects = effects,
},
```

The per-frame half is compiled by a test (`ground_fog.zig`, "the graphics preset example builds a scene that follows the level").

**API** (`gpu.GraphicsLevel`, `GraphicsSetting`, `GraphicsPreset`):

| | |
|---|---|
| `GraphicsLevel` | `low`, `medium`, `high` |
| `GraphicsSetting` | What the player chose: `auto`, `low`, `medium` or `high`. **The game stores it in its own settings**; GabKit writes no file. `setting.level(gpu_name)` gives the level: `auto` is the device's guess (`post.pickQuality`, with `off` read as `low`; one GPU table, nothing timed at startup or changed during a run), anything else is forced on any device, so a developer can profile at `high` on a phone |
| `GraphicsPreset.of(level)`, `.init(setting, gpu_name)`, `Drawer.graphicsPreset(setting)` | The ceilings of a level, as public fields (`post_quality`, `light_quality`, `shadow_limit`, `ao_limit`, `dof_limit`, `fog_quality`, `soft_particles`, `ground_fog_limit`, `wet_quality`, `particle_percent`, `pixel_height`). A game may read or adjust them |
| `preset.postConfig(PostConfig)`, `lightConfig(LightConfig)` | The config with its tier no higher than the preset's (an `off` tier stays off) and each explicit override (`bloom_mips`, `effects`, `scale`; `scale`, `max_lights`, `normal_maps` for lights) no higher than the preset's tier gives; a null override stays null and `high` changes nothing. `postConfig` also caps `pixel_height` when the game is in pixel-art mode |
| `preset.shadows(?Shadows)`, `ao(?Ao3d)`, `dof(?Dof3d)`, `fog(?Fog3d)` | The scene's value with its level, counts and sizes no higher than the preset's. A null goes in, a null comes out; the preset can also return null (shadows, AO and DOF at `low`). `shadows` also switches `Shadows.simple_casters` on at `medium` (the simplified caster lists of models baked with `shadow_ratio`, [3d.md](3d.md#shadow-caster-meshes)) and keeps the game's value at `high` |
| `preset.outlineOf(?Outline3d)`, `silhouetteOf(?Silhouette3d)` | The game's character outline and see-through silhouette ([3d.md](3d.md#outline-and-see-through-silhouette-gkit-11610)); null at `low` for the outline, a null in is a null out. Fields `outline` and `silhouette` |
| `preset.shadowsAndBlobs(?Shadows, ?Blob3d)` | The scene's `shadows` and the crowd's blob shadows for `Scene3d.crowd_blobs` ([3d.md](3d.md#blob-shadows)), decided together: a `ShadowsAndBlobs{ shadows, crowd_blobs }`. Pass the game's own `Shadows` (before the preset lowers them, or null for none) and its crowd blob. `shadows` is `preset.shadows(...)`. At `low`, which has no shadow maps, a game that asked for shadows gets `default_crowd_blob` under every crowd unit, or its own blob if it passed one. At `medium` and `high` `crowd_blobs` is the game's blob unchanged. A game that asked for no shadows gets none. A hero's `Instance3d.blob` stays the game's choice: give it `crowd_blobs` to match |
| `preset.softParticles(bool)`, `preset.particleBudget(u32)` | Soft particles stay off when the preset has them off. A particle budget (`max_particles`, an emit count) is scaled by `particle_percent`, never below 1 for a budget above 0 |
| `preset.wet(?Wet3d)` | The rain's wet surfaces for `Scene3d.wet`: `quality` at most the preset's, `.cheap` at `low` and `medium` (darker and glossier only, no puddles, ripples or map; [3d.md](3d.md#rain-g3-5b)), `.full` at `high`. A null in is a null out |
| `GroundFog3d.limited(preset)` (`gk_env3d`) | `?GroundFog3d`: null at `low`, so the game leaves the effect out of `Scene3d.effects`; otherwise the same fog with its grid and light marches capped |

**Measured on a phone.** One run on a Mali-G57 (720x1600, 2026-12-04): a night crowd of 1,000 vertex-animated enemies with 26 lights,
sun shadows, AO, depth of field and volumetric fog all asked for. `auto` picks `low` there.

| Level | Frame p50 | GPU p50 | Most expensive passes |
|---|---|---|---|
| `low` | 16.8 ms | 10.8 ms | scene 4.2, fog 3.5 |
| `medium` | 63.7 ms | 52.2 ms | scene 11.2, shadows 10.8, AO upsample 5.1, fog 4.5 |
| `high` | 99.2 ms | 88.1 ms | shadows 21.5, fog 15.0, scene 11.9, depth of field 7.3 |

`medium` and `high` are for faster GPUs; no such phone has been timed, and nothing has run on Metal.

**What each level sets.** The reasons are cost data. A Mali-G57 spends 31.0 ms of GPU time on depth of field at `high`, 10.9 at `medium` and 9.3 at `low`, in a
33.3 ms frame at 30 fps, so `low` switches the effects that cost that much off instead of lowering them.

| | `low` | `medium` | `high` | Why |
|---|---|---|---|---|
| Post tier | `low`: no bloom, no HDR | `medium`: 3 bloom levels | `high`: 5 | The tiers of [Render targets](#render-targets-and-post-processing) |
| 2D lights tier | `low` | `medium` | `high` | The tiers of [2D lighting](#2d-lighting) |
| World height (`pixel_height`, pixel-art games only) | at most 360 | the game's | the game's | Fragment work follows the pixel count, the largest lever on a tiler. A game that is not in pixel-art mode keeps `scale` |
| Shadows | off | sun: at most 2 cascades of 1024; lights: 1 spot of 512, no point light (6 views each) | the game's (up to 4 cascades of 4096, 4 spots and 4 points of 2048) | Every shadow view draws the casters again, and a scene without shadows uses the slim lit shader ([3d.md](3d.md#slim-lit-variants-gkit-103)) |
| Ambient occlusion | off | `low` level, half resolution | the game's (up to `ultra`) | `ao_horizon` took 13.1 ms on the phone before GKIT-100's second pass; the levels differ by tap count |
| Depth of field | off | `low` level, no `near_spread` (it forces the full-size gather) | the game's | See the numbers above |
| Volumetric fog | grid `low` (16 px, 32 slices) | `medium` | the game's | A compute grid that grows with the level; on at every level, since a game that asked for it built its look on it |
| Soft particles | off | on | on | The kept scene depth costs a store and a read |
| Ground fog | off | grid at most 128 quads a side, no light marches | the game's | About 97 ms of a 259 ms frame on a Mali-G57 ([GKIT-102](3d.md#ground-fog-on-a-tiler-gkit-102)), mostly fragment work |
| Particle budget | 25 % | 50 % | 100 % | Fewer particles to simulate and draw |
| Character outline, see-through silhouette | silhouette only | both | both | The silhouette is gameplay and the cheaper of the two (0.07 ms against 0.16 ms for 1,000 characters on an RTX 3060); the ring is a look |

**Not in a preset.** Choices that change the game itself stay the game's: the pixel height of a game that is not in
pixel-art mode, the interaction field, the rain occlusion map, effect counts that the simulation depends on. A game reads
`preset.level` for those.

**Pixel-art games and the camera.** At `low` the preset caps `pixel_height` (360), and a game snaps its camera to a multiple of
one low-res pixel. Read the snap from the drawer after applying the preset, never from the game's own constant:
`drawer.postPixelScale(width, height)` (layer units per low-res pixel) or `drawer.postConfig().pixel_height`. A constant
height that no longer matches the target makes the camera jitter.

**Changing the level while the game runs.** Every function is pure, so the game builds a new preset and passes its values
through it from the next frame. What each change creates, at the next frame boundary:

| Change | What is created or released |
|---|---|
| Post tier, `pixel_height`, `scale`, `bloom_mips` (`setPostConfig`) | The world target and the bloom levels are recreated; going to `off` releases them |
| Shadows | Shadow pipelines and the shadow atlas when the budgets exceed what was built (`prepareLights`). The atlas only grows, so a lower level reuses it and frees nothing. With no shadows (`hint.shadows == null`) `prepareLights` builds the slim lit pipelines instead, and a frame in play builds none after it |
| AO | The occlusion textures when `half_resolution` changes (`prepareAo`); the AO level builds nothing. A scene with AO or DOF keeps its depth |
| DOF | The two half-size targets come and go with the level (`prepareDof`); the level itself is a per-frame value |
| Volumetric fog | The froxel volumes follow the quality (`prepareFog`) |
| Ground fog | The grid and its index buffers follow `resolution`, built lazily |
| Soft particles | The kept scene depth texture |

Change the level on a menu or loading screen, then call `prepareLights` (with `shadows: preset.shadows(...)`), `prepareAo`,
`prepareDof` and `prepareFog` with the new preset's values, as at boot: they only build what is missing and are frame-boundary
calls. A change in the middle of play still works, but it creates those objects in the next frame and can hitch it.
Warming with the game's own `high` values instead would build the shadow pipelines and the atlas a `low` level never uses,
and would skip the slim lit pipelines it does.

**Profiling at high quality on any device** is `GraphicsSetting.high`: the player's choice is a plain value, so a
`--graphics high` flag or a dev-tools entry sets it. The demo shows all three levels:
`zig build crowd-demo -- --night --fog --ao --dof-plane --ao-quality high --dof-quality high --fog-quality high --preset low|medium|high|auto --shot FILE.png`
(with `--preset` the demo asks for post tier `high`, and these flags ask for the highest AO, DOF and fog levels, so each level shows what it takes away; without `--preset` the scene is unchanged. The ground-fog and thick scenes take the same flag, and the bench prints the capped pixel height).

## 3D scenes

`Layer.scene3d` draws a 3D scene in the frame graph: earlier 2D layers on the same target draw under it, later ones over it;
it works on the primary target, inside `post_world` and after `offscreen`. The full reference (API, materials, lighting,
culling and sorting, billboards, UI 3D views, limits) is [3d.md](3d.md#renderer); the host-side facts are these.

- `Drawer.loadMesh` is a frame-boundary call (`error.MeshLoadedWhileComposing` inside the compose window): the buffers are
  created there, so a warm 3D frame does no allocation and no GPU creation. `unloadMesh` is safe anywhere: the id dies at once
  and the buffers go at the next frame boundary.
- The scene is its own render pass with a `D32_FLOAT` depth attachment from a drawer-owned pool, created at a frame boundary
  the first time a size is needed, and returned once unused for a few frames. The pipelines (6 mesh, 2 billboard, per colour
  format: RGBA8, the swapchain's and, once HDR is built, RGBA16F for a scene inside an HDR `post_world`) build lazily at the first
  frame boundary whose frame has a `scene3d` layer, or at `Drawer.prepare3d()` on a loading screen. A frame with no
  `scene3d` layer builds none of it and its output, draw digest and stats are unchanged. `buildHdr` builds the RGBA16F set
  when the 3D pipelines already exist, `buildScene3d` when HDR already exists: never mid-frame.
- Shaders: `pbr.vert`, `pbr-skin.vert` (GPU skinning), `pbr-vat.vert` (VAT crowds), `pbr.frag` (variants `pbr`, `pbr-mask`, `pbr-blend`, and the lit variants `pbr-lit`, `pbr-lit-mask`, `pbr-lit-blend` (and, for scenes without shadow maps, `pbr-lit-slim`, `pbr-lit-slim-mask`, `pbr-lit-slim-blend` and, with rain, `pbr-lit-slim-wet`, `pbr-lit-slim-wet-mask`, `pbr-lit-slim-wet-blend`: [3d.md](3d.md#slim-lit-variants-gkit-103))
  built with `-DLIGHTS`: clustered point and spot lights and shadow lookups, [Lights and shadows](3d.md#lights-and-shadows-g3-3)), `shadow.frag` and `shadow-mask.frag` (the depth-only caster
  fragment stages, which reuse the three vertex shaders), `billboard.vert`, `billboard.frag` and
  `billboard-blend`, in `shaders/`, with the usual spv and msl pair. The lit fragment adds a shadow sampler (set 2 binding 5) and one fragment storage buffer (binding 6; `[[buffer(2)]]` in MSL, a fixup in `scripts/shaders.sh`). Binding layout: set 0 vertex storage (the instance records),
  set 1 vertex uniform (view-projection and the first instance), set 2 the five material samplers, set 3 the scene and material
  uniforms. The MSL vertex stage reads the storage buffer from `[[buffer(1)]]` (a fixup in `scripts/shaders.sh`), and the
  first instance goes through the uniform because Metal's `[[instance_id]]` excludes the base instance. Regenerate after
  editing with `zig build shaders -Dregenerate-shaders=true`. The three mesh vertex stages read the 24-word instance record
  as six `vec4` (`uvec4` for `pbr-vat.vert`, whose packed frame words must keep their bits) and unpack it: the same bits as
  24 scalar loads, in six loads.
- Vertex outputs and material taps (GKIT-89, GKIT-90). The mesh vertex stages write the world position (location 0, highp: the
  lighting distance, shadow and cluster lookups and the fog read it) and the UV (3, highp: a tiling coordinate) at full precision and
  every other varying as `mediump` (`RelaxedPrecision` in SPIR-V): normal, tangent, colour, the flat metallic-roughness
  override, emissive and flash, and the per-vertex fog factor. A shaded vertex's varyings go from 104 to 62 bytes
  (26 floats; 5 floats and 21 halves) beside the 16-byte position; the fragment inputs and `shadow-mask.frag`'s colour are `mediump` too. The vertex stages
  normalize the normal and the tangent before writing them (the instance scale squared would overflow a half float; the fragment
  stage normalized them anyway), and the instance record clamps `Instance.emissive` to the half float range (`half_max`, 65504),
  so a larger value does not become infinite on fp16 hardware. Pixels can move: most by 1 or 2 of 255, but a specular highlight
  on a glossy surface by more (109 of 255 on one pixel of the scene3d demo on desktop), because of the per-vertex normalize.
  Interpolation on a non-uniformly scaled instance also changes, since a longer normal no longer outweighs the others. On fp16
  hardware a large, smooth, very glossy surface near the roughness floor may show stepped highlights. **Checked on a Mali-G57 (GKIT-89.1,
  2026-12-06): not reproduced.** Phone frames of `live.set gloss=1 | 2 | 3` (a 200 m plane and a 6 m sphere at the roughness floor, a low sun, three point
  lights; 1600 x 720; `3` is a 6 degree lens, so a highlight is about 4 pixels) show smooth, round highlights with no steps, even with the contrast stretched.
  A build with the normal varying `highp` renders the same frame with the plane identical and the sphere differing only at the highlight cores
  (at most 53 of 255 on a pixel, a sub-pixel shift: half-float normals are 0.03 degrees apart, and the roughness floor's highlight is about 0.2 degrees wide). The `highp`
  normal also cost nothing on the 1,000-enemy `live` scene (four interleaved A B pairs, `scene3d` median 15.6 to 15.7 ms with it against 15.8 to 16.0 ms without, whole
  frame 31.2 to 31.6 ms against 31.5 to 31.8 ms, battery 35.6 to 36.2 C), so it is the change to make if a game ever shows steps on its own surface. Frames and numbers: `artifacts/b4/` of the `r3-mali` worktree.
  SPIRV-Cross keeps `float` on the Metal interface, so the MSL differs only by the added code.
  `pbr.frag` reads `flags.x` bits 3, 4 and 5 (metal-roughness, occlusion and emissive map resolved, set by
  `fillMaterial` like bit 0 for the normal map) and skips the tap of a missing map under a uniform branch, with the white
  stand-in's values in its place (`mr = 1`, occlusion 1, emissive map 1), so a material without those maps draws the same pixels. A map the
  material references but the resolver did not return counts as missing.
- Local light shadow casters (GKIT-51): before a point or spot light's maps cull their casters, one conservative reach test
  per instance and light (a point light's six faces share it: a cube of half side `tan_half * (far + r) + r * sqrt(1 +
  tan_half^2)` around the light, which the faces' union fits in; a spot's square cone along its map's view axis) leaves
  out the instances no map of the light can take. `far` is the maps' far plane, `lights3d.shadowFar`: the range, or twice
  the near distance for a range inside the near plane. Each map then tests only the rest, so the caster sets, the shadow
  maps and the pixels are those of the per-map tests alone. The scene3d test "local light reach rejects only casters that
  every shadow map of the light rejects" checks borderline bounds, and bounds just past the reach, against the real face
  frustums; "light reach keeps every local shadow view's casters, draws and records" compares a whole frame with and
  without the reach test.
- Shadow casters per instance (GKIT-56): `Instance3d.cast` and `VatInstance3d.cast` (`gpu.CastMask3d`, a packed `u8`:
  `cascade0` to `cascade3`, one per sun cascade, nearest first, and `local` for every point and spot map) say which shadow
  maps an instance casts into. The default `.all` is the old behaviour; `.none`, `.near_only` (cascade 0 only) and
  `.sun_only` (no point or spot map) are the presets, and any mix is a struct literal (`.{ .cascade2 = false }`). A map
  whose bit is clear skips the instance before any frustum test: a cascade through its eligibility bits in the sun table
  below, a local light in its reach pass (`reachSubset`), or, with the reach filter off, in its own caster loop before the
  face frustum. The GPU instance record, the colour pass and the occlusion map
  (`occluder`) are untouched; the mask is read with the caster bounds, which are rebuilt every frame, so a mask changed
  between frames takes effect on the next one and nothing keeps an old caster set. `Stats.shadow_casters_cascade` and
  `shadow_casters_lights` count accepted casters only; `Stats.shadow_casters_masked` counts the instances a mask left out,
  per cascade and once per shadowed local light (not per face), reach filter on or off. Guide: far crowd members `.near_only` (their shadow in the far cascades is a
  few texels; the near cascade, where the camera looks, keeps them), small props (pebbles, grass tufts, debris, pickups)
  `.none`, units that never pass a torch `.sun_only`; heroes, bosses and large props stay `.all`. `crowd-demo --cast
  near|none` sets the marching crowd to `.near_only` or `.none` (heroes and the ground keep `.all`).
- Cascade caster gathering (GKIT-56): a sun's cascades share one light basis and differ only in their centre, half extent
  and depth range, so once per scene and frame the casters' bounds are projected into light space (`LightSpace`: the
  sphere's and the box's x and y, the radius, the box's half extents and its entry depth along the light, one column
  each, plus the mask and wading eligibility), and each cascade tests eight casters at a time on those columns. The values
  and comparisons are those of `Cascade.cullSphere` and `Cascade.cullBox` (both now go through `Basis.span`), so every
  cascade takes the same casters in the same order; the test "the sun light space prefilter keeps every cascade's
  casters, draws and records" compares whole frames with and without it (1 to 4 cascades, masks, waders over and under
  the level, unusable and non-finite bounds).
- Measured (GKIT-56, D94: user-space instructions per pass, `crowd-demo --night --ao --bench --units 20000 --passes 2
  --frames 100`, 3 cascades, a shadowed lantern and spot; the median of 5 alternating runs' medians; "cascade views" is
  the three cascades' gathering including the table, counted by a temporary counter scope around them):

  | build, crowd `cast` | cascade views | prepare | shadow draws | record bytes staged |
  |---|---|---|---|---|
  | bdcae63 (before), `.all` | 15,496k | 43,231k | 35 | 5,233,632 |
  | GKIT-56, `.all` | 12,041k (-22.3%) | 39,986k (-7.5%) | 35 | 5,233,632 |
  | GKIT-56, `.near_only` | 4,248k (-72.6%) | 24,474k (-43.4%) | 19 | 4,002,624 |
  | GKIT-56, `.none` | 2,316k (-85.1%) | 22,540k (-47.9%) | 17 | 3,338,304 |

  The default's draws, shadow draws and staged record bytes equal the base's, and `crowd-demo --night --ao --shot` is
  byte-identical to bdcae63's. `.near_only` also drops the crowd from the lantern's and the spot's maps.
- Fog shaders ([Volumetric fog](3d.md#volumetric-fog-g3-4)): the `-DFOG` fragment variants `pbr-fog*`, `pbr-lit-fog*` and
  `billboard-fog*` (each adds the integrated fog volume as a `sampler3D`, one more fragment sampler: set 2 binding 5 unlit, 6 lit with
  the light buffer moving to binding 7 and `[[buffer(3)]]` in MSL, binding 1 for the billboard; and the `FogApply` fragment
  uniform: set 3 binding 2, binding 0 for the billboard), and two compute shaders, `fog-inject.comp` (8 x 8 x 1 groups: set 0 the
  shadow atlas, the history volume, the modulation texture and the light buffer; set 1 the write-only scatter volume; set 2 the
  scene block and the `Fog` block) and `fog-integrate.comp` (set 0 the scatter volume, set 1 the write-only integrated
  volume, set 2 the `Fog` block). Compute entry point is `main` in SPIR-V and `main0` in MSL; the MSL texture and buffer indices
  are patched in `scripts/shaders.sh` like the lit fragment's. The fog pipelines are created with the others at a frame
  boundary (`Drawer.prepareFog` or the first fogged frame), never mid-frame.
- Interaction field shaders ([Interaction field](3d.md#interaction-field-g3-5a); in the optional module `gk_env3d`, so they live in `shaders/env3d/`, embedded by `src/env3d/shaders.zig`, with their own `shaders/env3d/SHA256SUMS`): `field-sim.frag` (the sim step: fullscreen pass over `post.vert`; the previous state is the sampler at set 2 binding 0, the `Params` block with the stamps is the fragment uniform at set 3 binding 0, 3.1 KB std140, pushed once per sim pass) and `field-debug.frag` (the RGBA8 data view of the state). Both render to a colour target (RGBA16F and RGBA8) with no depth and no blend; `env3d.Field3d.init` builds them at a frame boundary, never mid-frame. `fog-inject.comp` reads the modulation flag in `f3.z`: 0 off, 1 the red channel is a multiplier, 2 it is a carved amount (density times `1 - red`).
- Classic distance fog ([Distance fog](3d.md#distance-fog-g3-4-phase-3)): `classic-fog.glsl`, included by `pbr.vert`, `pbr-skin.vert`,
  `pbr-vat.vert`, `billboard.vert`, `pbr.frag` (all its variants) and `billboard.frag`, defines the `ClassicFog` block (five vec4: the colour
  and the maximum amount, the curve, the mode and the target's output encoding, the view-depth vector and the eye) and
  `classicFogFactor`. It is appended as the last member of the existing scene block in every fragment shader (set 3 binding 0; after
  the lit block's `LitExtra` fields, so the compute shaders that share the lit block keep their layout) and of the vertex uniform
  (set 1 binding 0, filled only for `per_vertex`; the mesh vertex shaders output the factor at location 7, the billboard one at location 3,
  with its world position at 2). The billboard fragment shaders gain a fragment uniform block (set 3 binding 0); the volumetric billboard
  variants' `FogApply` moves to binding 1. A zero amount (`color.w`) skips the fog, so a scene without `distance_fog` pushes zeros and
  renders as before. There is no variant, so no pipeline is created for it (`host/tests/classic_fog3d.zig` compares the pipeline sets with
  the fog on and off); `scripts/shaders.sh` records the include's hash in every shader that includes it. The surface shaders
  encode the fog colour like their own output (sRGB, gamma 2.2 on the HDR world, raw for `Lighting.output = .linear`), the billboard
  shader decodes its display colour with the target's transfer function (`mode.z`) before the mix and encodes it back, and `Clear.fog`
  clears to the same encoded colour (`DistanceFog3d.encoded`).
- Ground fog ([Ground fog](3d.md#ground-fog-g3-4d); in the optional module `gk_env3d`: `shaders/env3d/`, embedded by `src/env3d/shaders.zig`, listed in `shaders/env3d/SHA256SUMS`): `ground-fog.vert` and `ground-fog.frag` (and `ground-fog-lit.frag`, the same source with
  `-DSHADOW`) with the include `ground-fog.glsl`, which declares the `Fog` block (the view-projection, the grid, the noise offsets, the disc,
  colour, camera, the sun, the disturbance's world rectangle and eight carvers, the scene's classic distance fog, plus the lit scene's shadow
  fields) and `fogDepth`, the fog's height field. The vertex shader has no vertex input: an instance is a tile of 16 x 16 quads of the grid (its column and row packed, four to a `uvec4`, in the
  second vertex uniform block `Tiles`, set 1 binding 1, at most 256 `uvec4`) and `gl_VertexIndex` a vertex of the one 17 x 17 tile index buffer, so a vertex's cell is
  the tile's origin times 16 plus its own, clamped to the grid's `resolution` (`fwd.w` is the tile's quads a side). The CPU culls the tiles to the
  camera and the disc (`cullTiles`, docs/3d.md "How it draws") and draws them in one `SDL_DrawGPUIndexedPrimitives` with the visible count as instances;
  each scene draws its own resolution. The vertex shader also writes the smooth shape (layer depth, slope and bank at four taps one texel apart: locations 1 and 2) that
  the fragment reads, so a non-`MOTION` fragment makes no height-field noise tap (with a disturbance texture or carvers it applies the carve per pixel; cost model: [3d.md](3d.md#ground-fog-cost-model)). Samplers are the noise
  (repeat, one level), the disturbance (clamp) and, in the fragment, the scene's depth and the optional detail atlas, then the shadow atlas and the light buffer for the lit
  variant. The plain, lit, FX and shafts pipelines are created by the effect's `ensure` hook at the frame boundary (`GroundFogEffect.prepare`, through `Drawer.prepareSceneEffect`
  warms them), with a colour target only (straight alpha blend), no depth target and back-face culling; the scene's own pass is ended and the
  fog's begun over the same target, which makes the scene's depth a stored (`depth_sampled`) one. The surface shaders are untouched, so a scene
  without ground fog is byte-identical. On Metal the lit fragment's light buffer is the first storage buffer behind the one uniform block
  (`[[buffer(1)]]`, rewritten by `scripts/shaders.sh` with a `grep -q` guard like the `pbr-lit` shaders). `scripts/shaders.sh` and the digest test in
  `env3d.zig` hash the include and `classic-fog.glsl` (which `ground-fog.glsl` includes) with the shaders that use them.
- Ambient occlusion and depth of field shaders ([Ambient occlusion](3d.md#ambient-occlusion-g3-4-phase-2), [Depth of field](3d.md#depth-of-field-g3-4-phase-2)):
  `ao.frag` (the horizon search; set 2 binding 0 the scene depth, set 3 the `Params` block), `ao-blur.frag` (the 7-tap
  bilateral blur along the axis its `Params` step names, at the occlusion's size, over the `R32G32_FLOAT` texels that hold the visibility and the view depth;
  set 2 the occlusion, set 3 the step and the depth tolerance), `ao-up.frag` (the bilateral 2 x 2 upsample into the full-size R8 texture, weighting
  each texel by the full-resolution depth at its pixel; set 2 the occlusion and the depth, set 3 the scale, the tolerance and the clip map), `dof.frag` (the
  gather blur; set 2 the world colour and the depth, set 3 the `Params` block) and the eight `-DAO` variants of `pbr.frag`
  (`pbr-ao`, `pbr-ao-mask`, `pbr-lit-ao`, `pbr-lit-ao-mask`, `pbr-fog-ao`, `pbr-fog-ao-mask`, `pbr-lit-fog-ao`, `pbr-lit-fog-ao-mask`),
  each of which adds the full-size R8 occlusion as the last fragment sampler and multiplies it into the ambient term only. They use
  the shared fullscreen vertex shader; the MSL texture indices are patched in `scripts/shaders.sh`. The scene depth the three read is a
  `D32_FLOAT` texture created with `SAMPLER | DEPTH_STENCIL_TARGET` usage and stored (`STOREOP_STORE`) only for a scene that asks for AO,
  DOF or soft particles; any other scene keeps its depth transient and its pipelines and passes byte for byte as before. The pipelines,
  textures and the kept depth are created at a frame boundary (`Drawer.prepareAo`, `prepareDof`, `prepareSoftParticles` or the first
  frame that needs them), never mid-frame.
- Effekseer soft particles ([effects.md](effects.md#soft-particles)): the C++ renderer's depth texture is the scene's kept depth
  (`Renderer::SetDepth` through the bridge, `gk_efk_set_soft_particles`), bound at the Effekseer fragment shader's depth slot for a draw
  whose node has a soft distance; the vertical flip of the Vulkan-clip camera is applied through the background texture UV style.
- A UI layer holding `view3d` commands renders each registered view's scene into an RGBA8 texture (bucketed to 64 pixels,
  premultiplied colour) before the main pass, then draws it as an ordinary masked quad with premultiplied blending.
  `Drawer.setView3d(id, view)` registers it (8 at once; `null` frees the id). `UiLayer.has_view3d` lets the emitter's flag
  replace the drawer's scan of the command list.
- Rain shaders (`shaders/env3d/`, the `gk_env3d` module; [Rain](3d.md#rain-g3-5b)): `rain.vert` (6 vertices a streak, no vertex input: the drop's position is a hash of its index and the clock) and `splash.vert` (24 vertices a ring), both over `rain.glsl` (the occlusion map sampler at set 0 binding 0 and the `Rain` uniform block at set 1 binding 0, both in the vertex stage; the fragment stage has the classic fog block at set 3 binding 0 and, with `-DFOG`, the fog volume at set 2 binding 0 and `FogApply` at set 3 binding 1), with `rain.frag` and `rain-fog.frag` (`-DFOG`, one more sampler: the fog volume). They draw into the scene pass with the scene's depth bound (compare greater, no depth write, straight-alpha over blend into the HDR target); `RainEffect.prepare(&drawer, hint)` builds the pipelines of every built target format and the occlusion map (`Drawer.prepareOcclusion`) at a frame boundary, never mid-frame; the streaks and splashes are drawn by the effect's `draw_in_pass` hook inside the scene's main pass. The lit fragment variants of `pbr.frag` (`-DLIGHTS`) take the occlusion map as one more sampler after the shadow ones (a scene without a map binds the 1 x 1 depth the other maps use) and read a `Wet` block inside the material uniform (a scene without `Scene3d.wet` pays one uniform branch, `wet.x > 0`, and the lit path keeps a runtime `* spec_boost` of 1; the unlit `pbr*` variants do not contain the wet code at all and differ from main only by the source-hash header line of the generated `.spv` and `.msl`); `shaders.sh` shifts the Metal sampler slots by one for them; the rain vertex shaders' own artifacts live in `shaders/env3d/` with its `SHA256SUMS`.
- `zig build scene3d-demo` (`--shot`, `--video`, `--bench`, `--check`); `--check` runs in `zig build test`.
- `zig build scene-demo` (`--shot`, `--check`): `tests/fixtures/scene-project`'s landmarks through `host.scene.Draw` ([scene.md](scene.md#drawing-a-scene-hostscenedraw)); `--check` (`test-scene-demo`) runs in `zig build test`.

## Dev tools

[Dev tools](devtools.md) covers the opt-in `gk_devtools` module, reflected tunables, the docked editkit panel and
console, and the profiler tab. Development builds use the existing `-Dagent-control` option.

## Frame profiler

`host.profiler` keeps counters and timelines for the latest 120 frames by default. Read them through the HUD, live control,
script budgets or a `.gkprof` capture. The `-Dprofiler` build option defaults to **on in Debug, off otherwise**.
With the option off, instrumentation compiles away. With it on, the host reserves recording storage from the page allocator at startup. Configure it through
`app.Config.profiler`, or call `try profiler.init(config)` before starting a standalone recorder and
`profiler.deinit()` after its producers have stopped. `profiler.Config` defaults are:

| Field | Default | Range |
|---|---:|---:|
| `history_frames` | 120 | 1–240 |
| `frame_events` | 256 | 1–512 |
| `lane_count` (including main) | 16 | 1–32 |
| `lane_events` | 512 | powers of two from 1 to 32,768 |
| `capture_bytes` (encoded frames) | 8 MiB | one worst-case frame through 64 MiB less table reserve |

The default history event pool is about 1.9 MiB. Each registered lane reserves its ring once (32 KiB by default).
A drained ring's storage is reused for the next registration.

**Per frame.** The host brackets dev tools polling and updates, the `Game.tick` callbacks and `Game.frame` with
`profiler.global.beginFrame` and `endFrame`. The drawer reports each present. A `profiler.FrameStats` holds:

| Field | Meaning |
|---|---|
| `frame_ns` | wall time from the previous frame's start to this one's, so it is the delivered time of the **previous** frame: frame N's own is `frame_ns` of N+1 (`Profiler.deliveredNs`; the newest frame reports its callback span) |
| `cpu_ns`, `ticks` | CPU **work** of the profiled frame: the host and game callbacks minus `present_wait_ns`, so idle time until vsync never counts as cost (the panel and overlay call it Work); and how many ticks ran. Work includes `fence_wait_ns` (the GPU-sync and slot-reuse fence waits), which stays visible as FENCE |
| `present_wait_ns` | time the drawer was blocked in the swapchain acquire (`SDL_WaitAndAcquireGPUSwapchainTexture`) or the presenting submit (`device.submitFenced`): vsync, compositor or GPU back-pressure (on lavapipe, the software rasteriser). Window frames only; timeline zone `host.present.wait`. See below |
| `setup_ns`, `prepare_ns`, `staging_ns`, `acquire_ns`, `encode_ns`, `submit_ns` | the drawer's stage times of the frame's last present (what `Frame.profile` gives, always on while the profiler is) |
| `fence_wait_ns` | time the CPU blocked on a frame fence: large means GPU-bound. Exact |
| `gpu_ns` | **approximate** GPU time, see below |
| `draws`, `vertices`, `quads`, `instances` | `Stats` of the presents; instances are sprite plus particle instances |
| `material_switches` | draws whose [sprite material](#sprite-materials) differs from the previous draw's (0 in a frame with no material) |
| `post_passes` | render passes the [post chain](#render-targets-and-post-processing) added: bloom down and up passes plus the composite (0 without post, and for a lit frame with post off, which draws straight to the output; the world pass is not counted) |
| `light_passes`, `lights`, `lights_dropped`, `shadow_occluders_dropped`, `shadow_segments_dropped` | [2D lighting](#2d-lighting) passes including contributor passes, lights drawn this frame (point plus sprite), lights over the tier's cap, and occluders and polygon segments the shadow2d contributor left out over its caps |
| `light_contributors_skipped` | invalid or unprepared 2D light contributors and failed contributor callbacks |
| `uploads`, `upload_bytes` | copies (atlas regions, deferred textures and region tables) and every byte copied to the GPU: vertices, paints, instances, particles, atlas pixels, textures |
| `textures_created`, `texture_bytes_created` | GPU textures created in the frame |
| `texture_bytes_resident`, `atlas_pages` | GPU memory of the drawer's textures and atlas arrays now; atlas pages in use |
| `command_buffers`, `submits`, `violations` | from `gpu.gpu_counters`; violations are always 0 in a correct game |
| `scopes` | up to 24 named main-thread scopes with total time, call count, declared items and hardware counter sums |
| `hw` | the frame thread's [hardware counter](#hardware-counters) deltas (`valid` false when unavailable) |
| `stages` | per [render stage](#hardware-counters) (`profiler.Stage`, 12 fixed scopes): calls and hardware counter sums of the frame (`calls` 0 when the stage was not counted) |
| `allocs`, `alloc_bytes`, `frees`, `free_bytes` | successful operations and requested byte deltas through the counting allocator |
| `tags` (`tag_count`) | per allocation tag (`profiler.TagAlloc`, the first 16 tags, ascending by label id, a hash slot of the name, so which tags overflow is arbitrary but stable; `tags_dropped` counts the rest): `allocs` and `frees` of the frame through that tag's counting allocators, and the `live_bytes` under it at the end of the frame. A tag that has allocated once is listed in every later frame, with zeros when quiet |
| `alloc_violation` | a frame after the first completed frame made a counted allocation |
| `zones_dropped` | lost recorder entries or overflowed lane, name or nesting capacity |

`Stats` gained `instances`, `uploads`, `upload_bytes`, `texture_bytes_resident` and `atlas_pages` (defaults keep
existing code compiling); `Drawer.residentBytes()` and `atlasPages()` read the last two.

**The present wait.** Wait is time blocked in the swapchain acquire or the presenting submit: vsync, compositor or GPU
back-pressure (on lavapipe, the software rasteriser), so it is not only vsync. With vsync on (SDL's default present mode,
which the host does not change) a frame that finishes early blocks until the next refresh; where it blocks depends on the
driver and compositor: in the swapchain acquire (observed on Wayland, NVIDIA) or inside the submit that presents (observed
on X11). The drawer wraps both calls of a window frame in the zone `host.present.wait` (two zones per present) and adds
their time to `present_wait_ns`; an offscreen `Drawer.render` presents nothing, so its submit is work and records no wait.
`cpu_ns` is the frame's callback span minus that wait. For frame N, `frame_ns(N+1)` is about
`cpu_ns(N) + present_wait_ns(N) + ~30 us` (the host loop outside the callbacks, measured in a window run; a headless run's loop adds more). SDL's submit cannot be split into command
submission and presentation, so the submit-side wait zone includes SDL's command submission (normally tens of
microseconds) as well as the present; the stage times `acquire_ns` and `submit_ns` still include the whole stage, wait
included. `host.drawer.acquire` and `host.drawer.submit` stay around the wait, so their inclusive time contains it while
their self time does not. `fence_wait_ns` is separate: it is the `gpu_sync` or slot-reuse fence wait, and it stays inside
Work (shown as FENCE). To tell a GPU-bound frame from an idle one, read `GPU~` and `FENCE`: a large Wait with a small
`GPU~` is idle time until the display; a large Wait or FENCE with a large `GPU~` means the GPU is the limit. The Profiler
tab shows `Work`, `Wait` and `GPU~` and leaves the wait zone out of its top-zones table; `gk-ctl profile top` sorts by
`work_ms` (a zone's inclusive time minus the present waits inside it) and flags the wait zone with `"wait":true`;
`gk-prof summary` adds `work_total_ns` to each zone row, sorts `zones_by_total` by it, and lists the wait zone last with
`"wait":true`.

**GPU time is approximate.** SDL's GPU API has no timestamp queries. The profiler arms a timestamp at each submit and
takes it when it sees the fence signalled: either a non-blocking query at the start of the next present or the wait the
drawer already does when it reuses the slot. `gpu_ns` is the mean submit-to-signal time of the fences observed in the
frame, so it includes queueing and presentation and is at most about one frame late. `fence_wait_ns` is exact but is
only the time the CPU was stopped. For a tighter number turn on `gpu_sync` (`gk-ctl profile gpu-sync-on`, or
`profiler.global.gpu_sync = true`): the drawer then waits for each frame's fence right after submitting it, so `gpu_ns`
measures submit-to-fence time while the CPU waits. The experimental `gk-ctl profile gpu-split-on` also separates
the final uploads and the render chain into two fenced submits. Atlas batches that already submitted earlier are
outside these samples. Zones named `gpu.split.uploads` and
`gpu.split.render` show submit-and-wait measurements for those groups. The extra wait and submit perturb timing.
Per-pass GPU time comes from timestamp queries instead: see [GPU pass timing](#gpu-pass-timing).

**CPU scopes.**

```zig
const s = host.profiler.scope("ai");
defer s.end();
```

End a scope on the thread that began it, in reverse order of creation. Names are UTF-8 strings of at most 240
bytes that live for the process, typically literals. `scope` also keeps the original main-thread totals (24 distinct
names per frame). `zone("name")` records only the nested timeline and leaves those slots available to the game.
`begin` is an alias for `scope`. The host instruments tick and draw callbacks, drawer stages, post, lighting,
3D phases and the audio mix, inserts and stream decode.

Call `host.profiler.registerThread("ai-worker")` on the worker before recording, and
`defer host.profiler.unregisterThread()` for its exit. A producer that records before registering gets the label
`worker` and still needs to unregister. A released lane is available after the frame thread drains it.
After unregistering, the worker must explicitly register again. If registration finds all lanes occupied, the
next profiling operation after a lane is freed retries with the requested label.
There are up to 256 stable thread tracks, including generic fallback labels used if distinct lane and label pairs
fill the table. There are 512 event names and 64 levels of nesting.
The profiler counts and unwinds unfinished inner zones if an enclosing zone ends first. The next frame clears
and counts any unfinished main-thread zones. Call `host.profiler.workerIdle()` after each job and before waiting
for the next job to count and clear any unfinished zones on that worker. At the nesting limit, a new worker zone
discards the full unfinished stack and begins at depth zero. Each audio callback clears its producer's unfinished
stack before recording the callback. Long worker zones can span frames and are assigned to the frame boundary
that drains them. `profiler.mark("boss_spawn")` records an instant event and `profiler.plot("enemies", enemy_count)`
records a finite numeric sample on that thread's counter track.
The host plots `power.thermal` (the thermal status, 0 none to 6 shutdown), `power.headroom` and `power.battery_pct` every
frame, -1 when unknown (always on desktop for the first two), next to the engine plugin's `engine.ticks`; read them as
`plot:power.thermal` in a budget or a capture. See "Device power and thermal".

**Hardware counters.** With the profiler on, the host counts the frame thread's CPU cache and pipeline events with no game
code: cycles and instructions (IPC), branches and branch misses, L1d loads and misses, last-level cache references and
misses, dTLB misses. Linux and Android use `perf_event_open` in user space (`exclude_kernel`); **Windows and macOS report
unavailable** (the profiler shows `HW COUNTERS N/A`, metrics are unavailable and captures carry zeros). Release builds
(`-Dprofiler` off) have none of this.

- **Opening.** `profiler.init` (or the first frame) opens the calling thread's events, so it must be the frame thread.
  **One sampling thread:** the thread that opened the counters is the only one that samples them (`frameBegin`,
  `frameEnd`, `scopeBegin`, `scopeEnd` in `src/hw_counters.zig`; a signal handler on that thread is fine). The events
  count that thread, the rseq guard uses that thread's rseq area, and the frame and scope state is unsynchronised, so a
  call from any other thread gets no data (`N/A`) and asserts in Debug.
  A failure (EACCES, a VM with no PMU, `perf_event_paranoid` above 2) logs one `gk_hw` line with the reason and the fix and
  the app runs on. Desktop Linux needs `kernel.perf_event_paranoid <= 2` (`sudo sysctl kernel.perf_event_paranoid=2`).
  Android release phones deny `perf_event_open` to apps; a development phone may need `setprop security.perf_harden 0` as
  root (or a debuggable build and a lowered `perf_event_paranoid`). The Arm path is written from the kernel interface
  and has not been run on a device. Events are opened close-on-exec.
- **Hybrid CPUs.** A hybrid CPU has one PMU per core type (`/sys/bus/event_source/devices/cpu_core`, `cpu_atom`) and a
  thread counts only on the PMU of the core it runs on, so one event set is opened per PMU (the PMU type goes in the high
  config bits) and the deltas are summed. A non-hybrid machine has the single `cpu` PMU and plain types. On Arm each
  `armv8_*`/`armv9_*` entry under `/sys/bus/event_source/devices` that has a `cpus` file is one cluster's PMU, up to 8.
  The core types have different counter sets (the i5-13600KF has 8 general counters on a P-core and 6 on an E-core), and
  the page's `index` is read on one core and executed with `rdpmc` a few instructions later. A thread that moves to
  the other core type in between would run an index its new core lacks, which raises a general protection fault
  (SIGSEGV; it crashed a test within seconds). On a hybrid CPU every `rdpmc` therefore runs inside an **rseq critical
  section** (`src/hw_rseq.c`): the section reads the page's index and capability and executes `rdpmc`, and the kernel
  aborts it when the thread is preempted, migrated or receives a signal inside it, so the sample retries instead of
  faulting. The guard is used whenever the machine lists more than one core PMU, even when only one of them opened. The
  thread's rseq area is glibc's (`__rseq_offset`, used whenever `__rseq_size` is at least 16: since glibc 2.40 that is
  the kernel's feature size, 20, 28 or 33, not the 32-byte struct, and the guard touches only the first 16 bytes) or,
  when libc registered none, one the profiler registers itself. That own area is unregistered by `close` on the
  opening thread; a `close` on another thread cannot unregister it, and it is then never registered again, so two
  threads never share it. If the thread has no usable area (no rseq, the kernel refuses, or the own area is still held),
  a hybrid CPU reads frames with `read` and scopes show time only. The `gk_hw` log line says which area is in use. A
  single-PMU CPU cannot change core type and reads the page directly. A migration is caught by the page's
  seqlock too, so a counter read on another core is never kept.
  If the kernel rejects every extended type the profiler retries with the generic types (one PMU): then a thread counts
  only while it runs on the cluster the kernel assigns to them, so on a big.LITTLE chip frames that ran on the other clusters have
  no hardware data (`N/A`), and a frame or scope that spans clusters counts only the part on the chosen one (it under-counts).
- **Groups and multiplexing.** Events are three groups (cycles, instructions and branches, pinned and on the fixed
  counters; last-level cache and dTLB; L1d) so a group reads in one syscall. A PMU with too few counters (E-cores have 6)
  makes the kernel rotate the unpinned groups. Each sample carries every group's `time_running` (the group `read` returns it
  with `time_enabled`; with `rdpmc` it comes from the leader's mmap page, extended to now with the TSC through
  `time_offset`/`time_mult`/`time_shift` when the page sets `cap_user_time` and the leader holds a counter). All groups
  of a sample are extended with the same single `rdtsc`, taken in the same seqlock pass as the counts: every page's lock,
  then every counter and time field, one `rdtsc`, then every lock again (any change restarts the pass). Extending each
  group with its own `rdtsc` gave the groups different times for one interval, and a group looked up to 1.5x too long (and
  an E-core one 64x). For every counted interval the profiler takes each group's running time in that interval, and
  scales the group's counts by (the pinned group 0's running time) / (the group's running time), so a count is the count
  over the time the PMU was counting for the thread (the frame's count on that PMU). A value that was not measured is
  unavailable, never a 0 or a guess: a group that did not run in the interval at all (group 0 included, a pinned group in
  error state), one whose running time went backwards between the samples (a torn or stale page), one that ran under 1/64
  of group 0's time (too far to scale), and, in a group that ran only part of the interval, every event that counted
  nothing in it (a group that ran the whole interval can read a real 0). Exactness is a property of the interval: both
  samples must have read their times exactly (a group `read`, or a page whose `cap_user_time` was set when it was read;
  the kernel can clear it later). Without it the page times lag to the last kernel scheduling event, so nothing is
  scaled: a group whose leader holds no counter (`index == 0`) at either end, or that the 30-frame running-time average
  says is multiplexed, is unavailable, and the others report their raw counts. The 30-frame average is kept for the
  multiplex display: the overlay prefixes the cache line with `~`, `FrameStats.hw.multiplexed` is set, `gk-ctl profile`
  shows `"multiplexed":true`, and one log line says when it first scales. Scaled counts are estimates, noisier the less a
  group ran in the interval.
- **Partial events.** An event a PMU does not support is skipped there and listed in `partial`. A count is complete
  for a frame or scope only when every PMU that ran in it has the event and (for a multiplexed group) the group ran. An
  event that is not complete is unavailable (`null` in JSON, `N/A` in the overlay, the metric and budget are
  unavailable, the capture mask bit is clear), never 0, and a ratio is available only when both its events are, so it
  never divides one PMU's misses by another's loads. On the i5-13600KF the E-core PMU has no L1d miss event: a frame that
  ran only on P-cores has `l1d_miss`, a frame that touched an E-core does not, and a run pinned to an E-core
  (`HW_PROOF_CPU=12 zig build hw-proof`) shows `N/A`. `gk-ctl profile` `frame` averages cover the frames that have the
  value. A scope's value must be complete in every one of its counted calls.
- **Cost.** With `rdpmc` (x86 with user counter access, the usual case) frames and scopes read the counters through the
  event's mmap page with no syscall. On the i5-13600KF (`zig build hw-proof`, `taskset -c 0` and `taskset -c 12`): a P-core
  frame costs about 0.2 us and each scope about 0.18 us (24 scopes add 4.6 us); on an E-core about 0.3 us and 0.25 us
  (24 scopes add 6.4 us). That is one pass over every page of every PMU per sample, one `rdtsc`, and on a hybrid CPU one
  rseq-guarded call per live counter; a pass restarts only when a page changes under it, and the guard aborts a read
  only when the thread is preempted, moved or signalled inside it (none in a pinned run; 33 thousand in 877 million back-to-back samples while another thread moved the thread between core types every few microseconds).
  Without `rdpmc` frames read each group with `read` (about 6 syscalls per frame on a hybrid CPU) and scopes show time
  only; a failed or short `read` marks that group's events stale, and any interval with a stale end reads `N/A` for
  them, on every PMU (a PMU whose reads all failed cannot show whether the thread ran on it). A PMU whose group 0 time
  is not exact at either end is inexact as a whole: no group of it is scaled. Each `rdpmc` read re-checks the page's user-access flag, index and width inside the kernel's seqlock and skips
  the instruction when access was withdrawn. Writing 0 to `/sys/devices/cpu*/rdpmc` while counters are open can still
  fault a read that is already past the check (SIGSEGV); that is accepted for a development profiler. Per-scope counters
  need x86-64 `rdpmc`: other CPUs and OSes read frames only.
- **Per frame.** `FrameStats.hw.counts` holds the deltas for the game callbacks of the frame. Budgets and scripts use the
  metrics `ipc`, `cycles`, `instructions`, `l1d_loads`, `l1d_miss`, `l1d_miss_pct`, `llc_ref`, `llc_miss`, `llc_miss_pct`,
  `dtlb_miss`, `branches`, `branch_miss`, `branch_miss_pct` (`gk-ctl expect llc_miss '<' 50000`). They are unavailable
  rather than zero when the counters or the needed events are, and the budget says why. `.gkprof` captures carry them as
  counters ([gkprof.md](formats/gkprof.md)).
- **Per scope.** A `profiler.scope` on the frame thread also gets the counter deltas of its calls (inclusive of nested
  scopes), summed in `ScopeTime.hw`. `var s = profiler.scope("ai"); s.items(units.len); defer s.end();` declares the
  items processed (`items` totals every call; the per-item ratios `llc_miss_per_item` and `l1d_miss_per_item` that `gk-ctl profile top` reports divide by the items of the counted calls only, `ScopeTime.hw_items`). `zone` and worker-thread
  scopes carry time only.
- **Render stages.** The drawer and the 3D renderer count their own stages with `host.profiler.stage(.@"scene3d.vat")`
  (a `StageScope`: `defer s.end()`), so a render-stage cost is measured with the profiler instead of a hand patch. The
  twelve stages are `drawer.prepare`, `drawer.staging`, `drawer.encode`, `drawer.submit`, `scene3d.add` (one `addScene`),
  `scene3d.vat` (VAT instance records), `scene3d.sort` (sorting a list of 256 or more items), `scene3d.shadow_cascade` and
  `scene3d.shadow_local` (the shadow views' caster lists), `scene3d.encode_shadow`, `scene3d.encode_colour` and
  `scene3d.encode_ao` (the encoded passes); stages nest, so `drawer.prepare` includes the `scene3d.*` CPU stages. They are
  hardware-only: no timeline zone, no `ScopeTime` slot, so they never use the 24 scope names, and a capture holds only
  these 12 stages, not the `profiler.scope` sums. Cost: with `-Dprofiler` off a stage is an empty struct and compiles to
  nothing; with the profiler on and per-scope counting unavailable (counters closed or failed, no x86-64 `rdpmc`: Arm,
  Android, `rdpmc` withdrawn in sysfs; or off the frame thread) it is two inlined tests at the begin (counting available,
  frame thread) and one at the end, no call; with counters on it is two counter reads per counted stage: 24 reads a frame in the night scene with shadows and AO (12 stages,
  one call each; `crowd-demo --night --ao --bench --units 20000`: 44.3 million user-space instructions a frame, +0.2% with
  the stage counters on and +0.1% with the profiler on and the counters off, measured by an own perf counter). The results are `FrameStats.stages`, the `"stage_hw"` object of
  `gk-ctl profile` frames (`{"NAME":{"calls":N,"hw_calls":M,"hw":[cycles,instructions,...]}}`: `calls` is how many times
  the stage ran, `hw_calls` how many of those were counted, as for `ScopeTime`; a call is not counted when the scope
  stack is full; `hw` sums the counted calls and is `null` for an event not counted completely; absent when no stage
  ran with counting on), the metric `stage:NAME` (the instructions of the whole stage in the frame, for budgets and
  `gk-ctl expect`; unavailable rather than 0, and unavailable when a call was not counted, `hw_calls < calls`) and the stage records of `.gkprof` v5, which
  `gk-prof summary` and `gk-prof diff` print as `scope_hw` with per-stage instruction and cycle medians
  ([gkprof.md](formats/gkprof.md)). `zig build crowd-demo -Dprofiler=true -- --night --ao --bench --units 20000` prints
  each stage's median instructions and an own perf counter's total for the render; `--no-hw` turns the host counters
  off so the cost of counting can be measured.
- **Cache topology and memory regions.** The host reads cpu0's cache sizes from
  `/sys/devices/system/cpu/cpu0/cache/index*` once (`profiler.caches.get()`; on a hybrid CPU these are the P-core's, and
  L2 and L3 sizes are per cluster or shared). `profiler.memoryRegion("units", bytes)` registers a named size from the frame
  thread (a table, a pool; a call from another thread is ignored and asserts in Debug); up to 32, no allocation, call it
  each frame or on change. The overlay and `gk-ctl profile`
  list each with the smallest level that holds it (`UNITS 2.4M L3`; `RAM` past the last level; JSON `fits` and the largest
  level it `exceeds`). A region that fits L2 will still miss L1d when it is scanned.
- **Overlay.** Two lines: `IPC`, `L1D MISS %`, `LLC %` of references, then `LLC MISS`, `DTLB` and `BR` miss rate per frame;
  then up to three regions.
- **`gk-ctl profile`.** Frames carry `"hw":[...]` (event order `cycles instructions branches branch_misses llc_ref llc_miss
  dtlb_miss l1d_loads l1d_miss`). The reply, `top` and `zones` end with a `"hw"` object: `state`, `reason`, `rdpmc`,
  `per_scope`, `multiplexed`, `pmus`, `events`, `partial` (events not counted on every PMU), `frame` (averages), `caches`
  and `regions`. `top` and `zones` also list `"scopes"` rows with the summed counters and misses per item (null when a
  scope was not counted or the event was not complete in every call; `"scopes_truncated"` is true when rows were left out
  of the 8 KiB budget).

**Memory.** Use `ctx.gpa` for game-owned allocations. `app.Config.gpa` selects the backing allocator. The
default is a checked allocator in Debug and the C allocator in other builds. The profiler counts successful
operations on `ctx.gpa` under the tag `game`. For additional live-byte buckets keep a
`profiler.CountingAllocator{ .backing = backing, .tag = "assets" }` at a stable address and call
`allocator()`. Free with the original allocator and keep tags alive for the process.
Successful growth counts as an allocation of the extra bytes and shrinking counts as freeing the released bytes.
Each tag also counts its own allocations and frees per frame (`FrameStats.tags`, the `"tag_allocs"` object (and `"tags_dropped"`) of `gk-ctl profile`
frames, the budget metrics `allocs:TAG` and `frees:TAG`, and the `allocs` and `frees` of the tag's `live_bytes` event in a
capture), so an allocation in a frame is attributed to its owner without guessing. The count costs one atomic add per
operation and nothing per frame beyond the tag walk the live-byte samples already do. Zones include operations from nested zones on the same thread. Frame totals include operations since the last
collection, including event-handler and worker allocations between frames. Memory totals include operations
from threads without a lane and survive timeline overflow. Collection can split operation and byte counts from
threads without a lane across different frames, with exact totals across those frames.
The initial frame is treated as startup. Later frame allocations set `alloc_violation`.

**Captures.** In a script use `.{ .capture = .{ .frames = 120 } }` or
`.{ .capture = .{ .spike = .{ .ms = 20, .before = 30 } } }`. Live use
`gk-ctl profile capture 120 --out horde.gkprof` or `gk-ctl profile capture-spike --ms 20 --before 30`.
The spike trigger uses the delivered `frame_ms`, strictly greater than the threshold. It includes up to the
requested number of previous frames and the trigger frame. The file lands in `--gk-out` (defaults to
`artifacts`; explicit `--gk-out .` uses the working directory). A capture reserves its buffer and starts a
writer thread when requested. The last frame hands off the encoded frames for atomic publication. A full buffer
publishes the complete prefix with a truncation flag. Frame counts range from 1 to 4096, and pre-roll is limited by
the configured history. A spike request must reserve enough space for its pre-roll and trigger frame.
Script capture steps wait for publication without advancing the simulation and fail after 10 seconds of waiting
for the writer. Capture failures in scripts and live replies include the file error name.
See [gkprof.md](formats/gkprof.md).

Build the offline tool with `zig build gk-prof` in `host/`. A game built with `host.addGame` runs it in its own repo as
`zig build gk-prof -- summary artifacts/horde.gkprof` (built for the build machine, run from the build root, where the dev
loop's captures land; [dev-loop.md](dev-loop.md); `zig build gk-prof-bin` installs it to `zig-out/bin/gk-prof` so a script does not rebuild per call). `gk-prof export horde.gkprof --chrome horde.json`
writes a trace for Perfetto or Chrome tracing. `gk-prof summary horde.gkprof [--frames a..b]` prints JSON
zone and counter statistics (mean and median per counter, the capture's frame range, per-tag allocation counts; `--frames`
takes absolute frame numbers and fails with the capture's range when it selects none), and `gk-prof diff base.gkprof candidate.gkprof`
prints JSON deltas that lead with the median change of every counter (compare instruction counts by median, not the mean).
Run `zig build horde-profile -- --gk-headless --gk-listen --gk-out DIR` for the Debug demo.

**Overlay.** `host.profiler.overlay(x, y, scale)` returns solid quads (`[]const gpu.World`, target pixels, built into
fixed storage with a built-in 3 x 5 font, so it needs no font or UI) for a frame-time graph (the last 90 frames, 16.6 ms
line, bars green/amber/red) and the counters, and an empty slice while hidden. Append it as the last layer:
`.{ .world = host.profiler.overlay(8, 8, 2) }`. A game opts into a key with `app.Config.profiler_key` (default 0, so no game loses
a key it did not ask to give up; horde sets `SDLK_F3`; the key is consumed while the profiler is compiled in); on a device send `gk-ctl profile show` / `hide` / `toggle`.

**Reading frames.** `profiler.global.recent(i)` is the `i`th newest `FrameStats`; `aggregate(metric, .last | .avg | .max |
.p95, frames)` reduces a metric over the newest frames; `writeJson` is what `gk-ctl profile` prints.

**`gk-ctl profile [N]`** (live control) returns `{"ok":true,"overlay":false,"gpu_sync":false,"total":N,"kept":N,
"frames":[...oldest first, each with frame_ms, cpu_ms (work), gpu_ms, fence_wait_ms, present_wait_ms, ticks, stages_ms{...}, draws,
vertices, quads, instances, material_switches, post_passes, light_passes, lights, lights_dropped, shadow_occluders_dropped,
shadow_segments_dropped, light_contributors_skipped, uploads, upload_bytes, textures_created, texture_bytes_created, texture_bytes_resident,
atlas_pages, command_buffers, submits, violations, tags_dropped, tag_allocs{TAG:{allocs,frees,live_bytes}} and scopes_ms{...}],"summary":{frame_ms|cpu_ms|present_wait_ms|gpu_ms:{avg,p95,
max}}}` for the newest `N` frames (default 30, at most 64). `profile show|hide|toggle|gpu-sync-on|gpu-sync-off`
changes the overlay or the sync mode and returns the same reply. A build without the profiler replies `the profiler is
not compiled in`. `profile top --frames N`, `profile zones` and `profile spikes` query the most expensive
zones (each row has `total_ms`, `work_ms` without the present waits inside it, `calls`, and `wait` for the wait zone; rows are ordered by `work_ms`), timelines in the latest frame and delivered frames over 16.6 ms. See [agent-control.md](formats/agent-control.md).

**Budgets in scripts.** `expect` takes a performance budget as well as node conditions:
`.{ .expect = .{ .budget = .{ .metric = "frame_ms", .op = .lt, .value = 16.6 } } }`, `gk-ctl expect frame_ms '<' 16.6`,
`gk-ctl expect draws '<=' 100 --frames 120 --agg max`. It reduces `metric` over the newest `frames` (default 60,
at most 240) with `agg` (default `avg`) and compares with `op` (`lt le gt ge eq`); a failure says
`budget broken: draws avg over 2 frames is 6.500, expected < 6`. Metrics are the field names above in milliseconds
or counts (`frame_ms cpu_ms gpu_ms fence_wait_ms present_wait_ms setup_ms prepare_ms staging_ms acquire_ms encode_ms submit_ms ticks
draws material_switches post_passes light_passes lights lights_dropped shadow_occluders_dropped shadow_segments_dropped
light_contributors_skipped vertices quads instances uploads upload_bytes textures_created texture_bytes_created texture_bytes_resident
atlas_pages command_buffers submits violations allocs alloc_bytes frees free_bytes`, and the hardware metrics above). Use `allocs:TAG` or `frees:TAG` for the
allocations or frees of one allocation tag in a frame (`allocs:game`; a name no allocator has tagged is `unknown metric name`, a zone or plot name included, and `data dropped` only when more than 16 tags overflowed the frame's table), `scope:NAME` for a
legacy scope, `zone:NAME` for inclusive timeline milliseconds summed across threads, or `plot:NAME` for the
latest sample in a frame. Budgets report `unknown metric name` for a name never interned in the timeline. A known name
absent from a frame contributes zero when the frame retained all relevant data. Budgets report `data dropped` when an
absent name could have been lost to scope or timeline drops. A sample present in a frame with drops can under-report.
A script that uses a budget fails validation in a build without the profiler. A budget needs finished frames, so
`wait_frames` first. A scripted run at a fixed step still measures real wall time, so gate on `max`/`p95` with headroom,
or on counters (`draws`, `violations`, `textures_created`), which are exact.

**Where it is shown.** `zig build horde` shows the overlay on F3 with `update`, `build` and `present` scopes;
`tools/combat-bench` prints the drawer's counters after each timed replay (peak instances, bytes copied, texture
memory, command buffers, submits, textures created) from numbers the frames already return, outside the timed region,
and its `bench` fails on a GPU create or submit outside the frame boundary.

## Audio

`host.audio.Mixer.init` returns an allocator-owned mixer at a stable address and opens one initially paused SDL
playback stream. Size the clip, voice, bus and stream pools at initialization (`Options.streams` defaults to zero).
Call its methods from a single game thread. `loadWav` takes WAV bytes, `loadOgg` takes Ogg Vorbis bytes (see
[Formats](#audio-formats)) and `loadPcm` takes an SDL source format and interleaved mono or stereo PCM. All copy and convert to 48 kHz stereo f32. A game
can pass synthesized 22.05 kHz mono f32 with `std.mem.sliceAsBytes`. Loading can run during playback. The
mixer publishes each clip with a release store to its clip count. The audio thread acquires that count and
reads published clips as immutable data. Clip IDs stay valid until `deinit`, which closes the SDL stream
and waits for its callback before releasing memory.

`play` accepts a clip ID, linear volume, pitch ratio (1 is the original pitch), an optional `loop` flag and a
`pan` (see [Voice pan](#voice-pan)). It returns a voice handle on enqueue, including while paused or before the
first resume. `setVoice` changes volume, pitch and pan (every `VoiceParams` field is optional: a null one keeps the voice's current
value), `stop` stops one voice, and `stopAll` stops the active voices. A finished or stolen handle is ignored. The default cap is four voices per clip (`ClipOptions.max_voices`). At the clip cap the mixer replaces the least important voice (the oldest of equals, see [Voice priorities](#voice-priorities))
of that clip, skipping a less important new play, or with `ClipOptions.at_limit = .drop_new` skips the new play.
A cap that spans several clips is a voice group, and replaces the clip cap for plays in it (see [Sound cues](#sound-cues)). At the global cap only non-looping voices are eligible, and the mixer steals the least important
eligible voice (the oldest of equals) that respects the clip cap. If no voice is eligible, the callback drops the play and
increments `droppedCommands()`. Audible stops and steals add a 3 ms linear fade using
the voice's gain at the time of the command. A replacement voice fades in over the same interval.
`setMasterDb` and `setBusDb` take gains in dB (0 dB is unity, −80 dB is mute). Changes to voice volume, voice pan,
bus gain and master gain ramp linearly from their current value to the new target over 3 ms. The initial
mix and each newly started voice begin at their requested gains. The mixer sums voices and fades, then
hard-clamps the result to [−1, 1]. A bus can also carry inserts (low-pass, ducking, your own; see [Bus inserts](#bus-inserts)).

The game thread submits play, stop and voice commands through a 256-entry single-producer, single-consumer
ring. Plays leave 16 slots reserved for `stop`, `stopAll` and `setVoice`. Rejected plays return null,
and control commands return false if they exhaust the ring. Both increment `droppedCommands()`.
Master and bus setters publish atomic targets independently of the ring. Each callback picks up the latest
target for each gain and owns the gain ramps, voices and scratch buffer. The callback consumes one batch
of commands in order, mixes the requested frames in
1,024-frame chunks and submits them to SDL. It takes no GabKit locks and needs no per-frame call from the
game. For an empty stream that needs resampling, the callback also supplies SDL 3.4's filter lookahead.
SDL holds its own stream lock in the callback and uses it recursively for stream operations. Failed
writes increment `failedWrites()`.

The mixer prewarms the four 8 KiB chunks retained by SDL 3.4's copy queue. Game-thread commands and the
mixer's callback use fixed storage. Large-period devices, including some Bluetooth and Android AAudio
outputs, can exceed the retained queue capacity and make SDL allocate on the audio thread. SDL may also
allocate for format conversion during warm-up or after a device change.

On this machine's default SDL `pipewire` driver at 48 kHz, the probe measured play-to-SDL-mix latency of
about 10 ms on average and 21 ms maximum with a 1,024-frame period. At 256 frames it averaged about
2.5 ms. Device and server buffering add output latency beyond the SDL mix. The probe also checks postmix
continuity during a 120 ms game-thread stall.

The game calls `mixer.pause()` from its `.background` handler and `mixer.@"resume"()` from `.foreground`
(`engine.audio` does it for a game that does not: docs/engine.md; `Mixer.isRunning()` says whether the game wants the device running).
Pausing the SDL playback device preserves mixed data and freezes voices at their current mix cursors.
The first callback after resume drains queued commands in order. Plays accumulated while paused can start
together in a burst, subject to the clip and voice caps. SDL failures have diagnostic text in `SDL_GetError()`.

### Audio formats

| Input | Call | Result |
|---|---|---|
| WAV | `loadWav` | clip in memory |
| Raw PCM (u8, s16, s32, f32; mono or stereo) | `loadPcm` | clip in memory |
| Ogg Vorbis | `loadOgg` | clip in memory, decoded at load: sound effects |
| Ogg Vorbis | `openStream` | stream, decoded incrementally during playback: music and long ambience |

Ogg Vorbis is decoded by the vendored `stb_vorbis` (`host/third_party/stb_vorbis`, public domain or MIT, the pin of
the `stb` package plus a local seek patch; compiled from `src/audio/vorbis.c` with the memory-only, pull, float, two-channel configuration).
It reads mono or stereo files from 8 to 192 kHz. It does not read Vorbis floor 0 (pre-2004 encoders), more than two
channels, chained or concatenated logical streams, or Opus, MP3 and AAC. The A1 asset bake will carry a per-asset
import setting, `stream` or `decode`, that maps to `openStream` or `loadOgg`.

Input is checked before the decoder sees it: the Ogg pages must tile the bytes exactly, each with a valid checksum,
one logical stream, a first page flagged beginning-of-stream and a last flagged end-of-stream (so a truncated file is
an error, not a clip that ends early), and the decoded length must equal the last page's granule position. The
decoder gets one fixed arena and nothing else: `stb_vorbis` never calls `malloc`, `free` or `alloca` (`vorbis.c` turns
those call sites into traps), and its internal assertions stay enabled in release builds, so a violated one aborts
rather than continuing past an out-of-range index. The seek asserts that a malformed file can reach are patched into
a failed seek, so a damaged loop point is an error rather than an abort (see `third_party/stb_vorbis/README.md`). What is tested: 100,000
damaged copies of each of three fixtures (mono 48 kHz and stereo 44.1 kHz, one audio page each, and a stereo 44.1 kHz
file of about eleven pages), made with one to eight byte changes after the header pages and repaired checksums so the
damage reaches the decoder, were opened, proved a random loop point, decoded through four loop wraps (each seeking from
the end of the file) and seeked from arbitrary states, in a release-safe build with the C code's undefined-behaviour
traps and the assertions on. Every file ended in an error, a clean end of stream or a failed seek, none aborted, and
the committed tests replay seeds from that run (`seeks in damaged multi-page files fail instead of aborting`). The same
run aborted the process on the unpatched decoder about once in 2,000 multi-page files, which is why the seek asserts
are patched. Mid-stream corruption makes the affected stream or clip end or fail, never read out of bounds. This is a
mutation test, not a proof: hand-written Vorbis packets with valid checksums are the case it cannot enumerate, so treat
shipped content as trusted and do not feed untrusted network files to the mixer without a size cap of your own.

Caps and errors, all returned before a large allocation:

| Limit | Value | Error |
|---|---|---|
| Not a complete, valid, supported Ogg Vorbis file (truncated, corrupt, bad checksum, unsupported) | | `error.AudioOgg` |
| Decoder memory (codebooks and window tables) | `max_ogg_decoder_bytes`, 1 MiB; music uses about 180 to 225 KiB | `error.OggTooComplex` |
| `loadOgg` length | `max_clip_seconds`, 30 s at the file's rate (at most 11.5 MB of 48 kHz stereo f32 per clip, plus a same-size transient decode buffer, and 46 MB at the 192 kHz stereo extreme) | `error.OggTooLong` |

`loadOgg` decodes with a transient arena of the capped size and converts through the same path as `loadPcm` (SDL's
band-limited resampler, mono to stereo), so a clip behaves exactly like one from `loadWav`.

### Streams

`openStream(bytes, StreamOptions)` opens an Ogg Vorbis file for long tracks and returns a `StreamId`. The stream waits,
silent, until started. Slots are fixed at `Options.streams`; `error.StreamCapacity` means all are in use.

| Call | Effect |
|---|---|
| `playStream(id, fade_in)` | start a stream that has not played, fading in over `fade_in` seconds (0 starts at full gain) |
| `pauseStream(id)`, `resumeStream(id)` | 3 ms fade out and hold (the decoder stops), 3 ms fade back in |
| `stopStream(id, fade_out)` | fade out over `fade_out` seconds (at least 3 ms) and finish; a stream that is not audible finishes at once |
| `setStreamVolume(id, volume)` | volume in [0, 1]; an atomic target, not a command (so a volume change every frame cannot fill the ring); the stream ramps to it over 3 ms, or takes it at once before it plays; bus and master gains apply as for voices |
| `crossfade(from, to, seconds)` | one command: `from` fades out and finishes, `to` starts (or resumes) and fades in, over `seconds` (at least 3 ms); `from` and `to` must differ |
| `streamStatus(id)` | `ready`, `playing`, `paused` or `finished`, and the output frames mixed so far; null once reclaimed |
| `reclaimStreams()` | free the memory of finished streams; `openStream` and `deinit` do it too |
| `fadeStreamVolume(id, target, seconds)` | like `setStreamVolume`, but ramps over `seconds` (at least 3 ms) instead of 3 ms; the target and the length are stored in one atomic, so it takes no command slot either |
| `linkStreams(leader, followers)` | lock layers to a leader (see "Layered music"); `error.InvalidStream` unless they match |
| `crossfadeAt(from, to, when, seconds)` | a `crossfade` that waits for the next beat, the next bar or the end of `from` (see "Music on the beat"); `error.NoBeatGrid` for a beat or bar when `from` has no `beat` |

`StreamOptions` has `bus`, `volume`, `loop` and `loop_start`, the source frame (at the file's rate) a loop returns to;
the loop runs from the end of the file back to `loop_start`, and a loop point that cannot be sought is refused at open
(`error.InvalidStream` or `error.AudioOgg`). A stream with `loop = false` finishes at the end of the file. A finished,
stopped or crossfaded-out stream cannot be restarted: open it again. Its id goes stale, and calls on a stale id return
`error.UnknownStream` or, if the command was already queued, have no effect even after the slot is reused. A NaN or
infinite volume or time, a negative time, a bad bus and a crossfade of a stream with itself are `error.InvalidStream`.

#### Layered music

Layers are streams that play one piece together, such as a base track with drums and a heartbeat on top. Open every layer,
link them to the first one, then use the first (the leader) for every call. A start, pause, resume, stop or crossfade on
the leader reaches all layers in the same audio block, so they stay locked to the sample, across loops too. Separate
calls on separate streams can land in different blocks, about 21 ms apart, which is audible.

```zig
const base = try mixer.openStream(base_ogg, .{ .bus = music, .loop = true });
const drums = try mixer.openStream(drums_ogg, .{ .bus = music, .loop = true, .volume = 0 });
try mixer.linkStreams(base, &.{drums}); // same length, rate, loop and loop point, or error.InvalidStream
_ = try mixer.playStream(base, 0.5); // both start on the same sample, the drums silent
_ = try mixer.fadeStreamVolume(drums, 1.0, 2.0); // the drums come in over 2 s, later, when the fight gets hard
_ = try mixer.fadeStreamVolume(drums, 0.0, 2.0); // and go out again
```

- A set has the leader and up to seven followers. Link before the first `playStream`. All layers must be unplayed and match
  in length, sample rate, `loop`, `loop_start` and `start_frame`. Each layer keeps its own bus and volume.
- `crossfade(base, next, seconds)` with two leaders fades the whole set out and the whole next set in. The layers of the
  next set start together.
- On a follower, `playStream`, `pauseStream`, `resumeStream` and `crossfade` return `error.InvalidStream`, since they would
  pull it out of step. `stopStream` ends that one layer. `reloadStream` on a linked stream is `error.InvalidStream`.
- If a layer's decoder fails, that layer goes silent (it finishes) and the others play on. If the leader's fails, the
  followers play on and the leader's id still controls them. `reclaimStreams` keeps a finished leader until its followers
  have finished too, so it holds its slot until then.
- A link takes one command slot (`error.CommandsFull` means try again). Every layer decodes like a stream of its own, so
  four layers cost about four streams of mixing time (about 22 us each per 1,024-frame block on the desktop) and about
  200 KiB each. The mixer allocates nothing per block.
- A fade asked for before the layer plays applies at once.

#### Music on the beat

A piece that changes in the middle of a bar sounds wrong. Give each piece its tempo when you open it, and ask for the
change at the next beat or bar. The mixer works out the exact sample on the audio thread, so the change lands on the beat
whatever the frame rate or the size of the audio blocks.

```zig
const home = try mixer.openStream(home_ogg, .{ .bus = music, .loop = true, .beat = .{ .bpm = 96, .beats_per_bar = 4 } });
const zone = try mixer.openStream(zone_ogg, .{ .bus = music, .loop = true, .beat = .{ .bpm = 112, .offset = 0.25 } });
_ = try mixer.playStream(home, 0.5);
// ... later, the player enters the zone: home carries on to the end of its bar, then crossfades over half a second.
_ = try mixer.crossfadeAt(home, zone, .bar, 0.5);
```

- `StreamOptions.beat` is a `BeatGrid`: `bpm` (1 to 1000), `beats_per_bar` (1 to 64, default 4) and `offset`, the seconds
  from the start of the file to the first beat (default 0). A bad grid, or a first beat past the end of the file, is
  `error.InvalidStream` at open. A looping piece must be a whole number of beats long for `.beat` and a whole number of bars
  for `.bar`, or the grid slips after the wrap. `BeatGrid.nextFrame` gives the output frame of the next beat or bar.
- `when` is `.now` (the next audio block, the same as `crossfade`), `.beat`, `.bar` (the next one of the playing piece)
  or `.end` (the end of the file, or the end of the loop for a looping piece). A boundary that is right now counts. Only
  `.beat` and `.bar` need a grid. A piece that does not loop never waits past its end: a beat or bar beyond it is the end.
- At the boundary the old piece fades out and finishes, and the new piece fades in, both over `seconds` (at least 3 ms)
  with the constant-power curve of `crossfade`. A new piece that has not played starts from its first frame; a paused one
  resumes where it was and a playing one carries on. The fade starts at the boundary, so the new
  piece should start on a downbeat. A new piece that needs a lead-in before its downbeat is not covered: trim it in the file.
- Linked layers move together. `from` and `to` can each be the leader of a set, and every layer of the new set starts on
  the same sample.
- The boundary is counted in frames played by `from`, so a paused piece does not advance and pausing holds the switch until
  the piece plays on (at once, if the boundary passed while the pause faded out). When `from` is not playing (not started, paused or ended) when you ask, or the boundary is right now,
  the crossfade starts at once.
- A second `crossfadeAt` for the same `from`, one that starts at once included, replaces the waiting one; the replaced `to`
  stays unplayed, so stop it with `stopStream`. If `from` is the waiting `to` of another switch and has not played (a to b
  at the bar, then b to c), `c` takes b's place: a to c at the same boundary, and b finishes without sounding. A b that
  has played crossfades to c as usual. A switch from b back to a calls the waiting one off.
- `stopStream` on `from` or `to` and a plain `crossfade` of `from` cancel the waiting switch. `reloadStream` of `from` or
  `to` moves it to the new stream, which keeps the old grid whatever the new file's length. Up to eight switches can wait; one past that is dropped and counted by `droppedCommands()`.
- It takes one command slot and nothing on the audio thread allocates: the waiting switches are a fixed table, and the
  audio thread splits the block at the boundary frame. For a file at a rate other than 48 kHz each end of the file is
  worked out from its own lap, to the nearest frame, with no drift over laps.
- A new piece that has not played starts from its start. To carry a version on from the same position, open it with
  `StreamOptions.start_frame` at the position you expect, or keep the versions as linked stems of one piece and fade them
  with `fadeStreamVolume`.

Ownership: the Ogg bytes stay in memory and are decoded in place. By default the caller owns them and must keep them
unchanged until the stream is reclaimed or the mixer is deinitialized (right for memory-mapped or packed assets);
`StreamOptions.copy = true` makes the mixer keep its own copy.

Memory per open stream: the decoder arena, sized to the file by opening it twice (about 180 to 225 KiB for music; the
first open in a transient arena of the cap measures the need), plus a resampling buffer of about 8 KiB. These are
allocated by `openStream` on the game thread and freed on reclaim. Opening reads and checks the whole Ogg page structure
(page walk and checksums, about 4 ms for a 3.3 MB file and 1.7 ms for 1 MB), decodes the headers and, for a loop point, proves the
seek works.

### Streaming design: decode on the audio thread

The audio callback decodes the stream itself, into buffers created at open. The alternative, decoding ahead on a worker
thread into a ring, would need a second thread, a ring protocol and an underrun policy, to save a cost that is tiny:

| Case (desktop, ReleaseFast, 1,024-frame chunk, Linux x86_64) | Average | Worst |
|---|---|---|
| 48 kHz mono tone fixture, loop wraps to the start | 12 to 14 us | 35 us |
| 44.1 kHz stereo tone fixture, resampled, loop seeks to frame 4000 | 18 us | 48 to 83 us |
| 60 s stereo 44.1 kHz noise and tones, Vorbis q5 (131 kbps), wraps to the start | 22 us | 44 to 70 us |
| the same file, loop seek into the middle | 22 us | 140 to 160 us |
| 60 s stereo 48 kHz, q10 (440 kbps), loop seek into the middle of 3.3 MB | 30 us | 500 us |

(`zig build audio-demo -- --bench FILE.ogg [--loop-start FRAME]`; the chunk budget at 48 kHz is 21.3 ms, so the average is
about 0.1 percent and a loop seek at most 2.5 percent. Mobile cores run several times slower; the margin stays large.)
The worst case is bounded: a chunk decodes at most 1,024 times the file's rate ratio plus a few frames (at most four
times 1,024 at 192 kHz), and at most one loop seek of a binary search over the page index plus a linear scan of up to
64 KB. The callback never allocates, takes no lock and does no I/O on this path: the decoder lives in its arena, the
bytes are in memory, and `Stream` slots, buffers and the 1,024-frame scratch are fixed.

Resampling from the file's rate to 48 kHz uses a Catmull-Rom spline on the decoded frames (one frame of history, two
of lookahead), not the band-limited filter SDL applies to clips. It is exact when the rates match (a plain copy) and
smooth otherwise: against a fitted 440 and 660 Hz tone from the 44.1 kHz fixture the largest deviation is 0.016, the
same as the decoder's own error before resampling. It is not a band-limited filter, so high frequencies near the
source's Nyquist alias slightly; a bake that resamples music to 48 kHz once keeps the exact path and the best quality.
Streams take no pitch control.

A loop is seamless because the decoder is sought inside the same callback that hits the end: the next frames are decoded
into the same buffer, contiguous with the last, so the resampler interpolates across the seam and a looping stream of a
whole number of source periods has no step there. A wrap seeks the decoder back to the first frame and then to
`loop_start`, the same two seeks `openStream` ran on a fresh decoder to prove the loop point, because stb's seek
depends on where the decoder was (on 50,000 damaged files that passed the probe, a seek from the end of the file and
the two-step seek gave identical results). A seek that fails there ends the stream: it plays silence and retires, it
never aborts. The crossfade from full gain is constant-power: the outgoing gain is the square root of the remaining
fraction and the incoming gain the square root of the elapsed fraction, so their squares always sum to one. A
crossfade that starts while either stream is mid-fade (a fade in, a stop or a pause) starts from the gains the streams
have at that moment, so it is not constant-power for that first stretch.

Threading: the game thread opens, controls and reclaims; the audio thread owns playback state. A stream control call
enqueues one command on the same 256-entry ring as voices (stream controls use the reserved control slots, and a full
ring returns false and counts `droppedCommands()`; `setStreamVolume` is the exception and uses no slot). A slot moves `free`, `open` (published by the open and the command
release), `retired` (stored by the audio thread when the stream ends, after which it never touches the slot) and back
to `free` when the game thread reclaims it. Both gain and fade state are audio-thread only; the game thread reads the
state and the played-frame count through atomics. `Mixer.renderOffline` mixes on the calling thread for tools and
benchmarks, only while the device is paused. `zig build audio-demo -- --check` runs headless on SDL's dummy driver,
loops a stream past its length, crossfades to a second one and asserts the played-frame counts; it is part of
`zig build test`, along with the tests in `src/audio.zig` (`zig build test-audio`) and the TSan run
(`zig build test-audio-tsan`), which now includes a producer that opens, crossfades, stops and reclaims streams and one that
adds, retunes, resets and removes [bus inserts](#bus-inserts), and one that changes [voice pan](#voice-pan) through `setVoice`, each while a consumer
thread renders. The `--check` also pans a tone hard left, hard right and to the centre and asserts the L and R peaks.

### Sound cues

A cue is one named sound with several clips (variations), so a repeated sound does not repeat exactly. `host.audio.cues`
holds `Bank`, which you make once with room for your cues and a seed, then fill with `add`:

```zig
var bank = try audio.cues.Bank.init(gpa, mixer, cue_count, seed);
defer bank.deinit(gpa);
const hit = try bank.add(&.{ hit_a, hit_b, hit_c }, .{
    .pitch = .{ .min = 0.94, .max = 1.06 }, // rate ratio picked per play
    .volume = .{ .min = 0.8, .max = 1.0 },  // multiplier picked per play
    .max_voices = 6,                        // copies of the whole cue at once
    .at_limit = .drop_new,                  // or .steal_oldest (the default)
    .priority = 10,                         // 0 is the most important; null keeps the clips' own
});
_ = try bank.play(hit, .{ .pitch = 1.0 + 0.05 * combo }); // PlayOptions also has volume, pan, loop
```

With more than one clip, a play never uses the clip you last heard. The pick, the pitch and the
volume come from the bank's own `Rng` stream, seeded by you: the same seed and the same plays give the same picks, and
the game's simulation `Rng` is never touched. A cue holds up to `cues.max_variants` (16) distinct clips, and
`PlayOptions.pitch` and `volume` multiply the cue's picks, so a rising pitch per hit is one argument. Pitch is picked
uniformly between the two ratios, which is even in practice for small ranges. `play` allocates nothing.

The copy limit is a `VoiceGroup`: `Mixer.voiceGroup(max, mode)` returns one and `PlayOptions.group` names it, so it works
with plain clips too (for example one limit for all boss sounds). A cue with several clips or a `max_voices` makes its own
group; `Options.groups` (default 128) sets how many a mixer can hand out. For a play in a group with a limit, the group's
limit replaces its clip's own `max_voices` and `at_limit`; plays outside the group keep the clip's limit. The audio thread
counts the live voices of the group at each play. At the limit, `.steal_oldest` fades out the group's least important voice, the oldest of equals (3 ms fade, see
[Voice priorities](#voice-priorities)), and starts the new one, `.drop_new` skips the new play. A skip is a normal outcome, so `droppedCommands()` does not count
it, and `play` still returns a handle for it (the handle does nothing). As with the clip cap, a full voice pool never gives
up a looping voice.

The audio thread records, per group, which clip last started (`Mixer.groupProgress`). The bank uses it so that a skipped
play does not count as heard: with clips A and B and a limit of 1, A sounds, B is skipped, and the next play after A
ends picks B, not A. Plays of one cue that are still waiting for the audio thread (several inside one audio chunk, about
21 ms) are judged by the bank's own last pick, so a skip among them can still be followed by a repeat.

Tests build a bank on `Mixer.initHeadless` and run the audio thread with `drainForTests` and `renderOffline`
(`audio/cues.zig`).

### Voice priorities

When a limit needs room, `ClipOptions.priority` says which sound gives way. It works like Unity's `AudioSource.priority` and
FMOD's channel priority: 0 is the most important and 255 the least, and the default is `audio.default_priority` (128).
The tiers of a game map straight onto it, for example 0 for what changes the fight, 100 for confirmations and 200 for texture.
`PlayOptions.priority` overrides the clip's value for one play, and `cues.CueOptions.priority` sets it for every play of a cue.

```zig
const tick = try mixer.loadWav(tick_bytes, .{ .priority = 200 });
const strike = try mixer.loadWav(strike_bytes, .{ .priority = 10 });
```

The rules, which apply wherever the mixer fades out a voice to start another (the clip or group copy limit, and the global
voice pool):

- The voice that goes is the one with the largest priority number. Among voices with the same number it is the oldest.
- A new play that is less important than that voice (a larger number) is skipped. A tie favours the new play. A skip is a
  normal outcome: `droppedCommands()` does not count it and `play` still returns a handle that does nothing.
- A stolen voice fades out over 3 ms and the new one fades in, as for any steal, so there is no click, and nothing is
  allocated on the audio thread.
- `LimitMode.drop_new` keeps its meaning and ignores priority: at the copy limit the new play is skipped even when it is
  more important. Use `.steal_oldest` where a more important sound must be able to cut in.
- A full pool still never gives up a looping voice, whatever its priority.
- When every priority is the default, the oldest eligible voice goes and the new play always starts, exactly as before
  priorities existed.

Why this tie rule: Wwise gives way to the older sound by default and offers "discard oldest" or "newest"; FMOD steals the lowest
priority first and weighs audibility inside it. GabKit takes oldest because it needs no per-voice loudness measure on the audio
thread (a measure shifts with ramps and pans, and so with timing), keeps the old behaviour as the default, and makes the outcome
the same for the same plays. A game that wants the quietest to go can give its quieter sounds a larger number.

### Voice pan

`PlayOptions.pan` and `VoiceParams.pan` place a voice between the speakers: -1 is hard left, 0 the centre and 1 hard
right. A finite value outside the range is clamped; NaN or infinity is `error.InvalidVoice` from `play` and `setVoice`,
as for volume and pitch, and queues nothing. Pan travels in the `play` and
`setVoice` commands, never as a separate atomic, so it stays ordered with the voice's volume and pitch. A `setVoice`
pan change ramps linearly over the same 3 ms as volume (no zipper noise), and a voice that has not yet been mixed takes
its pan at once. `VoiceParams` volume, pitch and pan are all optional and default to null: a `setVoice` that leaves one
out keeps it (for volume and pan, its target and any ramp in flight), so changing the volume does not recentre a panned
voice nor reset its pitch. `PlayOptions.pan` is a plain float, 0 by default.

The law is constant power with the centre at unity: with theta = (pan + 1) * pi / 4, the left gain is sqrt(2) cos(theta)
and the right gain sqrt(2) sin(theta). The centre is 1 and 1, so pan 0 changes nothing; a hard side is sqrt(2) on the near
channel (+3 dB) and 0 on the far one, and L^2 + R^2 is the same at every pan. Clips are stored as stereo (a mono source
is upmixed to L = R at load), so for a stereo clip the pan acts as a balance: the left channel is scaled by the left
gain and the right channel by the right gain, with no crossfeed. A mono-source clip therefore gets the usual
constant-power pan. Pan applies to voices only; streams have none.

Cost: a voice whose pan is 0 and whose pan ramp has settled takes the exact unpanned mix path (the same float operations
as before pan existed, so a mixer that never pans is bit-identical, which the golden hash in
`audio/insert_tests.zig` proves). The mixer picks the path once per voice per chunk; only a voice with a non-zero pan,
or one whose ramp is still running, takes the panned path. That path computes the settled gains once per chunk and runs
the sine and cosine per sample only for the frames of a ramp still in flight (a 3 ms ramp, 144 frames), so a steadily
panned voice costs two multiplies per frame. A fade tail (a stop, a steal or a clip reload) keeps the voice's pan, and a
voice on a routed bus is panned before the bus's inserts and its sum into the submix, so inserts see the panned signal. A queued command is
104 bytes (the pan adds one ramp to the `play` voice, a voice group 8 bytes); the ring stays 256 entries.

### Bus inserts

A bus can carry an ordered chain of inserts: DSP that processes the bus's submix before it is summed into the master.
The mixer provides the hook (`host/src/audio/insert.zig`); two inserts ship on it, built in and written against that
file only (`host/src/audio/defaults/`, checked by a test): a low-pass and a ducker. A game or module writes its own
(a reverb, a distortion, a limiter) the same way. A mixer that never adds an insert mixes exactly as before.

```zig
const mixer = try audio.Mixer.init(gpa, .{ .clips = 64, .voices = 32, .buses = 4,
    .insert_buses = 2, .max_inserts = 4 });          // buses 0 and 1 can carry inserts and be a sidechain key
var muffle = audio.defaults.lowpass.Instance.init(.{});        // 20 kHz: wide open
var duck = audio.defaults.duck.Instance.init(.{ .threshold_db = -35, .depth_db = 10, .attack_ms = 30, .release_ms = 500 });
const m = try mixer.addInsert(0, muffle.insert(), .{});                       // bus 0: music
const d = try mixer.addInsert(0, duck.insert(), .{ .key_bus = 1, .order = 1 }); // ducked by bus 1: voice
muffle.set(.cutoff_hz, 700);          // under the pause menu: glides there; 20_000 opens it again
```

| Call | Effect |
|---|---|
| `Options.insert_buses`, `max_inserts` | Buses `0 .. insert_buses-1` may carry inserts or be a key; `max_inserts` slots each (default 4, at most `audio.max_inserts_limit` = 32, else `error.InvalidCapacity`: the audio thread scans and sorts the slots of every insert bus at the start of each render, so the cap bounds that cost). Both are fixed at init, which allocates the submix memory (see Costs) |
| `addInsert(bus, insert, .{ .order, .key_bus })` | append to the bus's chain; returns an `InsertId`. Errors: `UnknownBus`, `InsertUnavailable` (the bus or the key bus is not an insert bus), `InsertCapacity` |
| `removeInsert(id)` | ask the audio thread to stop calling it |
| `insertRemoved(id)` | the audio thread has let go: the insert's memory is yours again |
| `reclaimInserts()` | free the slots of acknowledged removals (`addInsert` does too) |
| `resetInsert(id)` | clear the insert's audio state (its `reset`) at the start of the next render |
| `insertFaults()` | how many times an insert's output held a NaN or infinity (zeroed), per insert and chunk |

**The hook.** An `Insert` is `{ ctx, vtable }` and `VTable` is `process(ctx, frames: []Frame, info: *const Info)` plus an
optional `reset(ctx)`. `process` runs on the SDL audio thread, once per chunk of at most 1,024 stereo f32 frames (never per
sample), in place over the bus's submix. `Info` has the sample rate (48,000), the bus and, for an insert added with a
`key_bus`, `info.key`: the key bus's pre-insert frames for this chunk (`frames`), its fader at the end of the chunk
(`gain`) and `peak` (`max |sample| * gain`). A module normally does not write the table by hand: it declares
`pub const Settings = struct { ... }`, `pub const State = struct { ... }` (every field with a default),
`pub fn process(state: *State, settings: Settings, frames: []Frame, info: *const Info) void` and optionally
`pub fn reset(state: *State) void`, and `insert.Bound(M)` owns its state and settings and builds the `Insert`.
`insert.vtableOf(M)` (called by `Bound.insert`) checks those declarations at compile time and names the missing or
mistyped one. Hand-written tables work too (`ctx` is any pointer).

**Order.** The chain runs by `order` (lower first, `i16`, default 0), and equal orders run in the order they were added.
The built-ins use order 0.

**Where the gain applies.** Bus and master gain apply after the chain: the bus's inserts see its voices and streams at
their own gains, so a bus fade does not change a ducker's or a compressor's input, and a muted bus still runs its
inserts (its reverb tail keeps ringing). The key level is the exception that matches what a
listener hears: `Info.key.gain` is the key bus's fader, so a voice bus turned down to silence stops ducking.

**Threading.** The game thread owns the instance, the audio thread calls it. Nothing locks.
- *Parameters* are atomics, one per field of the module's `Settings` (`insert.Shared`; `Bound.set(.field, value)`,
  `setAll`). The audio thread loads the whole `Settings` once per chunk with relaxed loads, so each field is
  consistent and two fields set together may arrive one chunk apart. Fields are `f32`, `bool`, integers or enums of at
  most 32 bits. Modules sanitise (clamp, replace NaN) what they load; both built-ins do. A setting costs no command-ring slot.
- *Add and remove* use a fixed slot table per insert bus, as stream slots do. `addInsert` fills a `free` slot while the
  audio thread cannot see it and publishes it with a release store; the audio thread takes the chain with acquire loads
  at the start of each render (a render is one callback, however many chunks it mixes), and uses that chain for the whole
  render. `removeInsert` stores `removing`; at the start of its next render the audio thread skips the insert and stores
  `retired`, and from then on never touches the slot or the `ctx` again. A removed insert may still run in the render
  that was in progress: free or reuse its memory (`@memset`, `destroy`) only after `insertRemoved(id)` is true. The slot
  is reusable only after that too, so `addInsert` returns `InsertCapacity` while removals are unacknowledged. While the
  device is paused no render runs, so nothing is acknowledged until `resume`; `deinit` closes the device and waits for the
  callback, after which every insert is yours. An `InsertId` goes stale after reclaim (`UnknownInsert`).
- *The insert must not move or die* while the mixer holds it, until `insertRemoved`: keep a `Bound` in a stable place (a
  heap allocation, a pinned struct), not a stack local that is returned, and give a hand-written `Insert` a `vtable` in
  static storage (a `const` at file scope, or `vtableOf`'s), not one built on a stack frame.
- *Reset* is a request, not a call: `resetInsert` bumps an atomic and the audio thread runs `vtable.reset` at the start
  of its next render, in order with `process`, so the game thread never touches audio state.
- `process` allocates nothing, takes no lock and makes no syscall; the mixer allocates only at `init`.

**Pause, resume and device changes.** Inserts live in the mixer, not on the device: `pause` stops the callbacks and
leaves every filter state, envelope and delay line as it was, `resume` continues, and a device change (SDL moves the
same stream to the new device) neither calls nor resets an insert. Call `resetInsert` when the game wants a clean state
(for example after loading a save, so a reverb tail does not carry over).

**Robustness.** After each insert the mixer zeroes any NaN or infinite sample in the bus (a branch-light scan of the
chunk) and counts the chunk in `insertFaults()`, so one broken insert cannot poison the mix or the next insert in the
chain; finite but huge values are caught by the final hard clamp to [−1, 1] that stays on the master.

**Costs.** A bus with no inserts and no sidechain listener takes today's direct path and its output is bit-identical to
the mixer before inserts existed (the test renders a scenario with voices, steals, stops, ramps and a stream against a
hash taken on the pre-insert mixer). An insert bus that is currently empty costs one scan of its slots per render. A bus
with inserts (or one that another insert keys on, or that has a stolen voice's fade tail in flight) mixes its voices and
streams into a submix first, then applies bus and master gain while summing it into the output: one extra pass over
the chunk, plus the inserts. Memory is fixed at init: per insert bus two 1,024-frame submix buffers (8 KiB each) and a
144-frame tail ring (about 1 KiB), plus `max_inserts` slots; nothing is allocated for buses beyond `insert_buses`.
A key bus is submixed too, even with no inserts of its own, so its output differs from the direct path by float
rounding only. A voice stolen or stopped on a routed bus fades into the bus's own tail ring, so its 3 ms tail runs
through the inserts as well and follows the bus's gain ramps.
Measured (`zig build audio-demo -- --bench`, ReleaseFast, Linux x86_64, four looping voices on bus 0 and one on bus 1, per
1,024-frame chunk, budget 21.3 ms): bus direct 19 us on average (86 us worst); bus 0 submixed because another bus keys on
it 26 us; one low-pass stage 25 us; two low-pass stages plus the ducker 33 us (66 us worst). An insert costs a few
microseconds per chunk; the submix pass is the larger share of the difference. Mobile cores run several times slower.

**The built-ins.** Both are in `audio.defaults`.
- `lowpass` (`Settings`: `cutoff_hz` 20,000, `q` 0.7071, `stages` 1 or 2 for 12 or 24 dB per octave, `smooth_ms` 30):
  a trapezoidal state-variable filter, which stays stable and click-free while the cutoff moves. The cutoff glides
  exponentially in log-frequency with time constant `smooth_ms` (coefficients refreshed every 16 frames), so a sweep or a
  jump has no zipper noise; `smooth_ms = 0` jumps. Cutoffs are clamped to 20 Hz .. 0.45 times the sample rate. A pause
  menu or underwater is `set(.cutoff_hz, 600)` and back to `20_000`. With the cutoff at 1 kHz one stage cuts an
  8 kHz tone by more than 30 dB, two stages by more than 60 dB, and 200 Hz passes within 0.5 dB.
  With two stages each stage uses `sqrt(q)`, so the resonance peak at the cutoff is `q` for the pair (at the default
  0.7071 the -3 dB point stays at the cutoff). Changing `stages` is a step, not a glide: the second stage is held cleared
  while `stages` is 1 and starts from silence when it is switched on, so there is no click from stale state, but the
  response itself changes at once.
- `duck` (`Settings`: `threshold_db` −30, `depth_db` 12, `attack_ms` 10, `release_ms` 300, `hold_ms` 10): a sidechain
  ducker. It needs a key bus (`.key_bus` at `addInsert`); without one it never ducks. The key counts as loud while a
  16-frame block of the last `hold_ms` had a peak above the threshold (the key frames times the key fader). The reduction moves linearly in dB and covers the full `depth_db` in exactly
  `attack_ms` going down and `release_ms` coming back; the release starts `hold_ms` after the key ends. The gain is
  interpolated across each 16-frame block, so there is no zipper.

## Effects (Effekseer)

**Opt-in: off by default.** GabKit's own particle module (`docs/particles.md`, in progress) is the default for 2D
effects. Effekseer, natively 3D, is the ready-made effects path for 3D games. The host build option `effekseer`
(default `false`) builds the vendored runtime and exposes `host.efk`; pass it as a dependency argument,
`b.dependency("gabkit_host", .{ .target = target, .optimize = optimize, .effekseer = true })`. With the option on,
`host.efk` plays Effekseer effects (sprites, ribbons, rings, tracks, meshes and GPU particles) and draws them as a
`gpu.Layer.external` between a frame's other layers (soft particles against a 3D scene's depth when the scene keeps it), with a load-time unsupported-feature check and hot reload. The
build, the API, how a frame works, conventions, what is not supported, the Unity concept map and the licence notice
are all in [effects.md](effects.md).

With the option off, no Effekseer C++ is compiled, libc++ is not linked, `host.efk` is a `@compileError` that fires
only where it is referenced, `tests/efk.zig`, `tests/efk_render.zig` and `zig build efk-demo` are absent (the step
fails with a message; use `-Deffekseer=true`), and the drawer holds no Effekseer type: `gpu.Layer.external` is a
generic callback layer, and a frame without one costs nothing. `src/efk/shaders.zig`, the Effekseer shader artifacts
and `tests/efk_shaders.zig` need no C++ and stay in the default build and test; the shaders are described under
[Effekseer shaders](#effekseer-shaders) below.

## Build and tools

```sh
cd host
zig build test --summary all
zig build
zig build shaders -Dregenerate-shaders=true
zig build cross
zig build test-audio         # the mixer, Ogg decoding and stream tests; test-audio-tsan runs the threaded ones under ThreadSanitizer
zig build audio-demo         # stream an Ogg file or the test tones: -- [FILE.ogg] | --check (also the bus-inserts check) | --bench [FILE.ogg] | --inserts (see Audio)
zig build agent-smoke        # drive the example headless with a script (see Agent control)
zig build test-agent         # the same example as a child process: exit codes, messages, shot determinism
zig build test-reload        # UI hot reload: the reload example edits its own sources while a script runs (see UI hot reload)
zig build test-hot-reload    # asset hot reload: edits every kind of asset, breaks some, pushes a pack (see Asset hot reload)
zig build ui-editor          # the GabKit UI editor: -- [PROJECT_DIR | FILE.ui.zon], --check, --shot FILE.png (see UI editor)
zig build editkit-demo      # the editor skin demo: -- --check, -- --shot FILE.png [--bitmap]; zig build test-editkit-agent drives it through the agent path
zig build text-fx-demo       # the text effects demo (X2): -- --check, -- --shot FILE.png [--time T], -- --frames DIR N
zig build controls-demo      # the UI controls gallery: -- --check (headless, asserts) or -- --shot FILE.png (offscreen)
zig build test-controls-agent  # the controls gallery under a script that injects hover and wheel (see Mouse hover, wheel and cursors)
zig build gk-ctl             # the live-control client into zig-out/bin (see Agent control: live)
zig build test-agent-live    # the example driven over its socket by gk-ctl
```

A game's own `zig build dev` (from `host.addGame`) is the watcher that rebuilds on save and relaunches the game: [dev-loop.md](dev-loop.md).
`GameOptions.host` sets the host package's build options (`effekseer`, `profiler`, `check-revision`, `asset-hot-reload`,
`ui-hot-reload`) for both profiles of such a game; an Android app takes the same type as `AndroidApkOptions.host`.

`scripts/shaders.sh` covers `quad.vert`, `sprite-instanced.vert`, `sprite-particle.vert`, the fragment shaders and the
Effekseer shaders (below). For Metal it moves the two instanced vertex shaders' storage buffers behind their uniform
block, as it does for the paint table.

Normal builds embed checked-in SPIR-V and MSL. The shader regeneration option enables the pinned
glslang and SPIRV-Cross packages. Regeneration uses CMake, Ninja and Python 3. Each MSL header comment
and SPIR-V debug record contains the source SHA-256. The host test checks those records and the artifact
digests. DXIL is deferred.

Desktop Linux, Windows and macOS use castholm's Zig package for SDL 3.4.20. Linux builds against the
package's bundled Wayland, X11 and xkbcommon headers and includes the offscreen video backend. Native
macOS builds use the system SDK. On Vulkan, the host preflights loader and physical device capability
before SDL creates the GPU device. The probe excludes devices that lack required features or report a
non-conformant driver. It uses SDL's high-performance device-class order (discrete, integrated, virtual,
CPU, other) and rejects a Vulkan 1.0 device that ties or outranks the best Vulkan 1.1+ class. The drawer
requires sampled R8 arrays and RGBA8 color targets. macOS uses Metal and the MSL shader set.

`zig build shot --` accepts the same arguments as `ui-shot` and can append `--benchmark 240` for fence-complete
frame latency. The default measures warm geometry cache hits. Add `--uncached` to advance the
revision every frame and include full geometry preparation and upload, as in older baselines.
Both tools load the shaped text catalog from `<file.uib>.fonts.zon`, emitted by
`ui-bake --fonts`. The font asset root is the directory relative to which the catalog names its font
files. Pass `--mode bitmap` or `--mode sdf` to override the catalog's glyph modes in a screenshot.
Use `--scaler expand` or `--scaler match:0.5` to override the document scaler and `--safe L,T,R,B`
to set safe insets in drawable pixels.
Set `VK_DRIVER_FILES` to select a local Vulkan ICD. `zig build sdf-shot -- <out.png>` renders the outline
and shadow fixture. The portrait example takes a Forge `.uib`, its image asset base, the font asset
root and an optional snapshot path. Drag or wheel-scroll and tap to highlight the hit node.
Pass `--benchmark 240` in place of the snapshot path for 1080 × 2160, fence-complete direct presentation
timing after warm-up. The default measures cached Forge geometry plus the live overlay.
Add `--uncached` to rebuild and upload Forge geometry each frame for comparison with older
baselines. The example uses immediate presentation when the window supports it.

`zig build text-stress` runs Fill, Random colour, Random rich text and Rainbow on a 1080 × 2160
reference canvas, with a vsynced window and a GabKit statistics panel. Press Space or tap to advance
and Esc to quit. `--no-vsync` runs the window without callback pacing, using immediate presentation
if available and mailbox otherwise. It logs the selected mode and fails if neither mode is available.
`--bench` runs both presets offscreen with 300 measured frames per phase. It prints
the load averages from `/proc/loadavg` at startup and flags a one-minute average above 2 in each table.
SDF is the default. Pass `--bitmap` for coverage glyphs and `--standard` or `--dense` to select one preset.
`--rich-percent N` sets the share of rows replaced each frame (default 25). `--video FILE.mp4` captures
both SDF presets at 60 fps with ffmpeg and writes a 540 × 1080 `-discord.mp4` copy. `--shots DIR`
writes four PNGs and a 540 × 1080 animated rainbow GIF with ImageMagick. The tool uses a local
monospace family when available, accepts `--font` for a local monospace font, and falls back to
bundled Noto Sans with approximate diagonal bands. The host's default ReleaseFast build measures
UI update and layout, text-engine layout including shaping and rasterization, command emission,
and atlas snapshot plus drawer preparation and submission. Each phase also reports median times for
snapshot capture, copying queued atlas updates and querying the target, preparing geometry and waiting
for the vertex slot, staging uploads, acquiring the
command buffer and any swapchain image, encoding the passes and uniforms, and submitting. Use
`--bench --uncached` for a matched run with geometry reuse disabled. On Linux the benchmark uses
app-thread CPU time. **Frame, no vsync** is wall-clock time from the start of the render workload
through completion of its GPU submission fence, waited once per sample before starting the next frame.
It includes UI work, driver work and waits, and GPU execution. The `--no-vsync` window measurement
also includes the live panel and any wait for a swapchain image. In mailbox mode the display still
selects completed images at vblank. The offscreen benchmark and video measurement omit the panel,
swapchain, readback, encoding, and frame pacing. The panel shows median, p95, and FPS implied by
the median. It leaves this timing blank during normal vsynced desktop use. Bench and video first
warm Fill and Random colour for 60 frames each and run one full warm-up cycle of each rich phase. They reset the
phase and seed before sampling, so the results describe a repeated sequence with warm caches.
Video measures both presets without capture, then replays the sequence and checks each frame's
glyphs, layout calls, draws and atlas upload counts, bytes and pages against those samples. A
separate overlay shows the measured frame's counts, rolling one-second median and p95, and
allocations since warm-up. Allocation counters cover GabKit's Zig allocators and SDL memory calls.

Add `--intl` for Re-wrap and Re-wrap + churn. A single column of 28 standard or 56 dense
paragraphs follows a three-second width sweep from 361 to 1032 canvas pixels, updated once per
frame. The panel shows the current wrap width and total line count, including lines below the
visible area. The inputs cover NFC and NFD Vietnamese with up to four combining marks on one
base, Arabic joining and Hebrew in separate RTL paragraphs, emoji ZWJ/VS16 sequences, flags and
skin tones in Latin and Vietnamese, and unspaced Japanese, Chinese and Thai. The text engine
uses one base direction per paragraph. Mixed-direction reordering is U7 work. Unspaced Thai
uses the Unicode line breaker without dictionary segmentation and can overflow a narrow column.
Desktop uses bundled Noto Sans and local Noto Arabic, Hebrew, Thai and CJK faces at Fedora
package paths. `--intl` checks all four paths at startup and reports any unavailable faces.
The emoji sequences still pass through segmentation and shaping and can produce blank advances.

Churn replaces one in four paragraphs per script per frame with seeded sentences of approximately
the same visible length as each script's sample to keep wrap line counts comparable. It cycles
through a finite repertoire of Han characters. Churn is an exception to steady-state zero
allocation because new glyphs can trigger font fallback allocations and grow atlas storage.
Bench and video warm each phase for 300 frames,
then reset the sentences and RNG while continuing through the Han repertoire so new glyphs can
reach the atlas during measurement. `--bench --intl` reports width, lines, word-cache hits and
misses, atlas growth and evictions alongside the usual table. `--video FILE.mp4 --intl` measures
and replays ten seconds per phase and preset, for a 40-second video and a Discord-sized copy.
Both actions accept SDF or `--bitmap`. Android mode `debug.gabkit.textstress.mode=intl` runs the
two phases for both sizes and glyph modes, with bundled Noto Sans and Japanese plus the system
font catalog for fallback.

Use `zig build text-stress -- --bench --paint --standard` for the paint workloads, including scrolling
and parked lists with a ticking label, clipped panel fades with a stationary or previously scrolled
list, a hidden tween, a button pulse beside a scrolled list, and scrolling rows with clipped bars.
Scroll runs through a 200-row list with a kit-item sprite and text per row. Slide moves the text panel
and Fade and Tint update its inherited RGBA. Add `--no-paint-table` for the matched CPU path with
geometry caching still enabled. The benchmark reports vertex and paint bytes per frame, draw counts,
rebuilds, patches, and scroll margin exits. `--parity DIR` writes matched CPU and table snapshots
and checks whole-pixel cases before reporting fractional pixel differences. See the
[RTX 3060 and lavapipe measurements](paint-table-benchmark.md).

`zig build horde` runs the animated horde: 400 enemies (Up/Down changes the count by 100, Space pauses,
Escape or the platform back action quits) wandering a 1080 × 2160 arena, attacking a hero marker at the
centre, flashing on hits and dying into an edge respawn. The simulation owns every state duration and
only tells the sprite player which clip to show. A build-time Zig program generates the art
(`tools/horde-gen.zig`), which the baker packs into three pages at a 384-pixel cap. The demo uploads
them as a `gpu.SpriteSheet`, keeps its index array across frames and re-sorts it with per-index y keys and
scratch using `gk_anim.resortByYKeyed` while the count is unchanged (`sortByY` after a change), and writes one
16-byte `SpriteInstance` per sprite (all shadows, then the sorted bodies and the hero) into a `.sprites` layer
with `gpu.writeSprites` over render columns that `update` writes where an entity changes
over a `.world` layer of background solids. That is one instanced draw plus one solid draw, with a third draw
for the text HUD. `--legacy` selects the former path, one `gpu.World` sprite per quad sorted with `sortByY`
every frame. `--full-sort` keeps the instanced layer but sorts from scratch. Both are for A/B runs.
`--count N` changes the starting count, up to 10,000. `--shot FILE.png` writes a frame and
`--video FILE.mp4 --seconds S` records 60 fps, writing a 540 × 1080 Discord copy under 10 MB plus a
`-full.mp4`; both paths resolve from the repository root. `--check` runs 1000 enemies offscreen for 300
frames with the HUD label rebuilt every frame, and asserts zero allocation after warm-up, two world
draws (the background and the sprites) and at most three draws overall, all three pages submitted, every
clip played and an impact event. It also prints the median update, build (sort included, and shown
separately), prepare, staging and encode times from `Frame.profile`, and the mean upload bytes per frame. In a window,
F3 shows the frame profiler overlay (Frame profiler; horde opts in with `profiler_key`). `zig build test` runs
`--check` from the debug modules; without a Vulkan device it prints `horde check skipped:` and passes.

`zig build army` is the large-crowd companion (`tools/army.zig`, art from `tools/army-gen.zig`, which imports horde-gen's raster
helpers; both demos share `tools/demo-common.zig` for the HUD, CPU clock and ffmpeg pipe). Tents spawn soldiers, a free soldier
takes a slot in the nearest open squad of its team within 1200 units of its tent (else a squad forms beside the tent), and a full
10 x 10 squad marches along waypoints, halting to strike in a front-to-back wave. The field grows with `--count` (default 20,000,
max 200,000; `--prefill` seats everyone at the start). Three layers: a `.world` background, a static decor `.sprites` layer with a
constant `revision`, and one `.sprites` layer for shadows then Y-sorted soldiers and tents. The persistent order is resorted with
`resortByY` each frame and only the y range in view is walked, so the camera (`origin`, `scale`) is the only thing that changes
when it pans or zooms. `--check` runs 600 frames offscreen at 1920 x 1080 and asserts zero allocation after warm-up, one draw for the
crowd and at most four overall, instance uploads equal to the crowd layer alone after warm-up (the decor stays resident),
full population with nobody free,
a sorted order and culling. `--video FILE.mp4` records 20 s at 60 fps (plus a 960 x 540 Discord copy), `--shot FILE.png` one frame.

`zig build anim-edit -- <png-folder | project-root>` is the sprite animation editor (`tools/anim-edit.zig` and `tools/anim-edit/`): Dear ImGui
1.92.9b through the shared shell in `tools/imgui/` (see [Dear ImGui tools](#dear-imgui-tools)), the in-process sprite baker (`gk_sprite_bake` from the
root package, built without astc-encoder) and the real `Drawer` for the preview. See [Editing animations](anim.md#editing-animations).
`zig build test-anim-edit` runs its model and project tests (manifest round trip, pivot math, edits, set discovery, starter
manifests), a headless UI shot and scripted single-set and project sessions on lavapipe.

### Dear ImGui tools

`host/build.zig` shares the Dear ImGui setup between dev tools, behind the root-only gate: the `imgui` and `cimgui` dependencies are lazy, so
packages that depend on host never fetch them and see no ImGui module or step. `imguiSources` resolves them and applies the source patches
once per build (SDL GPU backend depth clip on; `struct ImGuiContext` renamed in `cimgui.h` so translate-c accepts it).
`addImgui(b, modules, sources)` builds the static library (imgui, SDL3 and SDL GPU backends, cimgui, `tools/imgui/gk_imgui_backend.cpp`) and
the shell module for one target and optimize mode; `addImguiTool(b, modules, imgui, name, root_source)` returns an executable that imports
the shell as `gk_imgui` and links the library. `tools/imgui/imgui.zig` is the shell: `c` (cimgui), `init`/`deinit`, `newFrame`, `render`
into a color target, `textureRef` and small text and input helpers. `init(null, device, RGBA8)` runs headless into an offscreen texture (no
window or input; set `DisplaySize` and `DeltaTime` each frame), which is how `--shot` and `--check` work. The pinned imgui is the plain
1.92.9b tag, not the docking branch, so tools use fixed panels. A new tool calls `addImguiTool` next to `addAnimEdit` in `build.zig`.

```sh
zig build example -- <resss02.uib> <asset-base> <font-asset-root> [screenshot.png]
zig build shot -- <resss02.uib> Forge 1080 2160 forge.png <font-asset-root> --assets <asset-base>
```

### Effekseer shaders

`shaders/effekseer/` holds Effekseer's 23 shaders (13 vertex, 7 fragment, 3 compute for GPU particles), their
SPIR-V and MSL, and Effekseer's MIT `LICENSE`. They derive from Effekseer 1808 (commit
`b5700082b49bc5f919610880dafddc90211a9a4e`): its Vulkan GLSL in `Dev/Cpp/EffekseerRendererVulkan/.../Shader`,
itself generated from the HLSL. `scripts/efk-shaders.py` rewrites only the `set`/`binding` qualifiers to SDL's
layout and keeps binding indices, with one change to the sources: the six model vertex shaders declare their instance
arrays as `[18]`, not Effekseer's `[40]`. SDL's Vulkan backend binds every uniform block with a 4096 byte range, and the
advanced model block (160 bytes plus 208 per instance) is 8480 bytes at 40 instances but 3904 at 18. The recorder batches
model draws by the same 18 (`kModelInstances` in `src/efk/renderer.cpp`, asserted to fit at compile time):

| Stage | Uniforms | Samplers | Storage buffers |
|---|---|---|---|
| vertex | set 1 | set 0 | set 0 after the samplers |
| fragment | set 3 | set 2 | none |
| compute | set 2 | set 0 | read-only: set 0 after the samplers; read-write: set 1 |

Effekseer's pixel uniforms sit at binding 1, so `num_uniform_buffers` is 2 and slot 0 stays unpushed (the drawing code
pushes only slot 1; SDL binds an empty block for slot 0). A sampler
count is the highest binding plus one: bind a dummy texture in every gap. `src/efk/shaders.zig` is generated with
the sources and lists, per shader, the embedded SPIR-V and MSL, entry points (`main`, MSL `main0`) and the
`SDL_CreateGPUShader` / `SDL_CreateGPUComputePipeline` counts and thread counts. For MSL, `shaders.sh`
compiles a variant whose storage buffers move behind the uniform buffers (`[[buffer(U + n)]]`, read-only before
read-write); the variant is not committed.

`tests/efk_shaders.zig` proves four things. Every vertex shader's uniform blocks, summed from the GLSL declarations, fit 4096 bytes. It parses each SPIR-V module's descriptor sets and bindings and each
MSL's `[[buffer]]`, `[[texture]]` and `[[sampler]]` indices, and compares them with the table and SDL's rules (MSL
storage buffers follow the uniforms, read-only before read-write). On the host's Vulkan device it creates all 20
graphics shader modules and 3 compute pipelines, plus 13 graphics pipelines, one per vertex and fragment pair as
Effekseer's renderer combines them (vertex input from the shader's `in` attributes, one RGBA8 target, no depth),
without Vulkan validation layers (none are installed on the test machine), so acceptance by the driver (lavapipe) is
the check, not a validation pass. It does not compile the MSL: Metal tooling is not available here, so the Metal side is
checked by parsing only.

Upgrading Effekseer, from a checkout at the new tag:

```sh
python3 -I host/scripts/efk-shaders.py remap <Effekseer checkout>   # sources, LICENSE, src/efk/shaders.zig
cd host && zig build shaders -Dregenerate-shaders=true               # SPIR-V, MSL, SHA256SUMS
```

## Mobile

The root `zig build cross` also invokes the host cross build. The host produces
`host/zig-out/cross/{arm64-v8a,x86_64}/libmain.so` for Android API 29. Zig compiles pinned SDL 3.4.20
sources with the NDK sysroot. Set `ANDROID_NDK_HOME` to override the checkout at
`~/Android/Sdk/ndk/27.1.12297006`. The build generates its SDL config header in the Zig cache. It
includes Android video, events, touch and IME, Vulkan GPU, AAudio and OpenSL ES, and the core filesystem,
JNI, threading and timing support, and the joystick and haptic backends. SDL_Renderer backends, GL/GLES, sensors, camera
and HIDAPI are disabled. SDL's no-op HID JNI registrations keep the Java glue compatible. Android
outputs are linked with 16 KiB ELF load alignment. The cross build defaults to Debug (a compile check: nothing consumes
its output) and strips the libraries; pass `-Dcross-optimize=safe` for libraries to ship. Root `-Dcross-optimize` and
`-Dcross-strip` also configure the host cross build. `cd suite && zig build cross` runs the core, ui and host cross builds in one graph.

A consumer declares a path or package dependency on `gabkit_host`, passes its own `target` and
`optimize` to `b.dependency`, and uses the resulting `gk_host` module. The target-configured shaped
text engine is available as `gk_host.text`. On Android, pass the configured host module and the
game root exporting SDL callbacks to `addMobileApp(b, host_module, game)` for a standalone
`libmain.so` compile step. Run `zig build consumer` in `host/` to build the fixture natively and
for both Android ABIs. The host cross step runs the same fixture.

### Android APK

Use `host.addAndroidApk(b, dep, options)` for an installable APK. Its game callback runs once per
selected ABI (see "ABIs per profile" below) and returns the game module for the supplied target and optimization mode. The helper
adds the `gk_host` import and uses `addMobileApp` to statically link SDL into each `libmain.so`.
The generated `<application_id>.MainActivity` subclasses the pinned SDL Java activity and loads
`main`. The APK bundles DEX and the native libraries of the selected ABIs. The libraries are stored with 16 KiB
alignment and Android loads them directly from the APK.

**ABIs per profile (GKIT-D139).** `Options.abis` (`host.AndroidApkOptions`, a slice of `host.AndroidAbi`: `.arm64_v8a`,
`.x86_64`) picks the native ABIs an app builds. Null takes the profile's default: a `profile = .dev` app builds `arm64-v8a`
only (a phone; the x86_64 compile is the long half of a dev build), a `profile = .release` app builds both. A dev APK
therefore does not run on an x86_64 emulator or Chromebook: add `.abis = &.{ .arm64_v8a, .x86_64 }` to the dev app for that,
or `.abis = &.{.arm64_v8a}` to a release app to ship arm64 only. An ABI left out is not compiled, stripped, archived under
`symbols_dir`, packed into the APK or AAB, listed in the Gradle `abiFilters`, or uploaded to Crashlytics. An empty or repeated
list is a configure-time error. `zig build cross` still compile-checks both ABIs.

To migrate, change `create_game(b, dep, target, optimize)` to
`create_game(b, dep, target, optimize, modules: host.AndroidApkModules)`. Use `modules.gk_host`,
`modules.gk_ui`, and `modules.asset_ndk` for any matching imports in the game and its submodules.
For a separate dependency lookup inside the callback, pass its `target` and `optimize` to
`b.dependency("gabkit_host", .{ .target = target, .optimize = optimize })` to resolve the same
per-ABI host and imports. Reserve the consumer-target `dep` argument for package paths.

APK steps require Zig, the Android SDK and NDK, and JDK 17 or newer (`java`, `javac`, `jar`, and
`keytool` for debug signing). For the default target SDK 36, install SDK platform `android-36` and build-tools
`36.0.0`. Change `target_sdk` (34 or later) and `build_tools_version` in the options to select
other installed versions. SDK lookup uses `ANDROID_HOME`, then `ANDROID_SDK_ROOT`, then `~/Android/Sdk`.
The NDK still follows the native Android lookup above. The SDL glue uses Java 11 bytecode and
compiles against the selected Android platform JAR. Set `native_step` to a build step to compile
both APK libraries with only the NDK. The `test`, `consumer` and `cross` steps run without the
JDK, Android platform JAR or build-tools.

```zig
const apk = host.addAndroidApk(b, dep, .{
    .create_game = apkGame,
    .assets = b.path("assets"),
    .identity = .{
        .application_id = "dev.example.game",
        .label = "Example Game",
        .version_code = 1,
        .version_name = "1.0",
        .min_sdk = 29,
        .target_sdk = 36,
        .orientation = .portrait,
        .icons = &.{
            .{ .density = .mdpi, .path = "icons/mdpi.png" },
            .{ .density = .xhdpi, .path = "icons/xhdpi.png" },
        },
        .vibrate = true, // adds android.permission.VIBRATE for host.haptics; other permissions go in .permissions
    },
});
b.step("apk", "Build the Android APK").dependOn(&b.addInstallFile(apk, "game.apk").step);
```

See the [consumer build](../host/tests/consumer/build.zig) for the `apkGame` callback. Icon
paths are relative to the game's build root or absolute. Supply density-specific PNGs.
The manifest enables hardware acceleration and the game category, and uses portrait orientation
by default. Android version codes are positive integers up to 2,147,483,647.

`Identity.orientation` (`portrait`, `landscape`, `sensorPortrait`, `sensorLandscape`, `unspecified`) is the manifest's
`screenOrientation`, and the host also sets `SDL_HINT_ORIENTATIONS` from it before the window is created
(`app.orientationHint`): SDL asks for an orientation again from its resizable window and would override the manifest
(`sensorLandscape` became a full-sensor window). `portrait` is `Portrait`, `landscape` is `LandscapeLeft` (a fixed landscape),
`sensorLandscape` is `LandscapeLeft LandscapeRight`, `sensorPortrait` is `Portrait PortraitUpsideDown`; `unspecified` sets
nothing. Not an exact copy of the manifest: for the two sensor names SDL asks for its `USER_LANDSCAPE` and `USER_PORTRAIT`
orientations, which follow the user's rotation lock, where the manifest's `sensorLandscape` and `sensorPortrait` ignore it. A hint the game set itself (in `Config.pre_init`, or `SDL_ORIENTATIONS` in the environment) wins. The value reaches
the host as the `android-orientation` build option that `addAndroidApk` passes, so the generated activity does not call into Zig.

The manifest handles the Android configuration changes it can declare. On Android 12 and newer,
theme palette, overlay, or navigation mode changes can change the assets paths, which Android
does not expose as a manifest `configChanges` flag. Android can recreate `MainActivity` in that
case, and SDL 3.4.20 exits the process by default. The game relies on the save-on-`.background`
contract to restore progress on the next launch. Re-entrant host initialization is a tracked
follow-up because enabling SDL activity recreation can re-enter `main()`.

**Targeting Android 16 (API 36, the default).** What an app that targets 36 gets, checked against the generated activity and
manifest:

- *Edge-to-edge cannot be opted out.* The window always draws behind the system bars. Nothing here used the opt-out
  (`windowOptOutEdgeToEdgeEnforcement`): `.immersive` hides the bars and works from insets, `.visible` already ran under the
  enforcement that started at target 35. No change.
- *Predictive back is on by default.* The manifest keeps `android:enableOnBackInvokedCallback="false"` on the application, which
  Android 16 still honours, so the back gesture and button still reach SDL as `AC_BACK` and the host as `Event.back`. Without
  that attribute the key would no longer be delivered at target 36. The opt-out is a stopgap in Android's own plan: a
  future Android version can remove it, and the move to `OnBackInvokedCallback` needs SDL support first.
- *Orientation, resizability and aspect-ratio limits are ignored on displays of 600 dp and wider* (tablets, foldables, desktop
  windowing). Android exempts apps that declare `android:appCategory="game"`, which the manifest does, so a portrait game stays
  portrait there. If a device shows it resized anyway, the activity already declares `screenSize`, `smallestScreenSize`,
  `screenLayout` and `orientation` in `configChanges`, so it is not recreated and the host gets `Event.resized`.
- *Local network protection* (a runtime permission for LAN access) is opt-in on Android 16. The dev profile's live control listens on
  loopback only, which is not covered.
- Not affected: foreground services, job scheduling, exact alarms, media permissions and health permissions (GabKit uses none),
  and the 16 KiB page size (already met).

A phone run must confirm: the back button and gesture still raise `Event.back` on an Android 16 device; a portrait game on a tablet or
the resizable emulator stays portrait and redraws after a window resize; and the system bars and cutout behave as before in both
`system_bars` modes.

**Android game thread.** SDL runs `main` on a thread it creates in a static method with no hook
(`new Thread(new SDLMain(), "SDLThread")`), so ART's default stack of about 1 MB applied: a game with a 1.26 MB frame overflowed
it on a device while desktop's 8 MB main thread hid the whole class. The build patches `SDLActivity.java` into a copy (the pinned
source is not modified or copied into the repository) to `new Thread(null, new SDLMain(), "SDLThread", 8388608L)`: an 8 MB stack
(`android_apk.zig`: `game_thread_stack_bytes`, `patchSdlActivity`). The patched text must occur exactly once, and the whole
file is hashed against the reviewed SDL 3.4.20 file, so an SDL upgrade stops the build until the patch is re-derived. A stack
size is a hint, which ART honours. Both packaging paths use the patched file. A frame over about 256 KB is still a smell: keep
big buffers off the stack. (Zig 0.17.1 has no per-function stack report: `-fstack-report` prints nothing, so there is no build-time
large-frame check.)

Set `.assets` to a source or generated directory. For example, `assets/audio/menu.ogg` is available
to `SDL_IOFromFile("audio/menu.ogg", "rb")`. The APK build caches the directory tree by path
and file content. Assets must contain no symlinks. It stores `png`, `ogg`, `mp3`, `webp`, `ktx`,
`zip`, `jpg`, `jpeg`, `wav`, `opus`, `ktx2`, `mp4`, and `webm` files uncompressed
by default and deflates the other files. Set `.stored_asset_extensions` to replace the list with
case-insensitive extensions without leading dots. The consumer smoke checks the exact bytes read
through SDL from `fixture/message.txt`.

The build prints each ABI's GNU build ID and installs an unstripped library at
`zig-out/symbols/<abi>/libmain.so`. The stripped APK library has the same build ID.
Set `.symbols_dir` to choose a different directory relative to the install prefix when building
multiple APKs. Archive the symbols with each APK and use the matching ABI and build ID to
symbolize a tombstone or an ELF-relative program counter with the NDK tools.

```sh
ndk-stack -sym zig-out/symbols/arm64-v8a -dump tombstone.txt
llvm-symbolizer --obj=zig-out/symbols/arm64-v8a/libmain.so 0x1234
```

Debug signing shares the Android Studio key at `$ANDROID_USER_HOME/debug.keystore`, defaulting
to `~/.android/debug.keystore` when the variable is unset. The build creates it if missing, using
alias `androiddebugkey` and `android` for both passwords. Clearing Zig's caches preserves this key.
Set `.identity.signing` for a release:

```zig
.signing = .{ .release = .{
    .keystore = b.graph.cwdRelativePath("/path/to/release.jks"),
    .alias = "release",
    .store_password = .{ .env = "GAME_STORE_PASSWORD" },
    .key_password = .{ .file = "/path/to/key-password.txt" },
} },
```

Both password options accept an environment variable name or a password-file path. The path can be
absolute or relative to the game's build root. Omit `key_password` when the store password also
unlocks the key. Keep the keystore and any password
files outside source control. To upgrade snkrx's existing MonoGame app in place, set
`.application_id` to its published ID and `.version_code` above its last published code.
Point `.keystore` and `.alias` at its existing release key and supply its passwords from the
environment or files as shown above. The helper emits APK Signature Scheme v2 and v3 signatures.
The Gradle-free pipeline has no AAB output. An app with Maven dependencies builds an AAB too, see
[Android third-party SDKs](#android-third-party-sdks-gradle).

### System bars, cutout and gesture exclusion

An Android game is immersive by default (`Identity.system_bars = .immersive`): the status and navigation bars are hidden until
the player swipes from an edge (they come back transiently), and the window draws behind the display cutout (the notch). The
generated `MainActivity`, the same in the release and the dev profile, does it:

- Before SDL's `onCreate`: `layoutInDisplayCutoutMode = SHORT_EDGES` (Android 10 needs it set; SDL sets its mode only on
  Android 11 and newer, and without applying it).
- `gkApplySystemUi()` hides the bars (Android 11 and newer: `setDecorFitsSystemWindows(false)`, an inset controller with
  `BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE`; Android 10: the immersive-sticky flags and `FLAG_FULLSCREEN`). SDL queues its own
  window style (bars visible) from `onCreate`, so it runs after `super.onCreate`, again from a post that lands behind SDL's
  message, and on every `onWindowFocusChanged(true)`: the bars stay hidden after the share sheet, an app switch or a swipe.
- `GkSurface` replaces `SDLSurface` (through `createSDLSurface`) and its inset handling. SDL's safe area is the union of the
  system bars, the system gestures, the mandatory gestures, the tappable element and the cutout, and it reports nothing on
  Android 10. `GkSurface` reports **system bars, cutout, mandatory gestures and tappable element** on every API level (Android
  10 reads them from the getters, but not its system-window insets: with the stable layout flags they include the hidden
  navigation bar, about 48 dp at the side in landscape with three buttons, and at the bottom the keyboard the system pans the
  window for. The bars are hidden, so Android 10 gets the cutout, the mandatory gestures and the tappable element, as Android 11
  does. Android 10's cutout and gesture values have not been seen on a device: check one), and publishes the system gesture insets, the back-gesture strips, in `MainActivity.gkGestureInsets`. The
  keyboard shown or hidden signal is copied from SDL's code.
- The check that the Java is still SDL's: the build hashes `SDLActivity.java` and `SDLSurface.java` against the reviewed
  3.4.20 files and stops on a difference (`android_apk.zig`: re-derive the thread patch and `GkSurface`, update the SHA-256).

`.visible` keeps the activity that predates this, byte for byte: bars shown, no cutout drawing, SDL's inset handling. A game
that wants the bars sets it in its identity:

```zig
.identity = .{ ..., .system_bars = .visible },
```

Do not call `SDL_SetWindowFullscreen` on an immersive Android game: SDL's window style change (bars visible) fights the bars.

**Gestures.** `ctx.metrics.safe` no longer holds the back-gesture strips, so a layout can fill the screen edges. A game that has a drag
at an edge (a slider, a scroll bar) reads the strips and asks the system to leave a region to it:

```zig
const gestures = host.gestures;
const strips = gestures.insets();                  // left, top, right, bottom in drawable pixels, refreshed on every metrics change
try gestures.setExclusion(&[_]gestures.Rect{ .{ .x = 0, .y = y, .w = strips[0] + w, .h = h } });   // drawable pixels
try gestures.setExclusion(try pad.controlRegions(&layout, &buf)); // `touch` regions go in as they are
gestures.clear();
const kept = gestures.applied();                   // what the system keeps of it
```

- `setExclusion(rects) error{TooManyRects}!void` replaces the list. `Rect` is `{x, y, w, h: f32}` in drawable pixels, and
  `rects` is a slice (or array pointer) of any struct with numeric `x`, `y`, `w`, `h`, such as `touch.layout.Rect`; the
  system takes whole pixels, so a region is widened to them. Rects without area and duplicates are dropped; at most
  `max_rects` (8) distinct ones, and a ninth leaves everything as it was. Setting the held list again does nothing (no JNI);
  a changed list is one JNI call that queues `View.setSystemGestureExclusionRects` on the UI thread (a Java log line,
  `Gesture exclusion: N rects on a WxH surface`).
- **Cleared on a drawable size change** (a rotation, a resize): the rects were in the old surface's pixels. `onMetrics` clears
  and logs before `.resized` is delivered, so a game that sets its rects in `.resized` sets them for the new size. A resume or a
  safe-area change at the same size keeps them.
- The platform's rule, modelled by the pure `effective(req, pixels, gesture_insets, display_scale, limit)` and shown by
  `applied()`: only the left and right strips (the width of the gesture insets) can be excluded, the top and the bottom cannot;
  per strip the union of the rects that touch it. **With visible bars (`.visible`) at most 200 dp from the bottom**
  (`max_exclusion_dp`) is honoured: a 300 dp slider at the edge keeps its lower 200 dp. **An immersive game is exempt**: Android
  lifts the limit for a window whose navigation bar is hidden with transient bars by swipe (and on Android 10 with
  `HIDE_NAVIGATION` and `IMMERSIVE_STICKY`), which is the immersive default, so `applied()` reports the full rects there.
  `host.gestures.capped` says which applies; it comes from the `android-system-bars` build option that `addAndroidApk` passes
  (desktop builds default to immersive, so a desktop run shows the uncapped rule). The exemption is AOSP's documented behaviour
  and is not yet confirmed on a device. `applied().left` and `.right` are ascending vertical spans in drawable pixels.
- Desktop: `insets()` are the `--gk-device` preset's gesture insets scaled to drawable pixels (zero without a device), and the
  rects are recorded, so `applied()` and `gk-ctl get gestures` show what a phone would keep.
- Not available with `.visible`: the activity has no `gkSetGestureExclusion` and no gesture insets, `setExclusion` logs once and
  `insets()` is zero. The missing method is remembered, so the same list is not looked up again.
- Call it from the SDL callback thread. The Java side never calls Zig; the method posts to the main looper like `host.share`.

`gk-ctl get gestures` prints `{"insets":[l,t,r,b],"requested":[[x,y,w,h]],"max_dp":200,"synced":true,"applied":{"left":[[y0,y1]],"right":[]}}`.
`synced` is false when the activity did not take the last list.

**Device check.** On a phone with gesture navigation: the bars hidden at launch and after the share sheet, an app switch and a
swipe from the top; the notch drawn behind and `ctx.metrics.safe.top` equal to the cutout height `adb shell dumpsys window`
reports; the left and right edges free of the strips in `safe`; a 300 dp
exclusion on the left edge keeping the back swipe only above its lower 200 dp.

### Android dev loop (dev profile)

An Android app has the two build profiles of [dev-loop.md](dev-loop.md) too, declared in `build.zig` as two apps (never by a
command flag): `profile = .release` (the default; the app as before profiles existed) and `profile = .dev`. Both take
`.host`, the host package's options (the `GameOptions.host` type, `host.HostOptions`; `null` leaves an option to the package
and an app that sets none gets the host dependency it got before). History options never apply: Android compiles the rewind
history out. A game that sets `.host` or `profile = .dev`, or builds a release app with `optimize = .debug` (it passes
`agent-control = false` and `capture = false` so Debug's defaults never reach a release app), takes its host from
`modules.gk_host` in `create_game`, never from its own `b.dependency("gabkit_host", ...)` there: that is a second host instance
with other options, and two hosts in one binary split every global of the host. `requireSingleHost` panics at configure time,
naming the import, when a module of the game imports any host module (by root file, whatever the import name) that is not
`modules.gk_host`.

```zig
const dev = host.addAndroidApp(b, dep, .{
    .profile = .dev,                         // live control on; profiler and capture on unless .host says otherwise
    .host = .{ .effekseer = true },          // host.efk in the APK (docs/effects.md)
    .dev_listen_port = 0,                    // 0: a free port, read back from the discovery file
    .symbols_dir = "dev-symbols",            // apart from the release app's
    // .abis = &.{ .arm64_v8a, .x86_64 },    // dev builds arm64-v8a only unless the game opts x86_64 in (an emulator)
    .identity = .{ .application_id = "dev.example.game.dev", ... },   // its own id: it installs beside the release app
    ...                                      // assets, create_game, maven as for the release app
});
b.step("apk-dev", "Dev APK").dependOn(&b.addInstallFile(dev.apk, "game-dev.apk").step);
b.step("apk-dev-ctl", "gk-ctl over adb").dependOn(&dev.gk_ctl.?.step);   // zig build apk-dev-ctl -- shot s.png
```

What the dev profile changes, and only it:

- The app builds arm64-v8a only unless `abis` says otherwise (GKIT-D139; "ABIs per profile" under "Android APK"): it does not
  run on an x86_64 emulator without `.abis = &.{ .arm64_v8a, .x86_64 }`.
- The host has agent control on (profiler and capture too unless `.host` sets them) and the app keeps the caller's
  `optimize`. The libraries stay unstripped in `<symbols_dir>` as for any app.
- `MainActivity.getArguments()` returns `--gk-listen=<port> --gk-out <getFilesDir()>` and nothing else: the launcher is exported, so no
  intent extra may add host flags. The port is the intent extra `gk_listen` (int), else `dev_listen_port`; it applies on a cold
  start (`adb shell am start -S -n <id>/.MainActivity --ei gk_listen 4021`). The discovery file is
  `files/gk-ctl/<name>-<pid>.zon` in the app's private storage. The release activity has no `getArguments` override.
- The manifest adds `INTERNET` (live control listens on 127.0.0.1) and the build is debuggable: `android:debuggable` on the
  Gradle-free path, `isDebuggable = true` in the Gradle build type (its project and Gradle state live under a `-dev` work
  directory beside the release one). Debuggable is what lets `gk-ctl --adb` read the discovery file with `adb run-as`. Debuggable
  slows ART Java; native code is unaffected.
- `AndroidApp.profile` and `AndroidApp.gk_ctl` (a run step: `gk-ctl --adb <application id> --adb-own`, built for the build machine,
  run from the build root; null for a release app).

**Release safety by construction.** `addAndroidApp` refuses (the APK and AAB steps fail with the message; configuring still
works) through `android_apk.validateProfile`, a pure function with unit tests: a release app with `host.agent_control = true` or
`host.capture = true`, or with `dev_listen_port`; a dev app with release signing or the Firebase `release` channel; a release app
with `optimize = .debug` and release signing or a beta or release channel. The release activity has no argument hook and its
manifest has neither `INTERNET` from the profile nor `debuggable`. Native code has its own comptime gate (`net.zig`, `app.zig`):
without agent control `gk_net_listen` is not compiled. A release app passes `agent-control` and `capture` explicitly (false unless
the game says otherwise) when `optimize = .debug`, so the host's Debug defaults never reach it. `scripts/android-gradle-check.py
profiles` (in `test-android-gradle`) builds the consumer's release, release-on-Debug (`apk-release-debug`) and dev APKs and asserts
the release ones have no `gk_net_listen` in their unstripped `libmain.so`, no `gk_listen` in their dex, no `INTERNET` and no
`debuggable`, and the dev ones have all four. `addAppDistribution` also refuses, on both routes, an APK whose compiled manifest is
debuggable or whose `libmain.so` carries live control (`firebase-distribute.py`), unless `allow_dev_profile = true`.

**`gk-ctl --adb PACKAGE`** drives a running dev app from the build machine (`ANDROID_SERIAL` picks the device; `--adb-own` allows
an id outside `dev.gabkit.*`, which `App.gk_ctl` passes for the game's own id). It lists `files/gk-ctl` with `adb exec-out run-as
PACKAGE ls -t`, reads the newest discovery file whose pid `adb shell pidof PACKAGE` reports, runs `adb forward tcp:0 tcp:<port>`
(127.0.0.1 only, never `-a`), uses the forwarded port and token like `--port` and `--token`, and runs `adb forward --remove`
when the command ends. A gk-ctl killed by SIGINT or SIGKILL cannot remove its forward, so it stays (it is loopback-only) until
the next `gk-ctl --adb` to the same app port, which first removes the forwards to that port that `adb forward --list` shows for
the target device (`$ANDROID_SERIAL`, else `adb get-serialno`; other devices' forwards are left alone, and none is removed when
the serial is unknown). Do not run two `--adb` sessions against one app at once. `wait-ready` polls the same way, bounded by elapsed time. `--adb-own`
without `--adb` is a usage error. The package must be a Java package name and each file name `[A-Za-z0-9._-]+\.zon`:
adb joins its arguments into one command line for the device shell, so nothing else reaches it, and gk-ctl builds every adb
argument list from fixed words, the validated package and file name and numbers. `--adb` cannot be combined with `--dir`, `--port` or
`--token`. Exit 3 means no live game (not started, not debuggable, or no device).

The Xiaomi test device blocks `adb install`, so a dev APK reaches it through [App Distribution](#distribution) (a dev-profile app
distributes only with `allow_dev_profile = true`), and `gk-ctl --adb` then needs only a debuggable build and `adb` access to
`run-as`. Verified here: argument validation, argument lists and output parsing (unit tests), the profile rules, and the APKs'
contents. Not verified here (`unverified: device run`): `adb` itself, `run-as` and the forward on a device.

### Android third-party SDKs (Gradle)

A game that needs an AAR or JAR from Maven (Play Billing, AppLovin MAX, `com.google.android.gms`, ...) sets
`.maven` in the `addAndroidApk` options. Any field set routes that app through Gradle and the Android Gradle
Plugin (AGP); an app with an empty `.maven` keeps the Gradle-free pipeline above, whose APKs are unchanged
byte for byte. "Set" means any field differs from its default (`shrink = false` or a `lock_dir` alone counts).
Gradle needs a Linux or macOS build host; Windows fails at configure time with a message. Use `host.addAndroidApp` instead of `addAndroidApk` to get the AAB and the lock update step too
(`addAndroidApk` returns `addAndroidApp(...).apk`).

```zig
const app = host.addAndroidApp(b, dep, .{
    .create_game = apkGame,
    .assets = b.path("assets"),
    .identity = .{ ... },                       // same identity, icons and signing as above
    .maven = .{
        .dependencies = &.{ "com.android.billingclient:billing:8.3.0", "com.applovin:applovin-sdk:13.7.0" },
        .java_sources = &.{b.path("android/java")},       // .java and .kt below package folders
        .manifests = &.{b.path("android/AndroidManifest.xml")},
        .proguard_rules = &.{b.path("android/rules.pro")},
        .lock_dir = "android/lock",
    },
});
b.step("apk", "...").dependOn(&b.addInstallFile(app.apk, "game.apk").step);
b.step("aab", "...").dependOn(&b.addInstallFile(app.aab.?, "game.aab").step);
if (app.update_locks) |step| b.step("android-locks", "...").dependOn(step);   // set when lock_dir is set
```

| `.maven` field | Meaning |
|---|---|
| `dependencies` | Exact `group:artifact:version` coordinates (AARs and JARs). Ranges and `+` are rejected. Transitive dependencies, AAR resources, manifests, R classes, consumer R8 rules and native libraries are resolved and merged by AGP. |
| `repositories` | https Maven URLs searched after Google Maven and Maven Central. There are no content filters, so any listed repository can serve any coordinate; the lock files below are what pins the result. |
| `java_sources` | Source roots for the game's Java and Kotlin glue (Kotlin compiles through AGP's built-in Kotlin). Each root is its own source directory, so a duplicate class is a compile error, never a silent overwrite. |
| `manifests` | Complete `AndroidManifest.xml` files. The packaging tool folds them into one overlay for the release variant, so they win over library manifests and can carry `tools:` markers. Elements with the same tag and `android:name` (and identical unnamed ones) collapse into one; attributes that disagree, or that only one of them has (a `maxSdkVersion` on one `uses-permission` `INTERNET`), fail the build. |
| `resources` | Extra `res` directories, each a separate resource source next to the generated `res` (label, version name, launcher icons): AGP merges them and reports a duplicate resource such as a second `gk_app_label`. |
| `proguard_rules` | R8 rules added to GabKit's (`org.libsdl.app.**` and the generated `MainActivity`, both reached through JNI) and to the libraries' own consumer rules. Code that only native code or the manifest reaches needs a keep rule here. |
| `lock_dir` | Source directory (relative to the build root) for `gradle.lockfile` and `verification-metadata.xml`. When set, a build fails until both files exist (run the lock update step). |
| `shrink` | R8 minification and resource shrinking on the release build (default on). With it on, R8's `mapping.txt` is installed beside the symbols (`<symbols_dir>/mapping.txt`); archive it with the APK to deobfuscate traces. |

**What runs.** The Zig build builds both `libmain.so` files as before, strips them, installs the symbols and prints
the build IDs. It then writes a Gradle project (settings, version catalog, `app/build.gradle.kts`, the generated
`MainActivity`, SDL's Java sources, the game's glue, the manifest without package, version and SDK levels because AGP
writes those, resources, `jniLibs/<abi>/libmain.so`, assets and R8 rules) and `tools/AndroidApk.java gradle` runs
`./gradlew :app:assembleRelease :app:bundleRelease` in it. The tool prefixes `gradle-limited` when that launcher is on
`PATH` (it caps CPU and workers), and prints Gradle's log only when the build fails. The project lives in
`<zig-cache>/gabkit-gradle/<application_id>/` and is synced from the generated tree (only changed files are
rewritten), so Gradle's own incremental state survives between builds; a file lock on `<application_id>.lock` serializes
builds of one id. Gradle runs on the JDK that runs the tool (`JAVA_HOME` is set from it) and uses the in-process Kotlin compiler. Gradle builds unsigned; the Zig build signs the outputs (see Signing), giving `<application_id>.apk` and
`<application_id>.aab`. The APK matches the Gradle-free one in identity (id, version, SDK levels, orientation, label,
icons, permissions, the activity attributes), 16 KiB alignment and APK signing (apksigner, schemes v2 and v3), plus a jarsigner-signed AAB. The one deliberate difference is the
activity's `launchMode`: `Identity.launch_mode` defaults to `singleTask` here and `singleInstance` on the Gradle-free path, because
`singleInstance` would put an SDK's ad or billing activity in a separate task that the game icon cannot return to. Only the app's ABIs (`Options.abis`; arm64-v8a and x86_64 at most) are packaged (`abiFilters`), so an SDK's armeabi-v7a or x86 libraries are dropped.

**Pinned versions** (update these three together):

| What | Where | Pin |
|---|---|---|
| Gradle | `host/android/gradle/gradle/wrapper/gradle-wrapper.properties` | 9.6.0, `distributionSha256Sum` set (the wrapper jar is the official one for 9.6.0, SHA-256 `497c8c2a...a9c7`) |
| AGP | `host/android/gradle/gradle/libs.versions.toml` | 9.5.2 (needs Gradle 9.6.0 or newer and JDK 17 or newer; it builds on the JDK 25 on `PATH`) |
| Build tools, platform | `build_tools_version` (36.0.0), `target_sdk` | as the Gradle-free path |
| Maven dependencies | the game's `.maven.dependencies` | exact versions; Play Billing 8.3.0 and AppLovin SDK 13.7.0 in the consumer |

To bump Gradle, run `gradle wrapper --gradle-version <v> --gradle-distribution-sha256-sum <sum>` in a scratch project
(take the sum from `https://services.gradle.org/distributions/gradle-<v>-bin.zip.sha256` and compare the new wrapper
jar with the `-wrapper.jar.sha256` there) and copy `gradlew`, `gradlew.bat` and `gradle/wrapper/` into
`host/android/gradle/`. To bump AGP, edit `libs.versions.toml` and check AGP's compatibility table for the Gradle
minimum. After either, run the consumer's `apk-sdk`, `aab-sdk` and `sdk-locks` steps.

**Reproducibility and offline builds.** `gradle.lockfile` locks `releaseCompileClasspath` and
`releaseRuntimeClasspath` (every transitive version) and `verification-metadata.xml` holds a SHA-256 for every
artifact Gradle resolves, plugins and tools included (`verify-signatures` is off, so this is trust on first lock: the hashes
record what the first update downloaded and are not checked against publisher signatures). With both present a build fails on any version or checksum
change. Create or refresh them with the lock update step (`app.update_locks`), which regenerates both from scratch in a
separate Gradle project and writes them into `lock_dir`; commit the result. The step runs on Linux; AGP's per-OS artifacts (aapt2 and similar) would need entries from a run
on each other host OS. The first build downloads the Gradle distribution and dependencies into `~/.gradle`. After
that no network is needed: the consumer's SDK variant builds inside an empty network namespace, and
`GABKIT_GRADLE_OFFLINE=1 zig build ...` makes the tool pass `--offline` (it changes the step's inputs, so it rebuilds
once).

**Signing.** `.identity.signing` works as above, for the APK and the AAB, with the same key and password handling as the
Gradle-free path. Gradle itself never sees a key or a password (AGP would keep unsalted password digests in its execution
history under the Zig cache): the APK is signed by `apksigner` and the AAB by `jarsigner -digestalg SHA-256 -sigalg SHA256withRSA` (pinned, so release keys must be RSA) (passwords
through `:env` and `:file`, never on the command line). A relative keystore path resolves against the game's build root.
The debug key is `$ANDROID_USER_HOME/debug.keystore`. `zig build android-gradle-signing` in `host/` checks a release
build with a relative keystore, both signatures, and that the Gradle cache holds no digest of the passwords.

**Differences from the Gradle-free APK.** AGP always stores its built-in set of extensions uncompressed (for example
`gif`, `aac`, `mid`, `m4a`, `3gp`, `mkv`) in addition to `stored_asset_extensions`, which can only add to it; every
extension of the default list is stored in both paths, and the AAB lists the same globs in its `BundleConfig` for Play
to apply. APK signatures differ between builds of the same inputs (the entries are identical). `AndroidManifest.xml` gains
AGP's `appComponentFactory` and the libraries' entries.

The consumer's SDK variant (`host/tests/consumer`: `zig build apk-sdk aab-sdk sdk-locks`) builds the store, ads and
identity demo (`host/example/store_demo.zig`) with GabKit's own glue (next section), keeps a Java and a Kotlin fixture
class that name `BillingClient` and `AppLovinSdk`, two manifest fragments (both declare `INTERNET`, which must appear
once) and a keep rule. `apk-sdk` and `aab-sdk` also run `scripts/android-glue-check.py`, which confirms that every Java
method the Zig side looks up exists in the dex as `public static` with the exact descriptor. Check its APK with `aapt2 dump badging`, `aapt2 dump xmltree --file
AndroidManifest.xml`, `apkanalyzer dex packages --defined-only` and `unzip -v`. It never installs it. `zig build test` in `host/` also runs the manifest merge checks (`test-android-gradle`).

Play requires target API 36 for uploads. `Identity.target_sdk` defaults to 36 and needs the `android-36` platform (see "Targeting
Android 16" above for what the target changes).

### Store, ads and identity glue

GabKit ships the Android and iOS host glue for `gk_store` ([store.md](store.md)), AppLovin MAX ([ads.md](ads.md)) and the
platform identity for `gk_auth` ([auth.md](auth.md)). It is opt-in: a game that sets none of the flags builds exactly as
before (the Gradle-free APK is unchanged byte for byte in its entries, and `.maven` stays empty).

```zig
.maven = .{
    .glue = .{
        .billing = true,                     // Play Billing 8.3.0 + GkBilling
        .ads = true,                         // AppLovin SDK 13.7.0 + Google UMP 4.0.0 + GkAds
        .identity = true,                    // Play Games v2 22.1.0 + GkIdentity
        .credentials = true,                 // Android Keystore credential store, GkCredentials
        .connectivity = true,                // online and metered state, GkConnectivity (adds ACCESS_NETWORK_STATE)
        .notifications = true,               // local notifications, GkNotifications (adds POST_NOTIFICATIONS; "Local notifications")
        .play_games_app_id = "123456789012", // required with .identity; from the build option, never a literal in the repo
        .admob_app_id = "ca-app-pub-...~...", // required with .ads: Google UMP shows this AdMob app's GDPR message
    },
    .lock_dir = "android/lock",              // then run the lock update step: the glue adds dependencies
},
```

The flags add Java source roots (`host/android/glue/common` plus one per flag), the Maven dependencies, R8 keep rules
(`host/android/glue/rules/<flag>.pro`: the `public static` methods of the glue classes, which only native code reaches),
manifest fragments (`INTERNET`, `ACCESS_NETWORK_STATE` and `AD_ID` for ads; `BILLING` for billing; `ACCESS_NETWORK_STATE` for connectivity; `POST_NOTIFICATIONS` (and with `notifications_boot` `RECEIVE_BOOT_COMPLETED`) for notifications; the Play Games
`com.google.android.gms.games.APP_ID` and the AdMob `com.google.android.gms.ads.APPLICATION_ID` meta-data) and their
string resources. `.admob_app_id` is validated (`ca-app-pub-` + 16 digits + `~` + 10 digits). They go through the same
`.maven` validation as the game's own entries, so a duplicate class or a mismatched manifest attribute fails the build.

**Threading.** The Java glue never calls into Zig. Billing, MAX and Play Games callbacks run on the Android UI thread or
a SDK thread; each one only pushes a record (fields separated by U+001F, a tag first, parsed by `host/src/glue_wire.zig`)
onto `GkQueue`, a bounded concurrent queue (512 records; the oldest is dropped when full). The game
thread drains it once a frame through JNI (`poll()` returns a `byte[]` or null) in `store.Host.pump`,
`ads.Controller.update` and `identity.Identity.poll`, so the coordinator and the controller are single threaded and need no
lock. Calls from the game to Java post to the UI thread (`GkContext.ui`). `host/src/jni.zig` looks classes up through the
SDL activity's class loader (a native thread's own loader cannot see app classes), caches global references, and checks
argument types against the descriptor at compile time. The methods it looks up are the one-line `Method` literals in
`host/src/glue_methods.zig`, the same table `scripts/android-glue-check.py` verifies against the built dex.

#### Store host

`store.Host` runs `gk_store`'s `HostCommand`s on the platform store and feeds the answers back. Per frame:

```zig
var fake: store.Fake = .{};                          // desktop and tests; unused on a device
var shost = store.Host.init(store.nativeBackend(&fake));   // Play Billing, StoreKit 2, or the fake
shost.start(&catalog);                                // connects and asks for the product details
// each frame, after coordinator.tick:
shost.pump(coord, now);                               // runs nextCommand(), drains the glue queue into onStoreResult & co.
const info = shost.catalog.find("gems_100");          // store-localized price string, currency, micros: show these on the buy button
```

- Reconnect and foreground: when the billing connection returns after a loss, `pump` calls `coord.startup(now)` (a
  fresh `query_unfinished`, merged with one already in flight) and reloads a catalogue that failed to load. Call
  `Host.onForeground(coord, now)` on `app.Event.foreground`: it kicks stalled orders, re-queries unfinished
  transactions (a pending purchase may have been approved while the app was away) and reloads prices. The demo does.
- Play Billing: the connection is retried with backoff (1 s doubling to 60 s); a command issued while it is down is
  answered as a failure so the order machine moves on (`launch_purchase` fails with `billing_unavailable`,
  `query_unfinished` answers `onUnfinishedDone(false)`, which the coordinator counts in `stats.query_failures` and retries
  on `kick`). `launch_purchase` passes the account token as `obfuscatedAccountId`; one purchase sheet runs at a time (a second
  launch fails at once and its order is freed), and an unrelated purchase (an approved pending one) does not end the
  sheet in flight. The product spec carries the kind (`id=consumable|inapp|subs`) because an acknowledged consumable is
  still unfinished: `query_unfinished` leaves out only acknowledged non-consumables and subscriptions. Acknowledge,
  consume and the `isAcknowledged` flag (`StoreResult.acknowledged`) follow store.md; pending purchases arrive as `.pending` and later as
  a store update. `restore` queries INAPP and SUBS. The re-query on foreground waits while an order is `launch_ready` or
  `launching` (it could beat the purchase listener to the same purchase) and runs once the sheet closed. An OK update
  that does not contain the launched product, or no answer at all, is not a documented Play Billing path; the order
  stays `launching` with no timeout (a timer would fire while the player is still in the sheet after a bank or 3DS app
  round trip and allow a second sheet), and a purchase that does complete arrives as a store update.
- StoreKit 2: `host/ios/GkStore.swift` (`@_cdecl` functions declared in `host/ios/gabkit_glue.h`, bound by
  `host/src/store_ios.zig`): `Product.products`, `purchase(options: [.appAccountToken])`, `Transaction.updates`,
  unfinished transactions, `finish()`, `AppStore.sync` and `jwsRepresentation`. Every C entry enqueues onto one
  `AsyncStream` drained by one task, so commands run in the order the game issued them (only the purchase sheet and `restore`, which can prompt, run on
  their own tasks). A transaction StoreKit marks unverified on the device is still sent to the game server with its JWS:
  the server verifies the chain and decides, and a rejection that is not final (a transient server answer) is never finished, so StoreKit offers it again; a final
  verdict (`discard_rejected`) is finished with `finish()`. A revoked
  transaction is finished and not reported (the server learns of refunds from App Store Server Notifications).
  **unverified: iOS compile.** There is no iOS SDK on the development machine. With `IOS_SDKROOT` set, `zig build cross`
  runs `swiftc -typecheck` on the four Swift files; without it that step does not exist.
- Fake: `store.Fake` wraps `gk_store.fake.FakeStore` and adds product listings, `query_failures`, `restore_failures` and
  `products_fail`. Behaviours: success, cancel, pending then approve or decline, failure, already owned, refund. The
  demo picks one at run time (`--fake-store=` or the agent command `fake_store`). `store.serveLocal(coord, server, now)`
  answers validation requests from a `FakeServer`: a demo stand-in for the game server, never a real verifier.

Headless tests: `host/tests/store_host.zig` covers success, cancel, pending approve and decline, refund and revoke,
restore, query failure (`ok = false` plus `kick`), an unreachable backend and the glue-record-driven coordinator, with
the coordinator's invariants checked after each step.

#### AppLovin MAX host

`ads.Controller` (`host/src/ads.zig`): consent first, then rewarded and interstitial ads. Details, the consent order,
the retry formula and the reward verification contract are in [ads.md](ads.md). The keys and ids come from the game's
build or config (`ads.Config`), never from source: a missing SDK key, privacy policy URL or ad unit is refused by
`ads.validate`.

```zig
var ctl = ads.Controller.create(ads.nativeBackend(&fake_ads));
ctl.init(.{ .sdk_key = opts.ads_sdk_key, .rewarded_unit = opts.rewarded_unit, .interstitial_unit = opts.interstitial_unit,
            .privacy_policy_url = opts.privacy_policy_url, .user_id = account_id });
ctl.want(.rewarded);                                  // loads after consent, retries with 2^min(6, n) s backoff
// each frame:
ctl.update(now_ms);
while (ctl.nextEvent()) |ev| switch (ev) { .rewarded => ui, .closed => |c| ..., .ready => ..., else => {} };
_ = ctl.show(.rewarded, "daily_gift", nonce);         // nonce: the server's single-use custom data (ads.md)
```

`Controller.audio` (`AudioHook`) is called with `true` when a full-screen ad shows and `false` when it closes; point it
at `Mixer.pause`/`resume`. Headless tests: `host/tests/ads.zig` (consent ordering, fill, no fill, reward, hidden without
a reward, backoff, display failure, init failure).

#### Identity and credentials

`identity.Identity` asks the platform for proof of the player's account, then hands it to `gk_auth`
(`Session.signInWithIdentity` or `link`); `credentials.Credentials` stores the opaque credential blob `gk_auth` asks the
host to keep (`store_credential`/`load_credential`).

- Play Games: `GkIdentity.requestServerAuthCode(serverClientId, forceRefresh)` signs the player in when needed, then calls
  `requestServerSideAccess`; the code goes to the game server through `gk_auth`'s Play Games sign-in. The server client
  id is the web OAuth client id of the server's Play Games project (build option `play-games-server-client-id`).
  The auth code has no nonce field: single use and freshness are the server's job ([auth.md](auth.md)).
- Game Center: `host/ios/GkIdentity.swift` fetches the identity verification signature. **unverified: iOS compile**, and
  **unverified:** the timestamp unit of that signature (the Swift file passes Apple's `UInt64` through as decimal text; check the unit
  against Apple's documentation before the server compares it).
- Credentials never turn a transient failure into "no credential". A load answers `none` (nothing stored, or the blob is
  provably dead), `unavailable` or a blob. `Credentials.pump` keeps the session's `load_credential` pending on
  `unavailable` (a locked device before the first unlock, a Keystore provider error, an I/O error) and retries with
  backoff (1 s doubling to 32 s) without telling `gk_auth`; it answers `onCredential(null)` only for `none`. So the game
  must wait for `gk_auth`'s `loaded` event before it starts a guest sign-up: `gk_auth` enforces it (`signInGuest`,
  `resumeGuest`, `signInWithIdentity` and `beginBrowserFlow` return `WrongState` until `onCredential` was answered), and
  `Identity.pump` leaves a platform sign-in queued until then. `Credentials.pump` never answers a session that moved on
  and refuses `store_credential` while a load is pending (gk_auth never emits one then). A storage that stays
  unavailable is reported: `Credentials.loadStatus()` is `none`, `pending` or `unavailable` with the attempt count, and
  `nextEvent()` yields `.unavailable` once after `unavailable_after` (5) failed attempts, retries continuing. The game
  then asks the player and, only on consent, calls
  `abandonStoredCredential(session, now)`: it deletes the stored blob and key, answers `onCredential(null)` and allows
  stores again, so the player gets a new guest. Then the game offers Play Games or Game Center sign-in to restore a linked
  account (`signInWithIdentity` is `WrongState` while the load is pending, so this cannot come first). A blob is deleted only on proof it can never be
  read (a bad header, a GCM tag mismatch, an invalidated or missing key); on iOS only `errSecItemNotFound` is `none` and
  the write is `SecItemUpdate` with a fallback to `SecItemAdd`. A `store_credential` that fails (a busy Keystore) is kept in memory
  and retried by `pump` with the same backoff until it is stored, a newer one replaces it or `clear` (sign-out) drops it, so a
  rotated refresh token is not lost; the copy is zeroed when it goes.
- Credentials, Android: AES-256-GCM with a key in the Android Keystore (alias `gabkit.credential.v1`), the blob in
  `gabkit-credential.bin` in `getNoBackupFilesDir()` (format: version byte 1, 12 byte IV, ciphertext), written through a
  temporary file and a rename. A file that no longer decrypts (a lost key after a restore) is dropped, which signs the
  player out rather than crashing. iOS: Keychain, `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`. Desktop: memory
  only (`credentials.Memory`); a game that wants a file stores the blob itself.

#### Save signing key

The saves plugin signs saves with a 32-byte key kept in a second entry of the credentials backends (`Credentials.loadSaveKey`,
`storeSaveKey`; [engine.md](engine.md) "Signed saves", [formats/save.md](formats/save.md)). It is separate from the session entry, so
signing out (`clear`, `abandonStoredCredential`) does not delete it, and the session entry's alias and file are unchanged, so players
stay signed in. A load answers `none` (no key, or one that can never be read: a lost key), `unavailable` (retry later; never make a
new key over it) or the key.

- Android: `GkCredentials.loadSaveKey` and `storeSaveKey`. The same AES-256-GCM scheme under its own Keystore alias
  (`gabkit.savekey.v1`) and file (`gabkit-savekey.bin`), in `getNoBackupFilesDir()`, so a backup restore brings neither.
- iOS: a second Keychain generic password (`dev.gabkit.savekey`, `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`) plus a marker
  file in Application Support that is excluded from backups. A key item without its marker (a restore over the same phone, a
  reinstall) loads as `none`, so the game makes a new key. **unverified: iOS compile.**
- Desktop: none (`nativeKeyBackend()` and `automaticKeyBackend()` are null): saves stay v1 and every load is `unchecked`. The same
  holds on Android without `.maven.glue.credentials = true` (the Java class is missing, so the key reads as unavailable).
- iOS is opt-in. `engine.saves` uses `automaticKeyBackend()`, which is Android only, so it never references `gk_savekey_load` or
  `gk_savekey_store` and a game without the newer `GkCredentials.swift` links. A game that ships the file sets
  `saves.key_backend = host.credentials.nativeKeyBackend()` (this call references the two symbols); until then iOS saves stay v1.
- A missing Keystore key is proved before anything is deleted or replaced. `GkCredentials` reads with `getKey` (which throws on a
  Keystore error), never `containsAlias` (which answers false on one). On Android 10 and 11, where a down service also answers
  null, it needs a second null and a throwaway key that the Keystore can make and delete. This applies to the session entry too.

The key is written only after `Store.adopt` finished, and never logged. Calls are synchronous on the game thread; their cost is not measured yet (the phone check records the key load and verify time).

#### The demo and the consumer app

`zig build store-demo` in `host/` opens the demo on the desktop with the fakes; `zig build store-demo-smoke` runs the
headless scripts (`host/example/scripts/store.zon`, `ads.zon`, and `scroll.zon` in a 360x400 window; it is part of
`zig build test`). The demo shows the store, ads, credentials and identity flows in fourteen rows that fill the width
and scroll by dragging when the screen, less its system bars, is shorter than them. It takes the agent commands `buy`,
`restore`, `fake_store`, `approve`, `decline`, `refund`, `store_query_fails`, `restore_fails`, `server_mode`,
`fake_ads`, `show`, `privacy`, `sign_in`, `log_event` and `on_screen` (fails unless the named row is wholly inside the
safe area).

The same game is the consumer's SDK variant (`host/tests/consumer`, `zig build apk-sdk aab-sdk`). Ids come from build
options, so the repository never holds a real one; with no option the demo runs on the fake backends.

| Build option (`-D...`) | Meaning |
|---|---|
| `store-consumable-id`, `store-non-consumable-id` | Product ids as created in Play Console (defaults `gems_100`, `growth_fund`) |
| `store-accept-any-platform` | Demo only: the local fake server grants real store receipts without verifying them. Off by default, so on a device the demo's local server does not grant a real purchase; pass it to see a grant. Never in a game build |
| `ads-sdk-key` | AppLovin SDK key (AppLovin dashboard > Account > Keys) |
| `ads-rewarded-unit`, `ads-interstitial-unit` | MAX ad unit ids |
| `admob-app-id` | AdMob app id (`ca-app-pub-...~...`) whose published GDPR message Google UMP shows (consumer placeholder when absent) |
| `ads-privacy-url`, `ads-terms-url` | Privacy policy (required) and terms URLs for the consent flow |
| `ads-test-device-ids` | Comma separated advertising ids of MAX test devices |
| `ads-debug-gdpr` | Force the GDPR consent flow outside the EU |
| `play-games-app-id` | Play Games project id (digits) for the manifest |
| `play-games-server-client-id` | Web OAuth client id of the game server's Play Games project |

#### Owner steps for a real device

Everything below needs an account or a device and is not checked by this repository (`unverified: device run`).

1. **Play Console.** Create the app with the consumer's application id (or your own), upload an internal-testing build
   (AAB from `aab-sdk`), create the in-app products with the ids you pass in `-Dstore-consumable-id` and
   `-Dstore-non-consumable-id`, activate them, and add your Google account under Setup > License testing as a license
   tester. Purchases by license testers are test purchases and are not charged. Install the app from the testing track
   (Billing refuses an unlisted build).
2. **AppLovin.** Create the app and ad units in the MAX dashboard (rewarded and interstitial for Android), copy the SDK
   key and the ad unit ids into `-Dads-sdk-key`, `-Dads-rewarded-unit` and `-Dads-interstitial-unit`, and set the privacy
   policy URL with `-Dads-privacy-url`. For test ads add the device's advertising id to `-Dads-test-device-ids` (and
   enable test mode for it in the dashboard if you prefer). Set the rewarded ad unit's Server Side Callback URL and Event
   Key as in [ads.md](ads.md); S2S callbacks are sent for live ads only. Test the consent form with `-Dads-debug-gdpr`.
3. **AdMob and UMP.** Create (or pick) the AdMob app for the same package, copy its app id into `-Dadmob-app-id`, and in
   AdMob > Privacy & messaging create and publish the GDPR message for it (target everywhere, add your ad partners), as
   AppLovin's Terms and Privacy Policy flow page describes. Without a published message MAX shows no GDPR form.
4. **Play Games.** In Play Console > Play Games Services create the project, link the app, add yourself as a tester, and
   note the project id (`-Dplay-games-app-id`) and the OAuth web client id of the game server
   (`-Dplay-games-server-client-id`). The release signing key's SHA-1 must be registered in the project's Android
   credentials; the debug key needs its own entry for a debug build.
5. **Lock files.** After changing `.glue` flags or a dependency run `zig build sdk-locks` (consumer) or your lock update
   step, commit `gradle.lockfile` and `verification-metadata.xml`.
6. **Release.** Set `.identity.signing`, build `aab-sdk` and upload; archive R8's `mapping.txt` with it.

### Firebase (Analytics and Crashlytics)

Android only (iOS is staged after the iOS host). One Firebase project per game; the build's channel goes out as the
`gk_channel` user property. Events and sinks are in [analytics.md](analytics.md).

```zig
.maven = .{
    .glue = .{
        .ads = true,
        .admob_app_id = opts.admob_app_id,
        .firebase = .{
            .google_services = .{ .cwd_relative = opts.firebase_config },   // a path build option, never a file in the repo
            .channel = .beta,                    // dev, beta or release: gk_channel; release drops testCrash, offer_crash_share is false
            .crashlytics = true,                 // default; NDK crashes, Java crashes, ANRs
            .analytics = true,                   // default
            .collection = .consent_first,        // default (below); .on collects from the first launch
            .forward_ad_revenue = true,          // default; MAX revenue as ad_impression (analytics.md "Ad revenue")
        },
    },
    .lock_dir = "android/lock",                  // then run the lock update step: the glue adds dependencies
},
```

`google-services.json` comes from the Firebase console (Project settings > Your apps > Android). Its `client` list
must hold the app's `application_id`; otherwise the `google-services` plugin fails the build with "No matching client
found for package name". Pass it as a path build option. The packaging tool copies it (mode 600) to
`<zig-cache>/gabkit-gradle/<application_id>/app/google-services.json` just before Gradle runs and deletes it, with the
resources the plugin generates from it (`app/build/generated/res/processReleaseGoogleServices/`), when Gradle ends:
on success, failure, Ctrl-C or SIGTERM (a shutdown hook stops Gradle and its children, then deletes them). A run
killed outright (SIGKILL, systemd-oomd) cannot clean up; the next run for that application id deletes the leftovers
before it starts. No copy stays under the Zig cache otherwise, and none ever reaches the cached project the tool syncs
from or the repo. The values the plugin derives (API key, app id, project id) are in the APK's resources, as Firebase needs them
at run time, and so in Gradle's merged-resource intermediates of the work directory. Turning both `analytics` and
`crashlytics` off is refused.

**What the glue adds.** Java sources `host/android/glue/firebase/{main,analytics,crashlytics}` (an `*-off` stub replaces
a part that is off), `rules/firebase.pro`, a generated manifest fragment with the collection defaults (and, without the
ads glue, `tools:node="remove"` for the ad id permissions the measurement library declares: `AD_ID`,
`ACCESS_ADSERVICES_AD_ID`, `ACCESS_ADSERVICES_ATTRIBUTION`, so a game with no ads asks for no advertising id), and the
dependencies `com.google.firebase:firebase-analytics:24.0.0` and `com.google.firebase:firebase-crashlytics-ndk:21.1.0`
(Firebase BoM 35.2.0, written as exact coordinates; the lock files pin the rest). `app/build.gradle.kts` gains the
`com.google.gms.google-services` plugin (4.6.0) and, with Crashlytics, `com.google.firebase.crashlytics` (3.0.8) with:

```kotlin
configure<com.google.firebase.crashlytics.buildtools.gradle.CrashlyticsExtension> {
    nativeSymbolUploadEnabled = true
    unstrippedNativeLibsDir = file("symbols")   // app/symbols/<abi>/libmain.so in the generated project
    mappingFileUploadEnabled = true             // with .shrink (R8); false without
}
```

`app/symbols/<abi>/libmain.so` are the unstripped libraries, the same files installed into the APK build's symbols
directory (`.symbols_dir`), so the uploaded symbols carry the APK's build IDs. With R8 the plugin injects a mapping id
into the app (`com_google_firebase_crashlytics_mappingfileid`; with the mapping upload off it injects zeros, and
Crashlytics can never match a mapping), and hooks the mapping upload to `assemble`: the tool runs a normal build with
`-x :app:uploadCrashlyticsMappingFileRelease`, so it stays offline. The inject task makes a new random id on every
Gradle run, so the build archives the id it injected beside `<symbols_dir>/mapping.txt`: `mappingFileId.txt` and
`com_google_firebase_crashlytics_mappingfileid.xml` (the resource file the Firebase CLI takes).

A build with neither `.firebase` nor `.ads` is unchanged: its APK entries are byte for byte the same as before GKIT-65
except the build ID note of `libmain.so`. An ads build without `.firebase` also packages `GkAdsRevenue` (a no-op stub)
and registers MAX's revenue listener, whose `revenue` events reach `ads.Event` (ads.md "Revenue").

**Symbol upload.** `addAndroidApp` returns `upload_symbols` (with Crashlytics; it needs the network and the API key in
`google-services.json`). It runs `:app:uploadCrashlyticsMappingFileRelease` (with `.shrink`) and then
`:app:uploadCrashlyticsSymbolFileRelease` in the same generated project. For the mapping it uploads exactly the build's
archived pair: it puts the archived `mapping.txt` and `mappingFileId.txt` back in the work directory and runs with
`-x :app:injectCrashlyticsMappingFileIdRelease -x :app:minifyReleaseWithR8`, so no new id is made and R8 does not
rerun; the mapping goes up under the id the APK carries. Wire it to a step (the consumer's is `sdk-firebase-symbols`)
and run it with the same options and sources as the build it uploads, while that build is still in the Zig cache:
otherwise the step builds again, under a new id. For a build made earlier (or a cleared cache), the Firebase CLI
uploads the archived files: `firebase crashlytics:symbols:upload --app=<app id> <symbols_dir>` and
`firebase crashlytics:mappingfile:upload --app=<app id> --resource-file=<symbols_dir>/com_google_firebase_crashlytics_mappingfileid.xml <symbols_dir>/mapping.txt`.

**Collection defaults** (manifest meta-data, so nothing is sent before the game decides):

| Meta-data | `consent_first` | `on` |
|---|---|---|
| `firebase_analytics_collection_enabled` | false | `.analytics` |
| `google_analytics_default_allow_analytics_storage` | false | true |
| `google_analytics_default_allow_ad_storage`, `..._ad_user_data`, `..._ad_personalization_signals` | false | false |
| `google_analytics_adid_collection_enabled` | true with the ads glue, else false | same |
| `firebase_crashlytics_collection_enabled` | `.crashlytics` | `.crashlytics` |
| `google_analytics_tcf_data_enabled` | true | true |

What the game does:

1. Disclose Firebase Analytics and Crashlytics in its privacy policy and the Play Data safety form.
2. Ask for consent. With MAX, Google UMP writes the IAB TCF string and Firebase reads it for the ad consent types. After
   MAX's `ready` event call `host.firebase.grantConsent(answer)`: it sets `analytics_storage` and Analytics collection
   to the answer together, so a "no" sends nothing. (By hand: `setConsent(.{ .analytics_storage = answer })` and
   `setCollectionEnabled(answer, null)`; never collection on after a refusal.) A game without ads shows its own prompt.
3. Offer an off switch: `grantConsent(false)`, and `setCollectionEnabled(null, false)` for Crashlytics. Both settings
   persist across launches; reports stay on the device while Crashlytics collection is off.
4. Keep personal data out of events, user ids and keys (`setUserId` takes the opaque account id).

**Zig API** (`host.firebase`; every call is a no-op without the glue, and none of it is compiled):

| Call | What |
|---|---|
| `grantConsent(answer)` | `analytics_storage` and Analytics collection both to `answer`; flushes the active `Analytics` first |
| `setConsent(.{ .analytics_storage, .ad_storage, .ad_user_data, .ad_personalization })` | Consent mode; a null field is unchanged. Flushes the active `Analytics` first |
| `setCollectionEnabled(?analytics, ?crashlytics)` | Collection on or off, persisted by Firebase; null is unchanged. `gk_channel` is set again each time Analytics turns on |
| `setKey(comptime key, value)`, `setScene(name)` | A Crashlytics custom key; `gk_scene` (also the freeze report's scene, with or without the glue). Through the Java SDK until the native API is ready, so none is lost |
| `setUserId(id)` | The Crashlytics user id (the analytics one is `Analytics.setUserId`); through the Java SDK until the native API is ready |
| `recordError(comptime name, message)` | A non-fatal `GkError: name: message`; the log ring goes first as Crashlytics logs. At most one per name a minute (Crashlytics keeps 8 per session) |
| `updateKeys(ticks, now_ms, force)` | `gk_tick`, at most every 5 s; `engine.analytics` calls it |
| `testCrash(.java / .native / .panic / .anr)` | Crashes on purpose for the device check; a compile error on the `release` channel |
| `testFreeze(seconds)` | Freezes the game thread (a busy spin) for the freeze watchdog's device check; a compile error on the `release` channel. Works without the glue (the desktop log) |
| `channel`, `offer_crash_share` | The build's channel; whether to offer the crash share sheet (`?bool`: false on `release`, true on dev and beta). Both null without the glue |

Keys set with no game code: `gk_build_id` (the build ID of `libmain.so`), `gk_version` (GabKit's version),
`gk_app_version` (`Config.app_version`), `gk_abi`, `gk_tick` (engine ticks, every 5 s and on `background`), `gk_scene`
(the game's), `gk_panic` (the panic message, through `host.crash.forward`) and `gk_last_freeze_ms` (the last freeze's
length, set when the game thread runs again). Keys and logs go through Crashlytics'
native API (`external_api_*` in `libcrashlytics.so`, looked up with `dlopen`, only when Crashlytics is on). That API
attaches the calling thread and calls the Java SDK, so each key or log line costs about one JNI round trip; GabKit sets
keys at most every 5 s. `external_api_initialize` returns no context until the library's `JNI_OnLoad` has run, so the
host retries it from `updateKeys` (every 5 s, at most 24 tries) and sets the start keys once it succeeds; until then the
game's keys and user id go through the Java SDK (`GkFirebase.setKey`, `setUserId`). Readiness is published atomically,
so the crash forward on another thread sees the context and function pointers it needs. Analytics records cost one JNI call a frame (`GkFirebase.send(byte[])`); the Java side copies the
batch and parses it on one worker thread, never the game or UI thread. Text over a limit is cut on a UTF-8 boundary.

**Crashes.** `host.crash` keeps writing its own report in every build, and both handlers see each native crash; their
order is not fixed. A panic is forwarded through `host.crash.forward`: the message as `gk_panic`, the log ring as
Crashlytics logs, then a fixed 200 ms wait (`firebase.forward_wait_ms`) for Crashlytics to write them before the abort.
A failure of a platform callback (`kind == .callback`, which exits rather than crashing) is recorded as a non-fatal
`callback` error with the log ring, then waits the same 200 ms. A panic before the native API is ready hands nothing
over and does not wait. The forward never runs in a signal handler. Crashlytics
adds Java crashes and ANRs (Android 11 and newer, sent on the next launch).

**Freezes.** `host.firebase.start` sets `host.watchdog.forward` ("Freeze watchdog"). A freeze (at most 3 a session)
puts the log ring in the Crashlytics logs through the native API, then calls `GkFirebase.recordFreeze` from the
watchdog thread (`SDL_GetAndroidJNIEnv` attaches it; the method ids are looked up on the game thread at `start`, since
the JNI method cache is not thread-safe) with `message U+001F frame...`, each frame `libmain.so+0xOFFSET BUILD`. The
Java worker stores `freeze_at` in SharedPreferences and records a non-fatal `GkFreeze` whose stack elements carry the
module as the class, the offset as the method, the first 8 hex digits of the module's build ID as the file and line -2
(native). Crashlytics does not symbolize these frames: run `llvm-symbolizer --obj <symbols>/<abi>/libmain.so <offset>`
on the build whose ID matches (offsets change every build). When the game thread runs again, `GkFirebase.freezeEnded`
logs it, sets `gk_last_freeze_ms` and clears `freeze_at`. The system may kill a frozen app within a few seconds,
before the non-fatal goes out; `start`'s worker then forwards how earlier runs ended (Android 11 and newer:
`ActivityManager.getHistoricalProcessExitReasons`, the newest 5 after the last one seen, kept in SharedPreferences): a
non-fatal `GkExit: reason status=N importance=N description=... during_freeze=true|false` for ANR, SIGNALED, OTHER,
FREEZER and EXCESSIVE_RESOURCE_USAGE when the app was visible (importance 200 or less) or `during_freeze` is true (a
reported freeze had not ended before the exit); every other exit, routine kills of a cached app among them, is one
Crashlytics log line, so it does not use up the session's non-fatals. `GkFreeze` and `GkExit` keep their names through R8 (`rules/firebase.pro`).

**Checks.** `zig build test-android-gradle` in `host/` builds the consumer's SDK variant with the fake
`sdk/google-services.json` and checks the plugins and the Crashlytics block; that nothing under the consumer's Zig cache
holds a copy of the JSON or the plugin's generated resources after the build, after a failed one, and after a SIGTERM
while Gradle runs (with no Gradle process left in the work directory); that the APK carries a non-zero mapping id equal
to the archived one and the build ran no upload task; that the upload step's Gradle plan (`--dry-run`) has both uploads
and neither the inject task nor R8; that a Firebase build without ads (`apk-firebase-noads`) asks for none of the ad id
permissions; that `app/symbols/<abi>/libmain.so` has the APK's build ID; the manifest defaults; and that a JSON
without the app id fails with the plugin's message. The packaging tool's `GABKIT_GRADLE_DRY_RUN` (read at run time,
checks only; `GABKIT_FIREBASE_DRY_RUN` sets it too) makes the upload step's Gradle plan offline and run nothing; a build ignores it, so a stale build that
runs under it still makes its outputs. `zig build test`
runs `GkFirebase`'s record handling on the JVM with stubs (`tests/firebase-java`) and the manifest merge of a fragment's
`tools:` attributes.

#### Distribution

`host.addAppDistribution(b, dep, options)` returns a step that uploads a build to Firebase App Distribution
(`firebase appdistribution:distribute`) and, with Crashlytics, makes sure its mapping and symbols are up first.

```zig
const distribute = host.addAppDistribution(b, dep, .{
    .source = .{ .app = beta_app },          // or .archived = .{ .apk = ..., .symbols_dir = ... }
    .firebase_app_id = null,                 // null: mobilesdk_app_id of the client for the package, from the same google-services.json
    .groups = &.{"qa"}, .testers = &.{},
    .release_notes_file = null,              // null: the subject of the last commit of the build root's repository
    .firebase_cli = null,                    // null: `firebase` on PATH, else the step fails with `npm i -g firebase-tools`
    .allow_dev_profile = false,              // a profile = .dev app is refused unless true
});
b.step("distribute", "Upload to App Distribution").dependOn(distribute);
```

The step runs `host/scripts/firebase-distribute.py` as `python3 -I` (stdlib only) and always runs (`has_side_effects`). Credentials
come only from the environment it inherits: `GOOGLE_APPLICATION_CREDENTIALS` (a service account key file) or the deprecated
`FIREBASE_TOKEN`. It refuses without either, and they are never an argument of the script or of the Firebase CLI commands, and
never in a cache key (only the `google-services.json` path is passed, for the app id lookup; nothing copies it). The Firebase app id
comes from `firebase_app_id` or, when null, from that file by package name (only the id is printed). With `.app` as the source
(`application_id` and `google_services` come from the app; set them in the options for `.archived` without an app id), and:

- **`.app` route (the default).** The step depends on `app.upload_symbols` and uploads `app.apk` from the same graph, so the APK,
  the mapping and the mapping id come from one Gradle run and match by construction, even after a cleared cache. `AndroidApk.java`
  uploads the mapping first, then the symbols. Before distributing, the script checks that the APK's `resources.arsc` carries the
  archived `mappingFileId.txt` and refuses otherwise.
- **`.archived` route.** A build made earlier: the step never runs the Zig upload step. After the same id check the Firebase CLI runs
  `crashlytics:mappingfile:upload --app=ID --resource-file=<symbols_dir>/com_google_firebase_crashlytics_mappingfileid.xml
  <symbols_dir>/mapping.txt`, `crashlytics:symbols:upload --app=ID <symbols_dir>` and `appdistribution:distribute APK --app ID
  --release-notes-file FILE [--groups ...] [--testers ...]`.
- `GABKIT_FIREBASE_DRY_RUN=1` prints the commands (`plan: ...`) and runs none, and makes the app route's Gradle upload step only list its Crashlytics tasks; the credentials are still required, the CLI is not.
  `zig build test` runs the wrapper against a fake `firebase` on PATH (`android-gradle-check.py wrapper`: credentials only in the
  environment, refusal, route order, id check, app id lookup, release notes, dry run), and `test-android-gradle` runs the consumer's
  `sdk-distribute` step as a dry run (the Gradle upload plan has the mapping before the symbols, the APK carries the archived id,
  a dev app is refused). A real upload needs the network and a Firebase project: `unverified: device run`.

#### Firebase device check (owner)

Needs a Firebase project and a device; nothing here is checked by the repository (`unverified: device run`).

1. In the Firebase console, add an Android app whose package is the application id you build with, download its
   `google-services.json` and keep it outside the repo.
2. Build the consumer's SDK variant with it:

   ```sh
   cd host/tests/consumer
   zig build apk-sdk -Dsdk-app-id=<package> -Dfirebase-config=/path/to/google-services.json
   ```

   The APK is `zig-out/dev.gabkit.consumer.sdk.apk` (the file name keeps the default id), the symbols are in
   `zig-out/sdk-symbols/`. The demo runs on the dev channel and shows the Firebase rows: log an event, grant consent,
   the four test crashes (Java, native, panic, ANR) and the two freezes ("Freeze game 8 s", "Freeze 30 s"). The rows
   fill the width and scroll by dragging when the screen (less its system bars) is shorter than them.
3. Upload the symbols: `zig build sdk-firebase-symbols` with the same options right after the build, or the Firebase
   CLI on the archived `sdk-symbols/` as above once the cache is gone.
4. Install, grant consent, log an event, then crash with each row and relaunch. For the ANR row, tap the screen a few
   times during the 10 s freeze: Android reports an ANR only for input left unanswered. Check DebugView (with
   `adb shell setprop debug.firebase.analytics.app <package>`), the Crashlytics dashboard (symbolized native frames,
   the `gk_*` keys, the log lines, the ANR) and the `gk_channel` user property.
5. "Freeze game 8 s" (tap the screen during it): a `GkFreeze` non-fatal after about 5 s whose `libmain.so` frames
   `llvm-symbolizer` resolves to `host.watchdog.freezeFor`, then `gk_last_freeze_ms` and the "freeze ended" log line.
   "Freeze 30 s": the system or the vendor may kill the app; relaunch it and look for `GkExit` (with
   `during_freeze=true`) beside the `GkFreeze`.

### Surface scale

`Config.android.surface_scale` (0.5 to 1, default 1 = off) makes the Android swapchain smaller than the screen, and the display
hardware scales it up for free. At 0.8 every full-screen pass (the upscale, the 3D resolve, a plain copy, the UI) covers 64 % of the
pixels. Text and thin lines get softer. It is not frame-rate-driven resizing and not FSR.

```zig
const config: host.app.Config = .{ .android = .{ .surface_scale = 0.8 } };
host.app.setSurfaceScale(0.8);   // at run time, for example from a graphics preset; main thread
```

- **How.** SDL sizes its Vulkan swapchain from the window's pixel size, and `vkCreateSwapchainKHR` overrides
  `ANativeWindow_setBuffersGeometry`, so the scale goes into the swapchain itself: the [SDL Vulkan patch](#sdl-vulkan-patch) takes the extent from
  `host.surface` (`GK_SetVulkanSurfaceScale`). The host sets it before `SDL_ClaimWindowForGPUDevice`, and `setSurfaceScale` makes SDL recreate the
  swapchain at the next frame. A resume or a rotation recreates it at the scale again. Desktop and iOS ignore the setting.
- **Two sizes.** The window's pixel size stays the layout size: touch, the safe area, `Metrics` and `gk_touch` do not change. The drawer draws
  the layout into the smaller texture (`Target.pw`, `ph`, the split the scaled world target uses): layers, clips, the world, light and post
  targets keep their logical size, and only the viewport, scissors, depth and frame-effect textures use the texture's. A texture whose shape is not
  the window's (a rotation the events had not reported) is a missed resize: the window is asked again. After `setSurfaceScale(1)` the drawer
  keeps this split until a swapchain of the window's own size arrives.
- **Planning.** Depth and snapshot textures are made before the swapchain is acquired. The drawer plans for the size of the last acquire while the
  window has not changed since, and for the size the scale asks for after a change (`surface.bufferSize`, the patch's rounding). A frame whose
  plan was wrong still draws: its post chain stretches into the texture, while its 3D scenes, frame effects and snapshot captures are skipped (and
  counted in the stats). The next frame plans right. `prepareSnapshot(slot, size)` takes the window's pixel size and makes the texture at the
  swapchain's size for it, so frame transitions work with the scale on.
- **What the driver gave.** A driver may clamp the extent. `setSurfaceScale` logs the scale and the drawer logs "the swapchain is WxH for a WxH
  window" whenever the acquired size changes. If both are the window's size, the scale did nothing.
- **Cost.** Measured on a Mali-G57 (720x1600, 2026-12-06, the [device run](#device-runs) `live` scenes, GPU frame span from `gk-ctl gpu`, medians of
  six alternating runs of 120 frames each at the same install): the phone scene (1,000 vertex-animated enemies, 26 lights, HDR post at `medium`, a full-size
  world) takes 38.7 ms at 1.0 and 37.6 ms at 0.8, so 1.1 ms (3 %). The full-screen pass that draws to the swapchain went from 4.4 to 3.0 ms and nothing else
  moved. The night scene (world 620 px high, sun cascades, lantern, AO) shows no change (47.4 against 47.3 ms, four runs each): its world is already small
  and the 3D passes do not depend on the swapchain. So 0.8 pays when the swapchain pass is a real share of the frame, and the first estimate of 1.5 to 2 ms was too
  high for these scenes. Rendering below the art's pixel grid is not this: use `PostConfig.pixel_height` for pixel art, whose resolve still sizes its integer
  upscale from the window's pixels.
- **Checked on the device** (same runs): `Config.android.surface_scale = 0.8` gives "the swapchain is 576x1280 for a 720x1600 window" at the first frame, and
  `setSurfaceScale` at run time gives it for the next frame and back to 720x1600 at 1.0. Eight toggles and four rotations (the window turning to 1600x720
  gives a 1280x576 swapchain, then 576x1280 again) lost no 3D frame, created no texture in steady state (`profile` shows `textures_created` 0) and the
  prediction needed no second guess. The window size, the safe area and touch stay the window's: five scripted fingers (`gk-ctl finger`) at the four corners
  and the centre appeared at the same window pixels at 0.8 and at 1.0, in portrait and in landscape. Frame capture (`shot`) re-renders the frame at the window's size, so
  it is the logical picture; the real display (`adb exec-out screencap`) shows the same picture filling the screen, a little soft. Not checked: `adb input`
  taps (the phone refuses injected input, so touch used the agent's fingers), a frame transition with the scale on, and the home press and return with the scale on.

### Device runs

`dev.gabkit.devrun` (`host/tests/devrun`, source `host/tools/devrun.zig`) is the test app for what a desktop cannot measure. It is a dev-profile Fast build (live control,
capture and the profiler on, arm64) that bakes its mesh, vertex animation and impostor set at build time. `cd host/tests/devrun && zig build` writes `zig-out/dev.gabkit.devrun.apk`;
`-Dsurface-scale=0.8` sets `Config.android.surface_scale` (an option of that package only: `zig build devrun-apk` in `host/` does not pass it). The mode is the system property
`debug.gabkit.devrun.mode`, matched exactly. An unknown mode ends the run with `failures=1`, and on the desktop smoke it is `error.InvalidArguments`. `scripts/devrun.sh` and
`host/tests/perf2d` build and install the same app id, `dev.gabkit.devrun`, so each replaces the other.

- **Timed runs** (`new` the default, `presets`, `impostor`, `sharp`, `all`, `crowd[:N]`, `post`, `x5` to `x8`): each renders offscreen and logs a table to logcat under the tag `GabKitDevRun`,
  with the frame's GPU time from the per-pass timing. `scripts/devrun.sh APK [MODE]` installs, runs and collects it. `zig build devrun-smoke -- --mode M` is the same on the desktop GPU.
- **2D effects** (`fx2d` timed, `fx2d-live` on the window): the worst case of a 2D effects game, described in [2D effects on a phone](#2d-effects-on-a-phone).
- **Live scenes** (`live`, `live-night`): the scene presents to the real window, so the swapchain, touch and rotation are in play, and a person or `gk-ctl --adb dev.gabkit.devrun` drives it.
  `live` is the phone scene (1,000 enemies, lights, bloom, vertex-animated models or impostor cards). `live-night` is the classic night scene with sun cascades, a shadowed lantern and
  spot, AO and the crowd's lights. `gk-ctl get live` reports the window and swapchain sizes, the scene's counters, the pad probe and the haptics. `gk-ctl call live.set KEY=VALUE ...` changes
  `scale` (0.5 to 1, calls `setSurfaceScale`), `units`, `lights` (3 to 700), `light_range`, `cards`, `blend`, `glow`, `spin`, `fog` (off, point, depth, radial), `fog_start`, `fog_end`, `rain` (off, wet, streaks, both: resss04's phone-tier rain, with no occlusion map), `preset` (low, medium, high: the level the rain's wet surfaces go through), `px` (the world's height in pixels, 0 for the surface's), `hdr` (0 or 1), `gloss` (0 off; 1, 2 and 3 replace the crowd with a large glossy plane and sphere at the roughness floor under their own camera and lights: a dielectric, a metal, and a dielectric through a 6 degree lens, to look at highlights with `gk-ctl shot`) `ground` (0 skips the large ground plane, and the gloss scene's plane), `wet_cover`, `wet_light`, `bloom_mips` and `freeze` (seconds, 0 to 120: the next frame stops the game thread that long, to check the freeze watchdog and what the system does with a stuck app). The pairs apply together: one bad key or a value that is not a number fails the call and changes nothing. `gk-ctl gpu` gives the GPU
  frame span: wait for 120 frames after a change, then read it. A red frame marks the window's edges and each held finger is a white square, so a shot shows where a touch landed.
  `ground`, `wet_cover`, `wet_light` and `bloom_mips` are measurement switches, because on a Mali GPU a pass's time moves into the next pass and a part's cost is found by switching it
  off and comparing `gk-ctl gpu` frame times. Their defaults draw the scene as before. `ground` 0 skips the ground plane, so the ground's shading is read against the crowd's.
  `wet_cover` 0 gives the rain's wet surfaces the cheap wetness (`Wet3d.quality = .cheap`: no puddle noise, ripples or rain-map lookup, only the darker and glossier shading), whatever
  `preset` says, so it equals `preset=low` and is the way to read the wet shader's lighting cost on its own. `wet_light` 0 keeps the puddles and sets `Wet3d.light_size` and
  `Puddles.reflect` to 0: no glint widening in the light loop and no sky reflection boost in puddles (the wetness's own darkening and gloss stay, and the cheap wetness has neither, so it
  does nothing there). `bloom_mips` sets `PostConfig.bloom_mips` (0 turns bloom off, 6 is the most; unset it is the medium tier's 3) through `setPostConfig`. Both wet keys need `rain` on
  `wet` or `both`. `get live` reports all four under `opts`, and `call live.report TAG` logs the flags, the counters and the frame's GPU time over the last 120 frames as one `LIVE REPORT` line (for a
  script, which has no `get`).
  The desktop runs the same scene for the stage-1 check of `live.set`: from `host/`, `zig build devrun-smoke -- --mode live --gk-headless --gk-script tools/devrun-live-keys.zon --gk-out artifacts/live-keys`
  sets each key, logs a `LIVE REPORT` and writes a shot. The smoke is a Fast build without the profiler, and its headless driver has no
  GPU timestamps, so there the report shows the counters (`ground` 0 draws one call less) and the shots show the rest; the GPU time is read on the phone.
  The app also opens a gamepad and rumbles on its buttons, the right trigger and a touch (`pad` and `haptics` in `get live`).

### Device power and thermal

`host.power` reports battery and thermal state and owns the frame cap. A `gk-power` thread samples once a second
(`Config.power`: `enabled` true, `interval_ms` 1000, which must not be 0 (`error.InvalidAppConfig`), `headroom_forecast_s` 0), because the Android calls are binder IPC
and never run on the frame thread. The thread publishes one packed atomic word; `host.power.status()` is one load, safe
from any thread, and allocates nothing:

```zig
const s = host.power.status();   // .thermal: Thermal, .headroom: ?f32, .battery_pct: ?u8, .battery: Battery, .age_ms: ?u32
```

- **Thermal** (Android, API 29): `PowerManager.getCurrentThermalStatus()` as `Thermal` (`none light moderate severe
  critical emergency shutdown`; `.unknown`, -1, where the platform gives none: all of desktop, or a failed read).
- **Headroom** (Android, API 30): `getThermalHeadroom(forecast)`; about 1.0 is where the platform starts to throttle. The
  platform rate-limits it and answers NaN when asked too often. Android's thermal guide says to ask no more than once every 10 s, so the sampler asks
  once at start, so the first value comes with the first sample, and then once per 10 s (`headroom_gate_ms`; before 0.2.2 the gate was 1.1 s, which on the 1 s sampler meant every 2 s). It keeps the
  last good value between asks, and a NaN keeps that value too (counted as `headroom_nan`; `headroom_asks` counts the asks). The value can therefore be 10 s old or more, and `age_ms` is the age of the sample, not of the value.
  The API reference is looser (it says only that calls much more often than once a second may return NaN). On the test phone (stage 6) all 11 asks in 21 samples returned NaN, the first included. By the guide a NaN on the
  first ask means the device does not report headroom, so `headroom` stays null there, and the 10 s gate did not change that (0.2.2 stage 6: 7 asks in about 65 s, all NaN): `headroom_asks` equal to `headroom_nan` shows it. A device without the method is
  remembered as having none; null on desktop. With `headroom_forecast_s` above 0 the platform may answer with the current headroom instead of a forecast at this cadence, because a forecast needs a few recent temperature
  samples and the platform may stop sampling between asks (not verified).
- **Battery**: `SDL_GetPowerInfo` as `Battery` (`unknown on_battery no_battery charging charged`) and a percentage (null
  when unknown). Works on every platform SDL does.

**Read it in `frame` or `draw`, never in `tick`, and never write it into the World.** It is device state: a replay or a
rewind that re-ran `tick` against a different thermal reading would diverge, and a recording would not reproduce. Use it
to scale visual quality, particle counts or the frame cap, all of which are outside the simulation.

**Frame cap.** `Config.frame_cap_hz: ?u16`: null resolves to 60 on Android and iOS and 0 (the display rate) on desktop; any
value is used as given and 0 on mobile opts out. `host.power.setFrameCap(hz)` changes it at run time (main thread, applied at
once; `host.power.frameCap()` reads it). On Android the display itself is asked for the rate with `ANativeWindow_setFrameRate`
(API 30, looked up at run time), so a 120 Hz panel runs at 60 Hz and vsync paces the frames. SDL's callback-rate hint
(`SDL_HINT_MAIN_CALLBACK_RATE`) is the fallback pacing, set only while the window's display refreshes faster than the cap (more than
1 Hz above it; `callbackRateHint`) and cleared otherwise: on a 60 Hz panel the cap is vsync alone, because the hint makes SDL pace
with 1 ms delay slices on top of vsync, which costs CPU and can drift against the panel. An unknown refresh rate keeps the hint. The
decision is made again on resume (a new surface forgets the display request) and on `SDL_EVENT_DISPLAY_CURRENT_MODE_CHANGED`.
Desktop with an explicit cap follows the same rule. iOS: SDL's generic callback loop is not used there, so the cap is a no-op
until the iOS host work (docs/host.md "iOS"). This is a behaviour change for a mobile game that relied on the uncapped
swapchain: set `.frame_cap_hz = 0` to keep it. A game that already set `SDL_HINT_MAIN_CALLBACK_RATE` itself should move to
`setFrameCap`, or set `frame_cap_hz = 0` and keep its own hint. `host.power.stop()` (at shutdown) forgets the cap and the window.

**`engine.thermal`** is an opt-in plugin, not in `engine.defaults`: `try app.add(engine.thermal)`. In its `frame` hook it caps
to 30 fps at `.severe` or worse and puts the game's cap back at `.light` or better; `.moderate` holds whichever state it
is in, so a device hovering at that level does not flap. A cap already at 30 or lower is left alone, and `.unknown` does
nothing. A game that wants another policy reads `host.power.status()` itself.

**The three questions a mobile game asks.** Frame rate: capped at 60 by default on mobile (above); `Config.hz` is only the tick
rate. Screen awake: yes, for the whole app lifetime (SDL disables the screensaver, which is `FLAG_KEEP_SCREEN_ON` on Android);
there is nothing to request. Audio in the background: the host leaves it running (`ANDROID_BLOCK_ON_PAUSE=0`), and `engine.audio`
pauses the mixer in `.background` and resumes it in `.foreground` (a game that pauses it itself keeps control; a `host.app.Callbacks`
game does both itself). Saving in the background: `engine.saves` writes the game's declared `Save` (docs/engine.md "Saves").

**Agent control.** `gk-ctl get power` answers
`{"thermal":"moderate","thermal_status":2,"headroom":0.71,"battery_pct":83,"battery":"on_battery","age_ms":420,"samples":912,"headroom_nan":1,"headroom_asks":91,"hint":{"state":"active","target_ns":16666667,"last_ns":4712000,"reports":5120,"failures":0}}`
(`null` for what is unknown; `samples`, `headroom_nan` and `headroom_asks` count since start; `hint` is the performance hint session, next section). Wire contract: `docs/formats/agent-control.md`.

**Profiler.** The three `power.*` plots (see "Frame profiler") are recorded every frame in a profiler build, -1 when unknown.

Sampling can be switched off with `.power = .{ .enabled = false }`: no thread, every reading `.unknown`. The Android performance hint session (next section) is separate: `.power = .{ .performance_hints = false }` turns that off.

### Performance hint session

On Android the host tells the system how much CPU work each frame takes, so the system can set CPU clocks to fit the frame
instead of guessing from load history (Android Dynamic Performance Framework, ADPF, the performance hint API). A phone shares one
power and heat budget between CPU and GPU, so a clock the frame does not need is heat the GPU cannot use, and a heavy CPU frame
gets its clock before the deadline instead of after a miss. It is on by default and needs nothing from the game.

- **What is reported.** One session holds the frame thread (everything per frame, `tick` to present, runs on SDL's main thread; the
  audio thread stays out). The target is one frame period: the frame cap, or the display rate when uncapped, or the display rate
  when that is slower than the cap (`perf_hint.targetFor`). Each frame reports the thread's time from the top of
  the host's `advance` (before the deferred work, the game's `boundary`, the lifecycle sync and the keyboard inset) to the end of
  the frame, minus the time it was blocked: the swapchain acquire, the presenting submit, and every GPU fence wait or wait for idle
  (`Device.waitFence` and `Device.waitIdle`, which cover the frame fences, the lazy upload flush and offscreen reads). The waits are idle time: counting them would
  ask for high clocks forever on a vsync-bound frame. A frame that returns early (minimized, stopped) reports nothing.
- **Cost.** NDK C calls only (`APerformanceHint_*` in `libandroid.so`, API 33, looked up with `dlsym` so `min_sdk` 29 still loads).
  No JNI and no allocation per frame; the report is one call into the system service, and the wait stamps are one atomic load each
  when no session is open. The session is created once the frame has passed the lifecycle sync, on the thread that runs the frames, which is the thread that is registered.
- **Lifecycle.** The target follows `host.power.setFrameCap`, `setUncapped` and display mode changes. Going to the background closes
  the session and the first frame after the app is back opens a new one. A GPU measurement (`uncap_when_measuring`) has no target,
  so no session. If the platform refuses to create a session, or a report is answered with an error, the session is closed and not retried (`hint.state` reads `failed`).
- **Switches.** `Config.power.performance_hints` (default true) turns it off for the whole run, and `host.power.hint.setEnabled(bool)`
  (main thread only) switches it at run time (a settings toggle, or an A/B on a device). It is independent of `Config.power.enabled`, which only controls
  the sampler thread. `Config.power.hint_power_efficiency` (default false) also calls `setPreferPowerEfficiency` (API 35), which lets
  the system run the frame thread on efficiency cores: it saves power on a light game and can cost frame time on a busy one, so
  measure before turning it on.
- **Everywhere else.** Desktop, iOS and Android below API 33 do nothing, and desktop and iOS read no clock for it: `hint.state` reads `unsupported`. `host.power.hint` exports only `setEnabled`, `State` and `targetFor`; the host drives the session itself.
- **`gk-ctl get power`** has a `hint` object: `{"state":"active","target_ns":16666667,"last_ns":4712000,"reports":5120,"failures":0}`.
  `state` is `off`, `unsupported`, `failed` (the platform refused a session), `idle` (enabled, no session now) or `active`;
  `last_ns` is the last reported work; `failures` counts calls the system answered with an error.
- **Headroom.** The thermal headroom stays in `host.power.status()` (above): the hint session needs no input from it, and the
  system uses its own thermal state when it sets clocks. A game that wants to act on headroom reads it as before (`engine.thermal`).
- **Prior art taken.** Android's guide (one session per group of threads, report each frame's measured CLOCK_MONOTONIC work time, update
  the target only when the frame rate changes, no affinity or busy loop) and Unreal's ADPF plugin (a session per thread reporting its
  busy time against the maximum-fps target). Not taken: the GPU duration of `reportActualWorkDuration2` (API 35), because a release
  build has no per-frame GPU time (only profiler builds measure it); Unity Adaptive Performance's automatic quality scalers, because the
  game owns its look (`engine.thermal` stays opt-in); the Java `PerformanceHintManager` for API 31 and 32, because JNI on the frame
  thread costs more than it buys on a minority of old devices. Godot has no ADPF.
- **To check on the device** (a later stage, not verified on a phone): `gk-ctl get power` shows `hint.state` `active`, `target_ns` at
  the cap's period and `reports` growing by the frame rate; `last_ns` is close to the profiler's `cpu_ms` (`gk-ctl profile 600`).
  `adb shell dumpsys performance_hint` lists the session where the build has it. To measure the benefit run the same scene for 15
  minutes with `host.power.hint.setEnabled(true)` and `(false)` interleaved, and compare `cpu_ms`, `frame_ms` p95, headroom and battery
  percentage; a perfetto trace with `cpu_frequency` shows the clock change. Some vendors' power HALs ignore the hints, so the gain can
  be nothing.

### Reduced motion

`host.accessibility` reads the player's reduced-motion setting (docs/ui-motion-standard.md "Reduced motion", docs/ui-stack.md
"Playing clips"):

```zig
if (host.accessibility.reducedMotion()) { ... }        // the override, else the system setting read at start or resume
host.accessibility.setReducedMotion(true);             // a game's own toggle, or desktop; null goes back to the system
```

- **Android** reads `Settings.Global.ANIMATOR_DURATION_SCALE` through the activity's content resolver (JNI, on the frame
  thread, a handful of calls): a scale of 0 is reduced motion. Settings, Accessibility, Remove animations sets it, and so does
  the developer option of that name. `ValueAnimator.areAnimatorsEnabled()` was left out because it also turns false in battery saver,
  which is not a motion preference. Any failure reads as motion allowed.
- **iOS** calls `UIAccessibilityIsReduceMotionEnabled` through `ios_bridge.m` (`gk_ios_reduce_motion`). Not run on a phone.
- **Desktop** has no system value (`systemReducedMotion()` is false): the game sets it.
- **When.** `app` calls `refresh()` once at start and again when the app resumes, never per frame, so a change made in Settings
  shows when the player comes back. `setReducedMotion(true|false)` overrides the system on every platform and `null` removes the
  override. A run under agent control (a script, a recording, a seed, a fixed step or a live `gk-ctl` connection) starts with the
  override off, so shots, replays and device checks do not change on a phone with Remove animations on; `gk-ctl call
  reduced_motion value=on` (or a script's `.call` step) turns it on to test reduced motion, and `value=system` gives the device
  setting back. A recording does not store the value: a replay is pinned off like any scripted run.
- **Screens.** The engine's ui plugin passes `reducedMotion()` to a screen when it is attached and before each paint
  (`Screen.setReducedMotion`), so the plugin owns the switch of its screens. A game that paints its own screens sets it
  itself. A clip and a state read the switch when they start; a bound motion finishes at the next `applyMotions` while it is on.

### Haptics

`host.haptics` plays short vibrations from ids, in the same spirit as the UI's cue ids (docs/ui-stack.md "Sound and haptics are ids"):

```zig
host.haptics.play(2);                          // standard effect: 1 tick, 2 click, 3 heavy_click, 4 double_click
try host.haptics.define(16, .{ .one_shot = .{ .ms = 40, .amplitude = 180 } });   // a game id, 16..255, table of 32
host.haptics.play(16);
host.haptics.oneShot(25, null);                // ms (cut to Config.haptics.max_ms), amplitude 1..255 or null = device default
host.haptics.setEnabled(false);                // a settings toggle: drops plays and cancels a running vibration
const s = host.haptics.stats();                // .enabled, .device, .requested, .performed, .dropped_*, .failed
                                               // (performed and failed count effects and one shots, never cancels)
```

- **Ids.** 1..4 are the platform's predefined effects (`VibrationEffect.EFFECT_TICK`, `CLICK`, `HEAVY_CLICK`, `DOUBLE_CLICK`, API
  29); 0 is "no haptic"; 5..15 are reserved; 16..255 come from `define(id, Pattern)`, where `Pattern` is `.{ .effect = .click }` or
  `.{ .one_shot = .{ .ms, .amplitude } }` (`error.InvalidId`, `InvalidPattern`, `TableFull` after 32 ids; redefining replaces). An
  unknown id is dropped, counted in `dropped_unknown` and logged once per id.
- **Config.** `Config.haptics = .{ .min_interval_ms = 40, .max_ms = 1000, .gamepad = false }` (`max_ms` must be above 0; `gamepad`, see "Gamepads on Android"). There is no config switch to start off: call `setEnabled(false)` first thing (a settings toggle reads the saved choice). A play within `min_interval_ms` of the last
  accepted one is dropped (`dropped_rate`); a dropped play does not restart the window.
- **Threads.** `play` and `oneShot` run on the frame thread and make no platform call: they check the switch and the rate limit, store
  one packed request in an atomic mailbox (the latest wins; the effect that was not yet started is replaced) and signal a semaphore.
  The `gk-haptics` worker does the Android calls over raw JNI (binder): `VibratorManager.getDefaultVibrator()` on API 31 and newer,
  else `getSystemService("vibrator")`, from the application context; `hasVibrator()` once; `createPredefined` for effects and
  `createOneShot` for one shots, with `DEFAULT_AMPLITUDE` when the vibrator has no amplitude control. Every exception is cleared.
  Nothing allocates per play. `define` is for the frame thread (start), not concurrent with `play`.
- **Permission.** `android.permission.VIBRATE` is opt-in: set `Identity.vibrate = true` in the APK options (de-duplicated against
  `Identity.permissions`). Without it the worker finds the permission missing, logs once ("VIBRATE is not granted"), reports
  `stats().device == .permission_denied` and every play is silent. A game that never plays never reaches the permission check: a cancel (background, `setEnabled(false)`, a replay) is only sent after a play since the previous cancel, and with nothing played it makes no platform call, logs nothing and leaves `device` at `.unknown`. A device with no vibrator reports `.no_vibrator`.
- **Lifecycle and replay.** Going to the background cancels the vibration and drops plays until the app is back
  (`dropped_muted`). A replay or rewind (`engine` history) runs the game's `tick` again and plays nothing. Haptics are device output:
  play them from `event`, `frame` or a UI cue, not as a World effect.
- **iOS** (`haptics_ios.zig`, `ios_bridge.m`): the worker enqueues one feedback event on the main queue, where UIKit wants it. Effect 1
  (tick) is `UISelectionFeedbackGenerator`, 2 (click) a medium `UIImpactFeedbackGenerator`, 3 (heavy click) a heavy one, 4 (double
  click) two medium impacts 90 ms apart. UIKit has no durations: a `oneShot` is a light impact up to 25 ms, medium up to 80 ms and
  heavy above that, and its amplitude (1..255) becomes the impact's intensity; no amplitude is the style's own strength. UIKit has
  no cancel, so cancels do nothing. The bridge reports nothing back, so `device` reads `.ready` and every play counts as
  performed, even on a phone without a Taptic Engine (or the simulator), which is silent. No permission or Info.plist key is needed.
- **Desktop** has no backend: `start` logs one line ("no vibration on this platform"), `device == .unsupported`, and every call
  is a counted no-op (`dropped_unsupported`). Android API 33's `VibrationAttributes` (`USAGE_TOUCH`) is a later refinement.
- **Clip cues.** A UI clip key with a `haptic` id plays it through `host.ui_cues.play(&screen, context, soundFn)` once per frame after `Screen.step` (docs/ui-stack.md "Cue keys"); a seek, a skip and a clip reduced motion jumped over play none.
- **UI cues.** a UI feel's haptic ids play from the game's `Controls.poll` loop with `if (e.kind == .cue) host.haptics.play(e.haptic);` (id 0 is a no-op; no engine plugin is involved, so `gk_ui_controls` stays a live-control-only import of the host).
- **Agent control.** `gk-ctl get haptics` answers `{"supported":true,"enabled":true,"device":"ready","requested":12,"performed":9,
  "dropped_disabled":0,"dropped_muted":0,"dropped_rate":3,"dropped_unknown":0,"dropped_invalid":0,"dropped_unsupported":0,"failed":0}`.

### Gamepads

`host.pad` turns SDL's gamepad events into a few events a game can use, and into UI navigation. There is no new `Event` member: pad events
arrive as `Event.sdl`, as before, and a game hands each one to `Pads.feed`. This keeps every `switch` on `Event` as it was. Ask for the
subsystem with `Config.init_flags = sdl.SDL_INIT_GAMEPAD` (desktop and Android; iOS pads are not built).

```zig
pub fn event(game: *Game, _: *host.app.Context, ev: host.app.Event) !void {
    switch (ev) {
        .sdl => |raw| {
            var pad_event = game.pads.feed(raw);                 // ?host.pad.Event: connected, disconnected, button, stick, trigger
            while (pad_event) |p| : (pad_event = game.pads.poll()) {   // poll: a pad that waited for a free slot
                if (game.nav.pad(p)) |s| _ = try s.apply(&game.controls);
            }
            if (game.nav.key(raw)) |s| _ = try s.apply(&game.controls);
        },
        .back => if (game.nav.systemBack()) game.goBack(),       // the Android Back key (see "Gamepads on Android")
        else => {},
    }
}
pub fn frame(game: *Game, ctx: *host.app.Context, _: f32) !void {
    if (game.nav.update(ctx.frame_dt)) |s| _ = try s.apply(&game.controls);   // a held direction repeats
}
```

- **Pads.** `Pads.feed` returns `.connected` and `.disconnected` (a slot 0 to 3), `.button` (`pad`, `button`, `down`), `.stick` and `.trigger`.
  A pad keeps its slot while it stays plugged in. SDL's GUID names a model, not a device, so a pad of the same model that returns while its old
  slot is free gets that slot back, else the lowest free one; two pads of one model may swap slots. A fifth pad is ignored until a slot frees,
  then `Pads.poll()` (after `feed` returned `.disconnected`) gives it the slot with a `.connected` event. Buttons are named by position
  (`south`, `east`, `west`, `north`, `dpad_*`, `left_shoulder`, ...), as SDL3 does, so the A button of an Xbox pad and the B button of a Switch
  pad are both `south`. A stick has a radial dead zone (`Config.stick_dead_zone`, 0.25), is rescaled to start at 0 outside it, and has `y` down like
  the screen. A trigger reads 0 to 1 (`trigger_dead_zone`, 0.1). `isDown`, `stick`, `trigger`, `name` and `count` read the current state.
  SDL's own mapping database (built in, plus `SDL_GAMECONTROLLERCONFIG`) decides what is a gamepad. Nothing allocates.
- **Navigator.** `Navigator` makes `Controls.nav` steps from the d-pad, the left stick and the arrow keys (`up down left right`), and from
  `south` or Enter or Space (`activate`) and `east` or Escape (`back`). Each pad's d-pad and stick are separate sources, so two pads do not release
  each other. The stick presses a direction at 0.6 after the dead zone (about 0.7 of full travel) and releases it at 0.35 (about 0.5 of full travel),
  so a stick on the edge does not flicker. A pushed stick keeps its direction while that axis is at least 0.7 of the other (`stick_keep`), so a
  diagonal does not flip between two directions, and a new direction needs the press level again. A held direction repeats after 0.4 s, then every
  0.1 s (`NavConfig`). `NavConfig.swap_confirm = true` swaps `south` and `east`, the Nintendo layout; a game that wants it from the pad's own
  label reads `SDL_GetGamepadButtonLabel`. Alt+Enter is not a confirm. `Step.apply(controls)` gives a step to `Controls`: `nav`, or `navKey`
  for a step that came from the keyboard (`from_key`: a focused text input keeps the arrow keys, Enter and Space), or `navUp` for the release of `activate`.
- **Held confirm.** `Navigator` remembers who holds `activate`. A disconnect of the pad that holds it, a `reset()`, or the last release gives
  the release step, so a `hold_confirm` button never finishes by itself after the pad is gone. The press goes out once however many sources hold it.
- **Rewind and restore.** A rewind, a restore or a replay start must forget what is held: call `pads.reset()` (every button up, sticks and
  triggers 0, pads stay plugged in) and `if (nav.reset()) |s| _ = try s.apply(&controls)`. The engine owns neither, so it cannot do this for a game: an engine game does it in its `restored` hook (docs/engine.md).
- **UI focus.** `Controls.nav` moves the focus to the nearest focusable control in a direction (`docs/ui-stack.md`, "Pad and directional navigation").
  Nothing is focused until the first `nav`, so a mouse or a finger never shows a focus ring, and the first direction lands on the first control.
  The focus shows through the `focused` state the UI already has. There is no `.ui.zon` field for focus neighbours: the layout decides, and a
  game that wants another target calls `Controls.focus(id)` before `nav`.
- **Agent pad.** A script or `gk-ctl` drives one pad, which arrives as the same SDL gamepad events through `Pads.feed`, with joystick id
  `pad.agent_id` (it never changes `haptics` routing). Script steps are `.{ .pad = .connect }`, `.{ .pad = .disconnect }`,
  `.{ .pad = .{ .button = .south } }` (down, and up on the next frame), `.{ .pad = .{ .button_down = .south } }` and `.{ .pad = .{ .button_up = .south } }`
  (a hold, and the repeat of a held direction) and `.{ .pad = .{ .axis = .{ .axis = .left_x, .value = 1.0 } } }` (an axis stays where it is put
  until the next axis step); a button or an axis plugs the pad in first. `gk-ctl pad connect|disconnect|button NAME [--down|--up]|axis NAME VALUE`
  does the same live. `--gk-record` writes a real pad's events as these steps (replayed on the agent pad). `zig build focus-demo` shows it
  (`-- --shot out.png` renders the focus moving over a grid of buttons, `-- --check` runs a scripted pass with a hold button, a disconnect
  while confirm is held and a reset, and counts allocations), and `zig build test-focus-agent` drives it with `host/tools/focus/smoke.zon`.
- **Checked.** The unit tests cover the slots, the dead zone, the navigator and real SDL virtual gamepads (skipped when SDL cannot make one).
  No physical pad has been tried: the Android check below covers it.

### Gamepads on Android

SDL's Android joystick and haptic backends are built into the host SDL (`sdl_android.zig`), over the `SDLControllerManager` Java glue that
the APK already carries. HIDAPI stays off: no Bluetooth permission is asked, and Xbox and PlayStation pads work through Android's own input
device mapping (Switch and Steam pads that need HIDAPI are not covered). Ask for the subsystem like on desktop:

```zig
const config: host.app.Config = .{ .init_flags = sdl.SDL_INIT_GAMEPAD, .haptics = .{ .gamepad = true } };
```

- **Input.** Pad events reach the game as `Event.sdl` and `host.pad.Pads` reads them (see "Gamepads" above), with `SDL_OpenGamepad` done by
  `Pads`. iOS pads are not built.
- **Double back.** Some pads also send the system Back key (`SDLK_AC_BACK`, the host's `Event.back`) for their cancel button, so one press of B
  arrives as a pad button and as `Event.back`. Call `Navigator.systemBack()` for `Event.back` and go back only when it returns true: it is false when
  the pad's cancel just did it, and a pad cancel that follows a system back within 0.15 s gives no step (the window counts the `dt` given to `update`, not the wall clock, so a replay decides the same way; without `update` it drops one back at most). A game that does not use `Navigator`
  ignores `Event.back` in the frame of a pad `back` itself.
- **Flags.** `SDL_INIT_GAMEPAD`, `SDL_INIT_JOYSTICK` and `SDL_INIT_HAPTIC` are no longer dropped on Android: a game that asks gets them
  instead of a log line. SDL 3.4 no longer lists the phone's accelerometer as a joystick (the old hint is gone). The sensor still runs for the screen orientation, as before.
- **Rumble.** With `Config.haptics.gamepad = true`, `host.haptics.play` and `oneShot` go to the device the player used last. A pad button,
  or a stick moved past 12000 of 32767, selects that pad. A touch, a mouse button or a key from a keyboard selects the phone's vibrator; the Back key (what some pads send for B) and keys with no keyboard do not. Until the player
  touches a pad, and after the pad is unplugged, plays go to the phone. The frame thread only stores which device it was (one atomic
  store per input event, in `haptics.noteInput`). The `gk-haptics` worker opens the pad (`SDL_OpenGamepad`, counted by SDL, so it does
  not disturb the game's own handle) and calls `SDL_RumbleGamepad`. A pad has no predefined effects, so the standard ids are fixed short
  pulses: tick 15 ms at 25 %, click 25 ms at 50 %, heavy click 45 ms at 100 %, double click one 70 ms pulse at 75 %. A one shot keeps its
  duration, and its amplitude 1..255 scales to the motor range (no amplitude is 63 %). One strength drives both motors. A cancel
  (background, `setEnabled(false)`, a replay) stops the pad and the phone. `stats().device` is the last result of either device.
- **Cost.** About 100 KB more APK, and nothing per frame. Rumble on API below 31 depends on the device: a pad that cannot rumble counts
  in `stats().failed` and logs once.
- **Check on a device.** One Bluetooth pad: the game sees `SDL_EVENT_GAMEPAD_ADDED` and button events, `play(3)` after a pad press
  rumbles the pad and not the phone, a tap on the screen sends the next play to the phone, and unplugging the pad does the same.
  **Not checked yet (2026-12-06: the owner had no gamepad, to be done later).** Run it with the [device run](#device-runs) `live` mode, which opens the pad, logs every event with a
  timestamp under the tag `GabKitDevRun` (`adb logcat -v epoch -s GabKitDevRun:I`) and reports it in `gk-ctl --adb dev.gabkit.devrun get live` (`pad`, `haptics`). Build it with
  `cd host/tests/devrun && zig build -Dsurface-scale=0.8`, install, then `adb shell setprop debug.gabkit.devrun.mode live` and start the app. The steps, one action each:
  1. Connect a gamepad to the phone over Bluetooth or USB. Expect `PAD added <name>` and `pad.open` true.
  2. Press A. Expect `PAD button a` and `pad.last_button` "a".
  3. Press B, X and Y. Expect each name and a buzz in the pad for each press, following the press count: a tick, a click, a heavy click (a fourth press gives the double click), and none in the phone.
  4. Pull the right trigger past half way, twice. Expect `PAD right trigger ... one-shot 120 ms` twice and the pad buzzing for about 0.1 s each time.
  5. Hold the left stick at a corner. Expect `PAD left stick past 12000`, then `back to centre` on release.
  6. Tap the screen. Expect `TOUCH down` and the phone (not the pad) buzzing, `haptics.device` "ready".
  7. Press A again. Expect the pad (not the phone) buzzing.
  8. Disconnect the pad, then tap the screen. Expect `PAD removed` and the phone buzzing.
  9. Touch each screen corner with a finger (no pad needed). Expect a white square under the finger and `TOUCH down` at the corner's pixels. At `surface_scale` 0.8 this is the real-finger check of touch mapping that is still owed.
  10. UI navigation (`live` mode runs `host.pad` and logs what `Controls.nav` would be asked; the focus search itself is CPU only and checked on the desktop with `focus-demo`). Press the d-pad down, then up: expect `NAV down` and `NAV up`, and `nav.steps` 2 in `get live`. Hold the d-pad right for a second: expect one `NAV right`, then `NAV right (repeat)` after about 0.4 s and about every 0.1 s, and none once released. Push the left stick right to the edge: expect one `NAV right`, none while it stays there, and a push to about 0.7 of full travel is the least that counts. Roll it slowly to a diagonal: expect no change of direction while one axis stays above 0.7 of the other. Let it back to about 0.5 of full travel or less: the direction ends. Hold A: `NAV activate`, and `NAV activate up` on release; unplug the pad while A is held: `NAV activate up` appears. Press B once: expect exactly one back for the press, either `NAV back` (and, when the pad also sends the Back key, `BACK dropped`) or `BACK taken` with no `NAV back` (the key came first); never both taken. A game that uses `Controls.nav` additionally shows the focus on its first control at the first direction and never on a touch. **Not checked yet (no gamepad, 2026-12-10).**

### Connectivity

`host.connectivity` tells a game that needs a server whether the device is online and whether the network is metered. It is a hint:
`online` is the system's own verdict (a validated internet connection), a request can still fail, and the game handles that failure.

```zig
var fake: host.connectivity.Fake = .{};                  // desktop and tests; unused on a device
var net = host.connectivity.Tracker.init(host.connectivity.nativeBackend(&fake));
net.start();                                             // once; Android registers the callback
// each frame, in frame or draw (never in tick):
while (net.poll()) |change| {                            // each change once: .online, .metered, .known
    if (!change.online) showOfflineBanner();
}
const now = net.state();                                 // the last state, any time after
```

- **Android.** Set `Glue.connectivity = true` in `.maven.glue` (the Java glue needs the Gradle path, like the other glue). `GkConnectivity`
  registers `ConnectivityManager.registerDefaultNetworkCallback`. The callback thread only pushes a record (`state`, online, metered) onto
  `GkQueue` when the state changed; the frame thread drains it in `poll` (the same hand-over as the store and identity glue, so
  `Tracker` needs no lock). Online is `NET_CAPABILITY_INTERNET` and `NET_CAPABILITY_VALIDATED`; metered is the absence of
  `NET_CAPABILITY_NOT_METERED`. When the default network is lost the state goes to offline, not metered; a late loss of the previous
  network after a switch (Wi-Fi to mobile data) is ignored. The first non-null `poll` after `start` is the current state, offline included (a game launched with no network is told).
- **Permission.** The flag adds `ACCESS_NETWORK_STATE` through the glue's manifest fragment. A game without the flag has neither the
  class nor the permission: `start` logs once ("connectivity glue not in the app") and the state stays at the constant below.
- **Elsewhere** (desktop, iOS, an Android build without the glue) `state()` is `.{ .online = true, .metered = false, .known = false }` and
  `poll` returns null. `known` is false until the platform has reported. On desktop a `Fake` scripts changes for tests and demos:
  `fake.set(false, false)` makes the next `poll` return offline.
- **Not an `app.Event`.** `Event` is switched over exhaustively by the host's own history codec and tools and by games; a new tag
  would break all of them and put a device reading into the rewind log. The poll model keeps device state out of the World.

### Device language

`host.locale.preferred()` returns the languages the player set on the device, most preferred first (`SDL_GetPreferredLocales`;
Android, iOS and Linux included), and `Preferred.pick(codes)` maps them to a game's language codes. It is for the first launch,
before the profile holds a language: how a game uses it, the tag forms and the platform notes are in [loc.md](loc.md#choosing-the-first-language).
`gk-ctl get locale` prints `{"preferred":["vi_VN","en_US"]}`. `zig build test-locale` runs its tests.

### Local notifications

`host.notifications` schedules notifications on the device, with no server (owner decision GKIT-D221: local only, no push). The game
decides when to ask for permission, and learns which notification opened the app. `host.openUrl(url)` opens a web page, for the Privacy,
Terms and Support links.

```zig
var fake: host.notifications.Fake = .{};                 // desktop and tests; unused on a device
var notes = host.notifications.Notifications.init(host.notifications.nativeBackend(&fake));
notes.start();                                           // once, before the first poll (required): Android resets the glue and arms stored notifications
if (notes.launchedFrom()) |id| openScreenFor(id);        // after the first poll: the notification that opened the app
// each frame, in frame or draw (never in tick):
while (notes.poll()) |event| switch (event) {            // each change once
    .permission => |p| updateSettingsRow(p),             // .unknown, .granted, .denied
    .tapped => |id| openScreenFor(id),
};
// when the player has a reason to say yes (after the first chapter clear), never at launch:
notes.requestPermission();                               // shows the system dialog where there is one
try notes.defineChannel("daily", "Daily rewards", .default);   // Android channel; iOS ignores it
try notes.schedule(.{ .id = 3, .title = "Your chest is ready", .body = "Open it now.",
    .when = .{ .after_seconds = 8 * 3600 }, .channel = "daily" });   // or .{ .at_unix = seconds }
notes.cancel(3);                                         // a pending notification, and the shown one
notes.cancelAll();
host.openUrl("https://example.com/privacy") catch |err| ...;   // error.InvalidUrl, error.Unavailable
```

- **`start` is required.** The Java glue keeps its state in statics that outlive the Zig object, so a game started again in a cached process would read `unknown` forever without it. On Android `start` also arms every stored notification again, which covers a force stop and a game built without `notifications_boot`.
- **Poll model.** Like `host.connectivity`, device state never enters the World: read it in `frame` or `draw`, and keep it out of `tick`, or a
  replay and a rewind diverge. `poll` allocates nothing (one JNI call a frame on Android; the glue looks at the permission once a second, as each look is a binder call). The permission is reported when it changes,
  so a request that was already decided gives no event: read `permission()`. `launchedFrom()` is the id of the latest tap, whether it started the app
  or returned to it. A game that handles taps through `poll` ignores it later.
- **Ids and times.** An id is the game's own `u32`; scheduling a pending id replaces it. `.at_unix` is seconds since 1970 (UTC) and is turned into a delay
  with the device clock; a time in the past shows at once. Title up to 128 bytes, body 1024, channel id 64, all UTF-8 with no control character except a newline (`error.InvalidRequest`; U+001F separates the fields of the glue's records). `schedule`
  works before the player has answered. On Android, a notification that comes due while notifications are off is kept and shown once they are on and the game runs (at the next start, or when the permission turns granted),
  unless it is then more than 24 hours late: it is dropped after that. iOS drops it at once.
- **Android.** Set `Glue.notifications = true` in `.maven.glue` (the Java glue needs the Gradle path). The flag adds one permission,
  `POST_NOTIFICATIONS`, and no dependency. A notification is an `AlarmManager.setAndAllowWhileIdle` alarm: inexact on purpose, because exact alarms
  need `SCHEDULE_EXACT_ALARM` (Google Play restricts it to alarm and calendar apps). It fires within minutes of its time, also in Doze, and
  survives the app being closed; a force stop clears it, as for every app. The pending notifications are kept in `SharedPreferences`
  (`gabkit_notifications`), and `GkNotificationReceiver` posts the notification with no game running. The small icon is the drawable `gk_notification_icon` of the game's
  resources, else the launcher icon (which Android draws as a flat shape: ship a white-on-transparent drawable for a clean look).
- **Tap.** A broadcast receiver cannot start an activity from a notification (Android 12), so the notification opens `GkNotificationTapActivity`, an invisible
  activity that queues the tap and brings the game forward and finishes. It works on a cold start and with the game running.
- **Permission.** On Android 13 and later `requestPermission` calls `SDL_RequestAndroidPermission("android.permission.POST_NOTIFICATIONS")`. Before 13 nothing is asked and
  `permission()` is `granted` unless the player turned the app's notifications off. GabKit apps target Android 14 or later, where the dialog shows only when the game asks (an app that targets 12 or lower gets it
  on its own after making a channel; that does not apply here), so `defineChannel` makes the channel at once. Calling it again updates the channel: the name changes, the importance can only go down, and not after the player changed it. The state is `denied` once the dialog was answered no, or
  the player switched notifications off in the system settings; after two refusals Android shows no dialog and the game points the player to the settings.
- **After a reboot.** A reboot and a force stop clear alarms, and an app update may. `Glue.notifications_boot = true` adds `RECEIVE_BOOT_COMPLETED` and a receiver for it and for
  `MY_PACKAGE_REPLACED` (it ignores every other action) that sets the stored alarms again. One that is overdue is shown at once, unless it is more than 24 hours late: then it is dropped. It is a separate flag because it is a second permission:
  a game that needs only a reminder some hours away may leave it off. Not set, a notification scheduled before a reboot is armed again when the game next starts (and shown then if it is less than 24 hours late).
- **iOS (unverified).** `ios_bridge.m` uses `UNUserNotificationCenter`: `requestAuthorizationWithOptions` (alert and sound, no badge) for the dialog, a `UNTimeIntervalNotificationTrigger` (at least
  one second) for the schedule, the identifier is `gk.<id>`, and a delegate reports taps and shows banners while the game is in the foreground (as Android does). Notifications whose identifier does not start with `gk.`
  are not the game's: the delegate hands them to the delegate that was set before it, and `cancelAll` leaves them alone. The delegate is set from a library constructor that observes `UIApplicationDidFinishLaunchingNotification`,
  so a tap that launched the app is caught; `start` only reads the permission. Only a game that uses `host.notifications` gets the delegate: the file exports the symbol `gk_ios_notifications_enabled` (1), which the bridge reads at launch through `src/ios_optin.c`, where a weak definition of 0 stands in when the game never mentions notifications, so such an app links and keeps its own delegate (a weak *reference* would not link: Zig's Mach-O linker reports it undefined). `zig build test-ios-optin` links both cases on Linux. A delegate that an SDK or the game sets after launch replaces ours: whoever sets it later wins and must hand `gk.` notifications to the game (or call the previous delegate). `schedule`, `cancel` and `cancelAll` run in order on one serial queue, so a `schedule` right after a `cancelAll` is not removed by it. iOS has no channels.
  The code was written without a Mac (GKIT-116.12) and has not been compiled or run: the first iPhone build and the device check below are its test (check that a launch tap reaches `launchedFrom`).
- **Elsewhere.** Without a backend (an Android build without the glue, an unsupported OS) `schedule` and `defineChannel` return `error.Unavailable`, and the rest does nothing. On desktop a `Fake` records
  up to 32 calls (`fake.recorded()`), answers `requestPermission` with `fake.answer` at the next `poll`, and `fake.tap(id)` makes the next `poll` report a tap.
- **Open a web page.** `host.openUrl` opens only `http://` and `https://` URLs with a host, ASCII only (percent-encode the rest), up to 2048 bytes, through `SDL_OpenURL`. Anything else is
  `error.InvalidUrl`, because a URL read from a file or a server must not start other apps (`intent:`, `file:`, `javascript:`). The browser comes forward and the game goes to the background as for any app switch.

**Device check** (`dev.gabkit.devrun`, `cd host/tests/devrun && zig build -Dnotifications=true`, then `adb install -r`, `adb shell setprop debug.gabkit.devrun.mode live`, start the app; `CTL` is `gk-ctl --adb dev.gabkit.devrun`):

1. `$CTL get notify`: `permission` is `unknown` on Android 13 or later.
2. `$CTL call notify.request`, tap Allow in the dialog. `get notify` reports `granted` and `events` 1. The app, not the channel, caused the dialog.
3. `$CTL call notify.schedule 30 7`, press Home, swipe the app away. In about 30 seconds the notification shows (inexact: up to a few minutes in Doze).
4. Tap it. The app opens; `$CTL get notify` reports `launched_from` 7 and `taps` 1.
5. `$CTL call notify.schedule 600`, then `$CTL call notify.cancel_all`: no notification arrives.

### Audio focus

Android games and the player's music can overlap. The host never asks for audio focus: SDL 3.4.20's AAudio backend does not call
`AudioManager.requestAudioFocus` (nor does its Java side), and `audio.Mixer` sets no stream role, so SDL opens a media-usage
stream (the system default; the `SDL_AUDIO_DEVICE_STREAM_ROLE` hint only changes the usage and never touches focus). A game
therefore does not stop Spotify or another player: the two mix. No host change was needed for that.

A game that wants its own music off while the player's is on can ask `host.music.isActive()` (`AudioManager.isMusicActive()`, a binder
call, so never every frame; always false off Android). The platform counts every app, the game included, so the read is only meaningful
while the game's own stream is not running: SDL starts the AAudio stream when `Mixer.init` opens the device and keeps it running while
paused, and pauses it only in the background. Read it once at startup before `Mixer.init`. After a return from the background read
`host.music.activeBeforeForeground()` instead: SDL sends `WILL_ENTER_FOREGROUND`, restarts the AAudio stream, then sends
`DID_ENTER_FOREGROUND`, so a live read on `Event.foreground` would see the game's own restarted stream and always say yes. The host
samples the value in its SDL event callback on `WILL_ENTER_FOREGROUND` (`music.noteWillEnterForeground`). It stays a hint of what the
player is doing, so offer a setting for the game's music rather than muting it for good.

### Android text stress

Run `zig build text-stress-apk` from `host/tests/consumer` to build the debug-signed ReleaseFast
`zig-out/dev.gabkit.textstress.apk` for arm64-v8a and x86_64 (a release-profile app). The portrait app uses the desktop stress
scene on a 1080 × 2160 reference canvas and loads four Liberation Mono 2.1.5 faces from APK assets.
It runs all phases for standard and dense SDF, then standard and dense bitmap, and repeats.
Each phase runs for eight active seconds after warm-up, with tap advancing and Back quitting.
The rich-text phase prewarms 480 deterministic updates and replays those inputs. The statistics panel
shows the device model, SDL GPU name, and FPS calculated from timestamps after successful vsynced
present calls. CPU times measure app-thread execution, including drawer work and excluding fence
and vsync blocking and panel layout. By default the app pipelines frames and leaves **Frame to
fence (vsync)** blank. Append `-fence` to a mode (for example, `intl-fence` or `cycle-fence`) to
wait after every submission. This measures wall time from the start of the frame through GPU
completion, including the live panel and any FIFO vblank wait. The extra wait serializes CPU and
GPU work and can affect presented FPS and soak pacing. Allocation and upload counts include the
live panel. SDL allocation counts also include the extra wait when enabled.
Backgrounding clears the presentation interval and preserves accumulated active time.
The desktop offscreen benchmark draws the workload alone. Android draws a solid panel backdrop
over the workload and then the statistics glyphs over that backdrop. This adds two batches to the
one standard or two dense workload batches. The dense workload exceeds one index chunk.
The drawer uses the same indexed vertex buffers and batching rules on Mali and desktop. Atlas
array layers share a texture binding.

`adb logcat -v raw -s GabKitStress` shows the phase rows, drawer profiles, SDL calls by drawer
stage, and the full Markdown table. Calls on other threads and beyond the drawer use the
`outside` bucket.
The panel and each phase's last sample report the change in SDL live bytes relative to hook
installation in the native app's pre-init, using the native allocator's usable sizes. Freeing
an early SDL JNI allocation can reduce the total below zero. Allocation calls and requested bytes
count malloc, calloc and realloc calls. Vulkan driver, JNI and other libc allocations can
contribute to process memory separately.

Set `debug.gabkit.textstress.mode` to repeat a phase using standard SDF. The international phases
are `rewrap` and `rewrap_churn`. Paint phases accept
`scroll`, `slide`, `fade`, `tint`, `scroll_timer`, `parked_timer`, `clipped_fade`, `scrolled_fade`,
`hidden_tween`, `button_pulse`, and `clipped_rows`. Append `-cpu` for the matching CPU path,
before `-fence` if using both.
Restart the app after changing the property.

Set the debug property before launching the app to run a ten-minute soak.

```sh
adb shell setprop debug.gabkit.textstress.mode soak
adb shell am force-stop dev.gabkit.textstress
adb shell am start -n dev.gabkit.textstress/.MainActivity
adb logcat -v raw -s GabKitStress
```

Soak runs standard SDF Fill and exits after 600 active seconds after warm-up. A viewport change
logs a re-warm and preserves elapsed active time and the next sample time. The soak logs SDL
live bytes, total SDL allocation calls and their stage counts, Bionic `mallinfo2().uordblks`, and
RSS at the start of measurement and every 30 seconds. RSS uses `/proc/self/statm` and the device
page size. Restore the normal cycle with
`adb shell setprop debug.gabkit.textstress.mode cycle`.

#### SDL 3.4.20 allocation candidates

- `VULKAN_INTERNAL_AcquireSwapchainTexture` can allocate on swapchain or surface recreation. Present
  records and semaphore arrays grow when their command buffer first needs more entries and are
  retained. Each swapchain image can create a cached Vulkan framebuffer on first use.
- `VULKAN_Submit` and `VULKAN_SubmitAndAcquireFence` take a fence from a pool and allocate a handle
  when the pool is empty. Command buffers, their tracked-resource arrays, descriptor sets, and
  uniform buffers also grow on demand. The Android SDL build uses `alloca` for the scratch arrays
  in `VULKAN_WaitForFences` and `VULKAN_BeginRenderPass`.
- `SDL_PumpEventsInternal` releases temporary event memory before dispatch, and the event queue
  allocates when its free list cannot satisfy a push. `Android_PumpEvents` handles lifecycle events
  and Android JNI can allocate for platform work such as text input. Native driver and Java heap
  activity bypass the SDL hooks.
- The drawer's window size/format queries, warm event pump and normal submit path have no
  unconditional SDL heap call in the source. Use the soak counters to distinguish pooled
  growth and transient allocations from a sustained rise in live memory on the phone.

### Android emulator smoke

From `host/tests/consumer`:

```sh
zig build apk                         # zig-out/dev.gabkit.consumer.apk
zig build android-smoke
```

To exercise Share on an emulator or device, install the consumer APK, run
`adb shell setprop debug.gabkit.share 1`, and cold-launch `dev.gabkit.consumer/.MainActivity`.
The chooser receives the pending crash report or a fixed test message. Set
`debug.gabkit.share` to `0` to disable the startup request.

Any game can register the same step and supply its launch activity and startup log markers.

```zig
const smoke = host.addAndroidSmoke(b, dep, .{
    .apk = apk,
    .app_id = "dev.example.game",
    .activity = ".MainActivity",
    .expect_logs = &.{"Game first frame submitted"},
});
b.step("android-smoke", "Exercise the APK in an emulator").dependOn(smoke);
```

The emulator is x86_64, so the APK must include x86_64: a release app, or a dev app with `.abis` including `.x86_64` (the
consumer's `apk-dev-emulator`). Otherwise the install fails with `INSTALL_FAILED_NO_MATCHING_ABIS`.

To see input and a frame on the emulator, install `zig-out/dev.gabkit.consumer.devemulator.apk` on it (`adb -s emulator-NNNN`),
start it and drive it with `gk-ctl --adb dev.gabkit.consumer.devemulator --adb-own` (`shot`, `tap X,Y`). That app plays an Effekseer
sample and, on every pointer press (`gk-ctl tap` or `adb input tap`), plays one more effect there and logs `GabKit tap N at X,Y`.
It does not set `Config.fingers`, so `gk-ctl finger` is refused.

The smoke step is a Python 3 development tool. It also requires Android command-line tools (`cmdline-tools/latest/bin/avdmanager`),
platform-tools (`adb`), the emulator, an installed API 34 Google APIs x86_64 system image,
CPU virtualization support, and loopback sockets. It creates its AVD under the local Zig cache
and uses a private adb server and emulator port pair. Each run starts from fresh guest data.
It tries `host` first with a four-minute boot deadline. An emulator, boot, or Vulkan probe failure
triggers fallback to `swiftshader_indirect` with a ten-minute deadline. Boot polling retries failed
or timed-out adb queries. The runner waits for broadcasts to drain after boot and after install.
It retries launch once if the app finishes or its process dies before the first startup marker.
It checks the supplied log markers, captures a screenshot, sends HOME, and relaunches the same
process. Set `.lifecycle_logs` to check additional background, foreground, and resumed-frame
messages, as the consumer does. App failures fail the step and report available exit diagnostics
from logcat. The step reports the passing backend and its Vulkan version and shuts down its
emulator and adb server on exit, including Ctrl-C and SIGHUP. By default, logs and
screenshots go to `.zig-cache/android-smoke/<gpu>/`. The consumer sets `.artifacts` to write
them under `host/artifacts/android-smoke/<gpu>/`.

The consumer ran on an x86_64 API 34 emulator with `-gpu host` and Vulkan 1.3. It installed,
submitted its first frame after a 653 ms cold launch, went to the background via HOME, and
returned to the foreground and submitted another frame without a crash. Its screenshot showed
the title and quad. The earlier `swiftshader_indirect` run stopped during boot after an adb query
timed out. Arm64 devices and real-device Vulkan drivers remain unverified.

### iOS

**Status: experimental** (GKIT-D226). The iOS host compiles in every release (`zig build cross`), but releases do not wait
for an iPhone run: the stage-6 device check is Android only. What ran on an iPhone 15 is named below; anything added since, such as
the notifications bridge, has not run on a device. Check a feature on an iPhone before a game relies on it.

An iOS game is an app bundle (`.app`) built by `addIosApp`, the way `addAndroidApk` builds an APK. It runs in the simulator
and links for an iPhone. The build must run on a Mac with Xcode, because Zig has no copy of Apple's SDK: it finds the iPhoneOS
or iPhoneSimulator SDK with `xcrun` and never copies it. From Linux, only the compile check below runs.

The pieces:

- **SDL3 for iOS** (`sdl_ios.zig`). The castholm package has no iOS target, so the build compiles SDL 3.4.20 from the release
  tarball, as it does for Android. It uses the UIKit video driver with its Metal view, SDL_GPU's Metal driver, Core Audio, the
  main-callback loop on a `CADisplayLink` and the Apple joystick and sensor backends. OpenGL ES, SDL_Render, Vulkan, HIDAPI
  and the camera are left out (`disabled_subsystems`). The Objective-C is compiled with `-fobjc-arc`.
- **The entry point.** The game exports `SDL_AppInit`, `SDL_AppIterate`, `SDL_AppEvent` and `SDL_AppQuit` with
  `host.app.Callbacks(Game).exportMobile()`, as on Android. `src/main_callbacks.c` supplies `main`, which starts
  `UIApplicationMain`. The executable root declares `_start` so Zig adds no entry point of its own.
- **The bundle.** `addIosApp` writes `Info.plist`, copies the executable and an optional asset directory (to `assets/`
  in the bundle) and signs it. `host.app.Config.asset_root` is relative to the bundle root (SDL's base path), so a game with
  `.assets` sets `asset_root = "assets"`. The plist asks for the full screen (an empty `UILaunchScreen`), arm64 and Metal.
  Strings in the options are XML-escaped.

```zig
const std = @import("std");
const host = @import("gabkit_host");

pub fn build(b: *std.Build) void {
    const dep = b.dependency("gabkit_host", .{});
    const app = host.addIosApp(b, dep, .{
        .name = "MyGame",
        .display_name = "My Game",
        .bundle_id = "com.example.mygame",
        .destination = .simulator, // or .device
        .assets = b.path("assets"), // optional: copied to assets/ in the bundle
        .create_game = createGame,
    });
    b.step("ios", "Build the iOS app").dependOn(app.install); // zig-out/ios/MyGame.app
}

fn createGame(b: *std.Build, dep: *std.Build.Dependency, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, modules: host.IosModules) *std.Build.Module {
    _ = .{ dep, modules }; // the host module is added to the game as `gk_host`
    return b.createModule(.{ .root_source_file = b.path("src/game.zig"), .target = target, .optimize = optimize });
}
```

`addIosApp` creates the host dependency for the iOS target itself and always returns. On Linux, or on a Mac without Xcode, the
bundle and install step fail with a message when run, so a `build.zig` that wires an iOS app still configures everywhere.
`IosApp.bundle` is the `.app` directory and `IosApp.exe` the linked executable (null where the app cannot be built).
`IosSigning` is `.adhoc` (the default for the simulator), `.none` (the default for a device) or `.identity`, which signs with a
keychain identity, embeds a provisioning profile and takes an entitlements file.

The example (`example/mobile.zig`) has its own steps, on a Mac only:

```
cd host
zig build ios-sim-app    # zig-out/ios/GabKitHost.app, ad hoc signed, for the simulator
zig build ios-sim-run    # install it in the booted simulator and start it
zig build ios-app        # the same for a device: arm64, not signed
zig build ios-app -Dios-identity=NAME -Dios-profile=P.mobileprovision -Dios-entitlements=E.plist   # signed
zig build ios-device-run -Dios-device=UDID -Dios-identity=... -Dios-profile=... -Dios-entitlements=...   # install and start
```

The `ios-*` steps and their `-Dios-*` options exist only when the build runs on a Mac. `ios-device-run` fails with a message
unless it gets all four options.

**Device binary.** Zig's Mach-O linker ends `__TEXT` at its last byte instead of the next 16 KiB page, and an iPhone refuses to
start such a binary (the app installs, then the launch fails with "Launchd job spawn failed", error 85). The simulator does not
mind. The bundle step runs `tools/macho-pad-text.zig` on the linked executable before signing: it rounds the size of `__TEXT`
up, and fails if the padding would reach the next segment. A game that builds its own bundle with `addIosApp` gets this
automatically.

**Simulator.** The simulator's Metal device ("Apple iOS simulator GPU") reports no GPU family. SDL_GPU's Metal driver refuses a
device without family Apple3 (`SDL_gpu_metal.m`, "Device does not meet the hardware requirements"), so the unchanged driver
stops at startup there. For simulator builds only, `sdl_ios.zig` replaces that one check, after verifying the file's hash,
like the Vulkan patch does. The simulator then draws the title, the moving quad and the text bar of the example. A device
build keeps the check. The simulator is for layout, input and logic. Check timing and shader details on a phone.

**Phone.** A device build needs a provisioning profile that lists the bundle id and the phone, and a signing identity. Neither
comes from GabKit: Apple creates them for your account, in Xcode (automatic signing registers the id and the phone) or in the
developer portal. Then pass them in `IosSigning.identity`. The phone must be unlocked, paired and in Developer Mode. An unsigned
bundle is only useful to look at.

**Not built yet.** There is no icon option: the bundle has no app icon (the store needs an asset catalog). The Swift glue in `host/ios/` (StoreKit, Keychain, Game Center) is type-checked but not linked into the app,
so `host.store`, `host.credentials` and `host.identity` have no iOS backend in a bundle yet. Dev builds (agent control, the
profiler) are untested on iOS: use `.ReleaseSafe`. The example's iOS apps are built with agent control off.

**Compile check on Linux.** `zig build cross` compiles the iOS host for arm64 on every machine, with or without an SDK (the `ios-check`
step). Zig compiles only what a build reaches, and the iOS-only bodies are reached only on iOS, so the check's root (`tests/ios_check.zig`)
is an engine game whose exported SDL callbacks reach the host app, the engine plugins, the keyboard inset and the reduced-motion read,
and it references every iOS entry point that no callback calls by itself: the share sheet, haptics, power, notifications (with
`ios_optin.c`'s weak default compiled beside the strong export: only compiled, since the archive is never linked, and
`test-ios-optin` is what checks the weak and strong pairing at link time), credentials, Game Center identity and the store. It is built twice (release,
and Debug with agent control) as an archive that is never linked. Without `IOS_SDKROOT` it uses Zig's own Darwin headers
(`lib/libc/include/any-darwin-any`, as the text engine's iOS build does), which cover SDL's headers and the host's C files; the
Objective-C bridge (`ios_bridge.m`) and the Swift glue need the SDK and are not compiled then. Until 0.3.0-rc.2 `cross` skipped
iOS without the variable, which let a pointer cast missing in `keyboard.zig` reach a release candidate. With `IOS_SDKROOT` set to
an iPhoneOS SDK, `cross` also compiles the arm64 callback archive of `example/mobile.zig` against it and type-checks the Swift glue. On a Mac, `IOS_SDKROOT=$(xcrun
--sdk iphoneos --show-sdk-path) zig build ios-lib` runs just that archive (it also links the iOS SDL, so it needs Xcode). `ios-sim-app` links an app that never mentions `host.notifications` (`example/mobile.zig`), so it is the Mac check for the bridge's link. The Linux check `zig build test-ios-optin` (part of `test`) links the opt-in symbol as macOS, with and without a game's export.

**Tests on macOS.** `zig build test` in `ui/` passes on an Apple Silicon Mac (the asset bake end-to-end test flaked once in four runs: one of its four concurrent bakes failed without a message, and a rerun passed). In `host/` the whole step ran on the same Mac before the fixes of this release (log: `artifacts/ios/maclogs/host-test-full.log`, 1747 of 1783 tests passed, 31 skipped, 4 failed, 1 crashed). The LLD link of two tool tests, the credentials fake and the `tune` conversion were fixed afterwards and rerun on their own (`host-test-crash-ao-profiler.log`); the full step was not repeated after those fixes. Open items:

- The three `tests/flat3d.zig` cases (a flat cube against the cube with split corners) fail on Metal and pass on lavapipe. The largest differences are 25 pixels (max level 58) in the welded cube case, 800 pixels (max 118, then 54 pixels at 98) in "the flag, not the geometry, makes the welded cube flat; and a flat model adds no pipeline", and 9 pixels (max 22) in the orthographic case, of 16384. The cause is not found. The debug pictures of the four lighting variants (`artifacts/ios/metal/flat3d/dbg-split-*.png` and `dbg-flat-*.png`, side by side in `artifacts/ios/metal/sheets/flat3d-split-vs-flat.png`) look the same by eye, so the 800-pixel case is not explained by them. The per-variant diffs printed by the debug run (`flat3d-run1.log`, `flat3d-run2.log`: up to 8743 pixels, max 255) do not match what those pictures show, and that mismatch is not resolved either. Treat these as real Metal-versus-lavapipe differences until someone reads the two shaders' outputs, not as a tolerance to loosen.
- `ui-shot` cannot open its hidden raylib window from a remote terminal session and exits with `DisplayUnavailable` (`ui-shot-displayunavailable.log`), so it needs a Mac logged in at its screen.

The `gk_hw` hardware counters are Linux and Android only, so their checks skip.

**Metal check.** `host/tools/metal-check.zig` renders the scenes that cover the drawer's shader paths and saves each as a PNG, on
this machine's GPU (`zig build metal-check -- --out DIR` in `host/`, no window) and inside an iOS app (`ios-metal-sim-run`,
`ios-metal-device-run`, which write to the app's `Documents/metal`). The steps reuse the headless demos and run each twice, once
for the pictures and once with `--check`:

| Step | Covers |
|---|---|
| `sprites`, `sharp` | glow and cracks materials, pivot, tiling, UI node fill, the sharp filter |
| `world2d`, `mask` | camera fits, shapes, world text, masked UI nodes with materials |
| `text-fx`, `particles` | text effects, instanced sprite and particle layers (straight, additive, glow material) |
| `hdr`, `lighting`, `post-lights` | bloom, grade, tone mappers, HDR, 2D lights and shadows with post on and off |
| `scene3d` | PBR, shadows, fog, billboards, cards |

After the steps the iOS app presents five of the 2D post and lighting scenes on its real swapchain, ten seconds each and sized to the
swapchain, so a screenshot of the phone shows the direct path (lit frame, post off). The log lines are `METALCHECK step NAME ok|FAIL`,
`METALCHECK END n`, `METALCHECK swapchain-show NAME`, `METALCHECK swapchain NAME ok|FAIL` and `METALCHECK DONE n`. Two GPUs never
agree exactly: compare with a per-channel tolerance and expect the sharp filter's texel edges to differ on any pair of GPUs. The phone
must stay unlocked: iOS refuses the launch of a locked phone and ends GPU work in the background.

**Result on an iPhone 15 (A16, 1179 x 2556), 2026-12-05.** All ten steps pass on the device (the demos' own `--check` assertions) and
the swapchain phase presents all five scenes upright and over the whole screen. Every saved picture was looked at and compared with the
desktop frames from an RTX 3060 (Vulkan), per channel with a tolerance of 8:

| Path | Device against desktop |
|---|---|
| Materials (glow, cracks), pivot, tiling, UI nodes, masks with materials, text effects, camera fits, shapes, world text, card billboards, 2D lights | Identical within 2 of 255 |
| Particle layers (straight, additive, glow material), 3D scene (PBR, shadows, fog, ortho, UI view) | 0.02 percent of pixels or fewer differ, a few at triangle and glow edges |
| Bloom, grade and tone mappers, 2D lights with shadows | 0.5 percent of pixels differ, by 24 or less (bloom and dither), 0.06 percent for shadows |
| Sharp filter | 0.8 percent of pixels differ at texel edges, as expected on a second GPU |
| The 2D post and lighting scenes (`perf2d`) | 3 to 4 percent differ by small amounts across the ground tiles, a few pixels by more; the same picture otherwise |
| Swapchain (direct path, lights, shadows, post with lights, HDR post) | Draws correctly (phone screenshots) |

No path draws wrongly. The checks found two bugs in the harness, both fixed: the swapchain scenes used a fixed 720 x 1600 world, so on a
phone they filled only the top left corner (`perf2d.Rig.createFor` now spreads the scene over the swapchain), and the mask and text
effects checks wrote a debug picture to the working directory, which an iOS app cannot write (`demo-common.keepCheckPng` skips it).
Per-pass GPU timing is off on Metal (the log rows read `gpu timing off`), so the `perf2d` rows give CPU times only.

**UIKit calls.** `host/src/ios_bridge.m` is compiled into the iOS SDL library and holds the three UIKit calls SDL does not offer:
the keyboard height (`host.keyboard`, `Context.keyboard_inset`), the share sheet (`host.share.text`) and haptic feedback
(`host.haptics`). The example's two buttons at the top of the screen try the last two: the blue one opens the share sheet, the
orange one plays the next standard haptic effect. Started with the launch argument `--smoke`
(`xcrun devicectl device process launch --console --device UDID dev.gabkit.host --smoke`), the example runs the same calls on its own:
the four haptic effects, the keyboard on its bar and then the share sheet, and logs what the host saw (`GabKit smoke ...`).

Checked on an iPhone 15 (2026-12-05). The smoke logged keyboard inset 1227 px of 2556 (409 points at the screen's density 3) while the
keyboard was up and 0 after it closed, and a phone screenshot showed the bar just above the keyboard; the four haptic requests all
reached the worker; the share sheet opened over the game with the text. The owner confirmed by hand: four distinct haptic taps, the
sheet with the text, the bar above the keyboard with typed input, and the bar dropping back when the keyboard closes.
