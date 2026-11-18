# Gum runtime for Zig hosts (future)

Status: proposal. Nothing is needed while games use MonoGame, where Gum.MonoGame stays as it is and the UI reads
GabKit views and submits commands ([architecture.md](architecture.md) §3).

UI is presentation, so it belongs to the host, not to GabKit's core. This document covers the case where a host is
written in Zig on raylib and wants to keep using Gum projects.

## Why a port is needed

Gum ships a raylib runtime ([Gum.raylib](https://www.nuget.org/packages/Gum.raylib),
[docs](https://docs.flatredball.com/gum/code/raylib-raylib-cs)), but it is C# on raylib-cs. A Zig host cannot use
it, and the Gum Forms controls (Button, ScrollViewer, TextBox, …) are C# behaviour code too.

## Shape: keep the editor and the files, replace the runtime

The Gum editor and `.gumx/.gucx/.gusx` stay the authoring format. resss02's `tools/gumkit.py` keeps generating the
kit. Only loading and drawing move to Zig:

1. **Bake step.** A Zig CLI reads the Gum project at build time and writes a compact binary:
   - the element tree;
   - components with their states and categories, already resolved;
   - exposed variables;
   - texture and font references.

   The game never parses XML. The baker fails on any Gum variable the runtime does not support, so a render can't
   silently drift from the editor.
2. **Runtime.** The runtime has five parts:
   - the layout engine;
   - state application;
   - exposed-variable binding;
   - hit-testing;
   - a small control set.
3. **Renderer.** Behind a small interface, with raylib as the first backend.

| Gum | raylib |
|---|---|
| Sprite (with texture coordinates) | `DrawTexturePro` |
| NineSlice | `DrawTextureNPatch` (raylib's built-in 9-patch) |
| Text | `LoadFont` on the BMFont `.fnt` files Gum already bakes (`ui/FontCache`) |
| ClipsChildren | `BeginScissorMode` / `EndScissorMode` |
| Red/Green/Blue/Alpha, Visible | tint colour, draw skipped |

## Scope: the subset resss02's kit uses

Measured on resss02's generated kit, gallery, Forge and Shop screens (2026-11-18):

- **Element types:** Container, Text, NineSlice, Sprite, and components nested from them.
- **Size and position units:**
  - absolute, percentage of parent, relative to parent, relative to children, ratio, and keep image aspect;
  - position from left, top, right, bottom or centre.
- **Stacking:** top-to-bottom and left-to-right, with `StackSpacing`, X/Y origin, and horizontal and vertical
  alignment.
- **States:** about 450 state and category entries (colour, rarity, size, selected, tab, …), plus 37 exposed
  variable references.
- **Text:** font file, font size, bold/italic (each picks a font file), outline thickness, line-height
  multiplier, alignment.
- **Other:** custom texture coordinates, `ClipsChildren`, alpha, visibility.
- **Not used, not ported:** rotation, wrapped grids, polygons, other shape primitives.

Anything outside this list is added only when a screen needs it, and the baker rejects it until then.

## Controls

These reimplement Gum Forms behaviour in Zig. Each control drives its component's state category:

| Control | Notes |
|---|---|
| Button | hover, pressed and disabled mapped to state categories. Small |
| Toggle, radio, tab | selection state plus a group. Small |
| Scroll view | drag, inertia, clipping. Needed for the Guild Hall |
| Text input | Soft keyboard and IME belong to the platform, so the host handles them. Hardest part on mobile |

Input timing and gesture classification can come from GabKit's optional `ui_policy` module (port catalog D1).

## Verification

The pixel reference already exists. `python3 -I tools/gumkit.py --shots <dir>` in resss02 renders every gallery
screen plus Forge and Shop with Gum's own renderer. The Zig runtime renders the same screens at the same size,
and a pixel diff against those PNGs is the conformance test. Text needs a small tolerance for glyph
anti-aliasing.

## Effort

- **Bake, layout, states and renderer for the subset above:** about **L (1–2 weeks)**. The layout engine is the
  hard part: relative-to-children inside stacks, splitting space by ratio, and sizing to text measurement all
  have edge rules that must match Gum.
- **Controls:** button, toggle and tab are S. The scroll view is M. Text input depends on the platform.

## Placement

A separate package that Zig hosts depend on, for example `gabkit-gum`. It is never part of GabKit's core, because
game rules must build without it ([architecture.md](architecture.md) §2).

## Fallback

`tools/gumkit.py` is already a spec-to-UI generator, so it could emit Zig directly instead of Gum files. That
removes the Gum dependency but also visual editing, which is the main reason to keep Gum.
