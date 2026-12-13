# GabKit UI: our own UI stack

**Status: U1 source format and bake implemented.** Decided 2026-11-19: GabKit stops depending on Gum (editor, `.gumx` files, gumcli,
Gum.MonoGame) and owns the whole UI stack. resss02 and snkrx both moved to it. The Gum runtime, the Gum importer
(`ui-import`, `addUiBake`'s `.gumx` option) and GabKit.Mono were removed (owner decision GKIT-D142: not used any more); this document is the whole UI stack.

| Decision | Choice |
|---|---|
| Name | **GabKit UI** (short **gkui**; binary magic `GKUI`); files `.ui.zon` (source) and `.uib` (baked) |
| Authoring | Specs written by the developer and agents (code that generates UI files), plus a full visual editor |
| Source format | ZON text files, baked to a binary the runtime loads |
| Layout | Our own one-pass measure/arrange model, not Gum's semantics |
| Text | Our own shaped engine for every script ([§5](#5-text)), replacing Gum's BMFont pages |
| Editor stack | Native Zig app, Dear ImGui (docking branch, through cimgui) for panels, the runtime in-process for the canvas |

## 1. Why

- **Text.** Gum draws baked bitmap pages, one glyph per UTF-16 `char`: no CJK at scale, no shaping, no right-to-left.
- **Layout.** Gum's layout reads sizes before the pass computes them, so one pass is not always final
  (Gum's "fixed point" problem). Incremental updates have to run a probe pass to stay correct, and some trees
  never settle. A model without stale reads is incremental by construction.
- **Parity cost.** Every Gum feature we use has to be reverse-engineered and kept pixel-identical to a moving
  upstream. Once nobody authors in the Gum editor, that cost buys nothing.
- **We already own most of it.** The runtime, the bake, the draw list, the controls and resss02's
  generator (`gumkit`, ZON-only since U4b) are ours.

## 2. Pieces

```text
 Zig specs ──generate──► *.ui.zon ◄──read/write── editor (native, in-process runtime)
                            │
                         ui-bake ──► typed Zig bindings and font catalog
                            ▼
                         *.uib
                            ▼
 runtime (Zig)   tree · layout · states · shaped text · emit
                            │
                            ▼
 hosts           SDL3 + SDL GPU (games) · raylib (tools, tests)
```

The UI package exposes `gk_ui`. Enable `.text = true` in the package dependency for `gk_ui_text`.
Load the `.uib` and its [font catalog](formats/ui-fonts.md) with
`ui.Project.loadWithCatalog(allocator, bytes, catalog)`. Create the text engine with
`catalog.createEngine(gk_ui_text, allocator, project, font_assets, options)` and host-supplied font bytes,
then call `project.create` or the generated screen's `create` method.
Pass `engine.apiEngine()` in the tree creation options. Keep the project bytes, font bytes, project and engine
alive until the trees are destroyed with `screen.deinit()`. Keep each engine and screen at a stable address
once code holds pointers to them.

- Use `screen.setCanvas` with device and optional reference dimensions, `setZoom` with a multiplier,
  `setSafeArea` with device pixels in left/top/right/bottom order, and `setLocale` with the BCP 47 tag,
  interface layout direction and optional string lookup. An interface direction change alone reuses text layouts.
  Call `refreshText` if translations change while switching direction with the same tag and lookup.
  The text engine's `interface_direction` option controls neutral text. `setTextScale` updates the supplied engine and the screen. Refresh other screens
  that share that engine with `refreshText`. `Screen.useFontSet(&engine, name)` does the same for a font set switch ([text.md](text.md#font-sets)).
- Call `screen.frame()` to lay out, gather glyphs and take uploads. For each upload, request its page
  description with `frame.atlases.get(upload.atlas)`, create or update the GPU texture, then draw
  `frame.list.commands`. Keep a GPU atlas per text engine, including when it serves several trees.
  Consume each frame before requesting the next one on that engine. When a mass update exhausts pinned atlas
  space, flush pending releases through the concrete engine and retry. The raylib backend limits outlines
  to the SDF's sampled distance range and uses plain coverage for bitmap glyphs. See [text engine integration](text.md).
  Under memory pressure `Engine.trim()` frees the unpinned dynamic atlas pages and the layout scratch above the reserve; `engine.ui`
  calls it on `low_memory` (see [text.md](text.md#rasterization-and-atlas)).
- `screen.hitTest` takes device pixels. `screen.read` returns the rect and measured size in canvas pixels
  and effective visibility through the ancestor chain. The rect includes the node’s and its ancestors’ paint
  transforms and position offsets. The measured size comes from layout. Hidden nodes may
  retain their last laid-out geometry. `screen.commands` returns the subtree's half-open range in the
  current display list, including its scissor commands. Call `frame` after mutations before reading the range.
- `ui-bake --emit-zig FILE` emits `screens` and `components` with the document names as Zig declarations.
- `ui-bake --stats` prints the bytes each record array takes in the baked file and the bytes of each document's clips.
  A content hash covering the whole `.uib`, including the schema, is checked on creation and binding.
  A `structure_hash` constant covers only what typed code depends on, for [hot reload](#hot-reload).
  A generated `nodes(&screen)` accessor returns typed handles by baked ordinal. For example,
  `nodes.@"/Header/Title"().set(.text, .{ .literal = "Forge" })` writes a label. Use `@"/"()` for the root
  and `setState("category", .state_name)` on a handle for a stateful instance. Generated components also
  expose `reserve(&screen, count)` and `add(&screen, parent_id)`. The latter returns handles for that item.

### Bake from a dependent build

A game that fetched the release tarball (`scripts/package.py`) has one dependency, `gabkit_host`, and reaches the UI
package through it: `@import("gabkit_host").gabkit_ui_build` is the build helper module and
`dep.builder.dependency("gabkit_ui", ...)` is the target-configured package (a checkout consumer may instead declare
`gabkit_ui` as a path dependency and `@import("gabkit_ui")`). In the game's `build.zig`, pass the target-configured
dependency to the build helper. The tools run for the build machine, and the bindings module imports the game's
target-configured `gk_ui`. `addAssets` with a `.ui_bake` input is not available to a tarball consumer until the
prebuilt tools exist (R8 of the 0.1.0 plan): `ui/build.zig` builds `ui-bake` only when it is the root package.

```zig
const host = @import("gabkit_host");
const ui_build = host.gabkit_ui_build;
// Inside build(), with the game's target, optimize, and module.
const gk = b.dependency("gabkit_host", .{ .target = target, .optimize = optimize });
const dep = gk.builder.dependency("gabkit_ui", .{ .target = target, .optimize = optimize });
const baked = ui_build.addUiBake(b, dep, .{
    .project = b.path("art"),
    .out_name = "game.uib",
    .fonts = b.path("font-map.zon"),
});
game.addImport("gk_ui", dep.module("gk_ui"));
game.addImport("ui_bindings", baked.bindings);
game.addAnonymousImport("game.uib", .{ .root_source_file = baked.uib });
game.addAnonymousImport("game.uib.fonts.zon", .{ .root_source_file = baked.font_sidecar.? });
```

`project` is the common input root for source documents and referenced assets. The staging filter includes
image files, fonts, and `.zon` and `.json` data by default. Set
`include_extensions` to a list of case-sensitive suffixes to override those defaults, or to null to
stage all file types. `exclude_extensions` takes precedence. For source directories the helper skips
`.git`, `.zig-cache`, `zig-pkg`, `zig-out`, `bin` and `obj` directories. Staging copies regular
files, so put linked assets directly in the source tree. The cache tracks staged file contents and the font
map and palette files. Editing an unrelated file such as a C# source leaves the staged inputs unchanged.

`project` must hold native `.ui.zon` documents. `baked.binding_source` is the generated Zig file,
and `baked.font_sidecar` is available when a font map is passed. `palette`, `rich_names` and `verify` forward to the
existing tools. `rich_names` is the `names.zon` of `ui-bake --rich-names` (`<icon=name/>` textures, rich styles and
text effects, [formats/rich-text.md](formats/rich-text.md)); an icon's `.value` is a PNG path relative to `project`. Ship the texture and font files the outputs reference alongside the blob or in the
application's asset package. The font map's file paths are copied to the catalog and resolve relative to
the game's chosen font asset root.

The `test` step runs the dependent-build fixture as part of the UI test suite. To run the fixture on its
own, use `cd ui && zig build test-consumer`. It bakes a native project and a project with an icon (`rich_names`), then
loads the output through the generated bindings in a headless test.

### Hot reload

In desktop development builds, editing a `.ui.zon` source, the palette, the font map or a referenced texture updates
the running game's screens within about a second and keeps UI state where it can. `ui.HotReload`
(`ui/src/reload.zig`) does it; hosts reach it through `host.ui_reload` ([host.md](host.md#ui-hot-reload)). Nothing in
the runtime references it, so a build that never names it does not contain it; the host gates it behind
`-Dui-hot-reload` (default on for Debug only).

- **Load from the sources.** `HotReload.init(gpa, io, .{ .dir = "ui" }, &diagnostics)` bakes the directory in-process
  with the same code as `ui-bake` (no verify pass), so the running project always matches the disk. Create screens with
  `reload.create(allocator, &screen, "DocName", create_options, callback, userdata)`, which creates one from the
  current project and registers it. A screen made by hand with `reload.project().create` must be registered with
  `reload.add(&screen, ...)` right after: **every screen created from `project()` must be registered**, because a
  swap frees the old project and an unregistered screen would be left borrowing freed memory (Debug builds assert that
  a registered screen belongs to the current project; they cannot see an unregistered one). Only registered screens
  remember their state selections (an opt-in flag, `Tree.remember`, so other screens never allocate for it). The
  screen's address must stay stable.
  `Options` also takes `.palette`, `.font_map`, `.rich_names` (as `ui-bake --palette/--fonts/--rich-names`),
  `.bindings` (below) and `.poll_interval` (seconds, default 1).
- **Watch.** `update(dt)` once per frame adds `dt` and, once per `poll_interval`, stats every input of the last bake:
  each `.ui.zon`, the directory of each (so a new or removed file is noticed), the palette, the font map and each
  texture file the model references, comparing mtime and size. No threads; the poll allocates nothing while nothing
  changed. `check()` looks now. The result is `Outcome`: `.idle`, `.unchanged` (a file was touched but the baked blob
  is byte-identical and no texture or font map moved: nothing happens), `.assets_changed` (the blob is identical but a
  texture file or the font map changed: nothing is swapped, but the report is published and the callbacks run, so a
  same-size texture repaint reaches the game), `.reloaded` or `.failed`. The stamps of known files are taken before
  the bake. A file first referenced by the bake is stamped after it, and left unknown (so the next poll looks again)
  if its time is newer than the bake start; an edit within a few milliseconds of that boundary can still go unseen
  until the next save.
- **Errors keep the old UI.** A bake or swap error (a parse error, an unresolved reference, a text style the engine
  does not have, a screen whose document disappeared) leaves the running project and screens untouched, logs the
  diagnostic once under `ui_reload`, and keeps it in `reload.diagnostic()` (null again after the next good reload) so
  a game can draw an overlay. The next retry is the next change to any input. A text style missing from the engine is
  an error because the engine's styles are fixed at start-up: rebuild the game and its font catalog.
- **Swap.** Every registered screen is recreated from the new project; if any cannot be, none is swapped. Running
  transitions of the old screens are finished first, so a mid-flight value is not carried. Then each old screen is
  deinitialised and `screen.*` is replaced in place, so the agent control's `addScreen` pointer stays valid. The old
  project is freed after the swap: never keep `reload.project().model` slices across a reload. The view carries over,
  except that a reference equal to the old document's canvas follows the new document's canvas (an explicit
  `setCanvas` reference stays).
- **What survives** (matched by node path from the document root; a node that no longer exists is counted in
  `Report.dropped`): the state selected per node and category through `setState` (replayed in last-write order),
  every property written through `set` or `setRich` (text, visibility, alpha, offsets, tint and so on; the source value
  no longer applies to that property on that node), `setTextArgs` arguments, `setPaintTransform`,
  `setPositionOffset`, and the screen's view (canvas, zoom, scaler, safe area, DPI) and locale. Transitions started
  by the replay finish at once. The carried value is the node's current one, so a property a later state selection
  overwrote carries that state's value (the replayed selection gives the same result); a `text` the sources or a state
  put there, such as a localized template with its key, is not carried and stays the new source's. A node that showed a
  texture set at runtime (`setTexture` with a `registerTexture` name, or any name absent from the new model) keeps
  the source's texture and counts in `dropped`: call `setTexture` again in the callback. Clips on the screen root and
  on component instances play on by name at the same time and under the same handle, and clips on runtime items are
  dropped ("Playing clips", "Hot reload"); motions bound with `bindMotion` move to the node with the same path
  (docs/motion.md, "UI binding").
- **What does not, so re-do it in the callback:** runtime items (`addItem`, counted in `Report.items_dropped`), the
  `reserve*` capacities and `reserveTransitions`, runtime textures (`registerTexture`) and nodes pointing at them,
  `setDynamicPaint`, tweens in flight, and any node id the game cached. When `report.structure_changed` is set (a node
  was added, removed, renamed or moved in this screen: computed per screen from the node paths, with or without
  `Options.bindings`) the ordinals shifted: ids from `find`, generated `Nodes`/`TypedNode` values and
  `gk_ui_controls.TextInput` bound to the old tree address the wrong nodes, so rebuild them by path in the callback.
  `gk_ui_controls.Controls` has `rebind()` for this: call it in the callback (or after `check` reports `.reloaded`). It
  binds the new tree by behavior name and carries `checked`, `three_state`, radio group names, the selected tab, scroll
  offsets, `setEnabled` flags and the focus over by node path, dropping what no longer exists, cancels pointers in
  flight and drops queued events.
  The callback is `fn (userdata, screen: *Screen, report: *const Report) anyerror!void`, run per screen after the
  swap and after an `.assets_changed` outcome.
- **Report.** `generation`, `bake_ns` and `swap_ns` (measurement only), `carried`, `dropped`, `items_dropped`,
  `structure_changed` (above; per screen in the callback's copy), `bindings_stale`, `fonts_changed` (the font map
  changed: restart, the text engine keeps its styles), `textures_changed` (a texture file changed: reload it on the GPU;
  sizes read by the bake are already new) and `texture_table_changed` (a texture was added, removed or reordered, so
  baked `TextureId`s shifted: remap `Frame.ui_textures` and any renderer or GPU cache keyed by them, and runtime texture
  ids, which are the table length plus a slot).
- **Typed bindings.** `ui-bake --emit-zig` also emits `structure_hash`, a hash of exactly what the typed code depends
  on (document and node ordinals, per-node setters, state enums). Pass the generated
  `.bindings = .{ .content_hash = b.content_hash, .structure_hash = b.structure_hash }`. While the structure hash
  matches, the project and every reloaded screen carry the compiled `content_hash`, so `nodes(&screen)` keeps working
  through text, size and colour edits (the hash is taken from the decoded model, as the runtime sees it). When a node is
  added, removed or renamed, a setter appears or disappears, or a state enum changes, the reload still shows the new
  layout (use path-based handles), `Report.bindings_stale` and `reload.bindings_stale` are set, and the log says
  "structure changed: rebuild needed for typed bindings".
- **Cost.** `ui-reload-check <dir> [--palette p.json] [--runs N] [--bindings]` bakes the directory as a reload does
  and prints the median and worst time. resss02's kit (30 documents, 245 nodes, 65 KB blob) takes about 28 ms in a
  Debug build, about 50 ms with the structure hash for typed bindings (`--bindings` measures with the project's real
  structure hash). Recreating and carrying one small screen
  (`host/example`, one document) took about 30 us after a 0.4 ms bake, also in Debug.
- **For agents.** Edit the `.ui.zon`, wait about two seconds (the poll interval plus the bake), then check: a
  `--gk-script` step that `expect`s the new text or node, or `gk-ctl shot` and compare. If a screen did not change,
  read the log for `ui_reload:` (the diagnostic names file, line and field) or the overlay. Texture and font-map
  edits also need the game's GPU texture or engine reloaded; the report flags them.

## 3. Source format (`.ui.zon`)

One file per component or screen. Text, diffable, hand-editable, generated by specs, written back by the editor.
[UI blob format](formats/ui-bin.md) specifies the implemented source syntax and binary records.
The reader reports unknown fields, wrong value kinds, and duplicate keys with the file, line, column,
and field path.

```zig
.{
    .kind = .component,
    .name = "Kit/CostButton",
    .extends = "Kit/KitButton",
    .root = .{
        .name = "Root",
        .overrides = .{
            .w = 400,
            .@"Content/Label.h" = 52,
            .@"Content/Label.text" = .{ .key = "common.ok" },
            .@"Content/Label.layout" = .{ .column = .{ .gap = 4 } },
            .state = .{ .button = "pressed", .cost = "discount" },
        },
    },
    .exposes = .{ .label = "Content/Label.text" },
    .states = .{
        .cost = .{
            .discount = .{ .{ "Frame", .tint, "iron_dark" }, .{ "Content/Label", .y, 2 } },
            .disabled = .{ .{ "", .alpha, 128 } },
        },
    },
}
```

- **Node fields** include `.size = .{ .w = .fit, .h = 48 }`. A bare size number means pixels.
  Other sizes include `.{ .percent = 50 }`, `.{ .parent = -12 }`, `.fill`, `.{ .fill = 2 }`,
  `.{ .fit = 24 }`, `.{ .texture = 100 }`, `.{ .aspect = 1.5 }`, and `.{ .texture_aspect = 1 }`.
- **Instances** use `.instance = "Kit/KitButton"`. Overrides address `path.property` or a bare
  property on the scope root. Values use the spelling of their underlying property.
- **States** map categories to state names and states to ordered patch tuples. Select states with
  `.state = .{ .button = "pressed", .size = "large" }` on a node or with
  `.@"Buy.state" = .{ .button = "pressed", .size = "large" }` in overrides. A bare
  `.state` override selects states on the scope root. A state patch uses the same value format,
  for example `.{ "Buy", .state, .{ .button = "pressed", .size = "large" } }`. An empty path
  addresses the root. Use `.none` as the category key for uncategorized states. A variant
  cannot redeclare a base category. Matching Gum, each assignment list applies state selections in
  authored order, followed by ordinary writes in authored order. The last write to a property wins.
- **Transitions** declare a tween per state category: `.transitions = .{ .button = .{ .default = .{ .duration_ms = 120,
  .ease = .out_quad }, .states = .{ .pressed = .{ .duration_ms = 60 } } } }`. A state's record replaces the default when
  it is entered. See [states](#6-states-controls-animation).
- **Bake** resolves component and asset references, validates PNG regions, resolves tints using
  the palette, and writes interned strings, a texture table, and pre-order nodes to the `.uib`.
  Text styles and localization keys remain host catalog names.

### Runtime sprite textures

Register a host texture with `Screen.registerTexture(name, width, height, region)` or the equivalent
`Tree` method. Pass the full texture dimensions and either `null` or a pixel rectangle within the
texture. This works with uploaded RGBA, a borrowed offscreen color attachment, or a sprite-sheet
region. A sprite's own `.region` is relative to that registered rectangle. Texture-derived sizing
uses the resulting source extent.

Store the host texture at the returned `TextureId` in the renderer's per-screen texture table.
`CommandList.textures` describes the baked asset prefix. `Tree.textureTableLen()` includes the
runtime registry slots. Runtime IDs belong to one tree, and registration can reuse a vacant slot.
Replace the host table entry before drawing with a newly registered ID. Raylib hosts bind the
model with `Renderer.bind` and pass each runtime texture to `Renderer.setTexture`. The renderer
borrows these handles. The host owns the textures and the tree copies the names and stores metadata.

Use `node.set(.tex, name)` or `node.setTexture(id)` through a generated typed sprite or nine-slice
binding. Switching assets patches paint when the geometry stays the same. Setters allocate no memory
for texture names or handles. The display cache uses its usual warm buffers. Unregister returns
`TextureInUse` while a live node refers to the ID, including hidden nodes. Rebind or remove those
nodes, then retire any frame that used the old ID before releasing its host texture or replacing
the table entry. Discard the old ID when unregistering.

A node can also draw a **rect list**: `node.setRects(items)` takes solid rectangles (`draw.RectFill`, canvas pixels
from the node's top-left, each with a tint) and draws them over the node's sprite and under its text, cut to the node's
rect and multiplied by its alpha, as one display-list command (`draw.Command.rects`). It is for plots: a bar chart or
a timeline of hundreds of bars without a node per bar. The node borrows the slice until the next `setRects` or its
removal; to change it, write the items and call `setRects` again. That re-emits the node's own commands only, whatever
the list's length (an empty list draws no command, so a change to or from empty splices or rebuilds, as below), and
runs no layout. Hot reload does not carry a rect list. In the SDL drawer, a patched list that still draws the same
number of rects (empty, non-finite and outside items draw none) writes its quads into the cached UI layer in place; a
changed count prepares the whole cached layer again. Measured in Debug with 3000 quads and one 64-item list changing
every frame, the whole prepare took 1324 us per frame when the layer was prepared again and 731 us when the list was
patched in place.

Use `Screen.replaceTexture(id, width, height, region)` or `replaceTextureNamed` to update a
registered runtime texture in place. The tree keeps the ID and bindings, validates live sprite
regions and nine-slice borders against the new extent, and marks affected nodes for paint.
Source extent changes trigger layout for nodes whose sizing depends on the changed dimensions.
Set the replacement handle at that ID in the SDL GPU layer's texture slice or via
`Renderer.setTexture` in raylib before drawing the new frame. Retire any submitted work using the
old handle before releasing it.

## 4. Layout model

A two-phase layout in the style of Flutter and UI Toolkit: **measure** passes constraints down and sizes up, then
**arrange** passes final rectangles down. A node never reads a size that the pass has not computed, so one pass is
final.

**Size per axis:**

| Size | Meaning | Gum unit it replaces |
|---|---|---|
| `.px = n` | fixed | Absolute |
| `.percent = p` | of the parent's content box | PercentageOfParent |
| `.{ .parent = n }` | parent content extent plus signed canvas pixels on either axis | RelativeToParent |
| `.fill` / `.{ .fill = w }` | weighted share of remaining stack space or full extent in free layout | Ratio |
| `.fit` / `.{ .fit = n }` | measured content plus signed canvas pixels, with zero as the shorthand default | RelativeToChildren |
| `.{ .texture = p }` | percentage of the source rectangle, full texture, or a 64 px fallback with no source | PercentageOfSourceFile |
| `.aspect = k` | `k` times the other axis | PercentageOfOtherDimension |
| `.texture_aspect = k` | `k` times the other axis times the source rectangle's width/height ratio (reciprocal for height) | MaintainFileAspectRatio |

`min` and `max` clamp the resulting extent. An aspect uses the already clamped other axis. A position offset is
independent of a node's own sizing. Percentage positions resolve from the parent content extent.
These children do not contribute to the parent's fit size on the percentage-positioned axis.

**Containers:**
- `free` places children by anchor, pivot and offset. Its stretch anchor fills both axes subject to min and max.
- `row` and `column` place visible children along their main axis with a shared gap and alignment. Cross stretch
  assigns the available cross extent subject to bounds. Main stretch shares positive spare space equally, with caps.
  Space-between adds positive spare space to the gaps.
- Padding applies symmetrically per axis. Inline anchors, pivots, offsets and stack positions mirror in RTL.
  Invisible nodes leave flow and paint. An `ignore_layout` child contributes no fit size. Native stacks
  place these children freely. Imported stacks set `gum_positions` to use child anchors and pivots, and
  advance from the previous visible sibling's far edge, including visible children ignored by fit.
  A percentage X position in an imported row uses the parent's origin.
- Later, if a screen needs them: `wrap` and `grid`.

**Order of work:** a stack measures its fixed and fit children, then distributes the remaining main extent to
fill children by weight, redistributing shares constrained by bounds. While measuring a fit axis, the parent
passes through its incoming limit. Free containers and imported stacks measure independent children on
an unresolved axis. The fit extent accounts for child offsets and pivots. Imported stacks sum contributions
and gaps along the main axis up to its authored maximum, and take the maximum contribution on the
cross axis. Imported ratios use Gum's stack budget and clamp each share individually.
Arrangement resolves parent-relative children against the measured parent without reopening its size.
Fit text uses the incoming width after padding. Imported text sets `fit_unwrapped` for intrinsic fit width
and uses the authored maximum width to measure height when both axes fit. Emission uses the final content box
for text alignment and wrapping. If a fit-width ancestor measures an unresolved parent-relative label,
it can reserve the label's full-size height. The label uses its shrunk height once its width resolves, and
the ancestor keeps the height it measured.

**Incremental:** a node whose size does not depend on its content (fixed, parent-relative or fill on both axes) is a
**layout boundary**. A change marks its node for measuring and climbs to the nearest boundary; only that subtree
is measured and arranged again. Measure results are cached per node by constraint, so siblings that did not
change return at once. The draw-list cache and in-place patching carry over from the Gum runtime unchanged.

**Also built in:**
- Layout rectangles stay in reference pixels. The emitter snaps unrotated edges with
  `floor(device + 0.5)` after paint transforms and viewport scaling, including at fractional zoom.
  A rotated subtree emits unsnapped quads, glyphs and nine-slices with a device-pixel affine.
  Its bitmap glyphs use linear sampling. A clip in that subtree uses the device-space axis-aligned
  bounds of its transformed rectangle, with each edge rounded outward to an integer pixel. Descendants can
  show through the corners of that bounding box outside the rotated frame, and the default hit test can
  pick them there. A Gum-style host hit policy still gates descent through non-root nodes on their own
  painted geometry. Hit testing respects ancestor scissors and inverse-transforms taps into the rotated
  node's local frame, including links.

### Canvas scaler

Set `.scaler` next to `.canvas` in a screen's `.ui.zon`.

```zig
.canvas = .{ 270, 480 },
.scaler = .{ .scale_with_screen_size = .{ .screen_match_mode = .expand } },
```

Let `P` be the drawable size in pixels and `R` the reference resolution.
The ratios `x = P.w / R.w` and `y = P.h / R.h` express drawable pixels per canvas unit.

| GabKit mode | Unity CanvasScaler | Base scale | Canvas extent |
| --- | --- | --- | --- |
| `letterbox` (default) | Fixed reference with a fitted camera viewport | `min(x, y)`, centered | `R` |
| `constant_pixel_size` | Constant Pixel Size | `scale_factor` (default 1) | `P / scale` |
| `scale_with_screen_size` / `match_width_or_height` (default screen match mode) | Scale With Screen Size / Match Width Or Height | `2 ^ lerp(log2(x), log2(y), match)` | `P / scale` |
| `scale_with_screen_size` / `expand` | Scale With Screen Size / Expand | `min(x, y)` | `P / scale`, at least `R` on each axis |
| `scale_with_screen_size` / `shrink` | Scale With Screen Size / Shrink | `max(x, y)` | `P / scale`, at most `R` on each axis |
| `constant_physical_size` | Constant Physical Size | `screen_dpi / units_per_inch` | `P / scale` |

Match ranges from 0 (width, default) to 1 (height). `reference_resolution` overrides the view's design
reference within `scale_with_screen_size`. `layout.defaultView` uses the document canvas as the design
reference, falling back to the drawable extent. For example, `expand` on a 720 × 1600 drawable with
a 270 × 480 reference gives a 270 × 600 canvas. The host override takes precedence over the document.
Set it with `View.scaler` or `Screen.setScaler`. 

The physical mode supports `centimeter`, `millimeter`, `inch`, `point` (default), and `pica`, with
2.54, 25.4, 1, 72, and 6 units per inch respectively. The host can supply drawable DPI with
`Screen.setScreenDpi`. Missing DPI or values outside [1, 10000] use `fallback_screen_dpi` (96 by
default). `default_sprite_dpi` (also 96) converts source pixels to canvas units using
`units_per_inch / default_sprite_dpi` for texture-derived sizes and nine-slice borders. The conversion
cancels in texture aspect ratios, so a texture-sized axis sets the scale for both axes and preserves
the proportions. Nine-slices also apply the authored `border_scale`. The conversion factor is 1 in
the other scaler modes.

The resolved extent in `Tree.reference` is measured before safe insets and zoom. All screen-filling
modes start at the drawable origin. Zoom multiplies the base scale about the canvas origin. Each safe
inset is `max(0, device_inset - letterbox_margin) / Tree.scale`, where the margin is zero for
screen-filling modes. Layout subtracts the resulting insets from the root's available extent. Screen
roots start at the effective safe area's top-left. Standalone component roots use their placement fields.

For a full-bleed background, set `.ignore_safe_area = true` on a direct child of the screen root and
size it to fill. For a component instance, assign the property in its `.overrides`. The child lays
out against the full canvas and can draw and receive hits up to its edges, including inside the
device insets. It bypasses the root's flow and safe-area scissor. Its own padding, child layout,
and clipping still apply. With letterbox, the full canvas ends at the letterbox margins. Each screen
supplies its own `Frame.canvas_scale` to the host UI layer. Hit tests take drawable pixels. After
layout, use `layout.deviceToCanvas` and `layout.canvasToDevice` to convert points before node paint transforms
and snapping. View changes reuse warmed layout and display-list storage. New text wrap widths or raster
sizes can still grow text caches or the glyph atlas.

## 5. Text

One engine for all text, every script, English included. The U3 [text implementation and host integration](text.md) covers Latin, Vietnamese and CJK.

| Part | Choice | License |
|---|---|---|
| Shaping | HarfBuzz, compiled by the Zig build | MIT |
| Rasterizing | FreeType: its SDF renderer by default, plain bitmaps in bitmap mode | FreeType License (credit in the app's notices) |
| Bidi | SheenBidi (UAX #9) | Apache 2.0 |
| Line breaking | libunibreak (UAX #14, including CJK rules); dictionary breaking for Thai, Lao, Khmer and Burmese; UAX #29 graphemes for cursor and truncation | zlib |
| Fonts | Noto subsets bundled per game, zstd-compressed and memory-mapped, with OS system fonts as fallback | OFL |

- **Pipeline:** text → bidi runs → script and font runs (fallback chain per style) → shaped glyphs → line breaks →
  positioned glyphs. The cache per node keeps shaped lines keyed by text, style and width, as `text_cache.zig`
  does now, over a global cache of shaped words shared by every node.
- **Fonts on phones** (decided 2026-11-19, as UniText): the game bundles Noto subsets for its languages; a run
  whose characters no bundled font covers falls back to the OS's system fonts, ranked by cluster script and request language.
  Emoji_Presentation characters use the style chain’s glyphs. Monochrome text symbols can use system fallback.
  The engine maps compressed files and decompresses each font once into a page-backed region, shared by all faces and styles that use it.
- **Platform settings:** text follows the OS text-size setting; text with no strong direction (numbers, symbols)
  takes the interface direction.
- **Glyphs: SDF by default** (decided 2026-11-19, as UniText). One distance-field glyph serves every size and zoom,
  and outline, shadow and glow are shader parameters, so the per-scale page bake goes away. **Bitmap mode** is a
  per-style option for small and pixel-art text. U3 uses a 48 px SDF base with 6 texels of spread.
  Bitmap glyphs rasterize at the requested device pixel size.
- **Glyph atlas:** a bounded texture array with reference counts and least-recently-used eviction, so a CJK
  session cannot grow memory without limit. Uploads go to the host next to the draw list (a list of rectangles and
  pixels per frame), so hosts stay stateless apart from textures.
- **Baked glyph atlases (GKIT-45):** the asset bake can rasterize each locale's glyphs ahead of time (`.glyphs` on
  a `.ui` folder; `ui-glyph-bake`), one `GKGA` pack per bundle and locale. `engine.loadGlyphAtlas` adds them, several
  bundles at once, as reserved atlas pages
  (uploaded whole once, never evicted, outside the dynamic budget, pixels borrowed from the pack) that serve the same
  bit-identical glyphs with no runtime raster; a stale atlas falls back to runtime rasterizing with identical output.
  See [text.md](text.md#baked-glyph-atlases) and [assets.md](assets.md#glyph-atlases).
- **Pre-warming:** at language load, a game's string table is shaped once, so the first time a CJK screen opens
  rasterizes nothing while the pre-warmed glyphs remain in the atlas. Match the screen’s language, width and line cap
  when pre-warming ellipsized text.
- **Cold glyphs and `prewarmSet`:** a cold layout costs its missing glyphs, about 0.7 ms each (FreeType's
  bitmap-to-SDF, 98% of the time; font loading is not the cost). The engine rasterizes a layout's missing glyphs on up
  to three short-lived worker threads beside the engine thread, each with a private FreeType library over the same
  read-only font bytes, so the pixels are bit-identical to the single-thread result; the engine thread copies them into
  the atlas. The first miss of a layout starts the batch, so a warm layout pays nothing. `prewarm` and `prewarmAt` batch
  too. Layouts that games render per frame with `use_reserved_layout` or `reserve_layout` keep their zero-allocation
  promise and rasterize inline. `Options.raster_threads` sets the worker count (null = up to three, 0 = none, above 7
  clamped to 7). FreeType allocations on the worker threads are not in `native_alloc` counts. For a load screen or a
  locale change, warm the character set instead:
  `_ = try engine.prewarmSet(.{ .scripts = &.{.latin}, .glyphs = string_table_chars, .lang = "ja" })` blocks until
  resident (the engine thread rasterizes beside the workers) and returns the number of glyphs it could not make resident
  (the atlas had no room, or an allocation failed); `prewarmStart` plus `prewarmPoll(64)` once per frame does it without
  stalling the frame (each poll is bounded; an error ends the warm; a new `prewarmStart` cancels a running one);
  `prewarmFinish` waits for one in flight and returns the same count. While an async warm runs, layouts rasterize their own glyphs on
  the engine thread, because the warm owns the workers. Apply `takeUploads` before drawing. Measured (`zig build
  text-bench`, ReleaseFast, bench lock, load about 4): cold Japanese paragraph (41 new glyphs, plain) 30.0 ms before,
  10.0 ms after (rich 33.9 ms before, 11.4 ms after; 30.2 ms with `raster_threads = 0`); `prewarmAt` of the paragraph
  30.1 ms with threads off, 9.9 ms on; `prewarmSet` of Latin plus the paragraph's characters (728 glyphs in the atlas
  afterwards) blocks for 52 ms, against 174 ms with threads off, after which the paragraph's first layout takes 51 us
  and 3.5 KB of Zig allocation; the async form costs 0.65 ms to start and at most 0.83 ms per 64-glyph poll; the warm
  200-string screen stays at 0 bytes and about 680 us. The 2.3 MB the first layout allocates is the atlas page (2 MB,
  once per engine) and scratch, not per-layout garbage.
- **Changing labels:** reserve the [shared text engine](text.md#reserving-capacity-for-changing-strings) once at
  boot. After expanding any runtime items with `Tree.reserve` and adding them, call
  `node.reserveText(storage_bytes, argument_bytes)` on each changing label. Budget
  the largest UTF-8 string, localization key, or encoded rich record stored by that node. Reserve
  nodes that can reflow when nearby text changes as well. Pass zero storage bytes if the node's
  string is fixed. The storage and argument byte budgets together hint at a minimum class size.
  The engine chooses a class for each request, so the node can move between classes as the text
  changes. Use `node.reserveTextInClass(storage_bytes, argument_bytes, class_index)` to pin the
  class. A pooled component slot keeps its text
  reserve when reused. Use `rich_wire.encodedSize` to size a representative rich record. Pass the total argument bytes for
  `setTextArgs`, or null for labels without arguments. For runtime rich text and template substitution,
  reserve shared encoding, decoding and substitution buffers with
  `screen.reserveRichText(wire_bytes, rich_capacity)`. Include the rich table counts and the
  template byte count plus the replacement bytes at every matching slot.
  `Screen.reserveCommands(frame_commands, node_commands)` budgets the full display list and the
  largest single node's patch. Count glyphs, icons, decorations, sprites and scissor commands in the
  frame, and the text quads plus any sprite on a single node for the patch.
  Warm the screen after reserving. Later in-budget label updates through `set(.text, …)`, `setRich`,
  and `setTextArgs` reuse that storage through layout and command emission. Larger inputs still work
  with ordinary allocator growth. Rich markup parsed at runtime uses caller-owned buffers sized
  separately with `rich.Capacity.markup`.
- Enable **shrink to fit** with `.shrink = .{}` in the node's `.text` record. The default
  `min_scale` is 0.6. Use `.shrink = .{ .min_scale = 0.5 }` to change it. The patchable `.shrink`
  property accepts `null` to disable it.
  It requires `wrap = .none` and supports explicit line breaks. The engine measures the widest
  retained line after `max_lines`, including the ellipsis, against the content width after padding.
  An outline reserves its width on each side. If the text exceeds that space, the engine scales the
  font by available width divided by advance and rounds the reduced base size down to a whole device
  pixel. The lower bound is `ceil(authored_device_size * min_scale)`, with a minimum of one pixel.
  Rich spans use the same resulting scale. Fit height, alignment and link hit cells use the resized
  layout. A fit width grows at the authored size up to `max.w`, then shrinks text to the capped
  content width. An uncapped fit width and a width derived by aspect from fit height use the authored size.
  Text that still exceeds the width at the minimum size follows the usual overflow and clipping rules.
  snkrx's C# `FitLabel` adds a margin and goes back to full size when fitting would require a scale below 0.6.
- **Effects:** outline, shadow and glow from the SDF; in bitmap mode, outline and shadow from the rasterized glyph.
- **Rich text** (U3b; owner decisions 2026-11-19): TMP-style tags with a strict grammar (properly nested, explicitly
  closed, a whitelist; an error, never silently literal): `<b>` `<i>` `<style=name>` `<color=palette|#hex>`
  `<size=%|em>` `<icon=name/>` `<link=id>` `<fx=name>` `<nobr>` and `{0}` arguments. `\<`, `\{` and `\\` escape.
  Translated strings may use `<color>` and `<size>`; a nested size replaces the outer one instead of compounding.
  A string becomes plain text plus flat style runs over codepoints (no tree), parsed at bake and at localization
  import, so static and translated strings are never parsed at runtime; runtime strings use a push/pop builder,
  and `{n}` arguments are inserted as plain text, never parsed. Only shaping attributes (face, weight, real italic,
  features, language) split shaping runs, with full context; paint attributes (tint, size in SDF mode, underline,
  synthetic bold, effects, links) apply per glyph after shaping, the whole grapheme cluster taking its first
  codepoint's style (the validator warns at a split cluster). Icons are U+FFFC glyphs replaced after shaping and
  drawn in the same draw list. Each glyph carries its style, link, effect and logical order, so a tap resolves to a
  link id and a typewriter reveal follows logical order. The bake checks each translation's icons, links and
  arguments against the source string at localization import. Declare rich strings in the
  [UI source format](formats/ui-bin.md#source). `gk_ui.host.rich.Builder` produces attributed text
  for `NodeHandle.setRich`, which copies into the node's retained storage. `NodeHandle.setTextArgs`
  copies the argument table and its strings for baked and localized rich templates. Pass null to
  clear the arguments. For builder output, append arguments with `Builder.argument` before calling
  `setRich`.
- **Text effects** (X2): `<fx=name>` is rendered through a hook the game fills; GabKit ships five effects on the same
  hook. The hook is `gk_ui.text_fx` (`ui/src/text_fx.zig`), the built-ins are `gk_ui_fx.text` (`ui/src/fx/text_defaults.zig`),
  which imports only the public hook and `gk_rng`.
  - *Registering.* `<fx=name>` bakes to the id the bake's `rich.Names.fx` gives it (the same table the game passes to
    `ui-bake --rich-names`); a registry maps those ids to effects and goes in `host.Options.text_fx` (borrowed: keep it
    alive as long as the screen). `text_fx.bind(names, &.{.{ .name = "wave", .fx = wave.textFx() }}, &entries)` resolves
    names through that table and errors on an unknown name (`bindKnown` skips names the catalog lacks). The built-ins
    come as one parameter set: `var set: gk_ui_fx.text.Set = .{ .wave = .{ .amplitude = 6 } }`, `set.bind(names, &entries)`
    (entries for the built-ins the catalog declares under `wave`, `shake`, `typewriter`, `rainbow`, `scramble`; `out` needs up to five slots). The parameters are
    plain fields, so a registry entry is retuned in place and a game can replace a built-in by binding its own effect
    under the same name. No registry, an empty one, or a text with no `<fx>`: the display list is byte-identical to a
    build without this feature. Without a registry nothing runs; with one, a text with no `<fx>` costs one scan of its
    quads' ids per emission. An id with no entry draws plain and counts in
    `Screen.textFxStats().unknown_runs`.
  - *Clock.* Effects read the UI runtime clock, the sum of the positive `dt` given to `Screen.step` (the tick that
    advances transitions; `Screen.setFxClock(seconds)` sets it for shots and replays). A text node also carries its
    start time, the clock at its first draw; new text, a locale change or `Screen.restartTextFx(id)` (start = the clock
    now) restart it, a resize does not. `Screen.setReducedMotion(bool)` (or `Options.reduced_motion`) sets the
    reduced-motion switch effects see.
  - *Shots and replays.* The start time latches at the first draw, so a frame depends on when the text first drew:
    a tool that draws a frame before it sets the clock, or a replay that scrubs, gets different ages from one that does
    not. Call `Screen.setTextFxStart(0)` (any finite time) before the first frame: it rebases the texts that have drawn
    and starts new ones at that time, so a frame is a function of the clock alone (`setTextFxStart(null)` goes back to
    the first-draw start). The twin harness (`twin.zig`) copies the incremental tree's start times to its reference, so
    it compares like with like. `Screen.textFxLive()` is true while a visible text has an effect that still changes with
    time: a host that ticks only while something moves keeps calling `step` while it holds. A text that is hidden, fully
    transparent or culled is not re-emitted and does not count; it re-emits when it shows again.
  - *Built-ins* (canvas pixels, seconds; every parameter has the default shown):
    `Wave{ amplitude 4, speed 0.8 cycles/s, period 10 characters }` lifts each character by a sine along the text.
    `Shake{ amplitude 1.5, rate 30 steps/s, seed }` jitters each character by a `gk_rng` draw seeded from the seed, its
    logical order and the quantized time step, so it is the same for the same clock and independent of the frame rate.
    Wave, shake and rainbow key on the logical codepoint order, not the quad index: the quads of one cluster (a base
    letter and its marks) and the underline or strike under it move and colour together, and a mark does not advance
    the phase.
    `Typewriter{ chars_per_second 30, delay 0, fade 0 characters }` reveals the characters of its `<fx>` span in logical order from the text's
    start time (right-to-left text reveals in reading order); `Reward: <fx=typewriter>100</fx>` starts at once and settles
    when the span is out. Two separate spans with the same id reveal in sequence, the gap between them counting as
    time. A `fade` ramps the alpha of the arriving glyphs.
    `Scramble{ chars_per_second 20, delay 0, jitter 2 characters, rate 24 steps/s, seed 0 }` shows the span scrambled from
    its first frame and settles it left to right in logical order, the decode look of LitMotion's and DOTween's scramble
    modes and GSAP's ScrambleText. Each unsettled character draws another glyph of the same span, picked by a `gk_rng`
    draw seeded from the seed, the character's logical order and the quantized time step (the same clock gives the same
    frame at any frame rate); `rate` is how often the picks change. Each character settles `1 / chars_per_second` after
    the one before it, plus a random extra of up to `jitter` characters, so the front is ragged. `delay` holds the whole
    span scrambled before the first character settles. Prior art, and what this takes from it: all three scramble the
    unrevealed characters from a character set (LitMotion `ScrambleMode` upper, lower, numerals, all, or custom chars; DOTween
    `ScrambleMode` the same with `scrambleChars`; GSAP `chars` `"upperCase"`, `"lowerCase"`, `"upperAndLowerCase"` or a
    string) and reveal left to right (GSAP also has `rightToLeft`, `revealDelay` and a refresh `speed`). GabKit takes the
    left-to-right reveal, the refresh rate, the reveal delay and the seed, and leaves out the alphabet: an effect only
    transforms glyph quads, never chooses a codepoint, so the scramble set is the span's own glyphs
    (`GlyphXform.from`). That keeps every drawn glyph one the font covers, so there is no fallback face and no emoji,
    in Latin, Cyrillic, Greek and CJK text alike; the cost is that a span draws only characters it contains, so tag a word or more, not one
    letter. Wide glyphs scrambled into narrow slots overlap their neighbours; the glyph is centred on the slot and sits on its baseline.
    Joined or reordered scripts (Arabic and Hebrew, which run right to left, and Indic or Thai text, where a character is
    several quads) have no scramble, because a shuffled glyph is wrong there: the span shows its final text at once, as
    it does under reduced motion. The test is on the run: any two glyph quads sharing a logical order, or a
    quad whose logical order does not rise, turns it off. Underline and strike rules and icons stay put.
    `Rainbow{ speed 0.5 cycles/s, spread 0.06 cycles/character, saturation 1, value 1 }` writes a hue to the colour
    multiply, so on white text it is the hue and on tinted text it tints. Under reduced motion wave and shake stand
    still, the typewriter and the scramble show everything at once and the rainbow freezes at its spread. Non-finite or non-positive
    parameters fall back to the defaults.
  - *Writing an effect.* A type with `pub fn apply(self: *M, ctx: RunCtx, glyphs: []GlyphXform) bool`, wrapped with
    `TextFx.of(M, &instance, "tag")`:

    ```zig
    const Pulse = struct {
        pub fn apply(_: *Pulse, ctx: ui.text_fx.RunCtx, glyphs: []ui.text_fx.GlyphXform) bool {
            if (ctx.reduced_motion) return false;
            const s = 1 + 0.1 * @as(f32, @floatCast(@sin(ctx.time * 6)));
            for (glyphs) |*g| g.scale = .{ s, s };
            return true; // changes with time: re-emitted on every step
        }
    };
    ```
    `apply` is called once per contiguous run of glyph quads that share an fx id (a text of three runs calls three
    times, never once per glyph). `RunCtx` carries the id, `time`, the text's `start_time`, `first` (the run's first
    quad index in the text), `glyph_count`, `order_end` (one past the largest logical order), `span_first` and `span_end` (the logical orders covered by all
    quads with this run's id, so a right-to-left span that wraps into several visual runs is still one range) and
    `reduced_motion`.
    `GlyphXform` starts as the identity; `index` (the quad's position, which counts rules, icons and the separate quads
    of a cluster) and `order` (the logical codepoint order) are read-only, as is `kind` (glyph, icon, underline or strike): key anything that must treat a character's
    quads alike on `order`. `from`, when set to the index of another glyph quad, draws that quad's glyph image in this quad's place (centred on its ink, on its baseline; its size, face, weight and slant are the source glyph's, and the tint, link and transform stay this quad's); it is how `Scramble` swaps glyphs, and the emitter ignores it for icons, rules and indices outside the text. `offset` (node-local canvas px: a paint transform or rotation on the node scales and turns
    it with the text), `scale` and `rotation` (radians, clockwise, about the quad's centre), `color` (RGB multiply),
    `alpha` (the glyph outline follows it; there is no shadow) and `visible` are written. Icons and underline or strike quads of the run are transformed too. The result
    is sanitized (non-finite fields become the identity, ranges are clamped, a scale of zero hides) so a faulty effect
    cannot corrupt a frame. `apply` returns whether it can still change with time: a text whose effects all return
    false stays in the cached display list until its next change (a finished typewriter costs nothing). It must be a
    pure function of its arguments and parameters (the same clock gives the same output), must not allocate, and must
    not call back into the screen. A hidden quad keeps its command, drawn with zero alpha, so a patch keeps its length.
  - *Cost.* With a registry set, `step` scans the node table only while some text is live (a counter the emission
    keeps; none live: no scan). A text with a registered effect re-emits its glyph commands on every `step` while one of its effects is
    live: one pass over its quads, `apply` calls per run, a patch of that node's commands in the cached list, and a
    changed frame for the renderer (no layout, no reshaping). The transform scratch is part of the screen and grows to
    the largest effect text once, then allocates nothing. Hit testing and link cells use the unmoved layout, so a
    link inside a wave is hit where it would be without the effect. Effects shift quads in canvas pixels before the
    paint snap, so a slow wave of small amplitude moves in whole device pixels.
  - *Example and check:* `cd host && zig build text-fx-demo -- --shot out.png [--time T]` (all five effects and a mixed line),
    `-- --frames DIR N` for a sequence, `-- --check` for pixel asserts including determinism and reduced motion; the
    tests are in `ui/src/text_fx_test.zig`, `ui/src/fx/text_tests.zig` and `ui/tools/text_fx_test.zig`.
- **Order of scripts:** Latin with diacritics (Vietnamese) and Cyrillic, then CJK, then Arabic and Hebrew
  (with mirrored layouts), then Thai and Devanagari. The API is the same from the first version; only test corpora
  and fonts are added.

## 6. States, controls, animation

- **States:** instantiate a component or screen with its inherited declarations, mounted children and overrides.
  A 64-bit node ID holds a 32-bit slot in its low bits and a 32-bit generation in its high bits. Authored nodes
  use generation zero and depth-first slots, so their typed binding ordinals are their IDs. Each runtime item
  uses contiguous slots in depth-first order and one shared generation. Live IDs stay stable across insertions
  and moves. Removing an item invalidates the IDs of its whole subtree. Reusing its storage increments the
  generation, wrapping from 2³²−1 to 1. A stale ID can match a live runtime node again after 2³²−1 reuses of
  the same slot.
  Path lookup prefers authored children over added items with the same name, at each path segment.
  Select states through the typed setter. Each
  list applies selections in authored order and then applies its ordinary writes. Each baked state restores
  the instance's base values for properties written only by other states in its category. Base values are fixed
  at instantiation: a state selected at runtime in another category does not change them, so when two categories
  write the same property, a restore returns the instantiation-time value, not the one on screen. Runtime state
  writes validate the batch before publishing any changes.
- **Controls** are the module `gk_ui_controls` (`ui/src/controls/`, built on `gk_ui`, `gk_ui_policy` and the text
  API; core does not import it). `Controls` works on a `Screen` and node IDs: button, toggle, check box, radio button (group = same parent and group name), tab group, scroll
  view, text input and a generic `draggable`. It binds by the behavior names baked on a document (`.behaviors = .{
  "button" }`) or by `bind(id, kind)`. The native spellings are `button`, `toggle`, `check_box`, `radio_button`,
  `tab_group`, `scroll_view`, `text_input` and `draggable`, with state categories of the same names and the states
  `enabled`, `highlighted`, `pushed`, `disabled`, `focused` (checked kinds append `_on`, `_off`, `_indeterminate`, as
  `pushed_on`; a tab group has `tab1`..`tabN`). The names gumkit emits (`ButtonBehavior`, `ButtonCategory`, `Pushed`,
  `EnabledOn`, `TabCategory`, `Tab1`..) work as aliases, so resss02's imported kit binds unchanged. A missing category
  or state is ignored, as in Gum; a missing `focused` state shows `enabled` (or `highlighted` under the mouse).
  The caller feeds `pointerDown`, `pointerMove`, `pointerUp`, `pointerCancel` (drawable pixels, as `Screen.hitTest`),
  `hover` and `hoverLeave` (mouse, no button), `wheel`, `key(Key, Mods)` and `step(dt)`, and drains `poll()` events:
  `pressed`, `canceled`, `clicked`, `toggled`, `selected`, `focus_changed`, `drag_start`, `drag`, `drag_end`. A press
  owns its pointer until it ends, a press that travels past the slop over a scroll view or a draggable becomes a drag
  and cancels the click, and scrolling writes `setPositionOffset` on the inner panel, so it never relayouts. Keyboard
  focus is a chain over the enabled, visible buttons, toggles, check boxes, radios, tabs and text inputs in tree
  pre-order: Tab and Shift+Tab move it, Enter and Space activate, arrow keys move within a radio group or tab group,
  Escape clears it. A text input joins the chain; the caller forwards `focus_changed` and `pressed` to the `TextInput`
  (`setFocus`, `tap`) and offers keys to it first (the wiring is in the `controls.zig` header and
  `host/tools/controls-demo.zig`). `init`, `bind` and `bindTree` allocate; input, `step` and `poll` do not. The host
  delivers hover, wheel and cursor shapes behind `Config.hover_and_wheel` ([host](host.md#mouse-hover-wheel-and-cursors)).

  **Pad and directional navigation.** `Controls.nav(Nav)` is the entry for a gamepad or a keyboard: `up`, `down`, `left`, `right`, `activate`
  and `back` (`gk_ui_policy.input.Nav`, the same type as `host.pad.Nav`; [host](host.md#gamepads) maps the pad and the keys to it, and
  `navKey` is `nav` for a step that came from the keyboard). A direction moves the focus to the nearest focusable control that lies further that
  way (its centre and far edge beyond the focused one's). A candidate that overlaps the focused one across the direction always beats one that
  does not (the pair is compared, so a grid with a gap moves straight over it and never to a diagonal); among the rest the gap along the direction
  plus a quarter of the offset between centres decides. Nothing wraps, the target is scrolled into view, and a node hidden through an ancestor
  is not a candidate. A modal popup keeps the search inside it, and a focus that sits outside the open modal is dropped (`navigate` and `key`
  both do it), so the next move starts at the first control inside. With no focus yet the first control (tree order) takes it, and a pointer press
  never focuses, so a mouse or a finger shows no focus. A control that uses the direction keeps it only while it does something: a slider along its
  axis, a list view's rows and a tree view's keys keep a key that moved the cursor, expanded or collapsed a row, and let the focus go at the ends,
  on an empty list and on a leaf with left or right; an open menu keeps all of them. `activate` is Enter on the focused control (`navUp(.activate)`
  is the key release, for a hold or repeat button), and `back` closes the top menu, popup or tooltip or ends a text input's focus, returning false
  when there was nothing to close so the game goes back itself (`back` is not an `EventKind`: a new member would break every exhaustive `switch`).
  A focused text input keeps the arrow keys, Enter and Space of the keyboard (`navKey` and `key` leave them to it); a pad can still leave it with
  `nav`. `Config.arrow_focus` (off by default) lets `key` move the focus with the arrow keys no control used, not with modifiers and not in a text
  input. The focus is the existing `focused` state. Taken from Unity's automatic navigation and Godot's focus neighbours (nearest in the
  direction, scrolled into view), and from the spatial navigation proposals of the web (aligned candidates first). There is no `.ui.zon`
  neighbour override, so the format is unchanged: `focus(id)` before `nav` sends a direction somewhere else.
  `forget(root)` unbinds an item's controls, `rebind()` follows a hot reload, `Config.hit_policy` is passed to every hit
  test and `Config.slop` is in canvas pixels. `zig build controls-demo` in `host/` shows a gallery with `--shot` and a scripted `--check`. Text input exists as
  `TextInput` and `Editor`. `Editor` is a pure text model: a fixed UTF-8
  buffer with a byte and a codepoint limit, a per-codepoint filter that can drop or transform, caret and selection on
  grapheme boundaries, grapheme backspace and delete, word, home and end motion, select-all, programmatic `setText`
  and an IME preedit that is shown inline without being committed. It is single-line unless `Options.multiline`:
  then every line-break codepoint (CR LF, CR, VT, FF, NEL, LS, PS) enters as one `\n`, and the filter does not see `\n`
  unless `filter_newlines`. Its grapheme and word rules are a compact
  approximation of UAX #29 (common combining blocks, joiners, flags, Hangul); the engine's caret stops decide where
  the caret draws. `TextInput` binds one text node plus optional caret, selection, preedit-underline and placeholder nodes.
  The host maps keys to `key(Key, Mods)` and SDL text and editing events to `insertText` and `editing` (SDL's
  editing start is read as codepoints, as on the desktop backends; Android is unverified), tells it about focus
  with `setFocus` and `tap(x, y)`, calls `step(dt)` every frame, polls `changed`, `submitted` and `canceled`, and
  passes `caretRect()` to the IME. `tap` takes drawable pixels like `Screen.hitTest` and inverts the paint
  transform, so mirrored or rotated fields work. `caretRect` returns drawable pixels including the letterbox
  margin; SDL's text input area is in window coordinates, so scale by `metrics.window / metrics.pixels` before
  `startText`. The control moves the caret and bars by the layout-space delta from their laid-out
  rect, so RTL mirroring works. The runtime applies that delta in the decoration's parent paint space, so
  decorations must share the value node's paint ancestry and the value node must have no paint transform of its own
  (asserted in debug builds, ignoring tint). The input owns the caret's visibility: hidden while unfocused, blinked
  with `alpha` while focused so layout never skips it. A focused caret node can be the `Screen.hitTest` result, so
  route taps through `tap`. It notices outside changes (locale, resize, other writes) by tree revision and view and re-shapes
  only when the displayed text, style, scale, direction, language or wrap width changed. Caret blink is deterministic in `step`; a mask codepoint turns it into
  a password field (not with `multiline`). It allocates only in `init`: key, text, tap, step, caret and scroll paths
  allocate nothing.
  - **Scrolling.** When the text is larger than the value node's rect (inset by its padding) the visible text scrolls so
    the caret stays inside it: horizontally always, vertically in multi-line mode. Horizontally the caret keeps
    `Config.scroll_margin` canvas pixels from the edge where the text allows it (the scroll never passes the text's
    ends, with the caret node's width of room at the trailing end); vertically the margin is 0 and the whole caret
    line stays in view. Hanging spaces of a wrapped line lie past the wrap width and do not scroll the text. The scroll
    is a paint-only `setPositionOffset` on the value node (whole canvas pixels, no
    relayout, so it is cheap and works under a paint transform), clamped to the text so deleting never leaves a gap,
    zero while the text fits, and kept while the field is unfocused. `tap` and `caretRect` account for it. It needs
    this node setup: a clipping node (`clip = true`) with the size of the text area, holding the value node (same size,
    so the rect is the viewport) and the caret, selection and preedit nodes as its siblings, because they are shifted by
    the scroll too and so must not be descendants of the value node. With no clipping parent nothing scrolls, as before.
    The gallery's `Fld.ui.zon` and `Notes.ui.zon` are the pattern. A field that is the value node itself is hit-tested
    through its parent so it does not scroll out from under the pointer.
  - **Multi-line.** `Config.multiline` lets the value node wrap (`wrap = .word` at the node width minus its padding)
    or not (long lines then scroll sideways); `init` still rejects `shrink` and `max_lines`, and a single-line input
    still rejects a wrapping node. Enter inserts a line break and Ctrl+Enter submits (`submit_on_enter` swaps them:
    Enter submits, Shift+Enter inserts). Up and Down move by visual line keeping the preferred x (any other key
    forgets it; past the first or last line they go to the start or end), Home and End go to the start and end of the
    visual line (Ctrl+Home and Ctrl+End to the text's), Page Up and Page Down move by the lines that fit the viewport
    (`Key.page_up` and `page_down`), and Shift extends the selection. Ctrl+Backspace at a line start and Ctrl+Delete
    at a line end remove just the break. A soft-wrapped line's End stops before its hanging spaces; at any other soft
    break (inside a word, after a hyphen, between CJK characters) it goes to the next line's start, because without
    caret affinity (U7) the two positions are the same byte, so End is not idempotent there. The caret and `caretRect` come
    from the engine's caret stops, so they are right for wrapped lines, RTL and IME. A selection across lines needs one
    highlight node per line in view: `selection` plus `Config.selection_more` (at most `max_selection_bars` in all, copied
    by `init`) are reused from the first visible line down, so give a field ceil(viewport height / line height) + 1
    bars (a partial line shows at both ends); lines beyond them are not highlighted. A selected line break on an empty
    line is highlighted one space wide. The wrap width is the one the runtime shaped with, so fit-width nodes agree
    with the drawn text. The preedit underline is
    drawn under the first line of the composition. Mouse selection and wheel scrolling of the text are not built.
    A multi-line input still enforces the byte and codepoint limits; `\n` counts as one codepoint and one byte.
- **Game widgets (U4d)** live in `gk_ui_controls.widgets` behind `Controls` (header of `controls.zig` has the
  node names and states). **Slider** (`slider`, Gum `SliderBehavior`; nodes `Track` and `Thumb`, Gum `TrackInstance`
  and `ThumbInstance`): press on the track jumps, the thumb drags with no slop, keys and the wheel step it,
  `value_changed` is live and `value_committed` fires on release or one key step; the thumb moves with
  `setPositionOffset`, so no relayout per frame; vertical by the track's aspect. **Number field** (`number_field`): a
  horizontal drag scrubs the value (Shift slower), Up, Down and the wheel step it, a click raises `edit_request` so the
  game swaps in a `TextInput`. **List view** (`list_view`, `list_row` states, `list.zig`): a scroll
  view whose rows are a pool of runtime items sized for the viewport plus a margin; item k is shown by pool slot k mod
  pool size and placed with a position offset, so scrolling rebinds only rows that left the window (`pollRow` tells the
  caller which to fill, or `setItems` fills `Label`s) and allocates nothing. It reuses the scroll physics and
  paint-table scrolling of the scroll view. Single or Ctrl and Shift multi selection, keyboard navigation (page keys by
  the viewport's height) and `scrollToIndex`. *Recycling contract:* a fixed-height row component gives offsets
  `index * height`; a row component sized `.fit` in height (text wrapped at the list width) gives a dynamic list whose
  per-item heights live in a Fenwick tree (allocated by `setCount`/`setRows` only), so item at offset and offset of
  item are O(log n). Unmeasured items use `RowsOptions.estimate` (`setEstimatedRowHeight`, `setRowHeight` for exact
  heights the game knows); a row is measured when filled (laid out, its height read), and the first visible row, or
  the `scrollToIndex` target until the user scrolls, keeps its on-screen place while heights change, so content never
  jumps in either direction. The pool is sized from `RowsOptions.min_row_height` (default the height of the empty row; a hidden list has none, so pass it; at most 256 rows); items
  visible beyond the pool stay blank and are counted by `poolShort` (the pool never grows while scrolling). Dynamic
  scrolling allocates nothing once the text engine has cached its first rows. `setCount` adds or drops items at the end only; `insertItems` and
  `removeItems` change the front or the middle (prepending older chat entries) and move the measured heights, the
  selection, the cursor and the scroll anchor with their items, so what is on screen stays put. A different width of the
  list (resize, rotation) wraps the text differently: every height is measured again, anchored. `resetHeights` does the
  same on demand. A failed allocation in `setCount`, `insertItems` or `removeItems` changes nothing; one in `setRows` leaves the list without rows (call it again). `setRows` after a resize measures again too. **Popup layer:** popup and tooltip nodes are hidden
  direct children of the screen root, placed after everything else (`openPopup` and `setTooltipNode` reject any other
  parent). They paint last and hit first without a second screen or any hit-order code, and a host `hit_policy` still
  reaches them (only the root may search children outside its own rectangle). `Controls` adds the modal rules (outside press closes and is swallowed, Tab trapped, Escape, focus in and
  back, `popup_closed`) and places popups next to an anchor, flipping above when there is no room. **Dropdown**
  (`dropdown`) opens a popup list view and raises `selected`; **tooltip** shows a node after a mouse hover delay (a plain text
  or node tip; the game tooltip with drilling, touch and long-press is the separate "Global tooltip (U12)" below, and both work side by side).
  Focusing a control scrolls the scroll views around it into view. The gallery's second and third tabs show them
  (`--check` scripts them and counts input allocation; `--shot FILE.png` also writes `FILE-widgets.png`,
  `FILE-list.png`, `FILE-dropdown.png`). Notes: `setRows` reads the
  list's laid-out viewport; a hidden list without a pixel height fails with `NotLaidOut` unless `RowsOptions.viewport`
  is given. After a hot reload re-run `setRows`, `setDropdown` and `setTooltipNode` (slider and number values, tooltip
  text, scroll offsets and the dropdown selection carry over). The wheel steps a slider or number field only while it
  is focused. A mirrored (RTL) horizontal slider has its minimum on the right. A number field in a scroll view hands a
  mostly vertical drag to the scroll view. A pointer press focuses a control without scrolling; Tab, arrows and
  `focus()` scroll it into view. Tooltip text longer than `Config.tooltip_bytes` is cut, number fields allow at most 9
  decimals. PageUp and PageDown are `Key`s: they page a list by the viewport's height and step a slider or number field ten times.
- **Editor widgets (U4e: tree view and property grid)** are two more kinds of recycled list (`tree.zig`, `props.zig`
  on `list.zig`; header of `controls.zig` has the node names, states and events). They show data the caller owns and
  never keep a second copy: the caller applies every edit and calls back (`setNodes`, `setPropValue`), so undo and redo
  stay in the editor. **Tree view** (`tree_view`): the data is a flat pre-order array of `tree.Node` (depth,
  `has_children`, `expanded`, `selected`, label, icon). Pre-order makes a subtree one contiguous range, so expanding or
  collapsing a node with 10,000 descendants is one pass over that range and one `memmove` of the visible-row array (about
  60 us per fold of a 4,800-node scene), nothing allocates, node to row is a binary search, and a move or reparent is a
  rotation of the caller's array whose flags travel with the nodes. Rows are a fixed-height component with `Indent`,
  `Expander` (states `collapsed`, `expanded`, `leaf`), `Icon` and `Label`. Click and Left or Right fold; Up, Down, Home,
  End and the page keys move; Ctrl and Shift click and Shift arrows multi select; a double click or Enter raises
  `activated`; F2 or a slow second click on the only selected row raises `rename_request` (the caller swaps in a
  `TextInput` over `treeRowNode`); `revealNode`, `scrollToNode`. Dragging a row (the mouse's gesture: `Options.reorder` is
  on for a mouse and off for touch, which scrolls instead; it starts only on a row) shows a `DropLine` between rows or the `drop_into` state on a row and raises `drop`
  with the target node, a `DropPos` (`before`, `after`, `into`) and the selection as the sources
  (`nextSelectedNode`); a target below a dragged node shows nothing and raises nothing, `after` the last row of a subtree
  takes its level from the pointer, and the list scrolls near its edges. `tree.planMove` with `permute` and `finishMove`
  apply a multi-source move (gather semantics) to the caller's arrays without allocating. **Property grid** (`property_grid`): rows are generated from a caller array of `props.Prop` (section headers and
  properties with a name, a kind, a value, a default, a range, items, a description, `read_only` and `mixed`). Kinds:
  bool (check box), int and float (number fields with range, step and decimals, so scrubbing and typing),
  enum (one dropdown popup shared by all rows), string and asset (text; a click raises `edit_request` and the caller
  swaps in a `TextInput`; an asset also has a pick button, `pick_request`), color (a swatch, `color_request` for the
  picker), vec2, vec3 and rect (two, three or four number fields in one row), rotation (three Euler XYZ degree fields
  backed by an xyzw quaternion), read-only text and a mixed display (`—`, an
  indeterminate check box) for a multi selection. `Prop.number_text` can supply a display label of up to 64 bytes per
  numeric component while preserving the scrub and step range. Edits raise `prop_changed` (live) and `prop_committed` (the end of the
  edit, also a scrub that returned to its start) with the property index, the new value as a `props.Value` and the edited
  field of a vector, rotation or rect in `Event.aux` (on a mixed property apply only that component); a row shows a reset button while its value differs
  from its default (`reset`); the description is the tooltip; a section header collapses its rows (`toggled`); the
  name column is shared by all rows and a `Divider` draggable resizes it. Every property fits in one fixed-height row, so a section
  collapse reshapes the list without allocating. Both widgets allocate only in `setRows`,
  `setNodes` and `setProps` (and then only when the data outgrew the earlier capacity); input, scrolling, folding,
  selection, dragging and editing never allocate once the text engine has cached the visible text (counting-allocator
  tests, `host/tools/dataviews-demo.zig --check`). `zig build editor-widgets-demo` shows a 4,800-node scene beside a
  grid (`--check`, `--shot`, bench line). After a hot reload re-run `setRows`, `setNodes` and `setProps`. Not built:
  the tree has no per-row editors (rename is the caller's overlay), no type-ahead search and no drag between two trees;
  int values travel as `f32` (exact to 2^24).
- **Editor widgets (U4e)** live in `gk_ui_controls.menus`, `panels` and `color` behind `Controls`; the header of
  `controls.zig` has the node names and states, `host/tools/editkit-demo.zig` is the example and
  `ui/src/controls/editor_test.zig` the tests. **Menus** (`menus.zig`): a `menu_bar` node whose `item1`..`itemN`
  (buttons, each with a `Label`) take the labels of `setMenuBar(bar, menus)`, and menu popups from
  `setMenuPopups(&.{ menu, submenu, subsubmenu }, label_bytes)`: hidden direct children of the screen root whose
  children are a fixed pool of row nodes (`Label`, `Shortcut`, `Check`, `Dot`, `Arrow`, states `normal`,
  `highlighted`, `disabled`, `separator`), reused for every menu at that level, so opening, hovering and moving never
  allocate. Menu content is a caller-owned `[]Item` (label, id, shortcut text, check or radio mark, disabled,
  separator, submenu); `Controls` flips the mark of a check item and moves the mark of a radio run when they are
  chosen, and raises `menu_activated` (`index` = the item id, `checked` = the new mark). The popups are the modal
  popup layer, so an outside press closes the menu and is swallowed; a mouse that moves over another bar item while
  a bar menu is open switches to that menu, a submenu opens after `Config.submenu_delay` on the pointer or at once
  with Right (it opens to the left when there is no room), and a context menu is `openContextMenu(items, x, y)` at a
  pointer position (the host's right button, below). Only the first level is modal, so one press outside closes the
  whole chain, and a submenu stays open for `Config.submenu_delay` after the pointer leaves its row (a diagonal move
  reaches it). Menus are checked when they are given (`setMenuBar`, `setMenuPopups`, `openContextMenu`): a menu with
  more items than its popup has rows, or nested deeper than the popups there are, is `InvalidValue` there and never
  fails from input. Keyboard: Alt (pressed and released alone: the host's `Event.alt_tap`, which the app maps to
  `Key.alt`) or F10 gives the bar the keyboard (a press, a focused control or another open popup ends it), Left and Right move on it, Down, Up or Enter open the menu, arrows move
  with wrap over the enabled rows, Right and Left enter and leave submenus or move to the next menu, Enter chooses,
  Escape closes one level (the bar keeps the keyboard, a second Escape leaves it), Home and End jump, a letter
  (`menuChar`) opens a bar menu or picks the item that starts with it. `setShortcuts(table)` gives the menu texts
  ("Ctrl+Shift+Z") and `shortcut(press, mods)` runs the bound item exactly like choosing it (a disabled item eats
  the key). **Splitters** (`panels.zig`): a `splitter` node that is a row (side by side) or a column with the children
  `First`, `Divider` and `Second`; the divider is its own control (state category `divider`, focusable) that follows
  the pointer at once, with `Controls.cursorHint()` giving `resize_ew` or `resize_ns` for the host's `setCursor`.
  `setSplitter(id, .{ .mode = .ratio | .fixed_first | .fixed_second, .value, .min_first, .min_second })` writes
  `fill_weight` shares or one pixel size and the minimum sizes into the panes, so the layout reflows by itself (a
  window resize included) and nothing is measured or allocated while dragging; a drag stops at the minimum sizes,
  arrow keys move a focused divider by 16 pixels (Shift 64; Home and End go to the limits), a double click or Enter
  collapses the first pane (the second for a fixed second pane) and brings it back, and `split_changed` reports the
  first pane's size. Minimum sizes that together exceed the space are scaled down in proportion, so the panes never
  overflow. A mirrored (RTL) row drags and steps the right way round. Splitters nest by putting one into a pane;
  `rebind` keeps the ratio. No docking in splitters (panes cannot be dragged out or tabbed; floating panes are the Window control, see [Window: floating windows](#window-floating-windows)).
 **Colour picker** (`color.zig`): a `color_picker` node with a saturation and value
  square (`Sv`), a hue strip, an optional alpha strip, number fields `R`, `G`, `B`, `A`, swatches `New` and `Old`, a
  hex field (the caller's `TextInput`, fed with `colorHex` and `setColorHex`) and a palette row (`setPalette`, the
  colours come from the caller). The square is two static gradients over a tinted base (white to transparent
  horizontally, transparent to black vertically, the base tinted with the pure hue), so a hue change writes one tint
  and uploads nothing; the gradients are four runtime textures (`color.registerRamps(screen)` before `Controls.init`,
  the host uploads `rampPixels`). `color_changed` is live, `color_committed` ends an interaction with another colour
  (`Event.index` is 0xRRGGBBAA); hex entries are `#RGB`, `#RGBA`, `#RRGGBB` or `#RRGGBBAA`; `registerRamps` may be called
  again (it returns the ids it already made); the picker works in a popup (`openPopup` relays out its markers). A `VThumb` node in a scroll
  or list view is sized and moved as a scroll indicator. **Editor skin** (`host/tools/editkit/*.ui.zon`): a dark,
  dense theme (22 px controls, 13 px text) with a component for every control and widget (button, icon button,
  toggle, check, radio, tabs, scroll view, text field, number field, slider, dropdown and its popup list, list rows,
  tooltip, menu bar, menu rows and popup, dividers, splitters, colour picker, panel header), drawn with one icon
  atlas that `host/tools/editkit-icons.zig` generates at build time (folder, file, eye, lock, plus, minus, four
  chevrons, close, check, radio, arrow, more; no third-party art). At 13 px SDF text is slightly soft but evenly spaced;
  `editkit-demo --shot FILE.png --bitmap` shows the bitmap glyph path, which has crisper stems and uneven spacing
  (whole-pixel advances). `zig build editkit-demo` in `host/` is the demo (`--check` scripts menus, splitters and the
  picker and counts input allocation, `--shot` writes four states at 1x and 2x). Ceilings (`ponytail:` in the code):
  three menu levels and the row count of the popup, no menu mnemonic underline or Alt+letter, hue and alpha strips are
  horizontal, the picker has no keyboard control of the square (its fields and hex field are the keyboard path),
  `rebind` drops the menu setup (call `setMenuPopups` and `setMenuBar` again) and the scroll indicator is not
  draggable. Source-breaking: `Key` gained `f10` and `alt`, `Mods` gained `alt` (it is three bits now), `Event` gained
  `menu_activated`, `split_changed`, `color_changed` and `color_committed`, `host.app.Event` gained `secondary_down` and
  `alt_tap`, and `widgets.max_popups` is 6.
- **Link taps:** call `Screen.linkAt` with device-pixel coordinates on a tap. It lays out pending
  changes and checks link advance cells, including linked whitespace, on the frontmost node selected
  by the normal hit test. Use `Screen.linkAtWithPolicy` if the host supplies a policy to `Screen.hitTest`.
  Resolve the hit's one-based ordinal with `Screen.linkName(hit)` before changing the screen text.
  The returned name borrows the current template. Dispatch a link action when present and route other
  taps through the usual node hit test.
  `Screen.linkRect(node, link)` gives the canvas rectangle of a link, the box around all its advance cells (a link that wraps gives
  the box around every line of it), or null when the node has no such link. `Screen.linkRects(node, link, out)` gives one box per
  line instead, in reading order.
- **Runtime items:** reserve detached components in advance, append them under a parent, move them before a
  sibling (or to the end), and remove them by root ID. The optional host cap counts authored and reserved nodes.
  Text buffers and display lists retain their warmed capacity. Grow a pool during setup if a list's capacity is known.
  The twin check can compare groups of writes using `ui-bench ... --verify STEPS --batch N`.
- **Per-frame writes:** `.rotation` defaults to zero and uses Gum's degrees convention. Positive angles
  turn counterclockwise on screen around the node's `pivot`. RTL mirrors the horizontal pivot and
  preserves the angle's sign. Write the authored angle with `node.set(.rotation, degrees)` or through a
  state. Each local paint transform scales about its paint pivot (`PaintTransform.pivot`, the node's centre when null), applies the authored rotation
  and then `PaintTransform.rotation` about the paint pivot when `PaintTransform.pivot` is set, otherwise about the node pivot, and finally applies paint translation
  and position offset. With `PaintTransform.parent_axes` the scale comes after the turn instead, along the parent's axes
  ("Squash on the parent's axes" below). The runtime angle defaults to zero and is set with `node.setPaintTransform`. State
  changes preserve it. Each scale axis accepts finite nonzero values. A negative axis reflects the node
  and its descendants about the scale pivot, including sprites, nine-slices and glyphs. Axis-aligned
  reflections retain pixel snapping and rectangular clips. Descendants inherit the resulting affine.
  Rotation changes paint and hit geometry
  without relayout or reshaping. Node read-back returns the axis-aligned canvas-space bounds of the
  transformed layout rectangle and the layout's measured size. Tint and alpha update paint.
  Visibility updates stack participation, and text changes relayout
  fit-sized nodes at their layout boundary. A clipped viewport scrolls by writing its child's
  `setPositionOffset` method. This translates its subtree and its hit geometry without measuring or arranging.
  Layout prepares text even outside the viewport. Drawing and hit testing skip a subtree when its transformed
  axis-aligned ink bounds lie outside the active ancestor clip. The bounds include the node rectangle, glyphs and their effects,
  and descendant ink within any child clips. Paint reuses composed ancestor scopes across a patch pass.
  The draw list patches in place while the culled subtrees stay the same. A node whose own command count changes (a
  label with more or fewer glyphs) is spliced into the list and the later nodes' ranges move, when the list uses no paint
  table and no soft masks and the node had commands before; the frame then reports a change with no patched span
  (`Cache.splices` counts them). Each splice moves the rest of the list, so a pass that would splice more than
  `Cache.max_splices` nodes (128, about 1.3 rebuilds of a 4100-command list) rebuilds instead. Otherwise, as for a
  node that had none, the list is rebuilt.
- **Transitions:** a state category can declare a default tween, and each state can override it, in `.ui.zon`
  (`.transitions`, see [the format](formats/ui-bin.md#source)). Entering a state with a non-zero transition starts a
  tween for every numeric property the selection changes, from the value on screen, so retargeting a tween halfway
  continues from where it was. Selecting a state restarts the tweens of the properties it writes and leaves the others
  running. A direct `node.set` of a tweened property cancels that tween.
  Animation the game starts from code is `gk_motion.Motions` bound to a node (`applyMotions`), see [motion.md](motion.md#ui-binding);
  a motion and a transition never drive the same property at once (the later start cancels the earlier).
  - **Interpolated:** offsets (`x`, `y`, `x_percent`, `y_percent`), size modes of the same kind (for example `.px` to
    `.px`; `.fill`, or a change of kind, is not), size bounds that are set before and after, `pivot`, `padding`, `gap`,
    `border`, `border_scale`, `line_height`, `rotation`, `alpha` (rounded to a byte) and `tint` (per RGB channel,
    rounded). Everything else applies when the state is selected, except `visible` turning off, which applies when the
    transition ends. A `line_height` tween reshapes the text on every tick, so prefer tweening alpha, tint or offsets
    for text. When the properties tweened beside the ones applied at once would violate a cross-property rule (min above
    max, a border wider than a smaller texture region), that node's values apply at once (other nodes in the same state keep tweening).
  - **Timing:** `duration_ms` and `delay_ms` are milliseconds in the source; the host steps in seconds, like
    `ui_policy.tween`. A zero, negative or NaN `dt` does nothing and `+inf` finishes every transition.
    `Screen.step(dt)` returns `.running` (tweens left) and `.finished` (tweens that ended in this
    call). It writes values through the same property path as `node.set`, so alpha, tint and rotation changes patch the
    display list without a relayout, and offsets and sizes relayout the affected boundary. The same `dt` sequence
    always produces the same values. When a state selects states on other nodes, the transition of the state selected
    on the call's node applies to all of them. With several selections, the first one that declares a transition wins.
  - **Query and finish:** `Screen.transitioning(root)` and `NodeHandle.transitioning()` report a running tween on a
    subtree; `Screen.finishTransitions(root)` and `NodeHandle.finishTransitions()` jump a subtree (or everything, with
    `null`) to its targets. Removing an item drops its tweens.
  - **Storage:** a tree whose project declares any transition preallocates four slots per node, at least 16 and at most
    512, when it is created (about 64 bytes each). `step` and the property writes it makes never allocate. A tween that
    finds the table full is applied at once, and the properties that already hold a slot keep tweening. Runtime items
    share the table: `reserve` grows it to the same sizing for the nodes it adds, and
    `Screen.reserveTransitions(count)` raises it during setup for big screens or lists. A node and property never hold
    two slots; a new tween or an instant write replaces the old one.
  - **View navigation:** a view's hide and show are ordinary states with a transition. The host selects the state for
    `hide` or `show`, calls `Screen.step` each tick, and reports `transitionDoneFor(animation_id)` as soon as
    `transitioning(view_root)` is false, checked right after `setState` (an instant or unchanged state starts no tween)
    and after each step. It then deactivates a hidden view, whose `visible = false`
    patch has applied by then. A reversal or retarget selects the opposite state mid-tween and the tween continues from
    its current values; `ViewNavigator` itself is unchanged.
- **Effects:** drive paint transforms, including runtime rotation, with the P7 pooled spring bank and
  screen offsets with shake.
  See [presentation policy](port-catalog.md#d2d7-core-runtime-services-policy-cores-only).

### Window: floating windows

**Window** (`ui/src/controls/window.zig`, kit part `EkWindow.ui.zon`) is a floating, ImGui-style window, one control
for every tool panel. `window.Set` holds the logic for up to 16 windows by name (`Config{name, title, min_w, min_h,
resizable, fade, state}`), separate from the nodes. `Set.init(buffer, configs)` returns `error.TooManyWindows` when the
configs outnumber the buffer or `max_windows`.

- **Binding.** `bind(screen, i, frame)` ties a window to its frame node and reads the skin from the template: the bar
  height, the border (the body's inset) and the close and collapse buttons' offsets from the frame's top-right corner,
  so a template with other sizes needs no code change (`error.InvalidSkin` for a template that does not lay out). The
  read shows a hidden body (a folded window) and every hidden ancestor of the frame (a closed shell) for its layout and
  hides them again, an error included. A
  template that declares a `fold` state category with `expanded` and `collapsed` gets it set on folding, which is how
  `EkWindow` swaps its chevron; one without it simply has no folded look.
- **Applying.** `apply(screen)` writes the frame rectangle, opacity, visibility, focus mark, fold state and body
  visibility, only what changed, so nothing allocates per frame. A hidden window writes only its visibility; showing it
  writes everything, so a window opened from hidden lands at its state rectangle. Opacity and the idle fade are the
  frame's paint tint alpha (the template's root is `.dynamic = .{ .color = true }`), which multiplies every sprite and
  glyph in the window.
- **Input.** Title-bar buttons are ordinary `Controls` buttons (`partOfNode` maps their nodes back). The body is a
  `.mount = "Body"` slot the caller fills. `press`, `move`, `release` and `cancel` take pointer events: a title-bar drag
  starts after a 5 px slop (a click does not move the window) and `pointerCancel` ends it, all eight edges and corners
  resize down to the minimum size, and the rectangle is clamped to `setBounds(...)`. `at(x, y)` is the rect-limited
  hit test and returns the topmost open window under the point, whatever its opacity, as `Hit{window, part, edge}`
  (`Part`: body, title, collapse, close, edge): a window at 30% opacity still takes the presses inside its rectangle,
  and only presses outside every window rectangle go through. A press raises and focuses the window (`raise`, `focus`,
  `blur`); a title double click or `toggleCollapse` folds it to the title bar with a short ease (`step(dt)`,
  `settling`); `setOpacity` and `setIdleFade` fade it.
- **Transient windows.** `setTransient(i, true)` shows a window without opening it in the saved layout (a console
  shown alone over a game); `open(i)` is true for a visible or transient window, and the saved `visible` is untouched.
  Raising or folding a transient window does not mark the layout dirty.
- **Order and layout.** Z-order is the sibling order (`Tree.moveNode` and `Screen.moveNode` reorder authored
  siblings). `State{rect, collapsed, z, visible, opacity, dock, group, active, slot}` is the serialisable part: `write(w)` and `parse(bytes)` read
  and write a name-keyed JSON array (clamped, unknown windows skipped, version 3, see Docking and [formats/window-layout.md](formats/window-layout.md); a file is at most
  `Set.max_file_bytes`, 6 KiB, and lists at most `max_windows` windows). `parse` returns `error.NotALayout` for bytes it
  does not take and `error.OutOfMemory` when its fixed scratch runs out, and changes nothing either way.
  `resetLayout(defaults)` restores a layout; a default `State.z` above zero sets the stacking order. The control does no file I/O; the host
  writes the file atomically.
- **Docking.** Windows float, tab or snap to the left, right or bottom edge of `setBounds` (no split tree: a column is a
  list of windows that share its length). `State` carries `dock` (`Dock`: float, left, right, bottom), `slot` (the order on
  an edge), `group` (0 for none; windows of one nonzero group are the tabs of one frame) and `active` (the shown tab), and
  `Set.dock_size` how far the columns reach in and how tall the bottom strip is. Members of a group share their rectangle,
  fold and dock, so a drag, resize or fold of one moves them all; only the active member is `open`, so the other frames
  stay hidden and `at` finds one window per frame. The tabs are drawn by the owner in the title bar from `tabCount`,
  `tabMember`, `tabIndex` and `tabRect(i, k)` (a press on one is `Part.tab` with `Hit.tab`). A title drag that moves past
  the slop takes a tab out of its group and a docked window off its edge (back to `float_size`), and `Set.drop` then
  holds where releasing would land: `Drop{none, tab, edge}`, from `dropAt` (a title bar of another window, else within 40 px
  of an edge). `dropPreview()` is the rectangle to highlight. `layoutDocks` places the columns from `dock_size` and the
  bounds (they shrink below the windows' minimum width rather than leave the game under a quarter of the width or 160 px), so `setBounds` (a canvas resize) lays them out again. `dockTo` and `undock` are the same operations a drag runs. The layout is version 3 (`dock_sizes` and the four fields per window); `parse` reads
  version 2 as all-floating and repairs damaged groups. The file is at most `Set.max_file_bytes`, 6 KiB.

### Paint tables

Call `Screen.collectPaint(true)` with a renderer that consumes `CommandList.paint_table`. Use
`collect` or `collectPaint(false)` for device-space CPU commands. In the SDL drawer, pass the command
slice and table to the same layer. Advance the geometry revision when `changed` is true. A frame
can change table values with `changed == false` and leave the command slice byte-for-byte intact.
Content edits inside a slot patch in its reference coordinates, using the same retained scroll
margin and clip bounds as a rebuild. An edit that changes the retained command ranges rebuilds
the list. A mixed frame can return both a patched span and updated paint entries. Pass the span
to the SDL drawer to update only the affected vertices when their run layout still fits.

`.dynamic = .{ .transform = true, .color = true }` in `.ui.zon` or
`node.setDynamicPaint(.{ .transform = true, .color = true })` reserves a slot before the first write.
Either hint reserves the same slot. A nonidentity `setPaintTransform` can also enroll a node.
A rebuild drops the slot when the node has returned to its identity transform and has neither a
dynamic hint nor an offset on scroll content. The runtime `tint` is an RGBA byte multiplier for the whole subtree, including opacity. Each nested dynamic
node composes its ancestor's affine and tint before upload. Authored tint and alpha remain properties
of each renderable. Use the runtime transform's tint to animate inherited color or opacity.

Vertices keep their device-pixel coordinates from the last geometry build. For each slot, the CPU
computes the affine from that reference pose to the current pose, including static ancestors. A
translation in an unrotated scope rounds the device-pixel delta with `floor(delta + 0.5)`. Fractional
deltas can differ from the CPU path, which snaps each edge independently. A change between rotated
and unrotated paint rebuilds geometry to preserve bitmap sampling and edge snapping. Scale changes
on the snapped path re-emit the slot at the new pose when its command ranges still fit. A nine-slice
also needs re-emission when its affine linear part changes.

A clipped panel can fade through the table. The drawer intersects translated scissors with their
current parent scissors, including clips on individual scroll rows. Changes to a clip's scale or
rotation fall back to CPU emission. A content child inside a fixed clip uses `setPositionOffset`
as its table translation. The emitter retains one full viewport in each direction around the
reference position and rebuilds when scrolling leaves that range. A large jump can expand the next
guard band up to four viewports. The drawer rejects runs whose translated bounds miss their
scissor. If a scroll subtree has independently animated descendants, the emitter retains them so
they can move into view. The runtime’s layout, ink bounds and hit tests use the current CPU paint
geometry.

Follow-ups include UV and animation-frame swaps, nine-slice resize, and independent text-effect
colors. See [drawer storage and upload behavior](host.md#drawing-and-uploads).

### Soft masks

A node with `.mask = true` makes its own sprite or nine-slice the mask shape for **every descendant**: sprites,
nine-slices, solid rectangles and text glyphs. Properties (all in the editor's Inspector, which shows the two
dependent rows once Soft mask is on):

| Property | Default | Meaning |
|---|---|---|
| `.mask` | false | The node's sprite or nine-slice alpha, times the node's own `.alpha` (not an ancestor's, not the sprite tint), scales the subtree. A node with neither is a rectangle mask (alpha 1 inside its rectangle) |
| `.mask_show_graphic` | false | Also draw the mask node's own sprite. Off, the shape is invisible |
| `.mask_invert` | false | The subtree keeps what the mask hides: coverage becomes `1 - alpha` |

There is no off-screen pass. The emitter gives each masked command up to two one-based indices into
`CommandList.mask_table` (`draw.MaskEntry`: texture, destination edges and texel edges of the nine-slice knots, the
affine that took the mask node to device pixels, the node's alpha, invert, paint slot). The host turns each entry into the
inverse of the node's current pose, so a fragment goes device pixels, mask-node local space, mask UV by a piecewise
nine-slice mapping, then multiplies its alpha. Outside the mask's rectangle the coverage is 0 (1 when inverted). Rotation and
scale of the mask node work, and a mask nested in a rotated parent too.

- **Nesting:** masks multiply. The depth limit is **2** (`draw.max_mask_depth`). `ui-bake` rejects a deeper
  chain, counting masks brought in by component instances, with `soft masks nest deeper than 2`. At runtime (a
  hand-built tree) the third mask is ignored and logged once.
- **Moving a mask:** the entry stores the mask's paint slot. Moving or scaling the node (`setPaintTransform`, a
  scroll offset on it) only changes the table's pose, with no re-emit of the subtree. A masked subtree inside a scroll
  view keeps the paint-table scroll path.
- **Runs:** any change of mask breaks a draw run, so a masked list costs one run per distinct mask. A frame with no
  mask emits byte-identical commands and uses the unmasked pipelines.
- **Hit testing is not alpha-tested.** A masked-out pixel still receives taps; clip with `.clip` where hits matter.
- **Limits:** the mask texture is sampled at layer 0 with the linear sampler; a node's material is masked like its
  sprite ([Materials](#materials)); the raylib renderer ignores masks; a deferred mask texture that is not ready yet shows everything.
  See [host.md](host.md#soft-masks) for the shaders and [ui-bin.md](formats/ui-bin.md) for format v8.

Example and check: `cd host && zig build mask-demo -- --shot out.png` (icon-shaped mask, rotated mask, nine-slice rounded
panel over a scrolling list, two-side fade strip over a horizontal scroll, inverted mask); `-- --frames DIR N` writes the scroll
sequence and `-- --check` asserts pixels (also part of `zig build test`).

### Materials

A sprite, nine-slice or text node can draw with a material: a built-in (`flash`, `tint`, `outline`, `dissolve`, `palette`, `grayscale`,
`glow`, `cracks`) or a game's own shader (`host.addMaterialShader`). The screen file names it, and the bake checks every
value against the shader's parameter layout:

```zig
.materials = .{
    .shine = .{ .shader = "sheen", .params = .{ .width = 0.9, .tint = "gold" }, .pad = 2, .texture = "noise.png" },
    .rim = .{ .shader = "outline", .params = .{ .width = 2, .color = "#ff000080" } },
},
// on a sprite, nine-slice or text node: the preset, or the preset with values of its own
.material = "shine",
.material = .{ "shine", .{ .width = 0.25 } },
// in a clip: any float or vector parameter
.{ "Card", .@"material.tint", .{.{ .dur = 0.5, .to = "gold" }} },
```

- **Presets.** `.materials` maps a name to `.shader` (a built-in, or a shader whose layout file the bake was given:
  `UiBakeOptions.material_layouts = &.{host.materialLayout(sheen)}`, `ui-bake --material-layout FILE`), `.params` (by member
  name), `.pad` (texels of room around the sprite, 0 to 16; a built-in outline or glow computes its own) and `.texture`
  (the shader's second texture, a path like a sprite's). A preset starts from zeros, or from a built-in's constructor
  defaults (`amount` 1 where the constructor sets it).
- **Values.** A float takes a number, `vec2` a pair, `vec3` and `vec4` a list of numbers or a colour (`#RRGGBB`,
  `#RRGGBBAA` or a palette token, RGBA 0 to 1), `int` and `uint` whole numbers. `node_size` (a `vec2`) and `time` (a
  float) are filled by the runtime, the node's size in device pixels and the screen's clock, and cannot be set. Arrays,
  matrices and structs keep their bytes and cannot be set from a screen.
- **Each node has its own copy.** A node that names a preset copies its 64-byte block when the screen is created (into the
  tree's `material_blocks`, so a node without a material carries no block; a pooled item keeps its block while recycled
  and starts again from the preset's values).
  Changing or animating a value on one node never changes another (the uGUI mistake, where `image.material` edits the
  asset every user shares, cannot happen). Nodes whose blocks hold the same bytes draw in one batch; a node with its own
  values starts a batch of its own.
- **Clip tracks.** `.@"material.NAME"` animates a float, `vec2`, `vec3` or `vec4` member with tweens and oscillations like
  any other track. Several tracks on one node animate different members; two on overlapping bytes are refused. At run time
  a clip owns each parameter it plays, not the whole material: a second clip on the same bytes takes them over (and its
  restore gives the value the first one started from), clips on other parameters of the node keep playing, and
  `Tree.setMaterialParam` takes the bytes it writes from a clip, as a property write does.
- **From code.** `Tree.setMaterialParam(node, offset, value)` writes a value at a byte offset of the node's block
  (`@offsetOf(sheen.Params, "width")`, or `material_layout.BuiltinParams("glow")` for a built-in); only that node paints
  again. `value` is an `f32`, `i32` or `u32`, or an array or `@Vector` of 2 to 4 of one, checked at compile time.
  `node_material.writeTrack(tree, index, param, value)` is what a clip player calls for a `.material` track (`Track.param`
  packs the offset and lane count).
- **Bound motions.** `bindMotion(node, .{ .material_param = .{ .offset = @offsetOf(sheen.Params, "phase"), .lanes = 1 } },
  motion)` drives one parameter (1 to 4 float lanes, the member's kind) from a `gk_motion` motion. Ownership is per
  parameter, and the writer started last wins: the bind takes those bytes from a clip, a clip track or `setMaterialParam`
  on overlapping bytes cancels the bind, a second bind on overlapping bytes replaces the first (a `vec4` and one of its
  lanes too), and binds on other parameters (or the node's tint) keep running. A bind adopted over a hot reload keeps
  its parameter from the clips the reload carries. It fails with `error.InvalidProperty` on a node without a material and
  `error.InvalidValue` for a parameter outside the block or the wrong lane count.
- **Which nodes.** A `.sprite` (plain, tiled or filled), a `.nine` (filled or not) or a `.text`. The shader sees the whole node
  as one surface: `region` is the node's rectangle in the texture's texels for every piece (a nine-slice's nine cells, a
  tile window, the pieces of a fill, each glyph), so `(materialTexel() - region.xy) / (region.zw - region.xy)` runs 0 to 1
  across the node and a sheen sweeps the button once, not once per cell. `node_size` is the node's size on every kind. A
  nine-slice grows by the material's padding on its outer edges; tiles, fills and glyphs take no padding. On text,
  `materialSource()` is the drawn glyph (its fill over its outline, no shadow), and rich-text icons and underlines draw
  plain.
- **Rules the bake checks.** The node needs a `.sprite`, `.nine` or `.text`; a component instance takes its material on
  the component's root; a preset must exist in the same document; every value must fit its member. A layout file must
  pass the same checks everywhere it is read (`material_layout.read`: the bake tool, hot reload, which also watches the
  files, and the editor's inspector): a block of at most 64 bytes and a multiple of 4, members inside it that do not
  overlap, no duplicate names, no built-in's name.
- **At run time.** A fill or tile set from code draws with the material, as a baked one does. The reader refuses a `.uib`
  whose material node has no sprite, nine-slice or text.

The baked `.uib` stores the presets (`Model.materials`, each with its shader's layout hash), the blocks of nodes with
values of their own and each node's preset ([formats/ui-bin.md](formats/ui-bin.md)). The emitted sprite command carries
a one-based index into the paint's `CommandList.material_table`; the host turns that into draw materials
([host.md](host.md#materials-on-ui-nodes)) and refuses a shader whose layout hash differs from the baked one. The
material follows the node's paint pose and its soft masks like the sprite does. Runtime values set from code are not
carried over a hot reload.

**Prior art.** Unity UI shares one material asset between `Image`s; per-element values need a material instance
(`image.material` creates one and breaks batching) or vertex channels, and `MaterialPropertyBlock` does not apply to UI and
breaks SRP batching on renderers. Godot 4 has `instance uniform` on canvas items (up to 16 per shader), set per node
without a new material. GabKit takes Godot's model: the preset is the shared material, a node's own value is a
per-instance copy of a 64-byte block, and batching depends only on the bytes, not on whether a value was overridden.

**Prior art for the node kinds.** Unity UI's Sliced and Tiled `Image` hand the shader each slice's own texture UV, so an
effect in UV space repeats per cell and per tile, and Filled keeps the sprite's UV; TextMeshPro maps a face texture per
character, per line or per paragraph. Godot's `NinePatchRect` and `Label` take one `CanvasItem` material for all their
draws, the shader reading `UV` per patch or per glyph and `COLOR` already decoded. Rive has no custom shaders; a sheen
there is a gradient shape in the artboard's space. GabKit keeps Godot's one material per node, with the shader seeing the
decoded pixel (a glyph's coverage, outline and colour are already applied in `materialSource()`), and changes the
mapping: `region` gives every piece the node's rectangle, like TextMeshPro's paragraph mapping or Rive's shape space, so
the material ABI (`GABKIT_MATERIAL_ABI` 1) stays as it was. A shader that wants per-texel work still has `materialTexel()`
and the texture's own texels.

### UI particles

A node with `.particles = .{ .effect = "coin_burst" }` plays a [`gk_particles`](particles.md) effect **at its place in the
paint order**: after the node's earlier siblings, before its later ones, inside its parents' scissor, soft masks and paint
pose, with its ancestors' alpha. There is no separate world layer. Use it for what belongs to a widget (a chest's coins,
a button's burst, a sparkle on a list row, an icon's glow), not for effects in the game world.

| Field | Default | Meaning |
|---|---|---|
| `effect` | required | Effect id in the registry the game gives `gk_ui_fx.Options.effects` (the same `.zon` files gameplay uses) |
| `emit` | `.effect` | `.effect`: the effect's own `shape`, centred on the node. `.area`: uniformly inside the node's rectangle. `.outline`: along the rectangle's outline (rectangle `edge` spawn in `gk_particles`) |
| `play` | true | Starts at bind and whenever the node becomes visible again. False: only `play` / `burst` start it |
| `realtime` | true | Steps with the real `dt`, so effects run while the game is paused. False: the game `dt` |
| `seed` | 0 | Seed of the node's random stream; 0 draws one from the runtime's stream |

The model carries only the node and its pose. The emitter writes a `draw.Command.particles` (`node`, the `affine` from
node-local canvas pixels, measured from the rectangle's centre, to device pixels, the node's tint, a paint slot and the
node's mask references), so the cached command list never changes with the particles. Per-frame instances come from the
runtime, `gk_ui_fx.Fx`, one `gk_particles.System` per node with its pool reserved at `bind`:

```zig
var fx = try ui_fx.Fx.init(gpa, .{ .effects = &registry, .sprites = set, .seed = 1 });
try fx.bind(&screen.runtime);                       // after the tree exists, at the address it keeps; again after it changed
// each frame, before collectPaint:
_ = try fx.step(&screen.runtime, screen.view, .{ .real = dt, .game = game_dt });   // true: the layout ran again
const display = try screen.collectPaint(true);
const lists = host.particles.uiParticles(&out, &scratch, fx.batches(), set, sheet, &diag);
// submit gpu.UiLayer{ ..., .particles = lists } with display.list as usual
```

| Call | Meaning |
|---|---|
| `bind(tree)` | Finds the particle nodes, reserves pools, keeps the state of nodes that stay (matched by node id and effect; a node whose effect changed restarts, a node that is gone loses its particles and flights). Unknown effect ids are counted in `stats.unknown_effects` and the node draws nothing. The `Fx` keeps the tree's address and `step` / `fly` assert it: bind again after moving the `Screen`, and after a UI reload gives a new tree. Invalidates `batches()`. An allocation failure leaves the `Fx` inert (it steps and draws nothing) until a later `bind` succeeds |
| `setEffects(tree, entries)` | Swaps the effect registry and rebinds; see "Hot reload" below |
| `play(id)` / `stop(id, clear)` | Start, or stop emitting (`clear` removes the live particles too) |
| `burst(id, n)` | `n` particles at once from a fixed set of burst slots (`bursts_per_node`). A slot is never overwritten while its burst waits or plays: when all are busy the burst is dropped and false is returned. A burst on a node that was hidden at its last `step` is dropped the same way (a hidden node is cleared and plays nothing); before the first `step` it is kept |
| `active(id)`, `liveCount(id)` | State for game logic and checks |
| `step(tree, view, dt)` | Lays the tree out for `view` if needed (so it may come before the first `collectPaint`), steps every visible node, advances flights and the clock. A hidden node is cleared, and restarts if `play` when shown again (state-driven start/stop: bind the node's visibility to a state). A node whose id no longer resolves (the item was removed since `bind`) is hidden and loses its flights. Invalidates `batches()`. Returns whether the layout ran again (`layout.ensure`'s flag); `error.Layout` when it failed, and nothing advanced. An unbound or inert `Fx` returns false |
| `batches()` | This frame's instances per node, valid until the next `step` |
| `fly(tree, view, source, opts)`, `takeArrivals(out)` | Fly-to-target, below |

**Fly-to-target.** `fly` sends `count` sprites (the source node's effect, as sprite, size and colour) from the source
node to a target node along a quadratic bezier. Each flight's control point is the midpoint plus a seeded random pull
along and across the line (`spread`), position follows a `gk_motion` ease (`ease`, default `in_quad`), and `end_scale`
and `spin` shape the sprite. Flights start `stagger` seconds apart and the target is read every frame, so a moving or
scrolling target is followed. A flight is a **pure function of its age**, so the same seed gives the same path at any
frame rate, and arrivals are exact: `Arrival{source, target, tag, count, time}` is queued per flight or per `group`
flights, with `time` the exact landing second on the `Fx` clock (the sum of the `dt`s given to `step`; `f64`), and the
game drains `takeArrivals` to count a number up or punch the target (`gk_motion` punch). Typical wiring: the chest opens,
`burst` plus `fly(... .count = 12, .tag = 1)`, each arrival adds to the counter and punches it.

**Arrival order is independent of the step size.** Every request starts at an absolute time on the `Fx` clock; landings
are ordered by absolute landing time, then by request, then by flight, so two requests give the same event order at 1/60 s
steps and at one 1 s step.

**Where flights draw (`FlyOptions.layer`).** Flights are drawn in the batch of a **host** particle node, in that node's
space: its scissor, soft masks and paint pose apply, and they vanish when the host is culled or hidden, or when its alpha
is 0 (the host's tint scales them); they still land and arrive on time. The default host is the nearest ancestor of both source and target that is a particle node, else the
source itself. That default is wrong when the source sits in a clipped list or a rotating parent and the target does not:
give `layer` a particle node that has the space you want, typically a full-canvas overlay node (`.effect` that never
plays) placed late under the root, so the coins draw above every sibling and outside any list mask. Positions are
computed in canvas space and mapped into the host's space, so the flight stays on its line even when the host is moved,
scaled or rotated. A flight keeps the source node's effect (sprite, size, colour).

- **Pools are fixed.** Nothing allocates after `bind`: bursts per node, flights, requests and queued arrivals have
  limits in `Options` (a full burst pool refuses the burst; flights that land while the arrival queue is full wait
  undrawn, none is lost). A node's emitter pool is `1 + bursts_per_node` plus, for an effect with sub-emitters, one per
  birth or death the burst slots and the effect's own cap can cause (at most `emitter_cap`, 1,024); its particle pool
  follows the emitters actually reserved, and never exceeds `Options.max_particles_per_node` (default 4,096): a node that would need more drops the overflow, counted in its `System`'s `stats.dropped`. Raise
  the option for a node with a heavy effect. `Options.max_emitters_per_node` overrides the emitter count.
- **Space.** Particles live in node-local space, so the node's scroll offset, paint transform and its ancestors' rotation
  and scale carry them. The drawer places each instance with the composed affine: the position goes through all of it,
  size follows `sqrt|det|` and rotation adds the affine's turn (for a mirroring pose, the turn left after the mirror).
  Shear and the mirror itself are not drawn (the particles stay upright squares of the right size).
- **Clip and masks.** The scissor and the soft masks (including nested ones, a rectangle mask and a sprite mask) apply,
  through masked particle pipelines; they are built lazily with the other mask pipelines (`Drawer.prepareMasks`).
- **Draw order inside a node.** One run per blend and per batch (simulation, then the flights it hosts): within a node the
  blends do not interleave by emitter, as in [particles.md](particles.md#drawing-host-adapter). The particles draw above
  the node's own sprite, nine-slice or fill, but **beneath its own text and its children**: put an effect node after the
  widgets it should cover, as a later sibling or a child, as the demo's button does.
- **Cost.** A model without particle nodes is byte-identical to before: same commands, runs, `GKUI` bytes and shaders.
  A UI layer that carries a non-empty particle list skips the cached head prefix (it prepares fresh each frame); pass
  null or an empty slice for a frame with nothing alive and the cache stays. With 2,000 live particles over 50 nodes
  (`--bench`, columns `sim`, `adapt`, `tree`, `render`: per-frame CPU of the step, of turning the output into drawer
  records, of the UI tree's `collectPaint`, and of `Drawer.render`) the UI path costs about 36 + 18 + 0.2 + 18 us and the
  same particles in one `System` through `particleLayers` about 12 + 38 + 0 + 10 us (see [host.md](host.md#ui-particles)).
- **Limits.** The raylib renderer ignores the node. Hits ignore it.

**Hot reload.** `Entry.effect` points at the game's loaded effect. When a `particles.Watcher` swaps its generation
(`update` returned true), pass the new entries to `fx.setEffects(&tree, entries)` **in that same frame, before
`watcher.collect` and before any other `Fx` call**: it re-points the registry, rebinds, and restarts the nodes whose effect
changed; flights in the air keep their path and land on time (they follow their effect by registry index and id, so
editing the entries in place and passing the same slice works too). When it returns nothing refers to a definition of the
old registry. The `Fx` plays through its own systems, so the watcher's emitter tags do not retain the old generation:
`update` only retires it and `collect` frees it, which is why `setEffects` comes first. Never keep an `Entry` across a
`true` return of `update`.

Demo and check: `cd host && zig build uiparticles-demo -- --shot out.png` (chest coins fly to a counter that punches and
counts through an overlay host node, a button burst, a masked list with a looping sparkle per row, an effect under a
rotating, breathing parent); `-- --video out.mp4 --seconds 8`, `-- --bench` and `-- --check` (part of `zig build test`).

The result demo (`cd host && zig build result-demo -- [--shot out.png --time T] [--video out.mp4 --seconds S] [--check] [--art DIR]`,
`host/tools/result-demo.zig` and `host/tools/result/`) shows the three features together: an animated "Victory" screen
(wipe out of the battle, a hero band that opens, holds with a slow push-in and drifting edges and then drops, a title that a
soft mask wipes in with a screen shake on landing, a stamp with a ring and star bursts, a collapse into a striped wavy
header, two-tone title, reward slots with a white-flash reveal, a pulsing "Tap to close", fade back).
It is the reference implementation of the [UI motion standard](ui-motion-standard.md).
Every beat is a `gk_motion` item bound to a node, except the particle start and stop and the impact bursts, which are
time gates in the demo's `tick()` (`Fx.play`, `stop`, `burst`), and the screen shake, a standalone `NodeHandle.shake`
whose noise comes from the GabKit `Rng`. The wave edges are two inverted soft masks (texture masks, so the flex is the
mask's Y scale and the sideways travel a horizontal move of a mask 120 px wider than the canvas) that carry cream paper
over unmasked band content, because a mask's pose moves its whole subtree. The title's wipe is a mask moving across with
a counter-moving child that cancels its travel. The two-tone title is two mask nodes (one `Above`, one `Below` and
inverted), each with its own copy of the title. Group fades use the paint tint, since an `alpha` property write re-emits
geometry. The whole timeline is allocation-free, which relies on `reserveCommands` plus one warm collection, on
`reserveMotionBinds(160)` and on the motion bank's capacities (`--check` counts it, and asserts no GPU object is created
while it plays). `--art DIR` swaps the placeholder pictures (`bg`, `hero`, `duo-a`, `duo-b`, `icon-0`, `icon-1` PNG,
`title.ttf`; each is registered as a runtime texture of its real size, since a baked texture size would crop a larger image) and fails on a missing directory; `--check` is part of `zig build test`.

### Button behaviours and feel (U9)

A `button` control (`kit.controls`, `ui/src/controls/button.zig`) has a **behaviour** and an optional **feel**. Both are
set at bind time (`bindButton(id, behavior, feel)`) or later (`setBehavior`, `setFeel`); both are data.

| Behaviour | Press | While held | Release |
|---|---|---|---|
| `tap` (default) | `pressed` | | `clicked` when released over the button, else `canceled` |
| `.hold_confirm = .{ .duration }` | `pressed` | `hold_progress` (`value` 0..1) every `step`; reaching 1 raises `held` once | after `held`: nothing. Early: `hold_progress` 0, `hold_canceled`, `canceled`. **No click, ever**: a quick tap does nothing (it shows as `pressed`, `hold_progress` 0, `hold_canceled`, `canceled`) |
| `.repeat = .{ .delay, .interval, .accel, .min }` | `pressed`, then `clicked` at once | after `delay`, `repeated` (`index` = n from 1) every `interval`; the interval is multiplied by `accel` after each repeat, never below `min` | nothing (it clicked on the press) |

- The timing core is `ui_policy.button` (`Behavior`, `Press`, `nextInterval`). It is not behind the legacy C ABI scalar
  functions and `Button` (`gk_button_*`), which keep their frozen behaviour and goldens. It sums time in f64 and fires repeats at fixed times, so any partition of the same
  time gives the same counts (one 0.78 s step and 47 steps of 1/60 s both report the same repeats); one step reports at
  most 64 repeats and drops the surplus after a stall.
- Timing runs on the `dt` given to `Controls.step`: pass the real frame time. A paused game (game clock 0) still confirms
  holds and repeats, and feel motions (`clock = .real`) still play.
- One pointer captures a button as before. Leaving the button cancels a hold and stops a repeat for good (re-entering does
  not resume). A drag past the slop over a scroll view cancels the press (`canceled`; a hold also `hold_canceled`). A
  repeat inside a scroll view defers its first click: it comes on a tap's release, or with the delay, so a scroll drag
  never clicks. Disabling the button (or an ancestor) mid-press cancels it.
- Keyboard: Enter or Space on a focused hold or repeat button begins the same press (`pressed` without a position);
  `keyUp(key)` ends it. The host must call `keyUp`; without it the hold runs until the focus moves, a pointer goes down
  or the control is disabled. OS key repeats of the same key are ignored, and a button a pointer holds is not pressed
  by the keyboard too. `tap` buttons click on key down as before.
- `setBehavior` to a different behaviour ends the button's running presses (pointer and keyboard) with the old
  behaviour's cancel events; the same behaviour is a no-op. `forget` of a button mid-press does the same. `rebind` (hot
  reload) drops running presses without events.
- Only `button` controls take a behaviour or a feel (`InvalidValue` for other kinds).

**Feel** (`Feel`): `hover` and `press` are `Reaction`s (a `Pose` of paint scale, paint offset, rotation and tint, plus a
`Timing` of duration and ease); `release` is the `Timing` of the return from the pressed pose (`out_back` or
`out_elastic` give the spring-like settle); `cues` map each trigger to sound and haptic ids. `Feel.standard` is scale 0.92
in 0.06 s `out_quad`, back in 0.25 s `out_back`. The poses are relative to a **rest pose**: read when the feel is set,
per channel, from where the motions on that channel end (`Tree.motionEnd`: the real final value of a counted loop, a yoyo
or an incremental one included, of the item that ends last in a sequence), else from the node's paint now (also when a
motion loops endlessly: it has no end value), or `setFeelRest(id, Pose)` (grey while unaffordable, say). A temporary value
(an entrance tween's start) is not captured, so a game that changes the paint on a channel the feel uses after an intro,
or runs an endless motion on it, calls `setFeelRest`. A value a pose cannot hold (not
finite, a scale of zero or less) becomes the identity for that channel and is counted in `feel_rest_rejected`. A non-uniform
paint scale is kept (`Pose.stretch` is the vertical scale relative to `scale`). Press, hover and release compose on it:
scales multiply, offsets and rotations add, tints multiply (a null tint is white). The feel **owns** only the paint channels
its poses animate, and those the game sets with `setFeelRest` (a rest that was only captured is never written, cancelled or
counted as used; `Tree.setPaintChannels` cancels and writes just the owned ones): a game's motion on another channel, an
endless tint pulse under a scale-only feel, keeps running, and a game that wants its own motion on an owned channel animates
a parent or a child.
It animates them as `gk_motion` tweens bound to the node (docs/motion.md), so a hover during a press or a press during a
release retargets from the current value. A tween that cannot start (bank or bind table full), a removed or replaced feel,
a `forget` of the control and a hot reload write the pose at once instead, so the node is never left mid-pose; without
`setMotions` the poses apply at once. `setFeel` validates the feel (`InvalidValue` for a zero, negative or non-finite scale,
a non-finite offset or rotation, a negative or non-finite duration); replacing a feel puts the node back to rest first and
raises no hover cue for a mouse already over the button.
`Controls.setMotions(&bank)` gives the bank (it must outlive the controls and the screen); the host steps it and calls
`applyMotions` as for any motion. `setFeel`
reserves four bind slots per feel button (`Screen.reserveMotionBinds`); a motion that cannot start is counted in
`feel_dropped`. Feel motions carry `Options.user = feel_user`, so a host draining the bank's events can skip them.
Assumed: no spring-solver reaction (`ui_policy.spring` has a different clock model); `out_back` and `out_elastic` are the
spring look.

**Sound and haptics are ids, not calls.** Every trigger that has a non-zero id raises a `cue` event
(`Event.cue` = `hover`, `press`, `click`, `held`, `repeat`, `canceled` or `rejected`, with `Event.sound` and
`Event.haptic`); the host plays them: ids 1..4 are the host's standard haptic effects and 16..255 are the game's own
(`host.haptics.define`; docs/host.md "Haptics"), and the game plays a cue's haptic id with `if (e.kind == .cue) host.haptics.play(e.haptic);` in its `Controls.poll` loop. No audio or haptic dependency enters the UI, a feel is plain data, and a game with no
audio ignores the events. `rejected` is a press on a disabled button.

**Mouse or touch** is runtime state. Hover (and so the hover reaction and cue) only comes from a mouse. Without
`Config.auto_device` the device is `Config.device` until `setDevice`. With it, `hover` marks the mouse, and
`pointerDownAs(.touch | .mouse, ...)` names the device of a press; the SDL host gives it as `ctx.pointer_device`
(docs/host.md "Pointer device"; the touch pseudo mouse never arrives as a mouse).
A touch press after mouse use clears the hover, and the next `hover` brings the mouse back.

**Hit padding** (`.hit_padding = .{ x, y }`, canvas px each side, default 0, non-negative) grows a node's own touch and
click area without moving layout or paint. `Screen.hitTest` searches in two passes: the real rects first, then padding.
Padding wins only against a real hit that is painted behind the padded node (earlier in paint order; a descendant of the
real hit is in front of it), so it never clicks through an overlay: a dialog drawn after a padded button takes the tap even
inside the button's padding. The padding of a node beats the real rects of its own ancestors (a tap near a small icon lands
on it, not on its panel); any other real hit behind it wins, so a padded sibling never takes a tap that lands on another
node's real rect. A host that knows which nodes take input passes `hit.Blocks` (`Screen.hitTestWith`): decorative real
rects behind the padded node (a backdrop behind the icon) then give way too. `Controls` does: a real hit on a control
(a press target) wins, anything else, a backdrop, a panel, a scroll view or a list row's background, does not. Padding is
not ink: it never extends a clip, a parent's bounds or paint culling (a scrolled-out list item is not reachable by its
padding), and a node whose real rect is culled has no padding. Under a host `hit_policy` (Gum's rule) padding outside the
parent's rect is unreachable. Children keep their painted bounds and clip, and a paint scale or rotation of the node
scales the padding with it. It is a node property (editor Inspector row "Hit padding", `set`,
state patches), wire format v10 (see [ui-bin.md](formats/ui-bin.md)).

Recipe and check: `cd host && zig build button-demo` (window; Tab, Enter, Space too), `-- --shot FILE.png`,
`-- --video FILE.mp4 --seconds S`, `-- --check` (part of `zig build test`; asserts the poses, the hold fill, the repeat
gaps, the padded hit and that input, step and poll allocate nothing).

### Global tooltip (U12)

Keyword tooltips from a table (a keyword list in Zig, links in loc text, ready-made cards) are the optional
[gabkit-tooltips](https://github.com/open-ssstudio/gabkit-tooltips) extension, built on this session.

One **session** per `Controls`: at most one chain of cards (`max_cards` 4, `Config.max_depth` 3 by default), each card a
hidden node the game owns, filled by a callback. The policy is headless in `ui_policy.tooltip_session`
(`src/ui_policy/tooltip_session.zig`: `Session`, `Resolver`, `place`, `corridor`); `ui/src/controls/tooltips.zig` maps it
to the tree and `Controls` (`kit.controls.tooltips`). It does not replace the U4d tooltip (a text node after a mouse
dwell, `setTooltip` / `setTooltipNode`) and shares nothing with the D3 `ui_policy.tooltip.Tracker`; use either per source.

**Subjects and callbacks.** A subject is `(kind u16, id u32)`: what a card shows is the game's. `Controls.setTooltipCards(nodes,
hooks, options)` takes one hidden direct child of the screen root per depth, **the last children of the root** (the popup
layer rule: they paint last and hit first; the call checks it), and `Hooks{ctx, fill, links, limits}`. `fill(ctx, controls,
*Fill)` writes `Fill.subject` into `Fill.card` and names, in `Fill.rows[i]`, the node of the row that shows link `i` (a row
is where a hover, a tap or a press drills). `links(ctx, subject, *LinkList)` lists a subject's relations from any source
(a table, `loc` `linkTargets`). A failing `fill` closes the whole chain; the input call does all its work first and
then returns the error (`Controls.finish`, so `pointerUp` frees its slot and `step` still finishes). **A callback must not
call a tooltip function** (`closeTooltips`, `openTooltip`, `tooltipDrill`, `pinTooltip`, `setTooltipCards`): it returns
`error.InvalidState`, and `fill` writes only its own card's subtree.
`setTooltipSource(node, .{subject, strategy, close, action, long_press})` makes a node (or any node inside it) a source.
`action` says a tap on it does something; it is derived from the **pressed control** (the control under the press: a bound
button, toggle, check box, radio button or dropdown has one), so a container source with a button inside opens on a tap
elsewhere and long-presses on the button. `long_press` overrides the derived arming either way. A recycled list row sets
its source in the row binder; registering a node again with another subject swaps an open card to it in place. A source
that is removed (`clearTooltipSource`, `forget`), hidden or scrolled fully out of its scroll view closes its card and
drops its dwell and armed long-press. `forget` of a subtree holding a card node deactivates the tooltips like `rebind` (set them up again). A zero `dt` moves
no clock but the cards still follow their sources; a tooltip error never comes out of a later, unrelated call.

**Links in text.** A `<link=name>` inside a text node can be a source of its own. `setTooltipSource(node, .{ .subject = tooltips.no_subject,
.text_links = true, .strategy = ... })` makes each link of the text node a source, anchored on the link's own rectangle (`Screen.linkRect`), and
`Hooks.link(ctx, name) ?Subject` maps the link name to the subject whose card opens (null: the link is no tooltip, as for `help`
in a text that also links keywords). The subject in `SourceInfo` stays a required field, so a node source cannot forget it, and is
ignored then. Registering a node again with `text_links` flipped closes the card it opened. Hover, tap, long-press and the swap work as for any
source, so moving from one link to the next swaps the card in place after `swap_dwell`, with no hide in between. A text inside a
button has the button's `action`: a tap clicks, a long-press on the link opens the card. The text node itself is the source, not
the link's text: register the text node (not the button around it). The link hit is the hit test of `Screen.linkAtWithPolicy`
with `Config.hit_policy`, made only when the pointer is over such a node. Focus and `openAt` do not open a link source. A source
remembers a hash of its link's name, and `step` compares it every frame: a text that was rewritten under an open card (the link is
gone, or another name sits at its number), or while the dwell for it still ran, closes the card or opens none. A link scrolled out
of its scroll view closes its card even when the rest of the text is still in view.
`Fill.text` names a text node inside the card (its body): each `<link=...>` in it that `Hooks.link` maps to a subject is added to the
card's links, with the resolver's rules (a subject listed already keeps its row, the card itself and any card of the chain are
left out, the depth limits and `max_links` apply), and a hover or tap on it drills into that card like a link row. A body link answers
on the line it is on, not in the box around a wrapped link, and a subject written twice answers at every place it is written
(`Screen.linkRects` gives one box per line; the session keeps up to `max_link_parts` boxes per link, and the nested card hangs from
the one that was pointed at).
`Hooks.link` is a callback: it must not call a tooltip function (`error.InvalidState`).

**Relation resolver (GabKit's).** `resolveLinks` filters a subject's links: duplicates, a link to the subject itself,
a link to any ancestor in the open chain are dropped; the session's `max_depth` and the per-kind `KindLimit{kind,
max_depth}` bound the chain (a kind at its limit shows no link rows); at most `max_links` (8) per card, in the game's order.

**Triggers follow the live device** (`Config.auto_device` and `pointerDownAs`/`hover`, as for buttons):

| Device | Open | Swap | Close |
|---|---|---|---|
| Mouse | hover dwell (`dwell` 0.5 s) | another source: `swap_dwell` 0.12 s, in place | the pointer leaves the source, the card and the **travel corridor** (rect from source to card, inflated `travel_pad`) for `grace` 0.25 s; a press on the source closes it and keeps it shut until the pointer leaves |
| Focus | focus rests `focus_dwell` 0.6 s | moving focus swaps | focus moves off a source (grace), Escape closes the deepest first |
| Touch | a tap (on the release) | tap another source: swapped in place | tap empty space; tap on the card pins it (`tooltipPinned`); `CloseRule.timed` (default) closes after `touch_close_after` 4 s, `.tap_away` and `.release` (a hold-to-peek, armed as a long-press even on an info source) are per source |
| Long-press | a press held `long_press_time` 0.5 s on a source **with an action** (or `close = .release`) | | the control's press is cancelled (`canceled`, no `clicked`); the card stays after the release. A hold-confirm or repeat button keeps its own hold and has none. A mouse button only with `Config.long_press_mouse` |

Hovering a link row for `drill_dwell` 0.2 s (a touch: a tap) opens the nested card; the chain closes back to what the
pointer touches after the grace period. A lock holds a card and those under it: **pinned** (`pinTooltip`) until unpinned,
a tap elsewhere or Escape, or **held** (a press inside it). A device switch closes an unpinned chain; a pinned one stays.
A mouse click on a card does not pin it (the card follows the hover); `pinTooltip` does. Pointer input behind a modal popup
opens no card; a card opened from a source inside a modal popup belongs to it (a tap on the card neither dismisses the
modal nor clicks it). While a U12 card is open the U4d text tip is suppressed (hidden, its delay restarts afterwards).
`rebind` (hot reload) drops the session and hides the cards; call `setTooltipCards` and `setTooltipSource` again. Hosts
and game code can drive it directly: `openTooltip(node)`, `tooltipDrill(depth, link)`, `closeTooltips`, `tooltipDepth`,
`tooltipSubject`. Escape in `Controls.key` closes the deepest card first and is consumed.

**Placement** (`place`, canvas pixels): a strategy (`above`, `below`, `left`, `right` of the source, or `pointer`, below
the pointer by `pointer_gap`) with centre or start alignment. The card is clamped inside the visible canvas (safe area
included) with `Options.margin` 4; the preferred side is tried, then the opposite, and for a nested card the two
perpendicular sides; a side that does not fit is **mirrored once**, and `hysteresis` (12 px) keeps a flipped card on its
side while the room gained is smaller (no oscillation as a source moves). Non-finite sizes and anchors count as 0 and the
card must be inside on both axes. A nested card keeps clear of the link row it hangs from (hard rule) and of **every card
above it** (`PlaceIn.avoid`, the ancestors' rects, no allocation). Candidates in order: the cascade on the parent's side,
the parent's other horizontal side, right then left of the union of the ancestors (level with the row), below then above
the parent (x at the row). The first that is inside the canvas, clear of the row and of every ancestor wins, with the
hysteresis per candidate; else the one covering the least of the other ancestors with the row kept clear; only then the
clamp. `ui_policy.layout.clampWidth` / `clampHeight` were not reused: they clamp a size to a point, while this needs the
candidate sides and the keep-clear rect. A card's link-row rects are read after the card moved (this frame's).

**Cost.** The session is fixed-size (no allocation); `setTooltipSource` allocates one map entry; input, `step`, `fill`
bookkeeping and placement allocate nothing once warm (checked in `tooltips_test.zig` and in the demo). Time is the `dt`
given to `Controls.step` (the real frame time); no wall clock. No wire-format change.

Recipe and check: `cd host && zig build tooltip-demo` (window: hover or tap the chips and Use; Escape), `-- --shot FILE.png`,
`-- --video FILE.mp4 --seconds S`, `-- --check` (part of `zig build test`; the scripted mouse and touch timeline: dwell,
travel, drill twice with the third card below the second, swap, touch tap, swap and drill, a long-press on a button that must not click,
the bottom and top edge flips, a device switch, a third card clear of both earlier ones, a link in a text that opens its card, the
next link swapping it in place with no flicker, a long-press on a link inside a button that must not click, and zero allocation in the
controls).

### 3D views

A node with `.view3d = N` (`u16`, zero is none; editor row "View 3D id") is a window onto a 3D scene the host registers
under view id `N`. The emitter writes one `draw.Command.view3d` (`View3d`: `id`, `dst`, `tint` white with the node's
alpha, `affine`, `paint_slot`, `mask`) before the node's own sprite, particles, text and children, so a node's sprite draws over
its view (a frame or a glass overlay). The node needs no sprite or texture, and an alpha of 0 or an invisible node emits nothing. Like a mask node, a `.mask` node draws its
view only with `.mask_show_graphic`.

The host renders the registered scene into a texture of the node's pixel size and draws it as an ordinary quad in UI
draw order, so scissors, soft masks and paint slots apply to it like to a sprite. The scene, its camera and its
update cadence belong to the host, not to the UI tree. A layer's `has_view3d` flag (`CommandList`, `UiLayer`)
tells the drawer whether to look for view commands without scanning the list. The raylib renderer and the shot tool draw nothing for a
`view3d` command, since a 3D view needs the SDL host drawer. A tree without `view3d` emits byte-identical commands.
Wire format: [ui-bin.md](formats/ui-bin.md), v11.

### Fill, filter, tile and paint pivot

Four additions to a sprite or nine-slice node. All are opt-in: a tree that uses none emits the same commands as before.
Wire format: [ui-bin.md](formats/ui-bin.md), v12 (the paint pivot is runtime only).

**Fill** (`.fill = .{ .amount, .kind, .start_angle, .clockwise }`) draws part of the node, for a progress ring, a cooldown or a
bar. `amount` is 0 to 1 and is clamped when drawn, so a spring may overshoot. `kind` is `.radial` (a sweep around the node
centre, starting `start_angle` degrees counterclockwise from the top, clockwise by default), or a bar that grows
`.from_start`, `.from_end`, `.from_top` or `.from_bottom`. The bars from start and end mirror in RTL, a radial fill does not.
Write it at runtime with `node.set(.fill_amount, 0.4)`: state patches, exposures, transitions and motions
(`.property = .fill_amount`) all go through the same number lane, and a write re-emits that one command without layout.
The geometry is CPU only, no shader change (`ui/src/fill.zig`, shared by the raylib renderer and the SDL host). A radial fill
splits the sweep into two wedges of at most 180 degrees and clips every cell to them: at most 4 quads per cell, so 4 for a
sprite and 36 for a nine-slice, and a bar is 1 or 9. A command always draws its full quad count, padded with zero-area quads,
because the host re-uploads a layer when a command's vertex count changes. At amount 1 the first quad of each cell is the
normal quad, so the pixels equal an unfilled node. Limits: the radial edge is not antialiased, the hit area stays the full
rectangle, and a soft mask ignores its own fill.

**Filter** (`.filter = .point | .linear | .sharp`) picks how a sprite, nine-slice or inline text icon is sampled, never a
glyph. It is authored only. A node without one takes its nearest ancestor's, then the host default (`Options.linear`).
The command carries the resolved value in `filter`; the emitter walks the parents only when some node in the tree has a
filter. `sharp` needs the host to have enabled the sharp filter; the raylib renderer draws it as point.

**Tile** (`.tile = .{ .scale = 1, .offset = .{ 0, 0 } }`) repeats a whole sprite texture across the node. `scale` is canvas
pixels per texel (it follows the canvas scaler's sprite unit, like `.texture` sizes), `offset` is in repeats, so `1` is one
whole tile and a loop of 0 to 1 is seamless; it moves the sampling window, so the picture scrolls the opposite way.
`node.set(.tile_offset, .{ x, y })` scrolls it and patches one command. The emitter writes one quad whose `src` runs past
the texture, with `tiled = true` for a repeating sampler. It works with `fill`. It is for sprites only and for whole
textures only: a `region`, or a runtime texture registered as an atlas region, is an error. A soft mask ignores its own tile.

**Paint pivot.** `PaintTransform.pivot` (`?[2]f32`, 0 to 1 from the left and top, not mirrored in RTL) makes the runtime
scale and turn happen about that point. Scale comes first, then the turn, both about the pivot, then the `dx`/`dy` move.
The authored `rotation` still turns about the authored pivot, outside this step. `null` (the default) scales about the
centre of the node and turns about the node's authored pivot, so a transform that scales and turns sets `pivot`. It is the
only paint pivot: 0.2.x also had `px` and `py` (scale only), removed in 0.3.0 ([migrations/0.3.0.md](migrations/0.3.0.md)). `Tree.setPaintChannels` takes the pivot with `PaintChannels.pivot`.
Hit testing follows the transform.

**Squash on the parent's axes.** The paint scale stretches a node along its own axes, so a turned card squashes along
its tilted edges. `PaintTransform.parent_axes = true` stretches it along the parent's horizontal and vertical instead: the
turn comes first and the stretch after it, so a tilted card that lands squashes flat against the parent's floor, and the
two together shear it. With a paint pivot both happen about the pivot; without one the authored turn is about the
authored pivot and the stretch about the centre where the turn put it. A node that is not turned draws the same either
way. As a matrix, the node's own axes give `R * S` and the parent's give `S * R`, where `R` is the authored rotation plus
`PaintTransform.rotation` and `S` is `diag(sx, sy)`.

It is a setting of the node, not a value that animates, so every scale writer follows it: a `.scale` motion bound with
`bindMotion`, a clip's `scale`, `scale_x`, `scale_y` and `squash` tracks, and a direct write. Set it once from code with
`setPaintChannels(node, .{ .parent_axes = true }, .{ .parent_axes = true })`, and the `GkMotion` squash beats then
squash that node flat too. A clip can also key it with a `parent_axes` track (steps only, `true` or `false`). Like a
property it starts from the node's value, holds it before its first step, and goes back to it when the clip is stopped
with restore, restarted or replaced by a state switch. It is its own paint channel: writing the scale leaves it alone, and
`setPaintTransform` writes it with the rest. The emitted quads, masks, material regions and hit testing all take the
full affine, so nothing else changes. Prior art: Godot's `Node2D.skew` and Spine's shear add a shear angle, CSS orders
`rotate()` and `scale()` as written, Flash exposes the matrix, and Unity's `RectTransform` has none. A shear angle would
need the animator to work out the angle that keeps a squash flat at each pose, where the order of turn and stretch gives
it directly.

Check: `cd ui && zig build test` (the fill geometry, the v12 format, the emitter and twin tests, and a raylib render of
rings at several amounts, bars, a nine-slice fill, tiles at three offsets and a node scaled and turned about its pivot,
written to `ui/artifacts/fill-shot.png`).

### Flip

`.flip_x = true` mirrors a sprite, nine-slice or tiled sprite left to right, and `.flip_y = true` top to bottom. Both are
node fields and boolean properties, so an override, exposure or state patch can flip a node too (`node.set(.flip_x, true)`).
Wire format: [ui-bin.md](formats/ui-bin.md), v13.

Godot has `flip_h` and `flip_v` on `Sprite2D` and `TextureRect`, and Unity has `flipX` and `flipY` on `SpriteRenderer` (its UI
`Image` has none, so people use a negative scale). GabKit follows them: the flip is a property of the picture, not a
transform. Layout, hit testing, the pivot and children do not move, only the texture under the node is mirrored.

The emitter writes the command's `src` rectangle with a negative width or height, the same rule the host batch uses for
world sprites, so neither renderer needs a new field. A nine-slice reads its border from the far edge of a mirrored source
(`draw.NineSlice.sourceEdges`): its border is the same on every side, so the mirrored source is exactly the mirrored image.
A tiled sprite mirrors its pattern, and its `tile_offset` scrolls it the same way on screen as unflipped, as a
mirrored world sprite's pattern keeps its scroll direction in `host/src/gpu/batch.zig`: the emitter runs the offset
backwards on a flipped axis because that axis reads the window backwards. A fill keeps its geometry and direction, and only the texture under it is
mirrored. Text and empty nodes reject a flip: a mirrored glyph is never what a layout wants, and RTL already mirrors text.

### Clips

A clip is a named animation of a document's nodes, written in the `.ui.zon` file and baked into the `.uib` (v13). The
loaded model holds the baked clips (`uib.Document.clips(model)`), the generated bindings name them, and a screen plays
them ("Playing clips" below).

```zig
.events = .{ "land", "chime" },
.curves = .{ .lift = .{ .{ .time = 0, .value = 0 }, .{ .time = 1, .value = 1 } } },
.clips = .{
    .open = .{
        .length = 1.2,
        .marks = .{ .land = 0.3, .settle = .{ "land", 0.4 } },
        .pivots = .{ .Chest = .{ 0.5, 1 } },
        .tracks = .{
            .{ "Chest", .offset_y, .{.{ .dur = 0.3, .from = -200, .to = 0, .ease = .in_quad }} },
            .{ "Chest", .squash, .{
                .{ .at = "land", .dur = 0.2, .to = 0.8, .ease = .out_quad },
                .{ .at = "land", .dur = 0.6, .ring = .{ .amount = -0.3, .hz = 4, .decay = 0.12 } },
                .{ .at = "settle", .dur = 0.2, .to = 1, .curve = "lift" },
            } },
            .{ "Stage", .offset, .{.{ .at = "land", .dur = 0.15, .shake = .{ .amount = .{ 3.5, 3.5 }, .hz = 40 } }} },
            .{ "Glow", .visible, .{ .{ .to = false }, .{ .at = "land", .to = true } } },
        },
        .uses = .{.{ .clip = "pop", .on = .{ "Slots/A", "Slots/B", "Slots/C" }, .at = "settle", .stagger = 0.08 }},
        .keys = .{.{ .at = "land", .event = "land", .burst = "Dust" }},
        .then = "idle",
        .reduced = "open_still",
    },
    // ...
},
```

**Clip.** `length` (seconds, required), `loop` (default `false`), `marks`, `pivots`, `tracks`, `uses`, `keys`, and the
optional `then` (a clip of the document that starts when this one ends) and `reduced` (the clip played instead when reduced
motion is on). A looping clip has no `then` and no other clip can use it; a reduced variant cannot have one of its own.
Clip ids follow authoring order, counting only the clips that play on their own.

**Times.** A time is seconds, a mark name, or `.{ "mark", offset }`. Marks are named times in the same forms, resolved at
bake; a mark defined through itself is an error. Every block, key and use must lie within `0..length`.

**Node paths.** Track, pivot, key and `uses` paths are relative to the clip's root: `""` is the document root for a clip
played on a screen, and the `on` node inside a used clip. `pivots` maps a path to a 0 to 1 point (from the left and top)
that `scale`, `squash` and `rotation` turn about; it becomes `PaintTransform.pivot` when the clip plays.
A clip that other clips use is checked at each node it is used on, so it can name children such as `Label` and be used
on `Rule1` to `Rule5`. Such a clip is also a clip of its own, played from the document root and listed in `Clip`, only
when every one of its paths resolves from the root. Otherwise it is left out of the document's clips without an error,
and naming it in `then` or `reduced` is an error.

**Tracks.** `.{ "path", .target, .{ blocks } }`, one per node and target. Paint targets are relative and never lay the
screen out again: `offset` (a pair of canvas pixels), `offset_x`, `offset_y`, `scale`, `scale_x`, `scale_y`, `squash` (height
times it, width divided by it; 1 is rest), `rotation` (degrees counterclockwise), `tint` (`#RRGGBB`, `#RRGGBBAA` or a
palette token, an RGBA multiply of the subtree) and `parent_axes` (steps only: `true` makes the scale and squash stretch
along the parent's axes while the node is turned, "Squash on the parent's axes" above). Property targets write the node's real value: `alpha` (0 to 255),
`visible` (steps only), `fill_amount` (needs a `fill`), `tile_offset` (a pair; needs a `tile`), `w` and `h` (the node's size
on that axis must be in pixels; these lay the screen out again). One node cannot have two tracks that write one value, such
as `scale` with `scale_x` or `offset` with `offset_y`.

**Blocks.** A block is a record with `at` (default 0) and `dur`, and exactly one of:

| Kind | Fields | Meaning |
|---|---|---|
| tween | `to`, `from?`, `ease?` or `curve?` | Sets the value. Without `dur` it is a step that jumps to `to` at `at` and takes no `from`, `ease` or `curve`. Without `from` it starts from the previous tween's `to`, or from the node's value when the clip starts if it is the first tween of its track. `ease` is any `gk_motion.Ease` name except `unset` and `custom_curve`; `curve` names an entry of `.curves`, evaluated with `gk_motion.Curve` |
| ring | `ring = .{ .amount, .hz, .decay }` | A kick that rings back to rest, added to the value: `amount * sin(tau * hz * t) * e^(-t / decay)`, with `t` and `decay` in seconds: the motion standard's ring, not `gk_motion`'s punch (which adds a linear fade) |
| shake | `shake = .{ .amount, .hz, .seed? }` | Random offsets up to `amount`, redrawn `hz` times a second and fading over the block, added to the value. Without `seed` the baker derives one from the clip, node path, target and block, so a shake is the same on every run and every seek |
| wobble | `wobble = .{ .amount, .hz, .fade? }` | A plain sine added to the value, with `fade = .in` or `.out` over the block (default `.none`) |

Oscillations need `dur`, and do not apply to `tint`, `visible` or `parent_axes`. Tweens on one track cannot overlap, and two cannot start
at the same time; oscillations may overlap anything. A tween may start exactly when the one before it ends. Times computed
by a script can miss that by a rounding error: round them to a few decimals in the same way, or start the next tween at
the previous one's `at + dur`. A step and a tween at one time also count as two tweens starting together: drop the step
and give the tween that `from`. Every oscillation is written in `hz` and fades in or out with `fade`, one way for each
thing.

**Before the first block.** From the clip's start to its first tween, a track holds where that tween starts: its `from`,
or the node's value when the clip started if the tween captures. This is how Godot's AnimationPlayer and Unity's
animation curves treat the time before the first key, so a track needs no step at 0 to hold a tween's start. A step is
different: it marks the moment a value changes, so before a first step the track holds its base (the node's value when
the clip started for a property, rest for a paint target). A track that must show another value before its first step,
such as a node hidden until it appears, keys that value with a step at 0. Oscillations add to the value only while
they run.

**Numbers.** `.ui.zon` is Zig's ZON, which refuses the integer literal `-0`. Write `0`, or `-0.0` when a negative zero is
meant (both mean zero). A generator that rounds should print floats with a decimal point.

**Uses.** `.{ .clip, .on, .at?, .stagger? }` plays another clip of the document on one node, or on a list of nodes, row `i`
starting `i * stagger` seconds after `at`. The bake expands uses into plain tracks, so the player never sees them. Uses
nest at most four deep, a clip cannot reach itself through them, and a used clip must fit in the user's length.

A use can also name a clip of another document as `"Doc/clip"`, such as `"GkMotion/pop_in"` (`docs/ui-motion-standard.md`
"Clip library"). The baker copies that clip's tracks onto the `on` node, so the form needs no new binary format. The library
document's marks and curves resolve in the library document. A library clip may use clips of its own document, but not of a
third one, and it must have no keys: a use cannot carry an event, so a clip with keys is refused. `Doc` is a document of the
project, or a library GabKit ships (`GkMotion`). A project document with the same name wins, so a game forks a library by
adding a document with that name. A library is only read. It adds no screen, no clip and no name to the game's `Clip` enum.
A clip name cannot contain a `/`. A use drops `then` and cannot repeat a clip, so a clip with `then` or `.loop` cannot be used,
local or library: use both clips, or chain them in the clip that uses them. The four-deep limit counts the uses inside one document.
The nesting a `Doc/clip` use adds is bounded, because a library clip cannot use a clip of a third document, but it is not counted
in that limit.

**Keys.** `.{ .at, .event, .burst?, .sound?, .haptic? }` reports an event from the document's `.events` list when the playhead passes it. `burst`
names a node with `.particles` whose `.play` is `false`, and the key bursts it. `sound` and `haptic` are ids that the key
plays as a cue ("Cue keys" below).

**Bake.** The baker resolves marks to seconds, expands uses and staggers, turns node paths into node indices of the
document's instance (the indices the generated bindings use), merges every block of one node and target into one track,
sorts tracks by node then target, blocks by start and keys by time, and resolves the `from` of each tween (or marks the
first one to capture the value at play). Every rule above fails the bake with a message that names the clip, track and
block. The records are flat, with no names or pointers, and a block keeps only the fields its kind uses ([ui-bin.md](formats/ui-bin.md) v13); a document's
clip and event names are kept beside them for the bindings and hot reload. An extending component does not inherit its
base's clips.

**Bindings.** A document with clips gets `pub const Clip = enum(u32) { ... }`, and one with events gets
`pub const Event = enum(u32) { ... }`, in authoring order. `Clip` lists only the clips that play on their own. Both are part of the bindings' structure hash.
A component with clips also gets `Nodes.play(clip, options)`, which plays the clip on that instance or item.

### Playing clips

```zig
const h = try screen.play(ui_hud.Clip.open, .{});      // the screen's own clip
_ = screen.step(dt);                                     // every frame: transitions and clips (engine.ui does it, below)
while (screen.pollClipEvent()) |ev| switch (ev.kind) {
    .key => if (ev.event == @intFromEnum(ui_hud.Event.land)) audio.play(.thud),
    .ended => {},
};
try card.play(ui_card.Clip.pop, .{});                    // a component's clip on one instance or item
try screen.seek(h, 0.5, .{});                            // scrub; keys are reported only with .events = true
_ = screen.stop(h, true);                                // stop and put back the authored values
```

**Who steps a screen.** Something must call `Screen.step` once per frame, or nothing that moves with time moves, a looping clip included. Under the engine, `engine.ui` steps every screen attached to it by the frame time, before the game's `frame`, which then reads the clip events and cues; attach a screen with `.step = false` when the game steps it itself, never both (docs/engine.md, `engine.ui`). A game on the plain host, and a screen not attached to the plugin, steps it itself.

`Screen.play(clip, options)` takes a generated `Clip` (or its integer id) and returns a `clip.Handle`; `playNamed` takes the
name, for tools without bindings. `Options` sets `start_at` (seconds), `speed` (negative plays backwards), `loops` (null
keeps the clip's own; 0 repeats for ever) and `on`, the root node of a component instance or runtime item whose
document's clip to play. A handle then takes `pause`, `unpause` (`resume` is a Zig keyword), `seek`, `setSpeed`, `reverse`,
`skip` (jump to the end, reporting the keys in between marked `skipped`), `stop(restore)`, `clipTime`, `clipStatus` and
`clipLength(h, span)`: one pass (`.pass`) of the clip the handle plays now, or until its `then` chain ends (`.chain`,
infinity when the chain loops or comes back to a clip). `clipLengthNamed(name, on, span)` gives a clip's authored length
before it plays. A stale handle returns `error.InvalidHandle` (null or false for the queries and `stop`). A handle stays
valid until the game stops the clip or plays it again, or the clip ends by playing with nothing left to hold (another
writer took every value it keys), or a full table gives the slot of a clip that ended to a new one
(`clip.Handle`).

**Evaluation.** A clip's pose is a pure function of its time: stepping to a time and seeking to it write the same values,
and a shake draws from GabKit's `Rng` seeded by the block and the sample, so it repeats on every run and seek. Rings are
`amount * sin(tau * hz * t) * e^(-t / decay)` and wobbles a sine through `gk_dmath`; tweens use `gk_motion`'s easing and
curves. Clips run on the screen's own track table, not through `gk_motion.Motions`. Each track keeps a cursor on its
current block and on its first running oscillation, and each player a cursor on its keys in either direction, so a frame
walks no block or key lists; a track writes its node only when its value changed, and a track before its first block or
after its last one holds a constant value ("Before the first block" above), which it writes once and not again each frame. Paint targets compose into `PaintTransform` (scale and
squash together, about the clip's pivot) and never lay the screen out; property targets go through the same validated
write as `Screen.set`.

**Writers.** The writer that started last owns the values it keys: a clip takes them from a running state transition,
from motions bound to them (`bindMotion`) and from other clips; a later bind, transition, `setPaintTransform` or
`setPaintChannels` on those values takes them back from the clip. A clip that ends holds its end values (`.held`, no cost
per frame) until it is stopped or another writer takes them. `stop(h, true)` puts the authored screen back: property
targets get the value they had before the first writer that animated them started (a clip that takes a value from
another clip takes that clip's restore value too), paint targets get rest (no offset, scale 1, no rotation or tint).
`parent_axes` is a setting of the node, so it restores like a property: to what it was when the clip started.
A `then` chain counts as one clip: a value an earlier clip of the chain wrote and the next one does not key stays on
the player's restore list, so `stop(h, true)`, a restart (playing the same clip again) and a state switch restore it too.

**Events.** Keys and ends are queued like motion events and polled with `pollClipEvent` after `step`. A step that passes
several keys reports each once, in order (latest first when playing backwards), and loops report their keys on every
pass. `seek` reports nothing unless asked. A key's `burst` starts that particle node when playing reaches it:
`gk_ui_fx.Fx.step` plays the bursts the clips queued since the last step. A key reached by `skip`, `step(inf)` or a
seek starts no burst (its event's `burst` is null). The queue holds 32 events by default (`reserveClips`); while it is
full, new events are dropped, as `Motions` does.

**States.** A transition in `.transitions` may name a clip in place of `duration_ms`, `delay_ms` and `ease`
(`.shown = .{ .clip = "drop" }`; the bake refuses both at once, and a clip that is not one of the document's own). The state's
patches apply at once and the clip plays from there, except that a node the state hides stays visible until the clip
ends (as a timed transition holds it), unless the clip loops. Selecting another state of the same category applies the
new state's values, starts its clip if it names one, then stops the earlier clip with `restore`: the values the new
state or clip took stay theirs and the rest go back to the authored screen. `transitioning(root)` counts a state's clip
on `root` or below it while it runs its own length (not a looping clip its `then` starts), so a view navigator waits
for it. `TransitionStep.clips` says whether any clip still plays.

**Capacity.** A screen whose project has clips holds 16 players and 32 events, allocated with the screen;
`reserveClips(players, events)` grows them during setup. Nothing allocates after that: `play` past the limit returns
`error.CapacityExceeded` (a held clip's slot is reused first). Removing an item stops its clips.

**Hot reload.** A reload first stops every clip with its values restored, so no clip pose is carried as a written value.
Then it replays each clip of the screen root and of a static component instance by name on the new tree, on the node
with the same path, at the same time, speed and pause state and under the same handle, without events. A clip that had
moved on with `then` replays the chain up to it. Values other writers had taken from a clip stay theirs. A clip the edit
removed, or whose node is gone, and every clip on a runtime item (the game adds items again) is dropped, logged under
`ui_reload` and counted in `Report.dropped`. A handle of a clip that is not carried stays stale on the new screen.
Motions bound with `bindMotion` move to the node with the same path in the new tree, and only those whose node is gone
are cancelled.

**Reduced motion.** `Screen.setReducedMotion(true)` (the one switch that already stands text effects down; the engine's ui plugin sets it from
`host.accessibility`, which reads the system setting, `docs/host.md` "Reduced motion") also makes movement instant:

- **A clip with a `reduced` variant** plays the variant in its place when `play` is called. The variant is an ordinary clip: it
  moves what its tracks name, reports its own events (their `clip` is the variant's id, the event ids are the document's) and
  raises its cue keys. Author it as a calm version of the clip (a short fade, a still pose), with the same event keys, so a
  game that waits for `.done` needs no second path.
- **A clip without one** jumps to its end at once, with the clips of its `then` chain, and holds there. Its keys are reported as
  `skipped` and its `ended` event arrives. A skipped key raises no cue: a jump would otherwise fire every sound and haptic of
  the clip in one frame. A game that needs one sound for the outcome gives the clip a `reduced` variant with that key. The
  handle `play` returned stays valid: the jumped clip holds until the game stops it or plays it again, even when another
  writer takes its values (an ordinary clip that ended by playing is freed then), so `pause`, `seek` and `stop` work on it,
  and a `seek` to a time between its start and its end pauses it there.
- **A clip the game poses itself** (paused, then `seek` to the game's own clock, which already follows the player's motion
  setting) is played with `.ignore_reduced_motion = true`: it plays as authored, with no variant and no jump.
  `Screen.reducedMotion()` reads the switch.
- **State transitions** apply at once, and a state that plays a clip follows the two rules above (a node the state hides stays
  visible for the variant's length, and not at all after a jump). **Bound motions** (`bindMotion`, `tweenTo`) jump to their end at the
  next `applyMotions`; an endless one (a pulse, a sheen) is cancelled and its target goes back to the value it had when the
  motion was bound, so a looping band does not freeze halfway across a button. This holds for every bind target.
- A clip and a state read the switch when they start: a running one is not cut short, and a `then` chain started by a
  clip that was already playing is not changed. A bound motion is different: while the switch is on, every bound motion, new
  or already running, finishes at the next `applyMotions`. A looping clip without a variant jumps to its end too, so an ambient loop does not run under
  reduced motion; give it a variant when it should keep a calm loop.
- Nothing allocates. The jump goes through `skip`, so its events queue like any others (32 waiting by default,
  `reserveClips`), and a `then` cycle (A, then B, then A) ends at the clip where it came round instead of hopping for ever.
- The player of a variant is found by the clip that was asked for: `clipHandle("open")` returns it, a second `play` of `open`
  restarts it whichever way the switch has gone since, and two clips that share one variant keep one player each.

**Cue keys.** A key with a non-zero `sound` or `haptic` raises a cue when playing reaches it, from clip time, so a cue is as
deterministic as the clip. `Screen.takeClipCues()` returns the cues raised since its last call (`clip.Cue`, `sound` and
`haptic`, oldest first, 16 waiting like the burst queue; more are dropped and counted in `clips.cues_dropped`). A cue the game
does not take by the next `step` is dropped, so a cue never plays late.
`host.ui_cues.play(&screen, context, soundFn)` takes them each frame after `step`, plays each haptic id through
`host.haptics.play` and calls `soundFn(context, id)` for each sound id, where the game maps the id to its audio, as it does for a
`Feel`'s sound ids (the ids are the game's; the UI has no audio dependency). Only playing raises a cue: a seek, a `skip`, `step(inf)`
and a clip that reduced motion jumped to its end report their keys and raise none, as they start no particle burst. The ids
are baked in `.uib` v13, so a clip plays the same cue on every run. The cue queue is a separate one on purpose, where a
`Feel`'s cues are `Controls` events (`Event.cue`): clips belong to the `Screen`, which has no `Controls`, and a screen with
clips need not have controls at all. The same ids and the same "the game maps them" rule apply, so a game's sound table
serves both:

```zig
.keys = .{ .{ .at = "reveal", .event = "reveal", .sound = 12, .haptic = 3 } },
```

Measured with `zig build bench -- --clips` (ReleaseFast, i5-13600KF, 60 Hz steps, four tracks per clip: an eased offset, a
scale ring, an alpha tween and a rotation wobble; user-space instructions summed over the core and atom PMUs, GKIT-D94):

| Clips | ns per frame | Instructions per frame | Bytes per frame |
|---|---|---|---|
| 16 | 1,896 | 26,038 | 0 |
| 64 | 5,220 | 103,907 | 0 |
| 256 | 21,047 | 415,386 | 0 |

About 1,620 instructions per clip, 405 per track. An alpha write takes a short path (any byte is valid and it only
repaints); the other property targets go through the full validated write, which costs about 2,000 instructions each.

**Looking at a clip.** `ui-shot` poses a clip of the screen with no game running, and `gk-ctl` does it in a running game:

```sh
zig build shot -- FILE.uib Screen W H OUT.png FONTS --clip intro --at 0.4      # one frame at 0.4 s (--at is 0 without it)
zig build shot -- FILE.uib Screen W H OUT.png FONTS --clip intro --frames 8    # a contact sheet of 8 frames from 0 to the clip's end
gk-ctl ui clip list                      # the clips of every registered screen, with the time and state of those that play
gk-ctl ui clip seek intro 0.4            # poses the clip at 0.4 s and holds it paused; then gk-ctl shot out.png
gk-ctl ui clip play intro [--at S] [--speed X] [--on PATH]
```

`--clip NAME@SECONDS` is the older spelling of `--clip NAME --at SECONDS` and still works. A contact sheet is one PNG of up to 64
frames, evenly spaced with the first at the start and the last at the end, laid out about as wide as tall, each with its time in
seconds under it. A sheet more than 16384 pixels on a side is refused with a message. It writes the whole clip, so `--frames` does not take `--at`. Posing is a pure function of the time, so a sheet frame
shows the same pixels as playing to that time. `--on PATH` of `gk-ctl` is the root of a component instance or item, to use its
document's clips, and it must be such a root (another node is an error). After a `then` hand-off the player belongs to the next clip: `clip list`
shows that clip as playing and the first as idle (`clip.handleFor`), and `seek` of the first restarts it. The commands are in [host.md](host.md#gk-ctl) and [formats/agent-control.md](formats/agent-control.md), and a clip
becomes approved stills in the shot gate ([shot-gate.md](shot-gate.md#clips-as-stills)).

### View navigation

`ui_policy.navigation.ViewNavigator` emits host operations. `requestSwitch` rewinds history to a
matching entry or appends a new one. `requestPush` appends an entry even if that view is already deeper
in history. A push of the current view is ignored once idle. During animation, `current` tracks
the destination.

The default `busy` policy returns `Busy` (`pending` in the C ABI) for navigation requests while a
load, step or animation is pending. History commits at a successful `stepDone`. Opt in to `replace`
or `cancel` with `setInterruptPolicy` or `gk_view_nav_set_interrupt_policy`. Hosts must handle ops 8 and
9 before opting in. With either interruptible policy, history settles at animation completion.

Under `replace`, Back during a forward Back animation targets the next deeper history entry, or
coalesces if the target is already at the bottom. When that deeper entry shares the outgoing view
instance, the host restores its state with `go_back` and then plays `retarget` to return to that
instance. Back during a push or switch reverses toward the outgoing view. A switch or push to the
outgoing view also reverses. Under `cancel`, Back and other distinct interrupts reverse toward the
outgoing view and consume the request. The first animation has no outgoing view, so either policy
can replace its target and Back returns `NothingToGoBack`.

Repeats of a Back request coalesce while its destination loads or completes `go_back`. A repeated
switch or push to the active incoming view updates the eventual history kind. A push or a changed
kind takes the request's state. When Back targets an earlier entry that shares the outgoing instance,
a push to that instance keeps the current entry and updates its state. A repeated switch of the same kind updates the stored state when
`can_transition_to_self` is true. These updates leave the sampled animation running. A replacement
still loading can itself be replaced, and its former load completes as a preload. An outstanding
step returns `Busy` for distinct requests.

| Op | Host action |
|---|---|
| 0 `load` | Load or instantiate `id` and report `loaded(id, ok)`. |
| 1 `setup` | Run Setup on `id` with `state` and report `stepDone(ok)`. |
| 2 `go_back` | Restore the history entry on `id` with `state` and report `stepDone(ok)`. |
| 3 `refresh` | Refresh `id` in place with `state` and report `stepDone(ok)`. |
| 4 `hide` | Drive the outgoing view `id` toward hidden and deactivate it at the endpoint. |
| 5 `show` | Activate the incoming view `id` and drive it toward shown. |
| 6 `abort` | Undo the failed step and restore interactivity for the active view. Keep the discarded target hidden if it was inactive before the step. |
| 7 `release` | Destroy `id` and release its resource reference. |
| 8 `retarget` | Sample both tracks. Replace the previous incoming view with `id` at the sampled incoming progress, keeping the instance if its ID is unchanged. Drive the incoming view toward shown and the original outgoing view toward hidden from their respective samples, including after a reversal. If `id` equals the original outgoing view, drive that view toward shown and the original incoming view toward hidden from their own samples. |
| 9 `reverse` | Sample both tracks. Drive the original incoming view toward hidden and the original outgoing view `id` toward shown from their sampled progress. |

For interruptible navigation, compare `settledView` before and after navigation calls to deliver
one exit and one enter per settled view change. Pass each animation's `animation_id` to
`transitionDoneFor` at the endpoint. Hide and show share an ID. Retarget and reverse carry a new ID
and supersede the previous completion. C hosts can drain IDs using
`gk_view_nav_ops_with_ids`. If an animation reaches its endpoint while a replacement prepares,
retain both track endpoints until setup succeeds or fails. The navigator defers history settlement
in this case. Preload views and reserve history and operation buffers during warmup for
allocation-free input and animation.

## 7. Editor

A full visual editor: a desktop app on Linux first. **Stack (decided; owner decision 2026-11-22): the editor is built
on GabKit UI itself.** Its panels are `.ui.zon` documents, and the runtime draws both the editor and the canvas, so
the editor renders exactly what the game renders and proves the toolkit. The widgets it needs are the controls
milestones U4c (foundation), U4d (game widgets) and U4e (editor widgets). Alternatives considered: a native Zig app
using Dear ImGui (docking branch, through cimgui) for the editor's own panels with the runtime drawing the canvas
(ImGui supplies trees, property grids, docking and text fields, but keeps a second UI stack; it stays as the shell
of the `host/tools/imgui` tools), or a web editor around a WASM runtime (a second language and a second graphics
backend).

Features, in the order they ship:
1. **Viewer (done, U5b):** open a file or project, show any screen or component at several canvas sizes and zooms,
   reload when files change, outline nodes, show a node's box and values.
2. **Inspector (done, U5c):** select on the canvas or in the tree; edit properties in a panel; drag to move and
   resize; undo and redo. **Write on commit** (owner decision 2026-11-22): there is no unsaved buffer and no Ctrl+S.
   A committed edit (Enter or focus leaving a field, a released drag) is written to the `.ui.zon` at once and undo
   (200 steps) is the safety net. `ui/src/zon_edit.zig` patches the source in place, keeping comments and field
   order where the node did not change, and re-parses the result before it is written atomically; then hot reload
   rebakes. An edit the bake rejects is written back to the previous text. A file changed outside the editor is
   never overwritten: its undo history is dropped and later edits apply on top of the outside text. Properties that
   the active state patches on the node, and offsets coupled to a state-patched axis, are refused for a base edit; item 4
   records them into the state instead.
3. **Structure (done, U6a):** add (container, sprite, text, component instance), duplicate, delete, move (up, down, drag
   into, before or after in the tree) and rename, from the Edit menu, the hierarchy's context menu, Ctrl+D, Delete and
   F2; instances show their overrides in the inspector with set and reset. Each operation is one undo step with a
   label and goes through the same write path as property edits (`zon_edit` re-parses, the bake rejection is written
   back, an outside change is never overwritten). A delete, rename or reparent of a node that the document's own
   `.states` or `.exposes` address by path is refused, not rewritten (cross-document references are left to the bake).
   A node marked `.generated = true` (source-only marker, inherited by its subtree; a generator sets
   it) is read-only: the editor and `zon_edit` refuse every edit and point to the spec. A node that merely holds one
   cannot be deleted, duplicated, renamed or re-parented, but can be reordered among its siblings. File > New document creates
   `NewScreenN.ui.zon`.
4. **States (done, U6b):** the right dock has a States tab beside the Inspector. It lists the open document's own
   categories (plus the uncategorized group, `none` in the source), their states and each state's patches; add, rename,
   duplicate and delete a category or state, delete one patch, and set the transition (`duration_ms`, `delay_ms`, `ease`)
   of a category (its default) or of a state, with reset to remove it. Names are generated (`state`, `state2`) and
   changed with Rename or F2. `zon_edit` carries the operations (`addCategory` ... `setStateTransition`) and each is one
   labelled undo step through `commitChange`, so the write path is unchanged.
   - *Preview:* a click on a state row selects it through the runtime's own `setState`; the canvas and inspector show it.
     The selection is editor-only (never written; a hot reload carries it); the `(default)` row clears it (the document
     is opened again, because the runtime cannot select the authored default).
   - *Recording:* with a state previewed and the panel's switch on (the default), an inspector edit, a drag or a
     resize writes or updates that state's patch (`setPatch`, `removePatch` for Reset) instead of the base; the newest
     previewed state is the target, named in the panel, the status bar and (when it changes) the console, and undo labels
     end in ` in cat.state` (a state of the uncategorized group is just its name). An undo, redo or reload that removes
     the recorded state keeps its entry marked gone: recorded edits and drags are refused with a message until another
     state is picked, and a redo that restores the state revives the preview. Renaming a previewed state keeps its place
     among the previewed ones. A drag also respects the other categories: an active state of a category other than the
     recorded one that patches the grabbed axis refuses it. Reset while recording removes only the state's patch and says
     so on a property it does not patch. While a scrub is active (also a paused Play) the
     inspector is read-only and says "Stop the scrub to edit", because a number field scrubs from the value its row held at the
     press, which would be the parked pose; a stale write is refused. A press on the canvas ends the scrub first, so the handle
     or body hit is judged on the final rectangle, and Stop makes the rows editable. An edit never starts from an in-between pose.
     A drag also skips only the recorded document's own category of that name, not a nested component's.
     The inspector marks patched properties and Reset removes the patch. With the switch off, base edits behave as before
     and a property the previewed or active state patches is still refused with a message naming the state.
   - *Scrub:* a slider from the category's previously previewed state (else the authored default) to the previewed one,
     t = 0 to 1 over delay plus duration with the authored ease, driven by the runtime's own transition at that time
     (`Screen.seekTransitions`); Play and Stop. The pose stays after release; Stop, a new pick or a reload end the
     session on the end state. Scrubbing and playing allocate nothing on a warm frame.
   - *Refused:* a rename or delete of a category or state that a `.state` selection, override or exposure of the same
     document names (`Referenced`; references in other documents are left to the bake and its write-back), a generated
     target, and a state or category that comes from a component rather than the document's own `.states`.
5. **Assets (done, U6c):** pickers for the project's assets; every pick is a normal edit (`commitChange`, one labelled
   undo step, recorded into a previewed state, refused on a generated node).
   - *Pick button* (`Prop.pick`, event `pick_request`) on a texture, a tint and a text row opens one popup with a list, a
     search field and a preview (`EdAssetPop.ui.zon`). Arrow keys, Page Up and Down move the highlight and a hover preview
     touches only the popup; **Enter or a click writes, Escape writes nothing**.
   - *Texture:* every `.png` under the project (depth 5), listed by project-relative path with its size; the thumbnail shows
     it. The value is written relative to the document's `.asset_root` (`zon_edit.assetRoot`). A nine-slice adds a Border field
     whose Enter writes `border` (the format has one shared border), and four slice lines over the thumbnail follow the field.
   - *Palette tint:* the project palette (`palette.json`, or `--palette`; a reload, New and a style reopen look for `palette.json` again unless `--palette` was given) as a list with swatches; the written value is the
     palette NAME (`.tint = "sky"`), never its hex, and the row shows the name beside the swatch (the baked model only has the
     colour, so the editor reads the authored text with `zon_edit.authoredString`). Hex stays possible: a click on the swatch
     edits it. A list replaces the full HSV picker for palette picks (the grid still has no colour picker).
   - *Text style:* a dropdown of the font map's families (`fonts.zon`, or `--font-map`); a style the map lacks shows as
     `Style (unknown)`. Without a font map the documents' own styles are listed. The editor registers every listed style
     in its text engine (16 px) so a pick bakes.
   - *Localization:* a searchable list of the loc catalog's keys with their source text; Pick on a literal text row turns it
     into a key (`.str = .{ .key = ... }`). A key the catalog lacks shows as `Key (missing)` and is said once in the console.
     The catalog comes from `--loc DIR`, else `<project>/loc/`: a loc-bake source directory (`languages.json` + CSV) is baked
     in process with the pseudo and length locales, a directory of `.gkloc` blobs is loaded as is. The canvas shows localized
     text through `ui.LocBridge` (an empty rich-tag name table; `HotReload` keeps the localizer across a reload).
   - *Language preview:* View > Language lists the source, each translation, `pseudo` (accents, +35%), `length` (+35% only)
     and "Keys (no catalog)" (the menu holds 32 items: with more locales the translations past the room are left out and the console
     says so, while `pseudo`, `length` and Keys stay listed; a real locale named `pseudo` or `length` is kept and its preview skipped, with a
     console note). It switches the bridge, is editor-only, is never written and resets to the source when the
     project reopens. Outlining overflowing text is deferred (the editor sets no text arguments).
   - *Checks:* `zig build ui-editor -- --check` has an assets suite on `host/tools/ui-editor-testdata/assets` (byte-exact
     writes with undo and redo, search and hover not written, refusals, recording, the language switch, 0 bytes on a warm
     frame with the picker and pseudo on) and builds a screen from File > New with every value from a picker, compared
     with `ui-editor-testdata/assets-expected/NewScreen.ui.zon`.

6. **Timeline (done, M7):** the bottom panel has a Timeline tab beside the Console. It shows one clip of the open
   document (a dropdown picks it): a toolbar (Play and Pause, back to the start, Loop, Speed, Rec, Split, Copy, Paste,
   Delete, the time), the track names, a time ruler with the clip's marks as flags, one row of bars per track, one grouped
   bar per `uses` entry, a row of event keys, and a grid with the selected block's fields. The rows come from the source
   (`ui-editor-timeline.zig` parses the file), so a block shows at its `.at` resolved through the marks. A material
   parameter is a row of its own, named `material.NAME` as the file spells it, and copies and pastes onto that parameter's
   track. A use of a library clip (`GkMotion/pop_in`) shows the library clip's length; only the document's own clips open. The ruler, track list and rows are the
   `gk_ui_controls.timeline` controls (`TimeRuler`, `TrackList`, `KeyRows`): rectangles drawn with `setRects`, no node per
   bar, the playhead its own node.
   - *Preview:* while the tab shows, the clip plays paused on the document's screen at the playhead (`playNamed`, `pause`,
     `seek` with events off); the document is never stepped. A press or drag on the ruler scrubs, Space plays and pauses,
     Home and End jump. Loop and Speed (0.1x to 2x) are editor-only preview settings, never written. Leaving the tab stops
     the clip with its values restored. Playing allocates nothing on a warm frame.
   - *Editing:* drag a bar to move it, its edges to trim it (a trim changes only the grabbed bar; steps and keys only move).
     A drag snaps to the playhead, the marks, the clip's ends and the edges of the bars not being moved, within 8 pixels,
     and shows the snap as a line; Alt drags free. Shift-click adds or removes a bar, a drag on empty rows draws a box,
     a click on a track name selects its row. A move takes the selection; a block on a mark keeps the mark and only its
     offset changes, and a move leaves `.dur` as written. Dragging a mark's flag moves the mark, and with it everything
     written on it. Ctrl+K (Split) cuts the selected tweens, or every tween under the playhead, into two halves that keep
     the ease and meet on the value there (the cut is rounded to the millisecond once, so the halves never overlap; a block
     on a named `.curve` is not cut);
     Ctrl+C and Ctrl+V copy blocks and paste them at the playhead on their own node and target (a track is added when the
     clip has none); Delete removes blocks, uses and keys, and a track left empty goes. The grid edits At, Dur, From, To
     and an oscillation's fields; Ease opens a picker that draws every ease as a small curve, and the selected tween's
     curve shows in the dock's corner. With nothing selected the grid edits the clip's Length and Loop. A click on a use's
     bar (or Open in its grid) opens the clip it plays. A press on the ruler, names or rows cancels a value editor open in
     the grid.
   - *Record:* with Rec on, an inspector edit or a canvas drag of a property a clip can drive keys the shown clip at the
     playhead instead of changing the node: a tween that starts there takes it as `from`, one that ends there (or a step
     there) as `to`, a tween the playhead is inside is cut there with the first half ending on it, and otherwise a new
     tween runs from the end of the previous one (a step when that is no time); a node with no track for it gets one.
     X, Y and rotation are keyed as the change from the authored value added to what the clip shows (an `.offset` track
     takes both axes); alpha, fill amount, tile offset (a pair), w and h are keyed as typed. Visible never blends (the
     runtime shows a flag as on while its value is not zero), so it is always a step at the playhead: a step or block
     that starts there becomes it, a tween the playhead is inside ends there. Tint and reset are refused, and a refused
     or failed key still ends the edit's preview.
   - *Driven rows:* while the tab shows, the inspector marks a row a track of the clip drives with a gold bar at its left
     edge (`Prop.driven`, the row's `row_driven` state), apart from an instance's override mark. With Rec off the rows
     show and edit the authored values (the clip lets go of the node while they are read), so an edit or a reset changes
     the source as it would without the clip; with Rec on they show the pose at the playhead, which an edit keys.
   - Every edit is one labelled undo step through `commitChange` (`zon_edit` clip operations: `setClipTime`,
     `setClipBlockField`, `replaceClipBlock`, `insertClipBlock`, `addClipTrack`, `removeClipItem`, `setClipMark`,
     `setClipField`), times are written to the millisecond, and an edit the bake rejects (two tweens overlapping, a block
     past the end) is written back and explained.
   - *States:* a transition that names a clip plays it: the States tab's scrub spans the clip's length and seeks it
     (`Screen.stateClip`), and a previewed state shows the clip's end.
   - *Prior art:* kept from Premiere and After Effects the bars on a ruler, trims on the edges, snapping with a visible
     line and split at the playhead; from Unity's Timeline the red record switch that turns edits into keys and marks the
     fields it drives; from Godot's AnimationPlayer the ease per key; from Rive the playhead that drives the live canvas.
     Changed: blocks, not keyframe diamonds (a clip is made of blocks); no curve editor (eases are picked from the named
     curves); no ripple edits; loop and speed are preview settings, not clip data; snapping is on unless Alt is held.
   - *Checks:* `--check` has a timeline suite on `host/tools/ui-editor-testdata/timeline` (a chest that drops, lands and
     opens): moves, snap, trim, mark moves, split, copy and paste, delete, box and Shift selection, undo and redo, recorded
     keys checked in the written source (a flag, a tile offset), a driven row, a clip of material parameters (their rows,
     a paste, a split at a sub-millisecond time, a curve block left whole), a press in the rows while a grid field is
     open, the States scrub playing a clip, and 0 bytes per frame while playing.
     `--shot FILE.png --shot-timeline` renders the dock.

Run it with `cd host && zig build ui-editor -- [PROJECT_DIR | FILE.ui.zon]`; options and agent commands are in
[host.md, UI editor](host.md#ui-editor).

**Specs and editor both edit the files.** A node that a spec generates is marked `generated`; the editor shows it
read-only and points to the spec. Hand-made screens are edited freely. That keeps regeneration from wiping visual
edits.

## 8. Verification

- **Twin check:** incremental against full layout and emission under random writes. `zig build test` runs the
  fixture check. `ui-bench <file.uib> <element> <W> <H> <font project dir> --verify <steps> [seed ...]`
  runs it on imported projects.
- **Golden renders** from our own raylib backend, tolerance 0 on one GL driver, for every
  screen and gallery.
- **Layout unit tests** per size mode and container, including right-to-left mirroring.
- **Text:** shaped output compared with HarfBuzz's own `hb-shape` on a corpus per script; line breaks compared with
  the Unicode test files; one visual review per language by eye.
- **Renders:** `ui-shot <file.uib> <element> <W> <H> <out.png> <font project dir>` renders with the optional raylib
  backend (`-Drenderer=true`). Pass `--filter point` or `linear` to match a reference's texture filter.
  `--rects OUT.json` also writes every named, visible node's path and rectangle in shot pixels
  (`{"size": [w, h], "scale": s, "nodes": {"Rows/Title": [x, y, w, h]}}`; the path is what `Tree.find` takes, the root, unnamed nodes, hidden
  nodes, and everything under an unnamed or hidden node are left out). The agent skill `.agents/skills/mockup-to-gk-ui` compares it with a design board's rectangles.
- **Performance:** the frame budget measured on the Redmi (720 x 1600, Mali-G57).

## 9. Migration

1. **resss02: done (U4b).** `gumkit` writes ZON instead of `.gucx`; the Kit galleries, Forge and Shop are baked with
   `ui-bake --verify` and rendered with `ui-shot`, then checked against their mockup boards. resss02's Gum project
   and .NET tooling are removed.
2. **snkrx: done (2026-11-19).** `Snapback.gumx` was imported once (45 screens, 249 components); its `.ui.zon` files
   are now the source, baked with `addUiBake`. The importer, the Gum runtime and GabKit.Mono were then removed
   (GKIT-D142). Font names the importer wrote (`gum:...`) still resolve (`ui/src/gum_style.zig`).

## 10. Milestones

| | Scope | Done when |
|---|---|---|
| U1 | Format, bake (and, until GKIT-D142, the importer) | resss02's Kit and snkrx's Home round-trip Gum → ZON → `.uib`; the bake validates every field |
| U2 | Layout and runtime | Imported Forge, Shop and snkrx Home render, with measured differences reviewed; twin check passes; per-change cost at or below the (since removed) Gum runtime's |
| U3 | Text, Latin and CJK | English, Vietnamese and Japanese strings shaped, wrapped and drawn from the atlas in raylib; pre-warming; zero allocations per frame once warm |
| U3b | Rich text | The §5 tag set parsed at bake and localization import with errors; icons and links in the draw list and hit test; translated strings validated against their source; zero allocations per frame once warm |
| U4a | Zig host API, states, hit testing, runtime item factory, rect and size read-back, paint-only scrolling and transforms, shaped text and baked font catalogs, generated typed Zig bindings | Zig hosts can drive imported screens with real text, typed access and runtime items. snkrx’s Name input follows in U4b |
| U4b | Paint rotation (P9 done), state transitions (done), text input and soft keyboard, resss02's gumkit emits ZON (done) | snkrx's Name popup moves; resss02's Gum project and .NET tooling are removed (done: resss02 gumkit writes ZON only) |
| U4c | Controls foundation: `gk_ui_controls.Controls` (button, toggle, check box, radio, tabs, scroll view, draggable, text input focus), hover, wheel and cursor shapes in the host, keyboard focus | The gum controls and their tests run on `Screen`; `zig build controls-demo -- --check` and `--shot` pass in `host/` |
| U4d | Game widgets: slider and number field, a long recycled list (fixed and dynamic row heights), a popup layer with dropdown and tooltip, text input scroll-to-caret and multi-line (done: widget tests in `widgets_test.zig`, gallery tabs two and three and the long field and notes box, `--check`) | Each widget has tests, a gallery entry and a headless check |
| U4e | Editor widgets: tree view and property grid (done: `tree.zig`, `props.zig`, `tree_test.zig`, `props_test.zig`, `zig build editor-widgets-demo`), colour picker, menu bar and context menus, splitter panels, an editor skin (done: menus, splitters, colour picker, the skin and `zig build editkit-demo` with `--check` and `--shot`) | The editor's panels are `.ui.zon` built from them |
| U5 | Editor: viewer and inspector (done: U5a `zon_edit` in-place patcher, U5b viewer, U5c inspector with write on commit; `zig build ui-editor -- --check`) | Open, preview, select, edit, drag, undo, save back |
| U6 | Editor: structure (done, U6a), states (done, U6b), assets (done, U6c) | A new screen built only in the editor (`--check` builds one from File > New with pickers and compares the file) |
| U7 | Text: right-to-left and complex scripts | Arabic and Hebrew with mirrored layouts, Thai and Devanagari, against the corpora |
| U8 | Soft masks (done): sprite and nine-slice masks over any subtree, nesting of 2, invert, moving masks, no off-screen pass | `zig build mask-demo -- --check` and the mask tests in `ui/` and `host/`; no-mask frames byte-identical |
| X2 | Text effects (done): the `<fx=>` hook with a game-owned registry, `wave`, `shake`, `typewriter`, `scramble` and `rainbow` built in on the same hook, reduced motion, per-text start time | `cd host && zig build text-fx-demo -- --check`, the tests in `ui/`; frames without effect text byte-identical |
| U12 | Global tooltip (done): one session with nested cards, a relation resolver, mouse, focus, touch and long-press triggers, placement with mirror-once | `zig build tooltip-demo -- --check`, the session tests in `ui_policy` and `tooltips_test.zig`; controls frames and `button-demo --check` unchanged |

U3 and U5 can run alongside U2 once the format (U1) is fixed. U4a, U4b and U3b run in parallel after U2 and U3. U5 and
U6 depend on U4c to U4e, because the editor is built on GabKit UI.
The SDL3 host and SDL GPU drawer are a separate GabKit milestone beside U4 (resss02 technical doc, T18).

## 11. Open questions

- **Host renderers:** decided 2026-11-19: new games draw through SDL's GPU API only (architecture.md §2); raylib
  stays for tools and tests. The draw list and atlas uploads stay API-neutral, so only the backend module changes.
