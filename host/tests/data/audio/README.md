# Audio fixtures

Small Ogg Vorbis files for the mixer tests (`host/src/audio.zig`, `host/src/audio/ogg.zig`). Both are 0.5 s sine tones at
amplitude 0.5 (lavfi `sine` is 1/8 full scale, so the commands scale by 4). The encoder delays the signal by an unspecified number of samples, so tests fit the phase instead of assuming it.

| File | Format | Signal |
|---|---|---|
| `tone48-mono.ogg` | 48 kHz mono | 440 Hz |
| `tone44-stereo.ogg` | 44.1 kHz stereo | left 440 Hz, right 660 Hz |
| `multipage44-stereo.ogg` | 44.1 kHz stereo, 1 s, 8.6 KB, about 11 pages (30 ms pages) | left 330 Hz, right 550 Hz |

The first two files each hold a single audio page, so seeking in them never searches pages; the multi-page file does
(coarse search, page CRC checks, and the linear scan to a packet).

Regenerate with ffmpeg (libvorbis; bit-exact flags make the output reproducible):

```sh
ffmpeg -f lavfi -i "sine=frequency=440:sample_rate=48000:duration=0.5" -af volume=4 -ac 1 \
  -c:a libvorbis -q:a 3 -fflags +bitexact -flags:a +bitexact tone48-mono.ogg
ffmpeg -f lavfi -i "sine=frequency=440:sample_rate=44100:duration=0.5" -f lavfi -i "sine=frequency=660:sample_rate=44100:duration=0.5" \
  -filter_complex "[0:a][1:a]amerge=inputs=2,volume=4" -c:a libvorbis -q:a 3 -fflags +bitexact -flags:a +bitexact tone44-stereo.ogg
ffmpeg -f lavfi -i "sine=frequency=330:sample_rate=44100:duration=1" -f lavfi -i "sine=frequency=550:sample_rate=44100:duration=1" \
  -filter_complex "[0:a][1:a]amerge=inputs=2,volume=4" -c:a libvorbis -q:a 3 -fflags +bitexact -flags:a +bitexact \
  -page_duration 30000 multipage44-stereo.ogg
```
