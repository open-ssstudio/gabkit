# Impostors (`gk_impostor`)

A horde of small enemies drawn as flat pictures of a 3D model instead of skinned or VAT meshes. The model is captured once, at the game's
camera angle, from a few directions and in a few frames of each clip. At run time every enemy is one upright card that shows the cell for
its heading and clock. The idea is also called a billboard crowd; the first prototype (GKIT-107) used that name.

It fits a fixed camera, usually orthographic with a steep pitch, where an enemy covers about 20 to 40 pixels. It is optional: a game that
does not import `gk_impostor` compiles none of this code and loads none of its shaders. The format is
[formats/impostor.md](formats/impostor.md).

## From a model to a game

The whole path for a model `skel.glb` with the clips `walk`, `attack`, `hit` and `death`.

**1. Bake it** with the command, or from the build (step 2):

```bash
zig build impostor-bake -- skel.glb --out art/skel --scale 0.8 \
    --clip walk:8 --clip attack:8 --clip hit:4 --clip death:8
```

This writes `skel-color.png`, `skel-normal.png`, `skel.zon` (the manifest) and `skel.zig` (typed clip ids; it imports `gk_impostor` for the `Layout` type, so a module that uses it has that import). Without `--clip` every clip of
the model is captured with `--frames` frames each. Clips named `attack`, `hit`, `death`, `die`, `dead`, `hurt` or `spawn` play once and hold
their last pose; `--clip NAME:FRAMES:once|loop` says it explicitly.

**2. Or bake in the build**, next to `addSpriteSet` (the baker is built when the GabKit dependency has `.mesh = true`). The result is cached and rebakes when the model or any file it names changes:

```zig
const skel = gabkit.addImpostors(b, gabkit_dep, .{
    .name = "skel",
    .source = b.path("art/skel"), // the folder with skel.glb, its .bin and its textures
    .model = "skel.glb",
    .runtime = host_dep.module("gk_impostor"), // the generated module takes its Layout type from the game's own module
    .scale = 0.8,
    .clips = &.{ "walk:8", "attack:8", "hit:4", "death:8" },
});
exe.root_module.addImport("skel", skel.zig_module);
exe.root_module.addAnonymousImport("skel-color.png", .{ .root_source_file = skel.color });
exe.root_module.addAnonymousImport("skel-normal.png", .{ .root_source_file = skel.normal.? });
// A model with glowing parts: set `.emission = true` above, and add (`skel.emission` is null without it)
// exe.root_module.addAnonymousImport("skel-emission.png", .{ .root_source_file = skel.emission.? });
exe.root_module.addImport("gk_impostor", host_dep.module("gk_impostor"));
```

**On Android**, build the module over the host of each ABI, in `create_game`, and pass it as `.runtime` (and as the game's `gk_impostor`
import) instead of `host_dep.module("gk_impostor")`, which is the desktop one:

```zig
const impostor = b.createModule(.{
    .root_source_file = modules.gk_host.owner.path("impostor.zig"),
    .target = target,
    .optimize = optimize,
    .imports = &.{
        .{ .name = "gk_host", .module = modules.gk_host },
        .{ .name = "gk_impostor_layout", .module = modules.gk_host.import_table.get("gk_impostor_layout").? },
    },
});
```

**3. Load it and add the effect.** The effect holds the textures; the scene lists it and leaves the enemies out of `vat_instances`:

```zig
const skel = @import("skel");
const impostor = @import("gk_impostor");

var crowd = try impostor.ImpostorEffect.init(&drawer, .{
    .layout = skel.layout,
    .images = &.{
        .{ .kind = .color, .data = @embedFile("skel-color.png") },
        .{ .kind = .normal, .data = @embedFile("skel-normal.png") },
        // .{ .kind = .emission, .data = @embedFile("skel-emission.png") }, // only for a set baked with emission
    },
});
defer crowd.deinit(); // after drawer.wait()
try crowd.prepare(); // builds the pipelines now, so no frame does

var settings: impostor.Impostors3d = .{ .instances = &.{} };
```

**4. Describe the enemies each frame.** The game says where each one is, which way it faces, which clip it plays and for how long. The
clip is the index in `skel.layout.clips`, which `skel.Clip` names:

```zig
for (enemies, sprites) |e, *s| s.* = .{
    .position = e.pos,
    .heading = e.heading,
    .clip = @intFromEnum(skel.Clip.walk), // or attack, hit, death by the enemy's state
    .time = e.clock, // seconds in the clip; looping clips wrap, one-shots hold the last frame
    .scale = e.scale,
    .tint = e.status_tint, // frozen, poisoned: multiplies the albedo
    .flash = if (e.hit_timer > 0) .{ 1, 1, 1, e.hit_timer / 0.1 } else .{ 0, 0, 0, 0 }, // linear colour and amount
};
settings.instances = sprites[0..n];
const effects = [_]gpu.SceneEffect3d{crowd.effect(&settings)};
// Scene3d: .effects = &effects, and the enemies are not in .vat_instances.
```

To switch an enemy type back to meshes, list it in `vat_instances` and drop the effect: both read the same game state, so the choice can
change every frame (`crowd-demo --imp-ab` alternates them every two seconds).

## The baker

`zig build impostor-bake -- MODEL.glb|MODEL.gltf [options]` runs the asset baker on the model (mesh, skeleton, a vertex animation texture of
the chosen clips, the model's own textures) in a work directory that keeps the asset cache, then rasterises it on the CPU: no culling, a
z-buffer, 4 x 4 samples a texel. It uses the real materials and textures, with the renderer's metal and roughness response folded into the
albedo, so a baked enemy matches the 3D look.

| Option | Default | Meaning |
|---|---|---|
| `--out DIR` | `.` | Where the files go |
| `--name NAME` | the model's name | Names the files and the module |
| `--clip NAME[:FRAMES[:once\|loop]]` | every clip | Repeatable. The clip, its frames, and whether it holds its last pose |
| `--frames N` | 8 | Frames of a clip that names no count |
| `--directions N` | 8 | Facings around the model |
| `--pitch DEG` | 35 | The game camera's angle down from the horizon |
| `--ppm N` | 24 | Texels per metre: the sprite size |
| `--scale S` | 1 | The model's size as the game places it |
| `--no-normals` | normals on | Colour only: no normal texture, one light per sprite |
| `--alpha-cut C` | 0.25 | Coverage a texel needs to stay in the card, 0 to 0.5 |
| `--supersample N` | 4 | Samples per texel side |
| `--atlas-width N` | 1024 | Atlas width in texels |
| `--vat-fps N` | 30 | The rate the animation is sampled at (or the model's own `.import.zon`) |
| `--emission` | when the model glows | Always write `NAME-emission.png`, black if the model glows nowhere (what the build helper's `.emission = true` passes) |
| `--no-emission` | off | Add the glow to the albedo, so it takes the lighting (the baker before the emission map; the build helper's default) |
| `--sprite-frames DIR` | off | Also write plain lit frames and a `sprites.anim.zon` for `sprite-bake` ([anim.md](anim.md)) |

The same input gives the same bytes. The set has at most 16 clips.

**The model's own `MODEL.import.zon`** is kept: its `vat_clips`, `vat_once`, `vat_fps` and any other setting stay. The options only add what the file leaves out. A
`--vat-fps`, `--clip` or `once|loop` that the file sets differently stops the bake with a message naming the setting, so nothing is ignored silently.

**Glowing parts.** A material with an emissive colour or texture (a lantern, eyes, a magic sword) used to be added to the albedo, so
the lighting dimmed it and it went dark at night. By default the baker now writes it to its own `NAME-emission.png` instead, and takes it out of the
colour atlas. The runtime adds that texture after the lighting, so the glow keeps its brightness in the dark, and the hit flash and the
distance fog still cover it. A model without emissive materials bakes exactly as before and has no emission texture. **A model that does
glow bakes to different colour bytes** (its glow is no longer in the colour atlas), so rebake and load the emission texture with it
(`.{ .kind = .emission, ... }` in `Atlas.images`); an older runtime ignores the texture and draws the set without the glow. The emission is clamped to 0..1 and stored with gamma 2.2 like the
colour. `gabkit.addImpostors` keeps the old behaviour unless `.emission = true`, because a build cannot know whether the model glows; then
`skel.emission` is the file, and it exists even for a model that does not glow (black). The plain frames of `--sprite-frames` carry the glow.

**Thin parts.** A sword or an antenna is thinner than a texel at 16 texels per metre, and a plain alpha test at 0.5 drops it. The baker
keeps the true coverage of each texel (the share of its samples the model covers) and rescales it so that the runtime's test at 0.5
passes a texel that reaches `--alpha-cut`; empty texels next to the model repeat its colour, so a linear fetch at an edge reads no
black. The default sprite size is 24 texels per metre for the same reason. `--alpha-cut 0.5 --ppm 16` reproduces the prototype's look.

## At run time

`ImpostorEffect` is an environment effect on the renderer's public 3D hooks (`gpu.hooks3d`), as `gk_env3d` is. It draws inside the scene's
main pass, in two instanced draws however many enemies there are: the ground shadows first, then the sprites.

- **Records.** Each enemy is a 32-byte record (position, scale, heading, clock, clip, tint, flash). The effect appends them to the
  frame's effect storage (`PayloadWriter.storage`), which the renderer uploads with the rest of the frame and hands back as
  `PassParams.effect_storage`. Enemies whose card (a sphere around it, with the shadow inside) is outside the view frustum are dropped on the CPU, so a large card or a zoomed-in camera does not pop at the edge.
- **Facing and frame.** The vertex shader picks the direction nearest to the heading relative to the camera, and the frame from the clip's
  clock. With `blend_directions` it picks the two directions the heading lies between instead and the fragment shader mixes them by the
  angle, weighted by each cell's coverage so an empty texel adds no colour and the normal is mixed and renormalised. It reads the colour and normal textures twice (4 reads instead of 2), so it costs a little more for each card pixel;
  a fast turn shows a faint double image. Eight directions or more look best. The card is upright, turns about Y toward the camera and is pushed toward it by `depth_bias` so the feet clear the ground.
- **Light.** Once per enemy in the vertex stage: the hemisphere ambient, the sun (no shadow) and the clustered point and spot lights, as a
  sum and a luminance-weighted mean direction. With `normal_map` (the default) the fragment shader turns the baked normal to the world
  and dots it with them; without it, one flat light per card, scaled by `flat_gain`.
- **Emission.** A set with an emission texture adds it to the lit colour (one more read, mixed by the same angle when blending). It is not
  lit and not tinted, so a glow stays bright at night; the flash and the fog still cover it.
- **Flash and tint.** `Impostor.flash` mixes the lit enemy toward a colour after lighting, as the mesh shaders do. `tint` multiplies the albedo.
- **Fog.** The scene's classic distance fog (`Scene3d.distance_fog`) applies per enemy, at the card's centre, with the same curves and
  encoding as the meshes. The shadow fades with it. Volumetric fog is not applied.
- **Shadow.** A soft dark disc under each enemy (`shadow`, `shadow_strength`, `shadow_radius`), blended on the ground, no shadow map. The same idea for meshes and cards is `Scene3d.blob_shadows` and `crowd_blobs` ([3d.md](3d.md#blob-shadows)); an impostor crowd keeps its own disc and needs neither. In a crowd that is meshes near and impostors far, set `crowd_blobs` to `.{ .radius = .{ shadow_radius, shadow_radius }, .opacity = shadow_strength, .softness = 0.7 }` so the two discs match across the change.

To see it: `zig build crowd-demo -- --impostors` from `host/` (also `--imp-ab`, `--imp-haze`, `--imp-states`, `--model FILE.glb`). The checks are
`zig build test-impostor` in `host/` (pixels) and `zig build test-impostor-bake` (the baker).

## Cards or models by size on screen

The game keeps one flag for each enemy and builds both lists (enemies as cards in the effect's `instances`, the rest in `vat_instances`).
Two helpers choose the flag with a dead zone, as Unity's LOD group fade and Godot's visibility range margin do, so an enemy
near the line does not flicker between the two:

```zig
const px = impostor.screenHeight(camera, world_height_px, e.pos, skel.layout.top * e.scale); // pixels tall on the screen
e.card = impostor.useCard(px, e.card, .{ .below_px = 48, .margin_px = 8 }); // card below 40 px, model again above 56 px
```

`screenHeight` projects the feet and the head with the camera and takes the vertical gap, so give it the height of the target the scene
draws into (`Drawer.worldPixels`) and the unit's height in metres. `useCard` is a pure function: nothing is stored here. Under an
orthographic camera every unit is the same size, so the choice changes with the zoom, not with the distance. `screenHeight` is meant for tilted cameras, where the distance changes a unit's size; a top-down camera shows every unit at the same size, so it always gets cards.

## Limits

- A scene that holds only impostors draws nothing: the renderer runs no pass for a scene with no draws of its own, so keep a mesh (the ground) in it.
- No sun or lantern shadow is received, no AO and no depth of field input: the card writes depth like a mesh, at the card's depth.
- The light is gathered once per enemy. A lantern close to one side shades the whole enemy by one direction; the normal map only adds
  detail inside it.
- Facings are quantised to `directions`, and frames to the clip's frame count. An enemy turning slowly pops between cells unless `blend_directions` is on (frames still pop).
- Not built yet: a tight outline mesh instead of the whole card, depth per pixel for correct overlap, and hemi-octahedral views for props.
- The fog is one amount per enemy, from its centre.
- The cluster cell lookup in the vertex shader assumes SDL's flipped Vulkan viewport. Verified on NVIDIA, lavapipe and a Mali-G57. The
  Metal shaders are generated and patched for the new bindings (`host/scripts/shaders.sh`) but have not run.
- On a Mali-G57 the gain is modest: 1,000 enemies with 26 lights and bloom at 720x1600 take 43.3 ms as cards (with their ground shadows)
  and 50.7 ms as vertex-animated models (without), 37.7 and 43.1 ms of it on the GPU. Drawing the rest of the scene costs far more. Those are the 0.1.3 numbers from an
  earlier device-run build, so they are not comparable with the next bullet: the 2026-12-06 scene gives cards 36.4 and models 39.1 ms of GPU time, 1.3 and 4.0 ms lower, and the
  cards-to-models gap is 2.7 ms against 5.4 ms. The two runs were not repeated on one build, so the cause of the difference is not known; compare the figures within one run only.
- The cost of `blend_directions` and of the emission texture on a Mali-G57 (720x1600, 2026-12-06, the [device run](host.md#device-runs) phone scene: 1,000 cards, 26 lights, bloom, an
  8-direction set, the crowd turning; mean of 2 alternating runs): cards without either take 36.4 ms of GPU time, `blend_directions` 36.9 (+0.5 ms; the 3D pass +0.8), the emission texture 36.2
  (no change beyond noise; the 3D pass +0.1) and both 37.1 (+0.7 ms; the 3D pass +1.4). The same crowd as vertex-animated models takes 39.1 ms, so blending and emission together
  give back about a quarter of what the cards save. Run to run the whole frame moves by 0.4 ms, so the 3D pass, which reads the same either way, is the steadier number.
- The atlas has the same size for one enemy or a thousand. A set of 5 clips of 8 frames from 8 directions at 24 texels per metre is
  1008 x 1311 texels, 5 MiB a texture in memory, 0.5 s to bake.

The format reserves room for later work, so a set written today stays readable: a version, a list of textures (emission and depth are
named; emission is drawn, depth is not), a per-cell outline for tighter cards, and a hemi-octahedral view layout for props seen from many angles.
