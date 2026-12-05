# Impostor set (`<name>.zon` and its textures)

What `impostor-bake` writes and `gk_impostor` reads. The types are `Layout`, `Clip` and `Texture` in
[`src/impostor/root.zig`](../../src/impostor/root.zig) (module `gk_impostor_layout`), so the baker, the generated module and the runtime
cannot disagree. The guide is [docs/impostors.md](../impostors.md).

A set is a list of PNG textures that all have the same size and the same grid of cells. A cell shows the model in one frame of one clip,
seen from one direction.

## The manifest

`<name>.zon` is a ZON value of `Layout`. The baker also writes `<name>.zig`, which imports it with `@import("<name>.zon")` as a
`Layout` constant (the type is `gk_impostor.Layout`, taken from the importing game's own `gk_impostor` module) and adds a `Clip` enum with one name per clip, in the order of `layout.clips`.

| Field | Meaning |
|---|---|
| `version` | Format version, 1. A reader refuses any other. A change in what a field means bumps it |
| `view` | How a cell index becomes a direction. `ring`: `directions` evenly spaced turns about the up axis at one camera pitch. `hemi_octahedral` is reserved for props seen from many angles |
| `directions` | Directions per frame |
| `width`, `height` | Size of every texture in texels |
| `columns` | Cells per row. `width` is `columns * cell[0]` |
| `cell` | Cell size in texels |
| `half_width`, `bottom`, `top` | The card in metres at scale 1: half its width, its bottom edge (negative: below the feet) and its top edge, measured on the card, which stands upright |
| `light_height` | The height in metres at which a model is lit |
| `pixels_per_metre`, `pitch` | What the set was baked at. The pitch is the camera's angle down from the horizon, in radians |
| `textures` | A list of `{ kind, file }` |
| `clips` | A list of `{ name, first_frame, frames, fps, loop }`, at most 16 |
| `outline_points`, `outline` | Reserved: corners of a polygon per cell, so a card need not be the whole rectangle. 0 means the whole rectangle |

### Cells

Frames are counted over all clips: clip `i` owns the frames `first_frame` up to `first_frame + frames`. The cell of frame `f` seen from
direction `k` is number `f * directions + k`. It sits at column `n % columns` and row `n / columns`, and cells fill the grid row by row.
The height holds at least all rows.

For `ring`, direction 0 shows the model facing the camera. Direction `k` shows it turned by `k / directions` of a circle about the up axis, the
way a heading does: a model with heading `a` has its forward axis along `(sin a, 0, cos a)`, and the runtime picks the direction nearest to the
heading relative to the camera.

### Textures

| Kind | Content |
|---|---|
| `color` | RGB: the albedo with the renderer's metal and roughness response folded in, encoded with gamma 2.2. Alpha: the coverage, scaled so that an alpha test at 0.5 cuts where the baked coverage reaches `alpha_cut` |
| `normal` | RGB: the surface normal in view space (x right, y up, z towards the camera) as `n * 0.5 + 0.5`. Alpha: 255 where the model is, 0 elsewhere |
| `emission` | RGB: the light the model gives off, clamped to 0..1 and encoded with gamma 2.2. Alpha: 255 where the model is. The runtime adds it after the lighting, so it is not dimmed at night. Written only for a model with an emissive material (or when asked for); the colour texture then holds the albedo without the glow. Same size and cells as `color` |
| `depth` | Reserved |

A reader ignores kinds it does not know. A set needs a `color` texture; the others are optional. A set without `normal` is lit once per
sprite. A set without `emission` has no glow.

The emission kind was reserved in version 1 and is now filled in, so the version stays 1. A runtime that does not know it ignores the file and
draws the set correctly, only without the glow. Because the glow leaves the `color` texture, **baking a model with emissive materials gives
different `color` bytes than before** (the baker's `--no-emission` keeps the old bytes). A model without emissive materials bakes as before.

Texels the model does not cover hold the colour and normal of the nearest covered texel, so a linear fetch at an edge reads no black.

## Plain sprite frames

`impostor-bake --sprite-frames DIR` also writes one lit PNG per clip, direction and frame, named `<clip>_d<degrees>_<frame>.png`, and
`sprites.anim.zon` with one clip per clip and direction, named `<clip>_d<degrees>`. `sprite-bake` takes the folder as it is
([docs/anim.md](../anim.md)). The frames are the whole cell, with the true coverage in alpha, and the feet are the pivot.
