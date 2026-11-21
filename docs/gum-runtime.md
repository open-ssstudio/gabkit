# Gum runtime for Zig hosts

Status: built in `gum/`. It renders every resss02 screen it was tested on (Forge, Shop, 13 kit galleries)
pixel-identical to Gum's own renderer. resss02's Gum project was removed in U4b (its gumkit writes ZON only), so those
screens and `gum/tests/ref` can be reproduced only from resss02's git history (`gum/tests/README.md`); snkrx's
`Snapback.gumx` is the remaining Gum project. A Zig host calls it directly. A MonoGame host calls it through the C ABI
and draws the list with GabKit.Mono's `SpriteBatch` executor ([architecture.md](architecture.md) §3), in place of
Gum.MonoGame; the Gum editor and its files stay the authoring tool either way.

snkrx (2026-11-19): 44 of its 45 screens bake, lay out and emit; `Unit` needs rotation. Its Home renders
pixel-identical to Gum through both the raylib backend and GabKit.Mono, and through GabKit.Mono also at zoom 2 and 3 with
oversampled text (at 8/3 text is oversampled from the nearest baked page, which Gum cannot match, see "Font pages"). `gum/scripts/snkrx-bake.sh` and `snkrx-proof.sh` reproduce it from a
copy of the project, never from snkrx's checkout.

UI is presentation, so it belongs to the host, not to GabKit's core. This runtime covers a host written in Zig on
raylib that wants to keep using Gum projects.

## Why a port is needed

Gum ships a raylib runtime ([Gum.raylib](https://www.nuget.org/packages/Gum.raylib),
[docs](https://docs.flatredball.com/gum/code/raylib-raylib-cs)), but it is C# on raylib-cs. A Zig host cannot use
it, and the Gum Forms controls (Button, ScrollViewer, TextBox, …) are C# behaviour code too.

## Shape: keep the editor and the files, replace the runtime

snkrx's Zig game authors in GabKit UI ZON since 2026-11-19; `.gumx/.gucx/.gusx` remain only for its C# parity build. resss02's kit generator wrote them until U4b and now writes GabKit UI ZON.
Only loading and drawing move to Zig.

| Part | Where | What |
|---|---|---|
| Baker | `src/bake.zig`, `src/project.zig`, `src/xml.zig`, CLI `gum-bake` | Reads the project at build time and writes one binary (`src/data.zig`, format v1): elements, states and categories, exposed variables, behaviours, texture and font tables. Fails on any variable the runtime cannot reproduce; drops newer standard variables left at their default (`ColorOperation`, `ShaderParameters`, `SourceShaderFile`); skips, with a warning, variables naming an instance that no longer exists, as Gum ignores them |
| Tree | `src/tree.zig` | Instantiates a screen or component, applies states and exposed variables in Gum's order |
| Layout | `src/layout.zig`, `src/font.zig` | Port of `GraphicalUiElement` layout and BMFont text measurement and wrapping |
| Draw list | `src/emit.zig`, contract `src/draw.zig` | Quads, nine-slices, scissor push/pop; text is glyph quads. `emit.Cache` keeps the list and rewrites only the nodes a change touched |
| Input | `src/hit.zig`, `src/controls/` | Hit-testing and controls, driven by host pointer events |
| raylib backend | `render/` (module `gk_gum_raylib`), CLIs `gum-shot`, `gum-diff` | Executes a draw list; offscreen render and readback |

The game never parses XML. `gum-bake <project.gumx> out.bin --root Kit/ --root Forge` limits the bake to named
elements (a trailing `/` is a prefix); `--dump-layout` and `--dump-draw` print what the runtime computed.

## Scope: the subset resss02's kit uses

Measured on resss02's generated kit, gallery, Forge and Shop screens (2026-11-18):

- **Element types:** Container, Text, NineSlice, Sprite, and components nested from them.
- **Size and position units:** absolute, percentage of parent, relative to parent, relative to children, ratio,
  keep image aspect, percent of the other dimension; position from left, top, right, bottom or centre; origins and
  min/max clamps.
- **Stacking:** top-to-bottom and left-to-right, with `StackSpacing`, alignment, and ratio splitting after fixed
  siblings.
- **States:** categories and states overlay in Gum's order; exposed variables forward to the instance they expose;
  `IsEnabled` applies a behaviour's Enabled/Disabled state.
- **Inheritance:** a component derived from another gets the base's instances first, then its own, whether or not
  the file lists them again with `DefinedByBase`.
- **Text:** font file, size, bold/italic, outline, line-height multiplier, alignment, wrapping, pixel snapping.
  Kerning is ignored, as Gum ignores it.
- **Other:** custom texture coordinates, `ClipsChildren`, alpha, visibility.

`Wrap` on a Text or Container is ignored (in Gum it is the sprite texture-address wrap); on a Sprite it is rejected.

The baker rejects everything else until a screen needs it: rotation, flips, wrapped stacks and auto grids,
rectangles and other shapes, text-overflow modes, tiled nine-slice centres, render targets, blend modes. Because
`Controls/ColorPickerStandard` uses a Rectangle, a bake must name its roots instead of taking the whole project.

## Renderer

| Gum | raylib backend |
|---|---|
| Sprite (with texture coordinates) | One quad submitted with MonoGame's arithmetic: sides rounded half away from zero, UVs as `x * (1 / texWidth)` |
| NineSlice | Nine sprite pieces, each snapped like a sprite; small destinations shrink corner and source border together. raylib's `DrawTextureNPatch` is not used: it draws corners at source size |
| Text | Glyph quads from the BMFont `.fnt` pages Gum already bakes (`ui/FontCache`) |
| ClipsChildren | Scissor stack, intersected and restored on pop |
| Red/Green/Blue/Alpha, Visible | Tint colour (non-premultiplied blend, as Gum), draw skipped |

Textures use point filtering, as the project's `TextureFilter` says. Offscreen targets use MonoGame's orientation
(image row 0 at GL y = 0), which decides tied texel picks when a sprite is minified.

## Change tracking

The renderer contract has no retained state, so a host that draws every frame would lay out and emit every frame.
The runtime instead redoes only what a change can affect, the way uGUI and UI Toolkit do: dirty nodes, a re-layout of
the smallest subtree that contains the effect, and draw commands rewritten in place.

- **Revision:** `Tree.rev` changes when `set`, `setState` or `setEnabled` changes a value, on a re-parent, and on
  `Tree.touch()`, which a host calls after writing `Node.p` directly. Writing an unchanged value keeps the revision,
  so a host may set the same values every frame. A revision is a process-wide tree id (32-bit, because armeabi-v7a
  has no 64-bit atomics) above a per-tree counter, so no two trees share one.
- **Host strings:** a written string is copied, so the caller's buffer is read during the call only. Text reuses a
  per-node buffer while it fits, so a label that changes every frame does not grow memory.
- **Dirty nodes:** each setter classifies its write. A tint (`Red`/`Green`/`Blue`/`Alpha`) queues the node for
  re-emission only; `Text` does the same unless the node sizes itself to its text (`RelativeToChildren` on an axis);
  `HasEvents`, `ExposeChildrenEvents` and the `IsEnabled` flag change only the revision (the Enabled and Disabled
  states a control applies are ordinary writes); zoom and text scale re-emit everything
  without a layout; `Visible` and `ClipsChildren` re-lay out the node and re-emit everything (the command count
  changes); anything else re-lays out the node. A re-parent, `Tree.touch()`, more than 256 dirty nodes or a canvas
  resize falls back to a full layout and emission.
- **Partial layout:** `layout.ensure(t, w, h)` (and `controls.Ui`) re-lays out, for each dirty node, the subtree of
  the parent of its highest ancestor sized by its children (`RelativeToChildren`, `RelativeToMax`). That parent's size
  cannot depend on the change, and laying out its children again covers what a change moves inside it: stack positions
  of later siblings, ratio sizes, visibility. Its children are laid out with the same calls as in a full layout
  (`layoutChildren`), so the results are the same floats. A chain that reaches the root lays out the whole tree.
  `layout.layout` always lays out everything.
- **Fixed point:** like Gum's, the layout reads some sizes before the pass computes them (children measured against
  their parent's previous size, ratio siblings, a size kept in aspect to the other axis), so one pass is not always a
  fixed point: a second could change it, and a partial layout would leave the rest of the tree where a full one no
  longer puts it. Every pass (full, or per re-laid-out subtree) is therefore followed by a probe pass whose result is
  compared and discarded. While a probe differs (`Tree.layout_settled` false), every change lays out in full, which is
  the behaviour before partial layouts. The kept result is always the first pass, so renders do not change. The probe
  doubles the cost of a layout; snkrx Home, Story and resss02 Shop and Forge settle.
- **Errors:** a partial layout that fails (a missing font, out of memory) makes the next one full.
- **Text measurement cache:** every text node keeps its decoded string, resolved font and the wrap results for its last
  three wrap widths (`src/text_cache.zig`), keyed on the text bytes by value (a same-length write is seen) and the
  font properties. Layout and emission measure a text up to three ways; Gum's wrap ran each time before.
- **Draw list patching:** `emit.Cache.get(t)` returns the stored list while the layout key (revision and canvas size)
  is unchanged (0.03–0.08 µs). After setter changes it re-emits only the queued nodes, plus the nodes a partial layout
  moved and their descendants, and writes each node's own commands (`Node.cmd_begin..cmd_self_end`, and its scissor
  push) over the old ones, when the node still produces as many and uses no texture the list lacks. Positions are
  summed root-down as in a full emission, so glyphs snap identically at fractional zoom. Otherwise it emits the whole
  list. `Frame.patched` gives the range that changed, and the ABI rewrites only that part of its `gk_gum_cmd` buffer.
  A cache patches only a list it emitted itself for the same tree (`Tree.emit_epoch`). `changed == false` tells the
  host the UI looks the same as last frame. One cache can follow a host that switches trees. A patched list keeps the
  texture table of its last full emission, so its ids can differ from a fresh emission's while naming the same paths;
  after a `get` that fails, the previous list is no longer valid.
- **Precondition:** the tree must be laid out after its last change (`Tree.isLaidOut()`); debug builds assert it.

Cost of one text write per frame (set, layout, emit) in the Zig core, ReleaseFast on desktop, `gum-bench`
(`zig build bench -- <bin> <ELEMENT> <W> <H> <TEXT VAR>`). Full layout includes the probe pass:

| Screen, text | Before | Same-length text | Text length varies | Full layout | Full emission |
|---|---:|---:|---:|---:|---:|
| snkrx Home 270 x 480, `Profile.LevelText` | 25 µs | 0.6 µs | 9 µs | 9 µs | 9 µs |
| resss02 Shop 1080 x 2160, `Title.Text` | 240 µs | 27 µs | 41 µs | 26 µs | 14 µs |

Home's label sits in a fixed-size panel: a same-length write re-lays out that panel and patches the list. Shop's root
is sized by its children, so a title write lays out the whole tree, then patches; a varying length changes the
glyph count and emits it all.

Through GabKit.Mono (C#, ReleaseSafe native library, SpriteBatch included), Home costs 63 µs (median) on a frame with a text
change and 61 µs on an unchanged one, against Gum.MonoGame's 173 and 168 µs, with 0 managed bytes allocated per frame
(`scripts/mono-conformance.sh --bench`).

The renderer still submits every quad each frame. Keeping the vertices on the GPU between frames (UI Toolkit's
approach) is a renderer-side step this does not take: raylib rebuilds its batch every frame, and on the phone the
GPU cost of the pixels, not the CPU submission, dominated (`tools/render-bench`).

## Zoom and text scale

Gum.MonoGame draws a UI at camera zoom `z` (a 270 x 480 canvas on a 720-wide screen is `z = 8/3`), and with
`TextRuntime.UseFontOversampling` it rasterizes text at the zoom: a text of `FontSize` draws from the FontCache page of
size `FontSize * max(1, FontScale * z)`, at the compensation scale `FontSize / raster`, while layout and wrapping keep
using the regular font. The runtime reproduces that with two tree-level numbers, both default 1:

- **Text scale `k`:** `Tree.setTextScale(k)`, ABI `gk_gum_tree_set_text_scale`, `GumTree.SetTextScale`. A text resolves its
  font at raster size `FontSize * max(1, FontScale * k)`. Measuring and alignment follow Gum's oversampled path: the box
  and wrapping come from the regular font, alignment from the drawn font's width, lines step by the regular font's
  line height. A raster size under 1 px above the nominal one, or without a page in the bake, draws from the regular
  font without error (Gum does the same when a FontCache file is missing). A change re-emits the list without a layout
  (layout measures against the regular font); the same value keeps the revision.
- **Zoom `z`:** `Tree.setZoom(z)`, ABI `gk_gum_tree_set_zoom`. It only decides where the emitter snaps glyphs to screen
  pixels (Gum snaps in screen pixels, not canvas units); the draw list stays in canvas units. `GumDrawer.Draw` sets it from its
  `zoom` argument; a Zig or ABI host sets it itself. Non-finite or non-positive values (both setters) return `invalid_argument`.
- **Draw list:** a glyph quad carries `glyph_scale` (the scale it draws at; 0 for everything else), which the drawer needs
  for the snapping rules below.
- **GabKit.Mono:** `GumDrawer.Draw(tree, batch, canvasW, canvasH, zoom = 1)` draws into a target of `canvas * zoom` and
  mirrors Gum's camera-zoom arithmetic: the camera matrix, `SpriteRenderer.Draw`'s position and size snapping (whole
  zoom, or whole `zoom * scale` for glyphs; non-integer glyphs snap the bottom edge with Gum's tie-break bias) and the
  scissor rectangle (transformed, offset by the viewport's corner as `Camera.WorldToScreen` adds `ClientLeft`/`ClientTop`,
  rounded, clamped to the viewport, intersected with the parent clip). It allocates nothing per frame.

**Font pages.** A text of size `FontSize` at raster size `R = FontSize * max(1, FontScale * k)` draws from:

1. the baked page of exactly `R` (Gum's own choice), else
2. the smallest baked page of the same font variant (everything in the FontCache name but the size: family, outline,
   bold, italic, smoothing) whose size is at least `R`, else
3. the regular font.

The compensation scale is `FontSize / page size` in both cases, so a page a little above `R` draws a little smaller
on the grid, and a few baked scales cover every device zoom up to the largest. `Tree.init` indexes the baked pages
per variant, sizes ascending, so the pick is a hash lookup and a binary search, with no allocation. A family name that
starts with a digit cannot be split from its size and is only found by exact size. Zoom 2 and 3 find exact pages, so
their parity with Gum is unchanged.

The bake must contain the pages. `gum-bake --text-scale K` (repeatable) adds, for every size and `FontScale` found (and
1), each raster size `R` and its whole-number page `ceil(R - 1e-4)`, the size gumcli can generate; only pages that
exist in the project are baked. The FontCache pages come from Gum's tooling: `gum/scripts/snkrx-bake.sh` with
`SNKRX_TEXT_SCALES="2.6666667 2 3"` makes a private copy of the project with every integer `FontSize` replaced by
`ceil(FontSize * k - 1e-4)`, runs `gumcli fonts` on it (it has no size option) and copies the new pages in. A text whose
`FontScale` is not 1 gets no page of its own and takes the smallest baked page above its raster size, or the regular
font. A host that draws at a zoom must bake a scale at or above it, or its text stays at the regular size.

Status at 8/3 (snkrx Home, the 270 px canvas on a 720 px screen, `k` 8/3): all 75 text nodes draw from a raster page
(`gum-bake Home.bin --text-scale 2.6666667 --dump-text Home` prints the page of each node and the count), e.g. size 8
from `Font22` (21.33 asked) and size 15 from `Font40`. Gum.MonoGame at 8/3 asks for the `53.33`-style pages, which
`gumcli` cannot produce, so it keeps its regular font there and draws blurry text; GabKit's render differs from it by
design, and `mono-conformance.sh` runs that case as informational (it saves a crop of the coin counter from both
renders and prints how many of its pixels differ).

**Host-swapped textures.** A sprite whose `SourceFile` the host writes at runtime (`tree.Set(node, "SourceFile", path)`)
needs the PNG in the texture table, and the bake only holds files a baked variable names. `gum-bake --texture PATH`
(repeatable; relative to the project directory, spelled as a `SourceFile` value, e.g.
`../../Snapback.Desktop/Content/Ui/unit-pip.png`) adds one; a missing file or a non-PNG fails the bake. `snkrx-bake.sh`
passes every `unit-*.png` and `art_map-*.png` under `Snapback.Desktop/Content/Ui` by default (`SNKRX_EXTRA_TEXTURES`
replaces the list). A path outside the table is refused (`UnknownTexture`); sizes in percent of the source file follow
the new texture on the next layout.

**Command ranges.** A host that draws its own sprites between parts of a screen executes a slice of the list. Every
emission records, per node, the commands its subtree produced: `Node.cmd_begin..cmd_end`, ABI `gk_gum_node_cmd_range`,
`GumTree.CommandRange(node)`. The range holds the node, its scissor push and pop, and its descendants; a hidden node
(and its descendants) or a node that draws nothing has an empty range; a draw that reports `changed == 0` keeps the
previous ranges; `invalid_argument` before the first draw. `GumDrawer.Draw(tree, batch, w, h, zoom, start, end)`
executes only `[start, end)`, beginning and ending the batch itself; it throws `InvalidOperationException` when the
slice starts or ends inside a scissor push/pop pair (top-level siblings never do) and `ArgumentOutOfRangeException` for
a range outside the list. The full `Draw` is the `0..count` case; drawing `[0, end(Scene))` then `[end(Scene), count)`
into one target gives the same pixels. Still 0 allocations per frame.

**Differences from Gum.** Mirrored from Gum.MonoGame 2026.11.2.1, the first release with prebuilt oversampling
(the zoom 1 references still come from gumcli 2026.10.1.1, and zoom 1 renders agree with both). Gum picks the raster
size from the zoom alone; here `k` may differ from the zoom, and then a text whose `FontSize * zoom` page also exists
draws from that page in Gum but from the `k` page (or the regular font) here. Kerning pairs in the `.fnt` stay ignored.
Gum's later "snap a text block once" rule for one-to-one glyphs is not mirrored: 2026.11.2.1 draws every glyph whose scale
is not 1 free-floating and snaps each glyph's position on its own, and so does the emitter.

## Paint transform

`Tree.setPaintTransform(node, transform)`, ABI `gk_gum_tree_set_paint_transform`, and
`GumTree.SetPaintTransform` scale and offset the node's drawn subtree. The pivot fractions default to
`(0.5, 0.5)`, the centre of its laid-out rectangle. The default scales are 1 and the default offsets are 0.
A point `p` maps to `P + (p - P) * scale + offset` on each axis, with pivot `P` in absolute canvas units.
The child's map applies first, then each ancestor's. All six values must be finite and both scales must be
positive. Non-positive scales return `invalid_argument` because the draw contract does not support mirroring.

The map covers quad and nine-slice destinations and scissor pushes. Each transform scales the nine-slice
destination border by the smaller axis scale, an approximation for non-uniform scaling. Glyph destinations
scale on both axes and `glyph_scale` follows the vertical scale. GabKit.Mono uses the destination dimensions
for glyphs and preserves its usual snapping for identity transforms.

A changed value advances the revision and queues the node and all descendants for draw-list patching.
Queue overflow falls back to full emission. Unchanged values keep the revision. Layout, node rectangles,
hit testing and command ranges continue to use the laid-out tree.

## Bake dependencies and snkrx export

`gum-bake --deps FILE` writes one path-sorted line per successful file read, with the lowercase, 16-digit
xxHash3-64 of the bytes followed by two spaces and the project-relative path. The first line starts with
`# gum-bake` and records the roots, text scales and explicit textures. `gum-bake <baked.bin> --list-textures`
prints the baked texture table paths, one per line.

`gum/scripts/snkrx-bake.sh --out DIR` (or `SNKRX_OUT=DIR`) stages a private project copy and exports each
requested root's `.bin` and `.deps` files. It copies the FontCache PNGs listed in those bakes at their
runtime-relative paths under `DIR/FontCache/`. Use an empty directory for an exact inventory. The export
leaves existing files outside the current export in place.

## Typed bindings

`gum-bake Project.gumx Home.bin --root Home --emit-cs Snkrx.Ui HomeNodes.g.cs` emits a C# binding for one
explicit root. Compile the file with a reference to GabKit.Mono and construct `new HomeNodes(tree)` for the
matching tree. Members follow Gum's instance paths, so `home.Gifts.Label` corresponds to `Gifts.Label`.
Instances of the same component share a class nested in the root binding, such as `HomeNodes.InkLabelNodes`.
That class exposes the instance's own `GumNode` as `Node` and constructs its child fields from offsets relative
to the instance id. Standard instances, components without child fields, and `home.Root` are `GumNode` values.

Generation verifies the descendant names and offsets across all instances of each component. A derived
component binding inherits its base binding when the inherited members keep their offsets. If that check fails,
the generated class declares all its members directly and includes a comment explaining why.

Construction checks the element name, the bake's seed-zero xxHash3-64 (`GumProject.ContentHash`) and the required
node count before assigning ids. Regenerate the binding alongside the bake. Identifiers replace invalid C#
characters with underscores, prefix leading digits with an underscore, and escape reserved C# keywords with `@`.
A member-name collision fails generation. Component class names use the sanitized last segment of the element name plus `Nodes`
(`Kit2/InkLabel` → `InkLabelNodes`); the full name is used when two bound components share a last segment
(`Kit/Button` and `Kit2/Button` → `Kit_ButtonNodes`, `Kit2_ButtonNodes`), and numeric suffixes resolve any
remaining collision. The runtime uses dots as
path separators, so a literal dot inside an instance name cannot be addressed by `Find`; its generated member
still uses the node id.

Pass `--cs-namespace Snkrx.Ui` (or set `SNKRX_CS_NAMESPACE`) with the snkrx script's export directory to
write a `<Root>Nodes.g.cs` beside each named root's bake.

## Controls

Gum Forms behaviour reimplemented in Zig (`src/controls/`). The host feeds pointer events (down, move, up,
cancel, wheel, with pointer id and canvas coordinates) and `step(dt)`; controls apply their state categories to
the tree and push events (`pressed`, `canceled`, `clicked`, `toggled`, `selected`, `focus_request`) into a queue
the host drains. Nothing calls back into host code.

| Control | Notes |
|---|---|
| Button | Disabled, Pushed, Highlighted (mouse only), Enabled, from `FrameworkElement.GetDesiredState`. A click needs the release over the pressed control |
| Toggle, checkbox, radio | On/Off/Indeterminate suffixes; three-state cycling; radio groups by parent plus `GroupName` |
| Tab group | Bound by a `TabCategory` with `Tab1`…`TabN` instances (resss02's `KitTabBar` has no behaviour) |
| Scroll view | Gum's range and hard clamp, no overscroll. Drag and inertia are GabKit's own (Gum's ScrollViewer has neither): 10 px slop, then exponential deceleration, deterministic under `step(dt)`. A drag past the slop cancels a child's press |
| Text input | Soft keyboard and IME belong to the platform: the runtime only emits a focus request and offers `setText` |

Each control captures one pointer at a time. Input timing comes from GabKit's `ui_policy` input tracker.

## Verification

Run `zig build test` in `gum/` for the Zig checks. Standalone Gum builds enable the renderer by default.
Use `-Drenderer=false` for a core-only build that skips the lazy raylib dependency. Embedders opt in with `-Drenderer=true`.

- **`test-core`:** fixture tests for parsing, baking, layout, emission, states and controls, plus the real resss02
  kit button and tab bar when `-Dgum-project=<path to a resss02 .gumx from its history>` is given.
- **`test-render`:** the backend on synthetic textures (snapping, tint, nine-slice, scissor, glyphs, PNG and diff).
- **`test-gum`:** with `-Dgum-project` (resss02's project from its history; the one in the tree was removed in U4b), bakes the project and renders all 15 screens offscreen, then compares
  each with a reference PNG in `gum/tests/ref/` at tolerance 0. On failure it writes the render and a diff image to
  `gum/artifacts/gum-conformance/`.
- **References come from Gum's own renderer**, through `gumcli screenshot` (gumcli 2026.10.1.1), because that is
  the behaviour being matched. `gum/tests/README.md` says how to regenerate them with `render/ref-shots.sh`. That
  is the only non-Zig step. Exactness is proven on one GL driver; loosen a screen's threshold only with a measured
  value.
- **Zoomed text, GabKit.Mono:** `scripts/mono-conformance.sh` also renders snkrx's Home at zoom 2 (`k` 2), 3 (`k` 3) and
  8/3 (`k` 8/3) into a target of `270 x 480 * zoom` and compares it with Gum.MonoGame 2026.11.2.1 in the same
  process (`Camera.Zoom = z`, `UseFontOversampling`, the project's FontCache pages): 0 differing pixels at zoom 2 and 3
  (tolerance 0). Zoom 8/3 with `k` 8/3 and with `k` 3 are informational (Gum asks for pages that do not exist, or swaps
  the 15 px text to its own `Font40`), and a GabKit-only check requires every Home text node to resolve to a raster page
  at each of the three scales (75 of 75). `Home.bin` is baked with `SNKRX_TEXT_SCALES="2.6666667 2 3"`.
- **Incremental updates:** `src/twin.zig` gives two trees of one element the same random writes (texts, tints,
  positions, sizes, width and height units, children layout, spacing, clipping, `IgnoredByParentSize`, origins,
  visibility, enabled, zoom, text scale, paint transforms, canvas size, and another emitter drawing the tree in between). One is updated
  as a host does (setters, `ensure`, `emit.Cache`); the other is laid out and emitted in full after every change.
  Geometry, command ranges and every command (textures compared by path) must be bit-identical. `test-core` runs it on
  a fixture with stacks, ratio siblings, children-sized text and a clip. `zig build bench -- <bin> <ELEMENT> <W> <H>
  --verify STEPS [SEED]` runs it on a baked screen: snkrx Home and Story and resss02 Shop and Forge are identical over
  7 seeds of 3000 steps, and fail within 2000 steps when the fixed-point guard is removed. The same tool measures
  per-change cost.
- **Offset viewport, GabKit.Mono:** `mono-conformance.sh` renders snkrx Home through a viewport at (13, 7) of a larger
  target, as a letterboxed window drawing straight to the back buffer does, against Gum.MonoGame in-process: 0 differing
  pixels (1762 before clips added the viewport offset).
- **Paint transform, GabKit.Mono:** the same script scales and offsets Home's Gifts button and checks that every
  changed pixel is inside its scaled rectangle. It also checks the node's layout rectangle and command range,
  and compares the render after restoring identity with the original.
- **Host-swapped textures and command ranges:** the same script swaps Home's `Profile.Art` and `Stage.Map` to baked
  `--texture` files at runtime (sizing in percent of the source file follows, the render changes, a path outside the
  bake is refused) and draws Home as `[0, end(Scene))` + the rest, pixel-identical to one full draw, with a sweep of
  other split points (each identical or refused for splitting a clip).

## Placement

`gum/` is its own Zig package (`gabkit_gum`, module `gk_gum`), with its own `build.zig`, and depends on GabKit by
path. GabKit's core never imports it, because game rules must build without it ([architecture.md](architecture.md)
§2). The raylib backend is a separate module (`gum/render/`) pinned to raylib 6.2, so another renderer can consume
the same command list.
