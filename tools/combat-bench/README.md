# Sunward Relay

GabKit's combat performance gate. A portrait battle runs a 3x3 equipment grid against three automated waves at 60 Hz on
GabKit's seeded `Rng`, and a stress mode, Siege, defends a core against 480 enemies and up to 727 projectiles. Both draw
through the engine's real render path: the GabKit UI baker, layout, draw-list and shaped text, and the SDL host drawer.
Arena, fighters and effects are small original pixel sprites and world quads; the HUD is baked from
`assets/hud/*.ui.zon` and driven through U4a's typed bindings.

This is a separate package (like `tools/render-bench`) that depends on the GabKit root, `ui` and `host` by path. Zig 0.17.1.

## Run the gate

Only for changes to per-frame code (host rendering, UI layout, draw and text, animation, sequencing and similar hot
paths) or when asked; see GabKit's `AGENTS.md`.

```sh
cd tools/combat-bench
zig build check                         # headless, no GPU, hermetic, ReleaseSafe
zig build bench                         # real GPU, offscreen, ReleaseFast; compares with baselines/<adapter>.zon
zig build bench -- --record             # rewrite the baseline for this adapter
zig build bench -- --no-gate            # run an adapter that has no baseline, with no timing gate
zig build bench -- --shot-dir DIR       # also write the four relay and four siege PNGs
zig build test --summary all            # unit tests: rules, HUD hit testing, world recorder, baseline helpers
```

### check

Both replays (the relay and the 480-enemy siege, fixed seeds) run through simulation, HUD update, layout, draw-list
emission and the host drawer's CPU-side batching, on a headless drawer (`gpu.HeadlessDrawer`, which runs the same
`prepareCpu` that `Drawer.render` runs before it touches the GPU). It needs
no GPU, no window and no network after the Zig global cache is filled. It fails on:

- **Determinism.** Golden outcome numbers (the relay result, the siege totals and peaks) and two hashes per replay:
  the simulation state after every tick, and what the host batched for every frame: its quad and draw counts plus
  `Drawer.frameDigest` (every vertex, positions quantized to 1/64 px, and each run's texture order, clip and counts).
  The warm-up pass must hash the same as the measured pass. Scene and view maths use GabKit's `dmath` (never `@sin` or
  `@cos`, which lower to the platform libm), so the inputs are bit-exact; the host's own rotated-sprite vertices still use
  the platform `@sin`/`@cos`, so the hashes are exact for one toolchain and target. `check` builds the host with
  `-Dcheck-revision` (the revision-contract fingerprints of the Siege HUD's cached layer). `src/golden.zig` holds the goldens; a legitimate
  change (rules, art, draw-list shape) edits that file in the same commit and says why.
- **Allocation.** Each replay runs twice: the first pass is the warm-up (it rasterizes every glyph the HUD shows and grows
  every scratch list), the second is the gate. A counting allocator wraps everything the frame touches (the world recorder,
  the HUD screen and its text engine, and the host drawer) and counts every call around each measured frame, and FreeType's
  own allocator (which also carries HarfBuzz) and SDL's allocator (hooked) are counted too. All must be zero. There are no
  third-party exceptions today. The warm-up pass is capped as well: its allocator calls, bytes and FreeType calls stay
  under the committed ceilings in `src/warm_ceilings.zon` (a table per replay: `calls`, `bytes` and FreeType/HarfBuzz
  `native`; `siege` covers its materials, post and lit variants), so growth that never settles cannot hide in it. A failure
  prints the value, the ceiling and that file; raise a ceiling there in the commit that legitimately grows the warm-up.
- **Caps.** Peak vertices and draw calls per replay stay within the ceilings in `src/golden.zig`.

It prints CPU time per frame (median, p95) and does not gate on it.

### bench

Both replays on the default adapter, offscreen through the GabKit host drawer at 600x960. Each frame is timed from the
simulation step to the GPU fence, so it is CPU plus GPU; warm-up and screenshot I/O are excluded. Two unmeasured passes
prime the driver and glyph atlas (SDL's Vulkan backend grows each pooled command buffer's resource-tracking arrays the first
time it records the busiest frame, and which pooled buffer a frame gets is not fixed). They hash every batched frame, which must
equal the golden hashes `check` holds, so the real path is proven to batch what the headless path does. Then three timed
passes run under the same zero-allocation probes (Zig, SDL, FreeType and HarfBuzz) and the best of them, per metric, is
compared with `baselines/<adapter-slug>.zon`, which must have been recorded on the same adapter name. It exits non-zero when the median or p95 is above `baseline * 1.10 + 0.02 ms`. The 0.02 ms
slack keeps a frame of 0.1 to 0.3 ms from failing on timer and scheduler noise that a ratio alone would call a regression.
The outcome numbers and caps are checked too.

A software adapter (llvmpipe, lavapipe) runs for correctness only, prints "no timing gate" and exits 0. A hardware
adapter with no baseline (or one whose baseline names another adapter) exits non-zero: record it with `--record`, or run
`--no-gate` for a look with no timing gate. The host drawer has no MSAA, so the bench prints 1 sample. A deliberate slowdown re-records the baseline with
`--record` in the same commit, with the reason in the message.

Select the adapter with Vulkan's usual environment (`VK_DRIVER_FILES`, `VK_ICD_FILENAMES`); leave them unset for the GPU.

On a Linux machine with a hybrid CPU (performance and efficiency cores, such as the i5-13600KF the RTX 3060 baseline was
recorded on), the bench pins itself and every thread it starts to the cores with the highest top clock and prints
`pinned to the N logical CPUs ...`. Unpinned, the scheduler moved some passes to an efficiency core, where the relay runs
at 0.168 ms instead of 0.108 ms: the relay p95 then swung from 0.116 to 0.175 ms between runs of the same commit, around
its 0.148 ms limit (GKIT-92). A CPU whose cores all have the same top clock is left alone.

### world-siege

The siege's simulation alone (no GPU, no rendering, no HUD) on its plain arrays and on GabKit World containers
(`src/world_siege.zig`), from the replay's seed, to measure what a game written on `gabkit.world` pays. Not a gate.

```sh
zig build world-siege                                  # ReleaseFast: 480, 2048, 8192 and 16384 enemies, 5 passes
zig build world-siege -- --scales 480,2048 --passes 3 --ticks 600 --phases
zig build world-siege-debug -- --scales 480            # the same in Debug
zig build world-siege-exe                              # install both to zig-out/bin, for a timing run on its own
```

Seven variants per scale: `arrays` (`siege.SiegeOf`), enemies in a World `List` (columns, rows), enemies in a World
`Table` through its checked iterators (`Table columns`, `Table rows`: `col()` or `rows()` searches) and through its
dense view (`Table dense col`, `Table dense rows`: the `.sweep = .dense` option, searches in the nested
`denseOf(...).nextRun()` form, the update over `dense()`); shots and effects are `List`s in every World form. Nothing
adds or removes an enemy before the cleanup, which is what the dense view needs; the Table cleanup removes through the
iterator (`removeCurrent`). The rules pick the first enemy a shot overlaps and break ties by position, so only the
`List` keeps the arrays' swap-remove order and replays them exactly (the unit tests prove it tick for tick and against
`golden.siege.state_hash`; the tool fails if a List run's digest differs). A `Table` reuses freed slots and never moves
rows, so it fights its own, equally valid battle; its four forms must agree (the tool fails otherwise, and the unit
test compares them row by row every tick). Each scale prints the best pass's median and p95 tick time, nanoseconds per live enemy and shot, allocator
calls per tick (counted, must be 0) and the battle's totals; `--phases` adds the time of each phase of `step`. Larger
scales (`siege.stress`) grow the projectile and effect pools and the core's HP and ward by the crowd's factor.

## Play it

```sh
zig build run         # the portrait battle in a window
zig build siege       # the 480-enemy siege in a window
```

Relay: click a module and then a second slot to swap them; neighboring coils charge spark lenses faster. Click **Start
relay** or press Space or Enter to run the battle, **R** restores the default layout, **Esc** closes. Siege: choose the
starting crowd (240, 360, 480) before launch, switch Cascade, Bulwark and Overdrive in combat, press Space to start or pause
and **R** to reset. The window letterboxes the 600x960 canvas.

## Layout

| Path | What |
|---|---|
| `src/combat.zig`, `src/siege.zig` | The rules, on GabKit `Rng` and `dmath`; no rendering |
| `src/scene.zig`, `src/siege_view.zig` | What each game draws: world art, the Siege field, damage numbers |
| `src/draw.zig` | The world recorder: sprites, solid quads, rotated bars for lines and arcs, into preallocated `gpu.World` lists |
| `src/hud.zig`, `src/panel.zig` | The baked screens: text engine, typed node bindings, hit testing, the frame's layers |
| `src/render.zig` | The renderer behind a replay: headless, offscreen on a device, or a window |
| `src/replay.zig` | The two scripted replays, shared by `check` and `bench` |
| `src/check.zig`, `src/bench.zig`, `src/golden.zig` | The two gates and their committed numbers |
| `src/warm_ceilings.zon` | The warm-up allocation ceilings `check` gates on, per replay |
| `src/world_siege.zig`, `src/world_bench.zig` | The siege on World containers and `world-siege`, which times it against the arrays |
| `baselines/` | One `.zon` per measured adapter |
| `assets/hud/` | HUD `.ui.zon` sources and small skin textures; `assets/pixel/` the sprites |
| `reference/` | Historical: the numbers and notes from the standalone version that carried its own SDL backend |

`python3 tools/bake-pixel-art.py` (Pillow) regenerates `assets/pixel/`. Fonts are GabKit's bundled Noto Sans; its licence
is `assets/OFL-NotoSans.txt`.
