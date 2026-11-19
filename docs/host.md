# GabKit SDL host

The `host/` package exports `gk_host`. A game imports it for SDL callbacks, platform input and the SDL GPU
drawer. Game rules, saves, tweens and sequencing stay in the game and GabKit core. The drawer accepts world
layers and the same `gk_ui.draw.Command` stream used by the raylib tools.

## App callbacks

A game defines `pub const config: host.app.Config` and five methods.

```zig
pub fn init(game: *Game, ctx: *host.app.Context, argv: [][*c]u8) !void
pub fn event(game: *Game, ctx: *host.app.Context, event: host.app.Event) !void
pub fn tick(game: *Game, ctx: *host.app.Context, dt: f32) !void
pub fn frame(game: *Game, ctx: *host.app.Context, alpha: f32) !void
pub fn quit(game: *Game, ctx: *host.app.Context) void
```

The desktop entry point calls `host.app.Callbacks(Game).run(argc, argv)`. A mobile entry point calls
`Callbacks(Game).exportMobile()` at comptime and compiles `host/src/main_callbacks.c`. Initialize game
fields in `init` and release partially created resources with `errdefer`. `quit` runs after successful
initialization, before the shell releases the window and GPU device. Set `ctx.stop` to exit.

Elapsed time is accumulated in integer nanoseconds scaled by the configured tick rate. `tick` receives
`1 / hz` seconds. The shell drops whole ticks above `max_catch_up` and keeps the fractional remainder for
interpolation. Foreground frames begin with a cleared clock after a background transition. SDL app events may
arrive on a platform thread. The shell records lifecycle changes atomically and invokes game code and GPU
operations on the main thread. On suspension it cancels active input and stops ticks and drawing. Preserve
SDL GPU resources across suspension. SDL's Android backend owns surface and swapchain recovery. The shell
uses the nonblocking Android event pump to deliver low-memory notifications while paused. Handle
`error.SwapchainUnavailable` by skipping presentation until a swapchain image is available. Creation, acquisition
and submission failures return errors with details in `SDL_GetError()`. A failed GPU device ends the example.

`ctx.metrics` holds window coordinates, drawable pixels, display scale and pixel density. Pass
`ctx.metrics.apply(&tree)` to `ui.layout.ensure` to apply drawable-pixel safe insets to the UI root. Refresh
drawable-sized targets on `.resized`. Pointer positions are drawable pixels. The shell tracks one active
mouse or finger and passes its gestures through `ui_policy.input.Tracker`. A game can hit-test a press and set
`ctx.pointer.handled`. SDL back-key presses become `.back`. Call `ctx.startText(area, cursor)` and `ctx.stopText()`
for a field. The optional IME area uses SDL window coordinates. Committed text and preedit ranges arrive as
`.text` and `.editing`. Event slices and raw SDL events are valid only during the callback.

## Drawing and uploads

1. Load encoded PNG bytes supplied by the host with `Drawer.loadPng` (SDL 3.4's `SDL_LoadPNG_IO`), or use
   `loadRgba`. Keep a texture slice indexed by the UI model's texture table. The caller releases textures.
2. Apply UI mutations, lay out the tree and build or retrieve the draw list. Call the text engine's
   `takeUploads` after collecting glyphs. Pass that snapshot and the tree's device-per-canvas scale as
   `Frame.text`. Keep uploads valid until `render` succeeds so a failed frame can be retried.
3. Call `Drawer.render` with a same-device RGBA8 `Offscreen`. Optional world commands draw below and above the
   UI. Sprites rotate in radians around their destination center after applying per-axis scale. Solid quads
   use a reusable white texture.
4. Present with `Offscreen.present` or read top-down RGBA with `readRgba`. The latter takes a caller-owned slice
   and waits on a fence. `writePng` makes an opaque PNG for comparison with `ui-shot`.

Quads and nine-slices use the raylib backend's triangle order, point filtering by default, and rounded
destination borders. Nested clips intersect and restore the enclosing clip. Batches share texture, pipeline,
filter and clip without reordering commands. Bitmap glyphs sample single-channel coverage. SDF glyphs use
bilinear sampling and the compositing math described in [the text contract](text.md). Outline and shadow lengths
are interpreted in canvas pixels. The drawer derives antialiasing softness from the glyph's device-to-atlas scale.

The drawer creates one R8 array per glyph mode on first use, with dimensions and layer counts from its options.
Page IDs map to stable array layers, and a smaller bitmap page occupies the top left of its layer. The defaults
match the shaped engine's documented atlas budget. Set the options for engines with a larger budget. A new text
engine needs its own drawer and its own atlas uploads.

At initialization the drawer reserves CPU vertex, batch and upload metadata storage, a persistent GPU index
buffer and three fenced slots with persistent GPU vertex and transfer buffers. Each frame copies vertices and
updated atlas rectangles via the next slot. Atlas writes are ordered ahead of draws in the same command
buffer. GPU/SDL internals manage their own command memory. First atlas sight, asset loads, target creation,
and screenshot buffers are outside the warm draw loop. Capacity errors are reported instead of growing the
drawer mid-frame. The shot benchmark measures host allocator usage across the cached-frame path.

## Build and tools

```sh
cd host
zig build test --summary all
zig build
zig build shaders
zig build cross
```

Normal builds embed checked-in SPIR-V and MSL. `zig build shaders` uses CMake and Ninja to build pinned glslang
without SPIRV-Tools and pinned SPIRV-Cross, then regenerates all three shaders and their SHA-256 manifest.
The test checks both sources and generated files against that manifest. DXIL is deferred.

Linux builds the pinned SDL 3.4.20 release with CMake and Ninja and includes the offscreen video backend.
The castholm SDL build's Linux dependency bundle was unavailable in the offline cache. A patch to the SDL release
checks the reported physical-device API version when SDL ranks Vulkan GPUs and keeps queued input events on
the main thread. The drawer requests Vulkan 1.1, an R8 sampled array and an RGBA8 color target. iOS uses Metal
and the MSL shader set.

`zig build shot --` accepts the same arguments as `ui-shot` and can append `--benchmark 240` for fence-complete
frame latency. Set `VK_DRIVER_FILES` to select a local Vulkan ICD. `zig build sdf-shot -- <out.png>` renders the
outline and shadow fixture. The portrait example takes a Forge `.uib`, its asset base directory, a BMFont
project directory and an optional snapshot path. Drag or wheel-scroll and tap to highlight the hit node.

```sh
zig build example -- <resss02.uib> <asset-base> <Gum-project-dir> [screenshot.png]
```

## Mobile

The root `zig build cross` also invokes the host cross build. The host produces
`host/zig-out/cross/{arm64-v8a,x86_64}/libmain.so` for Android API 29. Each library links the SDL Android
backend and exports the JNI and app entry points. The iOS arm64 `libmain.a` contains the Zig app callbacks and
drawer. Final iOS app linkage requires the iOS SDK, SDL's iOS build and the C main-callback shim. iOS packaging
is deferred.

With a JDK on PATH, package the demo using the SDL Java glue installed by the build.

```sh
cd host
zig build cross android-java
scripts/package-apk.sh "$HOME/Android/Sdk" 36.0.0 35 artifacts/h1/gabkit-host.apk
```

The script compiles the Java sources, runs D8, packages and aligns both ABI libraries, and verifies the signed
debug APK. It requires the Android SDK platform and build-tools, plus `javac`, `jar`, `keytool` and `zip`.
