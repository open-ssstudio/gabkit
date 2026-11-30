# gk-prof capture format v4

`host/src/profile_capture.zig` defines the std-only capture codec and `host/tools/gk-prof.zig` reads it offline. The
capture is a compact, little-endian binary stream. Integers marked `varint` use unsigned LEB128 (at most ten bytes for
`u64`); fixed-width integers and IEEE-754 `f64` values are little-endian. The header is written after capture tables
have been finalized, followed by frames in capture order.

## Header

| Offset | Size | Field |
|---|---:|---|
| 0 | 4 | magic `GKPF` |
| 4 | 2 | format version, `4` (version `2` and `3` files still decode) |
| 6 | 2 | flags, bit 0 indicates truncation |
| 8 | 2 | thread-name count |
| 10 | 2 | event-name count |
| 12 | 4 | frame count |
| 16 | variable | thread names, then event names |

Each table string is `u16 byte_length` followed by UTF-8 bytes. Event names cover zones, markers, plots and live-byte
tags. Event names are referenced by `u16`; threads are referenced by `u8`, so a capture has at most 256 threads.
The recorder defaults to 16 concurrent lanes and supports up to 32. A reused lane can have multiple historical
thread labels, so its captures can contain up to 256 distinct tracks. Tables and names are finalized before the
header is written. When the capture buffer fills, the file contains the complete frames that fit and sets bit 0.
Readers reject other flag bits.

## Frames

Exactly `frame_count` frames follow the tables:

```text
varint frame_index
varint frame_start_ns
52 × varint counters (41 in a version 2 file, 42 in a version 3 file), in the order below
varint event_count
event_count × Event
```

The clock values are absolute monotonic nanoseconds. A frame's `start_ns` and its event times use the same clock.
The ordered counters are:

| Index | Name | Index | Name |
|---:|---|---:|---|
| 0 | `frame_ns` | 19 | `texture_bytes_resident` |
| 1 | `cpu_ns` | 20 | `atlas_pages` |
| 2 | `gpu_ns` | 21 | `material_switches` |
| 3 | `fence_wait_ns` | 22 | `post_passes` |
| 4 | `setup_ns` | 23 | `light_passes` |
| 5 | `prepare_ns` | 24 | `lights` |
| 6 | `staging_ns` | 25 | `lights_dropped` |
| 7 | `acquire_ns` | 26 | `command_buffers` |
| 8 | `encode_ns` | 27 | `submits` |
| 9 | `submit_ns` | 28 | `violations` |
| 10 | `ticks` | 29 | `presents` |
| 11 | `draws` | 30 | `allocs` |
| 12 | `vertices` | 31 | `alloc_bytes` |
| 13 | `quads` | 32 | `frees` |
| 14 | `instances` | 33 | `free_bytes` |
| 15 | `uploads` | 34 | `alloc_violation` |
| 16 | `upload_bytes` | 35 | `zones_dropped` |
| 17 | `textures_created` | 36 | `gpu_sync` |
| 18 | `texture_bytes_created` | 37 | `gpu_split` |
| 38 | `shadow_occluders_dropped` | 39 | `shadow_segments_dropped` |
| 40 | `light_contributors_skipped` | 41 | `present_wait_ns` |
| 42 | `hw_cycles` | 43 | `hw_instructions` |
| 44 | `hw_branches` | 45 | `hw_branch_misses` |
| 46 | `hw_llc_ref` | 47 | `hw_llc_miss` |
| 48 | `hw_dtlb_miss` | 49 | `hw_l1d_loads` |
| 50 | `hw_l1d_miss` | 51 | `hw_flags` |

`gpu_sync` and `gpu_split` are numeric status counters. Experimental per-pass measurements use ordinary zone names.

### Versions

The decoder reads a fixed counter count per version, `{2: 41, 3: 42, 4: 52}`; the counters after a file's count read as
zero. Readers reject every other version (`VersionMismatch`), and a file whose frames do not parse with its version's
count is `CorruptData`. A later version extends that table.

| Version | Counters | Layout |
|---:|---:|---|
| 2 | 41 | indices 0 to 40, `frame_ns` to `light_contributors_skipped`; `cpu_ns` includes the present wait |
| 3 | 42 | version 2 plus `present_wait_ns` (41); `cpu_ns` excludes the wait |
| 4 | 52 | version 3 plus the hardware counters `hw_cycles` to `hw_l1d_miss` (42 to 50) and `hw_flags` (51) |

Version 3 added `present_wait_ns` (index 41), the time blocked in the swapchain acquire and the presenting submit
(zone `host.present.wait`), and made `cpu_ns` exclude it. A version 2 file decodes with `present_wait_ns` zero, and its
`cpu_ns` still includes the wait. Versions 3 and 4 share that meaning.

Version 4 added counters 42 to 51: the frame thread's hardware counter deltas for the frame (cycles, instructions,
branches, branch misses, last-level cache references and misses, dTLB misses, L1d loads and misses; see
[host.md](../host.md), "Hardware counters"). `hw_flags` is a bit set, not a value: bit 0 says the counters were read (the
nine counts are zero when they were not, for example on Windows, macOS or a VM without a PMU), bit 1 says a counter group
was multiplexed and its counts are scaled estimates, and bits 2 and up say which events were counted completely (bit 2
plus the event's index, in the order of counters 42 to 50). An event outside the mask is stored as 0 and means
"unavailable": on a hybrid CPU a frame that ran on an E-core has no `hw_l1d_miss`. Readers must test the mask before
using a value. Version 2 and 3 files have no hardware counters: they decode as zero with no flag, so every hardware
counter is unavailable. Per-scope counters and misses per item are live data (overlay, `gk-ctl profile`) and are not in
captures.

`gk-prof summary` prints the capture `version`, adds `work_total_ns` (inclusive time minus the `host.present.wait` zones
inside the zone; 0 for the wait zone) to every zone row, sorts `zones_by_total` by it, and lists the wait zone last in
both arrays, flagged with `"wait":true`. It averages, sums and takes the maximum of a hardware counter only over the
selected frames that have it (the counter's `frames` field counts them, and everything is `null` when no frame has it)
and never reports `hw_flags`.

`gk-prof diff` prints `baseline_version` and `candidate_version`. When exactly one capture is version 2 it compares
`cpu_ns` on the version 2 meaning (a version 3 or 4 capture's `cpu_ns + present_wait_ns` is exactly the version 2
callback span) and adds a `note` saying so; versions 3 and 4 compare directly. It compares a hardware counter per frame
that has it. Against a capture without hardware counters (any version 2 or 3 file, or a PMU that lacked the event) the
row is not available: the missing side and `delta` and `percent` are `null` and the row has `"available":false`, never a
change to or from zero. `hw_flags` is never a row.

## Events

An event is encoded field by field, never as a raw struct:

```text
u8 kind                 0 zone, 1 marker, 2 plot, 3 live_bytes
u8 thread_index
u8 nesting_depth
u16 event_name_index
varint start_ns
varint end_ns
f64 value
varint allocs
varint alloc_bytes
varint frees
varint free_bytes
```

Zone times are absolute; `end_ns` must not precede `start_ns`. Markers, plots and live-byte samples are instants and may
leave `end_ns` zero. Plot and live-byte values must be finite. For `live_bytes`, `value` is the current number of live
bytes for the named tag. Allocation fields are optional per-zone deltas and default to zero.

The reader validates the magic, version, flags, UTF-8 table entries, counts, varint overflow, event-kind and table
indices, finite values, zone durations and exact end-of-file before exposing a decoded profile.

## `gk-prof`

```text
gk-prof export FILE --chrome OUT.json
gk-prof summary FILE [--frames FIRST..LAST]
gk-prof diff BASELINE CANDIDATE
```

All commands write one JSON result object per line to stdout. Input captures are limited to 64 MiB by the CLI.

`export` also writes a Chrome/Perfetto trace-event JSON file. The trace has process and thread metadata, an explicit
`origin_ns` metadata event, complete (`X`) zone events, instant (`i`) markers and counter (`C`) events for plots and
live-byte samples. Trace timestamps are microseconds relative to the earliest frame or event.

`summary` selects an inclusive frame-index range when requested. It reports `truncated` and returns separate top-20 zone arrays sorted by
inclusive total and self total time, with p50, p95 and max per-frame distributions. Self time subtracts contained
direct child zones on the same thread using all events in the capture, so children that finish in an earlier frame
still count when the parent is in the selected range. It also returns the ten slowest selected frames, allocation
totals, and sum/average/max/last for every built-in counter. The `plots` and `live_bytes` arrays use the newest sample
for each name or tag in each selected frame and report distributions over frames that contain a sample.

`diff` returns zone, built-in counter, named plot and live-byte tag changes, with each table sorted by absolute delta.
Zone and built-in counter values are per-frame means, so captures with different frame counts are comparable. Plot
and live-byte values use the newest sample per name or tag in each frame, then compare the mean over sampled frames.
Percentages use the baseline as their denominator. A zero baseline is null in JSON; clients can treat a nonzero
candidate as a newly observed value.

The CLI exits `0` on success, `1` for usage errors, and `2` for file, version or corrupt-data errors.
