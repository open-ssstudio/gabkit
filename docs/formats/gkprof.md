# gk-prof capture format v3

`host/src/profile_capture.zig` defines the std-only capture codec and `host/tools/gk-prof.zig` reads it offline. The
capture is a compact, little-endian binary stream. Integers marked `varint` use unsigned LEB128 (at most ten bytes for
`u64`); fixed-width integers and IEEE-754 `f64` values are little-endian. The header is written after capture tables
have been finalized, followed by frames in capture order.

## Header

| Offset | Size | Field |
|---|---:|---|
| 0 | 4 | magic `GKPF` |
| 4 | 2 | format version, `3` (version `2` files still decode) |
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
42 × varint counters (41 in a version 2 file), in the order below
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

`gpu_sync` and `gpu_split` are numeric status counters. Experimental per-pass measurements use ordinary zone names.
Version 3 added `present_wait_ns` (index 41), the time blocked in the swapchain acquire and the presenting submit
(zone `host.present.wait`), and made `cpu_ns` exclude it. Readers accept versions 2 and 3 and reject others. A version 2
file decodes with `present_wait_ns` zero, and its `cpu_ns` still includes the wait. The decoder reads a fixed counter
count per version (`{2: 41, 3: 42}`); a later version extends that table. `gk-prof summary` prints the capture `version`,
adds `work_total_ns` (inclusive time minus the `host.present.wait` zones inside the zone; 0 for the wait zone) to every zone
row, sorts `zones_by_total` by it, and lists the wait zone last in both arrays, flagged with `"wait":true`.
`gk-prof diff` prints `baseline_version` and `candidate_version`. When they differ it compares `cpu_ns` on the version 2
meaning (a version 3 capture's `cpu_ns + present_wait_ns` is exactly the version 2 callback span) and adds a `note` saying so.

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
