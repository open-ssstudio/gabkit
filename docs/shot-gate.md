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
    .assets = &.{.{ .source = b.path("assets/fixture/message.txt"), .dest = "fixture/message.txt" }}, // read at run time
});
```

| Option | Meaning |
|---|---|
| `exe` | The game executable that renders the shots. |
| `scenes` | `name` is the file name. Without `script` the scene renders as `exe <args> <tier args> <shot_flag> OUT.png`. With `script` it renders as `exe <args> <tier args> --gk-script SCRIPT --gk-headless --gk-out DIR`, and the script's `shot` step must be named `<name>.png` ([agent control](host.md#agent-control-scripted-runs)). |
| `tiers` | One approved set per tier; `args` select it. Default: one tier named `default`. |
| `approved_dir` | Relative to the build root. Default `shots/approved`. |
| `shot_flag` | Default `--shot`. |
| `downscale` | Box-filter reduction of every render before comparing and approving, so the committed PNGs stay small. The comparison compensates (see below). The horde demo uses 3 (1080 x 2160 becomes 360 x 720). Default 1. |
| `threshold`, `max_pixels` | Full-resolution values, see below. Defaults 2.5 and 0. |
| `software` | Linux only: the renders run on Mesa lavapipe (`VK_DRIVER_FILES` and `VK_ICD_FILENAMES`), and a render fails when its device is not llvmpipe (`GK_REQUIRE_SOFTWARE_GPU=1`, checked in the host's `Device.init`; only the exact value `1` turns the check on). Elsewhere, or without lavapipe, the step fails with a message. Default true. |
| `cwd` | Working directory of the renders (default: the build root). |
| `inputs` | Files the render reads at run time. Each is a cache input of the render. |
| `assets` | Files the render reads through the host's `asset_root`, which is relative to the executable: each `{ .source, .dest }` is copied beside a copy of the executable, which then runs from there. Cache inputs too. |

Tier and scene names become directory and file names under the install prefix, so each must be one path component
(not empty, no `/`, `\` or `..`) and `build.zig` panics at configure time otherwise; `.downscale = 0` is a configure error
too. A game executable built for another OS or CPU than the build machine cannot render here: `check-shots` and
`approve-shots` then fail with a message naming the target instead of an exec format error.

`host_dep` is the `gabkit_host` dependency. The helper builds `shot-diff` from it. The game's executable must accept the
flags the scene lists, and for a script scene it must call `host.agent.captureFrame` in `frame()`.

The reference adopters are `host/tests/consumer` (two script scenes, one tier) and the horde demo in `host/build.zig`
(two scenes, the post tiers `off` and `high`, downscale 3, `host/shots/approved`).

**Run-time inputs and caching.** Each render runs as `shot-diff exec --env K=V ... -- EXE ARGS`: the Vulkan and
software-GPU variables are arguments of that command, not environment of the build step, so the build's own environment
(`INVOCATION_ID`, `SHLVL`, `OLDPWD`, ...) is not part of the cache key. A render is cached by its arguments, its
executable, its output arguments and its declared inputs, and by nothing else (a second `check-shots` shows the renders
as cached; only the comparisons run again). A file the game reads at run time must therefore be embedded in the executable,
reached through `cwd` or an absolute asset root (those paths are hashed, not their contents, so a content change still
needs an `inputs` entry), or listed in `inputs` or `assets`. An undeclared file that changes will not re-render.

## Steps

```bash
zig build check-shots      # render, compare with the approved set; fails on an unapproved change
zig build approve-shots    # copy the current renders over the approved set (the owner runs this)
```

- Every run first deletes all of `<install prefix>/shots/current` and `<install prefix>/shots/diff` (also the tiers and
  scenes a game has dropped), so a crashed render or a missing approved shot never leaves an old image that looks current.
- A failing scene prints `FAIL <tier>/<scene>: N of M pixels over delta E T (budget B) ...` and the diff image path
  (T and B are the effective values after the downscale adjustment, in reduced pixels).
- Diff images are `zig-out/shots/diff/<tier>/<scene>.png`: the current render dimmed to a quarter, changed pixels in
  pink. The current renders are `zig-out/shots/current/<tier>/<scene>.png`.
- A missing approved shot is an error (exit 2): the first run of a new scene or tier fails until the owner approves.
- A passing render prints nothing. A failing one prints the game's own stderr (the GPU guard message, a panic) from
  `shot-diff exec`, then the exit code and the command line to rerun.

## The comparison (`shot-diff`)

`host/tools/shot-diff.zig` (pure part: `shot_diff.zig`, tests: `zig build test-shot-diff`) decodes both PNGs with the
pinned stb the host already uses, converts to CIELAB (sRGB, D65, alpha over black), and takes the CIE76 distance per
pixel. A pixel is **changed** when its distance exceeds the
effective threshold; a shot **passes** when at most the effective budget of pixels changed. Different sizes fail.

`threshold` and `max_pixels` are stated for the full-resolution shot. A reduced shot keeps only a share of a thin
change's contrast (a 1 px line keeps 1/`downscale` of it in the box average), so the comparison adjusts:

- Effective threshold = `threshold / downscale`, never below 0.5 (or `threshold` itself when that is lower). Defaults: 2.5
  at downscale 1, 0.83 at 3, 0.5 at 6.
- Effective budget = `max_pixels / downscale^2`, rounded down: `max_pixels` counts full-resolution pixels. The default is
  0, because unchanged renders are byte-identical on lavapipe, so noise needs no budget.

What the defaults catch: a change fails when it moves the mean colour of some `downscale` x `downscale` box by more than
the effective threshold. Roughly, a change of Delta E `d` covering `A` full-resolution pixels of one box is caught when
`d * A / downscale^2` exceeds the effective threshold; measured at downscale 3 (the defaults), a single pixel is caught above about Delta E 11 and a 1 px line above about Delta E 3.5, and a smaller
change can pass. At downscale 6 the limits are higher still. So the defaults catch a digit edit, an erased glyph, a
missing 20 px element, a 24 px block, a faint 1 px line and a tint shift on a thin line, and can miss a low-contrast
change of a few isolated pixels. Lower the downscale or the threshold where that matters. The pure tests in
`shot_diff.zig` pin these cases at downscale 1, 3 and 6.

- `threshold` (default 2.5 delta E): about the smallest difference a viewer notices side by side.
- `max_pixels` (default 0): raise it only for a scene whose edge pixels genuinely flip between machines, and prefer
  fixing the cause.

```bash
shot-diff compare APPROVED.png CURRENT.png [--diff OUT.png] [--threshold E] [--max-pixels N] [--downscale F] [--name LABEL]
shot-diff reduce IN.png OUT.png FACTOR
shot-diff clean PATH...
shot-diff exec [--env KEY=VALUE]... -- EXE [ARG]...
```

Exit codes: 0 pass, 1 fail, 2 error (unreadable file, bad arguments, no approved shot, a reduce factor above the image
size, a refused `clean` path, a `reduce` input with transparent pixels: a shot must be opaque, because the reduced PNG
is written as RGB). `compare --diff` deletes an old diff before anything else.

`clean` removes only directories whose path ends in `shots/current` or `shots/diff`; any other path, and any path with a
`..` component, is refused with exit 2. `exec` adds the `--env` variables to the inherited environment for the child
only, buffers the child's stderr, exits with the child's exit code (128 plus the signal number when it was killed) and
prints the buffered stderr only when that code is not 0.

Do not raise the threshold or the budget to make a nondeterministic scene pass. Two renders of the same build on the
same renderer must match; if they do not, the scene is nondeterministic and that is the bug to report.

## Determinism

With lavapipe, a scene that depends only on its script, seed and build renders byte-identical shots
([host.md](host.md#determinism-contract)), the same with the same Mesa version. Approved sets are for lavapipe on Linux:
the gate fails elsewhere unless `.software = false`, and a GPU renders different pixels (the horde demo differs by far
more than the threshold between the RTX 3060 and lavapipe). A Mesa upgrade can change pixels: after one, run
`check-shots`, look at any diff, and have the owner re-approve with `approve-shots`. Other platforms: run with
`.software = false` and approve on that platform.

## Phone tiers

A game whose layout depends on the safe area adds a tier that fakes a phone with the host's flags
([host.md](host.md#fake-safe-area-and-device-presets)); the renders stay deterministic because the window size, insets and DPI
come from the preset:

```zig
.tiers = &.{
    .{ .name = "desktop" },
    .{ .name = "phone", .args = &.{ "--gk-device", "iphone_x" } },   // 375x812 points, notch and home indicator insets
},
```

The flags are kept in release builds, which the gate renders. A script scene's own `--gk-window` still wins over the preset's
size. A new tier has no approved shots, so the first `check-shots` fails until the owner approves.

## Gallery stills

A game that has an engine `gallery` ([dev-loop.md](dev-loop.md#effect-gallery)) gets one still per scene from the gate, so an
effect that changes pixels fails `check-shots` like any other regression. A still is a pure function of the scene's clock time
(`particles.stateless`, `gpu.Beam` and `gpu.Bolt` with `.time`), so it is the same on every run.

```zig
const host = @import("gabkit_host");

_ = host.addShotGate(b, host_dep, .{
    .exe = game_exe,                      // a dev build: the gallery needs agent control
    .name = "gallery",                    // a second gate beside the game's own: check-shots-gallery, approve-shots-gallery
    .scenes = host.galleryShotScenes(b, &.{ "sparks", "embers", "bolt" }),   // the names the game gave engine.gallery
    .tiers = &.{.{ .name = "gallery" }},
    .downscale = 2,
});
```

`galleryShotScenes` makes one script scene for each name: the script calls `gallery.show` (the scene at its `still` time, paused,
no HUD), waits a frame, waits for the query `gallery.idle` (a scene with a `tick` may still be catching up) and takes the shot `<name>.png`. A name the game did not add fails its render with `not_found`. With
`.name` set the steps are `check-shots-NAME` and `approve-shots-NAME` and the current renders and diffs go under
`<install prefix>/NAME/shots/`, so the gate cannot clean another gate's files; leave it empty when the gallery is the game's only
gate. A new scene list has no approved shots, so its first `check-shots-gallery` fails until the owner approves it
(`approve-shots-gallery`); agents never run it.

## Clips as stills

A UI clip is approved as a set of stills: its look at a few times. Posing a clip is a pure function of its time
([ui-stack.md](ui-stack.md#clips)), so every still is the same on every run and a change to a clip fails `check-shots` like any
other regression. `host.clipShotScenes` makes one script scene per time:

```zig
_ = host.addShotGate(b, host_dep, .{
    .exe = game_exe,                       // a dev build: the `clip` step needs agent control
    .name = "intro-clip",                  // a gate beside the game's own: check-shots-intro-clip, approve-shots-intro-clip
    .scenes = host.clipShotScenes(b, .{ .clip = "intro", .times = &.{ 0, 0.1, 0.2, 0.4, 0.8 } }),
    .tiers = &.{.{ .name = "default" }},
    .downscale = 3,
});
```

Each scene is `intro-0100ms` and so on (the time in milliseconds, at least four digits) and its script is
`.clip = .{ .action = .seek, .name = "intro", .at = 0.1 }`, `wait_frames = 1`, `shot` `intro-0100ms.png`. The `seek` poses the clip
and holds it paused, so a frame rate or a hitch cannot move it. Pick the times at the beats: the start, the end and a frame at
each mark. `.on = "Hud/Card"` takes the clip of a component instance. The screen must be registered with agent control
(`addScreen`; an engine `ui` screen is), and the game starts on the screen the clip belongs to. A clip name no screen has fails its render with a
message. A new clip has no approved shots, so its first `check-shots-intro-clip` fails until the owner approves (`approve-shots-intro-clip`); agents never run it.

To look first, without a gate: `gk-ctl ui clip seek intro 0.4` then `gk-ctl shot out.png`, or `ui-shot ... --clip intro --frames 8` for
one contact sheet of the whole clip. No package of the repository has a clip gate yet, because none has a UI screen with a clip to
approve; `host.clipShotScenes` is the adopter's one line.

Two other ways to look. `gk-ctl gallery shots` writes every scene's still to a folder while the game runs and checks that
each scene comes back to the same pixels at the same time (a determinism check, with no approved set to compare to).
`gk-ctl gallery show NAME T` then `gk-ctl shot FILE` takes a still at any other time. The example gate is
`zig build check-shots-gallery` in `host/` (the seven scenes of `gallery-demo`).

## Repository size

Every tier multiplies the committed PNGs by the scene count. Keep few tiers (only those that differ in the pixels a
regression would change, not every quality level) and a downscale. The horde demo commits four shots (two scenes, the
post tiers `off` and `high`) at downscale 3: about 0.9 MB, written as RGB with a deep deflate search. Eight shots at
downscale 6 weighed 0.74 MB but did not catch a one-digit HUD edit.
