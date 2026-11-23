# Vendored stb_vorbis

Ogg Vorbis decoder for the GabKit SDL3 host mixer. Documented in `docs/host.md`, "Audio".

- Upstream: https://github.com/nothings/stb, file `stb_vorbis.c` (v1.25 per its header)
- Commit: `6b5799bae8a1fe3792691ef4b72ae26434c3e799`, the same pin as the `stb` package in `host/build.zig.zon`
- Licence: public domain or MIT, whichever you prefer. The licence text is kept at the end of `stb_vorbis.c`; `LICENSE`
  here is upstream's repository licence file. Nothing is edited.

`host/src/audio/vorbis.c` is the translation unit: it fixes the configuration (memory-only input, pull API, float output,
at most two channels, no comments) before including this file. The decoder is always handed a caller-owned arena
(`stb_vorbis_alloc`), so it never calls `malloc` or `alloca`.

## Updating

Copy the new `stb_vorbis.c` from the pinned `stb` package (`zig fetch` the new commit and bump `host/build.zig.zon`) and
run `cd host && zig build test` (the Ogg and stream tests decode a committed fixture and corrupt copies of it).
