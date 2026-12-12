# GabKit UI

Read this when you build or change a screen: `.ui.zon` sources, the bake, loading and drawing a screen, text, controls,
motion, UI particles, tooltips, hot reload or the UI editor. The contract is `docs/ui-stack.md` (section 10 lists what
is built); text is `docs/text.md`. A worked screen is recipe 9 in [recipes.md](recipes.md).

## Pipeline

```text
.ui.zon sources -> ui-bake (host.gabkit_ui_build.addUiBake) -> .uib + typed Zig bindings + font catalog
.uib -> ui.Project.load -> project.create(...) -> ui.Screen -> collectPaint -> gpu.Layer.ui -> Drawer.present
```

- Sources are `.ui.zon` files (components, screens, states). Never edit a generated `.ui.zon` (a game may generate them
  with its own generator): change the generator's spec.
- `addUiBake(b, ui_dep, .{ .project, .out_name, .fonts, .palette, .rich_names, .verify })` returns `.uib`, `.bindings` (a module),
  `.font_sidecar` and `.binding_source`. Take `ui_dep` from the host's builder with the host's arguments
  (`.renderer = false, .text = true`).
- Load with `ui.Project.load(gpa, bytes)` or, with a font catalog, `ui.Project.loadWithCatalog(gpa, bytes, catalog)`.
  The bytes, project and text engine must outlive every screen; keep each screen at a stable address.
- Reach nodes through the generated bindings (`nodes(&screen)` handles, typed `@"/Header/Title"()`) or, for a few nodes,
  `screen.runtime.find("Path")`. Reserve text and list capacity at load (`reserveText`, `reserve`), so updates do not
  allocate.
- Every screen a script or `gk-ctl` touches must be registered with agent control. Engine App: create the screen with
  the `engine.ui` plugin's text engine and `attach` it; `attach` registers it, so an engine game never calls
  `addScreen` (recipe 12 in [recipes.md](recipes.md)). Host callbacks: `ctx.agent.addScreen(null, &screen)`. Give
  touched nodes stable names.

## Canvas and layout

- Set `.canvas` to the design resolution; optionally declare a `.scaler`. `scale_with_screen_size` with
  `.screen_match_mode = .expand` gives an edge-to-edge canvas at least as large as the design on every device. Screens
  imported from Gum earlier use `letterbox`. See `docs/ui-stack.md` "Canvas scaler".
- Each frame set `screen.view = ctx.metrics.apply(&screen.runtime)` before hit tests and paint (the `engine.ui` plugin
  does this for attached screens); it carries the drawable
  size and safe insets.
- `screen.hitTest(x, y, null)` takes device pixels. `screen.read` gives a node's rect in canvas pixels.

## Text

- Text goes through styles (font chain, size, SDF or bitmap, effects): `engine.addStyle(.{ .name, .fonts, .size })`.
  The style names in `.ui.zon` must exist.
- Frame order: layout, glyphs, take uploads, draw. `collectPaint` and `gpu.Frame.text = .capture(engine)` do it for you.
  Prewarm a screen's strings before it opens, or the language's character set at load ([recipe 13](recipes.md)). For a
  CJK game bake each locale's glyphs instead and load them on a locale switch ([recipe 15](recipes.md):
  `ui-glyph-bake`, `host.asset_pack.GlyphAtlases`; `text.stats().baked_hits` / `.rasterized` show which path served a
  screen).
- Rich text: strict TMP-style tags; `\<` and `\{` escape. Translated strings are checked against the source string's
  tags at bake and loc import.
- No emoji or colour fonts. Strings come from `gk_loc` ([services.md](services.md)), never literals in rules.
- Soft keyboard: `ctx.startTextWith` picks the keyboard type and turns on `.key` editing events; `ctx.keyboard_inset`
  gives the keyboard height in drawable pixels (`docs/host.md` "Text input and the soft keyboard").

## Controls (`gk_ui_controls`)

- `Controls` over a `Screen`: button, toggle, check box, radio, tabs, scroll view, slider, number field, recycled
  `list_view`, popups (dropdown, tooltip), draggable, text-input focus. Bind by behaviour names in the `.ui.zon`
  (`.behaviors = .{ "button" }` with a `button` state category: `enabled`, `highlighted`, `pushed`, `disabled`,
  `focused`).
- Feed it `pointerDown/Move/Up/Cancel`, `hover`, `wheel`, `key`, `step`; drain `poll()`. Hover, wheel and cursor shapes
  need `.hover_and_wheel = true` in `host.app.Config`.
- Text input is `gk_ui_controls.TextInput` (editing model, IME preedit, caret, password mask); single-line or
  `Config.multiline`.
- Editor widgets: `tree_view`, `property_grid`, `menu_bar`, `splitter`, `color_picker`, and floating windows
  (`gk_ui_controls.window.Set`: up to 16 named windows with drag, resize, fold, close, opacity and a JSON layout; the
  dev UI is built on it). `docs/ui-stack.md` "Window: floating windows".
- Plots: `node.setRects(items)` draws a list of solid `draw.RectFill` rectangles (canvas pixels from the node's
  top-left) as one command, clipped to the node, without a node per bar. The node **borrows** the slice: keep it alive,
  and after changing the items call `setRects` again (it re-emits only that node's commands, no layout). Keep the
  drawn count steady when you can: the SDL drawer patches a list that draws the same number of rects in place, and a
  changed count prepares the whole cached UI layer again. Hot reload does not carry a rect list.
- Recipes: `host/tools/controls-demo.zig` (`cd host && zig build controls-demo -- --check`), `host/tools/dataviews-demo.zig`,
  `host/tools/editkit-demo.zig`.

## Buttons, motion, particles, tooltips

- Buttons: `controls.bindButton(id, behavior, &feel)`. Behaviours `tap`, `.hold_confirm = .{ .duration }`, `.repeat`. A
  feel's sounds and haptics come out as `cue` events for the game to play. `.hit_padding` grows a touch area. Recipe:
  `host/tools/button-demo.zig`.
- Three motion tools (`docs/motion.md` "Which tool when"): a state transition for a control changing state, a clip for
  an authored moment with fixed ends (a popup, a reveal, a level-up), a code tween for values the game decides at run
  time (a counter, a slide to a node that moves). A clip moves by offsets from the layout, so a flight to another node
  stays a code tween or `RewardFlight`.
- State transitions: `.transitions` per state category in `.ui.zon`; call `screen.step(dt)` each tick. A state can
  play a clip instead (`.shown = .{ .clip = "drop" }`).
- Clips: `.clips` in the `.ui.zon`; `screen.play(ui_x.Clip.open, .{})`, `screen.step(dt)` each frame, then
  `pollClipEvent` for keys and ends (`docs/ui-stack.md` "Playing clips"). Checking them: "Check a screen" below.
- Code-driven motion is `gabkit.motion.Motions` (`docs/motion.md`): `screen.reserveMotionBinds(n)` once, then
  `node.tween`, `tweenTo`, `punchFrom`, `shake`; each tick `bank.step(dt_game, dt_real)` and `screen.applyMotions()`. The
  bank must outlive its screens and not move. Recipe: `host/tools/motion-demo.zig`. Timing and beats follow
  `docs/ui-motion-standard.md`.
- UI particles: a node with `.particles = .{ .effect = "id" }`; own a `gk_ui_fx.Fx`, `bind(&tree)` once, `step` each
  frame before `collectPaint`, pass its batches as `UiLayer.particles`. Recipe: `host/tools/uiparticles-demo.zig`.
- Soft masks: `.mask = true` on a node masks its descendants by its sprite (depth 2, no off-screen pass). Demo:
  `cd host && zig build mask-demo -- --check`.
- Tooltips: `controls.setTooltipCards(&cards, .{ .fill, .links }, .{})` and `setTooltipSource(node, .{ .subject,
  .strategy })`; GabKit owns triggers, placement and nesting. Recipe: `host/tools/tooltip-demo.zig`. Keyword tooltips from a
  table: the optional [gabkit-tooltips](https://github.com/open-ssstudio/gabkit-tooltips) extension.

## Hot reload and the editor

- `host.ui_reload` (Debug builds, `if (comptime host.ui_reload.enabled)`):

  ```zig
  var reload = try host.ui_reload.Reload.init(gpa, io, .{ .dir = "ui" });           // bakes the sources now
  try reload.createScreen(ctx, gpa, null, &screen, "Main", options, rebind, game);  // create + reloader + agent
  // in tick: _ = reload.tick(dt);
  // rebind(userdata, screen, report): redo reserve*, runtime items, textures after a swap
  ```

  Edit, save, wait about two seconds, then check with `gk-ctl expect` or a shot. A failed bake keeps the old screen and
  logs `ui_reload:`. Reference: `host/example/reload.zig`.
- The UI editor: `cd host && zig build ui-editor -- <project dir | file.ui.zon>` (in a GabKit checkout). It writes every
  committed edit to the `.ui.zon` at once; use `--copy-to DIR` to experiment on a copy.
- There is no Gum importer any more (GKIT-D142); `.ui.zon` is the only source. Never build on Gum's `InterpolateBetween`,
  Tweener or `.ganx`.

## Check a screen

A clean bake is not a visual check. Render it (a script `shot`, `gk-ctl shot`, or `cd ui && zig build shot -- ...` for a
lone element) and read the PNG next to the mockup. To convert a mockup and compare rectangles instead of eyeballing, use
`ui-shot ... --rects OUT.json` with the [mockup-to-gk-ui](../../mockup-to-gk-ui/SKILL.md) skill.

A clip (`.clips` in the `.ui.zon`) is checked at its frames, not at one: `ui-shot FILE.uib Screen W H OUT.png FONTS --clip NAME --frames 8`
writes one contact sheet with each frame's time (`--clip NAME --at 0.4` is one frame), and in a running dev build `gk-ctl ui clip list`,
`gk-ctl ui clip seek NAME 0.4` (poses it and holds it paused) then `gk-ctl shot out.png`. `gk-ctl ui clip play NAME` runs it. Posing at a
time shows the same pixels as playing to it. To keep a clip from regressing, approve it as stills (`host.clipShotScenes`, below).

Standard beats are a library: a clip's `.uses` can name `"GkMotion/pop_in"`, `"GkMotion/slide_in"`, `press`, `release`, `cta` or `fold_away` on any node
(`.uses = .{.{ .clip = "GkMotion/pop_in", .on = "Panel" }}`). The baker has the library built in, so nothing is copied, and a project document named `GkMotion` replaces it
(`docs/ui-motion-standard.md` "Clip library").
