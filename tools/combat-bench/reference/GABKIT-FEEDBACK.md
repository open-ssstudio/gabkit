# GabKit feedback from Sunward Relay

The desktop bench consumes GabKit main at `bbcd817`. Its HUD uses U2 for the baked UIB, retained tree, layout, hit testing, and emitted commands. U3 supplies shaped SDF text, one bitmap HUD style, and the shaped damage numbers. The game uses simple pixel art. All integration changes live in the consumer.

## Bugs and API friction

- **P1 · U2 plus U3 fails to compile as a normal consumer.** With `.text = true`, `ui/build.zig:230–235` creates a standalone module directly rooted at `ui/src/text_api.zig`. U2 also owns that file through relative imports, including `ui/src/root.zig:6` and `ui/src/tree.zig:5`. An executable with both imports gets Zig's “file exists in modules 'gk_ui' and 'gk_ui_text_api'”. The bench removes the unused U2 import edge and gives U3 a consumer-side module that aliases U2's actual types (`build.zig:13–22`, `src/text_contract.zig`). This preserves type identity through the vtable. Prefer a single shared named-contract import throughout U2 and U3 so the shim can go away.
- **The baker is awkward to depend on.** `ui/build.zig:18` returns early for package consumers, before registering `ui-bake`. The bench writes a slim build-time executable around `readDir`, `build` and `uib.write` (`tools/bake-hud.zig:4`). A published bake step or executable artifact would remove the wrapper. Zig’s directory argument alone also reused a stale UIB after a child moved; the build now declares the ZON and both PNGs as explicit file inputs. A small canonical ZON screen example would also help: `ui/src/zon.zig:171,385` accepts bare numbers for pixel sizes and diagnoses the in-memory `.{ .px = 24 }` spelling as an unknown tag.
- **Node binding requires handwritten glue.** The bench resolves and caches named paths once into a typed struct (`ui/src/tree.zig:185–191`, `src/hud.zig:39)). The U4a typed binding work can own this. Hit testing already handles the input areas and layering, and remains separate from game events.
- **Text effects are split across three contracts.** `ui/src/draw.zig:25–36` gives glyph commands an outline and an optional shadow. `ui/src/emit.zig:103–115` emits the outline only. The desktop SDF shader accepts a glow at `ui/render/shaders/sdf.fs:28–29,50–52`, but the draw command exposes no glow. The bench implements outline and shadow, applying shadow to the damage glyphs it builds directly. The caller must also supply canvas scale and derive the texels-per-device-pixel ratio from the glyph rectangles. The shared command should carry a fully specified effect contract, including units and padding behavior.
- **Atlas lifecycle is easy to get out of order.** Prepare layouts and emit all glyphs before calling `takeUploads`, then copy every upload before drawing. `ui/src/text_api.zig:65–75,88–89` gives the data structures and lifetime; the first full-page guarantee is covered in `docs/text.md`. A shared host adapter can enforce the order and own texture allocation. At zero fill, `setPaintTransform` rejects `sx = 0` (`ui/src/tree.zig:354–356`), so the bench hides zero-width fills and uses positive paint scales for the rest.

## What the SDL host can own

- `src/sdl_draw.zig` lowers the whole U2 command list. It resolves document-local texture IDs, expands nine-slices, intersects nested scissor rectangles, binds stable glyph atlas IDs to R8 textures, and batches consecutive draws by texture, clip, and shader state.
- `src/gpu.c` owns SDL device and window lifecycle, portrait letterboxing and pointer mapping, the vertex upload ring, R8 texture rectangle upload, MSAA resolve, the swapchain and optional fenced screenshot readback. The scene, HUD state, equipment, sprite paths and colors all stay on the consumer side.
- A GabKit host should also own the shader build path, texture-loading and atlas growth policy, and a reusable offscreen conformance fixture. The consumer currently carries a small Linux bootstrap because the machine ships the SDL3 runtime SONAME without developer headers or an unversioned link.

## SDL GPU and shader notes

- No `glslc` or `glslangValidator` was available on the machine. `tools/compile-shaders.py` invokes the installed `libshaderc_shared.so.1` directly and emits Vulkan SPIR-V. The fragment sampler is set 2/binding 0 and fragment uniforms set 3/binding 0. SDL's shader creation info must advertise both, and uniform pushes go to the command buffer for subsequent draws. The C batch ABI packs scalar fields before the vectors, so the three `vec4` values are copied to aligned storage before the push (`src/gpu.c:390–393`).
- SDL uses Y-up NDC and Y-down viewport/texture coordinates, including for the Vulkan backend. Only the pixel-to-NDC vertex conversion flips Y. Scissors use top-left pixels. The same aspect-ratio fit must be applied in swapchain pixels for the blit and logical window coordinates for pointer hit tests (`src/gpu.c:28,301,398`).
- The first atlas upload initializes the R8 texture and subsequent packed rectangles update it in place (`src/gpu.c:108–160`). Cycling a partial page could lose previously uploaded glyphs. SDL's zero row-pitch and layer-height fields select tightly packed source data. The upload data is copied to SDL staging before the next text snapshot.
- A minimized or unavailable swapchain can return success without a texture. The desktop path cancels that command and throttles the loop. Offscreen readback runs after the MSAA resolve and waits on a fence before mapping the transfer buffer. In the sandbox SDL Vulkan selected llvmpipe; a hardware run needed device access and identified the RTX 3060 explicitly.

## Measured frame times

RTX 3060, Vulkan, 600×960, 4× MSAA, 780 samples after a 30-frame warm-up. Each sample spans the 60 Hz simulation tick, HUD layout and draw-list handling, GPU submission and fence wait. PNG capture and window presentation are timed separately from this loop.

| Build | Median | p95 | Peak vertices | Peak draws |
| --- | ---: | ---: | ---: | ---: |
| Previous hand-written HUD, bitmap text and detailed art | 0.123 ms | 0.141 ms | 3,258 | 45 |
| Reviewed U2/U3 HUD, generic drawer and simple pixel art | 0.155 ms | 0.201 ms | 3,846 | 57 |

The two runs used the same battle seed, wave progression, target size, GPU and MSAA settings. Their art and UI workloads differ. The figures describe each build's whole replay and do not isolate the cost of the HUD migration. An earlier U2/U3 capture gave 0.114/0.125 ms before the final review fixes. Treat these short desktop measurements as sample runs. Mobile and Unity comparisons remain unmeasured.

The final replay ended with 38 HP left. U2 recorded 76 rebuilds and 697 patches. U3 used two 1024² R8 pages (2 MiB), sent 11 uploads totaling 2,416,640 bytes, and recorded zero evictions. The application did not instrument allocation counts. The nine pixel-art PNGs occupy 9,311 bytes in total.

Verification covered all ten headless tests, including hit testing a moved module, charge-track visibility, nested scissors, and nine-slice geometry. The SDL desktop swapchain rendered successfully. A separate 32×24 offscreen test verified that an empty list clears and captures a frame. The 518-frame, 30 fps recording decodes successfully.

The source measurements are [current frame times](frame-times.csv), [capture log](benchmark.txt), and [prior baseline](bitmap-baseline/frame-times.csv). Rendered artifacts are [prepare](01-loadout.png), [hit](02-impact.png), [boss](03-boss.png), and [gameplay](gameplay-pixel.mp4).

## Sunward Siege stress workload

Siege uses GabKit `86deab6`, including `gabkit.Rng` and `gabkit.numeric.dmath` for the seeded simulation. A second UIB screen reuses the SDL backend, shaped styles, atlas upload path, and paint-only progress fills. It still requires app-side node bindings and explicit atlas upload ordering (`src/siege_view.zig:99–114,221–227`). The new screen uses the same text contract shim described above.

- The run peaked at 12,462 submitted vertices and 89 draws. The previous 12,288-vertex staging capacity was too small. The consumer raised the fixed capacity to 49,152 in `src/sdl_draw.zig:55` and `src/gpu.c:8`. A shared SDL host should own a single buffer limit or a growth policy so CPU staging and GPU allocation stay in sync. The SDL backend contains no siege types.
- The benchmark runs a simulation tick, updates the HUD, and submits the frame through its GPU fence (`src/siege_run.zig:75–82`). It excludes presentation and PNG readback. The existing Vulkan shader build, SDF/bitmap atlas binding, and four-sample resolve paths also serve this screen. The run was measured on the physical GPU because the sandbox selects llvmpipe.

On an RTX 3060 at 600×960 with Vulkan and 4× MSAA, 1,200 samples after a 90-frame warm-up measured **0.255 ms median, 0.291 ms p95, and 0.393 ms p99**. The replay sustained 480 enemies and peaked at 727 live projectiles and 89 live effects. It launched 7,141 projectiles with zero dropped emissions. The 20-second run ended at 545/1,000 core HP, after 460 chain jumps, 21 shatters, 42 shard hits, and 5,822 reflections. These numbers describe one desktop replay. Performance in Unity remains unmeasured.

All 15 headless tests passed, the siege window rendered on the RTX 3060, and the 672-frame video decoded successfully. A fresh run of the original battle reproduced its four screenshots byte for byte.

[Frame times](siege-frame-times.csv) · [Capture log](siege-benchmark.txt) · [Preparation](siege-01-prepare.png) · [Crossfire](siege-02-crossfire.png) · [Overlapping reactions](siege-03-reactions.png) · [Gameplay](siege-gameplay.mp4)
