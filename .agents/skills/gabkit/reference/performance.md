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
  (24 distinct names per frame) for `scope:NAME` budgets. End a zone on the thread that began it, in reverse order.
- Name zones `game.<system>` so they sort apart from the host's (`frame.tick`, `frame.draw`, `host.drawer.*`,
  `gpu.split.*`).
- Worker threads: `host.profiler.registerThread("ai-worker")` before recording, `defer host.profiler.unregisterThread()`,
  `host.profiler.workerIdle()` after each job.
- `host.profiler.mark("boss_spawn")` records an instant; `host.profiler.plot("enemies", count)` records a sample.
- Allocate through `ctx.gpa`: the profiler counts it under the tag `game`. For another bucket keep a
  `host.profiler.CountingAllocator{ .backing = backing, .tag = "assets" }` at a stable address and use `allocator()`.
  Any counted allocation after the first frame sets `alloc_violation`.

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

Offline, with `gk-prof` (built by `zig build gk-prof` in GabKit's `host/`):

```sh
gk-prof summary f.gkprof --frames 10..110   # JSON zone and counter statistics
gk-prof diff base.gkprof candidate.gkprof   # JSON deltas between two captures
gk-prof export f.gkprof --chrome f.json     # open in Perfetto or chrome://tracing
```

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

Metrics are the frame fields (`frame_ms`, `cpu_ms`, `gpu_ms`, `draws`, `uploads`, `textures_created`, `allocs`, ...),
`zone:NAME`, `scope:NAME` and `plot:NAME`. A scripted run at a fixed step still measures wall time: gate times on
`max` or `p95` with headroom, and gate exactly on counters (`draws`, `allocs`, `textures_created`).

## Reading the numbers

- `gpu_ms` is approximate (SDL GPU has no timestamp queries). `fence_wait_ms` is exact: large means GPU-bound.
- Until the `vsync-wait` branch merges, the zone `host.drawer.submit` and `cpu_ms` include the wait for vsync, so an
  idle frame looks expensive there. Compare zone times, not `cpu_ms`, for work.
- `frame_ms` is the delivered frame time from the previous frame's start.

<!-- pending: vsync-wait -->
With `vsync-wait` merged, the wait moves to its own zone `host.present.wait` and the frame field `present_wait_ns`;
`cpu_ms` becomes work only.
<!-- /pending -->

<!-- pending: hw-counters -->
With `hw-counters` merged, each frame also carries CPU hardware counters for the frame thread (cycles, instructions,
branch and cache misses) on Linux and Android. Desktop Linux needs `kernel.perf_event_paranoid <= 2`; other platforms
report them unavailable.
<!-- /pending -->

## The combat bench (GabKit's gate)

`tools/combat-bench` in GabKit replays fixed combat scenes and checks frame time and allocation. Run it when a change
touches per-frame engine code (drawer, sprites, particles, the tick loop), not on every build:
`cd tools/combat-bench && zig build check` (headless checks) and `zig build bench` (timed, needs a GPU).

A game can do the same: a script that plays a heavy scene and gates `allocs` and `zone:` budgets, run with
`--gk-headless`.
