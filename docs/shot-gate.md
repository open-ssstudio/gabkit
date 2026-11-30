# Visual regression gate

A game keeps approved screenshots of its key scenes, one set per quality tier. `zig build check-shots` renders every
scene at every tier through the host's existing shot paths and compares each render with its approved shot. A
perceptual difference over the threshold fails the step and writes a diff image. Agents run the check after visual
work; the owner looks at the diff and approves a new look with `zig build approve-shots`.

The gate catches regressions. It does not replace looking at the shot: a new look is judged by a person.

## Adopting it

In the game's `build.zig`, after the executable exists:

```zig
const host = @import("gabkit_host");

_ = host.addShotGate(b, host_dep, .{
    .exe = game_exe,
    .scenes = &.{
        .{ .name = "title", .script = b.path("shots/title.zon") },     // agent-script path
        .{ .name = "night", .args = &.{ "--lights", "medium" } },     // flag path: exe <args> --shot OUT.png
    },
    .tiers = &.{
        .{ .name = "post-low", .args = &.{ "--post", "low" } },
        .{ .name = "post-high", .args = &.{ "--post", "high" } },
    },
    .approved_dir = "shots/approved",   // committed: <approved_dir>/<tier>/<scene>.png
    .downscale = 3,                     // keep the committed PNGs small
});
```

| Option | Meaning |
|---|---|
| `exe` | The game executable that renders the shots. |
| `scenes` | `name` is the file name. Without `script` the scene renders as `exe <args> <tier args> <shot_flag> OUT.png`. With `script` it renders as `exe <args> <tier args> --gk-script SCRIPT --gk-headless --gk-out DIR`, and the script's `shot` step must be named `<name>.png` ([agent control](host.md#agent-control-scripted-runs)). |
| `tiers` | One approved set per tier; `args` select it. Default: one tier named `default`. |
| `approved_dir` | Relative to the build root. Default `shots/approved`. |
| `shot_flag` | Default `--shot`. |
| `downscale` | Box-filter reduction of every render before comparing and approving. Pick the smallest size that still shows a regression: the horde demo uses 6 (1080 x 2160 becomes 180 x 360). Default 1. |
| `threshold`, `max_pixels` | See below. Defaults 2.5 and 16. |
| `software` | On Linux the renders run on Mesa lavapipe (`VK_DRIVER_FILES`), so approved shots are the same on every machine; the step fails with a message when lavapipe is missing. Default true. |
| `cwd` | Working directory of the renders (default: the build root). |

`host_dep` is the `gabkit_host` dependency. The helper builds `shot-diff` from it. The game's executable must accept the
flags the scene lists, and for a script scene it must call `host.agent.captureFrame` in `frame()`.

The reference adopters are `host/tests/consumer` (two script scenes, one tier) and the horde demo in `host/build.zig`
(two scenes, the four post tiers, `host/shots/approved`).

## Steps

```bash
zig build check-shots      # render, compare with the approved set; fails on an unapproved change
zig build approve-shots    # copy the current renders over the approved set (the owner runs this)
```

- A failing scene prints `FAIL <tier>/<scene>: N of M pixels over delta E T (budget B) ...` and the diff image path.
- Diff images are `zig-out/shots/diff/<tier>/<scene>.png`: the current render dimmed to a quarter, changed pixels in
  pink. The current renders are `zig-out/shots/current/<tier>/<scene>.png`. A passing scene deletes its old diff.
- A missing approved shot is an error (exit 2): the first run of a new scene or tier fails until the owner approves.
- A render is cached by its inputs. Delete the cache entry or change the executable to force it again.

## The comparison (`shot-diff`)

`host/tools/shot-diff.zig` (pure part: `shot_diff.zig`, tests: `zig build test-shot-diff`) decodes both PNGs with the
pinned stb the host already uses, converts to CIELAB (sRGB, D65, alpha over black), and takes the CIE76 distance per
pixel. A pixel is **changed** when its distance exceeds the threshold; a shot **passes** when at most `max_pixels`
pixels changed. Different sizes fail.

- `threshold` (default 2.5 delta E): about the smallest difference a viewer notices side by side. Rounding noise of one
  8-bit level per channel is far below it.
- `max_pixels` (default 16): the noise budget for edge pixels that flip between machines. It is a count, so a real
  change that covers more than a speck always fails.

```bash
shot-diff compare APPROVED.png CURRENT.png [--diff OUT.png] [--threshold E] [--max-pixels N] [--name LABEL]
shot-diff reduce IN.png OUT.png FACTOR
```

Exit codes: 0 pass, 1 fail, 2 error (unreadable file, bad arguments, no approved shot).

Do not raise the threshold or the budget to make a nondeterministic scene pass. Two renders of the same build on the
same renderer must match; if they do not, the scene is nondeterministic and that is the bug to report.

## Determinism

With lavapipe, a scene that depends only on its script, seed and build renders byte-identical shots
([host.md](host.md#determinism-contract)). Approved shots come from lavapipe on Linux; a GPU renders different pixels
(the horde demo differs by far more than the threshold between the RTX 3060 and lavapipe), so check them on the same
renderer. Other platforms: run with `.software = false` and approve on that platform.
