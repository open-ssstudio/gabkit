# Agent script format v1

Implemented by `host/src/agent/script.zig` (`host.agent.Script`); recorded by `host/src/agent/record.zig`. A text
`.zon` file that a developer or coding agent reads, diffs and writes. It is a development tool format, not game
data: nothing ships it. How a run behaves (flags, timing, exit codes) is in [Agent control](../host.md#agent-control-scripted-runs);
this file is the contract for the file itself.

## Versioning

`.version` is optional. Absent means 1. The host rejects any other value at load, before it creates a window, with
`script <file>: unsupported script version (this host reads version 1)` and exit code 2. The recorder always writes
`.version = 1`. Adding a step kind or an optional field with a default keeps version 1 (older hosts fail to parse a
script that uses it, with a line and column); changing the meaning of an existing field bumps the version.

## Script

| Field | Type | Meaning |
|---|---|---|
| `version` | `?u32` | See above. |
| `seed` | `?u64` | Exposed as `ctx.agent_seed`; `--gk-seed` overrides it. |
| `max_frames` | `u32`, default 36000 | The run fails if still going after this many frames. |
| `steps` | list of `Step` | Run in order. |

Parsing is strict: an unknown field or step kind is an error with its line and column. Load-time validation then
rejects, naming the step (counted from 1): a target with both or neither of `path` and `x`/`y`, `frames = 0`,
`text` over 1023 bytes, `wait_seconds` that is negative, not finite or over 65535, a `wait_until` that does not
set exactly one condition, a `media_start` with an empty or over-900-byte `dir`, `every = 0`, or neither `video` nor `audio`, `alt` on `select_all`, `copy`, `paste` or `cut`, and invalid capture requests. Captures need
the profiler (`-Dprofiler`, on in Debug): frame captures take 1 to 4096 frames; spike captures need a positive finite
`ms` threshold and `before` at most 240 (default 60).

## Step

A tagged union, written `.{ .kind = payload }` (`.quit` has no payload).

| Kind | Payload |
|---|---|
| `wait_frames` | `u32` |
| `wait_seconds` | `f32` |
| `tap` | `Target` |
| `long_press` | `{ target: Target, frames: u32 = 30 }` |
| `drag` | `{ from: Target, to: Target, frames: u32 = 10 }` |
| `hover` | `Target`: the mouse at the target with no button down (`Event.hover`); fails the step unless the game set `Config.hover_and_wheel` |
| `wheel` | `{ target: Target, dx: f32 = 0, dy: f32 = 0 }`: `Event.wheel` at the target with exactly these `dx`, `dy` (SDL's sign: positive `dy` is away from the user, already after the user's natural-scrolling setting) and `flipped = false`, not both zero; fails the step unless the game set `Config.hover_and_wheel` |
| `finger_down` | `{ finger: u8, at: Target }`: agent finger 0 to 9 goes down at the target (`Event.finger`); fails when it is already down or the game did not set `Config.fingers` |
| `finger_move` | `{ finger: u8, to: Target, frames: u32 = 1 }`: a down finger moves in a straight line, one `move` per frame, to the target in `frames` frames |
| `finger_up` | `{ finger: u8 }` |
| `finger_cancel` | `u8`: the finger is cancelled (`phase = .cancel`), not lifted |
| `fingers` | `{ frames: u32 = 10, tracks: [{ finger: u8, from: ?Target, to: Target, up: bool = true }] }`: 1 to 10 distinct fingers move in lock step. A track with `from` goes down there on the step's first frame (it must be up); one without must already be down. `up` lifts it on the last frame |
| `pinch` | `{ center: Target, from: f32, to: f32, frames: u32 = 10 }`: fingers 0 and 1 (both up) go down on a horizontal line through `center`, `from` pixels apart, move to `to` apart over `frames` frames and lift |
| `key` | `{ key: Key, shift: bool = false, ctrl: bool = false, alt: bool = false }`; `Key` is `left right home end backspace delete enter escape select_all copy paste cut` |
| `key_raw` | `{ code: u32, mod: u16 = 0 }`: an SDL keycode and `SDL_Keymod` bits |
| `pad` | `.connect`, `.disconnect`, `.{ .button = Button }`, `.{ .button_down = Button }`, `.{ .button_up = Button }` or `.{ .axis = .{ .axis = Axis, .value = f32 } }`: the agent's gamepad as SDL gamepad events (`host.pad`). `button` goes down and up one frame later, `button_down` and `button_up` do one half (a hold); an axis value is -1 to 1 and stays set. `Button` is `south east west north back guide start left_stick right_stick left_shoulder right_shoulder dpad_up dpad_down dpad_left dpad_right`, `Axis` is `left_x left_y right_x right_y left_trigger right_trigger`; any pad step plugs the pad in first |
| `text` | string, at most 1023 bytes |
| `wait_until` | `{ visible, hidden, exists: ?string, text_equals: ?TextCheck, world: ?WorldCond, query: ?Query, timeout_frames: u32 = 600 }`, exactly one condition set; a `Query` is `"name"` or `.{ .name = "rune_ready", .arg = .fire }` (an enum name, integer, bool or string, converted to the type `engine.worldQuery` declared; host.md "Agent control") |
| `expect` | one of `.visible`, `.not_visible`, `.exists` (a path), `.text = TextCheck` or `.budget = .{ .metric, .op, .value, .frames = 60, .agg = .avg }`, a frame-profiler budget (host.md "Frame profiler"): `.op` is `.lt .le .gt .ge .eq`, `.agg` is `.last .avg .max .p95`; needs a build with `-Dprofiler` (on in Debug) |
| `shot` | string, a PNG path |
| `capture` | `profiler.CaptureRequest`: `.frames = N` or `.spike = .{ .ms = T, .before = K }`; waits until the `.gkprof` file is complete |
| `media_start` | `{ dir: string, every: u32 = 1, video: bool = true, audio: bool = true }`: starts writing every `every`th drawn frame as `dir/frame_NNNNNN.png` and the mixer's output as `dir/audio.wav`, relative to `--gk-out`; takes no frame (host.md "Capture video and audio") |
| `media_stop` | none: ends the capture and closes the files |
| `call` | `{ name: string, args: string = "" }` |
| `clip` | `{ action: .play or .seek = .play, name: string, at: ?f32 = null, on: ?string, speed: f32 = 1 }`: a UI clip of a screen registered with `addScreen`, at once (no frame). `.play` starts the clip at `at` seconds, or where the clip itself starts without `at` (the beginning, or the end at a negative `speed`), and lets the game's time run it. `.seek` poses it at `at` (0 without it) and holds it there, paused (a clip that does not play yet is started paused; a clip a `then` moved on from is restarted), so a `shot` after it shows that time at any frame rate. `on` is the path of the root of a component instance or runtime item, whose document's clip `name` is used; without it the first screen with a clip of that name plays it. Fails with a message for an unknown clip or node. `at` is finite and not negative, `speed` finite |
| `log` | string |
| `quit` | none |

Budget metrics include the frame fields (including `allocs`, `alloc_bytes`, `frees` and `free_bytes`), `scope:NAME` for
a named scope's milliseconds, `zone:NAME` for named zone time in milliseconds, and `plot:NAME` for the latest plotted
value. The aggregate and comparison rules are documented in [agent-control.md](agent-control.md).

`TextCheck` is `{ path: string, equals: string }`. A `Target` is `{ path: ?string, x: ?f32, y: ?f32 }` with either
`path` or both `x` and `y`: a node path, or **drawable pixels**. Coordinates depend on the window's pixel size, so a
recording made at 2x pixel density does not replay at 1x; prefer path targets. Step semantics are in
[Agent control](../host.md#agent-control-scripted-runs).

Capture files are written under `--gk-out` (`artifacts` by default). The script step uses an automatic basename; live
control exposes optional `.gkprof` output basenames. A frame capture writes the next `N` finished frames. A spike
capture waits until a frame exceeds `ms`, then includes up to `before` earlier frames and the spike frame. See the live
wire contract in [agent-control.md](agent-control.md).

## Recorder output

`--gk-record` writes `.version = 1`, `.seed` when set, and only the fields that differ from their defaults:
`tap`, `long_press`, `drag` (as the pointer tracker classified the press), `key`, `key_raw`, `text`, `pad` (`connect`, `disconnect`, `button_down`, `button_up`, `axis`) and
`wait_frames`. Real hover and wheel input is not recorded. Every real pad records onto the one agent pad: two pads replay merged on it, and one pad's disconnect unplugs the agent pad. Axis events are recorded as they come, one step each. The recorder allocates one list entry per event; that is the one place a running agent allocates per
event, and only while recording. A run that does not record allocates nothing per frame (a test replaces the
agent's allocator with a failing one and runs a script through every step kind).

## Example

```zon
.{
    .version = 1,
    .seed = 7,
    .steps = .{
        .{ .tap = .{ .path = "Button" } },
        .{ .expect = .{ .text = .{ .path = "Counter", .equals = "1" } } },
        .{ .shot = "after-tap.png" },
        .quit,
    },
}
```
