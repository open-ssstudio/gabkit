# Node paint table benchmark

Standard preset, ReleaseFast, 1080 × 2160 offscreen. Both paint modes use the same executable,
patch-aware first-layer caching without a hand-placed command boundary. The scrolling phases warm
for 300 frames and the others for 60. Each phase then resets, primes three frames and measures
300 frames. Three matched runs per backend and glyph mode alternate CPU/table order. Timings
show the median of the three reported medians and p95s, in ms, from the app-thread CPU clock.
Uploads show mean and peak bytes per frame. The measured paint frames made zero atlas uploads and
zero allocation calls in UI, text, drawer and SDL.

```sh
cd host
zig build text-stress -- --bench --paint --standard --sdf --no-paint-table
zig build text-stress -- --bench --paint --standard --sdf
zig build text-stress -- --parity artifacts/table/round2/dynamic --sdf
```

Use `--bitmap` for coverage glyphs and `VK_DRIVER_FILES` to select the NVIDIA or lavapipe ICD.

## CPU time

Cells give median / p95 as CPU path → paint table. A single pair means the reported values matched.
The one-minute load average was 5.99–12.95.

### RTX 3060

| Glyphs | Phase | Frame CPU | Update + layout | Shaping | Emit | Drawer |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| sdf | Scroll | 0.177/0.313 → 0.040/0.086 | 0.000/0.002 | 0.000/0.000 | 0.043/0.084 → 0.000/0.001 | 0.127/0.235 → 0.039/0.084 |
| sdf | Slide | 0.223/0.362 → 0.008/0.030 | 0.001/0.001 → 0.000/0.001 | 0.000/0.000 | 0.055/0.067 → 0.000/0.001 | 0.167/0.294 → 0.008/0.029 |
| sdf | Fade | 0.209/0.357 → 0.008/0.025 | 0.000/0.001 | 0.000/0.000 | 0.054/0.074 → 0.000/0.001 | 0.155/0.282 → 0.008/0.023 |
| sdf | Tint | 0.194/0.339 → 0.008/0.030 | 0.000/0.001 | 0.000/0.000 | 0.054/0.072 → 0.000/0.001 | 0.140/0.267 → 0.008/0.028 |
| sdf | Scroll + timer | 0.161/0.220 → 0.030/0.075 | 0.001/0.002 → 0.001/0.003 | 0.001/0.003 | 0.041/0.076 → 0.001/0.001 | 0.121/0.156 → 0.027/0.064 |
| sdf | Parked list + timer | 0.028/0.052 → 0.030/0.061 | 0.001/0.002 → 0.001/0.003 | 0.001/0.002 → 0.002/0.003 | 0.000/0.001 → 0.001/0.001 | 0.025/0.046 → 0.026/0.054 |
| sdf | Panel fade + clip | 0.160/0.283 → 0.046/0.066 | 0.000/0.001 → 0.001/0.001 | 0.000/0.000 | 0.045/0.065 → 0.000/0.001 | 0.115/0.220 → 0.045/0.064 |
| sdf | Panel fade + scrolled list | 0.153/0.176 → 0.046/0.065 | 0.000/0.000 → 0.001/0.001 | 0.000/0.000 | 0.045/0.053 → 0.001/0.001 | 0.109/0.123 → 0.045/0.063 |
| sdf | Hidden tween | 0.023/0.026 → 0.044/0.056 | 0.000/0.000 → 0.001/0.001 | 0.000/0.000 | 0.000/0.000 → 0.000/0.001 | 0.022/0.026 → 0.043/0.055 |
| sdf | Button pulse + scrolled list | 0.023/0.026 → 0.026/0.058 | 0.000/0.000 → 0.000/0.001 | 0.000/0.000 | 0.000/0.001 | 0.023/0.025 → 0.026/0.056 |
| sdf | Scroll + clipped bars | 0.165/0.203 → 0.032/0.068 | 0.000/0.000 → 0.000/0.001 | 0.000/0.000 | 0.049/0.087 → 0.000/0.001 | 0.116/0.121 → 0.031/0.065 |
| bitmap | Scroll | 0.151/0.186 → 0.024/0.033 | 0.000/0.001 → 0.000/0.000 | 0.000/0.000 | 0.039/0.073 → 0.000/0.000 | 0.111/0.115 → 0.024/0.033 |
| bitmap | Slide | 0.166/0.172 → 0.006/0.006 | 0.000/0.000 | 0.000/0.000 | 0.048/0.048 → 0.000/0.000 | 0.119/0.124 → 0.005/0.005 |
| bitmap | Fade | 0.172/0.181 → 0.006/0.006 | 0.000/0.000 | 0.000/0.000 | 0.053/0.054 → 0.000/0.000 | 0.119/0.126 → 0.005/0.005 |
| bitmap | Tint | 0.172/0.181 → 0.006/0.006 | 0.000/0.000 | 0.000/0.000 | 0.053/0.054 → 0.000/0.000 | 0.119/0.128 → 0.005/0.005 |
| bitmap | Scroll + timer | 0.153/0.207 → 0.026/0.029 | 0.001/0.001 | 0.001/0.001 | 0.039/0.074 → 0.000/0.000 | 0.111/0.127 → 0.024/0.026 |
| bitmap | Parked list + timer | 0.026/0.027 → 0.025/0.026 | 0.001/0.001 | 0.001/0.001 | 0.000/0.000 | 0.024/0.024 → 0.023/0.024 |
| bitmap | Panel fade + clip | 0.145/0.151 → 0.023/0.026 | 0.000/0.000 | 0.000/0.000 | 0.043/0.044 → 0.000/0.000 | 0.102/0.108 → 0.023/0.026 |
| bitmap | Panel fade + scrolled list | 0.149/0.150 → 0.026/0.045 | 0.000/0.000 → 0.000/0.001 | 0.000/0.000 | 0.044/0.045 → 0.000/0.001 | 0.104/0.106 → 0.026/0.043 |
| bitmap | Hidden tween | 0.023/0.024 → 0.023/0.032 | 0.000/0.000 | 0.000/0.000 | 0.000/0.000 | 0.022/0.024 → 0.022/0.031 |
| bitmap | Button pulse + scrolled list | 0.023/0.025 → 0.023/0.032 | 0.000/0.000 | 0.000/0.000 | 0.000/0.000 | 0.023/0.024 → 0.023/0.031 |
| bitmap | Scroll + clipped bars | 0.163/0.201 → 0.027/0.040 | 0.000/0.000 | 0.000/0.000 | 0.047/0.084 → 0.000/0.000 | 0.116/0.119 → 0.027/0.039 |

### lavapipe

| Glyphs | Phase | Frame CPU | Update + layout | Shaping | Emit | Drawer |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| sdf | Scroll | 0.218/0.551 → 0.030/0.075 | 0.002/0.004 → 0.002/0.003 | 0.000/0.000 | 0.082/0.203 → 0.001/0.002 | 0.143/0.325 → 0.027/0.069 |
| sdf | Slide | 0.227/0.429 → 0.012/0.023 | 0.001/0.002 | 0.000/0.000 | 0.071/0.136 → 0.001/0.001 | 0.155/0.291 → 0.011/0.020 |
| sdf | Fade | 0.188/0.245 → 0.012/0.021 | 0.001/0.002 | 0.000/0.000 | 0.060/0.075 → 0.001/0.001 | 0.126/0.167 → 0.010/0.018 |
| sdf | Tint | 0.186/0.282 → 0.011/0.020 | 0.001/0.002 | 0.000/0.000 | 0.060/0.077 → 0.001/0.001 | 0.125/0.204 → 0.010/0.018 |
| sdf | Scroll + timer | 0.216/0.497 → 0.043/0.112 | 0.006/0.012 → 0.005/0.010 | 0.007/0.015 → 0.005/0.012 | 0.076/0.179 → 0.002/0.004 | 0.125/0.316 → 0.032/0.079 |
| sdf | Parked list + timer | 0.037/0.082 → 0.037/0.085 | 0.004/0.009 | 0.006/0.012 → 0.005/0.013 | 0.001/0.003 | 0.025/0.059 → 0.027/0.060 |
| sdf | Panel fade + clip | 0.216/0.478 → 0.030/0.068 | 0.001/0.003 | 0.000/0.000 | 0.073/0.163 → 0.001/0.002 | 0.143/0.324 → 0.027/0.063 |
| sdf | Panel fade + scrolled list | 0.194/0.498 → 0.028/0.068 | 0.001/0.003 | 0.000/0.000 | 0.065/0.172 → 0.001/0.002 | 0.129/0.316 → 0.026/0.062 |
| sdf | Hidden tween | 0.026/0.060 → 0.024/0.060 | 0.001/0.003 → 0.001/0.004 | 0.000/0.000 | 0.000/0.001 | 0.024/0.056 → 0.022/0.056 |
| sdf | Button pulse + scrolled list | 0.029/0.068 → 0.027/0.065 | 0.001/0.003 → 0.002/0.003 | 0.000/0.000 | 0.001/0.003 | 0.027/0.062 → 0.024/0.059 |
| sdf | Scroll + clipped bars | 0.269/0.645 → 0.035/0.119 | 0.002/0.005 → 0.002/0.004 | 0.000/0.000 | 0.105/0.264 → 0.001/0.002 | 0.171/0.383 → 0.033/0.110 |
| bitmap | Scroll | 0.156/0.223 → 0.029/0.063 | 0.001/0.003 | 0.000/0.000 | 0.048/0.092 → 0.001/0.002 | 0.103/0.146 → 0.027/0.058 |
| bitmap | Slide | 0.178/0.388 → 0.019/0.038 | 0.001/0.002 → 0.001/0.003 | 0.000/0.000 | 0.054/0.126 → 0.001/0.002 | 0.122/0.260 → 0.017/0.034 |
| bitmap | Fade | 0.201/0.489 → 0.017/0.026 | 0.001/0.002 | 0.000/0.000 | 0.066/0.166 → 0.001/0.001 | 0.134/0.312 → 0.015/0.024 |
| bitmap | Tint | 0.208/0.444 → 0.017/0.026 | 0.001/0.003 → 0.001/0.002 | 0.000/0.000 | 0.069/0.154 → 0.001/0.001 | 0.137/0.293 → 0.015/0.022 |
| bitmap | Scroll + timer | 0.167/0.254 → 0.043/0.095 | 0.004/0.006 → 0.005/0.008 | 0.005/0.008 → 0.006/0.010 | 0.048/0.095 → 0.002/0.003 | 0.106/0.160 → 0.030/0.067 |
| bitmap | Parked list + timer | 0.026/0.047 → 0.035/0.060 | 0.003/0.006 → 0.004/0.007 | 0.004/0.007 → 0.005/0.009 | 0.001/0.002 | 0.019/0.035 → 0.024/0.043 |
| bitmap | Panel fade + clip | 0.151/0.237 → 0.027/0.044 | 0.001/0.002 | 0.000/0.000 | 0.053/0.075 → 0.001/0.002 | 0.096/0.163 → 0.025/0.040 |
| bitmap | Panel fade + scrolled list | 0.155/0.229 → 0.026/0.047 | 0.001/0.002 | 0.000/0.000 | 0.055/0.074 → 0.001/0.002 | 0.099/0.156 → 0.024/0.044 |
| bitmap | Hidden tween | 0.023/0.040 → 0.026/0.041 | 0.001/0.002 → 0.002/0.003 | 0.000/0.000 | 0.000/0.001 | 0.021/0.037 → 0.024/0.038 |
| bitmap | Button pulse + scrolled list | 0.024/0.039 → 0.032/0.049 | 0.001/0.002 → 0.002/0.003 | 0.000/0.000 | 0.001/0.002 → 0.002/0.003 | 0.022/0.035 → 0.029/0.043 |
| bitmap | Scroll + clipped bars | 0.180/0.272 → 0.026/0.055 | 0.001/0.003 | 0.000/0.000 | 0.064/0.120 → 0.001/0.002 | 0.112/0.166 → 0.024/0.050 |

## Draws, uploads, and emitter work

Work counts matched across the two backends. Draws report peak submitted runs and rebuilds and patches
cover the 300 measured frames. The vertex stride is 80 bytes and each paint entry is 48 bytes.

| Glyphs | Phase | Max draws | Vertex bytes | Paint bytes | Rebuilds | Patches |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| sdf | Scroll | 78 | 564890/568000 → 63267/1667200 | 0/0 → 95/96 | 299 → 4 | 0 |
| sdf | Slide | 1 | 783619/786240 → 0/0 | 0/0 → 95/96 | 0 | 299 → 0 |
| sdf | Fade | 1 | 786240/786240 → 0/0 | 0/0 → 96/96 | 0 | 300 → 0 |
| sdf | Tint | 1 | 786240/786240 → 0/0 | 0/0 → 96/96 | 0 | 300 → 0 |
| sdf | Scroll + timer | 78 | 564890/568000 → 64797/1667200 | 0/0 → 95/96 | 299 → 4 | 0 → 295 |
| sdf | Parked list + timer | 76 → 77 | 1594/1600 | 0/0 | 0 | 299 |
| sdf | Panel fade + clip | 76 | 563555/565440 → 0/0 | 0/0 → 95/96 | 0 | 299 → 0 |
| sdf | Panel fade + scrolled list | 76 → 77 | 563555/565440 → 0/0 | 0/0 → 143/144 | 0 | 299 → 0 |
| sdf | Hidden tween | 76 | 0/0 | 0/0 | 0 | 0 |
| sdf | Button pulse + scrolled list | 76 → 77 | 318/320 | 0/0 | 0 | 299 |
| sdf | Scroll + clipped bars | 116 | 576819/580160 → 64620/1703040 | 0/0 → 95/96 | 299 → 4 | 0 |
| bitmap | Scroll | 78 | 564890/568000 → 63267/1667200 | 0/0 → 95/96 | 299 → 4 | 0 |
| bitmap | Slide | 1 | 783619/786240 → 0/0 | 0/0 → 95/96 | 0 | 299 → 0 |
| bitmap | Fade | 1 | 786240/786240 → 0/0 | 0/0 → 96/96 | 0 | 300 → 0 |
| bitmap | Tint | 1 | 786240/786240 → 0/0 | 0/0 → 96/96 | 0 | 300 → 0 |
| bitmap | Scroll + timer | 78 | 564890/568000 → 64797/1667200 | 0/0 → 95/96 | 299 → 4 | 0 → 295 |
| bitmap | Parked list + timer | 76 | 1594/1600 | 0/0 | 0 | 299 |
| bitmap | Panel fade + clip | 76 | 548884/550720 → 0/0 | 0/0 → 95/96 | 0 | 299 → 0 |
| bitmap | Panel fade + scrolled list | 76 | 563555/565440 → 0/0 | 0/0 → 143/144 | 0 | 299 → 0 |
| bitmap | Hidden tween | 76 | 0/0 | 0/0 | 0 | 0 |
| bitmap | Button pulse + scrolled list | 76 | 318/320 | 0/0 | 0 | 299 |
| bitmap | Scroll + clipped bars | 116 | 576819/580160 → 64620/1703040 | 0/0 → 95/96 | 299 → 4 | 0 |

The paint table had a higher median or p95 in 9 of the 44 combinations.

| Backend | Glyphs | Phase | Frame CPU median / p95 |
| --- | --- | --- | ---: |
| RTX 3060 | sdf | Parked list + timer | 0.028/0.052 → 0.030/0.061 |
| RTX 3060 | sdf | Hidden tween | 0.023/0.026 → 0.044/0.056 |
| RTX 3060 | sdf | Button pulse + scrolled list | 0.023/0.026 → 0.026/0.058 |
| RTX 3060 | bitmap | Hidden tween | 0.023/0.024 → 0.023/0.032 |
| RTX 3060 | bitmap | Button pulse + scrolled list | 0.023/0.025 → 0.023/0.032 |
| lavapipe | sdf | Parked list + timer | 0.037/0.082 → 0.037/0.085 |
| lavapipe | bitmap | Parked list + timer | 0.026/0.047 → 0.035/0.060 |
| lavapipe | bitmap | Hidden tween | 0.023/0.040 → 0.026/0.041 |
| lavapipe | bitmap | Button pulse + scrolled list | 0.024/0.039 → 0.032/0.049 |

## Emitter probes

Both probes ran for 300 measured frames per case. Counts are rebuilds / patches, CPU path → table.

### Emit counts (probe)

| Case | Rebuilds / patches | Table margin rebuilds |
| --- | ---: | ---: |
| `scroll` | 288 / 11 → 4 / 0 | 4 |
| `scroll_timer` | 288 / 12 → 4 / 296 | 4 |
| `timer_after_scroll` | 0 / 300 → 0 / 300 | 0 |
| `panel_fade` | 0 / 300 → 0 / 1 | 0 |
| `hidden_anim` | 0 / 0 → 0 / 0 | 0 |
| `button_pulse_with_list` | 0 / 299 → 0 / 299 | 0 |
| `panel_fade_no_scroll` | 0 / 300 → 0 / 1 | — |
| `fling` | 299 / 0 → 1 / 0 | 1 |

| Direction | Rotation | Rebuilt | Slots | Max corner error |
| --- | --- | --- | ---: | ---: |
| LTR | false | false | 3 | 0.00000 px |
| LTR | true | false | 3 | 0.00002 px |
| RTL | false | false | 3 | 0.00000 px |
| RTL | true | false | 3 | 0.00024 px |

### Per-frame visible quads, clips, tints, and command bytes (probe2)

| Case | Rebuilds / patches | Parity mismatches | Byte violations |
| --- | ---: | ---: | ---: |
| `scroll` | 116 / 184 → 3 / 0 | 0 | 0 |
| `scroll_timer` | 116 / 184 → 3 / 297 | 0 | 0 |
| `slide_clip_panel` | 0 / 299 → 0 / 1 | 0 | 0 |
| `slide_and_fade` | 0 / 300 → 0 / 1 | 0 | 0 |
| `label_in_sliding_panel` | 0 / 300 → 0 / 300 | 0 | 0 |
| `nested_move` | 45 / 255 → 1 / 1 | 0 | 0 |
| `scale_panel` | 0 / 299 → 0 / 299 | 0 | 0 |
| `scroll_back_to_zero` | 45 / 105 → 1 / 0 | 0 | 0 |
| `fling` | 299 / 0 → 2 / 0 | 0 | 0 |
| `toggle_identity` | 0 / 299 → 0 / 1 | 0 | 0 |
| `row_change_parked_list` | 1 / 299 → 1 / 299 | 0 | 0 |
| `row_change_scrolling` | 30 / 270 → 1 / 299 | 0 | 0 |

## Pixel parity

Forge, Shop and Home returned AE 0 against the saved static baselines on RTX 3060 and lavapipe
in both bitmap and SDF modes, for 12 comparisons. All 11 dynamic phases returned AE 0 at the
whole-pixel sample on both backends in both glyph modes, for 44 comparisons. AE counts RGBA pixels
that differ.

Fractional movement adds 0.375 device pixels.

| Backend | Glyphs | Scroll AE | Slide AE |
| --- | --- | ---: | ---: |
| RTX 3060 | SDF | 102,472 | 232,148 |
| RTX 3060 | bitmap | 0 | 81,229 |
| lavapipe | SDF | 98,899 | 227,799 |
| lavapipe | bitmap | 0 | 81,229 |

Raw benchmark logs and parity PNGs are under `host/artifacts/table/round2/`. The probe log is `host/artifacts/table/round2-probes.log`.
