# gk-prof capture format v6

`host/src/profile_capture.zig` defines the std-only capture codec and `host/tools/gk-prof.zig` reads it offline. The
capture is a compact, little-endian binary stream. Integers marked `varint` use unsigned LEB128 (at most ten bytes for
`u64`); fixed-width integers and IEEE-754 `f64` values are little-endian. The header is written after capture tables
have been finalized, followed by frames in capture order.

## Header

| Offset | Size | Field |
|---|---:|---|
| 0 | 4 | magic `GKPF` |
| 4 | 2 | format version, `6` (version `2` to `5` files still decode) |
| 6 | 2 | flags, bit 0 indicates truncation |
| 8 | 2 | thread-name count |
| 10 | 2 | event-name count |
| 12 | 4 | frame count |
| 16 | 2 | stage-name count (version 5 and later; a version 2 to 4 file has no such field and its tables start at 16) |
| 16 or 18 | variable | thread names, then event names, then stage names (version 5 and later) |

Each table string is `u16 byte_length` followed by UTF-8 bytes. Event names cover zones, markers, plots and live-byte
tags. Event names are referenced by `u16`; threads are referenced by `u8`, so a capture has at most 256 threads. Stage names
(version 5) are the render-stage scopes of `host.profiler.stage` (the table below), referenced by `u8` from each frame's
stage records; the table lists every stage the writer knows, so an older reader never sees an index it cannot name.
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
varint stage_record_count               version 5 and later only
stage_record_count × StageRecord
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

### Stage records

Version 5 stores, per frame, the hardware counters of each render stage that ran in that frame
(`host.profiler.stage`, see [host.md](../host.md), "Hardware counters", Render stages). Only these 12 stages are in a
capture: the live per-scope sums of `profiler.scope` (`ScopeTime`) are not.

```text
u8     stage_index            index into the header's stage names; strictly ascending within a frame
varint calls                  how many times the stage ran in the frame with counting on (at least 1)
varint hw_calls               how many of those yielded a counted interval (at most calls)
varint event_mask             bit i set: event i was counted completely in every counted call (below); 0 when hw_calls is 0
varint count × popcount(mask) in event order, only for the events in the mask: the sums of the counted calls
```

The events are the nine of the frame counters, in this order: `cycles` (0), `instructions` (1), `branches` (2),
`branch_misses` (3), `llc_ref` (4), `llc_miss` (5), `dtlb_miss` (6), `l1d_loads` (7), `l1d_miss` (8); the mask holds
bits 0 to 8 and the decoder rejects any other bit. A stage that did not run, or ran with hardware counting unavailable,
has no record; a record never means zero, and an event outside its mask is unavailable, as for the frame counters. A call
is not counted when the scope stack was full or the interval had no complete event; the sums then cover only the
`hw_calls` counted calls, so a reader takes a stage's value only when `hw_calls == calls` (`gk-prof` does). The stages, in index order of a version 5 writer:

| Index | Stage | What it covers |
|---:|---|---|
| 0 | `drawer.prepare` | the drawer's prepare stage: every scene's CPU preparation |
| 1 | `drawer.staging` | uploading the prepared data |
| 2 | `drawer.encode` | recording the command buffers (all passes) |
| 3 | `drawer.submit` | submitting them |
| 4 | `scene3d.add` | one `addScene`: instance records, culling, lighting |
| 5 | `scene3d.vat` | building the animated (VAT) instance records |
| 6 | `scene3d.sort` | sorting an instance list of 256 or more items |
| 7 | `scene3d.shadow_cascade` | the cascade shadow views' caster lists |
| 8 | `scene3d.shadow_local` | the local lights' shadow views' caster lists |
| 9 | `scene3d.encode_shadow` | the shadow passes' encoding |
| 10 | `scene3d.encode_colour` | the colour pass' encoding |
| 11 | `scene3d.encode_ao` | the ambient occlusion passes' encoding |

Stages nest (a stage inside `drawer.prepare` is also counted there). A reader takes the names from the header and must
not rely on the indices above.

### Versions

The decoder reads a fixed counter count per version, `{2: 41, 3: 42, 4: 52, 5: 52, 6: 52}`; the counters after a file's count read as
zero. Readers reject every other version (`VersionMismatch`), and a file whose frames do not parse with its version's
count is `CorruptData`. A later version extends that table.

| Version | Counters | Layout |
|---:|---:|---|
| 2 | 41 | indices 0 to 40, `frame_ns` to `light_contributors_skipped`; `cpu_ns` includes the present wait |
| 3 | 42 | version 2 plus `present_wait_ns` (41); `cpu_ns` excludes the wait |
| 4 | 52 | version 3 plus the hardware counters `hw_cycles` to `hw_l1d_miss` (42 to 50) and `hw_flags` (51) |
| 5 | 52 | version 4 plus the stage-name table in the header and the stage records after each frame's events |
| 6 | 52 | the version 5 layout; each `live_bytes` event also carries its tag's allocation and free counts of the frame (below) |

Version 3 added `present_wait_ns` (index 41), the time blocked in the swapchain acquire and the presenting submit
(zone `host.present.wait`), and made `cpu_ns` exclude it. A version 2 file decodes with `present_wait_ns` zero, and its
`cpu_ns` still includes the wait. Versions 3, 4 and 5 share that meaning.

Version 4 added counters 42 to 51: the frame thread's hardware counter deltas for the frame (cycles, instructions,
branches, branch misses, last-level cache references and misses, dTLB misses, L1d loads and misses; see
[host.md](../host.md), "Hardware counters"). `hw_flags` is a bit set, not a value: bit 0 says the counters were read (the
nine counts are zero when they were not, for example on Windows, macOS or a VM without a PMU), bit 1 says a counter group
was multiplexed and its counts are scaled estimates, and bits 2 and up say which events were counted completely (bit 2
plus the event's index, in the order of counters 42 to 50). An event outside the mask is stored as 0 and means
"unavailable": on a hybrid CPU a frame that ran on an E-core has no `hw_l1d_miss`. Readers must test the mask before
using a value. Version 2 and 3 files have no hardware counters: they decode as zero with no flag, so every hardware
counter is unavailable. Misses per item are live data (overlay, `gk-ctl profile`) and are not in captures.

Version 5 added the per-stage records above (and nothing to the counters). A version 2 to 4 file decodes with no stage
names and no stage records, so its summary and diff have no `scope_hw` rows. The decoder rejects a stage record whose index
is out of the table or not ascending, an unknown mask bit, a mask with no counted call, `calls` of 0, `hw_calls` above
`calls`, a count above 32 bits, a record count above the table size or what the rest of the file can hold, and a stage
table with an empty or a repeated name.

Version 6 changed no byte layout. It gives the `allocs` and `frees` fields of every `live_bytes` event a meaning: the
successful allocations and frees through that tag's `CountingAllocator`s in the frame (growth counts as an allocation,
shrinking as a free; `alloc_bytes` and `free_bytes` stay 0, `value` is still the bytes live under the tag). Every tag
that has allocated at some point has an event in every later frame, with 0 and 0 when it was quiet. A frame's tag events are never
crowded out by its zones: when the frame's event buffer fills, the zones are dropped (`dropped`) and room for the tag events,
up to half the buffer, is held back. They can be lost only when there are more tags than that. Those fields are 0
in a version 2 to 5 file, where 0 does not mean "no allocation": readers take per-tag counts only from version 6 and up
(`gk-prof` does; the frame totals `allocs` and `frees` exist in every version). The frame counters
`allocs` and `frees` count the same operations, but both are read at the frame boundary on their own, so an allocation by a
worker thread can fall in different frames in the two, and an operation whose tag could not be interned (the name table is
full) is in the totals only.

`gk-prof summary` prints the capture `version`, adds `work_total_ns` (inclusive time minus the `host.present.wait` zones
inside the zone; 0 for the wait zone) to every zone row, sorts `zones_by_total` by it, and lists the wait zone last in
both arrays, flagged with `"wait":true`. It averages, sums and takes the maximum of a hardware counter only over the
selected frames that have it (the counter's `frames` field counts them, and everything is `null` when no frame has it)
and never reports `hw_flags`. It adds `scope_hw`, one object per stage that has a record in a selected frame:
`{"name":"scene3d.vat","events":{"instructions":{"frames":N,"p50":..,"p95":..,"max":..},"cycles":{...}}}`, per event
counted completely, over the frames in which every call of the stage was counted (per-frame sums of all its calls; the median is the
figure to compare builds with).

`gk-prof summary` also prints `capture_range` (`{"first":N,"last":M}`: the frame numbers the capture holds, `null` for an empty
capture) next to `frame_range` (the `--frames` request, `null` without it), adds `p50` after `avg` to every counter row (the
median over the selected frames that have the counter: the mean of the two middle values for an even count, `null` with
`frames` 0), and adds `tag_allocs` (below).

`gk-prof diff` prints `baseline_version` and `candidate_version`. When exactly one capture is version 2 it compares
`cpu_ns` on the version 2 meaning (a version 3 to 6 capture's `cpu_ns + present_wait_ns` is exactly the version 2
callback span) and adds a `note` saying so; versions 3 to 6 compare directly. It compares a hardware counter per frame
that has it. Against a capture without hardware counters (any version 2 or 3 file, or a PMU that lacked the event) the
row is not available: the missing side and `delta` and `percent` are `null` and the row has `"available":false`, never a
change to or from zero. `hw_flags` is never a row.

Every row of `counters` leads with the median comparison: `baseline_p50`, `candidate_p50`, `delta_p50` and `percent_p50`
come first in the row's object, then the existing `baseline`, `candidate`, `delta` and `percent`, which stay the per-frame
means. The medians are over the frames that have the counter (a hardware counter only over the frames that counted it) and
the rows of times (`*_ns`) and hardware counts are sorted by absolute median change (ties by absolute mean change, then name), the
figure to compare builds with (instruction counts, not wall time), except a row whose medians are both 0, which the mean ranks. The
other counters (event counts, sizes, flags) are sorted by absolute mean change: their median is 0 in most captures while a spike
frame is what changed. A row that is not available has no median fields. Zone, plot and live-byte rows
are unchanged: means only.

`diff` also returns `tag_allocs`: per allocation tag and kind, a row named `TAG/allocs` or `TAG/frees` of the per-frame
counts (median fields first, then the means over the frames that sampled the tag), sorted by absolute mean change like the event
counters. A side older
than version 6, or a tag only one side has, gives a row with `"available":false` and `null` for the missing side, `delta` and
`percent`, never a change to or from zero.

`diff` also returns `scope_hw`: per stage (matched by name) the median per-frame `instructions` and `cycles` of each
capture, `{"name","event","baseline","candidate","delta","percent","baseline_frames","candidate_frames"}`, sorted by
absolute delta. A stage that only one capture counted (any version 2 to 4 file, hardware counters off, or the stage
did not run) is `"available":false` with `null` for the missing side, `delta` and `percent`.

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
bytes for the named tag. Allocation fields are optional per-zone deltas and default to zero; in a version 6 `live_bytes`
event `allocs` and `frees` are the tag's counts in the frame (see Versions).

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

`summary` selects an inclusive frame-index range when requested; the numbers are absolute frame indices (see
`capture_range`), a range that overlaps the capture selects the frames it covers, and a range that selects none is an
error: exit `2` and `gk-prof: --frames A..B selects no frame; the capture holds frames F..L` on stderr. It reports `truncated` and returns separate top-20 zone arrays sorted by
inclusive total and self total time, with p50, p95 and max per-frame distributions. Self time subtracts contained
direct child zones on the same thread using all events in the capture, so children that finish in an earlier frame
still count when the parent is in the selected range. It also returns the ten slowest selected frames, allocation
totals, and sum/average/p50/max/last for every built-in counter. `tag_allocs` lists, per allocation tag, the distribution of
the frame's allocation and free counts over the selected frames that sampled it:
`{"tag":"game","sample_count":N,"allocs":{"sum":..,"p50":..,"p95":..,"max":..},"frees":{...}}` (empty for a file before version 6). The `plots` and `live_bytes` arrays use the newest sample
for each name or tag in each selected frame and report distributions over frames that contain a sample.

`diff` returns zone, built-in counter, named plot and live-byte tag changes. Zones, plots and live-byte rows are sorted by absolute
mean delta. Counter rows that are times (`*_ns`) or hardware counts are sorted by the absolute delta of the medians, the mean delta
breaking ties and ranking a row whose two medians are both 0; the other counters (event counts such as `allocs`, `frees`, `uploads`
and `textures_created`, sizes and flags) are mostly 0 with sparse spikes, so they and the `tag_allocs` rows are sorted by the mean
delta. Every row carries both.
Zone and built-in counter values are per-frame means, so captures with different frame counts are comparable. Plot
and live-byte values use the newest sample per name or tag in each frame, then compare the mean over sampled frames.
Percentages use the baseline as their denominator. A zero baseline is null in JSON; clients can treat a nonzero
candidate as a newly observed value.

The CLI exits `0` on success, `1` for usage errors, and `2` for file, version or corrupt-data errors.
