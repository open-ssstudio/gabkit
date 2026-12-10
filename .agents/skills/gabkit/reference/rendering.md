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
  `Drawer.loadSpriteSheet` and a `Layer.sprites` of 16-byte `SpriteInstance` records, written in bulk by
  `gpu.writeSprites` from your columns (recipe 14). Keep `gpu.World` sprites for
  rotation, shear and per-sprite tint or blend. Keep a crowd's y order with `anim.resortByYKeyed(indices, y, keys)` (the same stable order as
  `resortByY`, cheaper on large tables whose order barely moves between frames; `keys` is `2 * n` `u64` of caller
  scratch; below `anim.keyed_min`, 4096 rows, it is `resortByY`). Reference: `cd host && zig build horde -- --check` (1,000 enemies, 0
  bytes allocated per frame).
- Pixel art at a fractional scale: `try drawer.enableSharp()` at boot, then `.filter = .sharp` on a `Sprite`, a
  `SpriteLayer` or a `UiLayer.filters` entry. Art pixels stay flat and even where `point` is uneven (2.5x) and `linear` is
  blurry. Drawing `.sharp` without `enableSharp` fails the frame with `error.SharpNotEnabled`. A sprite with a material, a
  UI command under a soft mask, particle layers, the replace and channel blends and `scene3d.Billboard` draw `point`
  instead. Doc: `docs/host.md` "Sharp sprites"; look at it with `cd host && zig build sharp-demo`.
- ASTC: `.astc` on `addSpriteSet`; pick with `drawer.supportsAstc(Set.astc_block)`, fall back to PNG.
- Edit a PNG-folder set with `cd host && zig build anim-edit -- <folder>` (it owns the manifest's formatting).

## Particles

- Gameplay particles are `gabkit.particles`: effects in `.zon` (imported with the `particles.Effect` type),
  `System.play/step/emit`, drawn through `host.particles`. Preview: `cd host && zig build fx-preview -- <effect.zon> --watch`.
  Doc: `docs/particles.md`, including how to write an effect from a description.
- A particle layer can take a material (`docs/host.md` "Particle layer materials"). If the GPU refuses those pipelines
  the drawer logs once and draws them with the default shader: check `drawer.materialParticlesFailed()` at a loading
  screen (`Stats.particle_material_fallbacks` counts fallback layers per frame) and call
  `drawer.retryParticleMaterials()` to try again at the next frame boundary.
- Effekseer showpieces: build the host with `.effekseer = true`, use `host.efk`, put `gpu.Layer.external`
  (`manager.externalLayer(n)`) between sprite layers, check `effect.unsupported()` at load. Doc: `docs/effects.md`. Effekseer's allocator hooks are pooled and counted under the
  profiler tag `effects`, so a steady frame with live effects shows few or no `allocs:effects` (a rare
  high-water growth can still allocate; GabKit's `efk-demo --check` (host, `-Deffekseer=true`) fails on a hooked call after warm-up).
- A game-owned `gpu.ExternalLayer` that stages per-frame contents sets `vtable.reserve_frame(owner, frame:
  gpu.ExternalLayer.ReserveFrame)`: `frame.device`, `frame.drawer_id` (compare with the `Drawer.id` you bound to; never
  store `*const Drawer`) and `frame.slot`. Hook vtables return the closed sets `hook.Error` / `hook.AcceptError`; narrow
  other errors with `hook.narrow(err)` (`docs/migrations/0.1.0.md` sections 3 and 5).

## Materials (`docs/host.md` "Sprite materials")

- `try drawer.enableMaterials()` at init, then built-ins `gpu.Material.flash`, `tint`, `outline`, `dissolve`, `palette`,
  `grayscale` on a `Sprite`, a `SpriteLayer` or a `ParticleLayer`.
- Custom: a `.frag` in the game repo that includes `material.glsl`, compiled outputs committed, a module from
  `host.addMaterialShader`, `drawer.registerMaterial(module.desc(gpu.MaterialDesc))`, then
  `gpu.Material.custom(id, module.Params{ ... }, pad, aux)` (`Params` is generated from the shader's own `NAME.layout.zon`).
  Recipe 10 in [recipes.md](recipes.md); worked example `host/tests/consumer`.
- A UI sprite (plain, tiled, filled), nine-slice or text node takes a material in the screen file: presets in
  `.materials`, `.material = "name"` or `.{ "name", .{ .param = value } }` on the node, clip tracks
  `.@"material.param"`; pass custom shaders' layout files with
  `UiBakeOptions.material_layouts = &.{host.materialLayout(module)}`. Each node has its own copy of the values;
  `tree.setMaterialParam(node, @offsetOf(module.Params, "x"), v)` changes one from code, and
  `bindMotion(node, .{ .material_param = .{ .offset = ..., .lanes = n } }, motion)` drives one with a motion (the writer
  started last wins). `engine.ui` draws them; by hand, `gpu.UiMaterials` fills `UiLayer.materials` (`docs/ui-stack.md`
  "Materials", `docs/host.md` "Materials on UI nodes").
- For an effect across the whole node (a sheen), use `(materialTexel() - region.xy) / (region.zw - region.xy)`: `region`
  is the node's rectangle for every nine-slice cell, tile, fill piece and glyph (`host/shaders/custom/sheen.frag`).
  Recompile custom shaders once (`-Dregenerate-materials`) for the layout file, the masked variants and the glyph
  variants; without the masked ones a mask over the material fails with `error.UnmaskableMaterial`, and without the glyph
  ones text with the material draws plain (logged).
- Live reload in Debug desktop builds: `host.shader_reload` ([workflow.md](workflow.md)).
- Never commit hand-compiled `.spv`/`.msl` made outside `addMaterialShader`; the module checks the ABI at registration
  (`error.MaterialAbiMismatch`).

## Post and 2D lighting (`docs/host.md`)

- Post (`enablePost`): bloom, exposure, tonemap, grade, vignette, flash, grain, posterize in one composite pass. HDR with
  `Config.hdr = true` (check `drawer.hdrActive()`); `Config.pixel_height` for pixel-art upscaling. Recipe:
  `host/tools/hdr-demo.zig`.
- Game post effects (`gpu.PostEffect`, `drawer.preparePostEffect(effect, ...)` once at a frame boundary, again after a
  resize) may declare `pub fn warm(self, hookpost.WarmParams) hookpost.Error!void`; `Drawer.warm` then binds their
  pipelines with the built-ins'. **Before freeing a post effect you prepared, call `drawer.forgetEffect(owner)`**; a
  frame effect is released with `releaseFrameEffect`, which forgets it too. At most
  `Drawer.effect_registry_capacity` (32) effects with `warm`; the 33rd prepare fails `error.EffectRegistryFull`.
  Reference: `docs/host.md` "Post-processing hooks" ("Warm").
- 2D lighting (`enableLighting`): ambient, point and sprite lights, normal-mapped materials at `high`; light
  contributors (`drawer.prepareLightContributor`) and point shadows (`gpu.shadow2d.Shadow2d`). Recipe:
  `host/tools/lighting-demo.zig` with `--shadows`.

## Graphics presets (`docs/host.md`)

- A low, medium or high level, with a player override, for post, 2D lights, shadows, AO, depth of field, fog, soft
  particles, the particle budget and the pixel-art world height. Store a `gpu.GraphicsSetting` (`auto`, `low`, `medium`,
  `high`) in the game's own settings, make `drawer.graphicsPreset(setting)` once and pass each value through it:
  `preset.postConfig(...)`, `lightConfig`, `shadows`, `ao`, `dof`, `fog`, `softParticles`, `particleBudget`, and
  `GroundFog3d.limited(preset)` for the ground fog (null at `low`: leave the effect out).
- A preset only lowers what the game asked for and never turns an effect on, so `high` returns the game's own values and a
  game that does not call it renders as before. `auto` guesses from the GPU name; a forced level works on any device.
- Change the level on a menu, then call `prepareLights`, `prepareAo`, `prepareDof` and `prepareFog` with the new values.
  A pixel-art game snaps its camera by `drawer.postPixelScale(...)`, not by its own constant: `low` caps the height.
  Demo: `cd host && zig build crowd-demo -- --preset low|medium|high|auto`.

## 3D (`docs/3d.md`)

- Headless: `gabkit.scene3d` (maths, cameras with reversed-Z, frustum, a fixed-capacity scene table) and `gabkit.mesh`
  (baked `GKMS` blobs; glTF bakes through the asset bake).
- Drawing: `gpu.Layer.scene3d` with camera, viewport, lighting, `Instance3d` and `Billboard3d` lists, after
  `drawer.loadMesh(bytes, resolver)` at a frame boundary. A UI node can show a scene (`view3d`).
- Skinned meshes (`Instance3d.skin`), VAT crowds (`drawer.loadVat`, `Scene3d.vat_instances`), lights and shadows, fog,
  AO, depth of field: see `docs/3d.md`. Demos: `cd host && zig build scene3d-demo`, `crowd-demo`. A VAT crowd is the
  cheap path for thousands of animated units: one 96-byte record per unit, one instanced draw per mesh primitive in
  whatever order the list is, no allocation once the pass capacity has grown (`docs/3d.md` "VAT crowds"). Cost:
  `cd host && zig build crowd-demo -- --bench --passes P` prints per-pass prepare and render CPU, and prepare
  instructions per instance where counters are available (GKIT-49); compare builds in instructions, not milliseconds
  ([performance.md](performance.md)).
- Shadow cost per instance: `VatInstance3d.cast` / `Instance3d.cast` (`gpu.CastMask3d`, one bit per sun cascade and one
  for point and spot maps). The presets are `.all` (default), `.none`, `.near_only` (the nearest cascade only) and
  `.sun_only` (every cascade, no local light); a map skips an instance without its bit before any frustum test, and the
  colour pass and the occlusion map ignore the mask. Set far crowd members to `.near_only` and small props to `.none`.
  Check the effect with `drawer.scene3dStats()` (`shadow_casters_cascade`, `shadow_casters_masked`) and, in
  `crowd-demo`, `--cast all|near|none` (`docs/host.md` "3D scenes").
- Depth of field: `Scene3d.dof` is the built-in sugar. To retune or replace it, leave `dof` null, set
  `Scene3d.keep_depth = true` on the bracket's scene (inside a `post_world` bracket; one depth-keeping scene per frame),
  and list your own effect that reads `PassParams.depth`, or a game-owned `gpu.dof_effect.Dof` whose
  `settings.uniform = gpu.dof_effect.uniformFor(camera, dof3d, drawer.worldPixels(w, h), .{ .target =
  drawer.worldLayerPixels(w, h) })` is **recomputed every frame** from that frame's camera and size (a kept uniform blurs
  by the old camera). `docs/host.md` "Retune or replace".
- Instance and billboard lists are fixed capacity: check capacity before adding, like any per-frame list.
- Environment effects (interaction field, ground fog, rain streaks) are the optional module `gk_env3d`
  (`dep.module("gk_env3d")`); the renderer keeps only hooks.
- A horde of far-away enemies as pre-rendered cards is the optional module `gk_impostor`
  (`dep.module("gk_impostor")`): bake a model with `zig build impostor-bake -- MODEL.glb` or `gabkit.addImpostors`,
  load the set with `ImpostorEffect.init`, list `effect(&settings)` in `Scene3d.effects` and leave those enemies out of
  `vat_instances`. Doc: `docs/impostors.md`, including a model-to-game example and the limits.
- Use one source per module: `host.scene3d` and `host.mesh` in client code. Do not import a second `gk_scene3d` from
  another dependency instance.
