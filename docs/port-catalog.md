# GabCore → GabKit port catalog

One entry per GabCore system: what it does, how big it is, what GabKit does with it, and what it costs. It is
the menu for choosing what to port first. The rules behind every verdict are in [architecture.md](architecture.md):
**game logic is Zig, or C# on GabKit.Mono for existing C# games**, and **async is for I/O only**.

Source: GabCore (`Hexpion/GabCore`) at `d1935e7e` on `feat/hex-collections`, read in the local checkout
`~/ws/snkrx-deps/GabCore`. Sizes are non-test C# lines; "+N tests" counts test lines. Surveyed 2026-11-18.

The host also provides [Dev tools](devtools.md), an opt-in GabKit module for reflected settings, typed console
commands, agent control and frame profiling.

## How to read an entry

- **Verdict** is one of:
  - **Port**: rewrite in Zig, same behaviour.
  - **Redesign**: keep the purpose, change the shape (usually to remove async or C#-only machinery).
  - **Comptime**: a Roslyn generator that becomes an ordinary comptime function.
  - **Optional**: presentation policy, useful only if several hosts must behave the same.
  - **Host**: belongs to each host, not GabKit.
  - **Drop**: not needed in Zig.
- **Effort** is a rough size for a careful port with tests:
  - **S**: under a day.
  - **M**: a few days.
  - **L**: one to two weeks.
  - **XL**: more.

  Effort is quoted twice: *native* (GabKit's own formats) and *+compat* (byte- or bit-exact with GabCore data,
  see architecture §7).
- **Used by** names the two known consumers:
  - **snkrx** uses it today. Under rule 1, snkrx's `Logic`/`Meta` and its 96 content behaviours would move to
    Zig.
  - **resss02** has it in its planned module list (Task Specs Hub, project RS02: `technical/resss02-technical.md` §2.3).

## Summary

| # | GabCore system | Size | Verdict | Effort (native / +compat) | snkrx | resss02 |
|---|---|---:|---|---|:-:|:-:|
| A1 | Foundation | 1.1k | Port | S / S–M | ● | ● |
| A2 | Lifecycle + StaticCleanup | 0.5k | Drop | – | ○ | ● |
| A3 | Async | 20 | Drop | – | | ● |
| A4 | Collections | 0.5k | Drop (→ std) | – | | ● |
| A5 | HexCollections | 11.4k | Drop (→ std) | – / M | ● | ● |
| A6 | NestedEnum | 0.1k | Optional | S | | |
| A7 | Utilities | 3.7k | Port subset | M | | ● |
| A8 | Core/Utility leftovers | 6.1k | Port subset | S–M | | |
| A9 | HashProfileGenerator | 1.0k | Comptime | S–M / M | ○ | |
| B1 | Stats | 3.7k | Port | M / L | | ● |
| B2 | Resources | 0.6k | Port | S | | ● |
| B3 | AttributeSystems v1 | 0.5k | Drop | – | | |
| B4 | RandomGenerators | 1.8k | Port | M | ○ | ● |
| B5 | StageEventSystems | 0.7k | Redesign | S–M | | |
| B6 | StateMachine | 0.3k | Redesign | S–M | | ● |
| B7 | Sequencing (+ClipDataGenerator) | 2.1k | Port subset | M / L | ○ | ● |
| B8 | CardHand | 2.1k | Optional | S (model) / M | | |
| B9 | Badges + Trie | 1.7k | Port | S–M | | ● |
| C1 | Config blob runtime | 1.2k | Port | S–M / M | ● | ● |
| C2 | TypedConfig (baker + generator) | 10.5k | Redesign | L / XL | ● | ● |
| C3 | GConst | 2.7k | Redesign | M / M–L | ● | ● |
| C4 | LiveApply | 1.1k | Port later | M | | ● |
| C5 | ConfigWorkbench | 2.1k | Later | L | | |
| C6 | TypeBinder | 1.2k | Comptime | S–M | ● | ● |
| C7 | DataGenerator | 0.7k | Comptime | S | | |
| C8 | Runestone (saves) | 4.1k | Redesign | L / +L | ● | ● |
| C9 | Database / Rune (legacy saves) | 2.6k | Drop | – / M (reader) | | |
| C10 | QueuedCallbackGenerator | 0.8k | Drop | – | | |
| C11 | UiContract | 2.1k | Host | – | | |
| C12 | [Localization](loc.md) (GLocalizer + generator) | 1.5k | Built in GabKit (new design) | M | ● | ● |
| C13 | CodeGeneration emitters | small | Drop | – | | |
| D1 | HostPolicies | 1.4k | Optional | S–M | | ● |
| D2 | Navigation | 1.5k | Optional (core only) | M | | ● |
| D3 | TooltipSystem | 0.7k | Optional (core only) | S | `ui_policy.tooltip.Tracker` (dismissal rules, U4d) and the U12 global tooltip: `ui_policy.tooltip_session` (`Session`, relation `Resolver`, `place`) with the `Controls` glue | [ui-stack.md](ui-stack.md) "Global tooltip (U12)" |
| D4 | GInputManager | 0.5k | Optional (core only) | S | | |
| D5 | Motion | 0.6k | Optional (math) | S / M (tween) | `gk_motion`: easing table, paths and the `Motions` bank (U10) | [motion.md](motion.md) |
| D6 | ResourceManager | 2.0k | Optional (cache core) | S–M | | |
| D7 | GParticle | 1.9k | Port lease pool only; particles are new ([particles.md](particles.md)); named custom spawn-shape and over-lifetime-modifier hooks ([hooks](particles.md#hooks)), and a material on the instanced particle layer ([host.md](host.md#particle-layer-materials)) | M | | |
| D8 | [Frame-by-frame sprites](anim.md) | – | Built in GabKit | – |  |  |
| D9 | [Unified asset bake](assets.md) (Addressables / asset pipeline) | – | Built in GabKit (new design); hot reload (A3 of the engine roadmap: [watcher, per-kind reload, `gk-ctl push`](assets.md#hot-reload-a3)) built behind `-Dasset-hot-reload` | – |  |  |
| D10 | [Sprite materials](host.md#sprite-materials) (shader plus a parameter block per sprite or layer) | – | Built in the host (R2): built-ins flash, tint, outline, dissolve, palette swap and grayscale on one uber shader; custom shaders in the consumer's own repo through `host/scripts/shaders.sh --material` and the `addMaterialShader` build helper (ABI-checked at registration); batched by material | – |  |  |
| D11 | [Render targets and post-processing](host.md#render-targets-and-post-processing) (URP Volume bloom, colour adjustments, vignette; a world/UI layer split) | – | Built in the host (R3): a scaled world target, a dual-filter bloom chain, a strip-LUT grade, vignette and flash fused into one final pass, quality tiers off/low/medium/high with a per-GPU default pick, `post_passes` in the profiler; the UI draws after the chain, crisp. RGBA8 targets; MSL unverified; Mali cost is an estimate until the Redmi run | – |  |  |
| D12 | [2D lighting](host.md#2d-lighting) (URP 2D lights: ambient, point and sprite lights, a normal-mapped material) | – | Built in the host (R4): a low-resolution RGBA8 light target (RGBA16F with HDR) cleared to the ambient, additive point lights (one draw per row) and sprite lights, multiplied onto the world as a run of the world pass at the lights layer's place (layers after it are emissive and still bloom; before bloom, with post at every tier), quality tiers off/low/medium/high, a normal-mapped R2 material at `high`, `light_passes` and `lights` in the profiler. X8 adds the light contributor hook and opt-in point-light shadows (one polar atlas, 32 shadowed points, tiered filtering). Lavapipe measured; Metal and phone GPU timings pending | – |  |  |
| D13 | [3D mesh asset and bake](3d.md) (`GKMS`, glTF through cgltf and meshoptimizer in `gk-asset-bake`) | – | Built in GabKit (G3-1, new design): static meshes with a kept node hierarchy, generated normals and MikkTSpace-compatible tangents, vertex cache, overdraw and fetch passes, per-primitive materials, bounds; format [mesh.md](formats/mesh.md). Skins and animation are D16; the BC7 texture kind is later; the GPU path is D15 | – |  |  |
| D14 | [3D maths and scene core](3d.md#module-gk_scene3d) (`gk_scene3d`) | – | Built in GabKit (G3-1, new design): Vec3/Vec4/Quat/Mat4/TRS, perspective and ortho cameras (reversed-Z, Vulkan and Metal clip space, project and unproject), frustum culling, ray tests, a fixed-capacity node table. Headless; the host layer is D15 | – |  |  |
| D15 | [3D renderer](3d.md#renderer) (`Layer.scene3d`, `Drawer.loadMesh`, host shaders `pbr*` and `billboard*`) | – | Built in GabKit (G3-1 phase 2, new design): a scene is a depth-tested pass in the frame graph (primary target, `post_world`, offscreen), metal-rough PBR with one sun and a flat or hemispheric ambient, alpha modes opaque, mask and blend, CPU frustum culling with sorted, instanced draws, depth-tested billboards, and UI 3D views through the `view3d` node property. 2D frames are byte-identical and build nothing. No shadows or IBL; animated meshes are D17 | – |  |  |
| D16 | [3D skins and skeletal animation](3d.md#animation-g3-2-phase-1) (`GKMS` v2 skins, `GKAN` container, `gk_anim3d` over ozz-animation) | – | Built in GabKit (G3-2 phase 1, new design): glTF skins and animations bake to a version 2 mesh plus a `GKAN` skeleton/clip container (ozz offline builders, optimiser, additive clips); the runtime samples, blends up to 64 layers (additive included), runs local-to-model and writes skinning matrices in GKMS joint order with no allocation per evaluation; formats [mesh.md](formats/mesh.md), [anim3d.md](formats/anim3d.md). CPU only; the GPU side is D17, IK is later | – |  |  |
| D17 | [GPU skinning and VAT crowds](3d.md#gpu-skinning-and-vat-crowds) (`Instance3d.skin`, `pbr-skin.vert`, `GKVT`, `Drawer.loadVat`, `Scene3d.vat_instances`, `pbr-vat.vert`, `crowd-demo`) | – | Built in GabKit (G3-2 phase 2, new design): GKMS v2 skinned primitives draw through a second vertex stream (4 influences, 8 or 16 bytes) and a per-frame palette storage buffer that grows only at the frame boundary, normals and tangents skinned, bounds from the joint-placed box plus a margin, an instance without a usable palette draws the bind pose through the static pipeline, one instance per skin of a multi-skin model (static primitives ride on skin 0), skinned instances of one mesh still batch; `gk-asset-bake` bakes an opt-in `GKVT` vertex-animation texture ([vat.md](formats/vat.md)) (skinned primitives and rigid ones on a joint's node, in a storage buffer) that `Scene3d.vat_instances` draws instanced with a clip, time and optional second clip per unit (1000+ units in a handful of draws, per-instance clip-box culling); static 3D output is byte-identical. Verified on lavapipe and one RTX 3060; Metal, Mali and Adreno untested; no compute skinning (a hero is skinned again for each shadow view it casts into: [D18](3d.md#lights-and-shadows-g3-3)) | – |  |  |
| D18 | [3D lights and shadows](3d.md#lights-and-shadows-g3-3) (`Scene3d.lights`, `Scene3d.shadows`, `Light3d`, `Shadows3d`, `host/src/gpu/lights3d.zig`, `pbr-lit*.frag`, `shadow*.frag`, `crowd-demo --night`) | – | Built in GabKit (G3-3, new design): clustered-forward point and spot lights (16 x N x 24 froxels, linear slices for ortho and exponential for perspective, CPU assignment in two passes, 1,024 lights and 48 per cluster with overflow counted, a smooth range falloff, HDR intensities) looped by the static, skinned and VAT PBR paths; cascaded sun shadows (1 to 4, tight light-space fitting for an orthographic camera, texel snapping, 3x3 PCF with receiver-side normal and depth bias, static, skinned and VAT casters culled in light space); a shadow atlas created ahead of time for a fixed budget of shadowed spots (tiles) and points (cube faces), over-budget lights drawn unshadowed and counted; a scene with no lights and no shadows renders byte-identically; light and shadow stats; `crowd-demo --night` and `lights-bench` (1,200 units + 202 lights + 3 cascades + a shadowed lantern: 0.62 ms render CPU, 1.39 ms through GPU on an RTX 3060). Verified on lavapipe and one RTX 3060; Metal, Mali and Adreno untested; billboards unlit; no contact or soft shadows | – |  |  |
| D19 | [3D volumetric fog](3d.md#volumetric-fog-g3-4) (`Scene3d.fog`, `Fog3d`, `FogModulation`, `Drawer.prepareFog`, `fog-inject.comp`, `fog-integrate.comp`, `pbr-*fog*.frag`, `lights-demo --fog`) | – | Built in GabKit (G3-4 phase 1, new design): Frostbite-style froxel fog in a screen-aligned 3D grid (physical viewport / 12 px, 64 slices; low, medium, high; sized from the world target the scene renders into), RGBA16F volumes; two compute passes (inject and light each froxel from base density, height falloff, deterministic animated hash noise and an optional world-rectangle modulation texture, lit by the sun with its cascaded shadow, every G3-3 cluster light with its atlas shadow, ambient and Henyey-Greenstein; integrate each column front to back) between the shadow atlas pass and the colour pass; every static, skinned, VAT and billboard fragment applies `color * T + S` from the integrated volume; temporal reprojection with a Halton jitter from the frame count and `history_reset`; `Scene3d.fog = null` is byte-identical to before; one fogged scene per frame (a second is counted in `fog_refused`), a device without RGBA16F storage volumes or compute draws unfogged (`fog_unsupported`); the G3-5 interaction field plugs in as the modulation texture. Verified on lavapipe and one RTX 3060; Metal, Mali and Adreno untested; cleared (sky) pixels get no fog; no fog on UI 3D views | – |  |  |
| D20 | [3D ambient occlusion](3d.md#ambient-occlusion-g3-4-phase-2) (`Scene3d.ao`, `Ao3d`, `AoQuality`, `Drawer.prepareAo`, `ao.frag`, `ao-blur.frag`, `pbr*-ao*.frag`, `crowd-demo --ao`) | – | Built in GabKit (G3-4 phase 2, new design): GTAO after Jimenez et al. 2016 and the structure of XeGTAO (MIT; its notice is an open item in 3d.md Libraries) over the scene's own depth: a depth-only prepass of the opaque and alpha-tested draws, a horizon search (2 x 3 to 6 x 8 slices x steps, interleaved-gradient rotation, normals from the nearer neighbour depth, edge-safe at the viewport border), a bilateral blur along x (7 taps) and a bilateral upsample and blur along y (the 2 x 2 nearest occlusion texels fetched and weighted by the full-resolution depth at their source pixels, so a silhouette is respected in both axes) into the full-size texture at half resolution (default); the prepass pipelines cull like the colour pass's variants (the shadow casters' do not); the occlusion variants are built only for the target formats the scene draws into, into a full-size R8 texture that eight `pbr*-ao*` fragment variants multiply into the **ambient term only** (the sun and lights are untouched) before the fog is applied; orthographic and perspective cameras; `Scene3d.ao = null` is byte-identical to before; one occluded scene per frame (`ao_refused`); measured on an RTX 3060 at about 0.4 ms of GPU and 1.0 MB for the crowd night scene; blended draws and billboards neither occlude nor receive it; no temporal filter; Metal, Mali and Adreno untested | – |  |  |
| D21 | [3D depth of field](3d.md#depth-of-field-g3-4-phase-2) (`Scene3d.dof`, `Dof3d`, `DofFocus` lens, band and plane, `Drawer.prepareDof`, `dof.frag`) | – | Built in GabKit (G3-4 phase 2, new design): a gather blur of the HDR world colour as a post chain pass after the scene and fog and before bloom and the tonemap (a `post_world` bracket is required), by a signed circle of confusion from the scene's kept depth: the physical thin-lens formula for a perspective camera, a screen band (orthographic tilt-shift) or a distance to a world plane, 12, 24 or 48 golden-angle taps, no halo bleeding (a sharp foreground never takes a blurred background, `near_spread` opts into the reverse); `Scene3d.dof = null` is byte-identical to before; one DOF scene per frame; about 0.3 ms of GPU and 8.2 MB for the crowd night scene on an RTX 3060; no bokeh shapes, no highlight weighting; Metal, Mali and Adreno untested | – |  |  |
| D22 | [Effekseer soft particles with scene depth](effects.md#soft-particles) (`Scene3d.soft_particles`, `Drawer.prepareSoftParticles`, `efk.Manager.setSceneCamera`, `Effect.setSoftDistance`) | – | Built in GabKit (G3-4 phase 2): the 3D scene keeps its depth in a dedicated texture and the Effekseer layers after it fade soft particles with Effekseer's own shader code (`SetDepth`, the camera's reconstruction parameters, the background texture style flipped for the Vulkan-clip camera); without the flag an effect layer is byte-identical to before; the `host-efk` tests and `efk-demo --soft` verify the fade; the opaque depth only; Metal, Mali and Adreno untested | – |  |  |
| D23 | [3D classic distance fog](3d.md#distance-fog-g3-4-phase-3) (`Scene3d.distance_fog`, `DistanceFog3d`, `Clear.fog`, `classic-fog.glsl`, `crowd-demo --classic-fog`) | – | Built in GabKit (G3-4 phase 3, new design): the console fog as a uniform branch in the existing pbr and billboard shaders (no new pipeline, nothing to pre-warm, no compute; a scene without it is byte-identical); linear, exp and exp2 curves normalised to reach the full amount exactly at `end`, planar depth or radial distance (an orthographic camera degrades radial to depth), `max_opacity`, optional per-vertex evaluation (a varying); applied to static, skinned and VAT meshes (opaque, mask and blended, lit and unlit) and billboards after lighting, AO and the volumetric fog (`mix(c, color, f)`, blended draws keep their alpha); `Clear.fog` clears to the fog colour encoded as the shaders encode it (8-bit sRGB, HDR gamma 2.2, linear output), so the horizon is seamless through the tonemap, grade and pixel-art posterize; any number of scenes per frame, kept on UI 3D views; the fallback where the volumetric fog is unsupported; field, forest, retro (240 px, posterize and Bayer, per-vertex) and isometric demos with `--check`, `--shot`, `--video`; Metal, Mali and Adreno untested | – |  |  |
| D24 | [3D interaction field](3d.md#interaction-field-g3-5a), optional module `gk_env3d` ([hooks](3d.md#environment-module-hooks); `env3d.Field3d`, `FieldConfig3d`, `FieldParams3d`, `FieldCapsule3d`, `FieldDisc3d`, `FieldBurst3d`, `FogModulation.carved`, `shaders/env3d/field-sim.frag`, `field-debug.frag`, `crowd-demo --field`, `--field-showcase`) | – | Built in GabKit (G3-5 phase a, new design; review fixes: substeps up to four passes a frame, stamp culling, commit-on-record): a world window (24 m, 256 texels by default) that follows a point, snapped to whole texels, holding R = carved (0 rest, 1 cleared, below 0 piled) and GB = velocity in uv/s in an RGBA16F ping-pong pair with the alpha reserved for later channels; up to four fragment passes a frame, one in the usual case (no compute, no storage texture) runs the shallow-water sim of OrdinaryCicada's CC0 Godot ground fog (continuity, pressure, advection, damping, diffusion, vorticity confinement) with up to 64 capsule, disc and burst-ring stamps a step (fixed buffer, overflow counted); stepped by a `Layer.external` before the scene; the volumetric fog reads it as `1 - carved` through `FogModulation.carved` with no copy, and a ground fog reads the same texture and rect; 0.042 ms at 256 (one pass) and 0.276 ms at 512 (two passes at 60 fps) on an RTX 3060; no body-mask camera, ripples, snow, wetness, rain or water yet; Metal untested; moved out of the renderer into `gk_env3d` (2026-11-26), only `FogModulation.carved` and the `fog-inject.comp` mode 2 read stay in the core | – |  |  |
| D25 | [3D ground fog](3d.md#ground-fog-g3-4d), optional module `gk_env3d` (`env3d.GroundFogEffect` in `Scene3d.effects`, `env3d.GroundFog3d`, `shaders/env3d/ground-fog.glsl`, `crowd-demo --ground-fog`) | – | Built in GabKit (G3-4d, third design): a port of OrdinaryCicada's CC0 "Cheap Interactive Ground Fog": a displaced grid mesh following the player, noise hills lit as a surface, opacity from the view-ray length to the scene depth (fake volume), a disturbance slot for a simulation and static carvers; its own pipeline, no change to the surface shaders; an effect of `gk_env3d` through the renderer's scene-effect hooks (the renderer does not import it). | M | | |
| D24 | [3D interaction field](3d.md#interaction-field-g3-5a) (`Field3d`, `FieldConfig3d`, `FieldParams3d`, `FieldCapsule3d`, `FieldDisc3d`, `FieldBurst3d`, `FogModulation.carved`, `field-sim.frag`, `field-debug.frag`, `crowd-demo --field`, `--field-showcase`) | – | Built in GabKit (G3-5 phase a, new design; review fixes: substeps up to four passes a frame, stamp culling, commit-on-record): a world window (24 m, 256 texels by default) that follows a point, snapped to whole texels, holding R = carved (0 rest, 1 cleared, below 0 piled) and GB = velocity in uv/s in an RGBA16F ping-pong pair with the alpha reserved for later channels; up to four fragment passes a frame, one in the usual case (no compute, no storage texture) runs the shallow-water sim of OrdinaryCicada's CC0 Godot ground fog (continuity, pressure, advection, damping, diffusion, vorticity confinement) with up to 64 capsule, disc and burst-ring stamps a step (fixed buffer, overflow counted); stepped by a `Layer.external` before the scene; the volumetric fog reads it as `1 - carved` through `FogModulation.carved` with no copy, and a ground fog reads the same texture and rect; 0.042 ms at 256 (one pass) and 0.276 ms at 512 (two passes at 60 fps) on an RTX 3060; no body-mask camera, ripples, snow, wetness, rain or water yet; Metal untested | – |  |  |
| D25 | [3D rain](3d.md#rain-g3-5b) (core: `Scene3d.wet`, `Wet3d`, `Instance3d.occluder`, the occlusion map, `Drawer.prepareOcclusion`, `Drawer.setMeshPorosity`, `wet3d.zig`, the `draw_in_pass` hook; `gk_env3d`: `RainEffect`, `Rain3d`, `Flash3d`, `flashLighting3d`, `src/env3d/rain.zig`, `shaders/env3d/rain*.vert`, `rain*.frag`, `splash.vert`; `crowd-demo --rain`) | – | Built in GabKit (G3-5 phase b; the streaks and splashes are the optional `gk_env3d` module, drawn in the scene's pass): a scene-level wetness every lit PBR surface reads (darker albedo, lower roughness, stronger specular; per-material porosity), world-noise puddles (flat, near-mirror, sky and light reflections) with ripples, a persistent top-down occlusion depth map of `occluder` instances, renderer-owned and drawn through the shadow caster path before the main pass, one per frame (roofs stay dry), procedural GPU rain streaks and splash rings (no vertex data, a hash of the index and the clock on a world-fixed lattice that follows the camera, lit by the sun, the ambient and the two brightest point lights), up to four game-placed pools (`Wet3d.pools`), a lightning flash envelope and light helper the game schedules; ortho and perspective; Metal untested |  |  |
| D26 | [Touch controls](touch.md) (`gk_touch`: `Pad`, `Layout`, `Viewport`; floating and fixed sticks, tap, hold and aim buttons) | – | Built in GabKit (GKIT-68, new design; fed by `Event.finger`) | M | | ● |
| E1 | [Server / CAS auth](auth.md) | 6.5k | Built in GabKit (new design) | L | | ● |
| E2 | [IAP (Purchasing)](store.md) | 1.1k | Built in GabKit (new design) | M | | ● |
| E3 | [Ads](ads.md) | 0.5k | Host (Android MAX glue built; iOS to port) | – | | |
| – | GAudio, Core/UI, AddressableExtensions, Core/FSM, Core/Physic, CrystalFramework, Core/Editor, Core/TypeBinder, Doozy, Plugins | ~8k | Host / Drop | – | | |

● direct use, ○ build-time or one small piece only.

---

## A. Foundation tier

### A1. Foundation — Port (S / S–M)

- **Source:** `Foundation/Runtime/` (1,085 lines, +337 tests, `foundation-golden.json`).
- **What it does:**
  - `Result`/`Result<T>`/`Result<TError,TValue>`/`MessageResp` (a string message means error).
  - `StateRandom`: the replay RNG. It is .NET's legacy Knuth subtractive `System.Random`, with seed and draw
    count serialised and restored by replaying draws.
  - 32-bit FNV-1a hashing (`FnvHash`, plus attributes for A9).
  - `BitOps` (bit packing with a count header), saturating `MathHelpers`.
  - `Defer` (pooled arrays) and `FoundationDiagnostics` (host-installed assert/log hooks).
- **GabKit shape:**
  - Errors are Zig error unions inside, `gk_status` codes at the boundary, and a per-context
    "last error detail" buffer for messages. The `Result` class hierarchy goes away.
  - The RNG is GabKit's own, with its algorithm copied into GabKit, not taken from `std.Random`, so a std
    upgrade cannot change replays. The state is a fixed `extern struct` that is saved as-is, so resuming mid-run
    is a memcpy, not a replay of N draws. (Open decision 2 below.)
  - Hashing uses `std.hash.Fnv1a_32`/`Fnv1a_64` with explicit little-endian encoders for int, bool and enum
    values.
  - Bit operations use `@popCount`/`@ctz`/`@clz`. Saturating math uses `+|`/`*|`, and `RoundToMultiple` uses
    `@divTrunc`.
  - `Defer` becomes `defer` plus an allocator. Diagnostics become `std.log` with a custom `logFn` and a
    comptime-gated assert.
- **Exact only in compat mode:**
  - The Knuth subtractive generator (seed array of 56, `MSEED=161803398`, `|seed|` with `int.MinValue` mapped
    to `int.MaxValue`, `Sample() = draw/int.MaxValue`, the two-draw large-range path).
  - The pinned `GetDeterminismHash` values (-1790784069 for seed 17).
  - The `BitMaskInt32(n)` quirk, which sets n+1 bits, and the `BitMaskInt64` 32-bit-shift bug.
- **Used by:** everyone. snkrx uses `Result` in about 55 files, `StateRandom` in the sim and feel code, and
  FNV-1a 64 over config blobs.

### A2. Lifecycle + StaticCleanup generator — Drop

- **Source:** `Lifecycle/Runtime/` (99) plus the `Analyzer/Project~/StaticCleanup` generator, analyzer and
  audit tool (388).
- **What it does:** forces every C# static to declare a reset/clear/dispose/preserve policy, then generates
  handlers. These exist because Unity's Enter Play Mode skips the domain reload and leaves stale statics behind.
- **Why it goes:** GabKit has no hidden statics. State lives in explicit contexts (`gk_runtime`, `gk_world`) with
  `init`/`deinit`. If GabKit ever supports a hot-reloaded game library, an ordered list of `*const fn () void`
  callbacks (about 50 lines) covers it.

### A3. Async — Drop

- **Source:** `Async/Runtime/` (20): `IAsyncInitializable`, `IAsyncSetup<T>`, the UniTask helpers.
- **Why it goes:** rule 2. Initialisation is `init(allocator, …) !Self`. Loading that needs I/O is a ticket
  backed by `io.async` (architecture §5).

### A4. Collections — Drop (→ std)

- **Source:** `Collections/` (527): a vendored `OrderedDictionary`, which GabCore never actually uses, and
  `ManagedListPool<T>`, a GC-avoidance list pool.
- **Replacement:** `std.ArrayHashMapUnmanaged` (insertion-ordered) for ordered maps. Arena or scratch allocators
  replace the pool.

### A5. HexCollections — Drop (→ std) (– / M)

- **Source:** `HexCollections/` (11,413, +4,883 tests, 208 tests). It is a clean-room, engine-free copy of
  Unity's `com.unity.collections`: allocators, Native/Unsafe lists, hash maps, queues, streams, bit arrays, text,
  `FixedString{32..4096}Bytes`, `FixedList{32..4096}Bytes<T>` and xxHash3. About 2.4k lines are hand-maintained
  copies of the same type at different sizes.
- **Why GabCore needs it:** a config blob is raw bytes of unmanaged structs, read without copying and usable from
  Burst. A C# `string` is a GC reference, so it cannot sit inside such a struct. `FixedString32Bytes`, which
  stores the bytes inline with a hard size cap, is the workaround. The rest of the package exists so Burst code
  can have lists and maps without the GC.
- **Zig has no managed/unmanaged split.** A string is `[]const u8`, a pointer plus a length, and it can point
  anywhere, including into the loaded blob. Nothing is copied, nothing is allocated, and there is no 29-byte cap.
- **Strings in GabKit config:**
  - **On disk,** a string field is `StrRef = extern struct { off: u32, len: u32 }` into the blob's string pool
    (C1 already has one).
  - **At runtime,** `table.str(row.name)` returns a `[]const u8` that points into the blob. It is valid while the
    blob stays loaded; a reload invalidates it, the same rule as the config columns.
  - **Keys never need a string at runtime.** The baker turns `"M01001"` into a dense `u32` row id. For keys that
    code names directly, it also generates an `enum(u32)` (for example `Summon.M01001`). Lookups compare
    integers. The text stays in the pool only for debug output and error messages.
  - **References between tables** (`"summon": "M01001"`) become row ids at bake time, so a broken reference
    fails the bake instead of the game.
- **Where an inline string still helps:** a record that is copied by value and must not hold a pointer, such as
  an `extern struct` handed to the host over the C ABI or a fixed-layout save record. `FixedString(N)` (a length
  plus `[N]u8`, about 40 lines) is written when the first such case appears. It is not a wave-1 item.
- **Everything else maps to std:**

  | GabCore | Zig |
  |---|---|
  | Allocators | `std.mem.Allocator` |
  | `RewindableAllocator` | `std.heap.ArenaAllocator` |
  | Native/Unsafe lists | `std.ArrayListUnmanaged` |
  | Hash maps and sets | `std.HashMapUnmanaged`, or `std.ArrayHashMapUnmanaged` where order matters |
  | Bit arrays | `std.DynamicBitSetUnmanaged` |
  | `FixedList<T>` | a slice into the blob, or a plain `[N]T` plus a length |
  | xxHash3-64 | `std.hash.XxHash3` |

  xxHash3-128 is not in std; port it only if something needs it.
- **Exact only in compat mode:** reading GabCore-baked FixedString/FixedList columns (`u16` length plus bytes,
  capacities 29/61/125/509/4093). Re-baking the JSON sources with C2 avoids it.
- **Used by:** snkrx (`FixedString32Bytes` keys in its data families, which become row ids or enums) and resss02
  (planned for config keys and xxHash3).

### A6. NestedEnum — Optional (S)

- **Source:** `NestedEnum/` (127). A hierarchical ID packed 8 bits per level into an `int`, with `IsA` walking
  up the levels. Nothing in GabCore uses it.
- **GabKit shape:** a few `u32` helpers, or a `packed struct`, if a game wants it. Otherwise skip.

### A7. Utilities — Port subset (M)

- **Source:** `Utilities/Runtime/` (3,703, plus 5 golden files).
- **Port:**
  - **`BigNumberVisualizer`**: idle-game number display (`1.5K`, `3.2aa`). Use integer/`i128` math and keep
    the quirks: the suffix table skips "dd", values under 1e7 are truncated, and exponents past 399 fail. An
    idle game needs this on day one.
  - **Gzip and base64**: `std.compress.flate` with the gzip container, and `std.base64.standard`. The compressed
    bytes will differ from .NET's, which is fine unless stored bytes are compared.
  - **Sampling helpers** (`TakeOne`, `TakeRandom`, `MutShuffle`): move into the `rng` module (B4). Their draw
    sequences become part of the RNG contract.
  - **Roman numerals and time formatting**: small, port as needed.
- **Drop:**
  - Reflection helpers (comptime replaces them).
  - `ConcurrentHashSet`, `SerialQueue` and `ThreadSafeQueueWorker`: the sim is single-threaded per world, and
    background work uses `std.Io`.
  - JSON-path helpers over Newtonsoft (`std.json.Value` covers the rare need).
  - `ParserHelper.SafeParse` (it also has a bug: it checks `CanConvertTo`).

### A8. Core/Utility leftovers — Port subset (S–M)

- **Source:** `Core/Utility` (excluding Doozy), `Core/Attribute`, `Core/Converter`, `Core/Debugging`,
  `Core/Env` and `Core/GameVersion.cs` (about 6,080 lines in total). Mostly Unity glue.
- **Port:**
  - **`GameVersion`** semver parsing. Invalid input means `Max`.
  - **`GTime`**: the pause/lock state machine as a pure time-scale owner. Priority is the bit value, and there
    is one listener slot per bit. The host applies the resulting scale.
  - **Time formatting** (`ToFormattedTimeInSeconds`, keeping its millisecond quirk only if compatibility
    matters).
- **Replace:** `.env` parsing becomes `build.zig` options. `GAssert` becomes `std.debug.assert` with `@src()`.
- **Host / Drop:** `MonoSingleton`, `MainThreadDispatcher`, `Cam`, `RectUtility`, `VectorUtil` (use `@Vector`),
  the UI helpers, `ProfilingUtility` (replaced by the host's [frame profiler](host.md#frame-profiler)), the Newtonsoft converters and the `Resp` types (GabKit has status codes).

### A9. HashProfileGenerator — Comptime (S–M / M)

- **Source:** `Analyzer/Project~/HashProfileGenerator` (1,001, +1,178 tests, 23 tests). For `[FnvHasher]` types
  it emits `AddToHash`/`Get{Profile}Hash` and a schema ID per profile (the first 4 bytes of a SHA-256 over the
  field signature). A "Determinism v2" profile defines exact encodings for strings, 64-bit values, collections
  and sorted dictionary keys.
- **GabKit shape:** `hash(comptime profile, value: anytype, h: *Fnv1a_32)` walks `@typeInfo` fields. Profile
  membership is a declaration on the type. The schema ID is a comptime `Sha256` over a signature built with
  `@typeName`. The diagnostics become `@compileError`.
- **Exact only in compat mode:** the C# type-name strings inside signatures (`global::System.Int32`), UTF-16
  string framing, and ordinal UTF-16 key sorting.
- **Used by:** GabCore itself only for `StateRandom`. Games use it for state fingerprints.

---

## B. Gameplay and numeric tier

| GabKit API | Status | Consumers |
|---|---|---|
| [`numeric.dmath`](numeric-dmath.md) | Implemented with fixed algorithms and committed bit vectors (checked on x86_64; aarch64 verification pending: no device or QEMU run yet) | deterministic simulation (snkrx, resss02) |

### B1. Stats — Port (M / L)

- **Source:** `Stats/` (3,710: contracts 517, Burst store 1,738, managed store 1,455; +840 tests).
- **What it does:**
  - A struct-of-arrays store of per-entity stats, generic over byte enums for the stats (64 at most) and
    lifetimes.
  - Five modifier kinds, recomputed per (entity, stat) from the live modifier list:
    `final = ((base + ΣBaseAdd) × (1 + ΣBaseMul) + ΣFinalAdd) × ΠFinalMul`. Base multipliers are additive
    deltas (two +0.5 give ×2); final multipliers are factors. A live `Set` modifier overrides everything; the
    highest priority wins, and ties go to the earliest added.
  - Generational entity and modifier handles, removal by source and by lifetime, request modifiers, synergy
    providers, snapshots, bundles, and JSON persistence.
- **GabKit shape:**
  - `StatStore(comptime Stat: type, comptime Life: type)`, with counts taken from `@typeInfo`.
  - Rows are `[]f32` slices. Recompute is a plain loop over a dirty `u64` mask using `@ctz`.
  - Request modifiers and synergy providers are interface structs (function pointers plus context).
  - Persistence uses a GabKit format (binary, or JSON with Zig float formatting).
- **Goldens:** `NumericStores/Tests` holds native traces (52 + 25 + 256 stress steps from an LCG with seed 937)
  with IEEE bit patterns and exact persisted JSON. The trace drivers are small enough to rewrite in Zig.
- **Exact only in compat mode:**
  - The incremental accumulator history: removing a `FinalMul` of 0 leaves the product at 0.
  - The set-head priority and insertion-sequence rules.
  - LIFO free lists.
  - The source multimap's reversal when its capacity doubles, which changes slot reuse and float subtraction
    order.
  - .NET `"G9"` float text in persisted JSON.
  - The order .NET's unstable `List.Sort` gives request modifiers with equal priority.
- **Used by:** resss02 (hero and party stats).

### B2. Resources — Port (S)

- **Source:** `Resources/` (633, +322 tests). One float per (entity, resource) with generational handles.
  `Apply(delta|set, floor, cap)` clamps and reports signed overflow. `Clone` and `MergeFrom` copy between a run
  store and a battle store.
- **GabKit shape:** a comptime-enum struct holding `[]f32`, a generation array, a `std.DynamicBitSet` and a free
  list. About 150 lines of logic. The `resources.*` traces in `native-golden.json` are ready-made goldens.
- **Used by:** resss02 (currency store with cap, floor and overflow checks).

### B3. AttributeSystems v1 — Drop

- **Source:** `AttributeSystems/` (547). The legacy stat model, superseded by B1, with ordering quirks that
  depend on .NET's introsort.
- **Port it only if** a game's saved data still uses v1.

### B4. RandomGenerators — Port (M)

- **Source:** `RandomGenerators/` (1,760, +201 tests, `golden.json` with 10 scenarios).
- **What it does:**
  - **Weighted pick**: a roulette wheel with exclusion, multipliers and converters, in about 20 overloads across
    four RNG backends.
  - **Unstable weights**: after each pick, `w[picked] -= factor`, and the removed weight is redistributed to the
    other keys in proportion.
  - **Poisson-disc sampling and a spatial grid.**
  - **`CyclicRandomizer`**: rate × cycles, plus jitter, rounded to an integer amount.
- **GabKit shape:**
  - One generic `pick(weights: []const f32, rng: *Rng, exclude: ?ExcludeFn) ?usize` replaces the overload
    matrix.
  - One `UnstableWeightPool(comptime Key)`.
  - The cyclic amount function.
  - Poisson sampling and the grid move into a separate `rng.spatial` module. Its candidate points use `gk_dmath` sine and
    cosine, so they are bit-identical across hosts.
  - Only GabKit's RNG backend exists. `UnityEngine.Random` cannot be reproduced, and the sim must never have
    used it.
- **Fix, don't port:** `StageEventUnstableWeightSystem.ChangeWeight` looks up the same key on every iteration,
  so it only ever subtracts and never redistributes.
- **Exact only in compat mode:** Unity.Mathematics' xorshift32 `Random` (seed 0 rejected, one advance on
  construction, `NextFloat` bit trick); verify it against the package source. Also the inclusive-max float range
  and the tail-index edge case with exclusions.
- **Used by:** resss02 (loot and recruit tables), and snkrx indirectly through `StateRandom` draws.

### B5. StageEventSystems — Redesign (S–M)

- **Source:** `StageEventSystems/` (699, +131 tests, `golden.json`). A roguelike route generator:
  - per stage it refreshes three unstable-weight pools (event group, fortune, event type);
  - it rolls group → fortune (only for the Fortune group) → type, with a filter;
  - it shifts the weights afterwards.

  It is built as an async hierarchical state machine with template-method hooks.
- **GabKit shape:** one synchronous `select(pools, *Rng, factory, stage) Event` built on B4's pools. The
  persistence hooks become an interface struct. Inheritance and async disappear.
- **Used by:** neither consumer today. It's a candidate for roguelike modes.

### B6. StateMachine — Redesign (S–M)

- **Source:** `StateMachine/` (322, +76 tests, `golden.json` with 6 modes). `AsyncHierarchyStateMachine`:
  sub-states keyed by C# `Type`, the first sub-state is the default, integer triggers walk down the active chain
  and then escalate to the root, and enter/exit are async with cancellation.
- **GabKit shape:** a tick-driven hierarchical state machine:
  - states are a comptime enum;
  - transitions are a comptime table;
  - a trigger escalates up the parent chain;
  - enter and exit run synchronously in a fixed order: child exit, then `onExit`; `entering`, then child enter,
    then `onEntered`.

  Work that needs I/O becomes an explicit `loading` state that polls an I/O ticket each tick. The golden modes
  for normal transitions and self-triggers still apply. The async-interlock modes (pending enter, cancelled
  enter) have no equivalent.
- **Used by:** resss02 (app shell and battle phases).

### B7. Sequencing + ClipDataGenerator — Port subset (M / L)

- **Source:** `Sequencing/` (1,617, +1,008 tests) and the `ClipDataGenerator` Roslyn generator (442).
- **Parts and verdicts:**
  - **Columnar** (`[ColumnarStore]`, `Column<T>`): struct-of-arrays stores with windowed ranges. Becomes
    `std.MultiArrayList(T)` plus `{start, len}` windows (S). snkrx uses only the attribute, on `SimEvent`.
  - **Recording**: a versioned binary envelope with a header, length-prefixed columns, ordered replay chunks and
    a migration chain. Becomes GabKit's own recording format with a schema hash per version (M). Compatibility
    with the MemoryPack header encoding and raw CLR layout is L, and needs C#-captured byte fixtures first,
    because none are checked in.
  - **Timeline kernel**: Append/Join groups awaited with `WhenAll`. This is presentation, so it goes to the host.
    The pure part of resss02's design, `ClipScheduler` (beats in, clip rows out, no clock), can live in GabKit so
    every host gets the same ordering.
  - **SpeedUpGovernor**: a time-scale formula (t³ bonus between 30 and 45 s, then +0.5 per 30 s, capped at 9).
    Port it (S); `governor-golden.json` holds float bits.
  - **Editor schema lock**: becomes a build step that compares comptime-computed hashes with a lock file.
- **Used by:** resss02 (time-scale owner, playback ordering) and snkrx (one attribute).

### B8. CardHand — Optional (S model / M full)

- **Source:** `CardHand/` (2,050, +705 tests, three golden files). It has a hand model (an ordered list with
  recycled view IDs and slot flags), fan/row Bézier layout, hit-testing, an eased pose simulation, and
  drag-and-drop interaction.
- **GabKit shape:** the `Hand` model is a fixed-capacity struct (S) and counts as rules. Layout, motion and
  interaction are presentation policy (optional `ui_policy`, M).
- **Used by:** neither consumer today.

### B9. Badges + Trie — Port (S–M)

- **Source:** `Badges/` (856) plus `Core/GBadgeNotification/Trie` (881); goldens for both.
- **What it does:** red-dot counters in a trie keyed by `|`-separated paths. A leaf update recomputes its
  ancestors: a `Multiple` node adds its children's counts, a `Single` node counts 1 if its count is above 0.
  Each change publishes a message, from the leaf up to the root.
- **GabKit shape:** nodes stored in an arena (`std.ArrayList(Node)`) with children in a
  `std.StringArrayHashMapUnmanaged`. Changes go into the world's event buffer instead of a static pub/sub. The
  host reads the counts as a view.
- **Exact only in compat mode:** child order follows .NET `Dictionary` enumeration, where a removed slot is
  reused. The quirks that `Remove` clears a node without detaching it, and that bulk updates are not clamped
  while single updates are, are also observable.
- **Used by:** resss02 (red dots on station icons).

---

## C. Data, config and persistence tier

### C1. Config blob runtime — Port (S–M / M)

- **Source:** the runtime half of `Configuration/Data` (761 lines in total: `ConfigBlobReader`,
  `ConfigColumn<T>`, `IndexStrategy`), `Core/Configuration/Runtime` (357: `IConfigSource`,
  `TypedConfigRegistry`) and `Core/GConst/Runtime` (63: `GConstPool`, `GConstBlobSource`).
- **What it does:**
  - Loads baked binary tables once and reads columns zero-copy.
  - Key lookup follows a bake-time index plan: Linear, Sequential, Range blocks or Dictionary.
  - A registry tracks each config's content version (FNV-1a 64 over the blob), suspends and resumes reloads,
    and computes an order-independent `AggregateVersion` (XOR of `fmix64` per entry) that replays stamp.
- **GabKit shape:**
  - A header and explicitly laid-out columns. See the [GabKit config blob format](formats/config-blob.md).
  - Blob bytes come from the host (`gk_config_load_bytes`, because packaged assets) or from `std.Io` files.
  - The registry is a struct in `gk_runtime`.
- **Exact only in compat mode:** reading GabCore TSCB v3 blobs, which hold column-major raw CLR managed layout
  (padding, 1-byte bool, 2-byte char). The reader must mirror each schema's CLR layout. Simpler: re-bake the
  JSON sources with C2.
- **Used by:** snkrx (13 baked tables behind every game number) and resss02.

### C2. TypedConfig (baker + generator) — Redesign (L / XL)

- **Source:**
  - `Configuration/Authoring` (8,076, mostly the reflection-driven `TypedConfigBaker`).
  - The TypedConfig Roslyn generator (2,470, +601 tests).
  - Editor frontends in `Core/Configuration` (about 2,400).
- **What it does:**
  - **Input:** a schema struct per table plus JSON or CSV rows.
  - **Validation:** case-insensitive duplicate detection, key checks, optional fields, child tables, jagged
    lists, constructor-call cells like `"CT(…)"`, a string pool, asset keys, and type bindings.
  - **Output:** a baked blob, plus generated C# accessors (`XxxTable.At(i)`, `Get(key)`, views, overrides).
- **GabKit shape:**
  - **Schema** is a Zig struct.
  - **`config.Table(Schema, .{})`** builds the accessors and schema hash at comptime. The schema declares the
    key, and the baker selects the index plan.
  - **`tools/bake`** is a Zig CLI that validates JSON/CSV sources and writes the config blob. The baker and
    runtime share one schema definition.
  - **Strings** are `StrRef`s into the pool. Keys and cross-table references become row ids or generated enums at
    bake time (A5), so a typical row has no runtime string at all.
  - **Supported columns:** scalars, scalar lists, child lists, and optional scalars or child objects. See the
    [config module](../src/config/root.zig) for the read API. Constructor expressions and overrides are later work.
- **Exact only in compat mode:** byte-identical TSCB blobs and UTF-16 FNV schema hashes using C# type names.
  This is the XL part, and it isn't needed if a game re-bakes its sources.
- **Used by:** snkrx (tables plus the `DataBake` tool) and resss02.

### C3. GConst — Redesign (M / M–L)

- **Source:**
  - `Core/GConst` editor bakers and watchers (1,387).
  - The inference, lock and baker code in Authoring.
  - The GConst Roslyn generator (1,260, +2,294 tests including parity goldens).
- **What it does:**
  - Turns game-constant JSON (`M01001.SummonID`, `M01001.At(rank).Amount`) into a schema lock and a small blob.
  - Generates typed accessors that read the blob at constant offsets.
  - A value edit re-bakes about 3 KB and hot-reloads; only a shape change recompiles.
- **GabKit shape:**
  - A build step parses the constants JSON (`std.json`) and emits a `.zig` file of typed accessors with
    constant offsets, plus the schema lock. Sources can opt into f32 float accessors through the
    [config module](../src/config/root.zig).
  - The values stay in a blob, so a value edit still hot-reloads without recompiling.
- **Exact only in compat mode:** GCST v1 layout, the lock JSON shape, and FNV-over-UTF-16 schema hashes.
- **Used by:** snkrx and resss02 (`Engine.Battle.TickHz` and every tunable).

### C4. LiveApply — Port later (M)

- **Source:** `Configuration/LiveApply` (1,065, +821 tests). A development-only loopback TCP protocol. The tool
  sends `<id>\t<sha256>\n` and the running game reloads that config from its own source, checks the hash and
  schema, then acks or rejects.
- **GabKit shape:** a `std.Io.net` listener inside the runtime (development builds only), feeding the C1
  registry. It is real I/O, so async is fine here.
- **Used by:** resss02's hot-reload workflow.

### C5. ConfigWorkbench — Later (L)

- **Source:** `tools~/ConfigWorkbench` (2,079, +1,976 tests). A net9 app (raylib + ImGui) that compiles schemas
  with bundled Roslyn so the reflection baker runs outside Unity.
- **GabKit shape:** in Zig the Roslyn step disappears, because the tool links the baker and the schemas
  directly. Rebuild it only when hand-editing JSON stops being enough.

### C6. TypeBinder — Comptime (S–M)

- **Source:** the `TypeBinderAnalyzer` generator plus runtime (1,245, +495 tests). It builds a registry per
  `[BindedType]` interface, mapping a string, int or enum key to its implementation. Int keys go through a
  derived block table (runs of consecutive keys) with a dictionary fallback.
- **GabKit shape:**
  - `Registry(Interface, .{ BehaviourA, BehaviourB, … })` at comptime. Each behaviour declares
    `pub const key = …`.
  - Duplicate keys are a `@compileError`. The block table is built at comptime, and `@Type` can produce the
    key enum.
  - Dispatch goes through a tagged union or a vtable array.
- **Why it matters:** this is how content behaviours (perks, skills, enemies) get selected from config rows, so
  every game needs it early.
- **Used by:** snkrx (96 `[TypeBindingId]` behaviour classes) and resss02.

### C7. DataGenerator (`[GenerateMerge]`) — Comptime (S)

- **Source:** `Analyzer/Project~/DataGenerator` (709). Generates field-wise merges (Sum saturating, Max, Min,
  Last) plus `Clear`/`Clone`.
- **GabKit shape:** one generic `merge(T, a, b) T` with per-field strategy declared on the type. Saturating sum
  is `+|`.

### C8. Runestone (save migration) — Redesign (L / +L)

- **Source:** the generator (1,151, +940 tests) plus the runtime (2,960):
  - **envelope**: `{schemaVersion, createdWithBuild, lastWrittenUtc, modules:{id:{version, data}}}`;
  - **migrations**: step-wise, v(n) to v(n+1), per module;
  - declarative rename/move/remove/default plans and custom steps;
  - validation and repair, quarantine of corrupt saves, telemetry;
  - local/remote merge policies;
  - a committed `save_schema.lock.json` with a SHA-256 shape hash that fails the build when a shape changes
    without a version bump.
- **GabKit shape:**
  - **Envelope:** `std.json` (scanner, with the raw slice of `data` captured).
  - **Migrations:** Zig functions over `std.json.Value`, or over typed `ModuleV(n)` structs (open decision 3).
  - **Shape and lock:** field collection and the shape hash at comptime; the lock check as a build step.
  - **Store:** writes `<path>.tmp` then renames, through `std.Io`. A save is real I/O, so it is the clearest
    legitimate use of async.
  - **Order:** port the envelope, version chain and declarative plans first. Merge, quarantine and telemetry
    come when a game has cloud saves.
- **Exact only in compat mode:**
  - System.Text.Json byte output (number formatting, escaping, `DateTimeOffset` text).
  - The shape hash, which sorts paths with culture-sensitive ordering (not ordinal), so a Zig ordinal sort gives
    different hashes.
  - The C# type display strings in the lock.
- **Used by:** snkrx (profile, run and settings saves; existing fixtures must keep loading) and resss02.

### C9. Database / Rune (legacy saves) — Drop (– / M reader)

- **Source:** `Database/Runtime` (1,823) and `Core/Database` (766). `Rune<T>` per-type static caches over
  PlayerPrefs, Newtonsoft JSON with `TypeNameHandling.Auto` (`"$type": "Ns.Type, Assembly"`), optional ACTk
  obfuscation, and a reflection getter/setter generator.
- **Why it goes:** Runestone (C8) replaces it, and resss02's technical doc already says so. If a shipped Unity
  game migrates to GabKit, write a one-time converter that maps `$type` strings to Zig tagged unions and decodes
  the ACTk values (M), or migrate the saves once in C# before switching.

### C10. QueuedCallbackGenerator — Drop

- **Source:** 830 lines. Allocation-free queues of pending method calls with versioned handles, often draining
  into UniTask.
- **Why it goes:** the sim is synchronous and events go to the world's event buffer. If a deferred-call queue is
  ever needed, `CallbackQueue(func)` is a short comptime generic.

### C11. UiContract — Host

- **Source:** 2,105 lines. It discovers UI screens and events by pattern-matching C# method bodies, then
  generates a navigation graph and test drivers. It is tied to Unity uGUI conventions.
- **Why it's host-side:** comptime cannot inspect function bodies, and UI belongs to the host. A host that wants
  this declares its screens and events explicitly.

### C12. Localization (GLocalizer + LocalizationGenerator) — Built in GabKit (`gk_loc`, new design)

- **Source:** `Core/GLocalizer` (175) and the Lokate dynamic-string generator (1,276). Not a port: Lokate gained a
  GabKit output mode (GKRT rich text, `languages.json`, `dynamic.json`, `styles.json`, links) and `gk_loc` is the catalog
  over it.
- **Built:** `src/loc/` (zero-copy `GKLC` locale blobs, `Catalog.text/format`, fallback baked per locale, missing keys
  logged once in dev builds), `tools/loc-bake` (`gabkit.addLocCatalog`, `zig build loc-bake`: validation, generated key
  enums and typed accessors, missing-cell report, pseudo-locale), `gk_ui.LocBridge` (the `Localize` hook). Guide:
  [`docs/loc.md`](loc.md), format: [`docs/formats/loc.md`](formats/loc.md). Plurals and gender are reserved, not built.
- **Game rules** emit string ids, never text.

### C13. CodeGeneration emitters — Drop

- **Source:** the deterministic text emitters that the `CodeGeneration` project builds: ConstGenerator,
  InputActionConst, the GameVersion constant, GetSetGenerator and env baking.
- **Replacement:** comptime or `build.zig` options. Nothing needs a separate emitter.

---

## D. Presentation policy (optional)

These are not game rules, so by rule 1 a host could own them. They are worth porting only to make several hosts
behave the same: MonoGame now, and a raylib Zig host later, which could use them directly. Most of them already
have golden traces from GabCore's Wave 5 extraction.

### D1. HostPolicies — Optional (S–M)

- **Source:** `HostPolicies/Runtime` (about 1,373 lines, pure, with goldens; the spline and back-easing goldens
  allow 2 ULP).
- **Pieces:**
  - **Input:** tap/swipe/drag classification.
  - **Buttons:** `AdvanceButtonTiming` (hold progress, repeat threshold, interval decay floored at 0.05 s).
  - **Layout math:** tooltip clamping and anchor flips, safe-area normalisation and simulated devices, the grid
    cursor.
  - **Navigation and resources:** navigation history and view stack, resource TTL/refcount policy.
  - **Motion and audio math:** CatmullRom with constant-speed tables, back easing, projectile control points,
    volume-to-dB with a −80 floor.
  - **Legacy FSM.**
- **GabKit shape:** `ui_policy` module. The pure functions and small state machines are exported as `gk_ui_*`.
- **U9 update:** `ui_policy.button` also holds the Zig timing core of GabKit UI buttons (`Behavior` = tap, hold-confirm,
  repeat; `Press`, `nextInterval`). It is a separate core: the legacy scalar functions and the `Button` struct behind
  `gk_button_*` are unchanged (their C# goldens still pass; the legacy repeat restarts its clock after each repeat and
  hold progress is unclamped, NaN at zero time, which `Press` deliberately does not do). `gk_ui_controls` drives
  `Press` (docs/ui-stack.md "Button behaviours and feel").

### D2–D7. Core runtime services, policy cores only

| # | Source (size) | Portable core worth porting | Everything else |
|---|---|---|---|
| D2 | Navigation (1,487) | Switch/back commit and rollback, popup order, TTL eviction, as a state machine that issues load/show/hide ops for the host to perform | Host: views, prefabs, animation |
| D3 | TooltipSystem (693) | Dismissal rules (`TooltipTurnOffType`, one-press suppression); placement is already in D1. U12 added the session on top: triggers per device, hold-open (grace and travel rect), locks, nested cards, a relation resolver and its own placement (candidate sides, mirror-once; `ui_policy.layout.clampWidth`/`clampHeight` do not fit a keep-clear rect and ancestor cards) | Host: popups, pooling |
| D4 | GInputManager (498) | Press-snapshot state machine fed by down/up/position/time | Host: device sampling, UI raycasts |
| D5 | Motion (619) | Ease functions and CatmullRom (in D1). U10 built the tween core: `gk_motion.Motions`, a fixed-capacity, allocation-free bank of struct motions (f32, vec2-4, RGBA, i32) with delay, ease or custom curve, loops (count or infinite; restart, yoyo, incremental), punch and shake on GabKit `Rng`, a per-motion game or real clock, generational handles, polled events with a `user` token and sequences (append, join, insert, nesting). `gk_ui` binds motions to node properties and the paint transform (`Screen.applyMotions`). See [motion.md](motion.md) | Zig presentation API; the host binding of LitMotion is replaced by this |
| | Spring and shake (snkrx P7, resss02 T19) | `ui_policy.spring.Bank` is a fixed-capacity SoA of springs with generational handles, displacement via `pull`, velocity via `impulse` and a single `step(dt)`. Stiffness and damping use Feel’s unit-mass coefficients (100 and 10 by default). Springs snap to the target at offsets within 5e−4 and speeds within 5e−3. Check `moving()` for the bank and `settled(handle)` for one spring. Use one bank per clock. Step UI springs with real dt and world springs with world dt, corresponding to Feel’s per-spring `Ui` flag. `ui_policy.shake.Shake` holds a GabKit RNG direction between noise samples at the requested frequency, with linear amplitude decay. Both step without allocation. | Zig presentation API |
| D6 | ResourceManager (1,964) | Keyed refcounts, label sets, allocator stack, TTL eviction with release events | Host: actual loading (ContentManager, `LoadTexture`) |
| D7 | GParticle (1,861) | Generational lease pool with owner groups and stale-return guards. **Useful beyond particles**: it is the general entity/handle pool for the sim, so it belongs in `collections` | Host: GameObjects, visuals. Simple high-volume gameplay effects use GabKit's own `particles` module (`.zon` effects, CPU simulation, drawn through the host's sprite layers, with an optional material per particle layer, and extended by named shape and modifier hooks: [particles.md](particles.md)); Effekseer ([effects.md](effects.md)) is the opt-in path for authored showpieces, through the host `.effekseer` option, off by default |

---

## E. Services

GabCore's Wave 5 audit froze 36 files in `Core/Server`, `Core/IAP` and `Core/ADs/AppLovin` for a separate human
security review (`docs/portability/human-security-review.md`). The owner lifted the gate on 2026-11-23 and E1 and E2 are
built as new designs, not ports of the frozen code. Findings from the review:

- **F1 CRIT:** Best HTTP does not validate TLS certificates.
- **F3:** logout never revokes the 365-day token.
- **F4:** there is no server proof that a rewarded ad was watched.
- **F5:** Apple linking sends no nonce (partly addressed, see E1).
- **F6:** receipts are logged, and the first account to submit a receipt claims it.

The frozen code is never ported; each finding is designed out or stated as a requirement in [auth.md](auth.md) and [store.md](store.md).

### E1. Server / CAS auth — Built in GabKit (`gk_auth`, new design) (L)

- **Source:** `Core/Server` (6,532: about 1.5k auth core, 2.8k AccountCenter UI, 2.2k transport). Not a port: the frozen
  code is not carried over, the review findings are designed out.
- **Built:** `src/auth/`, a protocol core that does no I/O: request descriptors (route, headers, body) and response
  interpretation for guest create, sign-in (guest secret, Play Games server auth code, Game Center identity), rotating
  refresh, link with a server challenge nonce, sign-out with server revoke, account deletion; OAuth authorization code with PKCE S256
  and constant-time `state` check; a session state machine (signed out, signing in, signed in, refreshing, expired) with
  expiry from server lifetimes and the caller's clock and single-flight refresh; `CasErr` codes mapped to a small `AuthError`
  set. The credential store stays in the platform (opaque bytes through `store_credential`/`load_credential` commands);
  secrets are `Secret(N)` values that print redacted and are zeroed. CSPRNG bytes come from the host, never `Rng`. The host,
  or any HTTP client, performs the calls; GabKit adds no TLS stack. Guide: [`docs/auth.md`](auth.md) (wire contract, what
  the server must verify, threat notes).
- **Findings addressed:** F1 (TLS validation is the network layer's, stated as a requirement), F3 (sign-out revokes the
  refresh token on the server, with a queue so a second sign-out never overwrites the first revoke; tokens rotate, and the
  server must keep a grace window for reuse detection, [auth.md](auth.md)), F5 (partly: a server challenge nonce is
  single use and ties a link to the authenticated session, and the browser link flow for Apple and Google carries it in
  the authorization URL and token exchange where the provider can bind it. Play Games auth codes and Game Center
  signatures have no nonce field, so those links rest on server checks: single-use auth codes, Game Center timestamp
  freshness and a salt/signature replay cache), F6 does not apply.
- **Host wiring (S4, opt-in):** Play Games v2 `requestServerSideAccess` and Game Center signature (Swift, **unverified: iOS
  compile**) feed `Session.signInWithIdentity`; credential storage in the Android Keystore (AES-GCM) and the iOS Keychain.
  See [host.md](host.md) "Store, ads and identity glue".
- **Not built:** password and email flows, unlink, the AccountCenter UI (the game's), HTTP.

### E2. IAP (Purchasing) — Built in GabKit (`gk_store`, new design) (M)

- **Source:** `Core/IAP` (1,132, a Unity Purchasing wrapper). Not a port.
- **Built:** `src/store/`, the order coordinator as a state machine that does no I/O: store events and server verdicts in,
  host commands (launch purchase, finish, query unfinished, restore), validation request descriptors and game events out.
  Invariant: the client never grants an entitlement; every order goes store result, server validation, finish, report.
  Orders are keyed by transaction id, deferred orders are tracked, restarts and duplicate callbacks are idempotent,
  retries use bounded backoff on the caller's clock, and a persisted pending-order table ([`docs/formats/store-orders.md`](formats/store-orders.md))
  recovers an app kill mid-order. Wire contract for Google Play and StoreKit 2 with test vectors, a fake store and fake
  server for dev builds. Guide: [`docs/store.md`](store.md) (what the server must verify, threat notes).
- **Findings addressed:** F6 (receipts are not logged, accounts are bound by the receipt's account token, not first come;
  the token is the session's server-issued `store_account_token`). Rejections other than final store facts never finish a
  paid transaction.
- **Host wiring (S4):** `host/src/store.zig` with Play Billing 8.x (`GkBilling`, opt-in), StoreKit 2 (Swift, **unverified:
  iOS compile**) and a runtime-selectable fake; localized prices from the store. See [host.md](host.md) "Store, ads and
  identity glue".
- **Not built:** the server-side verification.

### E3. Ads — Host

- **Source:** `Core/ADs` (522). SDK glue with almost no policy. Reward trust belongs on the server (F4).
- **Built (S1):** Android packaging for third-party SDKs: Maven AARs and JARs, glue sources, manifest fragments, R8 rules,
  APK and AAB through an opt-in Gradle path; the consumer builds with Play Billing and the AppLovin MAX core SDK.
  Guide: [`docs/host.md`](host.md) "Android third-party SDKs".
- **Built (S4):** `host/src/ads.zig`: AppLovin MAX (Android glue) behind one controller with consent (Terms/Privacy flow and
  Google UMP) before any request, rewarded and interstitial ads, load retry with exponential backoff, audio pause during
  full-screen ads, and a scripted desktop fake. Reward verification contract: [`docs/ads.md`](ads.md) (S2S callback, with
  to-confirm items). iOS MAX glue: to port.

---

## Consumers

| Needs | snkrx today (MonoGame + GabCore, `snkrx-deps`) | resss02 plan (technical doc §2.3) |
|---|---|---|
| Errors, hashing, bits | A1 | A1 |
| RNG | A1 `StateRandom` (bit-exact replays, mid-run resume) | A1 + B4 (weighted loot/recruit) |
| String keys | A5 `FixedString32Bytes` keys (→ baked row ids/enums) | baked row ids/enums, xxHash3 |
| Numeric stores | – | B1 Stats, B2 Resources |
| Config | C1 + C2 + C3 (13 tables, `GameData.Hash` folds every blob) | C1 + C2 + C3 + C4 |
| Behaviour dispatch | C6 (96 behaviours) | C6 |
| Saves | C8 (profile, run, settings; fixtures must load) | C8 |
| Flow | – | B6 (app shell, battle phases), B7 (time scale, playback order) |
| Meta UI state | – | B9 badges, A7 big numbers |
| Presentation policy | – | D1 (view stack, safe area, tooltip clamp, input) |

snkrx's own read of its usage (from its session, 2026-11-18): its sim uses `StateRandom`, `Result`, fixed-string
keys, the TypedConfig runtime and TypeBinder, and all its content behaviours are C# classes that the sim calls
through hooks. Moving its `Logic`/`Meta` to Zig would be a game rewrite (about 31k C# lines plus 19k of tests),
so **snkrx migrates in the C#-logic mode** (architecture §1, decision 7): its rules stay C#, and each GabCore part
moves as follows.

| snkrx's GabCore use | Moves to |
|---|---|
| Gum.MonoGame runtime (UI, not GabCore, but the first stage) | GabKit Gum runtime through GabKit.Mono |
| C1–C3 config (29 tables, 17 schema locks) | GabKit baker and constants; C# accessors generated into GabKit.Mono |
| C8 Runestone saves | GabKit `save` behind the ABI; tester saves converted once or reset |
| A1 `StateRandom` (16 sites) | GabKit.Mono RNG with the `gk_rng` contract; fight fingerprints re-pinned |
| A5 fixed-string keys, C6 TypeBinder (about 97 behaviours), B7 columnar (1 store) | GabKit.Mono or plain .NET |

Stages: Gum (it also proves the Android `.so` path), then saves and config, then RNG and dispatch, then the GabCore
references are removed.

resss02 has no game code yet, so it can start on GabKit directly with native formats.

---

## Suggested waves

This is a proposal to choose from, not a decision. Each wave ends with `zig build test` green and the C# smoke
test (wave 1) still passing.

1. **Kernel, and proof the boundary works.**
   - Modules: A1 (status codes, RNG, FNV, bits, saturating math), D7's generational handle pool, B4 core
     (weighted pick, unstable pool).
   - The `abi/` skeleton and `tools/bindgen`.
   - **Gate:** a MonoGame app on a real Android device calls the `.so` through generated `[LibraryImport]`
     bindings and reads a GabKit-owned event buffer, and an iOS `.a` links in an Xcode build.
2. **Numbers and data.** B2, B1, C1, C2 (core features), C3, C6, C7, A7 (`BigNumberVisualizer`). After this
   wave a game can write its battle sim and content behaviours in Zig.
3. **Flow and persistence.** B6, B9, C8 (envelope, versions, declarative migrations, `std.Io` store), B7
   (columnar, recording, governor). B5 if a roguelike mode needs it.
4. **Optional.** D1–D6 presentation policy, C4 LiveApply, C5 workbench, compat converters.
5. **Services.** E1 and E2, built as new designs on 2026-11-23 after the owner lifted the security-review gate ([auth.md](auth.md), [store.md](store.md)).

## Decisions (2026-11-18)

1. **Compatibility:** GabKit's own formats. GabCore data enters through one-time converters (architecture §7).
   No module is bit-exact with GabCore.
2. **RNG:** xoshiro256** seeded through SplitMix64, copied into `gk_rng` with its draw contract pinned by tests.
   .NET's Knuth subtractive generator is not ported, so snkrx replays do not carry over.
3. **Saves:** JSON envelope. Migrations run as declarative operations (rename, move, remove, default) and custom
   steps over `std.json.Value` trees, then the result is parsed into the current typed struct.
4. **Scope:** everything except the services (E1, E2, built later as new designs) is built in one pass, including section D and the
   Gum runtime (`gum/`, [gum-runtime.md](gum-runtime.md)).
5. **Zig pin:** 0.17.1 for the whole repo. Moving the pin is a deliberate change that re-runs every test.
6. **Android minimum:** API 29 (Android 10, about 94.6% of active devices in August 2026). The library's threaded
   I/O uses ELF TLS, which bionic loads only from API 29, and imports `arc4random_buf` (API 28).
7. **Host modes (2026-11-19):** existing C# games keep their rules in C# on a Zig core, with the C# GabKit cannot
   hold in a separate module, GabKit.Mono (architecture §1, §3). snkrx is the first; resss02 stays Zig-logic.
