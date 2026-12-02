# Performance: profiler, budgets, captures

Read this when you instrument code, check frame cost or allocations, set a performance budget, compare two builds, or
touch per-frame code. The full reference is `docs/host.md` "Frame profiler" and `docs/formats/gkprof.md`.

The profiler (`host.profiler`) is compiled in when the host option `profiler` is on (Debug by default). Off, every call
is a no-op with no storage, so instrumentation can stay in shipped code.

## Instrument

```zig
const zone = host.profiler.zone("game.battle"); // name is comptime; timeline only
defer zone.end();
```

- `host.profiler.zone(name)` records a nested timeline zone. `host.profiler.scope(name)` also keeps per-frame totals
  (24 distinct names per frame) and hardware counters for `scope:NAME` budgets. End a zone on the thread that began it, in reverse order.
- Name zones `game.<system>` so they sort apart from the host's (`frame.tick`, `frame.draw`, `host.drawer.*`,
  `gpu.split.*`).
- Worker threads: `host.profiler.registerThread("ai-worker")` before recording, `defer host.profiler.unregisterThread()`,
  `host.profiler.workerIdle()` after each job.
- `host.profiler.mark("boss_spawn")` records an instant; `host.profiler.plot("enemies", count)` records a sample.
- Allocate through the host's game allocator (`engine.appOf(ctx).gpa` in an engine game, `ctx.gpa` with host
  callbacks): the profiler counts it under the tag `game`. For another bucket keep a
  `host.profiler.CountingAllocator{ .backing = backing, .tag = "assets" }` at a stable address and use `allocator()`.
  Any counted allocation after the first frame sets `alloc_violation`.
- Every counted tag also counts its successful allocations and frees per frame (`FrameStats.tags`; the `tag_allocs` object
  in `gk-ctl profile` frames, `{"TAG":{"allocs","frees","live_bytes"}}`), so a budget can name the system that allocates
  (below). A frame holds 16 tags; `tags_dropped` counts the rest. The host's tags include `game`, `render`, `text`,
  `audio`, `ui` and, with Effekseer, `effects`.

## Measure a running game

Start a Debug build with `--gk-listen` (or under a script), then:

| Command | Gives |
|---|---|
| `gk-ctl profile 60` | JSON of the newest frames: `frame_ms`, `cpu_ms`, `gpu_ms`, stage times, draws, uploads, allocs |
| `gk-ctl profile top --frames 120` | The most expensive zones |
| `gk-ctl profile zones`, `gk-ctl profile spikes --ms 20` | Timelines of the latest frame; frames over the threshold |
| `gk-ctl profile capture 120 --out f.gkprof` | A capture file in the game's `--gk-out` directory |
| `gk-ctl profile capture-spike --ms 20 --before 30` | A capture around the next slow frame |
| `gk-ctl profile show` / `hide` / `toggle` | The on-screen overlay |
| `gk-ctl profile gpu-sync-on` | Wait for each frame's fence so `gpu_ms` is tighter (perturbs timing) |

Offline, with `gk-prof`: an `addGame` game runs it as `zig build gk-prof -- ARGS` from its build root (built from the
GabKit dependency for this machine; a prefixed game's step is `<prefix>gk-prof`). Captures are written under the game's
`--gk-out` directory (default `artifacts/`); `--out` takes a `.gkprof` basename only.

```sh
zig build gk-prof -- summary artifacts/f.gkprof --frames 10..110   # JSON zone and counter statistics (mean and p50, `tag_allocs`); frames are absolute, `capture_range` says which the file holds; a range that selects no frame exits 2 and prints that range
zig build gk-prof -- diff artifacts/base.gkprof artifacts/new.gkprof   # JSON deltas between two captures, median first (use delta_p50 for instruction counts)
zig build gk-prof -- export artifacts/f.gkprof --chrome f.json      # open in Perfetto or chrome://tracing
```

To profile the release build, keep the profiler in it: `.host = .{ .profiler = true }` in `addGame`'s options.

A script can capture too: `.{ .capture = .{ .frames = 120 } }` or `.{ .capture = .{ .spike = .{ .ms = 20, .before = 30 } } }`.

## Budgets

A budget fails a script or a `gk-ctl` call when a metric is out of range:

```zig
.{ .wait_frames = 120 },
.{ .expect = .{ .budget = .{ .metric = "allocs", .op = .eq, .value = 0, .frames = 60, .agg = .max } } },
.{ .expect = .{ .budget = .{ .metric = "zone:game.battle", .op = .lt, .value = 2.0, .agg = .p95 } } },
```

```sh
gk-ctl expect frame_ms '<' 16.6
gk-ctl expect draws '<=' 100 --frames 120 --agg max
```

Metrics are the frame fields (`frame_ms`, `cpu_ms`, `present_wait_ms`, `gpu_ms`, `draws`, `uploads`, `textures_created`, `allocs`, ...), the hardware metrics,
`zone:NAME`, `scope:NAME`, `plot:NAME`, `stage:NAME` (a render stage's counters), and `allocs:TAG` / `frees:TAG` (one
allocator tag's counts in the frame; a name that is not a tag is an unknown metric, not 0), for example
`.{ .metric = "allocs:text", .op = .eq, .value = 0, .frames = 60, .agg = .max }`. A scripted run at a fixed step still measures wall time: gate times on
`max` or `p95` with headroom, and gate exactly on counters (`draws`, `allocs`, `textures_created`).

## Reading the numbers

- `cpu_ms` is **Work**: the frame's callbacks minus `present_wait_ms`, so idle time until vsync never counts as cost.
  **Wait** (`present_wait_ms`, zone `host.present.wait`) is time blocked in the swapchain acquire or the presenting
  submit: vsync, the compositor or GPU back-pressure. `fence_wait_ms` (FENCE) stays inside Work.
- `gpu_ms` (`GPU~`) is approximate (SDL GPU has no timestamp queries). A large Wait with a small `GPU~` is idle time; a
  large Wait or FENCE with a large `GPU~` means the GPU is the limit.
- `frame_ms` of frame N+1 is frame N's delivered time (the newest frame reports its callback span).
- `gk-ctl profile top` sorts zones by `work_ms` (inclusive time minus the waits inside) and flags the wait zone with
  `"wait":true`; `gk-prof summary` adds `work_total_ns`.

## Hardware counters

With the profiler on, each frame carries the frame thread's CPU counters (cycles, instructions, branch, L1d, last-level
cache and dTLB misses) on Linux and Android; Windows and macOS report them unavailable. Desktop Linux needs
`kernel.perf_event_paranoid <= 2`; a failure logs one `gk_hw` line and the game runs on.

- Metrics for budgets and `gk-ctl expect`: `ipc`, `cycles`, `instructions`, `l1d_miss_pct`, `llc_miss`, `llc_miss_pct`,
  `dtlb_miss`, `branch_miss_pct` and the rest in `docs/host.md` "Hardware counters". An unavailable counter is
  unavailable, never 0, and the budget says why.
- A `host.profiler.scope` on the frame thread also sums counters per call. Declare the items it processed for per-item
  ratios: `var s = host.profiler.scope("game.ai"); s.items(units.len); defer s.end();`.
- `host.profiler.memoryRegion("units", bytes)` (frame thread, up to 32) shows which cache level a table fits in.

## Compare two builds: count instructions, do not time

Wall-clock moves with machine load, other builds and thermal state; user-space instruction counts do not (GKIT-D94). To
show that a CPU change helps:

- Run the same scene before and after (a script with `--gk-headless`, or a fixed bench) with the profiler on, and
  compare `instructions` (and `cycles`, `ipc`, `llc_miss`) rather than `frame_ms`: a `host.profiler.scope` with
  `s.items(n)` gives counts for one system, and `gk-prof diff base.gkprof new.gkprof` gives deltas between two captures.
  Counters are per frame thread and user space (`host/src/hw_counters.zig`); where they are unavailable (Windows,
  macOS, `perf_event_paranoid > 2`) say so and fall back to wall time.
- To see where a render costs, measure the stages with `host.profiler.stage` (`drawer.prepare`, `scene3d.vat`,
  `scene3d.sort`, `scene3d.shadow_cascade`, `scene3d.encode_colour`, ...; the list is in `docs/host.md` "Frame
  profiler") instead of a hand patch: `gk-ctl profile` frames carry `stage_hw`, the metric `stage:NAME` works in budgets,
  and captures (`.gkprof` v6) give per-stage instruction medians through `gk-prof summary` and `gk-prof diff`
  (`scope_hw`). Add a stage there when a new render stage needs counting; do not time it by hand. A capture holds only those
  12 stages, not `profiler.scope` sums. The stage list is fixed (`host.profiler.stage` takes one of those names); a game
  measures its own systems with `scope`.
- `gk-prof diff` rows lead with `baseline_p50`, `candidate_p50`, `delta_p50` and `percent_p50` (the medians), with the means
  kept beside them; time and hardware counters sort by the median change, event counts (`allocs`, `uploads`) and the
  `TAG/allocs`, `TAG/frees` rows by the mean change. Quote the median change, not a single frame.
- Report instructions per item (per entity, per sprite, per byte) from a median of several runs, as
  `docs/world.md` "Performance" and `host/tools/horde.zig` do.
- Wall-clock numbers (a published figure, GPU time, a frame-time gate) need a quiet machine: use the project's bench lock
  if it has one (GabKit's is `gk-bench-lock`; other projects name theirs in their `AGENTS.md`), and say the load.
- A scripted run at a fixed step still measures wall time; gate times with headroom and counters exactly (see Budgets).

## Profiler window

In the dev UI (View > Profiler; the profiler is compiled into `addGame`'s dev profile and out of release unless `.host = .{ .profiler = true }`): a frame-time graph (click to pin a frame), Work, Wait and `GPU~`,
the hardware counter line, a per-thread timeline and a **call tree** of the selected thread (Total, Self and Calls per
zone path; the present wait is a separate `(wait)` row). Capture 120 and Arm spike write the same `.gkprof` captures
as `gk-ctl`. The dev tools' own cost shows under `frame.devtools`.

## The combat bench (GabKit's gate)

`tools/combat-bench` in GabKit replays fixed combat scenes and checks frame time and allocation. Run it when a change
touches per-frame engine code (drawer, sprites, particles, the tick loop), not on every build:
`cd tools/combat-bench && zig build check` (headless checks) and `zig build bench` (timed, needs a GPU).

A game can do the same: a script that plays a heavy scene and gates `allocs` and `zone:` budgets, run with
`--gk-headless`.
