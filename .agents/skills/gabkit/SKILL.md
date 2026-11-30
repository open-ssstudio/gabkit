---
name: gabkit
description: Use when a game (resss02, snkrx or a new game) consumes GabKit, the Zig rewrite of GabCore — adding it as a Zig package or through the C ABI and GabKit.Mono, using its RNG, config blobs, saves, flow, sequencing or UI policy modules, frame-by-frame sprite animation (sprite-bake, anim players, SDL host sprite drawing), building screens with GabKit UI (.ui.zon, bake, Gum importer, text styles), or deciding whether a change belongs in GabKit or in the game.
---

# Using GabKit from a game

GabKit lives at `~/ws/gabkit` (`gabins123/gabkit`, Zig 0.17.1). This skill is for the **game** side. Changing GabKit
itself follows the repo's `AGENTS.md`.

## First: read before you call

1. `docs/architecture.md` (the rules) and the module's row in `docs/port-catalog.md`.
2. For UI: `docs/ui-stack.md`, and `docs/text.md` for text. §10 of `ui-stack.md` says which milestone is built.
3. The module's source in `src/<module>/` (or `ui/src/`) for the exact API. Never describe or call an API that is not
   there; a module the catalog has not built is "GabKit: to port" in the game's docs.
4. To inspect or bake glTF assets, arrange a scene, or render previews from an agent, use `gk-scene` and the
   [scene editor agent guide](../../../docs/scene-edit.md#agents).

## Where code goes

| It is… | It lives in… |
|---|---|
| Game rules, schemas, balance, content, screens, strings | the game |
| Reusable by a second game, game-agnostic (a container, a format, a UI feature, a host piece) | GabKit, changed in the GabKit repo, never copied into the game |
| Rendering, audio, input, platform SDK glue | the host (SDL3 for new games, MonoGame for snkrx) |

Need something GabKit lacks? Make the change in GabKit (on a worktree, per its `AGENTS.md`), then consume it. Do not
vendor or fork GabKit code into a game.

## Zig games (resss02 and new games)

- **Package:** the repository is not itself fetchable by URL: Zig rejects `..` paths inside a fetched package, and the host
  and UI packages depend on the core that way. A game fetches the **release tarball** (`scripts/package.py pack`: rooted
  at `host/`, the core in `gabkit/`, the UI in `ui/`) as one package, `.gabkit_host = .{ .url = ..., .hash = ... }`
  (`zig fetch --save=gabkit_host <url>`); `templates/minimal` is a game that does exactly that. In a checkout, point
  `.gabkit_host` at `host/`, `.gabkit` at the repository root and `.gabkit_ui` at `ui/` with `.path`. The build script
  imports the host helpers with `@import("gabkit_host")`; its `gabkit_build` and `gabkit_ui_build` declarations are the
  core's (`addAssets`, `addSpriteSet`, ...) and the UI's (`addUiBake`) build helpers, and the packages themselves come
  from `dep.builder.dependency("gabkit", ...)` and `dep.builder.dependency("gabkit_ui", ...)`. Then import the umbrella module `gabkit` (`gabkit.rng`, `.config`, `.save`, `.flow`, `.sequencing`,
  `.anim`, `.particles`, `.parts` (shared entity parts, docs/parts.md), `.loc`, `.numeric`, `.collections`, `.ui_policy`, `.io`, `.hash`, `.foundation`). GabKit UI is the separate package in
  `ui/` with modules `gk_ui` (format, bake, runtime) and `gk_ui_text` (text engine).
- **Sprite animation:** bake sprite sets with `gabkit.addSpriteSet` (PNG frames, Caelus or Aseprite JSON sheets) and
  play them through the generated set module (typed `Clip`, 16-byte `Player`, `set.quad`, `sortByY`). The sim decides,
  animation describes: never wait on a sprite event or clip end in rules. See [the sprite animation guide](../../../docs/anim.md).
  - Bake large art down with `.scale_ratio = "1/8"` (or `.scale`); the set module's `scale_num`/`scale_den` convert
    source-pixel data, and drawing at `scale_den/scale_num` matches the source art exactly.
  - Load every page of a set as one texture array with the host's `Drawer.loadSpriteSet` and set `Sprite.layer` per
    frame: a horde of any size across several pages costs about two world draws. `cd host && zig build horde -- --check`
    is the reference (1,000 enemies, 3 pages, 0 bytes allocated per frame).
  - Simple gameplay particles (bursts, dust, auras, level-up flourishes) are `gabkit.particles`: effects written as `.zon`
    (imported at compile time with the `particles.Effect` type, hot-reloaded in dev), `System.play/step/emit`, drawn through
    `host.particles`. Preview with `cd host && zig build fx-preview -- <effect.zon> --watch`; see `docs/particles.md`,
    including how to write an effect from a description.
  - Authored particle showpieces: Effekseer (`host.efk`, natively 3D) is opt-in: build the host with `.effekseer = true`,
    attach the manager to the drawer, put `gpu.Layer.external` (`manager.externalLayer(n)`) between sprite layers, check
    `effect.unsupported()` at load, see `docs/effects.md`.
  - For a crowd, load with `Drawer.loadSpriteSheet` and draw a `Layer.sprites` (`SpriteLayer`) of 16-byte
    `SpriteInstance` records (anchor, scale, region, flip, flash) instead of one `gpu.World` sprite per quad. The
    shader builds the quads, pixels match the `World` path, and a `revision` skips unchanged uploads. Keep
    `gpu.World` for rotation, shear and per-sprite tint or blend. Re-sort last frame's order with
    `anim.resortByY` (`sortByY` when the population changes).
  - Edit a PNG-folder set (timing, loops, pivots, events, clips) with `cd host && zig build anim-edit -- <folder>`: it previews
    with the real drawer and player and rewrites the manifest on save (the editor owns the file's formatting), see
    `docs/anim.md` "Editing animations". Give it a project root instead and it lists every `*.anim.zon` below it as a set
    (switch between them, create a starter manifest for a PNG folder).
  - `sprite-bake --astc 4x4|5x5|6x6|8x8` / `addSpriteSet(.astc = ...)` writes block-aligned `.astc` pages beside the PNGs;
    pick with `drawer.supportsAstc(Set.astc_block)` and fall back to PNG. ASTC only (no ETC2).
- **Visual regression gate:** `host.addShotGate(b, dep, .{ .exe, .scenes, .tiers, .approved_dir })` adds `check-shots` (render each key scene per quality tier headless, diff against the committed approved shots with a perceptual threshold) and `approve-shots`. Run `zig build check-shots` after visual work and read any diff image in `zig-out/shots/diff/`; never run `approve-shots` (the owner approves a new look). See `docs/shot-gate.md`.
- **Localization:** bake Lokate's GabKit output with `gabkit.addLocCatalog` (`gk_loc` catalog, typed key enums, `Catalog.text/format`,
  `--pseudo`; `{n:SPEC}` number specifiers with per-locale symbols); connect to UI through `gk_ui.LocBridge(...)` (`attach` screens, `switchTo` another catalog). Rules emit string ids, never text. See `docs/loc.md`.
- **3D (headless, G3-1):** `gabkit.scene3d` (Vec3/Quat/Mat4/Trs, `Camera` perspective and ortho with reversed-Z depth and `ClipSpace` vulkan or metal, `project`/`unproject`, `Frustum` culling, ray tests, `Scene` node table with fixed capacity) and `gabkit.mesh` (`Mesh.parse` of a baked `GKMS` blob). glTF files in the asset root bake to the `mesh` kind. Conventions (right-handed Y up, column-major, CCW front faces): `docs/3d.md`. **Drawing it:** `host.gpu` `Layer.scene3d` (camera, viewport, clear, sun plus flat or hemispheric ambient, `Instance3d` list, `Billboard3d` list) after `drawer.loadMesh(bytes, resolver)` at a frame boundary; metal-rough PBR, CPU culling and instancing, 3D inside `post_world` or an offscreen target, and a UI node property `view3d` for a scene in a panel (`drawer.setView3d`); `drawer.prepare3d()` on a loading screen. 2D frames are unchanged. API and limits: `docs/3d.md#renderer`; demo `zig build scene3d-demo` in `host/`. **Animated meshes (G3-2 phase 2):** `Instance3d.skin = rig_instance.skinMatrices()` draws a GKMS v2 skinned model on the GPU (per-frame palette, margin-inflated bind bounds, `drawer.setSkinMargin`), and a baked `GKVT` (`vat = true` in the mesh's `.import.zon`) through `drawer.loadVat(mesh, bytes)` plus `Scene3d.vat_instances` draws a crowd of 1000+ units in a handful of draws (clip, time, optional blend clip per unit). API, limits, bench numbers and gaps: `docs/3d.md#gpu-skinning-and-vat-crowds`; demo and bench `zig build crowd-demo` / `crowd-bench` in `host/`.
- **Purchases:** `gabkit.store.Coordinator` is the IAP order coordinator (no I/O): feed it store results and server
  verdicts, drain host commands, validation requests and events; the client never grants an entitlement. Persist
  `save()` blobs when `takeDirty()`. `store.fake.Driver` runs a fake store and server in dev builds. See `docs/store.md`.
- **Accounts:** `gabkit.auth.Session` is the auth protocol core (no I/O): request descriptors out, responses in,
  single-flight refresh, PKCE browser flow, guest and platform-identity sign-in; credentials go to the platform keystore
  as opaque bytes, PKCE entropy comes from the host CSPRNG (never `Rng`). See `docs/auth.md`.
- A Zig game calls GabKit directly; the C ABI is only for hosts in other languages.
- **Layering:** the game's rules modules import only GabKit and std, never SDL or a platform SDK, so `zig build test`
  runs them headless.
- **RNG** is `gabkit.Rng`, never `std.Random` or a platform random. No wall clock in rules.
- **Async** (`std.Io`) only for I/O: loading, saves, network. Battle and game flow are tick-driven.
- **Allocation:** zero per tick and per frame once warm; exceptions are third-party code and zero that costs a lot of
  CPU, each listed with its reason.
- **Host:** SDL 3.4 for window, lifecycle, input and IME, audio and platform glue, drawing through SDL's GPU API only
  (Vulkan on Android 10+, Metal on iOS). GabKit's SDL3 host and SDL GPU drawer are a GabKit milestone; until they
  land, check `ui-stack.md` §10 before building host pieces in the game.

## C# games on GabKit (snkrx)

- Rules stay in C#; coarse services run in Zig behind the C ABI. Reference **GabKit.Mono** (`mono/GabKit.Mono`), which
  carries the generated bindings (`GabKit.g.cs`); never hand-write P/Invoke or use `[DllImport]` with marshalling.
- The game builds against `~/ws/gabkit/zig-out` (bindings, desktop library, `zig-out/cross/android/<abi>/libgabkit.so`).
  After a GabKit merge those are rebuilt in the GabKit checkout; if bindings look stale, ask the GabKit side to
  rebuild rather than editing generated files.
- Gum-format screens bake with `gum/scripts/snkrx-bake.sh` (see its header for `SNKRX_TEXT_SCALES`,
  `SNKRX_EXTRA_TEXTURES`, `--cs-namespace` typed bindings).

## GabKit UI (gkui)

- **Sources** are `.ui.zon` files (components, screens, states), baked to `.uib`. Game code reaches nodes through
  generated typed bindings (C#; typed Zig node ids at U4a), never by looking up names.
- **Canvas:** set `.canvas` to the design resolution and optionally declare a `.scaler` beside it.
  Imported Gum screens use `letterbox`. Use `scale_with_screen_size` and `.screen_match_mode = .expand`
  for an edge-to-edge canvas that keeps every device at least as large as the design in canvas units.
  Pass the host's drawable metrics to layout for safe insets. See the Canvas scaler section of `docs/ui-stack.md`
  for overrides, physical sizing, and full-bleed backgrounds.
- **Soft keyboard:** `ctx.startTextWith` picks the keyboard type and is the only call that turns on `.key`
  editing-key events (plain `startText` keeps raw keys); `.keyboard_inset` / `ctx.keyboard_inset` give the
  keyboard height in drawable pixels (API 30+) so a game can lift its field (`docs/host.md`, Text input and
  the soft keyboard).
- **From Gum:** `ui/tools/import.zig` converts a `.gumx` project and writes a report of what did not map; read the
  report and give each imported screen one visual check.
- **Edit visually** with `cd host && zig build ui-editor -- <project dir | file.ui.zon>`: every committed edit is written
  to the `.ui.zon` at once (undo is the safety net), so use `--copy-to DIR` to experiment on a copy. See `docs/host.md`
  "UI editor".
- **Check a screen** by rendering it (`cd ui && zig build shot -- …`, from milestone U2) and looking at the PNG next to the reference.
  A clean bake or a passing test is not a visual check.
- **Text** goes through text styles (font chain, size, mode SDF or bitmap, effects). Frame order: layout → glyphs →
  `takeUploads` (apply atlas uploads) → draw. Prewarm a screen's strings before it opens. No emoji or colour fonts;
  text symbols render through the bundled font or OS fallback.
- **Rich text** (U3b, see `ui-stack.md`): strict TMP-style tags, `\<` and `\{` escape a literal `<` or `{`;
  translated strings are validated against the source string's tags at bake and localization import.
- **Soft masks** (U8, `docs/ui-stack.md` "Soft masks"): `.mask = true` on a node makes its sprite or nine-slice shape the alpha mask of all its descendants (`.mask_show_graphic`, `.mask_invert`); no off-screen pass, nesting depth 2, hits are not alpha-tested, the raylib renderer ignores masks. Demo: `cd host && zig build mask-demo -- --check`.
- **Editor widgets** (`menu_bar`, `splitter`, `color_picker`, context menus; `docs/ui-stack.md` section 6, U4e): menu items are a caller-owned `[]Item`, popups are the modal popup layer, splitters write pane sizes into the tree, the host needs `Config.secondary_button` for the right button; recipe in `host/tools/editkit-demo.zig`.
- **Text input** is `gk_ui_controls.TextInput` (editing model, IME preedit, caret blink, password mask) bound to authored
  text, caret and highlight nodes; the host forwards key, text and editing events and places the IME with `caretRect`. It is single-line, or multi-line with `Config.multiline`; text wider than the field scrolls to the caret when the value node sits in a `clip = true` parent (pattern: `host/tools/controls/Fld.ui.zon`, `Notes.ui.zon`).
- **Controls** are `gk_ui_controls.Controls` over a `Screen`: button, toggle, check box, radio, tabs, scroll view,
  draggable and text-input focus, bound by behavior names in the `.ui.zon` (`.behaviors = .{ "button" }` with a `button`
  state category: `enabled`, `highlighted`, `pushed`, `disabled`, `focused`; gumkit's `ButtonBehavior` names also work).
  Feed it `pointerDown/Move/Up/Cancel`, `hover` (mouse), `wheel`, `key` and `step`, drain `poll()`. Hover, wheel and
  cursor shapes need `.hover_and_wheel = true` in the host config. Recipe: `ui/src/controls/controls.zig` header and
  `host/tools/controls-demo.zig` (`cd host && zig build controls-demo -- --check | --shot out.png`). Also a slider, number
  field, recycled `list_view` (10,000 rows, `setRows`/`setCount`/`pollRow`), popups with dropdown and tooltip (hidden
  direct children of the root, last); `setPointerMods` carries the pointer modifiers; PageUp/PageDown are `Key`s.
  Editor widgets: `tree_view` (`setRows` + `setNodes` over your pre-order `tree.Node` array; folding, selection, rename and
  drag-reparent events, you apply the move) and `property_grid` (`setRows` + `setProps` over your `props.Prop` array;
  `prop_changed`/`prop_committed`/`reset`, you apply the edit and call `setPropValue`); recipe `host/tools/dataviews-demo.zig`.
- **Hot reload** (Debug only, `-Dui-hot-reload`): load screens from the `.ui.zon` sources with `host.ui_reload.Reload`, edit,
  wait ~2 s, then `expect` or shoot the result; a failed bake keeps the old screen and logs `ui_reload:`. Re-do `reserve*`,
  runtime items and textures in the reload callback. Recipe: `docs/host.md` "UI hot reload"; contract: `docs/ui-stack.md`.
- Motion: declare `.transitions` per state category in `.ui.zon` and call `Screen.step(dt_seconds)` each tick. Animation
  you start from code (slide-in, pulse, punch, shake, colour loop, timelines) is `gk.motion.Motions` (docs/motion.md):
  `screen.reserveMotionBinds(n)` once, `node.tween/tweenTo/punchFrom/shake(&bank, target, ...)`, then each tick
  `bank.step(dt_game, dt_real)` and `screen.applyMotions()`; a direct `node.set` or a state selection cancels the motion.
  The bank must outlive every screen bound to it (deinit screens first) and must not move.
  `ui_policy.tween` stays for the C ABI. Recipe: `host/tools/motion-demo.zig`. Never build on Gum's `InterpolateBetween`,
  Tweener or `.ganx`.
- UI particles: a node with `.particles = .{ .effect = "id" }` plays a `gk_particles` effect at its paint order, under its
  clip, mask and pose. Own an `gk_ui_fx.Fx` (`bind(&tree)` once the screen is at its final address, each frame `_ = try step(&tree, screen.view, .{ .real, .game })` before `collectPaint`, which returns whether the layout ran),
  pass `host.particles.uiParticles(..., fx.batches(), ...)` as `UiLayer.particles`; `burst`, `play`, `stop`, and
  `fly(&tree, screen.view, source, .{ .target, .count, .layer })` with `takeArrivals` to tick a counter (`layer`: an overlay particle node
  that draws the flights outside a list's clip). `setEffects` in the frame a `particles.Watcher.update` returns true, before `Watcher.collect`. Pools are fixed at `bind`. Recipe:
  `host/tools/uiparticles-demo.zig`; contract: `docs/ui-stack.md` "UI particles".
- Buttons: `controls.bindButton(id, behavior, &feel)` or `setBehavior` / `setFeel` / `setMotions(&bank)`. Behaviours:
  `tap`, `.hold_confirm = .{ .duration }` (`hold_progress`, `held`, `hold_canceled`; a quick tap does nothing) and `.repeat`
  (`clicked` at once, then `repeated` n, accelerating); step controls with the real dt and call `keyUp` for keyboard holds.
  A feel's sounds and haptics come out as `cue` events (ids) for the host to play; `Config.auto_device` + `hover` /
  `pointerDownAs` pick mouse or touch at runtime (the host's `ctx.pointer_device`). A feel's poses compose on a rest pose
  (`setFeelRest`) and it owns its node's paint channels. `.hit_padding` on a node grows its touch area. Recipe:
  `host/tools/button-demo.zig`; docs/ui-stack.md "Button behaviours and feel".
- Post and lighting (`docs/host.md`, "Render targets and post-processing", "HDR post", "2D lighting"): opt-in, a game that
  never calls `enablePost` / `enableLighting` is byte-identical. `Config.hdr = true` (medium/high; falls back to RGBA8 when
  the GPU lacks RGBA16F, check `drawer.hdrActive()`) makes lights brighten past the albedo; `Params.tonemap`
  (`.auto` = `.neutral_2d` under HDR, which leaves sprite art alone below the highlights; `.pbr_neutral` is the exact Khronos curve for 3D; `.agx`, `.agx_punchy`, `.none`), `exposure_ev`, `posterize` + 8x8 Bayer dither, `grain`
  (seed = frame index) run in the one composite pass (order: bloom, exposure, tonemap, grade, vignette, flash, grain,
  posterize). `Config.pixel_height = 360` renders the world at that height and upscales sharp-bilinear: draw relative to the
  snapped camera and pass its fraction (0 to 1) as `Params.subpixel`; `drawer.postPixelScale` gives layer units per texel and the
  target has one overscan texel right and bottom. HDR and pixel_height are set at `enablePost` / `setPostConfig` outside the
  compose window. With Effekseer, warm `manager.warm(effects, .{ .format = drawer.postWorldFormat() })` after `enablePost`. Recipe: `host/tools/hdr-demo.zig`.
- 2D light contributors (`docs/host.md`, "Light contributors and point shadows"): register with
  `drawer.prepareLightContributor(item, hint)` at a frame boundary and submit through `LightLayer.contributors`.
  Use `gpu.shadow2d.Shadow2d` for point-light shadows from world-space boxes or simple polygons. Keep the owner at a stable
  address in heap or static storage, prepare with `Shadow2d.hint`, and release the registration before deinit.
  Recipe: `host/tools/lighting-demo.zig` with `--shadows`.
- Tooltips: `controls.setTooltipCards(&card_nodes, .{ .fill, .links }, .{})` (hidden last root children) and
  `setTooltipSource(node, .{ .subject = .{ .kind, .id }, .strategy })`; GabKit owns the triggers (mouse dwell and travel,
  focus, touch tap and swap, long-press on a button without a click), the relation resolver (dedup, no self or ancestor
  links, depth limits), nested cards and placement. `fill` writes a subject into a card and names its link rows (only its own card's subtree; a tooltip call from `fill` or `links` returns `error.InvalidState`). `SourceInfo.long_press` overrides the derived long-press. A recycled row sets its source in the row binder. After a
  hot reload call both again. The older `setTooltip` text tip still works. Recipe: `host/tools/tooltip-demo.zig`;
  docs/ui-stack.md "Global tooltip (U12)".

## Dev loop

- A desktop game's `build.zig` calls `host.addGame` (`host/build.zig`; `.create_game` returns the game module per profile, like `addAndroidApk`), which gives two fixed profiles: **dev** (Debug, Zig's
  own x86_64 backend on Linux, dev tools and agent control on) and **release** (LLVM ReleaseSafe, nothing dev-only).
  Never pick a profile with a per-command flag; `zig build release` builds the release profile.
- **One watcher per worktree:** run `zig build dev` once, in the background. It rebuilds on save, relaunches the game after
  each successful build (the old game keeps running after a failed one) and writes `.gk-dev/status.zon`:
  `.{ .build, .ok, .errors = .{ .{ .file, .line, .column, .message } }, .bin, .finished, .started, .building }` (`.finished`
  and `.started` are wall-clock ns; `.started` is a lower bound of the start of the build the result belongs to).
- **Your compile check is a build that started after your last save:** after the batch of edits run
  `.gk-dev/gk-dev wait FILE...` with every file you wrote (`--timeout SECONDS`, default 120). It computes `save_time` = the
  newest file modification time + 10 ms (never `date` in a later call: that is after the build that has your edit), waits for
  `.started > save_time` and `.building == false` in the status, and prints `{"ok","build","errors"}`; exit 0 ok, 1 build
  failed, 2 timeout. A build running when you saved never qualifies: a build-start marker the build prints stamps `.started`
  before any step reads a source, for every directory under the game's build root, `host/`, the GabKit core root and the
  dev executable's module trees. On a timeout the edit was outside those roots, in a directory created since the last
  configure, or the watcher is down or busy: never trust an older status (there is no touch-`build.zig` fallback). A step you
  add to `game.dev_build` that reads files must `dependOn(game.marker)`. Do not run one-shot `zig build` for the dev
  profile. `zig build dev -- --clean` restarts from nothing when an incremental build looks wrong; arguments after a second
  `--` go to the game. Stop the watcher by PID when you finish. Details: `docs/dev-loop.md`.

## Verify in the game

- `zig build test` (Zig) or the game's test suite proves the headless rules only; device behaviour, GPU drivers and
  60 fps need a device run.
- Drive the game with `--gk-script flow.zon --gk-headless`: taps by UI node path, keys, text, `expect` and `shot` steps,
  exit 2 on a failed step (`docs/host.md`, Agent control). Register the UI screens with `ctx.agent.addScreen` and call
  `host.agent.captureFrame` after presenting.
- Or attach to a running development build: `game --gk-listen`, then `gk-ctl wait-ready`, `tree`, `query`, `tap`, `shot`
  (`docs/host.md`, Agent control: live; in a game repo built with `addGame`, `zig build gk-ctl -- wait-ready` is the convenience form and reports any failure as exit 1; for scripted loops and exit codes (2 failed step or expect, 3 no game) run the binary `zig build gk-ctl-bin` installs, `zig-out/bin/gk-ctl`, from the build root); expose game values with `ctx.agent.registerQuery`.
- After pulling a newer GabKit, rebuild, rerun the game's tests and re-render its screens.
