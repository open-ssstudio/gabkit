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
set exactly one condition, and `alt` on `select_all`, `copy`, `paste` or `cut`.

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
| `key` | `{ key: Key, shift: bool = false, ctrl: bool = false, alt: bool = false }`; `Key` is `left right home end backspace delete enter escape select_all copy paste cut` |
| `key_raw` | `{ code: u32, mod: u16 = 0 }`: an SDL keycode and `SDL_Keymod` bits |
| `text` | string, at most 1023 bytes |
| `wait_until` | `{ visible, hidden, exists: ?string, text_equals: ?TextCheck, timeout_frames: u32 = 600 }`, exactly one condition set |
| `expect` | one of `.visible`, `.not_visible`, `.exists` (a path), `.text = TextCheck` or `.budget = .{ .metric, .op, .value, .frames = 60, .agg = .avg }`, a frame-profiler budget (host.md "Frame profiler"): `.op` is `.lt .le .gt .ge .eq`, `.agg` is `.last .avg .max .p95`; needs a build with `-Dprofiler` (on in Debug) |
| `shot` | string, a PNG path |
| `call` | `{ name: string, args: string = "" }` |
| `log` | string |
| `quit` | none |

`TextCheck` is `{ path: string, equals: string }`. A `Target` is `{ path: ?string, x: ?f32, y: ?f32 }` with either
`path` or both `x` and `y`: a node path, or **drawable pixels**. Coordinates depend on the window's pixel size, so a
recording made at 2x pixel density does not replay at 1x; prefer path targets. Step semantics are in
[Agent control](../host.md#agent-control-scripted-runs).

## Recorder output

`--gk-record` writes `.version = 1`, `.seed` when set, and only the fields that differ from their defaults:
`tap`, `long_press`, `drag` (as the pointer tracker classified the press), `key`, `key_raw`, `text` and
`wait_frames`. Real hover and wheel input is not recorded. The recorder allocates one list entry per event; that is the one place a running agent allocates per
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
