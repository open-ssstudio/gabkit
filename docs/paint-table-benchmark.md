# Node paint table benchmark

Standard preset, ReleaseFast, 1080 × 2160 offscreen. Both paint modes use the same executable,
geometry caching and the same cache boundary for the mixed list phases. The scrolling phases warm
for 300 frames and the others for 60. Each phase then resets, primes three frames and measures
300 frames. Three matched runs per backend and glyph mode alternate CPU/table order. Timings
show the median of the three reported medians and p95s, in ms, from the app-thread CPU clock.
Uploads show mean and peak bytes per frame. The measured paint frames made zero atlas uploads and
zero allocation calls in UI, text, drawer and SDL.

```sh
cd host
zig build text-stress -- --bench --paint --standard --sdf --no-paint-table
zig build text-stress -- --bench --paint --standard --sdf
zig build text-stress -- --parity artifacts/table/dynamic --sdf
```

Use `--bitmap` for coverage glyphs and `VK_DRIVER_FILES` to select the NVIDIA or lavapipe ICD.

## CPU time

Cells give median / p95 as CPU path → paint table. A single pair means the reported values matched.
The one-minute load average was 5.87–8.90.

### RTX 3060

| Glyphs | Phase | Frame CPU | Update + layout | Shaping | Emit | Drawer |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| sdf | Scroll | 0.144/0.180 → 0.025/0.035 | 0.000/0.000 | 0.000/0.000 | 0.040/0.074 → 0.000/0.000 | 0.103/0.108 → 0.024/0.035 |
| sdf | Slide | 0.165/0.208 → 0.006/0.006 | 0.000/0.000 | 0.000/0.000 | 0.048/0.052 → 0.000/0.000 | 0.116/0.156 → 0.005/0.006 |
| sdf | Fade | 0.170/0.175 → 0.006/0.008 | 0.000/0.000 | 0.000/0.000 | 0.054/0.054 → 0.000/0.000 | 0.116/0.121 → 0.005/0.008 |
| sdf | Tint | 0.169/0.176 → 0.006/0.008 | 0.000/0.000 | 0.000/0.000 | 0.053/0.054 → 0.000/0.000 | 0.117/0.128 → 0.005/0.008 |
| sdf | Scroll + timer | 0.146/0.181 → 0.029/0.055 | 0.001/0.001 → 0.001/0.002 | 0.001/0.001 → 0.001/0.002 | 0.040/0.075 → 0.000/0.001 | 0.104/0.107 → 0.026/0.050 |
| sdf | Parked list + timer | 0.027/0.028 → 0.011/0.016 | 0.001/0.001 → 0.001/0.002 | 0.001/0.001 → 0.001/0.002 | 0.000/0.000 → 0.000/0.001 | 0.025/0.026 → 0.009/0.012 |
| sdf | Panel fade + clip | 0.147/0.152 → 0.024/0.028 | 0.000/0.000 | 0.000/0.000 | 0.043/0.044 → 0.000/0.000 | 0.104/0.107 → 0.023/0.027 |
| sdf | Panel fade + scrolled list | 0.147/0.167 → 0.024/0.024 | 0.000/0.000 | 0.000/0.000 | 0.044/0.045 → 0.000/0.000 | 0.103/0.117 → 0.024/0.024 |
| sdf | Hidden tween | 0.024/0.024 → 0.023/0.024 | 0.000/0.000 | 0.000/0.000 | 0.000/0.000 | 0.024/0.024 → 0.023/0.023 |
| sdf | Button pulse + scrolled list | 0.025/0.026 → 0.009/0.021 | 0.000/0.000 → 0.000/0.001 | 0.000/0.000 | 0.000/0.000 → 0.000/0.001 | 0.025/0.025 → 0.008/0.020 |
| sdf | Scroll + clipped bars | 0.156/0.194 → 0.028/0.038 | 0.000/0.000 → 0.000/0.001 | 0.000/0.000 | 0.048/0.085 → 0.000/0.000 | 0.108/0.111 → 0.028/0.037 |
| bitmap | Scroll | 0.140/0.175 → 0.025/0.031 | 0.000/0.001 → 0.000/0.000 | 0.000/0.000 | 0.039/0.073 → 0.000/0.000 | 0.101/0.104 → 0.024/0.031 |
| bitmap | Slide | 0.160/0.168 → 0.006/0.006 | 0.000/0.000 | 0.000/0.000 | 0.047/0.048 → 0.000/0.000 | 0.112/0.121 → 0.005/0.006 |
| bitmap | Fade | 0.168/0.173 → 0.006/0.006 | 0.000/0.000 | 0.000/0.000 | 0.053/0.054 → 0.000/0.000 | 0.114/0.118 → 0.005/0.006 |
| bitmap | Tint | 0.166/0.174 → 0.006/0.008 | 0.000/0.000 | 0.000/0.000 | 0.053/0.057 → 0.000/0.000 | 0.113/0.120 → 0.005/0.007 |
| bitmap | Scroll + timer | 0.142/0.176 → 0.027/0.034 | 0.001/0.001 | 0.001/0.001 | 0.039/0.073 → 0.000/0.000 | 0.101/0.105 → 0.025/0.032 |
| bitmap | Parked list + timer | 0.026/0.026 → 0.010/0.011 | 0.001/0.001 | 0.001/0.001 | 0.000/0.000 | 0.024/0.024 → 0.008/0.009 |
| bitmap | Panel fade + clip | 0.140/0.143 → 0.024/0.034 | 0.000/0.000 | 0.000/0.000 | 0.042/0.042 → 0.000/0.000 | 0.098/0.101 → 0.023/0.033 |
| bitmap | Panel fade + scrolled list | 0.143/0.151 → 0.024/0.024 | 0.000/0.000 | 0.000/0.000 | 0.043/0.044 → 0.000/0.000 | 0.100/0.105 → 0.023/0.024 |
| bitmap | Hidden tween | 0.023/0.024 | 0.000/0.000 | 0.000/0.000 | 0.000/0.000 | 0.023/0.023 |
| bitmap | Button pulse + scrolled list | 0.024/0.032 → 0.009/0.020 | 0.000/0.000 → 0.000/0.001 | 0.000/0.000 | 0.000/0.000 → 0.000/0.001 | 0.024/0.031 → 0.008/0.019 |
| bitmap | Scroll + clipped bars | 0.152/0.190 → 0.028/0.037 | 0.000/0.000 | 0.000/0.000 | 0.047/0.084 → 0.000/0.000 | 0.105/0.109 → 0.028/0.036 |

### lavapipe

| Glyphs | Phase | Frame CPU | Update + layout | Shaping | Emit | Drawer |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| sdf | Scroll | 0.205/0.437 → 0.031/0.080 | 0.002/0.004 → 0.001/0.003 | 0.000/0.000 | 0.072/0.188 → 0.001/0.002 | 0.130/0.268 → 0.029/0.073 |
| sdf | Slide | 0.198/0.381 → 0.013/0.024 | 0.001/0.002 | 0.000/0.000 | 0.066/0.126 → 0.001/0.001 | 0.130/0.257 → 0.012/0.022 |
| sdf | Fade | 0.176/0.256 → 0.013/0.022 | 0.001/0.002 → 0.001/0.001 | 0.000/0.000 | 0.062/0.083 → 0.001/0.001 | 0.114/0.175 → 0.012/0.019 |
| sdf | Tint | 0.174/0.249 → 0.013/0.022 | 0.001/0.002 → 0.001/0.001 | 0.000/0.000 | 0.060/0.078 → 0.001/0.001 | 0.113/0.171 → 0.012/0.019 |
| sdf | Scroll + timer | 0.217/0.478 → 0.041/0.107 | 0.005/0.012 → 0.004/0.010 | 0.007/0.015 → 0.006/0.012 | 0.072/0.194 → 0.002/0.004 | 0.133/0.284 → 0.029/0.077 |
| sdf | Parked list + timer | 0.035/0.077 → 0.017/0.032 | 0.004/0.008 → 0.003/0.005 | 0.005/0.010 → 0.003/0.006 | 0.001/0.003 → 0.001/0.002 | 0.026/0.054 → 0.010/0.020 |
| sdf | Panel fade + clip | 0.192/0.410 → 0.031/0.072 | 0.001/0.003 | 0.000/0.000 | 0.066/0.151 → 0.001/0.002 | 0.124/0.267 → 0.029/0.067 |
| sdf | Panel fade + scrolled list | 0.212/0.477 → 0.027/0.064 | 0.001/0.003 | 0.000/0.000 | 0.071/0.169 → 0.001/0.002 | 0.140/0.301 → 0.025/0.059 |
| sdf | Hidden tween | 0.027/0.051 → 0.024/0.050 | 0.001/0.003 | 0.000/0.000 | 0.000/0.001 | 0.025/0.047 → 0.022/0.045 |
| sdf | Button pulse + scrolled list | 0.030/0.066 → 0.013/0.024 | 0.001/0.003 → 0.001/0.002 | 0.000/0.000 | 0.001/0.003 → 0.001/0.002 | 0.027/0.060 → 0.011/0.020 |
| sdf | Scroll + clipped bars | 0.227/0.505 → 0.036/0.099 | 0.002/0.004 | 0.000/0.000 | 0.098/0.224 → 0.001/0.002 | 0.134/0.300 → 0.034/0.093 |
| bitmap | Scroll | 0.151/0.239 → 0.023/0.054 | 0.001/0.002 | 0.000/0.000 | 0.049/0.102 → 0.000/0.001 | 0.098/0.143 → 0.021/0.050 |
| bitmap | Slide | 0.166/0.383 → 0.014/0.032 | 0.001/0.002 | 0.000/0.000 | 0.053/0.130 → 0.001/0.002 | 0.112/0.253 → 0.012/0.028 |
| bitmap | Fade | 0.183/0.371 → 0.011/0.023 | 0.001/0.002 | 0.000/0.000 | 0.062/0.127 → 0.001/0.001 | 0.118/0.238 → 0.009/0.021 |
| bitmap | Tint | 0.184/0.404 → 0.010/0.022 | 0.001/0.002 → 0.001/0.001 | 0.000/0.000 | 0.064/0.144 → 0.000/0.001 | 0.119/0.266 → 0.009/0.019 |
| bitmap | Scroll + timer | 0.170/0.248 → 0.030/0.068 | 0.004/0.007 → 0.003/0.006 | 0.005/0.008 → 0.004/0.007 | 0.052/0.098 → 0.001/0.002 | 0.099/0.150 → 0.022/0.050 |
| bitmap | Parked list + timer | 0.028/0.056 → 0.021/0.056 | 0.003/0.007 → 0.003/0.008 | 0.004/0.008 → 0.004/0.011 | 0.001/0.002 → 0.001/0.003 | 0.020/0.040 → 0.014/0.037 |
| bitmap | Panel fade + clip | 0.147/0.209 → 0.021/0.035 | 0.001/0.002 | 0.000/0.000 | 0.054/0.075 → 0.001/0.001 | 0.094/0.137 → 0.019/0.033 |
| bitmap | Panel fade + scrolled list | 0.150/0.236 → 0.022/0.039 | 0.001/0.002 | 0.000/0.000 | 0.054/0.082 → 0.001/0.001 | 0.095/0.154 → 0.021/0.036 |
| bitmap | Hidden tween | 0.024/0.040 → 0.023/0.037 | 0.001/0.003 → 0.001/0.002 | 0.000/0.000 | 0.000/0.001 | 0.022/0.038 → 0.021/0.035 |
| bitmap | Button pulse + scrolled list | 0.021/0.046 → 0.016/0.036 | 0.001/0.002 → 0.001/0.003 | 0.000/0.000 | 0.001/0.002 | 0.019/0.041 → 0.014/0.031 |
| bitmap | Scroll + clipped bars | 0.168/0.245 → 0.024/0.054 | 0.001/0.002 | 0.000/0.000 | 0.063/0.108 → 0.001/0.001 | 0.101/0.147 → 0.022/0.051 |

## Draws, uploads, and emitter work

Work counts matched across the two backends. Draws report peak submitted runs and rebuilds and patches
cover the 300 measured frames. The vertex stride is 80 bytes and each paint entry is 48 bytes.

| Glyphs | Phase | Max draws | Vertex bytes | Paint bytes | Rebuilds | Patches |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| sdf | Scroll | 78 | 564890/568000 → 63267/1667200 | 0/0 → 95/96 | 299 → 4 | 0 |
| sdf | Slide | 1 | 783619/786240 → 0/0 | 0/0 → 95/96 | 0 | 299 → 0 |
| sdf | Fade | 1 | 786240/786240 → 0/0 | 0/0 → 96/96 | 0 | 300 → 0 |
| sdf | Tint | 1 | 786240/786240 → 0/0 | 0/0 → 96/96 | 0 | 300 → 0 |
| sdf | Scroll + timer | 78 | 564897/568000 → 65110/1667200 | 0/0 → 95/96 | 299 → 4 | 0 → 295 |
| sdf | Parked list + timer | 76 → 77 | 1920/1920 | 0/0 | 0 | 299 |
| sdf | Panel fade + clip | 76 | 565468/567360 → 0/0 | 0/0 → 95/96 | 0 | 299 → 0 |
| sdf | Panel fade + scrolled list | 76 → 77 | 565468/567360 → 0/0 | 0/0 → 143/144 | 0 | 299 → 0 |
| sdf | Hidden tween | 76 | 0/0 | 0/0 | 0 | 0 |
| sdf | Button pulse + scrolled list | 76 → 77 | 1920/1920 | 0/0 | 0 | 299 |
| sdf | Scroll + clipped bars | 116 | 576819/580160 → 64620/1703040 | 0/0 → 95/96 | 299 → 4 | 0 |
| bitmap | Scroll | 78 | 564890/568000 → 63267/1667200 | 0/0 → 95/96 | 299 → 4 | 0 |
| bitmap | Slide | 1 | 783619/786240 → 0/0 | 0/0 → 95/96 | 0 | 299 → 0 |
| bitmap | Fade | 1 | 786240/786240 → 0/0 | 0/0 → 96/96 | 0 | 300 → 0 |
| bitmap | Tint | 1 | 786240/786240 → 0/0 | 0/0 → 96/96 | 0 | 300 → 0 |
| bitmap | Scroll + timer | 78 | 564897/568000 → 65110/1667200 | 0/0 → 95/96 | 299 → 4 | 0 → 295 |
| bitmap | Parked list + timer | 76 | 1920/1920 | 0/0 | 0 | 299 |
| bitmap | Panel fade + clip | 76 | 550797/552640 → 0/0 | 0/0 → 95/96 | 0 | 299 → 0 |
| bitmap | Panel fade + scrolled list | 76 | 565468/567360 → 0/0 | 0/0 → 143/144 | 0 | 299 → 0 |
| bitmap | Hidden tween | 76 | 0/0 | 0/0 | 0 | 0 |
| bitmap | Button pulse + scrolled list | 76 | 1920/1920 | 0/0 | 0 | 299 |
| bitmap | Scroll + clipped bars | 116 | 576819/580160 → 64620/1703040 | 0/0 → 95/96 | 299 → 4 | 0 |

The reviewer’s emit probe also covered a repeated fling beyond the initial guard. The paint table
reduced that case from 299 rebuilds to one. The parked timer and button pulse had zero rebuilds
in both modes.

The paint table matched or improved both CPU statistics for all 44 combinations.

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

Raw benchmark logs and parity PNGs are under `host/artifacts/table/`.
