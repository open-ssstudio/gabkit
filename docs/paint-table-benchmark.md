# Node paint table benchmark

Standard preset, ReleaseFast, 1080 × 2160 offscreen, 300 measured frames per phase. Both paths
used the same executable with first-layer geometry reuse enabled. Scroll warmed for 300 frames,
the other phases for 60, followed by a reset and three priming frames. CPU time is app-thread
elapsed time excluding the post-submit fence wait. UI includes input updates and layout. There
were zero shaping calls, atlas uploads, and UI, text, drawer or SDL allocations in the measured
frames on both paths.

```sh
cd host
zig build text-stress -- --bench --paint --standard --sdf --no-paint-table
zig build text-stress -- --bench --paint --standard --sdf
zig build text-stress -- --parity artifacts/table/dynamic --sdf
```

Use `--bitmap` for coverage glyphs and `VK_DRIVER_FILES` to select the NVIDIA or lavapipe ICD.

## CPU time

Median / p95, in ms, shown as CPU path → paint table. The one-minute load average was 4.32–4.34
for the RTX runs and 4.32–14.36 for lavapipe. The benchmark flags load above 2. Lavapipe p95
varied across phases.

### RTX 3060

| Glyphs | Phase | Frame | UI | Emit | Drawer |
| --- | --- | ---: | ---: | ---: | ---: |
| SDF | Scroll | 0.143/0.179 → 0.055/0.058 | 0.000/0.000 → 0.000/0.000 | 0.039/0.074 → 0.000/0.000 | 0.104/0.106 → 0.055/0.058 |
| SDF | Slide | 0.167/0.172 → 0.005/0.007 | 0.000/0.000 → 0.000/0.000 | 0.048/0.050 → 0.000/0.000 | 0.119/0.123 → 0.004/0.007 |
| SDF | Fade | 0.173/0.181 → 0.004/0.004 | 0.000/0.000 → 0.000/0.000 | 0.054/0.055 → 0.000/0.000 | 0.119/0.126 → 0.004/0.004 |
| SDF | Tint | 0.173/0.177 → 0.004/0.004 | 0.000/0.000 → 0.000/0.000 | 0.054/0.056 → 0.000/0.000 | 0.119/0.123 → 0.004/0.004 |
| bitmap | Scroll | 0.142/0.176 → 0.064/0.104 | 0.000/0.000 → 0.000/0.000 | 0.038/0.072 → 0.000/0.000 | 0.103/0.106 → 0.064/0.104 |
| bitmap | Slide | 0.166/0.171 → 0.007/0.011 | 0.000/0.000 → 0.000/0.000 | 0.047/0.050 → 0.000/0.000 | 0.118/0.123 → 0.007/0.011 |
| bitmap | Fade | 0.171/0.262 → 0.004/0.007 | 0.000/0.000 → 0.000/0.000 | 0.053/0.081 → 0.000/0.000 | 0.118/0.183 → 0.004/0.006 |
| bitmap | Tint | 0.171/0.185 → 0.006/0.009 | 0.000/0.000 → 0.000/0.000 | 0.053/0.054 → 0.000/0.000 | 0.119/0.131 → 0.006/0.009 |

### lavapipe

| Glyphs | Phase | Frame | UI | Emit | Drawer |
| --- | --- | ---: | ---: | ---: | ---: |
| SDF | Scroll | 0.229/0.470 → 0.145/0.477 | 0.002/0.004 → 0.004/0.008 | 0.086/0.197 → 0.002/0.004 | 0.143/0.279 → 0.137/0.472 |
| SDF | Slide | 0.232/0.375 → 0.060/0.178 | 0.001/0.002 → 0.004/0.007 | 0.074/0.116 → 0.003/0.004 | 0.155/0.248 → 0.054/0.169 |
| SDF | Fade | 0.183/0.249 → 0.035/0.059 | 0.001/0.002 → 0.002/0.005 | 0.061/0.081 → 0.001/0.003 | 0.121/0.168 → 0.031/0.051 |
| SDF | Tint | 0.190/0.344 → 0.028/0.050 | 0.001/0.002 → 0.002/0.004 | 0.063/0.102 → 0.001/0.002 | 0.125/0.234 → 0.025/0.044 |
| bitmap | Scroll | 0.376/0.606 → 0.069/0.106 | 0.004/0.007 → 0.002/0.003 | 0.118/0.205 → 0.001/0.002 | 0.249/0.421 → 0.065/0.101 |
| bitmap | Slide | 0.311/0.552 → 0.016/0.027 | 0.002/0.004 → 0.001/0.002 | 0.089/0.131 → 0.001/0.001 | 0.222/0.418 → 0.015/0.024 |
| bitmap | Fade | 0.280/0.376 → 0.015/0.024 | 0.002/0.004 → 0.001/0.002 | 0.088/0.109 → 0.000/0.001 | 0.190/0.269 → 0.014/0.021 |
| bitmap | Tint | 0.265/0.346 → 0.014/0.023 | 0.002/0.003 → 0.001/0.002 | 0.082/0.104 → 0.000/0.001 | 0.180/0.242 → 0.013/0.021 |

## Work and uploads

Both GPUs produced the same counts. Uploads show mean / peak bytes per frame. The table uploaded
96 bytes per frame, one 48-byte identity and one 48-byte dynamic entry. The vertex stride was
80 bytes on both paths.

| Phase | Vertex bytes CPU → table | Max draws CPU → table | Rebuilds CPU → table | Patches CPU → table |
| --- | ---: | ---: | ---: | ---: |
| Scroll (SDF) | 562,913/566,080 → 63,190/1,665,280 | 76 → 224 | 299 → 4 | 0 → 0 |
| Scroll (bitmap) | 560,053/566,080 → 63,190/1,665,280 | 76 → 224 | 299 → 4 | 0 → 0 |
| Slide | 783,619/786,240 → 0/0 | 1 → 1 | 0 → 0 | 299 → 0 |
| Fade | 786,240/786,240 → 0/0 | 1 → 1 | 0 → 0 | 300 → 0 |
| Tint | 786,240/786,240 → 0/0 | 1 → 1 | 0 → 0 | 300 → 0 |

Scroll left its margin four times in 300 frames (1.3%). Each rebuild refreshed the cached vertex
prefix once in each of the three fenced frame slots, leaving 288 frames with only the 96-byte
paint upload. The extra draw calls come from submitting the retained rows in the margin. The
scissor rejects pixels outside the viewport. Slide, Fade and Tint uploaded zero vertex bytes
for all 300 frames.

## Pixel parity

Forge, Shop and Home returned AE 0 for bitmap and SDF on both GPUs against the saved `815e1cb`
baseline, 12 comparisons. All four dynamic phases returned AE 0 on both GPUs in both glyph modes
at the whole-pixel sample. The parity tool verified that the table path submitted the sample
without changing or uploading geometry.

Fractional samples add 0.375 px on the movement axis. AE counts RGBA pixels that differ.

| Backend | Glyphs | Scroll AE | Slide AE |
| --- | --- | ---: | ---: |
| RTX 3060 | SDF | 102,460 | 232,176 |
| RTX 3060 | bitmap | 0 | 81,244 |
| lavapipe | SDF | 98,895 | 227,827 |
| lavapipe | bitmap | 0 | 81,244 |

Raw logs and PNGs are in the prototype worktree's `host/artifacts/table/`.
