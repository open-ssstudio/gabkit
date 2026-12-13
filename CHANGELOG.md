# Changelog

## 0.3.0-rc.2 (2026-12-13)

### Added

- **Clip length.** `Screen.clipLength(handle, span)` gives the length of the clip a handle plays now, and `Screen.clipLengthNamed(name, on, span)` the authored length of a clip by name. `span` is `.pass` (one pass) or `.chain` (until its `then` chain ends, infinity when the chain loops). A game no longer seeks to the end to find it.
- **Clips a game poses itself.** `clip.Options.ignore_reduced_motion` plays a clip's own motion under reduced motion, with no `reduced` variant and no jump to its end, for a clip the game drives with `seek` against its own clock. `Screen.reducedMotion()` reads the screen's switch.
- `ui-bake --stats` prints the bytes of each record array of the baked file and of each document's clips.

### Changed

- **`engine.ui` steps the screens it paints.** Its `frame` hook calls `Screen.step` by the frame time on every attached screen, before the game's `frame`, so a looping clip, a state transition or a text effect moves with no game code. `Options.step = false` at `attach` leaves a screen to a game that steps it itself; the plugin logs a warning when a screen is also stepped outside it. Stepping is on by default (owner decision GKIT-D294), and it runs before the game's `frame`, so before a game's `applyMotions` there. It does not step while history replays or holds the past. A clip the game poses by `seek` is paused and does not move. See `docs/engine.md` and `docs/migrations/0.3.0.md`.
- **Smaller baked clips.** A `.uib` v13 block record keeps only the fields its kind uses, and its values only its track's lanes: a one-lane tween takes 20 bytes instead of 72 and a step 12. resss05's blocks went from 335 KB to 83 KB, the clip records of its chest and pull screens from 399 KB to 150 KB, and its `game.uib` from 5.93 MB to 5.68 MB (`docs/formats/ui-bin.md`). Playing costs the same. v13 is in no stable release, so it stays v13 with a new schema id: screens bake again, and a blob baked by the public `v0.3.0-rc.1` fails to load with `error.SchemaMismatch` until it is baked again.
- The bake error for two tweens of one track that overlap or start together says when the earlier one ends and how to fix it.
- The ZON error for `-0` says to write `0` or `-0.0`.

### Fixed

- Under reduced motion, a clip without a `reduced` variant that `play` jumped to its end now holds there until the game stops it, even when another writer takes its values, so the handle `play` returns always works with `pause`, `seek` and `stop`.
- `docs/ui-stack.md` said a track writes nothing before its first block. It holds its first tween's start (`from`, or the captured value) from the clip's start, as Godot and Unity do, and the value from before a first step until that step. The docs now say so.
- iOS compiles again: `host/src/keyboard.zig` freed SDL's window list without the pointer cast iOS needs.
- `zig build cross` in `host/` now compiles the iOS host on every machine, without the iPhoneOS SDK, against Zig's own Darwin headers. It compiles an engine game's exported callbacks and every iOS-only entry point (keyboard, share sheet, haptics, reduced motion, notifications with `ios_optin.c`, StoreKit, Keychain and Game Center). It only compiles them: the archive is never linked, so the weak and strong pairing of `gk_ios_notifications_enabled` stays covered by `test-ios-optin`. Without the SDK, iOS was left out of `cross`, which is how the keyboard bug got into 0.3.0-rc.1 (`docs/host.md` "Compile check on Linux").

## 0.3.0-rc.1 (2026-12-12)

Release candidate for 0.3.0: the emulator and phone checks (stages 5 and 6) are deferred (owner decision GKIT-D292). What breaks, and what a game changes, is in [migrations/0.3.0.md](docs/migrations/0.3.0.md).

### Added

- **Dev tools by touch (PT2).** Three fingers held still for 0.6 seconds show and hide the dev tools, in a layout for fingers: a zoom from the screen's DPI (about 3 to 4 on a phone, 1 on a desktop), a close button in the toolbar, a wider window resize band, drag scrolling of the Console log, the World list and the Profiler call tree beside the controls' own drag scrolling, and the Console staying above the on-screen keyboard (the zoom and the keyboard only squeeze what is drawn: the saved window rectangles stay yours). `Options.touch_open` sets the gesture (`.fingers`, `.hold`, `.slop_mm`) or turns it off with null, `Options.touch_ui` (`.auto`, `.always`, `.never`) and `Options.touch_scale` pick the layout. A one-finger tap, a long press, a drag or a pinch never opens the tools, and the fingers of a completed gesture are cancelled for the game and then hidden from it until all lift. It needs no `Config.fingers` and a script with `finger` steps can run it. `Metrics.drawableDpi` and `Set.grip_band_out` and `grip_band_in` in `gk_ui_controls.window` are new. Not yet tried on a phone (`docs/devtools.md` "Dev tools by touch").
- **Reduced motion (M8).** `host.accessibility.reducedMotion()` reads the system setting at start and on resume (Android `animator_duration_scale` 0, iOS `UIAccessibilityIsReduceMotionEnabled`; desktop has none), with `setReducedMotion(?bool)` as an override on every platform, and the engine's ui plugin passes it to `Screen.setReducedMotion`. That one switch now also makes movement instant: a clip plays its `reduced` variant, or jumps to its end with its keys reported as skipped, a state transition applies at once and a bound motion jumps to its end. `docs/ui-motion-standard.md` has the rules for reduced motion (`docs/host.md` "Reduced motion", `docs/ui-stack.md` "Playing clips"). A run under agent control starts with the override off, and `gk-ctl call reduced_motion value=on` (or a script's `.call` step) turns it on. Not yet read on a phone.
- **Clip keys play cues (F5).** A clip key takes `.sound` and `.haptic` ids (baked into `.uib` v13). `Screen.takeClipCues()` returns the cues raised since the last call, and `host.ui_cues.play(&screen, context, soundFn)` plays the haptic ids through `host.haptics` and hands the sound ids to the game. Only playing raises a cue: a seek, a skip and a clip that reduced motion jumped over report their keys and raise none (`docs/ui-stack.md` "Cue keys").
- **Motion debugging** (T7). `Options.debug_name` names a motion, sequence or item, like LitMotion's `WithDebugName`. A bank keeps the names in a table beside its slots only with `Config.debug_names`, on by default in Debug builds: release builds keep no names and spend no bytes per slot and no time in `step` on them. `Motions.inspect`, `live` and `items` read every live motion (handle, name, shape, kind, parent, phase, time, loops, value). `dev.addMotions(name, &bank)` lists a bank in the dev tools: a Motions window (View > Motions) and `gk-ctl get motions`, which also name the UI node and property each motion drives (`docs/motion.md` "Debugging", `docs/devtools.md` "Motions window"). `zig build motion-demo-dev -- --devtools-shot DIR` (in `host/`) shows it.
- **Gamepads and UI focus by pad or keys (C6).** `host.pad.Pads` turns SDL gamepad events from `Event.sdl` into `connected`, `disconnected`, `button`, `stick` (radial dead zone) and `trigger` events with a stable slot per pad, and `host.pad.Navigator` makes `Controls.nav` steps from the d-pad, the left stick and the arrow keys (repeat, `swap_confirm` for the Nintendo layout), with Enter, Space and A to activate and Escape and B to go back. `Controls.nav(Nav)` moves the focus to the nearest focusable control in a direction (aligned candidates first, scrolled into view, a modal popup scopes it), `navUp`, `navigate` and `Config.arrow_focus` (arrow keys move the focus, off by default) go with it, and `gk_ui_policy.input.Nav` is the shared enum. A pointer never shows a focus, a list, tree or slider lets the focus go at its ends, and a modal popup scopes the move. `Navigator` keeps pads apart, releases a held `activate` on a disconnect or `reset()`, keeps a stick's direction on a diagonal and has `systemBack()` for pads that also send the Back key; `Pads` has `reset()` and `poll()` (a fifth pad takes a freed slot). The agent has a pad: script step `.pad` (`button`, `button_down`, `button_up`, `axis`), `--gk-record` keeps real pad input, live commands `pad_connect`, `pad_disconnect`, `pad_button`, `pad_axis` and `gk-ctl pad ...`. `zig build focus-demo` and `test-focus-agent` show and check it. No `Event` member and no `.uib` change (`docs/host.md` "Gamepads", `docs/ui-stack.md`). Not yet tried with a physical pad.
- **Scenes and prefabs.** A `*.scene.zon` file is a tree of named objects with transforms and components. Any scene can be placed in another (`.instance`) or re-dressed by a variant (`.extends`), with overrides addressed by name path (`.@"Brazier1/Glow.light.color"`). The asset bake flattens it into a `GKSC` blob (asset kind 18) and a generated module with the exported objects and the asset ids it uses. Every value is checked against its Zig type, with file, line and field in each error. Built-in components are `mesh`, `sprite`, `light` and `particles`. A game adds its own through `addAssets(.., .scene_components = b.path("src/scene_types.zig"))`. The new `gk_scene` module reads a baked scene headless and allocates nothing: objects, keys, world transforms and typed component rows. `gk-asset-bake scene validate` and `scene inspect` print JSON for agents. See `docs/scene.md`, `docs/formats/scene.md` (GKIT-22).
- **Scene runtime.** `gk_scene.instantiate` spawns a scene into the game's rows through a `Spawner` (one function per component), with no allocation, and hands each row its `(scene id, key)` origin. `gk_scene.diff(old, new, components, out)` lists what a hot reload changed by key (added, removed, moved, changed, switched). It compares object references by their target's key and lists the descendants of a moved or switched object too; `docs/scene.md` "Hot reload" shows the respawn and patch patterns. A light's colour bytes are sRGB, decoded to linear on the host. `Scene.load` lets `Reload.watchBlob` watch scenes. `host.scene.Draw` turns the built-in components into `Instance3d`, `Light3d` and card rows, sprites and particle emitters, allocating nothing per frame and resolving again by itself after a reload. `zig build scene-demo` (host) draws resss04's landmarks fixture with it. `gk-asset-bake scene outline` prints a scene's expanded objects with their paths, origins and components.
- **Scene files in the scene editor.** `scene-edit --scene FILE.scene.zon` and the `open_scene` command open a scene file: every object is shown with its meshes, and the transforms, flags and component fields of the file's own objects are editable (`set_transform`, `set_field`, `clear_field`). Each edit is written to the file with its comments kept, baked again, and undone as text. A value the bake rejects puts the old text back; a file another program changed is never overwritten. Objects an instance brings in are read-only until prefab mode (0.4.0). `--scene-baker` takes the game's baker for scenes with game components. `zon_edit.Source.initChecked(.., .zon)` edits ZON files that are not UI documents (`docs/scene-edit.md` "Scene files").
- **Shadow strength.** `Sun.shadow_strength` and `Light3d.shadow_strength` (0 to 1, default 1) lighten the sun's and a shadowed light's shadow toward the lit pixel, so a game no longer has to raise the ambient light to fake it. The default renders the same pixels as before. `crowd-demo --night --shadow-strength S` shows it (`docs/3d.md` "Shadow strength").
- **A `scramble` rich-text effect** (`gk_ui_fx.text.Scramble`, `<fx=scramble>`, part of `Set`). The span draws other glyphs of itself and settles left to right at a seeded, frame-rate independent rate. Right-to-left and mark-heavy text and reduced motion show the final text. `GlyphXform` gained `from` (draw another glyph quad's image in this slot) and a read-only `kind` for effects that need them. `text-fx-demo` has a scramble row (`docs/ui-stack.md` "Text effects").
- **Android performance hint session (ADPF).** The host reports each frame's CPU work (without swapchain, present and fence waits) to the system against the frame cap's period, so the system sets CPU clocks to fit. On by default, a no-op on desktop, iOS and Android below API 33; `Config.power.performance_hints = false` or `host.power.hint.setEnabled(false)` turns it off, and `Config.power.hint_power_efficiency` opts into efficiency cores on API 35. `gk-ctl get power` has a `hint` object. Not yet run on a phone (`docs/host.md` "Performance hint session").
- UI clips (format and bake). A `.ui.zon` document can declare `.events`, `.curves` and `.clips`: named animations of its nodes with marks, pivots, tracks of tween, ring, shake and wobble blocks on paint targets (`offset`, `scale`, `squash`, `rotation`, `tint` and their axes) and property targets (`alpha`, `visible`, `fill_amount`, `tile_offset`, `w`, `h`), `uses` of other clips with `stagger`, event keys that can burst a particle node, `then` and `reduced`. The baker checks every rule with a message naming the clip, track and block, resolves marks, expands uses and writes flat records into `.uib` v13; `uib.Document.clips` returns them. Generated bindings gain `Clip` and `Event` enums per document. `Screen.play` plays them, below (`docs/ui-stack.md` "Clips").
- `flip_x` and `flip_y` on a sprite, nine-slice or tiled sprite node mirror its texture, as node fields and as properties for overrides, exposures and state patches. The emitter writes a negative source extent, which both renderers draw (`docs/ui-stack.md` "Flip").
- **UI clips play.** `Screen.play(Clip.open, .{})` plays a baked clip and returns a handle for `pause`, `unpause`, `seek`, `setSpeed`, `reverse`, `skip`, `stop(restore)`, `clipTime` and `clipStatus`; `pollClipEvent` reports keys and ends after `step`, and a component's bindings get `Nodes.play` for one instance or item. A clip's pose is a pure function of its time (seek and step agree, shakes repeat), each track keeps a cursor, writes a node only when its value changed, and nothing allocates after the screen is created (`reserveClips` sizes the table, 16 clips and 32 events by default). The writer started last owns the values it keys, against state transitions, bound motions and other clips. A key's particle burst plays through `gk_ui_fx.Fx.step`. 256 clips of four tracks each cost 21.0 us and 415k user instructions per frame (`zig build bench -- --clips`; `docs/ui-stack.md` "Playing clips").
- **A state transition can play a clip.** `.transitions = .{ .look = .{ .states = .{ .shown = .{ .clip = "drop" } } } }` applies the state at once and plays the clip over it; the bake refuses a clip with a duration, delay or ease, or one the document does not have. The UI editor's States tab picks the clip in the transition grid. `TransitionStep.clips` says whether a clip still plays.
- **A timeline dock in the UI editor** (M7). The bottom panel's Timeline tab shows a clip of the open document as bars on a time ruler, one row per track, a grouped bar per `uses` entry (a click opens that clip) and a row of event keys. Drag a bar to move it, its edges to trim it, with snapping to the playhead, marks, the clip's ends and other bars (Alt drags free); Shift-click and box selection; drag a mark to move what sits on it; Split (Ctrl+K), Copy and Paste at the playhead (Ctrl+C, Ctrl+V), Delete. A grid edits the selected block's fields and its ease from a picker of small curves. Play, pause, loop and speed preview the clip on the canvas, and a scrub on the ruler seeks it with events off. Rec turns inspector edits and canvas drags into keys at the playhead (a new tween, a cut of the one under it, or its `from` or `to`), and the inspector marks the rows a clip drives. Every edit is one undo step written to the `.ui.zon`. Playing allocates nothing per frame (`docs/ui-stack.md` §7 item 6).
- **`Prop.driven`** in `gk_ui_controls.props`: a row whose value something else animates sets its template's `row_driven` state, apart from `overridden`.
- **`ui.builtinClipLibrary(name)`** returns the source of a clip library GabKit ships (`"GkMotion"`).
- **Timeline controls** in `gk_ui_controls.timeline`: `TimeRuler` (ticks, labels, marks as flags, a playhead), `TrackList` and `KeyRows` (bars drawn as rectangles with `setRects`, hit tests with trim edges, snap and box overlays), with `Ruler`, `dragBar`, `snapDelta` and `easeCurve`.
- **Clip edits in `zon_edit`**: `setClipTime` (with `ClipDur`: keep, step or seconds), `setClipBlockField`, `replaceClipBlock`, `insertClipBlock`, `addClipTrack`, `removeClipItem`, `setClipMark` and `setClipField` patch a document's `.clips` in place, keeping comments, and `zon.writeClip` writes a block, a clip time or a value in its source spelling.
- **`Screen.stateClip(category)`** returns the clip a state transition of the root played, so a tool can scrub it. The UI editor's States scrub now plays a transition's clip over its length, and a previewed state shows the clip's end.
- **Clips for agents and the shot gate (M9).** `ui-shot --clip NAME --at SECONDS` poses a clip (`NAME@SECONDS` still works), and `ui-shot --clip NAME --frames N` writes one contact sheet of `N` evenly spaced frames with their times. `gk-ctl ui clip list|play|seek` drives and lists the clips of the registered screens, backed by a `clip` script step and live command, and `Screen.clipHandle`, `clipDocument` and `hasClip`. `host.clipShotScenes` makes a clip a set of approved stills (`docs/shot-gate.md` "Clips as stills").
- **A motion clip library (M10).** `ui/src/lib/GkMotion.ui.zon` writes the beats of `docs/ui-motion-standard.md` as clips: `pop_in`, `slide_in`, `press`, `release`, `cta`, `cta_pulse` and `fold_away`. A clip of a screen uses one by its qualified name: `.uses = .{.{ .clip = "GkMotion/pop_in", .on = "Panel" }}`. The baker copies the clip's tracks onto the node, so `.uib` stays version 13. The library is built into the baker, so `addUiBake`, UI hot reload and the editor have it with nothing to copy, and it adds no screen or `Clip` name to a game. A project document named `GkMotion` wins, so a game can fork it. A library clip with keys is refused, and a clip name can no longer contain a `/` (`docs/ui-stack.md` "Clips", Uses). A use also refuses a clip that has `then` or loops, because a use drops `then` and cannot repeat: `cta` has no `then`, `cta_pulse` is one non-looping 2.4 s cycle, and a game chains them with its own looping clip that uses `GkMotion/cta_pulse` (`docs/ui-motion-standard.md` "Using it"). `release` starts from the current pose and rings visibly on both scale and squash.
- **Materials in the screen format.** A document's `.materials` names presets of a built-in or custom shader with values, a sprite node takes one by name (`.material = "shine"`) or with values of its own (`.{ "shine", .{ .width = 0.25 } }`), and a clip animates any float or vector parameter (`.@"material.tint"`). The bake checks every value against the shader's parameter layout: `shaders.sh --material` writes `NAME.layout.zon` from SPIR-V reflection (`docs/formats/material-layout.md`), the built-ins have hand-written layouts (`gk_ui.material_layout`), and `UiBakeOptions.material_layouts` / `ui-bake --material-layout` take the files. `addMaterialShader` generates `Params` and `layout_hash`, and `host.materialLayout(module)` gives its layout file. Each node keeps its own copy of the 64-byte block, so changing one node's value never changes another's, and nodes with the same bytes still batch. `Tree.setMaterialParam` writes a value from code, `gk_ui.node_material.writeTrack` is the clip player's write, and `gpu.UiMaterials` turns a paint's `CommandList.material_table` into the drawer's materials, refusing a shader whose layout hash differs from the baked one. UI hot reload takes the layout files (`reload.Options.material_layouts`), the UI editor takes `--material-layout` and lists a node's material parameters, and `zig build material-bench` in `host` measures the per-frame cost (`docs/ui-stack.md` "Materials", `docs/host.md` "Materials on UI nodes"). A frame with more than 255 distinct UI materials draws the rest with the plain sprite shader instead of failing. `gpu.UiMaterials.initPlain` draws a preset whose shader is missing as the plain sprite (the UI editor draws documents with materials this way), and a live shader reload carries the new layout hash, so screens baked against the old block draw plain until they are baked again. `material_layout.read` is the one checked reader of a layout file (bake tool, hot reload, which watches the files, and the editor), `material_layout.BuiltinParams("glow")` gives a built-in's offsets, and `setMaterialParam` takes `f32`, `i32`, `u32` or 2 to 4 of one. A node's block lives in `Tree.material_blocks`, so `tree.Node` is 64 bytes smaller. The clip player plays `.material` tracks: it captures and restores the node's own parameter, and ownership is per parameter, so two clips on different parameters of one node play together and a second clip on the same one takes it over.
- **Materials on more node kinds (M6).** A nine-slice, a tiled or filled sprite and a text node take a material like a sprite does. The shader sees the whole node as one surface: `region` is the node's rectangle for every cell, tile, fill piece and glyph, so a sheen crosses a button or a line of text once. Text draws with two new variants of each material shader (`-DMATERIAL_GLYPH`), where `materialSource()` is the drawn glyph. The material ABI is unchanged. `host/shaders/custom/sheen.frag` (`host.shaders.sheen`) is an example, and `mask-demo -- --material-kinds DIR` renders it on every kind (`docs/ui-stack.md` "Materials", `docs/host.md` "Materials on UI nodes").
- **Squash on the parent's axes (F3).** `PaintTransform.parent_axes = true` stretches a turned node's paint scale along its parent's horizontal and vertical instead of its own tilted axes, so a tilted card that lands squashes flat and the turn and stretch together shear it. A `.scale` motion bound with `bindMotion`, a clip's scale and squash tracks and direct writes all follow it; `setPaintChannels` takes it with `PaintChannels.parent_axes`, and a clip keys it with a `parent_axes` step track. Hit testing, masks and material regions follow the full affine. `.uib` stays v13, re-pinned for the new clip target (`docs/ui-stack.md` "Squash on the parent's axes").
- **`bindMotion` drives a material parameter.** `.material_param = .{ .offset = ..., .lanes = ... }` binds a `gk_motion` motion to 1 to 4 float lanes of a node's material. Per parameter, the writer started last wins, against clips and `setMaterialParam` (`docs/ui-stack.md` "Materials").
- **Bookmarks in the dev tools.** A toolbar button opens a window that lists the named states on disk (the `gk-ctl history save` files and the play-test marks), saves the run as a new one, jumps to one in place and deletes one. A jump restores the file's World and starts the history again from it, at the saved moment (a bookmark records the tick and the position in the log, so one saved live comes back live), with no restart. A file written by another build's World layout says so and does not load, and a refused jump changes nothing. The console has `bookmark save|jump|delete|list` and `gk-ctl` has `bookmark` (action `playtest.bookmark`). New `gk_world.snapshot.peek` reads the builds and layout signature from the start of an image, and `snapshot.Info` has the layout signature (`type_text`). `gk-ctl history save NAME` deletes an older `NAME.bookmark.json`. The mark's `mark.json` has an `offset` field, and a repro whose first image is not at its header's cursor is refused. `docs/devtools.md` "Bookmarks".
- **A better console prompt.** The console ranks command names, tunable paths, enum values and the arguments of game commands by a fuzzy, case-insensitive match and lists them above the prompt. Tab takes the choice and Up and Down move it while you type. A game command's enum and bool arguments complete too (`Arg.choices`), and the usage of the command shows on top of the list. A line that fails with an unknown command, path or value logs `Did you mean: ...` with the nearest known word put in place. `Dev.commands.hints` and `didYouMean` do the matching with fixed buffers (`docs/devtools.md` "Console completion").
- **Play-test mark.** F8, the console command `mark NOTE`, `gk-ctl mark NOTE` and `Dev.mark` save a note, a screenshot, the rewind history as a repro file and the changed tunables into one folder, `artifacts/playtest/<time>-<note>/` (`docs/devtools.md` "Play-test mark"). The new action is `playtest.mark`. `console.Command.passive` marks a command that writes no game state, so the touch hooks do not run for it.
- **A play-test recipe.** `docs/devtools.md` "Cheats for play-testing" and the `gabkit` skill (rule 12, recipe 19) say which cheats and tunables a game registers with each mechanic, with code that the engine tests compile, run with the rewind history on, and replay. A cheat writes the World in its command, so the history cuts and a replay or a mark's state keeps it.
- **Font sets: swap fonts at run time.** `gk_ui_text.Engine.addFontSet` registers a named set of per-style font changes and global fallbacks (also as `.font_sets` in a style catalog), and `useFontSet(name)` makes it current, or `null` the registered fonts. Styles keep their ids, so screens are not recreated. The switch drops coverage results of changed styles and the shaped words and glyphs of fonts no style names any more, keeps the rest, and allocates only during the switch. `ui.Screen.useFontSet(&engine, name)` switches and refreshes the screen's text. `ui-shot` takes `--font-sets FILE --use-font-set NAME` and writes a second picture after the switch (docs/text.md "Font sets").
- **Plural forms in `gk_loc`** (F1). A key can have a form per CLDR plural category (`zero`, `one`, `two`, `few`, `many`, `other`). In the Lokate sheet a plural key is rows named `key#one`, `key#other` and so on. The baker knows the CLDR cardinal rules of every language by its code (`"plural"` in a `languages.json` locale picks another language's), checks that each language has the rows it needs, and writes them into a locale blob version 2. `Catalog.format` and `textArgs` pick the form their count argument selects, with no allocation. New: `Catalog.pluralText`, `category`, `isPlural`, `countArg`, `pluralMarkup`, `pluralPlain`, `pluralRules` and the `gk_loc.plural` module. In `dynamic.json` a param can say `"plural": true`. The generated `text_args` of a plural key returns the form, which `NodeHandle.setTextArgsForm` passes on so rich text shows it, and `LocBridge` keeps one wire per form. See `docs/loc.md` "Plurals" and `docs/formats/loc.md`.
- `host.locale`: `preferred()` reads the device's languages (SDL's `SDL_GetPreferredLocales`, on Android and iOS too) and `Preferred.pick(codes)` maps them to a game's language codes, so the first launch can pick the player's language. `gk-ctl get locale` prints the list. `docs/loc.md` "Choosing the first language" shows the mapping to a `Catalog`'s locales. Tested on the desktop only.
- `addUiBake` takes `.rich_names`, the `names.zon` of `ui-bake --rich-names`, so a game can bake `<icon=name/>` texts without calling the tool itself. The `ui/tests/consumer` fixture bakes an icon through it.
- `gk_clock` (`gabkit.clock`), a calendar clock for daily resets and offline rewards: `Calendar` (plain data, keep it in the World) turns
  the host's `Sample`s into a trusted `now`, the local day, the offline seconds since the last sample and a verdict that says when the
  device clock was set back or forward, using the boot clock and a boot id. Day math: `dayOf`, `weekday`, `weekOf`, `civil`. The host
  reads the clocks with `host.device_clock` and delivers `Event.clock` when the game sets `Config.clock`, so a replay records the
  wall clock as input. A driven run gets a fixed sample ([clock.md](docs/clock.md)).
- `Store.setAside(slot, source, why)` sets a slot's file or its `.bak` aside as `.newer-<n>` or `.older-<n>` without reading it. `host.app.Context.driven()` is the one test for a
  run that is not the player's (script, recording, given seed), as `engine.saves` and the engine's seed rule already used it; `engine.settings` and
  `Config.clock` follow it.
- `gk_save.Settings(Module)` and `engine.settings.load` and `save`: a typed, versioned device settings file (`device/<id>.json`)
  outside the World save, with migrations, atomic writes and defaults on a missing or damaged file
  ([device-settings.md](docs/device-settings.md), [formats/save.md](docs/formats/save.md) "Device settings").
- `gk_motion` playback control on a root motion or sequence: `pause`, `unpause`, `isPaused`, `seek`, `setSpeed` (a negative speed plays backwards and completes at time zero, with no `loop` events on the way) and `speed`, plus the readings `time`, `duration`, `totalDuration` and `completedLoops`. A plain tween that is paused or given a speed moves to the general pool, so the packed plain tweens keep their size and speed (`docs/motion.md` "Playback control").
- `gk_motion` loops: `LoopType.flip` (odd loops show `1 - ease(t)`) and `Options.delay_every_loop` (the delay before every loop). The loop arithmetic is public as `motions.passOf`, a pure function of time, for other timelines to loop the same way.
- `Motions.appendInterval` adds an empty gap at the end of a sequence, and a sequence item may now loop endlessly.
- `gk_motion` value kinds: `Quat` rotations (shorter way round, read normalised), `f64` and `i64` in double precision, and any extern struct of one to four `f32` in `Spec.tween`.
- `Options.on_complete`, `on_loop` and `on_cancel` callbacks. They run at the end of `step`, after every motion has advanced, in event order; those of a `complete`, `cancel` or `seek` between steps run at the start of the next `step`, while the motion still reads its end value. Polled events stay as they were. `Config.callback_capacity` sizes the table (16 by default, at most 255); a motion with callbacks takes a general slot, which finds its entry in one look-up.
- `gk.motion.Group(n)`: a fixed list of handles an owner keeps, with `cancelAll`, `completeAll` and `isActive`, at no cost per motion (`docs/parts.md` has the entity note).
- `Spec.ring` and `Options.decay`: the UI motion standard's ring, `strength * sin(2 pi f t) * e^(-t / decay)`, bit for bit `gk_motion.wobble`. A punch keeps its shape; before, games that wanted the standard's ring wrote their own formula, and `docs/ui-motion-standard.md` now says which to use.

### Changed

- `Event.finger.captured` is also true for a finger that lands on the dev tools while another contact is the UI pointer, so a touch on the panel never looks free to the game.
- The bake and the `.uib` reader accept a material on a nine-slice, a tiled or filled sprite and a text node; the format stays v13. A fill or tile set from code draws with the material instead of plain.
- `shaders.sh --material` writes eight variants instead of six. `motion_bind.Target` gains `material_param` ([migrations/0.3.0.md](docs/migrations/0.3.0.md)).
- `.uib` v13 also carries materials: presets, node blocks and material clip tracks (`Track.param`).
- `draw.Quad.material` indexes the paint's `CommandList.material_table`; `ui.schema.ClipTarget` gains `material` and `ui.schema.ClipValue` gains `numbers` ([migrations/0.3.0.md](docs/migrations/0.3.0.md)).
- The dev tools make room for two more game windows, the Bookmarks and Motions windows: `game_window.window_slots` is 10 and a game still has `max_windows` (8).
- `Camera2d.punching` is now `punch_spring`.
- A transform that moves from `px`/`py` to `pivot` now turns about that point too, not about the node's authored pivot. In the battle-result demo the hero sways about its feet instead of its top left corner, so it sits about 10 to 17 px differently while it sways.
- A locale blob without plural keys is unchanged: still version 1, the same bytes. A blob with them is version 2, which a reader from before this release refuses.
- A key ending in `#zero`, `#one`, `#two`, `#few`, `#many` or `#other` is now a plural key. See `docs/migrations/0.3.0.md`.
- In a dev build the dev tools take F8 for the play-test mark. A game that uses F8 sets `.mark_key = null` or another key in `dev.init(gpa, .{ ... })` ([migrations/0.3.0.md](docs/migrations/0.3.0.md)).
- `host.app.Event` has a new member `clock`: a `switch` on it with no `else` prong needs a case ([migrations/0.3.0.md](docs/migrations/0.3.0.md)).
- A `Motions` general slot costs 103 bytes instead of 97 (pause, speed, the timing flags and the callback entry). Plain tweens are unchanged at about 180 bytes.
- `Motions.step` on the general path (sequences, punches, shakes, curve tweens) costs 226.1 user instructions per motion instead of 212.6 (260.4 instead of 244.8 with a read), 13.0 ns instead of 12.7 with 64,000 motions on the development machine (`zig build motion-bench`, under the bench lock). The pause, speed and loop features first cost 238.1; a root or item that is not paused, sped up, flipped, delayed on every loop or an endless sequence now takes a step without those checks, which won back about half. Plain tweens are unchanged: 20.5 instructions (46.5 with a read), 1.0 ns. A bank of half of each goes from 142.2 to 150.4 instructions per slot.
- `.uib` v13 carries clips and flip. A project that uses neither keeps its v12 bytes (`docs/formats/ui-bin.md`).
- A UI hot reload keeps motions bound with `bindMotion` running: each moves to the node with the same path in the new tree, and only those whose node is gone (or that drive a runtime item) are released. Before, every bound motion was completed or cancelled on a reload. Every clip stops with its values restored before the carry-over; clips on the screen root and on component instances then play on at the same time and under the same handle, on the node with the same path, and clips on runtime items or on nodes the edit removed are dropped and counted in `Report.dropped` ([migrations/0.3.0.md](docs/migrations/0.3.0.md)).
- `gk_ui` imports `gk_dmath` and `gk_rng`. A build that creates the `gk_ui` module by hand instead of taking `dependency.module("gk_ui")` adds both ([migrations/0.3.0.md](docs/migrations/0.3.0.md)).
- `ui.schema.Transition` gains `clip`, which a state transition uses to play a clip.
- `ui.schema.Property` gains `flip_x` and `flip_y`, which breaks an exhaustive `switch` over it ([migrations/0.3.0.md](docs/migrations/0.3.0.md)).
- `gk_assets.Kind` has a new member, `scene` (18). A `switch` over it with no `else` needs a `.scene` branch ([migrations/0.3.0.md](docs/migrations/0.3.0.md)).
- The Vulkan pipeline cache is now also saved once it is warm: after 120 frames with no new pipeline, a worker thread writes `pipeline-cache.bin` (temporary file, then rename), so an app killed in the foreground keeps what it compiled. Before, only background and quit wrote it. The frame thread pays one atomic load per frame and nothing else. The log line reads `saved N bytes in T ms`. The patched SDL gains `GK_GetVulkanPipelinesCreated`; `docs/host.md` "Pipeline cache" has the rule and the prior art.

### Removed

- `Tree.setMaterial` and `engine.ui` `Options.materials`: a screen names its materials, and the host builds the table ([migrations/0.3.0.md](docs/migrations/0.3.0.md)).
- `PaintTransform.px` and `py`. `pivot` is the only paint pivot: scale and turn both happen about it. When it is null, scale is about the centre of the node as before ([migrations/0.3.0.md](docs/migrations/0.3.0.md)).
- Names deprecated in 0.2.1 and 0.2.2: `host.connectivity.Connectivity` (use `Tracker`), `ui.schema.Fill.Mode` (use `Fill.Shape`), `host.devtools.windows.max_total` and `max_file_bytes` (use `max_windows` and `max_write_bytes`), `ui.draw.Quad.repeat` (use `tiled`; `ui.emit` no longer sets `repeat`) and `host.surface.setScale` (use `host.app.setSurfaceScale`).

### Fixed

- UI editor timeline: a key recorded within 5 ms of a tween's start or end sets that end's value. It used to add a tween over the existing one, which the bake refuses. A flag keyed there becomes a step at that end.
- UI editor: with Rec off, a canvas resize of a node whose width or height a clip drives starts from the authored size, not the size the clip shows at the playhead.
- combat-bench: the relay p95 sat at its limit because the scheduler moved some passes to an efficiency core of the bench machine's hybrid CPU, where a frame takes about 1.5 times as long. The bench now pins itself to the cores with the highest top clock on Linux; the relay p95 stays between 0.120 and 0.139 ms against its 0.148 ms limit, where it swung from 0.116 to 0.175 ms before (GKIT-92).
- The live-control socket tests no longer fail when the machine is busy. They waited a fixed number of frames for a request to reach the game, and on a loaded machine the loopback can deliver it later. They now wait for what each step needs: the request arrived, the old connection was seen to close, a reply can be read. The threaded audio clip-swap test no longer retries a replacement with frames that a full command ring had already freed, and the pan test waits on a deadline instead of a spin count (GKIT-29, GKIT-31).
- The warning that a frame has more UI materials than its table holds is logged once, and again only after a frame that fit, instead of every frame.
- `engine.ui` paints its screens after the game's `draw`, and only on a frame that presents. A frame whose `draw` called `Frame.skipPresent` now does no layout and no paint for the attached screens (before, it did all of it and threw it away). A screen the game's `draw` changes shows in the same frame, and a screen the game pushes into `f.screens` still lands over the ui plugin's. A game's `draw` no longer sees the painted layers in `f.screens` ([migrations/0.3.0.md](docs/migrations/0.3.0.md)).
- iOS: an app links without referencing `host.notifications`. The bridge no longer holds a weak reference to `gk_ios_notifications_enabled`, which Zig's Mach-O linker reports as undefined. It now reads a weak default of 0 (`host/src/ios_optin.c`) that a game's `host.notifications` replaces with 1, so a game no longer needs `_ = host.notifications` in a `comptime` block. New step `zig build test-ios-optin` links both cases on Linux. The iOS fix is unverified on a Mac (GKIT-D226).
- devrun `fx2d` variant `text only` drew nothing, because its labels came from blocks, crits and the reward flight, all off. `fx2d.Options.labels` draws the block numbers on their own, `fx2d.set labels=N` sets it live, and the `docs/host.md` row is marked as waiting for a phone run (GKIT-117).

## 0.2.2 (2026-12-09)

Nothing breaks at compile time, but a `Motions` bank that runs many sequences, punches or shakes may need `general_capacity` (see Changed). Two names are deprecated and stay until 0.3.0, listed in [migrations/0.2.2.md](docs/migrations/0.2.2.md).

### Changed

- `gk-ctl profile uncap-on` and `gpu-sync-on` now work on the phone in a profiler build: the swapchain presents with MAILBOX and the display rate request is cleared while measuring, which keeps the Mali clock up and stops GPU times reading slow. On the test phone the light `fx2d-live` scene went from a GPU `busy` of 0.36 to 0.99, and its GPU frame read 5.5 ms instead of 6.0 (some other OEM compositors may still pace MAILBOX). `get gpu` reports the GPU's devfreq clock when the phone lets an app read it, and says why when it does not. iOS and macOS keep their present mode (`docs/dev-loop.md` "Measuring GPU time").
- iOS is experimental. The iOS host still compiles in every release, but a release no longer waits for an iPhone run; features added since the last iPhone check are named as unverified in `docs/host.md` "iOS" (GKIT-D226).
- **Sequences and general motions share a smaller pool.** `gk_motion.Motions` keeps the fields only sequences, items, punches, shakes, curve tweens and zero-length tweens need in a second pool, so a plain tween costs less memory. `Config.general_capacity` sizes it: by default a quarter of `capacity`, rounded up, and a larger value counts as `capacity`. When the pool is full, starting one of those returns `error.CapacityExceeded` even if `capacity` has room, and plain tweens still start. A bank that runs more sequences, punches or shakes than a quarter of its slots needs `.general_capacity = capacity` (or less) in its `Config`. `generalCapacity()` and `generalUsed()` report the pool (GKIT-118.4).
- `host.power` now asks Android for the thermal headroom once at start and then once per 10 s, as Android's thermal guide says, instead of every 2 s (a 1.1 s gate on a 1 s sampler). On the test phone every ask returned NaN, the first included, which by the guide means the device does not report headroom, and that did not change at the new pace (7 asks in about 65 s, all NaN): `get power` shows `headroom_asks` and `headroom_nan` to tell. The headroom value can now be 10 s old or more (`docs/host.md` "Device power and thermal").

### Fixed

- `GK_REQUIRE_SOFTWARE_GPU` and the `VK_DRIVER_FILES`/`VK_ICD_FILENAMES` check read the process environment with libc's `getenv`. `SDL_getenv` reads a copy SDL makes at its first call, so a variable set with plain `setenv` afterwards was invisible to both. Windows keeps `SDL_getenv`, because the C runtime's copy does not follow `SetEnvironmentVariable` (GKIT-30).

### Deprecated

Removed in 0.3.0. The old names work as before. See [migrations/0.2.2.md](docs/migrations/0.2.2.md).

- `ui.draw.Quad.repeat`: use `Quad.tiled`. A quad is tiled if either is set; read it with `Quad.isTiled()`.
- `host.surface.setScale`: use `host.app.setSurfaceScale`.

### Performance

- `gk_motion` `Motions.step` is up to six times as fast for plain tweens (GKIT-118.1, GKIT-118.3). The bank is now a structure of arrays, running plain tweens are packed together and stepped several at a time with vector arithmetic, and `step` visits only the slots that need it. Values, events and their order are bit for bit what they were in 0.2.1. With 64,000 linear f32 tweens on the development machine (i5-13600KF, `zig build motion-bench`), `step` takes 1.0 ns per tween instead of 6.3, and `step` plus `get` 1.9 ns instead of 10.0 (169 user instructions per tween down to 21). With 1,000 tweens in a 64,000-slot bank, `step` takes 1.0 ns per tween instead of 91. Sequences, shakes, punches and curve tweens step in 12.2 ns instead of 12.5, and 13.0 ns instead of 15.7 with a read. A bank mixing both kinds steps in 9.0 ns per slot instead of 9.6. A plain tween takes about 180 bytes instead of 212 (175 bytes of columns plus the free list and bit sets; sizes counted at the allocator, per tween), and a general slot adds 97 more; a bank with the default general pool holds about 204 bytes per slot. `gk_numeric.dmath` gains `sinV`, `cosV` and `exp2V`, and `gk_motion` gains `evaluateVec`: vector forms that give the same bits as the scalar functions in every lane. New steps `test-motion-golden-fast` and `test-dmath-fast` run the golden and dmath tests in ReleaseFast.

## 0.2.1 (2026-12-07)

Opt-in features, two phone performance wins and a few quality-of-life changes. Nothing breaks: a 0.2.0 game compiles and draws as before. Five names are deprecated and stay until 0.3.0, shot paths must now be relative, and the first bake after the upgrade rebakes every mesh once. All of it is in [migrations/0.2.1.md](docs/migrations/0.2.1.md). The iOS notifications bridge has not been run on a device. GKMS v4 is written only when a mesh has a shadow caster list, so a project that does not use `shadow_ratio` keeps its meshes byte for byte.

### Added

- 2D effects. `gpu.Beam`, `gpu.Bolt`, `gpu.AimLine` and `gpu.Polyline` fill a caller's slice with `gpu.Shape` values: a glowing beam with running pulses, a lightning bolt that is the same for the same seed and time, a dashed aim line, and polylines with round, miter or no joins, width taper and colour change. They add no `gpu.World` variant and allocate nothing (GKIT-116.3). Particles gain velocity-stretched particles (`renderer.stretch`), separate width and height over life (`size_y`, `over_lifetime.size_x` and `size_y`), art-free shapes (`texture.builtin`: glow, disc, ring, pill, comet; `host.particles.shapes`), `System.time_scale` and a seeded stateless mode (`particles.stateless.emit`). `Instance` gains `scale_y`, `builtin` and `stroke` (GKIT-116.6).
- 3D. `Instance3d` and `VatInstance3d` take an optional `outline` (colour and width in pixels, one inverted-hull draw) and `silhouette` (a flat colour where the model is hidden behind geometry), for static, skinned and VAT models. The low preset keeps only the silhouette (`Drawer.prepareOutline`, GKIT-116.10). Blob shadows: `Scene3d.blob_shadows`, `Instance3d.blob`, `VatInstance3d.blob`, `Billboard3d.blob` and `Scene3d.crowd_blobs` draw soft ground ellipses in one draw, after the opaque hooks and with fog. `Preset.shadowsAndBlobs` gives a crowd blobs at low, where there are no shadow maps (GKIT-116.18).
- Motion. `gk_motion.RewardFlight`: icons hop and fly along an arc to a counter with an exact integer count-up, a ring on each arrival and reduced-motion modes. With it come `motion.arc.point`, `motion.countUp`, `motion.count.fraction` and `NodeHandle.placeFlightIcon` (GKIT-116.7).
- Audio. Sound priorities: `ClipOptions.priority`, `audio.PlayOptions.priority` and `cues.CueOptions.priority` (0 is the most important, 255 the least, 128 by default). When a copy limit or the voice pool is full, the least important voice fades out and a less important new play is skipped. Without priorities nothing changes (GKIT-116.2). `Mixer.crossfadeAt` switches music at the next beat, bar or end of the playing piece, on the exact sample, and `StreamOptions.beat` takes the tempo (GKIT-116.8).
- Mobile. `host.notifications`: local notifications with the permission asked when the game chooses, `schedule`, `cancel`, channels, `launchedFrom` and tapped events, on Android through `Glue.notifications` and the optional `Glue.notifications_boot`. The iOS bridge is opt in and unverified: it was written without a Mac and has not run on a device. `host.openUrl` opens an http or https link in the browser (GKIT-116.12).
- Engine. The game's optional `restored` hook runs after a World image is put back and when the rewind history goes live, and `touch.Pad.restored(viewport)` releases stale fingers and takes the current viewport. This fixes touch controls that stuck after a live restart or Play in history (GKIT-116.4).
- Dev loop and tools. The `engine.gallery` dev plugin: game-owned scenes on a clock you can pause, scrub and step, with `gk-ctl gallery list|scene|time|step|pause|resume|show|shot|shots`, per-scene stills for the shot gate (`host.galleryShotScenes`, named gates through `ShotGateOptions.name`), `Agent.requestShot` and the `gallery-demo` with `check-shots-gallery` (GKIT-116.13). `gk-ctl profile uncap-on|uncap-off` and `gpu-sync-on` present uncapped while measuring (`Config.uncap_when_measuring`, `noteGamePresent`), and `gk-ctl get gpu` reports the present mode and the NVIDIA clock. GPU pass times no longer read 5 to 8 times too high on a downclocked desktop GPU (GKIT-116.1, GKIT-99). `host.exit_info` reads why the last run ended on Android 11 and newer, and `gk-ctl get exit` shows it (GKIT-116.21). `devrun fx2d` and `fx2d-live` are a 2D effects worst case for the phone (`docs/host.md` "2D effects on a phone", GKIT-116.19). GitHub Actions runs `test-all` and `cross` on `release-*` pushes and `v*` tags, and `test-package` on tags and by hand (`docs/ci.md`, GKIT-98).
- Assets. The mesh setting `shadow_ratio` bakes a simplified shadow caster list. It is GKMS version 4 and is written only when a mesh has such a list, and `Shadows.simple_casters` draws it in the shadow views (forced on at preset medium, GKIT-116.14).

### Changed

- **Shot paths must be relative with no `..`.** A script `shot` step, the live `shot` command and `Agent.requestShot` refuse an absolute path or one with a `..` component, so a shot always lands under `--gk-out` (or the working directory).
- **`Config.exit_info` is on by default.** On Android 11 and newer the host makes one binder call at start (about 4 ms) and logs why the last run ended. Set `.exit_info = false` to skip it.
- **The first bake after the upgrade rebakes every mesh once.** `shadow_ratio` is part of the baker's cache key. The output is unchanged for a mesh without it.
- **Low and medium draw wet surfaces cheaply.** `Wet3d.quality` (`.full`, `.cheap`) is set through `Preset.wet`: low and medium show darker, glossier surfaces with no puddles, ripples or rain map. High is unchanged byte for byte. GabKit now owns the rain code (`AGENTS.md`, GKIT-116.17).

### Fixed

- Touch controls stuck after a live restart or Play in history (GKIT-116.4, GKIT-68.1).
- The outline sprite material no longer samples its ring under opaque pixels (GKIT-116.19).
- Gallery shots stay under `--gk-out`, and a failed scene or an uncaptured shot no longer stalls a run (GKIT-116.13).

### Deprecated

Removed in 0.3.0. The old names work as before. See [migrations/0.2.1.md](docs/migrations/0.2.1.md).

- `host.connectivity.Connectivity`: use `Tracker`.
- `ui.schema.Fill.Mode`: use `Fill.Shape`.
- `lights3d.assign`: use `assignLights` with `AssignOptions`.
- `devtools.windows.max_total` and `max_file_bytes`: use `max_windows` and `max_write_bytes`.

### Performance

Measured on a Mali-G57 phone at 720x1600 unless noted.

- Low and medium wet surfaces cost 0.2 ms instead of 6.6 ms (GKIT-116.17).
- The outline sprite material takes about 1.5 ms less GPU for 63 outlined blocks (GKIT-116.19).
- The shadow pass of the crowd on an RTX 3060 went from 1.32 to 0.32 ms with a simplified shadow caster list (GKIT-116.14).
- Measured and not changed: the Mali gloss bug did not reproduce (GKIT-116.21).

## 0.2.0 (2026-12-06)

A large release with four angles: features (2D drawing, UI, audio, mobile, tools), performance, quality of life and bug fixes. Almost everything is opt-in. Five changes can stop code from compiling (`gpu.World` and `DistanceFogMetric` gain a value, some `ui` enums and structs grow, some error sets widen, and `Material.custom` refuses an anonymous parameter literal), and a few change a look (crowded light cells, lit 2D frames with post off, impostor emission). They are listed with before and after code in [migrations/0.2.0.md](docs/migrations/0.2.0.md). Format versions: UI blob v12 (only a screen that uses the new node fields), save envelope v2 (only with signing on), asset pack v2 (only with a sealed entry) and window layout v3 (v2 still reads).

### Added

- 2D drawing. `gpu.World.shape` draws a disc, ring, arc, line, capsule, ellipse or rounded rectangle from one quad with strokes, dashes, gradients and a pixel-art edge (`Drawer.enableShapes`, GKIT-115.8). `Sprite.pivot` turns and scales about any point (GKIT-115.1). `Sprite.tile` repeats and scrolls a whole texture (GKIT-115.2). `Material.glow` and `Material.cracks` (GKIT-115.3, 115.4; `Material.max_pad` is 16). `host.View2d` and `host.Camera2d` fit or cover a canvas with a clamped pan, shake and punch (GKIT-115.6). `host.WorldText` draws pooled, merging damage numbers and labels that follow a world point, and `Frame.text_engine` gives any plugin the text engine (GKIT-115.7). `gk_motion` gains `Pose`, `eased`, `wobble` and `bump` for sprite motion, and `ui_policy.spring.advance` is public (GKIT-115.9).
- 3D. `DistanceFogMetric.around_point` gives a hero a clear circle of fog (`DistanceFog3d.point`, GKIT-74). `Billboard.roll` and `Billboard.pixel_scale` for pixel-exact billboards, with `PickOptions.viewport` (GKIT-115.10, 115.11). Impostors: `Impostors3d.blend_directions` mixes two facings, a baked emission map keeps glow bright at night (`formats/impostor.md`, `--emission`, `addImpostors(.emission)`), and `impostor.screenHeight` and `useCard` choose model or card by size on screen with a dead zone (GKIT-111.1).
- UI. Node `fill` (radial and bars), `filter` and `tile` with the properties `fill_amount` and `tile_offset`, UI blob v12, and `PaintTransform.pivot` (GKIT-73, GKIT-82, GKIT-115.2, 115.13). `Tree.setMaterial` draws a sprite node with a host material, clipped and faded by soft masks (GKIT-83). Tooltip links inside text and card bodies: `Hooks.link`, `SourceInfo.text_links`, `Fill.text`, `Screen.linkRect` and `linkRects`, and `host.uiDependency` (GKIT-115.14). `engine.ui` takes `text_options` (GKIT-115.12). The `gk_ui_controls` window has tabs, edge docks and layout v3 (GKIT-24.3).
- Audio. Sound cues with variations, pitch and volume ranges and a no-repeat rule (`audio.cues.Bank`, GKIT-115.15). Voice groups that limit copies across clips (`Mixer.voiceGroup`, `ClipOptions.at_limit`, GKIT-115.16). Layered music: `Mixer.linkStreams` locks up to seven stems to a leader sample for sample, and `fadeStreamVolume` ramps a layer (GKIT-115.17). `host.music.isActive` and `activeBeforeForeground` ask whether the player's own music is on (GKIT-115.18).
- Assets and saves. A `.seal` import setting encrypts chosen pack entries with XChaCha20-Poly1305 (asset pack v2 only when sealed): `Pack.openKeyed`, `unseal`, `unsealInto`, `findSealed`, `payloadSealed`, `expectSealed`, `zig build pack-key`, `addAssets(.seal_key)`, `addSealedFile` and the hot reload `key` and `expect_sealed` options. It is friction, not secrecy (GKIT-115.29). Signed saves: envelope v2 with a MAC, `Store.signer`, `Store.adopt`, `Trust` on every load, `engine.saves` `sign` and a per-install key in the Android Keystore or iOS Keychain (GKIT-115.26).
- Hardened release builds. `.host = .{ .harden = true }` removes unsaved World field names, error names and debug log text from a release binary, strips it on install, and `zig build gk-crash` decodes a report. `host.log` is the logging front for it (GKIT-115.25).
- Mobile. Android gamepads and gamepad rumble (`Config.haptics.gamepad`, GKIT-78). `Config.android.surface_scale` and `host.app.setSurfaceScale` shrink the swapchain (GKIT-91). `host.connectivity` reports online and metered state, opt in with `Glue.connectivity` (GKIT-72). Android target SDK 36 is the default (GKIT-115.19). iPhone builds: `addIosApp` builds an app bundle on a Mac with SDL3 for iOS, pads `__TEXT` for the phone, signs it and runs it with `ios-device-run` (GKIT-106).
- iOS: the host reads the on-screen keyboard height (`Context.keyboard_inset`, `.keyboard_inset` event), shares text through UIActivityViewController (`host.share.text`) and plays haptics (`host.haptics`) through UIKit feedback generators (`host/src/ios_bridge.m`).
- iOS: the Metal check (`zig build metal-check`, `ios-metal-sim-run`, `ios-metal-device-run`) matched the desktop frames on an iPhone 15.
- Dev loop and tools. Live reload of game and built-in shaders: a game's materials, post effects, and GabKit's own post, 3D and UI shaders (GKIT-115.34). `dev.window` adds a window of the game's own, and dev windows tab and dock to the edges with `toggle_keys` and layout v3 (GKIT-24.3). A failed dev build draws a red banner with the first error (GKIT-115.35). `ui-shot --rects OUT.json` and the `mockup-to-gk-ui` skill (GKIT-75). The `gabkit` skill has a "before you write your own" table (GKIT-115.36). The `dev.gabkit.devrun` app runs live phone scenes with per-pass GPU time.

### Changed

- **`gpu.World` has a new variant `shape`, `DistanceFogMetric` has `around_point`.** An exhaustive `switch` over either needs a prong.
- **Some `ui` types grow.** `schema.Property` (`fill_amount`, `tile_offset`), `window.Part` (`tab`), `PaintChannels.pivot`, `draw.Quad` and `NineSlice` (`filter`, `repeat`, `fill`, `material`), and `schema.textureIssue` takes a `tiled` argument.
- **Some error sets widen.** `pauseStream` and `resumeStream` can return `InvalidStream`, `Pack.payload` and `spritePages` can return `Sealed`, and `BuildError` has `MissingKey`.
- **`Material.custom` refuses an anonymous parameter literal** with `comptime` fields at compile time, where it used to send zeros.
- **Android.** The default target SDK is 36. `SDL_INIT_GAMEPAD`, `SDL_INIT_JOYSTICK` and `SDL_INIT_HAPTIC` are no longer dropped (about 100 KB more in the APK).
- **Look changes.** A crowded 3D light cell keeps the 48 lights that matter most instead of the first 48 submitted (GKIT-115.42). A lit 2D frame with post off draws straight to the output, with the world's own alpha. The impostor baker writes glow to its own texture, so a model with emissive materials bakes to different colour bytes.
- **Dev builds.** The Debug dev profile compiles SDL at ReleaseFast. The render plugin owns the shader reloader in engine games. `Frame.skipPresent` frames keep their glyph uploads.
- **Tests.** Host and ui tests run on macOS. `engine.main` also takes `std.process.Init.Minimal` for hardened builds.

### Fixed

- A plugin `deinit` after a failed launch sees the World, so a failed `start` or `ready` no longer needs a `world_ptr` check (GKIT-115.38).
- Glyph uploads of a frame that skips its present were lost: `Drawer.holdText` keeps them for the next frame that draws, without allocating (GKIT-115.38).
- Firebase dry runs of the app route now also make the Gradle Crashlytics upload a plan (GKIT-71.1). The profiler window-present test no longer depends on wall-clock load (GKIT-84).
- Live reload before a drawer existed, and effects that were never prepared, are no longer refreshed or rebuilt in error (GKIT-115.34).
- Clustered lights no longer show seams where a crowded cell dropped lights in submission order (GKIT-115.42).
- A dev binary linked incrementally had a null C `environ`, which left crash reports and the pipeline cache off and made every restart compile every pipeline again (GKIT-81).
- The glow kernel gives grain instead of streaks on thin parts, and cracks work on odd-size sprites (GKIT-115.3, 115.4).
- Gamepad rumble no longer goes back to the phone when the Back key or a key without a keyboard is pressed (GKIT-78).
- The session store retries a credential that a busy Keystore refused, and a missing Keystore key is proved before anything is deleted (GKIT-115.39).
- An Android game started without a network reports offline on its first `poll` (GKIT-72).

### Performance

Measured on a Mali-G57 phone at 720x1600 unless noted (numbers from `docs/host.md`, `docs/3d.md`, `docs/dev-loop.md`).

- Drawing the crowd and skinned meshes before the static meshes lets the ground fail the early depth test: the resss04 late fight went from 64.9 to 59.9 ms, 5.0 ms less (GKIT-103).
- A lit 2D frame with post off no longer runs a world pass and a plain copy: 2.1 to 2.6 ms less in every lit row (GKIT-115.33).
- The Neutral 2D tonemap skips its gamma round trip below the shoulder: the HDR composite went from 8.4 to 6.1 ms and the frame from 19.5 to 17.7 ms (GKIT-115.33).
- A restored dev restart of the reference game takes 3.2 s instead of 7.4 s (the game's first tick is 2.0 s instead of 4.5 s), from the repaired `environ`, SDL built optimised in Debug and quicker audio decode (GKIT-81).
- Plain sprites skip the shared prologue copy, and held glyph uploads join and write in place without allocating (GKIT-115.38).
- `Config.android.surface_scale = 0.8` saved 1.1 ms of 38.7 ms in the phone scene and nothing in a scene with a small world; a light in the 3D pass costs about 50 microseconds and fog 0.6 to 0.9 ms (measured, `docs/3d.md`).
- Measured and not changed: the shadow pass is about 13 ms of a 49 ms frame and almost all of it is the crowd's vertex work, `ao_up` is 4.4 ms mostly in the driver, and linear output would save at most 3.2 ms (GKIT-115.31, 115.32, 103.3).

## 0.1.3 (2026-12-04)

Three opt-in features. A game that uses none of them draws the same pixels as on 0.1.2. Two changes can stop code from compiling (`Filter` has a third value, and three scene-hook structs gain fields), listed in [migrations/0.1.3.md](docs/migrations/0.1.3.md).

- Sharp pixel-art sprite filter (GKIT-108, `docs/host.md` "Sharp sprites"). **`Filter` gains a third value, `sharp`** (`Sprite.filter`, `SpriteLayer.filter`, `UiLayer.filters`; an exhaustive `switch` over `Filter` needs a `.sharp` prong). Pixel art stays crisp at any scale: every art pixel is flat and even, and about one screen pixel at each pixel edge is smoothed. `point` gives uneven columns and shimmer at 2.5x, and `linear` blurs. It is the sharp-bilinear maths of the pixel-art upscale (`post.zig` `reference.sharpBilinear`) applied per texture axis in a fragment variant, with the scale taken from the screen-space derivatives, so scaled, rotated, flipped, tinted and flashed sprites, array pages and instanced sprite layers all work. Below one screen pixel per art pixel it is `linear`, with the same mips. The sample stays between the centres of the texels the sprite's source rectangle touches (fractional and sub-texel rectangles included), so a sprite in an atlas never shows its neighbour. Opt in with `Drawer.enableSharp()` at boot: it builds six pipelines per target format (`pipeline.Set.sharp`, `sharp_instanced`), and drawing `.sharp` without it is `error.SharpNotEnabled`. Some paths have no sharp shader and draw `point` with their mips, which can shimmer below 1x, so pick `linear` there: a sprite or layer with a material, a UI command under a soft mask, particle layers and UI particles, the replace, subtract and channel blends, and `scene3d.Billboard`. `point` and `linear` keep their shaders and pipelines, with the same pixels and cost (the four sprite shaders gain a define and their MSL differs only in the source hash). New: `sprite-sharp.glsl` with four fragment variants (`host.shaders.sprite_sharp` and its array and straight-alpha forms), and `Batch` samples `sprite_sharp` and `sprite_mip_sharp`. No format changes: the asset pack still stores nearest or linear per texture, and games pick `sharp` when they draw. `zig build sharp-demo` renders the three filters side by side at 2.5x into `artifacts/sharp/`, and `zig build test-sharp` runs the reference and pixel tests.
- Graphics presets (GKIT-94, `docs/host.md` "Graphics presets"). A game gets a low, medium or high level with a player override. `gpu.GraphicsSetting` (`auto`, `low`, `medium`, `high`) is the value a game stores for the player's choice, `Drawer.graphicsPreset(setting)` makes the `gpu.GraphicsPreset` (`gpu.GraphicsLevel` is its level), and the preset's functions pass the game's values through: `postConfig`, `lightConfig`, `shadows`, `ao`, `dof`, `fog`, `softParticles` and `particleBudget`. `GroundFog3d.limited(preset)` (`gk_env3d`) does the same for the ground fog. A level is a ceiling on the post and 2D light tiers, the shadow maps, ambient occlusion, depth of field, volumetric fog, soft particles, the particle budget and the pixel-art world height. A preset only lowers or switches off what the game asked for, never raises it or turns on an effect the game does not use: `low` has no shadows, AO, depth of field or ground fog, and `high` returns the game's values. `auto` is the device's level from the GPU name (`post.pickQuality`, one table, no timing at startup), and a forced level works on any device, so profiling at `high` stays possible. Opt-in: a game that never calls it renders as before. `crowd-demo --preset auto|low|medium|high` and `--fog-quality` show the levels, and `zig build test-preset` runs the checks. The levels are provisional until measured on devices.
- Impostor crowds, an optional module (GKIT-107, `docs/impostors.md`). `gk_impostor` draws far-away enemies as pre-rendered upright cards, for a fixed camera and enemies 20 to 40 px tall: one instanced draw for the sprites and one for the ground shadows, however many enemies there are. A game that does not import it compiles none of it. **Baker:** `zig build impostor-bake -- MODEL.glb [options]` takes any glTF model, skinned or static, with its real materials and textures, and writes `NAME-color.png`, `NAME-normal.png`, `NAME.zon` (a versioned manifest, `docs/formats/impostor.md`) and `NAME.zig` (a typed `Clip` enum and the manifest). The options are the clips and their frames, the directions, the camera pitch, the sprite size, colour only or colour and normals, the coverage cut, and `--sprite-frames DIR` for plain lit frames and a `sprites.anim.zon` that `sprite-bake` takes. Parts thinner than a texel (swords) stay: the baker keeps each texel's true coverage, and the runtime's alpha test passes a texel that reaches `--alpha-cut` (0.25). The default is 24 texels per metre, and the output bytes are deterministic. A model's own `.import.zon` is kept: the baker adds what it leaves out and stops on a `--vat-fps`, `--clip` or `once|loop` that clashes with it. `gabkit.addImpostors` bakes in the build next to `addSpriteSet`. It needs `.mesh = true` on the GabKit dependency and the game's `gk_impostor` module as `.runtime`, so the generated module and the runtime share one `Layout` type (`zig build test-impostor-consumer` proves it with two GabKit instances). **Runtime:** up to 16 clips (walk, attack, hit, death), a hit flash and a status tint per enemy, the scene's classic distance fog per enemy (the shadow fades with it), and the enemy records in a renderer storage buffer instead of 4 KiB uniform chunks. **Renderer:** the scene hooks gain `PayloadWriter.storage` and `PassParams.effect_storage` (bytes an effect appends in `accept` are uploaded with the frame's buffers and handed to its draw as a vertex storage buffer, and a frame without such an effect uploads nothing more), and `LitPass` gains `grid` and `depth_map`. New modules are `gk_impostor` (host) and `gk_impostor_layout` (the shared manifest types, `gabkit.impostor_layout`). New steps are `impostor-bake`, `test-impostor-bake` and `test-impostor-consumer` (root) and `test-impostor` (host), and `crowd-demo --impostors` takes `--imp-ab`, `--imp-haze`, `--imp-states` and `--imp-clips`. The Metal shaders are patched for the new bindings but have not run, and nothing has run on Mali.

## 0.1.2 (2026-12-04)

- Depth of field levels and a cheaper gather (GKIT-101). **`DofQuality` changed meaning.** `high` was a 48 tap gather, `medium` 24 taps and `low` 12 taps, all at full size; now `high` is the 24 tap gather at full size (the old `medium`, so a game on `high` gets half the taps, and one on `medium` gets a different, half-size image), `medium` (still the default) is the same 24 tap gather at half size with a radius-aware mix back, and `low` is a half-size separable Gaussian blur mixed in by each pixel's radius, with no gather and no grain. The grain (a 12 tap `low` was too grainy) drops to between a quarter and a third at `medium` and to between a sixth and a fifth at `low`; the cost of the `dof` pass on the RTX 3060 (plane, `max_radius` 9, 1104 x 621) goes from 0.21 ms (`high`) to 0.10 ms (`medium`) and 0.09 ms (`low`), and the texture fetches per pixel from about 50 to about 14 and 9.5 (desktop numbers; the phone is measured separately). `low` and `medium` own two half-size RGBA16F targets (2.7 MB at 1104 x 621) while they are the level in use; `high` owns none; the level can change every frame because every level's pipelines are built up front. `near_spread` draws the full-size gather at any level, so at `low` it goes from 12 to 24 taps. A hand-filled `dof_effect.Uniform` whose `a.w` is 0 (a struct zeroed before the field existed) now draws `low`; fill it with `uniformFor`. The pass counts `Stats.passes`, `post_passes` and `draws` rise by 2 at the default level (`medium` records three passes where one did), and by 3 at `low`. The half-size passes scrub NaN and Inf from the colour they read, so one bad HDR pixel no longer turns its neighbourhood black at `low` and `medium` (`high` still spreads it). `DofHint.quality` says which level `prepareDof` makes the targets for; `dof_effect.Uniform.a.w` carries the level (`uniformFor` fills it). `crowd-demo` gains `--dof-quality low|medium|high` and `--pan`. Details and numbers in docs/3d.md "Depth of field". **Per tap:** A visually identical image for fewer instructions and fetches per tap of the gather: the plane model's signed distance is two dot products (rows folded once a frame by the new `dof_effect.planeRows`) instead of a `mat4` multiply and a division, the lens takes `1 / depth` from the clip map, the golden-angle spiral is rotated per tap instead of calling `cos` and `sin`, the depth order is compared on the stored depth, and a tap fetches its colour only when its weight is above 0 (and, for the band, its depth only when its radius exceeds the pixel's), reusing the pixel's own values when it lands on the pixel. `dof_effect.Uniform` changes: `inv_view_proj` and `plane` are replaced by `plane_num` and `plane_den` (a game that owns a `Dof` and fills the uniform with `uniformFor` is unaffected). On the RTX 3060 the `dof` pass goes from 0.233 to 0.209 ms (plane, the horde game's mode), 0.179 to 0.165 ms (band) and 0.218 to 0.214 ms (lens); the DOF shots (`medium`, `near_spread` off, the whole viewport) differ from before by at most 6 of 255 in one channel (mostly 1) in at most 0.4 % of the pixels. Desktop numbers only: the phone is measured separately. `crowd-demo` gains `--dof-plane`, also checked in `zig build test`.
- Flat models: `.flat = true` mesh import setting (GKIT-107.2, `docs/3d.md` "Flat models"). A faceted model stores each triangle's corners as separate vertices only to carry the face's normal (the ghoul: 4,409 vertices for 1,560 triangles). With the setting the baker merges corners that share position, texture coordinate, colour and skin weights (ghoul 874 vertices, troll 4,593 to 941) and marks the primitives flat in a new `GKMS` version 3 (primitive flag bit 6; the skin tables may be empty; the writer still writes version 1 or 2 when nothing is flat, so every existing asset is byte for byte the same). `pbr.frag` shades a flat primitive with the facet normal from the derivatives of the world position, in every fragment variant, with a wet block that agrees; the VAT vertex stage skips the normal fetch, decode and matrix for a flat primitive and for every shadow draw. One uniform branch on material flag bit 6: no new pipeline, no flat variant, the register proxy's peak unchanged in every variant checked. A primitive with a normal map stays unflattened with a warning. The setting is explicit, since a model whose authored normals are not its faces' would change its look; for the ghoul and the troll no pixel of the game's view or a close-up moves by more than 72 of 255 and 0.03 to 0.06 % move by more than 8. A game turns it on per model in the `.import.zon` and rebakes; `gk_mesh` reads version 3 and refuses the flag in versions 1 and 2. New `crowd-demo --horde MODEL.glb [--horde-flat] [--post-px N] [--zoom M] [--focus X,Z]` and `tests/flat3d.zig` in `zig build test-ao`. Format: `docs/formats/mesh.md`.
- Slim lit shader for scenes without shadows or rain (GKIT-103). The PBR fragment still held the sun's and the lights' shadow lookups and the wet block when a scene had none, and a Mali core runs fewer threads for a shader that needs more than 32 registers. Three new fragment variants, `pbr-lit-slim`, `pbr-lit-slim-mask` and `pbr-lit-slim-blend` (`pbr.frag -DLIGHTS -DSLIM`), leave that code out and keep the per-instance flash; a lit scene with no shadow views, no `wet`, no fog and no `ao` draws through them, with the same pixels (a test compares them with the full shader's). The full lit pipelines are built as before and draw until a slim twin exists, so a feature that turns on mid-game (rain) creates no pipeline. `prepareLights` with `hint.shadows` null builds the slim twins of every lit pipeline it builds, for the scenes' target format only (`LightsHint.formats` adds others); after it nothing builds a slim pipeline in play, and a game that never prepares builds them one a frame. A failed slim pipeline is logged once and the full ones draw. `Stats.slim_draws` counts them. By the register proxy the lit shader's peak goes from 45 to 38 live registers, and to 35 (32 when a swizzle and a negation count as aliases) with the spot cone's axis read as components of the light buffer (slim only), with the demo renders byte for byte the same. Rain gets slim shaders too: `pbr-lit-slim-wet*` (`-DSLIM -DWET`) keep the wet code and leave out the shadow code, 37 live registers by the proxy against 45; a lit scene with `wet`, no shadows, fog or `ao` draws through them, with or without the rain occlusion map, with the same pixels. The lit pipelines `prepareLights` builds (full, dry and wet, sharing their shaders) are those the loaded models need, and `loadMesh` and `loadVat` build the missing ones themselves once it has run, so a game with about 15 lit variants builds 15, not 24, of each. The host app gives the drawer the window's swapchain format at the claim (`Device.window_format`), so `prepareLights` in `init` warms the right format on a BGRA window. A game with rain sets `LightsHint.wet` in `prepareLights` so they are built at load (24 more pipelines with `skinned` and `vat`, one format); without it a wet scene draws the full shader and nothing is built in play. `scene3d-demo --lit` adds two unshadowed lights.
- Depth of field per-tap cost (GKIT-101). A visually identical image for fewer instructions and fetches per tap of the gather: the plane model's signed distance is two dot products (rows folded once a frame by the new `dof_effect.planeRows`) instead of a `mat4` multiply and a division, the lens takes `1 / depth` from the clip map, the golden-angle spiral is rotated per tap instead of calling `cos` and `sin`, the depth order is compared on the stored depth, and a tap fetches its colour only when its weight is above 0 (and, for the band, its depth only when its radius exceeds the pixel's), reusing the pixel's own values when it lands on the pixel. `dof_effect.Uniform` changes: `inv_view_proj` and `plane` are replaced by `plane_num` and `plane_den` (a game that owns a `Dof` and fills the uniform with `uniformFor` is unaffected). On the RTX 3060 the `dof` pass goes from 0.233 to 0.209 ms (plane, the horde game's mode), 0.179 to 0.165 ms (band) and 0.218 to 0.214 ms (lens); the DOF shots (`medium`, `near_spread` off, the whole viewport) differ from before by at most 6 of 255 in one channel (mostly 1) in at most 0.4 % of the pixels. Desktop numbers only: the phone is measured separately. `crowd-demo` gains `--dof-plane`, also checked in `zig build test`.
- Ambient occlusion on a tiler, second pass (GKIT-100). A new `ao_view` pass writes one `R32_FLOAT` texel of view depth per occlusion texel (a quarter of the depth buffer's size at half resolution), and the horizon search's taps read it instead of the full-size D32 depth: one fetch, no division, a texture a quarter the size. The nearest tap is now a texel (2 pixels at half resolution) from the pixel, not 1 pixel; the pixel and its normal still read the depth buffer. The upsample has no branch on the pixel's place in its texel and takes its 2 x 2 texels with two `textureGather` calls (same weights). `Stats.ao_passes` counts 6 and `ao_bytes` grows by the new texture (3.43 to 4.12 MB at 1104 x 621); the GPU timing label `ao_view` is new. Same look: against the first pass the largest difference on the AO demo shots is 10 to 20 of 255 and the mean 0.10 to 0.23 (orthographic `--ao`, `--fog --ao`, `--night --ao`, perspective `--dof-persp --ao`). On the RTX 3060 the upsample goes from 0.029 to 0.025 ms and the AO total from 0.157 to 0.161 ms (the horizon search is unchanged there, the view pass adds 0.008 ms): on a Mali-G57 the upsample goes from 50.6 to 23.7 ms (resss04 with every effect on). `AoQuality`: `low` (2 slices x 3 steps) is unchanged and is the phone level (horizon 0.040 ms against 0.061); a 1 x 4 candidate was rejected because it darkens and speckles the picture differently from `medium`. The level can change every frame (all levels share the same textures and pipelines). `crowd-demo` takes `--ao-quality low|medium|high|ultra`.
- Ambient occlusion on a tiler (GKIT-100). The old vertical blur ran at full size with 23.5 fetches, 11 divisions and 11 `exp` a pixel on average (up to 33, 16 and 16), 20 M of the 29 M fetches a frame at 620 px. The blur along y now runs at the occlusion's size, like the one along x, over `R32G32_FLOAT` texels that hold the visibility and the pixel's view depth (one fetch a tap, no depth rebuilt from the depth buffer), and a new `ao-up.frag` pass makes the full-size texture with a 2 x 2 bilateral upsample (1 depth fetch, 1 to 4 texels, one division): about 12 M fetches in all (averages on both sides). The horizon search rebuilds view positions from a few scalars instead of a `mat4` product, and the colour pass of a scene with AO alone no longer stores its depth. Same quality: no slice, step, tap, resolution or default changed, `Scene3d.ao = null` draws as before; against the old passes the orthographic shots (`--night`, day, `--fog`, `--ground-fog --iso`) differ by at most 20 of 255 (mean at most 0.04) and the perspective `--dof-persp --ao --t 2.05` by at most 39 (mean 0.025, 18 pixels over 20). One-pixel-thin objects can lose some of their own AO at half resolution. On the RTX 3060 (`lights-bench -- --ao`) the AO passes go from 0.267 to 0.158 ms of GPU time (the old y pass 0.145 ms; now 0.011 ms plus the 0.030 ms upsample); desktop numbers, not Mali. The AO passes now have their own GPU timing labels, `ao_depth`, `ao_horizon`, `ao_blur_x`, `ao_blur_y` and `ao_up` (the single `ao` label is gone), and `Stats.ao_passes` counts 5. AO memory at 1104 x 621 grows from 1.0 to 3.4 MB (two `RG32F` textures); a device that cannot render `R32G32_FLOAT` reports `ao_unsupported`. New `zig build test-ao` step in `host/`. Review fixes: a half-resolution occlusion with a radius under 8 target pixels reads the full-size depth for its taps again (they had a 2 pixel step, which faded a 3 pixel radius from 14 % darkening to 1 %), a tap clamped onto its own texel is ignored, and the upsample clamps the depth distance so a texel with no surface weighs `exp(-256)`, 0, without relying on `exp(-inf)`. `crowd-demo --ao-radius R` sets the demo's radius.
- Base 3D pass on a tiler (GKIT-103). The PBR fragment held about 70 live registers in the light loop (a Mali-G57 core has 64 per thread, so the rest spilled to the thread stack: 138 MB of load/store reads and 120 MB of writes a frame against Godot's 14 MB, with a fragment stage that stores nothing). `pbr.frag` now reads a light's record a component group at a time past each early exit and the colour last, starts the light loop from the sun's colour, reads the occlusion and the emissive after the loop instead of holding them across it, keeps the shadow atlas rect from being live as a whole, and declares `f0` and `diffuse_color` `mediump`; the light sum, the geometry, the cosines, the roughness and the GGX terms stay `highp` (the HDR sum overflows half floats). A peak-live-register proxy over the SPIR-V (calls inlined) goes from 71 to 52 in every lit variant and 36 to 29 in the unlit ones. On desktop the 3D demo renders differ from before by at most 1 of 255 in at most 0.02 % of the pixels (`check-shots` does not cover the PBR path); the phone number comes with the next device run. `docs/3d.md` "Mali: register pressure in the PBR fragment". Then the arithmetic (GKIT-103.1, `docs/3d.md` "Arithmetic after the spill"), one step at a time so the phone can tell them apart: step 1 writes Schlick's fifth power as a product, drops the `1 / pi` and `pi` that cancel, hands `surfaceLight` the `n.l` the caller has and makes the unlit sun a `surfaceLight` call (the same result to within 1 of 255). A half-float Fresnel, diffuse term and visibility, Hammon's visibility and a hardware sRGB decode were tried or analysed and left out (`docs/3d.md`).
- Ground fog and interaction field on a tiler (GKIT-102). Two new GPU pass labels, `field_upload` and `field_sim` (the interaction field's step: the crowd copy and the simulation passes), name what showed as `render` and `copy` in `gk-ctl gpu`; the field's crowd discs now draw inside the sim's render pass, so a step is one render pass per substep instead of two and keeps the field in tile memory in between (output byte-identical: `--ground-fog`, `--thick --iso --shafts` and `--field-showcase` shots at t = 3 compare equal). The `MOTION` ground fog is baked (GKIT-D147, the look changes slightly): the shape, detail and lighting are evaluated once per frame per texel of a world-space target over the visible tiles (new label `fog_shape`, one extra render pass, two RGBA16F targets of at most 512 x 512, `stats().bake_texels`, `stats().bake_prepare_failures`; one quad per visible tile, so culled tiles cost nothing), and the mesh fragment takes 4 taps and no buffer loads, where it took 39 to 49 taps and about 100 `Lit` loads. The shafts of the baked fog march to the bottom of the slab, not to a scene object. The interaction field's stamp loop rejects a stamp by a box or squared distance before its capsule math, and since GKIT-102.1 a texel only visits the stamps binned to its tile (a 16 x 16 grid of 64-bit masks the CPU fills as stamps are pushed, 512 bytes more in the uniform); the output is bit-identical over a scripted run of every stamp kind (`zig build field-bench -- --script`, `--diff`), and the desktop pass with 64 stamps went from 38 to 13 us (`zig build field-bench`; a no-flow tap shortcut was tried and dropped, since most texels still carry flow; Mali numbers are the phone's to measure). New shaders `ground-fog-bake*.frag`, `ground-fog-bake.vert` and `ground-fog-baked.frag` replace `ground-fog-motion*.frag`; `ground-fog.frag` is built with `BAKE` and the uniform gains `bake_rect` and `bake_map`. `docs/3d.md` "Ground fog on a tiler" has the counts.
- Per-pass GPU timing (GKIT-93): which passes cost GPU time per frame, in a time-ordered list like a CPU profile, and on a phone
  (Vulkan; written for Mali, verified on desktop Vulkan only). SDL has no timestamp queries, so the SDL Vulkan patch gains a third edit: a `VkQueryPool` per frame slot,
  a bottom-of-pipe timestamp pair around every render, compute and copy pass of the frame's command buffer, and a read-back that waits
  for nothing (after the frame's fence). The drawer and the 3D renderer label their passes (`scene3d`, `shadow`, `fog_inject`, `ao_depth`, `ao_horizon`, `ao_blur_x`, `ao_blur_y`, `ao_up`,
  `upload`, `ui`, `resolve`, `upscale`, ...); `gk-ctl gpu` (`get gpu`) answers `passes` slowest first with a median and p90 over 120 frames,
  the sum of the passes and the frame's GPU span, so gaps show; the profiler overlay lists the slowest four. On when the profiler is compiled
  in (`-Dprofiler`, on in Debug) and the video driver is not headless; `gk-ctl profile gpu-passes-off|on` switches it at run time, and
  `gpu-passes-split-on` splits a 3D scene's pass between opaque and blended draws (approximate, it costs a store and a load). A tiling
  GPU times whole passes only, never draws inside one. Off on Metal, headless drivers and GPUs without timestamps. The engine's drawer follows its frames; a `host.app` game sets `Drawer.Options.gpu_timing` on the one drawer that presents (the slots and statistics are process-wide, so a tool panel's drawer must not). `get gpu` also reports `interval_ms` and `busy` (GPU span over the frame interval): under a frame cap or vsync a low `busy` means the GPU may have downclocked and every row reads high, so quote uncapped runs. `Device.pipeline_cache_query` is now `Device.query` (it answers the pipeline cache and the timing together; the reply keeps its `pipeline_cache` member). Nothing to change in games on the engine.
- Ground fog vertex cost follows the visible ground (GKIT-87.1). The grid is cut into tiles of 16 x 16 quads; each frame the CPU
  drops the tiles outside the camera's clip volume (a tile on the edge is kept; the box covers the fog's greatest height) and those
  beyond the disc, and one instanced indexed draw shades the rest from a single 17 x 17 tile index buffer. A camera that sees a fifth
  of a 43 m patch shades about a quarter of its vertices. The vertices are the whole grid's, computed from the same integer cell, so
  an on-screen patch is bit-identical to the uncut grid's (`GroundFogEffect.no_cull` draws every tile; tests and
  `crowd-demo --ground-fog --check` compare). Where fog surfaces overlap on screen they may blend in a different order than
  before the tiles (the tiles draw tile by tile): isometric views and the thick scene are byte-identical to main's, grazing perspective views differ by at most 1 363 of 2 073 600 pixels (0.07 %), largest channel difference 59 of 255.
  On the RTX 3060 the fog's cost (on minus off, median of 3 rounds) goes from 0.108 to 0.098 ms (`--ground-fog --iso`), 0.198 to 0.186 ms
  (perspective), 0.061 to 0.057 ms (resss04's 288-quad phone tier) and 0.094 to 0.074 ms (the same at 430 quads): modest, as the vertex
  stage is a small share there; the 63 to 71 % cut of the fog's vertices is aimed at tile-based mobile GPUs (phone numbers come with GKIT-93).
  `GroundFogEffect.stats(&drawer)` gains `tiles_drawn`, `tiles_total` and `quads_drawn`. `GroundFogHint.resolutions`, `error.GridCacheFull` (still
  in the new `PrepareError` set), `Stats.unindexed` and `Stats.grid_build_failures` remain for source compatibility but are inert: the
  per-resolution index cache and the non-indexed fallback of 0.1.1 (GKIT-87) are gone, so `prepare` never returns `GridCacheFull`
  and the two counters read 0. `ground-fog.vert` reads a second vertex uniform block (the tile list, 4 KB), so its shader has two
  uniform buffers. `crowd-demo` gains `--no-cull`, `--fog-radius`, `--fog-res`, `--fog-view`, `--fog-px`, `--fog-yaw` and `--fog-pitch`
  and loses `--no-grid`. Cost model: `docs/3d.md` "Ground fog cost model".
- Android dev APKs build arm64-v8a only (GKIT-96, GKIT-D139). The x86_64 compile of the game and host was about half of a dev
  `apk-dev` build (20 of 40 minutes on resss04). **Behaviour change: a dev APK no longer runs on an x86_64 emulator unless the
  game opts in.** New `AndroidApkOptions.abis` (`host.AndroidAbi`: `.arm64_v8a`, `.x86_64`); null means arm64-v8a for
  `profile = .dev` and both for `.release`, so release APKs and AABs are unchanged. Set `.abis = &.{ .arm64_v8a, .x86_64 }` on the
  dev app for an emulator, or `&.{.arm64_v8a}` on a release app to ship arm64 only. An ABI left out is not compiled, stripped,
  archived as symbols, packed, listed in the Gradle `abiFilters` or uploaded as Crashlytics symbols. `zig build cross` still
  compile-checks both. `docs/host.md` "Android APK".
- **Removed:** the Gum runtime (`gum/`, `docs/gum-runtime.md`), the Gum importer (`ui/tools/import.zig`, the `ui-import` tool and
  `addUiBake`'s `.gumx` option with `UiBake.import_report`), GabKit.Mono (`mono/`), the C# bindings (`GabKit.g.cs`; `gk-bindgen`
  writes only `gabkit.h` now), the `gk_gum_*` exports of the C ABI (and the `gk_gum` module), the C# smoke test and conformance scripts
  (`tests/csharp/`, `scripts/csharp-smoke.sh`, `scripts/mono-conformance.sh`) and armv7 Android (`arm-linux-androideabi`,
  `armeabi-v7a`: `zig build cross` and the UI text engine build arm64 and x86_64 only). Owner decision GKIT-D142: not used any more.
  The C ABI and `gabkit.h` stay as a generic C boundary. `gum:` font style names that earlier imports wrote still resolve
  (`ui/src/gum_style.zig`). A C# consumer must pin an older GabKit.
- One suite command, `cd suite && zig build test-all` (GKIT-97): the core, ui and host packages instantiated in one build graph with
  one cache (`.suite = true`), so each shared tool compiles once and the tests run in parallel. Each package keeps its own
  `zig build test`; the root `zig build test` no longer nests the ui tests. `zig build cross` in `suite/` does the same for the
  cross builds, which are now Debug compile checks (no consumer installs their output any more; `-Dcross-optimize=safe` builds
  libraries to ship). The suite builds the bakers' own Zig code in Debug (`tool_optimize`); a game's bake keeps ReleaseSafe. `zig build test-package` no longer builds an APK
  (the template's tarball APK check is dropped; `test-android-gradle` covers the host APK from a path checkout) and the
  `-Dpackage-android` option is gone. It stays in stage 3 until CI runs it on tags (GKIT-98).

## 0.1.1 (2026-12-03)

Mobile support: multi-touch, touch controls, haptics, system bars and gestures, lifecycle defaults, freeze watchdog, thermal and battery, Android dev loop; phone frame optimizations: pipeline cache, cheaper ground fog, mediump PBR varyings, fewer empty passes. What a game must act on is in [docs/migrations/0.1.1.md](docs/migrations/0.1.1.md).

- `gk-ctl --adb` finds the newest game again when the app holds several discovery files: it lists them with `ls -1t` and splits
  on any whitespace, since toybox `ls` without a terminal printed them on one line on a Xiaomi (Android 16), so no game was found
  after a restart.
- Ground fog is much cheaper per pixel at full resolution (GKIT-87). The vertex shader now evaluates the fog's smooth shape (layer
  depth, slope and bank, four taps one texel apart) and the rasteriser interpolates it, so the plain, lit, FX and shafts fragment
  shaders make no height-field noise tap: with detail off about 17 texture taps a pixel become 1 (plus the 4 sun-shadow taps when lit
  and one disturbance tap with a carve); the detail, shafts march and FX flow paths keep their own taps. A moving carve stays exact
  per pixel. FX light terms skip a light the pixel is out of range of. A grid resolution outside `GroundFogHint.resolutions` now gets
  its index buffer at the frame boundary before its first frame (while the cache has a free slot) instead of drawing non-indexed for good; `prepare` can evict those and fails with `error.GridCacheFull` when a resolution it was given has no slot, and `Stats.grid_build_failures` counts failed builds. The picture changes by at most 5 to 9 of 255 on the
  plain demo scenes and up to 74 on the thick ones (a slightly smoother light cone edge); the fog's GPU cost on an RTX 3060 drops from 0.14 to 0.095 ms (iso), 0.25 to 0.165 ms (thick iso) and 0.31 to 0.19 ms (perspective); no API, uniform or pipeline set changes, and the `MOTION` variants (`idle_morph`, `detail_flow`,
  `carve_density_power`) render identically. `crowd-demo ... --ground-fog [--thick] --iso --bench --fog-pair` times the fog with it
  on and off. Cost model: `docs/3d.md` "Ground fog cost model".
- Vulkan pipeline cache persists across launches (GKIT-85). SDL's Vulkan backend created every pipeline uncached, so a Mali driver
  recompiled all of them on each start (about a minute of `mali-compiler` CPU on a Mali-G57). A small addition to the SDL
  Vulkan patch gives the renderer one `VkPipelineCache`; the host seeds it from `pipeline-cache.bin` (`SDL_GetPrefPath` on desktop, `Context.getCodeCacheDir()` on Android, so it
  is not backed up and not kept across an update) and writes it back atomically on background and quit. The driver's bytes sit
  in a GabKit envelope (length, digest, driver version, build identity: `docs/formats/pipeline-cache.md`), so a truncated,
  torn, foreign or other-build file is ignored with one log line (an other-build file is deleted); the payload is capped at 32 MB.
  A new build (its GNU build id plus `Config.app_version`) drops the old cache. Off under a headless video driver and in `Device.init()`.
  `gk-ctl get gpu` shows the loaded and saved bytes. Nothing has to change in games; set `Config.app_version` to the game's release version so the build identity is stable and readable (docs/migrations/0.1.1.md section 5).
- 3D vertex cost on tile-based GPUs (GKIT-89, GKIT-90): the PBR mesh vertex stages write every varying but the world position and
  the UV at `mediump` (about 120 to 78 bytes a shaded vertex), and `pbr.frag` skips the metal-roughness, occlusion and emissive taps of
  a material that has no such map (`flags.x` bits 3 to 5, set from the textures that resolved). The normal and tangent are normalized
  in the vertex stage, and `Instance.emissive` is clamped to the half float range in the record. **Pixels can move:** most differ by
  at most 1 or 2 of 255, but specular highlights on glossy surfaces can move more (up to 109 of 255 on one pixel of the scene3d demo
  on desktop, from the per-vertex normalize). Interpolation on a non-uniformly scaled instance also changes, because a longer
  normal no longer outweighs the others. On fp16 hardware (Mali) a large, smooth, very glossy surface near the roughness floor may
  show stepped highlights; check it on a device. A game with a shot gate re-checks its shots.
- **Performance: an empty world pass after a `scene3d` layer is no longer recorded (GKIT-88).** Inside a `post_world` bracket the pass
  that resumed after the scene was opened and closed as LOAD/STORE even when nothing drew after the scene (no run, no clear), which
  on a tile-based GPU reads and writes the whole world target every frame. It is now dropped; the picture is unchanged and
  `Stats.passes` is one lower for such a frame.
- **Behaviour change on Android: games are immersive by default.** The generated `MainActivity` (release and dev) hides the
  status and navigation bars until a swipe, draws behind the display cutout (`layoutInDisplayCutoutMode = SHORT_EDGES`, also on
  Android 10) and re-hides the bars on every focus gain (share sheet, app switch). `ctx.metrics.safe` is now the system bars,
  the cutout, the mandatory gestures and the tappable element, **without the back-gesture strips**, and the cutout is reported
  on Android 10 too. A game that relied on the bars or on SDL's safe area sets `.identity.system_bars = .visible`, which
  generates exactly the previous activity. `host.gestures` (GKIT-77): `insets()` is the back-gesture strips in drawable
  pixels, `setExclusion(rects)` asks the system to leave edge regions to the game (at most 8 rects, 200 dp per edge from the
  bottom as Android honours it, cleared when the drawable size changes), `applied()` and the pure `effective()` model the
  platform's rule, and `gk-ctl get gestures` shows it. Desktop reads the strips from `--gk-device`.
- Android: `Identity.orientation` is no longer overridden at run time (GKIT-77.1). SDL re-requests an orientation from its
  resizable window, so a `sensorLandscape` manifest ran as a full-sensor window. The host now sets `SDL_HINT_ORIENTATIONS` from
  the identity before the window is created (`portrait` is `Portrait`, `landscape` is `LandscapeLeft`, `sensorLandscape`
  is `LandscapeLeft LandscapeRight`, `sensorPortrait` adds `PortraitUpsideDown`, `unspecified` sets nothing). A hint the game
  set in `pre_init` wins, so the workaround can go.
- Android: SDL's game thread (`SDLThread`) has an 8 MB stack instead of ART's default of about 1 MB (a patched copy of
  `SDLActivity.java`; the build refuses an SDL file that is not the reviewed one). `Config.init_flags` loses
  `SDL_INIT_GAMEPAD` and `SDL_INIT_JOYSTICK` on Android with one log line, because SDL's Android build has no joystick
  subsystem until GKIT-78 (GKIT-80.4).
- `host.haptics`: `play(id)` (1 tick, 2 click, 3 heavy_click, 4 double_click; game ids 16..255 from `define`), `oneShot(ms,
  amplitude)`, `setEnabled`, `stats()` (`performed` and `failed` count effects and one shots, not cancels) and `Config.haptics` (`min_interval_ms` 40, `max_ms` 1000). The frame thread only checks the
  switch and the rate limit and posts one packed atomic word; a `gk-haptics` worker makes the Android JNI calls (VibratorManager on
  API 31+, `createPredefined`/`createOneShot`, every exception cleared). Background cancels and drops plays, a replay plays nothing,
  a UI cue's haptic id plays with `if (e.kind == .cue) host.haptics.play(e.haptic);` in the `Controls.poll` loop, `gk-ctl get haptics`. **`android.permission.VIBRATE` is opt-in:
  `Identity.vibrate = true` in the APK options** (de-duplicated against `permissions`); without it haptics log once and do nothing.
  Desktop and iOS are counted no-ops (GKIT-69).
- `gk_touch` (`gabkit.touch`), touch controls as pure logic on `Event.finger`: `Pad(n_sticks, n_buttons)` (plain, a World
  field) owns each finger, reads floating or fixed sticks (dead zone, follow, flick) and tap, hold and aim buttons (edges
  that survive between ticks, `gate_on_empty` with charges the rules own, `denied`), `visual()` for drawing and
  `controlRegions()` for the system gesture exclusion; `Layout` places controls by nine anchors in the safe area, in units
  (GKIT-68). The engine example `host/example/touch` and `zig build touch-smoke` show a stick and a dash button.
- Desktop fake safe area: `--gk-safe-area L,T,R,B` (window points) and `--gk-device NAME[:landscape]` (`iphone_x`,
  `iphone_xs_max`, `pixel3xl_landscape_left`, `pixel3xl_landscape_right`: window size, safe insets, gesture insets and DPI)
  make a desktop window, live or headless, lay out like a phone. Applied at every metrics fetch and re-applied on a real
  SAFE_AREA_CHANGED (`Metrics.withSafeOverride`, `Context.safe_override`); no `Config` field, ignored with a log on Android
  and iOS. `gk-ctl get metrics` reports the metrics and `safe_source`; builds with agent control add `gk-ctl call safe_area`
  and `call device` to change it live (`off` returns to the platform's safe area). The presets' gesture insets are approximate
  until a phone capture replaces them. A shot-gate tier can pass `--gk-device` (GKIT-80.3).
- Multi-finger events: `host.app.Config.fingers` (null by default: nothing changes) delivers `Event.finger`
  (`ui_policy.input.Finger`: slot id 0 to 9, phase, drawable-pixel position, pressure, device, `captured`) for every
  contact beside the legacy `pointer_*` of the UI pointer, with `ctx.fingers.active()`, `ctx.setFingerCapture` and
  `FingerConfig.ui_pointer`. Agent control gains the `finger_down`, `finger_move`, `finger_up`, `finger_cancel`,
  `fingers` and `pinch` steps (script version stays 1), the live commands of the same names and `gk-ctl finger` and
  `gk-ctl pinch` (GKIT-67). `Event` and `agent.Input`, `agent.Step` and the live `Cmd` gained cases: a `switch`
  over them without an `else` prong needs the new ones; `Event.finger` is appended last, so the history tags of the
  other events keep their numbers.
- **Behaviour change on mobile: the frame rate is capped at 60 by default.** `host.app.Config.frame_cap_hz` is null by
  default, which now means 60 on Android and iOS (the display rate on desktop, as before). A 120 Hz phone used to draw 120
  frames a second at a 30 Hz tick, because nothing but the swapchain paced the loop. A game that wants the old behaviour sets
  `.frame_cap_hz = 0`; any other value is used as given, and `host.power.setFrameCap(hz)` changes it at run time. On Android the
  display is asked for the rate as well (`ANativeWindow_setFrameRate`, API 30), and SDL's callback-rate pacing hint is set
  only while the display refreshes faster than the cap, so a 60 Hz phone is paced by vsync alone. On iOS the cap is a no-op until the iOS host
  work. A game that set `SDL_HINT_MAIN_CALLBACK_RATE` itself should use `frame_cap_hz` or `setFrameCap` instead (GKIT-70).
- `host.power`: battery, thermal status and thermal headroom from a `gk-power` sampler thread (no binder call on the frame
  thread), read with `host.power.status()` in `frame` or `draw` (never in `tick`: it is device state, not game state);
  `Config.power` configures it. Profiler plots `power.thermal`, `power.headroom`, `power.battery_pct`; `gk-ctl get power`
  (GKIT-70).
- `engine.thermal`, an opt-in plugin that caps to 30 fps at `.severe` thermal status or worse and restores the game's cap
  at `.light` or better (GKIT-70).
- **Behaviour change: games on `engine.audio` now pause audio in the background.** On `background` the plugin pauses the
  mixer and on `foreground` resumes it, but only when the mixer was running and the plugin paused it; a game that pauses the
  mixer itself in its own `event` (or never started it) keeps control, so existing code keeps working. Opt out with
  `ctx.get(engine.audio).?.pause_in_background = false` in `plugins`. `low_memory` also frees finished audio streams
  (`reclaim_on_low_memory`). New `Mixer.isRunning()`. Replays and rewind history never pause or resume (GKIT-80.2).
- Engine plugin hook `after_event(*State, *Ctx, Event)`: runs after the game's `event`, plugins in reverse order; and
  `App.past`, true while a logged event is being replayed, and `App.inHistory()`, true while the World is held in the past (rewind
  history). Additive: no existing hook changed (GKIT-80.2).
- `engine.saves`, a default plugin that writes the game's save on `background`, `terminating` and quit through the atomic
  `Store.save` of the serialized document, with no frame or tick hook. It saves when the game module declares `pub const Save =
  engine.save.WorldModule(World, .{})` (or `useWorld` / `setWriter` in `plugins`) and does nothing otherwise; loading stays the
  game's: call `ctx.get(engine.saves).?.load(ctx)` in `start` and catch its error (a corrupt save is nothing loaded; a newer-build, non-applying or unreadable one stops the automatic saves
  until the game decides and calls `clearLoadFailure()`, after which the old file survives one more save as `.bak`). Writes in `after_event` under
  `host.watchdog.allowStall` (several graces in a frame keep the largest), and the quit save runs before the game's `quit` and any plugin teardown. Skipped in driven runs
  (`--gk-restore` too), under the dev watcher, in replay and in the history view, after a failed tick, frame or event hook
  (held or not), and when the document equals the last one written. A game that already saves in its own `event` or `quit` keeps working; delete that code
  when moving to the plugin. The engine example uses it (GKIT-80.2).
- Zero allocation per tick and frame keeps these exceptions, now listed: the background, terminating and quit saves and `saveNow` (document, bytes
  and store, freed after the write), regrowth of the text engine's and the drawer's buffers after a `low_memory` trim, and the
  profiler charging an event's allocations to the next frame.
- `low_memory` trims caches, once, on the event: the text engine's unpinned dynamic atlas pages and layout scratch above the
  reserve (`gk_ui_text` `Engine.trim`, `Atlas.trim`; `engine.ui` `trim_on_low_memory`) and the drawer's grown per-slot paint,
  sprite-instance and particle buffers (`Drawer.trim`; `engine.render` `trim_on_low_memory`). Asset packs, glyph-atlas packs,
  decoded images, pipelines and system fonts are left alone. A steady frame is unchanged; the first use after a trim rebuilds
  what it needs once (GKIT-80.2).

### Freeze watchdog (GKIT-80.1)
- `host.watchdog`: a thread notices a game thread that stops reaching `iterate` for `Config.watchdog.threshold_ms`
  (5000 by default, on in release, off for `--gk-script` and `--gk-headless`) and reports it once per stall, at most
  `max_reports` (3) a session. The game thread's cost is one atomic store a frame. Background, the warm-up after start
  and resume, late polls (device suspend, SIGSTOP) and an attached debugger are not freezes; `allowStall(ms)` gives a
  known long load a one-shot grace. On Linux and Android the report carries the game thread's stack (a real-time
  signal whose handler walks its frames), its `/proc` state and `wchan`, and the scene (`setScene`); it is handed to
  `host.watchdog.forward` and logged to logcat or stderr outside SDL's log functions. `docs/host.md` "Freeze watchdog".
- Firebase builds: a `GkFreeze` non-fatal with the game thread's `libmain.so+0xOFFSET` frames, `gk_last_freeze_ms` on
  recovery, and on the next launch a `GkExit` non-fatal (ANR, SIGNALED, OTHER, FREEZER, EXCESSIVE_RESOURCE_USAGE, while
  visible or during a freeze) or log line from `ApplicationExitInfo` (Android 11 and newer), marked `during_freeze`. `host.firebase.testFreeze(seconds)`
  (dev and beta), the store demo's "Freeze game 8 s" and "Freeze 30 s" rows, and the agent command
  `gk.freeze seconds=N` (1 to 25) in agent-control builds.
- `host.crash`: `Report` writes into a caller's buffer; `appendHeader`, `appendTrace` (with a section order),
  `appendFrames`, `signalTrace`, `StackBounds` and `writing` are public for the watchdog. Concurrent reports share the
  module snapshot.

### Android dev loop and App Distribution (GKIT-66, GKIT-71)
- `AndroidApkOptions` gains `host` (the `HostOptions` of `GameOptions.host`, now defined in `android_apk.zig` and re-exported by
  `build.zig`), `profile` (`.release` default, `.dev`) and `dev_listen_port`. `addAndroidApp` passes only the options the game set
  to the per-ABI host dependency, so an app that sets none builds as before, and now calls `requireSingleHost` (a module that
  imports another `gk_host` panics at configure time). `.host = .{ .effekseer = true }` gives an APK `host.efk`.
- The dev profile: agent control, profiler and capture on, a debuggable APK with `INTERNET`, and a `MainActivity` that starts live
  control (`--gk-listen`, `--gk-out <filesDir>`, the intent extra `gk_listen`; no other launch extra reaches the host). `AndroidApp` gains `profile` and `gk_ctl`.
  Release apps stay non-debuggable with no argument hook; `validateProfile` refuses agent control or capture in a release app, a
  dev app with release signing or the Firebase release channel, and a Debug release app with release signing or a beta or release
  channel. The Gradle build of a dev app has its own `-dev` work directory.
- `gk-ctl --adb PACKAGE [--adb-own]` drives a dev app over adb (`run-as` for the discovery file, a loopback `adb forward`,
  removed afterwards; strict package and file name validation).
- `host.addAppDistribution` (refuses a debuggable or live-control APK on both routes unless `allow_dev_profile`): App Distribution with the Crashlytics mapping and symbols first (`host/scripts/firebase-distribute.py`,
  credentials only from the environment, mapping id check, `GABKIT_FIREBASE_DRY_RUN`). The Crashlytics upload step now sends the
  mapping before the symbols.
- **Build break for one pattern:** a game that builds an Android app with `addAndroidApp` (or `addAndroidApk`) at `optimize = .debug`
  and imports the host from its own `b.dependency("gabkit_host", .{ .target, .optimize = .debug })` inside `create_game` now panics at
  configure time ("the game module imports ..., a host that is not this profile's host dependency"). A release-profile Debug app passes
  `agent-control = false` and `capture = false` to its host (release safety by construction), so that dependency is a second host
  instance. Fix: import `modules.gk_host` (the `create_game` argument) and nothing else. `requireSingleHost` now catches any import of a
  second host (by root file), not only the name `gk_host`.
- The SDL Vulkan patch's registry of patched modules grows on the build graph's arena (it was a fixed array of 8 that panicked): a consumer with many Android host variants configures.

## 0.1.0 (2026-12-02)

The first tagged release. GabKit is a Zig game framework with an SDL 3 host on SDL's GPU API; games write all their
rules in Zig. Breaking changes against pre-release main are in [docs/migrations/0.1.0.md](docs/migrations/0.1.0.md).

Proven by resss04 E5 step 1: a shipped game's simulation runs as the engine App's World with byte-identical shots,
recordings and state hashes.

Since the withdrawn early tag (9a1510e, GKIT-D100) 0.1.0 also carries live restart with state (E3), World paths and
the World panel (E4), World saves (E6), rewind and replay with changed code (D1), Firebase Analytics and Crashlytics on
Android, the maximum-performance pass and the agent skill. Those entries come first below; the 9a1510e notes follow.

### Rewind and replay with changed code (GKIT-13.24, D1)
- Dev builds of engine games keep a rewind history: a ring of World images (one a second, `memory.copy` into slots
  allocated once) and a fixed 16 MiB log of ticks, frames (`alpha`, `frame_dt`: the `frame` hooks replay), events and
  World edits, with a `cut` record and an image where the World changed in a way the log cannot replay (a snapshot
  load, resume after a held failure, an event over 4 KiB of text, a dev-tools command that changed the World's hash, a
  World tunable). Each image stores the seed, and its World hash once something needs it. A load to an earlier tick
  starts the window at the load. Nothing is allocated per tick or frame. On under `zig build dev` and `--gk-listen`, off
  for scripts; `--gk-history SECONDS` per run, `Config.history` per game, `-Dhistory-seconds` / `-Dhistory-mb` (30 s,
  256 MB) as dev-profile host options. Compiled out of release and device builds. `docs/dev-loop.md` "Rewind".
- `gk-ctl rewind T|-N`, `replay-to T|head [--check] [--stop-on-diverge]`, `history [--hashes]`, `history verify [FROM
  TO]`, `history diff T`, `history save NAME` (the actions `engine.rewind`, `engine.replay`, `engine.history*`). In
  history, `step` replays ticks, Play, `resume` and a World edit that applied branch (the future is dropped;
  `branched_at`); input steps and `run` are `wrong_state`; a dev-tools command that writes the World is undone and a
  World tunable waits for the branch, keeping the future; lifecycle events reach plugins only, and the latest resize
  and foreground state reach the game once live; replay is muted and stops the voices it started (`Mixer.stopFrom`),
  a rewind stops them all. `get engine` adds `history {on, from, head, cursor, in_history}`.
- A live restart while rewound carries the cursor World, the log to the head, the cut images after the cursor and the
  hash of each other later image (format `gk.history`, `docs/formats/history.md`; a damaged or inconsistent entry is
  refused and a new history starts); the new build waits paused in history and `replay-to head` runs the old
  inputs on the new code, reporting the first interval where the World hash differs (`by: "hash"`) when no type changed,
  `check_skipped` (why) when one did or a repro comes from another build. Replay takes images past the newest one. In
  the same build a difference stops the replay and names up to 32 field paths; a logged edit that no longer applies
  stops it.
- Repro files: `history save NAME` writes `<out>/world/NAME.gkimg` (every image and the whole log); `--gk-restore FILE`
  opens it paused at the oldest image.
- The dev overlay's toolbar has **Back** (one tick; Shift: one image) and **Live**, the status line `hist 30 s | 3410 /
  3600 | IN HISTORY`, and the console `rewind T` and `replay [T]`.
- A held tick failure's restart image is rebuilt from the history (in history: the World at the cursor, and the
  failed tick stays in the carried log); the pre-tick copy (`pre_world`) is gone.
- `gk_world`: `memory.copyWhole` (all or nothing: `OutOfMemory` leaves the destination unchanged) and `diff` (the
  differing leaf values of two Worlds as paths, bounded, no allocation, about one hash).
- Cost (`zig build history-bench`, ReleaseFast, instruction counts): capture 125 instructions a tick at 1k entities
  (5.6%), 502 at 10k (2.4%), plus a `memcpy` of the World once a second (image hashes are computed only when needed);
  a frame record 202 instructions; a rewind over 59 ticks 0.1 ms at 1k, 0.2 ms at 10k; a restart in history at 10k
  writes in 0.3 ms (5 s back) to 1.0 ms (25 s back), 5 to 22 ms in Debug (`history-bench-debug`). The 10k live restart
  bench stays at about 150 ms.

### Firebase Analytics and Crashlytics on Android (GKIT-65)
- **Breaking:** `ads.Event` has a new `revenue` variant (`ads.Revenue`), so an exhaustive `switch` over it stops
  compiling; add a `.revenue` prong (docs/migrations/0.1.0.md section 16).
- `gk_analytics` (new pure module): `Catalog(.{ .event = struct { ... } })` checks Firebase's name, param, reserved-name
  and count limits and a short personal-data deny list at compile time; a fixed record queue (8 KiB) and the batch
  format; `checkName` and `logDynamic` for run-time names. GabKit's own events (`ad_impression`, `gk_purchase_*`) and
  user property (`gk_channel`) are reserved to it, in the catalog and in `logDynamic`/`setUserProperty`; a game has 24
  user property names (Firebase's 25 less `gk_channel`), and the 25th is refused at run time.
- `host.analytics.Analytics(C)`: `log`, `logDynamic`, `setUserId`, `setUserProperty`, `pump` (one batch to every sink,
  once a frame), `stats`; platform sinks `firebase` (Android with the glue), `log` (desktop debug and agent control, plus
  the `analytics` agent query) and `none`; up to 4 sinks. `store.funnel` maps `gk_store` events to `gk_purchase_*`
  funnel events with no revenue. `engine.analytics` pumps in `frame` and on `background`. No allocation per frame.
- `host.firebase`: `grantConsent(answer)` (analytics storage and Analytics collection together, so a refusal sends
  nothing), `setConsent`, `setCollectionEnabled(?bool, ?bool)` (null unchanged; `gk_channel` set again each time
  Analytics turns on), `setKey`, `setScene`, `setUserId` (through the Java SDK until the native API is ready), `recordError` (with the log ring; one per name a minute),
  `updateKeys`, `testCrash` (not on the release channel), `channel`, `offer_crash_share` (`?bool`, null without the
  glue). The automatic Crashlytics keys `gk_build_id`, `gk_version`, `gk_app_version`, `gk_abi`, `gk_tick`,
  `gk_panic` go through Crashlytics' native API (`external_api_*`, about one JNI round trip each; its init is retried
  until the library is loaded). A failed platform callback is recorded as a non-fatal before the exit. Analytics-only
  builds never load `libcrashlytics.so`, and a Crashlytics-only build sends no analytics batch. No-ops and not compiled
  without the glue.
- `host.crash.forward` hands a panic or callback-error report (kind, message, log ring) to another reporter after
  GabKit's report is on disk, never from a signal handler; `host.crash.buildId()`.
- Android `Glue.firebase` (`google_services`, `channel`, `crashlytics`, `analytics`, `collection`,
  `forward_ad_revenue`): firebase-analytics 24.0.0 and firebase-crashlytics-ndk 21.1.0 (BoM 35.2.0), the
  google-services 4.6.0 and Crashlytics 3.0.8 Gradle plugins, consent-first manifest defaults, unstripped libraries in
  the generated `app/symbols/<abi>`, and `addAndroidApp(...).upload_symbols` (native symbols, and with R8 the mapping:
  `mappingFileUploadEnabled` is on so the app carries a real mapping id, a normal build skips the upload task and
  archives the injected id as `<symbols_dir>/mappingFileId.txt` and `com_google_firebase_crashlytics_mappingfileid.xml`,
  and the upload step sends the archived mapping under that id without rerunning the inject task or R8).
  `google-services.json` is copied into the generated Gradle project for the Gradle run only and deleted afterwards,
  with the plugin's generated resources, also on Ctrl-C or SIGTERM (Gradle's process tree is stopped first); a copy a
  killed run left is deleted when the next run starts. Without the ads glue the manifest removes the `AD_ID`,
  `ACCESS_ADSERVICES_AD_ID` and `ACCESS_ADSERVICES_ATTRIBUTION` permissions (the manifest merge keeps a fragment's
  `tools:` namespace). With Firebase, the lock state ignores `kotlin-stdlib-common` (an empty module since Kotlin 2 that
  `--write-locks` does not record); it stays checksum-verified. A build with neither `.firebase` nor `.ads` packages the
  same entries as before.
- Ads: `ads.Event.revenue` for each paid MAX impression (`MaxAdRevenueListener` on both ad objects), and with the
  Firebase glue Firebase's `ad_impression` in USD (`forward_ad_revenue`; unknown, NaN or infinite revenue skipped).
  Every ads build now packages `GkAdsRevenue` (a no-op without Firebase) and registers the revenue listener.
- Consumer: `-Dfirebase-config=PATH` and `-Dsdk-app-id=ID` for the SDK variant, a fake `sdk/google-services.json`, the
  `sdk-firebase-symbols` step and Firebase rows in the store demo (dev channel). The store demo's rows fill the width
  and scroll by dragging below the safe-area top (agent command `on_screen`; `store-demo-smoke` runs `scroll.zon` in a
  360x400 window). `test-android-gradle` builds it and
  checks the plugins, that no config copy is left under the Zig cache (after a failed build and a SIGTERM too), a
  non-zero mapping id equal to the archived one with no upload task, the upload plan (no inject, no R8), a Firebase
  build without ads (`apk-firebase-noads`) with no ad id permission, the symbols' build IDs, the manifest defaults and the plugin's wrong-JSON error. `zig build
  test` runs `GkFirebase`'s record handling on the JVM with stubs.
- Docs: `docs/analytics.md` (new), `docs/host.md` "Firebase (Analytics and Crashlytics)", crash report and share sheet
  notes (offer the crash share sheet in dev and beta builds only), `docs/ads.md` "Revenue", skill `services.md`.

### addGame check step is optional (GKIT-64)
- `GameOptions.check_step` (`?[]const u8`, default `"check"`): the top-level compile-only step's name (after `step_prefix`). `null`
  registers no top-level step, so a game with its own `check` no longer panics on a duplicate name. `Game.check` is the
  compile-only step either way: `.check_step = null` then `my_check.dependOn(game.check)`. Test: `consumer-check-step` also
  runs tests/consumer's `zig build check -Down-check` (`check_step = null`, its own `check` depending on `game.check`).

### World codec rejects undefined values in safety builds (GKIT-63)
- `codec.write` (the snapshot, the world hash and the live restart's size and write passes) and the save writer check a
  bool, an exhaustive enum and a tagged union before they use it, in Debug and ReleaseSafe: a bool byte other than 0 or 1,
  an enum value or union tag that no field declares panics with `gk_world: invalid tag 0xaa in union game.Row.Kind;
  undefined memory in the World? ...` instead of a bare `switch on corrupt value` (or a silent garbage write). The usual
  cause is a fixed `[N]T` World array whose slots past the game's length were left `undefined`: it is written and hashed
  in full. `codec.invalidValue` is the check as a function. ReleaseFast and ReleaseSmall compile it out. `docs/world.md`
  states that World memory must be fully defined. The memory walk (`memory.report`, `releaseRuntime`, `copy`) makes the
  same check on every union before it switches on the tag.

### Profiler gaps from the horde (GKIT-62)
- Per-tag allocation counts: every counting allocator tag counts its successful allocations and frees, and each frame
  reports them per tag (`FrameStats.tags`, `"tag_allocs"` in `gk-ctl profile`, budget metrics `allocs:TAG` and
  `frees:TAG`). A capture carries them in the `allocs` and `frees` of each `live_bytes` event. **`.gkprof` is version 6**
  (the version 5 byte layout, with those fields now meaningful; version 2 to 5 files still read and have no per-tag
  counts). `gk-prof summary` prints `tag_allocs` and `diff` rows `TAG/allocs` and `TAG/frees`.
  A frame's tag events are held a place in its event buffer, so a zone overflow cannot drop them; `tags_dropped` counts tags
  past the frame's 16-tag table, and `allocs:TAG` of a name that is not a tag (a zone or plot) is an unknown metric.
- Cost, by instruction counts (`crowd-demo --bench --units 20000`, profiler on, six alternating runs): `profiler.global.endFrame`
  median 3384 to 3424 instructions before and 3469 to 3508 after (about 100 more per frame, the tag walk), the render's 17.29M
  unchanged. `--bench` now prints that `endFrame` median. A counted allocation or free costs one more atomic add.
- `gk-prof summary` adds `p50` (median) to every counter row, and `diff` counter rows lead with `baseline_p50`,
  `candidate_p50`, `delta_p50` and `percent_p50`; time and hardware counters are sorted by the median change, event counts
  (`allocs`, `uploads`, ...) and the tag rows by the mean change; the mean fields are unchanged and stay in each row. Compare
  builds by median instruction counts.
- `gk-prof summary` prints `capture_range` (the first and last frame the capture holds), and `--frames A..B` that selects
  no frame is an error that shows that range (exit 2).
- `tune.set` needs no `--tune-file`: a scripted `tune.set` stages on in-memory overrides and applies at the next frame boundary
  (a test pins it). A script that calls `tune.*` where the dev tools are not attached now fails with a message that says so.

### Dev loop gaps from resss04 (GKIT-61)
- **The dev game always runs from a per-build copy** (`.gk-dev/out/dev/bin/.gk-run-NAME-BUILD`, a reflink where the filesystem has them),
  on every OS and never from the install path; the copy is deleted when its game exits and a start sweeps the leftovers of a
  killed watcher. The copy sits beside the install path so `../assets` and files beside the binary still resolve. It replaces
  Windows' `.gk-dev/run` copy. Measured: the install step already replaced the path with a new inode per build, so an in-place rewrite
  of the install path was not seen; the copy removes the sharing outright (docs/dev-loop.md "The game runs from a copy").
- The relaunch identity and the installed-file scan cover the whole dev install tree (`dev/bin` and `dev/assets`), so a changed baked
  pack relaunches the game. The copy is made before the old game is stopped (no copy time in the downtime; cheap only on a reflinking filesystem).
- `zig build dev -- --no-run` (`gk-dev --no-run`): build, watch and write `status.zon`, never start the game.
- `HostOptions.agent_control` (`?bool`): `true` keeps agent control in the release binary; the dev profile always has it.
  `.host = .{ .profiler = true, .capture = true, .agent_control = true }` keeps all three.
- `addGame` adds `check` (`Game.check`): a compile-only build of the dev profile (`-fno-emit-bin`, checked with `--verbose`).
- `Game.installAssets(b, baked)` installs a bake's `*.gkpack` into `dev/assets` (a dependency of `dev_build`) and `assets` (a
  dependency of `release_step`), where the asset root `../assets` finds them. `templates/minimal` bakes `hello.txt` as a raw asset
  and reads it from `main.gkpack` on desktop.
- `addGame` adds `gk-prof-bin`: installs `gk-prof` into `zig-out/bin`, like `gk-ctl-bin`. `GameOptions.step_prefix` covers it and `check`.
- Tests: `test-live-restart` checks the run copy (the game's `/proc/PID/exe`, the lock record, deletion with the game and on stop)
  and `--no-run`; `consumer-check-step` (in `cross`) runs the consumer's `zig build check` and lists the new steps.

### World saves (GKIT-59, E6)
- `gk_world.save`: a World marks what a save keeps (`pub const save = .{ .battle, .units }` or `.all`; `save_skip` on
  nested types) and `save.write` writes that view as canonical JSON with no allocation; `save.apply` reads it back by
  name, all or nothing (one scratch World sized by the live World), with the snapshot's migration rules and
  `on_field_error`. Tables keep ids, generations, free-slot order and the next spawn slot. An unknown name, a World
  without `save` and a saved id whose table is not saved are compile errors. Format: docs/formats/world-save.md; guide:
  docs/world.md "Saves".
- `gk_save` depends on `gk_world` and adds the `world` module (`WorldModule`, `Doc.putWorld`,
  `Doc.applyWorld(M, gpa, world, ...)` with the World's allocator; versions with no step get an empty one, names
  migrate the rest) and the App clock module `gk.app` (ticks and seed, GKIT-D106: `Doc.putApp`, `Doc.applyApp`,
  `Ctx.clock`/`setClock`, `Headless.clock`/`setClock`). `applyApp` takes the World's allocator from the App
  (`Headless.gpa`, the new `Ctx.gpa`) and a Ctx only in `start` (the new `Ctx.starting`; elsewhere it panics). A game
  `start` that loads a save hands its clock to the App, headless and in the engine loop. `Doc.migrated(M)` is the
  shared version check and migration. NaN is written with its sign (`"nan"`, `"-nan"`). `engine.save` and
  `engine.io` expose `gk_save` and `gk_io`, and `App.live` says the run is under `zig build dev`; the engine example
  saves on quit and loads on start, except when driven, under the watcher, with a held failure or with `--fresh`.
- The save envelope rejects JSON nested deeper than 64 levels (`CorruptData`, `gk_save.max_depth`), also for a
  migration's result, so `cloneValue` and `Doc.write` cannot overflow the stack on a tampered save. **`Doc.put` and
  `putText` return `PutError`**: module data nested deeper than 61 levels (the envelope's three come first) or text
  that is not JSON is `CorruptData`, so what saves, loads; `WorldModule` checks a World's nesting at compile time.
- The envelope keeps numbers as text (`parse_numbers = false`): **custom migration steps now see `.number_string`
  instead of `.integer` / `.float`**. A step that tests `value == .integer` still compiles but never matches, and the
  save is quarantined (snkrx lost real profiles to it). Use the new `gk_save.intOf(T, value)`, `floatOf(T, value)`
  (each `?T`, accepting all three number kinds) and `setNumber(arena, slot, x)` (writes `.number_string`); audit old
  steps with `grep -rnE '== \.integer|\.integer\b|\.float\b' --include=*.zig src` (GKIT-60). Docs: docs/formats/save.md
  "Numbers in custom steps".
- `world-bench` times save write and parse plus apply (1k and 10k entities, a 46-field row at 1200) against the 1 MB
  budgets; `test-world-save-errors` (part of `test`) checks the compile errors.

### Shadow casters per instance (GKIT-56)
- `Instance3d.cast` and `VatInstance3d.cast` (`gpu.CastMask3d`: one bit per sun cascade and one for point and spot maps;
  `.all` default, `.none`, `.near_only`, `.sun_only`) choose the shadow maps an instance casts into; a map skips an
  instance without its bit before any frustum test. The colour pass, the GPU instance record and the occlusion map are
  unchanged. `Stats.shadow_casters_masked` counts what the masks left out. `crowd-demo --cast all|near|none`.
- Sun cascades gather their casters from one light-space table per scene (the cascades share a basis): eight casters per
  test, same caster sets, draws and pixels. At 20k VAT units (night, 3 cascades) the cascade views take 22% fewer
  instructions and prepare 7.5% fewer with every mask `.all`; the crowd at `.near_only` cuts prepare by 43%
  (docs/host.md "3D scenes").

### Effekseer hook allocations pooled (GKIT-55)
- `host.efk` puts size-class free lists (`efk.Pool`, blocks up to 2 KiB) behind Effekseer's allocator hooks. Effekseer
  frees and re-inserts its draw-set map nodes on every `update` and allocates an instance global on every `play`; those
  were allocator calls on every frame with live effects (resss04: 24 to 90 per frame on the game's tag) and now come from
  the lists. A class grows by a chunk only past its high-water mark. The hooks count under a new profiler tag `effects`;
  a counting view passed as `Options.allocator` is unwrapped (`profiler.CountingAllocator.unwrap`), so it is not counted
  twice. `efk-demo --check` fails on a hooked allocator call after warm-up (its warm-up is now four seconds, so the
  longest trail has been drawn). A local patch to the vendored Effekseer (owner OK GKIT-D110) puts the instance global's
  rendered-container vector on `CustomAllocator`, so `play` no longer calls global `new`; what still does is a rare
  high-water growth in `update` (docs/effects.md, vendored README "Local patches").

### Render stage counters and per-scope counters in captures (GKIT-57)
- `host.profiler.stage(.@"scene3d.vat")` counts the hardware counters of twelve fixed render stages: `drawer.prepare`,
  `drawer.staging`, `drawer.encode`, `drawer.submit`, `scene3d.add`, `scene3d.vat`, `scene3d.sort`,
  `scene3d.shadow_cascade`, `scene3d.shadow_local`, `scene3d.encode_shadow`, `scene3d.encode_colour` and
  `scene3d.encode_ao`. They compile to nothing with `-Dprofiler` off and cost two inlined tests (and no call) where
  per-scope counting is unavailable (no x86-64 `rdpmc`, counters off, off the frame thread). Results: `FrameStats.stages`
  (`calls` and `hw_calls`, as for `ScopeTime`), `"stage_hw"` in `gk-ctl profile`, the metric `stage:NAME`
  (docs/host.md "Hardware counters"). Captures hold only these 12 stages, not the `profiler.scope` sums.
- `.gkprof` is version 5: a stage-name table in the header and per-frame stage records (calls, counted calls, event mask, counts). Version
  2 to 4 files still read. `gk-prof summary` and `gk-prof diff` print `scope_hw`, the per-stage instruction and cycle
  medians (docs/formats/gkprof.md).
- `crowd-demo --bench` with the profiler on prints the render's user-space instructions and each stage's median;
  `--no-hw` turns the host counters off.

### Returned shots of any real size (GKIT-54)
- `gk-ctl shot FILE` without `--remote` failed with `reply_too_large` for a PNG over 1 MiB (a 1920x1080 shot is about 2 MiB).
  The host now grows its reply buffer to the shot on the first one returned and when a larger one arrives (rare, dev-only
  allocation); the ceiling is 64 MiB of PNG, past it the failure and its "Give a path." hint remain. `gk-ctl` reads a
  reply line of up to 96 MiB instead of 4 MiB (docs/formats/agent-control.md "Limits").

### Local light caster prefilter (GKIT-51)
- Shadow maps of point and spot lights skip instances outside the light's reach with one conservative test per instance and
  light, before the per-face frustum tests; caster sets, shadow maps and pixels are unchanged (docs/host.md "3D scenes").
- `pbr.vert`, `pbr-skin.vert` and `pbr-vat.vert` (and their clip and shadow variants) load the instance record as six
  `vec4` / `uvec4` instead of 24 scalars, with the same bits.

### No screen cap (GKIT-52)
- `engine.ui` and agent control keep their screens in a list that grows on `attach` instead of eight fixed slots:
  `engine.ui.max_screens` and `error.TooManyScreens` are gone, a failed grow is `error.OutOfMemory`. Capacity for 16 is
  reserved at startup (most games never allocate), `detach` keeps the capacity, and nothing allocates per frame.
  `attach` reserves in both lists before changing either (`Agent.reserveScreens`), so an out-of-memory leaves them as they
  were; the plugin list is counted in the profiler under "ui".

### Combat bench ceilings (GKIT-52)
- The combat bench's warm-up allocation ceilings (Zig calls, bytes, FreeType/HarfBuzz calls, per replay) moved from
  `src/golden.zig` into `tools/combat-bench/src/warm_ceilings.zon`; same values (900 relay, 1500 siege FreeType/HarfBuzz),
  and a failing check prints the value, the ceiling and that file.

### Strict glyph bake (GKIT-50)
- `ui-glyph-bake --strict` turns the uncovered-character warning into an `error:` with the same text and a non-zero exit
  (no atlas for that locale). Asset bake: `.glyphs = .{ ..., .strict = true }` for every locale, or
  `.strict_locales = .{ "en", "ja" }` for the listed ones (an unknown code is an error); part of each atlas's cache key.
  A strict failure also deletes a stale `<out>/<code>.gkga`, and a typo in `.strict_locales` is reported even when the
  `.loc` folder has no `languages.json`.

### Capture by build profile (GKIT-52)
- Host build option `-Dcapture` (`HostOptions.capture`): `--gk-capture`, `--gk-record`, the live `record` command and the
  `media_start` / `media_stop` steps are compiled in Debug only by default, like `-Dprofiler`; `addGame`'s dev profile has
  them and the release profile does not unless `.host = .{ .capture = true }`. Off, the flags exit 2 with `capture is not
  compiled into this build; -Dcapture or HostOptions.capture`, a script with a media step fails to load naming the step,
  and `host.agent.Agent` carries no capture or recorder state. Shots, scripts and the rest of agent control are unchanged.

### Sprite writer (GKIT-43)
- `gpu.writeSprites` and `gpu.writeSpritesSplit` write a `SpriteLayer`'s instances from columns of game data in one
  vectorised pass (docs/host.md "Writing instances in bulk", skill recipe 14). The horde demo's `build` uses them.
- `anim.resortByYKeyed` is `resortByY` below `anim.keyed_min` (4096) rows; from there a packed-key insertion pass with a
  radix fallback: the same stable order (NaN last), about 4x fewer instructions than `sortByY` on a 10k-row table
  that moved a little since the last frame.

### World List truncate (GKIT-53)
- `List.truncate(n)` keeps the first `n` rows (the end step of an in-place compaction loop); `List.retain` hands `*T` to
  `keep` in the rows layout (columns layout unchanged); `clear` and `truncate` bump the Debug `rows()` order guard.

### World List (GKIT-40)
- `List.orderedRemove(i)` and `List.retain(ctx, keep)` remove rows and keep push order (both layouts, no allocation);
  `List.items()` / `mut()` give the live rows as a `[]T` slice (rows layout); a `List` row may be a tagged union or a
  packed struct (stored whole, snapshot and migration included). The List header no longer says rows change only by
  `swapRemove`.

### Engine App (GKIT-39)
- `Frame.get` compiles (its panic message needed a comptime plugin name).
- `Config.render`: the `gpu.Drawer` options for `engine.render` (`.render = .{ .linear = true }`).
- `ctx.world(Game.World)` returns `*Game.World` (type-checked); `draw` and `present` read it const with
  `f.readWorld(Game.World)`.
- `engine.devtools` draws the dev overlay itself, into `Frame.top` (composed last); a game that pushed `dev.frame(hc)`
  through `f.layer` is not drawn twice. Without `-Dagent-control` the plugin has no hooks.

### Baked glyph atlases (GKIT-45)
- `ui-glyph-bake` rasterizes every glyph a locale's strings and UI literals need, per SDF style, into one `GKGA` blob per
  locale ([docs/formats/glyph-atlas.md](docs/formats/glyph-atlas.md)); uncovered characters are warnings, overflow is an
  error.
- Asset bake: `.glyphs = .{ .loc = ... }` on a `.ui` folder adds one `glyph_atlas` (pack kind 17, id
  `glyphAtlasId(ui, code)`) per locale in its own pack `glyphs-<code>`; editing one locale rebakes only its atlas.
  `gk-asset-bake --glyph-bake EXE`, `addAssets(.glyph_bake = ...)`.
- Text engine: `loadGlyphAtlas`, `unloadGlyphAtlas(bytes)`, `unloadGlyphAtlases`, `glyphAtlasBorrows`,
  `glyphAtlasLoaded`; several atlases (one per UI bundle) live at once, up to `max_glyph_atlas_sets` live or retiring,
  a load past that is `.too_many_sets` and changes nothing. Baked pages are reserved GPU pages (uploaded
  whole once, never evicted, outside the dynamic budget, pixels borrowed zero-copy); glyphs are bit-identical to the
  runtime raster, and a stale or corrupt blob falls back to it with identical output. `Stats.rasterized` and
  `Stats.baked_hits`; `fonts.raster_hash`.
- Host: `host.asset_pack.GlyphAtlases` (`switchTo`, `collect`, `unload`, `deinit(engine)`) keeps each bundle's live
  atlas, opens each locale pack once for every bundle, and closes a pack once no bundle uses it and the engine stops
  borrowing it; `openGlyphAtlas` / `loadGlyphAtlas(allocator, engine, pack, ui,
  code)` and `GlyphAtlas.close(engine)`, which refuses while borrowed.

### Host capture (GKIT-46)
- `Config.fixed_step` (`?u16`, Hz): the tick rate a script, recording or capture run forces instead of `hz`;
  `--gk-fixed-step` still overrides it.
- Host video and audio capture: `media_start` / `media_stop` script steps and `--gk-capture DIR` write every drawn frame
  as `frame_NNNNNN.png` and the mixer's output (mixed offline at the fixed step) as `audio.wav`, byte-identical for the
  same seed. `audio.primaryMixer()`, `audio.requestOffline`, `Mixer.enterOffline` and `leaveOffline` back it; only the
  primary mixer is captured, and a capture a live `gk-ctl run` script started ends with the script.
- `gk-ctl key` takes `f1` to `f24`, `up`, `down`, `pageup`, `pagedown`, `insert`, `tab` and `space` (sent as raw keys).

### Engine and World
- World containers (`Table` with column storage and struct-like rows, `List`), the type registry, snapshot and restore
  into a fresh World with migration by field name (image v2), world hash, dev rewind.
- `gk.parts` shared entity parts; plain-data checks (`gk_foundation.plain`).
- Engine App on the World: plugins, one context (`ctx.seed`, `ctx.rng`, `ctx.dt`, `ctx.frame_dt`), headless App for
  tests and simulations, failures held and shown in dev builds.

### Development loop
- Two fixed build profiles (dev, release) and the `zig build dev` watcher with a status file, relaunch on change and
  crash back-off; `addGame` with `dev`, `dev-build`, `release`, `gk-ctl`, `gk-ctl-bin` and `gk-prof` steps,
  `GameOptions.host`, and shared asset bakes between profiles.
- Live shader reload, UI hot reload, asset and tune hot reload.
- Dev overlay drawn over the game (floating windows, console, tune panel, profiler with call tree, Work/Wait/GPU,
  hardware counters), offline profiler CLI `gk-prof`.
- Agent control: `--gk-script` scripted runs (taps, keys, text, waits, expects, shots), live `gk-ctl` over localhost,
  recorder, one error shape `{error, code, hint}`.
- Screenshot regression gate (shot gate) and the `combat-bench` performance gate.

### Rendering, UI, text, audio
- GPU renderer with materials, post-processing (bloom, depth of field and others), 2D lighting and shadows, particles,
  Effekseer integration, 3D scenes and animation, ground fog (`gk_env3d`).
- GabKit UI: `.ui.zon` format, baker, layout, controls and game widgets, editor with hot reload, frame transitions.
- Shaped multilingual text with rich-text tags, localization catalog (`gk_loc`) and number formats.
- Audio mixer with Ogg Vorbis clips and streamed music.

### Assets, services, packaging
- Unified incremental asset bake (`gk-asset-bake`, GKPK packs, typed ids), sprite and mesh bakes.
- Store, ads, identity and auth glue (Play Billing, StoreKit 2, AppLovin MAX with consent, Play Games, Game Center).
- Release tarball with `templates/minimal`; Android and iOS cross builds; C ABI bindings.
- Consumer agent skill under `.agents/skills/gabkit/`.

### Not yet verified
- GKIT-11: on-device runs on Mali, Adreno and iOS (3D, post hooks, frame transitions).
- GKIT-19: the Effekseer FreeEmitter bug is not yet reported upstream.
- GKIT-20: macOS background-app focus steal and headless `ui-shot` on Metal.
