# Rendering: sprites, particles, materials, post, 3D

Read this when you draw anything beyond UI: sprites and animation, crowds, particles, Effekseer effects, custom
shaders, post-processing, 2D lighting or 3D. The drawer is `host.gpu` (`docs/host.md`); each section names its doc.

## Rules

- Draw only in `frame` (or the engine's `draw`). Load textures, meshes and materials at init or at a frame boundary,
  never mid-frame: see `docs/host.md` "No GPU work mid-frame".
- Build a `gpu.Frame` from layers in draw order and present once: `drawer.present(ctx.window, display)`. Skip the frame
  on `error.SwapchainUnavailable`. Call `host.agent.captureFrame` after presenting.
- Keep per-frame arrays (sprites, instances, layers) in storage you own and reuse; never allocate them per frame.
- Effects are opt-in: a game that never enables post, lighting, materials or 3D pays nothing and its frames are
  byte-identical.

## Sprites and animation (`docs/anim.md`)

- Bake sprite sets with `host.gabkit_build.addSpriteSet` (PNG frames, Caelus or Aseprite sheets). Play them through the
  generated set module: typed `Clip`, a 16-byte `Player`, `set.quad`, `sortByY`.
- The sim decides, animation describes: never wait on a sprite event or clip end in rules.
- Large art: `.scale_ratio = "1/8"` bakes down; drawing at `scale_den/scale_num` matches the source.
- Crowds: load pages with `Drawer.loadSpriteSet` as one texture array and set `Sprite.layer` per frame, or
  `Drawer.loadSpriteSheet` and a `Layer.sprites` of 16-byte `SpriteInstance` records. Keep `gpu.World` sprites for
  rotation, shear and per-sprite tint or blend. Reference: `cd host && zig build horde -- --check` (1,000 enemies, 0
  bytes allocated per frame).
- ASTC: `.astc` on `addSpriteSet`; pick with `drawer.supportsAstc(Set.astc_block)`, fall back to PNG.
- Edit a PNG-folder set with `cd host && zig build anim-edit -- <folder>` (it owns the manifest's formatting).

## Particles

- Gameplay particles are `gabkit.particles`: effects in `.zon` (imported with the `particles.Effect` type),
  `System.play/step/emit`, drawn through `host.particles`. Preview: `cd host && zig build fx-preview -- <effect.zon> --watch`.
  Doc: `docs/particles.md`, including how to write an effect from a description.
- Effekseer showpieces: build the host with `.effekseer = true`, use `host.efk`, put `gpu.Layer.external`
  (`manager.externalLayer(n)`) between sprite layers, check `effect.unsupported()` at load. Doc: `docs/effects.md`.

## Materials (`docs/host.md` "Sprite materials")

- `try drawer.enableMaterials()` at init, then built-ins `gpu.Material.flash`, `tint`, `outline`, `dissolve`, `palette`,
  `grayscale` on a `Sprite`, a `SpriteLayer` or a `ParticleLayer`.
- Custom: a `.frag` in the game repo that includes `material.glsl`, compiled outputs committed, a module from
  `host.addMaterialShader`, `drawer.registerMaterial(module.desc(gpu.MaterialDesc))`, then
  `gpu.Material.custom(id, params, pad, aux)`. Recipe 8 in [recipes.md](recipes.md); worked example `host/tests/consumer`.
- Live reload in Debug desktop builds: `host.shader_reload` ([workflow.md](workflow.md)).
- Never commit hand-compiled `.spv`/`.msl` made outside `addMaterialShader`; the module checks the ABI at registration
  (`error.MaterialAbiMismatch`).

## Post and 2D lighting (`docs/host.md`)

- Post (`enablePost`): bloom, exposure, tonemap, grade, vignette, flash, grain, posterize in one composite pass. HDR with
  `Config.hdr = true` (check `drawer.hdrActive()`); `Config.pixel_height` for pixel-art upscaling. Recipe:
  `host/tools/hdr-demo.zig`.
- 2D lighting (`enableLighting`): ambient, point and sprite lights, normal-mapped materials at `high`; light
  contributors (`drawer.prepareLightContributor`) and point shadows (`gpu.shadow2d.Shadow2d`). Recipe:
  `host/tools/lighting-demo.zig` with `--shadows`.

## 3D (`docs/3d.md`)

- Headless: `gabkit.scene3d` (maths, cameras with reversed-Z, frustum, a fixed-capacity scene table) and `gabkit.mesh`
  (baked `GKMS` blobs; glTF bakes through the asset bake).
- Drawing: `gpu.Layer.scene3d` with camera, viewport, lighting, `Instance3d` and `Billboard3d` lists, after
  `drawer.loadMesh(bytes, resolver)` at a frame boundary. A UI node can show a scene (`view3d`).
- Skinned meshes (`Instance3d.skin`), VAT crowds (`drawer.loadVat`, `Scene3d.vat_instances`), lights and shadows, fog,
  AO, depth of field: see `docs/3d.md`. Demos: `cd host && zig build scene3d-demo`, `crowd-demo`.
- Instance and billboard lists are fixed capacity: check capacity before adding, like any per-frame list.
- Environment effects (interaction field, ground fog, rain streaks) are the optional module `gk_env3d`
  (`dep.module("gk_env3d")`); the renderer keeps only hooks.
- Use one source per module: `host.scene3d` and `host.mesh` in client code. Do not import a second `gk_scene3d` from
  another dependency instance.
