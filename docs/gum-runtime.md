# Gum runtime for Zig hosts

Status: built in `gum/`. It renders every resss02 screen it was tested on (Forge, Shop, 13 kit galleries)
pixel-identical to Gum's own renderer. Games on MonoGame keep Gum.MonoGame, and their UI reads GabKit views and
submits commands ([architecture.md](architecture.md) §3); this runtime serves Zig hosts.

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
| Baker | `src/bake.zig`, `src/project.zig`, `src/xml.zig`, CLI `gum-bake` | Reads the project at build time and writes one binary (`src/data.zig`, format v1): elements, states and categories, exposed variables, behaviours, texture and font tables. Fails on any variable the runtime cannot reproduce |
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
- **Text:** font file, size, bold/italic, outline, line-height multiplier, alignment, wrapping, pixel snapping.
  Kerning is ignored, as Gum ignores it.
- **Other:** custom texture coordinates, `ClipsChildren`, alpha, visibility.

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

- **Revision:** `Tree.rev` changes on every `set`, `setState`, `setEnabled` and re-parent, and on `Tree.touch()`,
  which a host calls after writing `Node.p` directly. Revisions come from one process-wide counter, so no two trees
  share one.
- **Layout key:** `layout.layout` records `Tree.layout_key` (revision and canvas size). `layout.ensure(t, w, h)` lays
  out only when the key would change; `controls.Ui` lays out on its own after each change.
- **Cache:** `emit.Cache.get(t)` returns the stored list while the key is unchanged (0.03–0.08 µs) and emits again
  otherwise. `changed == false` tells the host the UI looks the same as last frame, so a host with nothing else
  moving may skip drawing. One cache can follow a host that switches trees.
- **Precondition:** the tree must be laid out after its last change (`Tree.isLaidOut()`); debug builds assert it.

The renderer still submits every quad each frame. Keeping the vertices on the GPU between frames (UI Toolkit's
approach) is a renderer-side step this does not take: raylib rebuilds its batch every frame, and on the phone the
GPU cost of the pixels, not the CPU submission, dominated (`tools/render-bench`).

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

## Placement

`gum/` is its own Zig package (`gabkit_gum`, module `gk_gum`), with its own `build.zig`, and depends on GabKit by
path. GabKit's core never imports it, because game rules must build without it ([architecture.md](architecture.md)
§2). The raylib backend is a separate module (`gum/render/`) pinned to raylib 6.2, so another renderer can consume
the same command list.
