# Vendored stb_vorbis

Ogg Vorbis decoder for the GabKit SDL3 host mixer. Documented in `docs/host.md`, "Audio".

- Upstream: https://github.com/nothings/stb, file `stb_vorbis.c` (v1.25 per its header)
- Commit: `6b5799bae8a1fe3792691ef4b72ae26434c3e799`, the same pin as the `stb` package in `host/build.zig.zon`
- Licence: public domain or MIT, whichever you prefer. The licence text is kept at the end of `stb_vorbis.c`; `LICENSE`
  here is upstream's repository licence file. `stb_vorbis.c` carries a small local patch (see Local patch).

`host/src/audio/vorbis.c` is the translation unit: it fixes the configuration (memory-only input, pull API, float output,
at most two channels, no comments) before including this file. The decoder is always handed a caller-owned arena
(`stb_vorbis_alloc`), so it never calls `malloc` or `alloca`.

## Updating

Copy the new `stb_vorbis.c` from the pinned `stb` package (`zig fetch` the new commit and bump `host/build.zig.zon`),
re-apply the local patch below and run `cd host && zig build test` (the Ogg and stream tests decode a committed fixture and corrupt copies of it).

## Local patch

The vendored copy is edited, so it is now the source of the patch; keep these edits when updating. Each is marked
`GABKIT` in `stb_vorbis.c`. They turn assertions that a malformed but checksum-valid file can trip during a seek into a
failed seek (`VORBIS_seek_failed`, so `stb_vorbis_seek` returns 0), because `vorbis.c` keeps asserts enabled and an assert
aborts the process:

- `seek_to_sample_coarse`: `assert(right.last_decoded_sample != -1)`, `assert(mid.page_start < right.page_start)` and
  `assert(end_pos >= 0)`
- `stb_vorbis_seek_frame64`: `assert(f->current_loc_valid)` and `assert(f->current_loc <= sample_number)`
- `stb_vorbis_seek64`: `assert(sample_number > frame_start)` and `assert(f->channel_buffer_start + ... <= f->channel_buffer_end)`;
  the second would otherwise advance the buffer start past the end if asserts were compiled out

The regression test is "seeks in damaged multi-page files fail instead of aborting" in `host/src/audio.zig`; its pinned
seeds abort the process on the unpatched file.

The other asserts reachable while decoding or seeking were read and left alone. They check invariants that the code
establishes itself: codebook construction (`compute_codewords`, `compute_sorted_huffman`: the Huffman tree is built by
the code that then asserts on it), the segment and bit-reader state (`next_segment`, `get8_packet_raw`, `get_bits`, which
only run after the guarding condition), the lookup-table indexes (`z < c->sorted_entries`), the block-size alignment
(`n & 3`, a power of two that setup validates), and the temp-arena balance (`temp_offset`, restored on every exit of the
functions that take from it). 300,000 damaged-file runs with seeks (see `docs/host.md`, Audio) trip none of them.

Zig's build step cache does not track files a C source includes, so after editing `stb_vorbis.c` touch `src/audio/vorbis.c`
(or change a character in it) to make the build recompile it; a stale cache otherwise keeps the old decoder.
