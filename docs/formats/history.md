# Rewind history state `gk.history` v1

Implemented by `host/src/engine/history.zig` (the ring, the log and this encoding) and `history_loop.zig` (what the
Loop writes and reads). The rewind history itself is described in docs/dev-loop.md "Rewind".

`gk.history` is one named entry in the state section of a World image (docs/formats/world-image.md). Two images carry it:

- **A live restart's image** while the game is in history (rewound, not yet back at the head): the World section is the
  World at the cursor, as it always was; the entry (header flag `restart`) holds the cut images after the cursor (a cut
  record replays by restoring its image), the World hash of each other ring image after the cursor, and the log from the
  cursor to the head.
- **A repro file** (`gk-ctl history save NAME`, `<out>/world/NAME.gkimg`): the World section is the oldest ring image;
  the entry holds every ring image, no hashes, and the whole log. A bookmark saved from the dev tools has a second file
  beside it, `NAME.bookmark.json`, `{"tick":N,"offset":O}`: the tick the game was at and the cursor's position in the log (counted from
  the log's first byte, as the image rows count), which the image itself does not record (its cursor is the oldest image). A
  play-test mark's `mark.json` carries the same two fields. They are not part of the image format and a reader without them
  opens at the head. A reader refuses a repro whose first image is not at the header's cursor.

A restore ignores unknown state entries, so an image with `gk.history` still restores in a build or a tool that does not
read it. A damaged entry drops the history only: the World still restores and the log says why.

All integers are little-endian, written field by field.

## Layout

| Part | Content |
|---|---|
| header (45 bytes) | u32 version (1), u32 hz, u32 image interval in ticks, u64 from tick, u64 head tick, u64 cursor tick, u64 cursor log offset, u8 flags (bit 0: in history; bit 1: a live restart's carry, else a repro file) |
| images | u32 count; each: u64 tick, u64 log offset, u8 flags (bit 0: a cut image), u64 game build, u64 seed (the run's seed at that image; a snapshot load changes it), u32 length, then a World image v2 of that length (no state entries) |
| hashes | u32 count; each: u64 tick, u64 World hash (`gk_world.hash`) |
| log | u32 length, then that many bytes of records |

Log offsets count from the first byte of the log part. The cursor offset is where replay starts; an image's offset is
the log position at which the World equals that image. Images are written oldest first. The cursor tick of a repro file
is its oldest image's tick, at cursor offset 0. A restart's carry starts its log at the cursor (cursor offset 0) and
holds cut images only.

A reader refuses the entry, logs why and starts a new history when a field is out of range or out of order: the head
before the cursor tick, the cursor offset or an image offset past the log, images not in tick and offset order or
before the cursor, an image after the head, a restart image that is not a cut, or hashes not strictly increasing in
(cursor tick, head].

## Records

A record is a u8 kind, then for kinds with a payload a u16 length and that many payload bytes.

| Kind | Value | Payload |
|---|---:|---|
| `tick` | 1 | none: one fixed tick ran |
| `frame` | 2 | f32 alpha, f32 frame dt (the `frame` hooks ran with them) |
| `event` | 3 | an `Event` (below) |
| `edit` | 4 | u8 op (1 `set`, 2 `spawn`, 3 `despawn`), u16 path length and path, u16 value length and value (the `world.set` text, the spawn row as JSON, empty for a despawn) |
| `cut` | 5 | none: the World was changed in a way the log cannot replay; the image taken at the next log position holds it |

An `Event` is its u8 union tag, then its fields in declaration order: numbers, bools and enums as their bytes, an
optional as a presence byte and the value, text as a u16 length and bytes (at most 4096; a longer event is logged as a
cut). The `.sdl` variant is the 128-byte `SDL_Event`, then for a text input, text editing or drop event its text as a
u16 length and bytes; its other pointers read back as null, a user event's `data1` and `data2` included (they belonged
to the run that pushed it).

The log is replayed only by the GabKit version that wrote it or a newer one. A record a reader cannot decode (a damaged
one, or an `Event` tag it does not know) stops the replay there and says so.

## Limits

| What | Limit |
|---|---|
| A payload | 65535 bytes |
| Event text | 4096 bytes |
| The log ring in a running game | `Config.history.log_bytes` (16 MiB); a carried log that does not fit is dropped |
| Images restored from a repro file | the ring's depth; older images are dropped |
