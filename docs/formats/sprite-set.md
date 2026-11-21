# Sprite set v1 (`GKSS`)

A sprite set is a little-endian blob, the companion atlas PNGs in page order, and a generated Zig
source with typed IDs. This document describes the blob. Its reader is
[`src/anim/set.zig`](../../src/anim/set.zig). Authoring and build instructions are in
[`docs/anim.md`](../anim.md).

The base address must be four-byte aligned. Tables are contiguous, uncopied, and aligned through
their record sizes. The caller keeps the blob immutable and alive while using the view.
All integers are unsigned. Floats are IEEE 754 binary32. Coordinates are pixel edges, top-left
origin, with positive Y downward.
Region source sizes, trim offsets, and pivots are expressed in baked pixels.

| Header offset | Type | Field |
|---:|---|---|
| 0 | byte[4] | Magic `GKSS` |
| 4 | u16 | Version, 1 |
| 6 | u16 | Header size, 40 |
| 8 | u32 | Total size, exactly the byte length |
| 12 | u32 | Page count |
| 16 | u32 | Region count |
| 20 | u32 | Clip count |
| 24 | u32 | Frame count |
| 28 | u32 | Event record count |
| 32 | u32 | Event name count |
| 36 | u32 | String pool byte length |

The following records appear consecutively in the listed order, with no alignment padding
between tables. The clip-name count equals the clip count.

| Table | Bytes per record | Fields in layout order |
|---|---:|---|
| Page | 8 | `u16 width, height`, `u32 alpha` (0 premultiplied, 1 straight) |
| Region | 28 | `u16 page, x, y, w, h, trim_x, trim_y, source_w, source_h, reserved`, `f32 pivot_x, pivot_y` in untrimmed pixels. Reserved is zero. |
| Clip | 20 | `u32 first_frame, total_ms, loop_mode, cycle_events`, `u16 id, frame_count`. Modes are 0 loop, 1 once, 2 ping-pong. |
| Frame | 12 | `u32 duration_ms, first_event`, `u16 event_count, region` |
| Event | 4 | `u16 frame, id`. Frame is relative to its clip, id indexes the event-name table. |
| Clip name | 8 | `u32 offset, len` into the string pool, indexed by clip id |
| Event name | 8 | `u32 offset, len` into the string pool, indexed by event id |
| String pool | 1 | Bytes of each name in table order, nonempty UTF-8 with no added terminators |

Page, region, and clip counts are in 1 through 65,536. Event-name count can also be zero.
Clip ids equal their table indices. Clips cover the frame table exactly in id order and each clip
has at least one frame. Frames cover the event table in frame order, including empty ranges. Event
records at the same frame preserve authoring order. Every frame duration is positive and the
sum equals its clip's `total_ms`. `cycle_events` is the sum of event counts across the clip,
plus interior frame events again for ping-pong. Each clip and event name's string range begins
where the preceding range ends, and the ranges cover the pool exactly.

The reader validates magic, version, alignment, size, table lengths, enumerants, record ranges,
index references, clip totals, cycle totals, reserved bytes, finite pivots, and UTF-8 name bounds.
Region rectangles must be nonempty and lie within both their atlas page and their untrimmed
source at the recorded trim offset. The reader validates the metadata separately from PNG
decoding. A scope loader can compare decoded PNG dimensions with the page records.

## ASTC companion pages

A bake with `--astc` also writes `<name>-<i>.astc` beside each `<name>-<i>.png`. The blob does not change
and stays version 1. Each `.astc` file has the same dimensions as the page record and the PNG, which are
multiples of the block size. Each region's padded footprint (the region plus the bake's extrusion on every
side) starts on the block grid. The file is the standard ARM `.astc` layout, little-endian:

| Offset | Size | Field |
|---:|---:|---|
| 0 | 4 | Magic `13 AB A1 5C` |
| 4 | 3 | Block x, y, z (z is 1) |
| 7 | 3 | Image width, `u24` |
| 10 | 3 | Image height, `u24` |
| 13 | 3 | Image depth, `u24`, 1 |
| 16 | 16 * ceil(width / bx) * ceil(height / by) | Blocks, row-major, top row first |

The pixels are LDR RGBA with the same alpha mode as the PNG, linear (not sRGB). The generated module's
`astc_block` is the block size, or null for a bake without ASTC.
