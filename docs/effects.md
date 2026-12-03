# Effects (Effekseer, opt-in)

`host.efk` plays [Effekseer](https://github.com/effekseer/Effekseer) effects (particles, trails, rings, meshes, GPU
particles) and draws them through the SDL GPU drawer, between a frame's sprite and UI layers. The renderer is GabKit's
own and implements Effekseer's renderer interface by recording; the shaders are Effekseer's, remapped to SDL GPU
([host.md](host.md#effekseer-shaders)). Effects are presentation: do not feed them into the simulation.

**Opt-in.** GabKit's own particle module (`docs/particles.md`, in progress) is the default for 2D effects: it is plain
data and costs no C++ build. Effekseer is the ready-made effects path for 3D games (it is natively 3D; the renderer here
draws it flat into 2D layers today) and for artists who already author in its editor. It exists only when the host is
built with `.effekseer = true`; see [Enabling it](#enabling-it).

## Enabling it

The host build option `effekseer` (default `false`) builds the vendored runtime and exposes `host.efk`. A consumer passes it
as a dependency argument,
`b.dependency("gabkit_host", .{ .target = target, .optimize = optimize, .effekseer = true })`; a game built with
`host.addGame` sets `.host = .{ .effekseer = true }` for both profiles ([dev-loop.md](dev-loop.md)). In the host package itself:

```sh
cd host
zig build test -Deffekseer=true            # also runs tests/efk.zig, tests/efk_render.zig and the efk-demo check
zig build efk-demo -Deffekseer=true -- --check
zig build cross -Deffekseer=true           # the static library for Android and the iOS compile check
```

With the option off (the default) none of the following exists: the Effekseer C++ and libc++ are not built or linked,
`host.efk` is a `@compileError` ("Effekseer is disabled; build the host with `.effekseer = true`") that fires only where
it is referenced, `tests/efk.zig`, `tests/efk_render.zig` and the efk-demo check are not built, and `zig build efk-demo`
fails with a message pointing at `-Deffekseer=true`. The drawer itself has no Effekseer dependency: `gpu.Layer.external`
is a generic layer callback (`gpu.ExternalLayer`: an owner pointer, a layer number and a prepare and a draw function) and a
frame with no external layer pays nothing. `src/efk/shaders.zig`, the shader artifacts and `tests/efk_shaders.zig` need no
C++ and stay in the default build. An APK gets `host.efk` from `AndroidApkOptions.host`: `.host = .{ .effekseer = true }` on
`addAndroidApp` builds each of the app's ABIs' host with the runtime (the consumer's `apk-dev` plays a sample from APK assets; docs/host.md
"Android dev loop"). Without it the APK's host is the default-off dependency.

With it on, `host/build.zig` builds the 73 Effekseer C++17 files, `src/efk/gk_efk.cpp` and `src/efk/renderer.cpp` as one
static library `effekseer` for every target the host builds, with `-fPIC` and Zig's bundled libc++ (also on Android,
against the NDK libc): about 16 s cold on the desktop debug build and 32 to 35 s per Android ABI (ReleaseSafe), plus about
7 s once per target for libc++ in Zig's global cache. The archive links into a binary only through the objects `host.efk`
references, so unreferenced code is dropped.

Effekseer is MIT-licensed. An app that ships binaries using `host.efk`, or Effekseer's shaders, must include
[Effekseer's MIT notice](../host/third_party/effekseer/LICENSE), the way the [text engine notices](text.md#licences-and-notices)
are included. Tag `1808`, commit `b5700082b49b`, is vendored under `host/third_party/effekseer/`; its README lists what
is vendored, what was left out and how to update. Only the core runtime and `EffekseerRendererCommon` are compiled (73
C++17 files, no renderer backends, sockets, libpng or third-party code), plus GabKit's `src/efk/gk_efk.cpp` (C wrapper) and
`src/efk/renderer.cpp` (the recording renderer).

## Using it

```zig
const efk = host.efk;
const mgr = try efk.Manager.init(.{ .max_instances = 4000, .allocator = gpa, .drawer = &drawer });
defer mgr.deinit(); // after every effect is released
const fx = try mgr.loadEffect(efkefc_bytes, .{ .magnification = 40, .loader = .{ .read = readFile } });
defer fx.release(); // before mgr.deinit and the drawer when a drawer is attached
try mgr.warm(&.{fx}, .{}); // pipelines and model buffers, so the first draw does not hitch
const h = mgr.play(fx, x, y, 0); // mgr.setLayer(h, 1) picks the Effekseer layer; also setLocation, setRotation, setScale, ...

// every frame
mgr.update(dt_seconds);
mgr.setPixelCamera(target_w, target_h, 0, 0); // the target's pixel space, y down, like the sprite layers
_ = try drawer.present(window, .{ .layers = &.{
    .{ .world = ground },
    .{ .external = try mgr.externalLayer(0) }, // Effekseer layer 0, above the ground
    .{ .world = pillar_sprites }, // covers those effects
    .{ .external = try mgr.externalLayer(1) }, // layer 1 on top of the sprites
} });
```

- **`Options.drawer`** attaches the manager to a `gpu.Drawer`: it provides the device and the allocator for the
  renderer's own state, and decodes and uploads effect textures. The drawer must not move and must outlive the manager and
  every effect (their textures are GPU resources). Effects may be released before or after `Manager.deinit`: the renderer
  state, which Effekseer's texture hooks use, lives until the last effect is released. Without a drawer the manager is the headless runtime: it plays,
  counts and updates but `prepare`, `draw`, `compute` and `externalLayer` return `error.NoRenderer`.
- **`Layer.external`** (`gpu.ExternalLayer`, made by `Manager.externalLayer(n)`) draws the effects of one Effekseer layer
  (0..31, `Manager.setLayer`) at its place in the frame. The drawer calls `Manager.compute` and `Manager.prepare` once per
  manager on the frame's own command buffer (one submit per frame, so the drawer's pre-sized command buffer pool still
  covers it), and `Manager.draw` where the layer sits, then restores its own pipeline, scissor, buffers and uniforms. A
  window frame acquires its swapchain texture first; if the texture is unavailable (minimised, surface lost) or the
  prepare fails, the command buffer is submitted anyway (SDL cannot cancel one with an acquired texture), so every upload
  and compute step that was recorded still runs. A frame that fails before anything is submitted forgets the buffers it
  had just created, so the next frame uploads them again. Games using other passes call `compute`, `prepare` and `draw`
  themselves (`draw` takes the command buffer of the pass) and tell the manager whether the command buffer was submitted
  with `Manager.finish(submitted)`; see their doc comments. The drawer also calls `ExternalLayer.vtable.reserve` (for
  Effekseer, `Manager.reserve`) before it acquires the frame's command buffer: GPU particle data textures are created
  there, never while a command buffer is recording (host.md "No GPU work mid-frame"). A layer whose owner stages per-frame
  contents sets `vtable.reserve_frame(owner, ExternalLayer.ReserveFrame)` instead (`{ device, drawer_id, slot }`, after the
  slot's fence; host.md "Post-processing hooks"). **Breaking:** it took `(owner, *const Drawer, frame_slot)`; see
  docs/migrations/0.1.0.md, section 5. A game that drives `compute`
  itself should call `Manager.reserve` before acquiring its own command buffer; `compute` creates them itself otherwise, while
  its command buffer is already recording.
- **Textures and the compose window:** an effect loaded inside `Game.frame` gets deferred drawer textures. Effekseer
  holds a drawer `Texture` per image (never a raw SDL texture), every draw resolves it (`Drawer.resolve`) and the release
  goes back through `Drawer.releaseTexture`, so a texture that does not exist yet draws as a solid and an effect can be
  loaded and released at any time.
- **Dependent files:** textures, models and curves come through `FileLoader.read(context, path)` with the effect's relative
  path joined to `base_path`, only during `loadEffect` and `reloadEffect`. Textures are PNG (or JPEG, whatever
  `Drawer.loadImage` decodes) and get a mip chain unless the file name contains `_NoMip`, as in Effekseer.
- **Errors:** `loadEffect` returns `BadEffect` for a blob the runtime cannot read, `InvalidArgument` for an empty one and
  `OutOfMemory`. `Manager.init` returns `ManagerUnavailable` when the pool or the GPU state cannot be created or the
  allocator differs from the one a live manager or effect holds. `Internal` means an unexpected C++ exception was caught
  at the wrapper boundary.
- **Threads:** one driving thread; the wrapper never starts Effekseer worker threads.
- **Determinism:** each manager has its own random generator, so replays of the same calls match, GPU particles included.

## How a frame works

SDL GPU uploads happen in a copy pass outside the render pass, while Effekseer writes vertices and draws interleaved, so
the renderer records and the host replays:

1. `compute(cmd)`: Effekseer's GPU particle step (only for effects that use them) is recorded as dispatches and run in
   compute passes: clear new emitters, spawn, update. Compute and render passes never nest. A pass binds its read-write
   buffers once, so a run of ops with the same shader and the same buffers shares a pass. At most the last four updates'
   steps run: a host that skips frames drops older ones and its particles lag instead of simulating a burst.
2. `prepare(cmd, mask)`: Effekseer's `Draw` runs once per layer in the mask against `renderer.cpp`, which appends vertices
   to a growable CPU buffer and records a command for each batch (shader pair, blend, cull, uniform blocks, up to eight
   texture and sampler bindings, vertex and index ranges, instance count, layer). The vertices go to one GPU buffer in a
   copy pass. Model vertex and index buffers and GPU particle pools are uploaded once, the first time an id is seen.
3. `draw(cmd, pass, layer)`: for each command of the layer: bind the pipeline, push the uniform blocks, bind textures,
   vertex and index buffers, draw. Sprites, ribbons, rings and tracks are batches of quads through one 16-bit index buffer;
   models are instanced draws of at most 18 instances (the shaders index `mModel_Inst[18]`, so that the advanced block
   stays within the 4096 bytes SDL's Vulkan backend binds; Effekseer's own 40 would not fit; no pushed block may exceed
   that); GPU particles are instanced draws whose vertex shader reads the particle and trail storage buffers.

Pipelines are keyed by shader pair, blend mode, culling, winding (below) and target format, each masked to its own bits,
and created on first use. A blend or cull type outside Effekseer's enums (a CPU sprite of a GPU particle node records an
AlphaBlend of -1) is recorded as the plain blend, or double sided. `Manager.warm(effects)`
(set the camera first: the winding follows it) plays each effect aside (one handle, stepped with `UpdateHandle`, other effects untouched) and creates what it needs,
including the pipelines of its GPU particle nodes. Warm for the swapchain format with `.format` (the drawer's own
boot-frame warm also covers an external layer in the frame). **Per colour format, automatically:** `try mgr.listenFormats()` (`Manager.unlistenFormats`; `deinit` always removes it) with `try mgr.warm(effects, .{})` before or after, in either
order: the manager remembers the effects of its last `warm` (up to 64, as pointers, logged once when more are given; forgotten on `Effect.release`; no slice has to outlive the call)
and the drawer's format listener (`Drawer.addFormatListener`, docs/host.md "Format listener") warms them again at the frame boundary for every format the drawer starts to render in:
the swapchain's when a frame first presents (or changes it) and the HDR world's RGBA16F when post turns HDR on, so the first frame in the new format creates no pipeline mid-frame.
The manager records the formats it warmed the remembered set for and never warms one twice: `warm` then `listenFormats` skips the formats `warm` did, and `listenFormats` then `warm`
(the call also warms the built formats the drawer announced before it) ends the same, with every built format warmed once; a new `warm` call starts the set over. A format change with
nothing remembered does nothing, and the camera and `frames` of the remembered call are used (the pipelines' winding follows the camera). A failing warm (out of memory, a lost
device) does not stop the other formats of the same change: all built slots are warmed, the first error is returned to the drawer (logged once), the failed format is not marked
warmed, and the drawer reports its slot again at the next format change (nothing retries without a change; the first mid-frame use creates the pipeline, counted as a violation, never
a failure). **Side effects on a live manager.** The listener-driven warm saves and restores `setTargetFormat`'s format and the manager's random stream (`gk_efk_rand_state`), so effects played
afterwards get the seeds they would have had; what remains: each warm instance takes one handle id from Effekseer's private counter (ids are opaque) and keeps its particles in the `Options.max_instances` pool until the next `update` removes
the stopped set (a pool nearly full at a format change can lose spawns in that frame; the manual `warm` does the same), and the warm's `Flip` refreshes
the rendering copy of every live effect, so a change made to a live effect after its last `update` (`setLocation`, a play not yet updated) is drawn in the frame of the warm instead of
the next, once per format change. `host/tests/efk_render.zig` plays the same live sequence on a manager that re-warmed and one that did not and compares the recorded vertices.
A warm of an effect with GPU particle nodes while the manager runs is safe: the recording renderer drops a new-emitter entry whose emitter the stopped warm set already freed (stock Effekseer dereferences its resource in the next compute step). The listener is optional: the manual per-format `warm(.., .{ .format = .. })` above keeps working and is what a game without the listener does. Allocation: the recorder's buffers are reserved up front
and only grow if a frame exceeds them (`stats().growths` counts it); GPU buffers, the pipeline cache and the sampler cache
allocate at warm-up. A warm frame allocates nothing in GabKit code. Effekseer allocates internally: only its
custom-allocator containers (`CustomVector`, `CustomMap`, `CustomAlignedVector`, ...) and its instance globals use the
hooks behind `Options.allocator`; the rest uses global `new`, which no hook sees and the profiler does not count.

**Through the hooks (pooled, GKIT-55).** The hooks recycle blocks of up to 2 KiB through size-class free lists
(`efk.Pool`, 64-byte classes): every `update` frees and re-inserts the nodes of the manager's draw-set map
(`std::map<int, DrawSet>` on `CustomAllocator`, 384 bytes each) and every `play` allocates an instance global (752 bytes),
a map node and the instance global's rendered-container vector (8 bytes per rendered node, on `CustomAllocator` by a
local patch, see the vendored README), and those blocks come back from the lists, so a warm frame makes no hooked allocator call. A class grows
by a 16 KiB chunk only when more of its blocks are live than ever before, and the chunks are kept until the last manager
and effect are gone (or a first manager fails to create). The pool trusts the size Effekseer passes to free, so safety
builds count the live blocks per class, assert on a double free or a wrong size, fill freed blocks with `0xaa` and
assert that no block is still out when the chunks are freed. Larger blocks go to the allocator directly: the renderers' vertex staging vectors, which reserve
their high-water size (a trail's vector grows until the longest trail has been drawn) and then stay. The hooks count in
the profiler under `effects`; a counting view passed as `Options.allocator` is unwrapped
(`profiler.CountingAllocator.unwrap`), so the game's tag does not count them again. With `Options.allocator = null`
Effekseer uses its own `new` and nothing is pooled or counted.

**Through global `new` (not pooled, not counted).** Measured with a `malloc` interposer around the wrapper's update, play
and record calls over 600 warm `efk-demo` frames: 2 calls, both in one `update` growing the `InstancePool` free-chunk
queue (a `std::deque`, 16 and 4096 bytes, high-water). `play` and recording made none. Before the
`RenderedInstanceContainers` patch, each `play` also allocated that vector through global `new` (33 mallocs in those
frames).

Measured by `zig build efk-demo -Deffekseer=true -- --check` (debug build, 11 effects, up to 905 live instances including GPU particles,
640x360 target): 14 recorded draws per frame (18 max), 5 pipelines (none created after warm-up), 87 KB uploaded per
frame, 2.5 compute dispatches per frame (after a four-second warm-up), GabKit allocation 0 bytes over 600 warm frames, 0 hooked allocator calls over
those frames (before the pool: 4.4 KB per frame). The check fails on a hooked call after warm-up.

## Conventions

- **Coordinates:** `setPixelCamera(width, height, x, y)` is an orthographic camera over the target's pixels: world x and y
  are pixels, y down, `x, y` the top-left corner. An effect played at a sprite's position draws there. Effekseer is
  authored y-up, so an effect's local +y points down the screen: use `setScale(h, 1, -1, 1)` to flip an effect that must
  look upright. Effekseer's Vulkan shaders negate clip y, and the camera's negative projection height cancels it. There
  is no depth buffer, so z does not order anything: draw order is the layer, then Effekseer's own order. Effects with
  billboards face the camera (+z); flat samples authored in the xz plane (rings, some ribbons) need `setRotation(h, pi/2, 0, 0)`.
- **Scale:** `LoadOptions.magnification` multiplies the effect's positions, sizes and speeds. Effekseer's unit is
  arbitrary (the square sample is 15 units wide): pick pixels per unit, for example 4 for the 15-unit square (60 px) or
  20 for the laser. Magnification is baked at load; `setScale` scales a playing instance. **Old effect files:**
  Effekseer scales a node's parameters by the load magnification only for format versions 8 and up (and files without a
  version). In versions 2 to 7 only some follow it: in the samples a model node's size does, but a ring's, a track's and a
  ribbon's do not (`Simple_Ring_Shape1.efk`, `Simple_Track1.efk`, `Simple_Ribbon_Parent.efk`), so those keep their authored
  size whatever `magnification` says. `loadEffect` logs that once per load when `magnification != 1` and the file is older
  than 8 (`Effect.version()` returns it); scale the playing instance with `setScale` or re-export the effect from a
  current Effekseer editor.
- **Blend and alpha:** the shaders output straight (not premultiplied) colour and the pipelines blend as Effekseer's
  reference Vulkan renderer: normal `src.rgb * src.a + dst.rgb * (1 - src.a)`, add `src.rgb * src.a + dst.rgb`, subtract
  reverse-subtract, multiply `dst.rgb * src.rgb`, opacity replaces; the target's alpha keeps the maximum. On an opaque
  target (the primary one) that is exact. Drawn into a transparent offscreen layer, normal and opacity effects leave
  premultiplied colour with coverage alpha and additive ones add colour and keep alpha, which is what the drawer's
  premultiplied sampling expects.
- **Culling and winding:** culling follows the node (`Front`, `Back`, `Double`); sprites are normally double sided. Which
  faces count as front depends on the camera: the recorder takes the sign of the determinant of view times projection
  when it records, and treats clockwise faces as front when it is negative (an ordinary right-handed camera) and
  counter-clockwise ones when it is positive. `setPixelCamera`'s negative projection height (it cancels the shaders' clip
  y negation) is the positive case. The tests render a lit cube under both cameras with a light on the camera side and
  one behind the cube, and the front faces must be the lit ones. Warm and play under the same camera, or the real draws
  create the other winding's pipelines. The rule assumes right-handed view matrices as `lookAt` builds them and a
  projection from `orthographic` (or an equivalent right-handed one, possibly with a negated height); a left-handed view
  would need its determinant sign reversed.
- **Lighting:** lit shaders use one directional light: `Manager.setLight(direction_to_light, colour, ambient)`, colours
  0xRRGGBBAA. Defaults are Effekseer's.
- **Texture sampling:** wrap (clamp, repeat, mirror) and filter (nearest, linear) per texture slot come from the effect; mips
  are sampled linearly. Missing textures draw white and missing normal maps draw a flat normal.
- **Colour space:** textures are sampled as stored (no sRGB conversion), as Effekseer's non-linear default.

## Supported and not supported

Drawn: sprites, ribbons, tracks and rings with unlit and lit shaders and the advanced variants (alpha texture, UV
distortion, blend texture, flipbook interpolation, edge and falloff colour, alpha threshold); models with unlit and lit
shaders (and normal maps); sprite sheets and UV animation; all five blend modes; layers; transforms; GPU particles (below).

Not drawn, each skipped cleanly (that draw is dropped and a line is logged once), and reported when the effect loads:

| Feature | What happens |
|---|---|
| Distortion and refraction | needs a copy of the target behind the effect; the node is skipped |
| Custom node materials (`.efkmat`) | the material does not load; the node is skipped |
| Soft particles (depth fade) | drawn when the frame has a `Scene3d` with `soft_particles` before the layer and the manager's camera was set with `setSceneCamera` ([Soft particles](#soft-particles)); in a 2D frame the fade is off and the particle draws fully |
| GPU particles on a device without compute | skipped, see below |
| Sound | Effekseer's sound hooks are not connected: the host plays none |

`effect.unsupported()` returns these as a packed struct of bools (`distortion`, `material`, `soft_particles`,
`gpu_particles`, `sound`), found by walking the effect's rendered nodes when it loads (and again after a reload). In debug
builds `loadEffect` logs one line per effect with a name and the features, for example `Effekseer: effect 'x' uses features
that are not drawn: distortion`. `zig build efk-demo -Deffekseer=true -- --check` prints a line for each demo effect that has any (none of the demo's do). Check it at load time
in your game and decide whether to drop or swap the effect. Wireframe mode, the back-buffer and depth callbacks are not provided.

## Soft particles

Effekseer's soft-particle fade (a node's `SoftParticleDistance`, set in the effect or by `Effect.setSoftDistance`) fades a particle where
it meets the geometry behind it. It works for effects drawn **after a 3D scene** that keeps its depth:

```zig
manager.setSceneCamera(camera, w, h);          // the scene's Camera and viewport size (its aspect): view, projection, soft particles on
effect.setSoftDistance(1.2, 0, 0);              // far (the fade length where it meets geometry), near, near offset: world units
layers = .{ .{ .scene3d = .{ .camera = camera, ..., .soft_particles = true } }, .{ .external = try manager.externalLayer(0) } };
try drawer.prepareSoftParticles(.{ .viewport = .{ w, h } });   // optional pre-warm of the kept depth
```

- `Scene3d.soft_particles` stores the scene's depth in a dedicated texture ([3d.md](3d.md#soft-particles-g3-4-phase-2)); the effects layer's
  draws bind it as Effekseer's depth texture (`SetDepth`, at the shader's depth slot) with the camera's reconstruction parameters, so the
  fade is Effekseer's own shader code. The depth is reversed-Z (0 is far); the bridge hands Effekseer the projection's z terms so its
  `depth = (z * v44 - v34) / (v33 - z * v43)` reconstruction is the view depth, and the vertical texture style of the background is flipped
  to match the Vulkan-clip camera Effekseer's shaders want.
- `Effect.setSoftDistance(far, near, near_offset)` replaces the distances of every rendered node of the effect (all zero turns the fade off).
  Effekseer multiplies them by the effect's magnification; the setter divides that out, so the arguments are world units. The effect
  remembers the last values and applies them again after `reloadEffect` (a reload otherwise restores the file's own), and
  `unsupported().soft_particles` is refreshed by the setter and by a reload.
- `setSceneCamera(camera, w, h)` takes the aspect from the scene's viewport `w` x `h` like the drawer does for the scene, so the effect and
  the scene project alike; pass the viewport's logical size (0 keeps the camera's own aspect).
- `setCamera` and `setPixelCamera` turn the fade off again. A frame with no scene that keeps depth before the layer draws the effect whole,
  with no depth sampler bound, byte for byte as before. The scene must fill the target (the fade reads the depth by screen position). One
  soft scene per frame. The scene's depth is bound only for effect layers drawn after the scene's pass; a layer before it (or in a pass
  before it) draws whole, on the zero-weight path, so it never samples a depth that was not written this frame.
- `effect.unsupported().soft_particles` now only says that a node has a soft distance, so the fade needs a scene depth (it is drawn whole without one).
- Tests: `tests/efk_render.zig` (the effect is whole with the flag off, faded below the ground and partly faded at the contact with it on, whole above it, still whole with `setCamera`, and whole for a layer drawn before the scene); `zig build efk-demo -Deffekseer=true -- --soft [--off | --ab] [--shot | --video | --check]`.
- Limits: the depth is the **opaque** depth (blended meshes and billboards are not in it); no soft fade between two effects; Metal, Mali and Adreno untested.

## GPU particles

GPU particles are a preview feature of Effekseer 1.8 (nodes with the GPU particles option). Their emitters, particle and
trail pools live in GPU storage buffers: `gpu_particles_clear_cs`, `spawn_cs` and `update_cs` run in compute passes
(read-write storage for particles and trails, read-only emit points for model emitters, a 3D noise texture and a gradient
texture) and `gpu_particles_render_vs/ps` draw them with vertex-stage storage reads and one instanced draw per emitter
(`InstanceCount` is the emitter's particle slots, no indirect draw). Buffers carry the usage flags compute read, compute
write and graphics read. The pool is shared by all playing effects: `Options.gpu_particle_capacity` (default 65,536 particle
slots at 80 bytes, 5 MB, plus four times as many 16 byte trail slots, 4 MB); an emitter that finds no room does not play.

Effekseer's `RenderFrame` ignores layers, so the host calls it once per layer with the other layers' emitters hidden:
`.external` layers and `setLayer` work for GPU particles as for everything else.

**Capability check.** Effekseer's update and clear shaders use 256 threads per workgroup, but Vulkan guarantees only 128.
SDL 3.4 does not expose the limit, so the host's Vulkan probe reads `maxComputeWorkGroupInvocations` and
`maxComputeWorkGroupSize[0]` of the selected device (`Device.max_compute_threads`; Metal allows 1024), and `Manager.init`
additionally tries to create the three compute pipelines. If either fails GPU particles are off for that manager: the
nodes are skipped (logged once, `Manager.gpuParticlesSupported()` is false, effects report `gpu_particles` in
`unsupported()`), nothing else changes and nothing crashes. `Options.gpu_particles = false` forces it. When the device
supports them the effect's `gpu_particles` flag is clear. No 128-thread shader variants exist: the clear and update
dispatch math (`ParticleSize / 256` groups) and the shaders' local size would both change.

**Needs a device check.** Verified here on lavapipe and an RTX 3060 only. Mobile drivers differ in workgroup limits,
storage buffer limits per stage (the vertex shader reads two) and Metal's buffer index layout (`shaders.sh` produces MSL
with storage buffers behind the uniforms; it is checked by parsing, not compiled): test a phone before shipping GPU
particles.

## Hot reload (development)

`Manager.reloadEffect(effect, bytes, loader)` replaces an effect's data in place through Effekseer's reload path. The
effect's playing instances are rebuilt from the new data and fast-forwarded to the frame they had reached, so handles stay
valid and the effect keeps running from where it was (it does not restart). Textures, models and curves are read again
through `loader`; the old ones are released. The new data is parsed first: a bad or half-written blob returns `BadEffect`
and leaves the old effect untouched. It allocates and is for development builds.

`host.efk.Watch` is a polling helper: `Watch.init(io, path)`, then `watch.poll(io, now_ns)` returns true once per change of
the file's modification time or size. It looks at the file system at most once per second (`now_ns` is any monotonic clock
the caller owns, for example `SDL_GetTicksNS`), starts no threads, uses no inotify and allocates nothing. A file that
disappears and returns counts as changed. `zig build efk-demo -Deffekseer=true -- --watch DIR` reads the demo's effects (by file name) and
their textures from DIR, so edit an effect in Effekseer's editor, export it there and the running demo reloads it.
Android and iOS keep effects in the app bundle: `Watch` is `void` there, and `reloadEffect` is the only piece you could
drive from your own source.

## Effekseer for Unity users

| Unity (Shuriken) | Effekseer |
|---|---|
| Particle System, sub-emitters | The node tree: each node is a particle type; child nodes are spawned by their parent's particles (sub-emitters) and follow them (inherit position, rotation, scale, colour). One effect file (`.efkefc`) holds the tree. |
| Main module (duration, lifetime, start speed, start size) and Emission | A node's basic settings (life, "generation" start and spacing) and spawn settings: how many instances (count), how often (interval), delay, and loop of the whole effect. |
| Shape | Spawning method: point, sphere, circle, line, model surface or vertices. |
| Velocity, Force and Size over Lifetime, Rotation, Color over Lifetime | Position, rotation and scale each have a type: fixed, random, PVA (position, velocity, acceleration), easing between two values, F-curve (a curve over time per axis), and colour has fixed, random, easing, F-curve and gradient. Forces (vortex, turbulence, attraction, gravity) are per node. |
| Renderer modes: Billboard / Stretched, Mesh, Trail | Node render type: sprite (billboard, fixed axis, directional), ribbon (a strip between a node's instances), track (a trail with three colour and size zones), ring (a disc or arc), model (a `.efkmodel` mesh). |
| Texture Sheet Animation | UV animation: fixed, scroll, F-curve, flipbook (cells with loop or interpolation). |
| Material (shader, blend mode) | Blend type per node: opacity, normal, add, subtract, multiply; unlit or lit; optional alpha texture, UV distortion, blend texture and edge or falloff colours; custom materials (`.efkmat`) exist in Effekseer and are not drawn here. |
| Sorting layer, order in layer | Draw order is the host's layer (`Manager.setLayer`) then the node's priority and the effect's creation order. |
| Prewarm, Play On Awake, Stop Action | Effects play from `Manager.play`, end by themselves or `stop`; `setSpeed` and `setPaused` slow or hold an instance. |

Workflow: author in Effekseer's editor, export `.efkefc` with its `Texture/` and `Model/` folders, load with the base
path of that folder. In our 2D world 1 world unit is one pixel after magnification, y is down and effects are drawn by
layer between your sprite layers (see Conventions). Before using a sample, check `unsupported()`.

## Tests, demo and tools

All of these need `-Deffekseer=true`.

- `tests/efk.zig` (headless): loads Effekseer's MIT samples from `tests/data/efk/`, steps them in exact increments, checks
  counts, transforms, the file loader, the allocator contract, the unsupported feature flags, reload and the file watch.
- `tests/efk_render.zig` (lavapipe or any Vulkan/Metal device, skipped without one): placement and y direction, layer order
  against sprite layers, additive versus opaque blending (rendering on black and on grey), textured draws, lit instanced
  models, culling under both camera handedness, every blend mode's pixels (opacity, normal, add, subtract, multiply),
  pipeline keys, the frame-failure recovery, reload keeping its magnification, GPU particle sprites, trails and meshes, reproducible runs, the capability-off path and zero allocation
  and pipeline growth in warm frames.
- `zig build fx-bench -Deffekseer=true` plays one of the samples next to GabKit's particle module and prints the CPU, draw, upload and
  allocation comparison (see `docs/particles.md`, "Benchmark vs Effekseer").
- `zig build efk-demo -Deffekseer=true` (`--check`, `--shot FILE.png [--at S]`, `--video FILE.mp4 --seconds S`, `--only EFFECT`,
  `--watch DIR`) draws a ground, effects layer 0, a translucent pillar and effects layer 1. The effects are Effekseer's
  samples (MIT) in `tests/data/efk/`.
