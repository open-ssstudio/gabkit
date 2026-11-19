# Gum runtime for Zig hosts

Status: built in `gum/`. It renders every resss02 screen it was tested on (Forge, Shop, 13 kit galleries)
pixel-identical to Gum's own renderer. A Zig host calls it directly. A MonoGame host calls it through the C ABI
and draws the list with GabKit.Mono's `SpriteBatch` executor ([architecture.md](architecture.md) §3), in place of
Gum.MonoGame; the Gum editor and its files stay the authoring tool either way.

snkrx (2026-11-19): 44 of its 45 screens bake, lay out and emit; `Unit` needs rotation. Its Home renders
pixel-identical to Gum through both the raylib backend and GabKit.Mono, and through GabKit.Mono also at zoom 2, 3 and
8/3 with oversampled text. `gum/scripts/snkrx-bake.sh` and `snkrx-proof.sh` reproduce it from a
copy of the project, never from snkrx's checkout.

UI is presentation, so it belongs to the host, not to GabKit's core. This runtime covers a host written in Zig on
raylib that wants to keep using Gum projects.

## Why a port is needed

Gum ships a raylib runtime ([Gum.raylib](https://www.nuget.org/packages/Gum.raylib),
[docs](https://docs.flatredball.com/gum/code/raylib-raylib-cs)), but it is C# on raylib-cs. A Zig host cannot use
it, and the Gum Forms controls (Button, ScrollViewer, TextBox, …) are C# behaviour code too.

## Shape: keep the editor and the files, replace the runtime

The Gum editor and `.gumx/.gucx/.gusx` stay the authoring format. resss02's kit generator keeps writing them.
Only loading and drawing move to Zig.

| Part | Where | What |
|---|---|---|
| Baker | `src/bake.zig`, `src/project.zig`, `src/xml.zig`, CLI `gum-bake` | Reads the project at build time and writes one binary (`src/data.zig`, format v1): elements, states and categories, exposed variables, behaviours, texture and font tables. Fails on any variable the runtime cannot reproduce; drops newer standard variables left at their default (`ColorOperation`, `ShaderParameters`, `SourceShaderFile`); skips, with a warning, variables naming an instance that no longer exists, as Gum ignores them |
| Tree | `src/tree.zig` | Instantiates a screen or component, applies states and exposed variables in Gum's order |
| Layout | `src/layout.zig`, `src/font.zig` | Port of `GraphicalUiElement` layout and BMFont text measurement and wrapping |
| Draw list | `src/emit.zig`, contract `src/draw.zig` | Quads, nine-slices, scissor push/pop; text is glyph quads. `emit.Cache` keeps the list until the tree changes |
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

## Draw list cache

The renderer contract has no retained state, so a host that draws every frame would lay out and emit every
frame. On desktop (release build) Shop costs 134 µs of layout plus 41 µs of emission per frame, and Forge 65 µs
plus 18 µs; a phone is several times slower. The cache skips both while nothing changes, in the way uGUI keeps a
canvas mesh until an element on it is dirtied.

- **Revision:** `Tree.rev` changes when `set`, `setState` or `setEnabled` changes a value, on a re-parent, and on
  `Tree.touch()`, which a host calls after writing `Node.p` directly. Writing an unchanged value keeps the revision,
  so a host may set the same values every frame. A revision is a process-wide tree id (32-bit, because armeabi-v7a
  has no 64-bit atomics) above a per-tree counter, so no two trees share one.
- **Host strings:** a written string is copied, so the caller's buffer is read during the call only. Text reuses a
  per-node buffer while it fits, so a label that changes every frame does not grow memory.
- **Layout key:** `layout.layout` records `Tree.layout_key` (revision and canvas size). `layout.ensure(t, w, h)` lays
  out only when the key would change; `controls.Ui` lays out on its own after each change.
- **Cache:** `emit.Cache.get(t)` returns the stored list while the key is unchanged (0.03–0.08 µs) and emits again
  otherwise. `changed == false` tells the host the UI looks the same as last frame, so a host with nothing else
  moving may skip drawing. One cache can follow a host that switches trees.
- **Precondition:** the tree must be laid out after its last change (`Tree.isLaidOut()`); debug builds assert it.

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
  font without error (Gum does the same when a FontCache file is missing). A change calls `touch`; the same value keeps
  the revision.
- **Zoom `z`:** `Tree.setZoom(z)`, ABI `gk_gum_tree_set_zoom`. It only decides where the emitter snaps glyphs to screen
  pixels (Gum snaps in screen pixels, not canvas units); the draw list stays in canvas units. `GumDrawer.Draw` sets it from its
  `zoom` argument; a Zig or ABI host sets it itself. Non-finite or non-positive values (both setters) return `invalid_argument`.
- **Draw list:** a glyph quad carries `glyph_scale` (the scale it draws at; 0 for everything else), which the drawer needs
  for the snapping rules below.
- **GabKit.Mono:** `GumDrawer.Draw(tree, batch, canvasW, canvasH, zoom = 1)` draws into a target of `canvas * zoom` and
  mirrors Gum's camera-zoom arithmetic: the camera matrix, `SpriteRenderer.Draw`'s position and size snapping (whole
  zoom, or whole `zoom * scale` for glyphs; non-integer glyphs snap the bottom edge with Gum's tie-break bias) and the
  scissor rectangle (transformed, rounded, clamped to the target, intersected with the parent clip). It allocates nothing
  per frame.

**Font pages.** The bake must contain the raster pages, so `gum-bake --text-scale K` (repeatable) adds every
`size * max(1, fscale * K)` that has a FontCache file to the font set. The FontCache pages come from Gum's tooling:
`gum/scripts/snkrx-bake.sh` with `SNKRX_TEXT_SCALES="2 3"` makes a private copy of the project with every integer
`FontSize` multiplied by `k`, runs `gumcli fonts` on it (it has no size option) and copies the new pages in; a size
whose product is not a whole number gets no new page and keeps the regular font. A host that draws at a zoom must bake
with the scale it will use, or its text silently stays at the regular size. Open: a game that runs at any device zoom
(snkrx rasterizes at runtime with KernSmith) needs the runtime to pick the nearest baked page at or above the raster
size instead of the regular font, so a few baked scales cover every device.

**Differences from Gum.** Mirrored from Gum.MonoGame 2026.11.2.1, the first release with prebuilt oversampling
(the zoom 1 references still come from gumcli 2026.10.1.1, and zoom 1 renders agree with both). Gum picks the raster
size from the zoom alone; here `k` may differ from the zoom, and then a text whose `FontSize * zoom` page also exists
draws from that page in Gum but from the `k` page (or the regular font) here. Kerning pairs in the `.fnt` stay ignored.
Gum's later "snap a text block once" rule for one-to-one glyphs is not mirrored: 2026.11.2.1 draws every glyph whose scale
is not 1 free-floating and snaps each glyph's position on its own, and so does the emitter.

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

All Zig; `zig build test` in `gum/` runs every step.

- **`test-core`:** fixture tests for parsing, baking, layout, emission, states and controls, plus the real resss02
  kit button and tab bar when `-Dgum-project=<path to .gumx>` is given.
- **`test-render`:** the backend on synthetic textures (snapping, tint, nine-slice, scissor, glyphs, PNG and diff).
- **`test-gum`:** with `-Dgum-project`, bakes the project and renders all 15 screens offscreen, then compares
  each with a reference PNG in `gum/tests/ref/` at tolerance 0. On failure it writes the render and a diff image to
  `gum/artifacts/gum-conformance/`.
- **References come from Gum's own renderer**, through `gumcli screenshot` (gumcli 2026.10.1.1), because that is
  the behaviour being matched. `gum/tests/README.md` says how to regenerate them with `render/ref-shots.sh`. That
  is the only non-Zig step. Exactness is proven on one GL driver; loosen a screen's threshold only with a measured
  value.
- **Zoomed text, GabKit.Mono:** `scripts/mono-conformance.sh` also renders snkrx's Home at zoom 2 (`k` 2), 3 (`k` 3) and
  8/3 (`k` 8/3) into a target of `270 x 480 * zoom` and compares it at tolerance 0 with Gum.MonoGame 2026.11.2.1 in
  the same process (`Camera.Zoom = z`, `UseFontOversampling`, the project's FontCache pages): 0 differing pixels in all
  three. Zoom 8/3 with `k` 3 is printed as informational: Gum swaps the 15 px text to its own `Font40` page (15 * 8/3)
  while GabKit draws it from the `k` page, `Font45`, which does not exist, so that one text keeps the regular font
  (1392 of 921600 pixels, all inside that text). `Home.bin` is baked with `SNKRX_TEXT_SCALES="2 3 2.6666667"`.

## Placement

`gum/` is its own Zig package (`gabkit_gum`, module `gk_gum`), with its own `build.zig`, and depends on GabKit by
path. GabKit's core never imports it, because game rules must build without it ([architecture.md](architecture.md)
§2). The raylib backend is a separate module (`gum/render/`) pinned to raylib 6.2, so another renderer can consume
the same command list.
