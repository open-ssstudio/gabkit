# Agent live-control protocol v1

Implemented by `host/src/agent/control.zig` (requests parsed in `protocol.zig`, limits and the discovery file in
`wire.zig`); spoken by `host/tools/gk-ctl.zig`. A development tool protocol, not game data: nothing ships it, and
release builds do not contain it. How a game is started, what each command is for and how time behaves is in
[Agent control: live](../host.md#agent-control-live-gk-ctl); this file is the contract for the wire.

## Versioning

The protocol version is 1. It is reported in the discovery file (`.version`) and by `hello` (`"version"`). A client
that reads another version must not send commands. Adding a command, a request field with a default or a reply field
keeps version 1 (a client ignores reply fields it does not know; the host ignores request fields it does not know);
changing what an existing command or field means, or removing one, bumps the version and this file.

## Transport

- TCP on `127.0.0.1` only, one connection at a time. The host listens when started with `--gk-listen[=port]` (port 0
  or no port picks a free one) and is built with live control (below). Without the flag nothing listens.
- A second connection receives a `busy` failure (`{"ok":false,"error":"busy: another client is connected","code":"busy","hint":"..."}`) and is closed. The slot
  frees when the first client disconnects, and a command still running for it is cancelled (a held press is cancelled,
  never released). A client that only shuts down its sending side keeps being served: every line it sent is answered
  and the replies are sent before the host closes the connection. While it waits for a long command, another
  connection takes over the slot and cancels that command: the host cannot tell a half-closed client that waits from
  one that has gone. (Any local process can take the slot first: loopback TCP has no way to prevent it. Without the
  token it can do nothing else.)
- One JSON object per line: UTF-8, ended by `\n` (`\r\n` is accepted; blank lines are ignored). A line longer than
  65536 bytes (`wire.max_line`) is refused with a `line_too_long` failure; the rest of that line is
  dropped and, once the connection is authenticated, it stays usable (before that, see the next rules).
- Requests are answered in order, one reply line per request line. A client may send several requests without waiting;
  the host runs them one at a time.
- The host closes a connection after a missing or wrong token, after any failure before the first valid token (a line
  that is not JSON, one that is too long) and when no valid token arrived within 5 seconds.
- While a `--gk-script` runs, requests wait unanswered in the socket and run after it ends.

## Discovery file

`<out>/gk-ctl/<name>-<pid>.zon`, where `<out>` is `--gk-out` (`artifacts` when it is not given or is `.`), `<name>` is
the game's `Config.app_name` or `Config.title` with every byte outside `[A-Za-z0-9_-]` replaced by `_`, and `<pid>` is the
process id. Written when listening starts, removed on a clean exit (a crash leaves it behind; clients try the newest
file first and move on when the port refuses, the token is refused or the process is gone). On POSIX any older file or
link of that name is removed and the file is created exclusively with mode 0600: it holds the token. On Windows it has
the access list the folder gives it.

```zon
.{
    .version = 1,
    .port = 41207,
    .token = "5b0f2d3c4a9e18776655aabbccddeeff",
    .pid = 624408,
    .name = "GabKit agent example",
}
```

| Field | Type | Meaning |
|---|---|---|
| `version` | `u32` | Protocol version; a client refuses any other. |
| `port` | `u16` | The loopback port. |
| `token` | string | 128 random bits from the OS CSPRNG as 32 lower-case hex digits, new for every run. |
| `pid` | `u32` | The host process. |
| `name` | string | The game's name, as given to the file name before sanitising. |

## Requests and replies

```json
{"id":7,"token":"5b0f2d3c4a9e18776655aabbccddeeff","cmd":"tap","target":{"path":"Shop/Claim"}}
{"id":7,"ok":true,"frame":412}
{"id":8,"cmd":"query","path":"Shop/Nope"}
{"id":8,"ok":false,"frame":413,"error":"node \"Shop/Nope\" does not exist","code":"not_found","hint":"Use `gk-ctl tree` to list node paths."}
```

| Field | Meaning |
|---|---|
| `id` | Optional integer, echoed in the reply (absent in the reply when absent in the request, or when the request could not be parsed far enough to read it). |
| `token` | Required on the first message of a connection; later messages may omit it. When present it must always match. A missing or wrong token gets an error reply and the host closes the connection. Compared in constant time. |
| `cmd` | The command name (below). Unknown names are an error reply. |

Every reply has `ok` and `frame` (the host's frame counter when the reply was made), except the busy refusal and
`reply too large`.

### Failures

Every failure has one shape, with all three fields always present: `error`, a human-readable message that is the same
text a failing scripted step prints; `code`, one of the names below for a client to branch on; `hint`, what to try next.
`code` and `hint` are never empty. The names are `wire.Code` in `host/src/agent/wire.zig`, the same list the host and
`gk-ctl` use.

| `code` | Meaning |
|---|---|
| `unauthorized` | Missing or wrong token. |
| `busy` | Another client holds the connection. |
| `invalid_request` | The line is not a request envelope: not JSON, or a wrong-typed `id`, `token` or `cmd`. A missing `cmd` is `unknown_command` with an empty name. |
| `line_too_long` | The line is over 65536 bytes. |
| `unknown_command` | `cmd` is not a command this build knows. |
| `invalid_arg` | A missing, malformed or out-of-range argument: a wrong field type, an unknown enum value, or a script that does not parse. |
| `not_found` | A node, query, action or command name that is not registered. |
| `wrong_state` | Valid command, wrong game state (`step` while running, `record start` while recording ...). |
| `unsupported` | The build or game lacks what the command needs (profiler, asset reloader, capture: `record` in a build without `-Dcapture`). |
| `step_failed` | A step or script failed. |
| `expect_failed` | A live `expect` (a plain one or a budget) did not hold. Inside a `run` script it is a `step_failed` for that step. |
| `action_failed` | A game callback (action, query, push sink) returned an error or an invalid reply. |
| `rejected` | A game action refused the request. |
| `reply_too_large` | The reply did not fit; ask for less. |
| `cancelled` | The command was cancelled. |
| `capture_pending`, `capture_failed`, `capture_stopped` | Profiler capture failures. |
| `io_failed` | A file could not be read or written. |
| `internal` | A host failure; report it. |

A game's action writes the same shape (`host.agent.Agent.writeFailure`); its `code` is one of the names above or a name
the game defines. An action reply with `"ok":false` that lacks `error`, `code` or `hint` is an invalid reply and
becomes an `action_failed` failure. Once the connection is
authenticated, errors never close it. Before the first valid token any failure (a bad or missing token, a line that is
not JSON, one that is too long) gets one error reply and the host closes the connection; a bad token closes it after
authentication too. Malformed JSON (`invalid_request`), a wrong field type or an unknown enum value (`invalid_arg`; unknown keys are ignored), an
unknown command and an oversized line are all error replies.

Strings in requests are JSON strings and may contain any escape. Numbers are plain JSON numbers. Strings in replies
are valid UTF-8: bytes that are not (a node's text, a log line) are replaced by U+FFFD, and a message cut to fit is cut
on a character boundary.

## Commands

A command that takes time replies when it is done; the others reply at once. Commands run at frame boundaries, one at a
time, in the order they arrived. "Step" commands are the scripted steps of
[agent-script.md](agent-script.md), run by the same code with the same checks and messages.

### Steps

| `cmd` | Request fields | Replies when |
|---|---|---|
| `tap` | `target` | the press and release were delivered (two frames) |
| `long_press` | `target`, `frames` (default 30) | the release was delivered |
| `drag` | `from`, `to`, `frames` (default 10) | the release was delivered |
| `hover` | `target` | the `hover` event was delivered; fails when the game did not set `Config.hover_and_wheel` |
| `wheel` | `target`, `dx`, `dy` (the values `Event.wheel` carries, SDL's sign; not both zero) | the `wheel` event was delivered; fails when the game did not set `Config.hover_and_wheel` |
| `finger_down` | `finger` (0 to 9), `target` | the finger went down; it stays down after the reply. Fails when it is already down or the game did not set `Config.fingers` |
| `finger_move` | `finger`, `target`, `frames` (default 1) | the finger reached the target (it must be down). A move still running when the command is cancelled or its client leaves cancels that finger |
| `finger_up`, `finger_cancel` | `finger` | the finger was lifted, or cancelled |
| `pinch` | `center` (a target), `from_distance`, `to_distance` (pixels between fingers 0 and 1), `frames` (default 10) | the fingers were lifted again; both must be up when it starts |
| `key` | `key`, `shift`, `ctrl`, `alt` | the key-down was delivered |
| `key_raw` | `code`, `mod` (default 0) | the key-down was delivered |
| `pad_connect`, `pad_disconnect` | none | the agent's gamepad plugged in or out |
| `pad_button` | `button`, `down` (optional) | without `down` the button went down and comes up on the next frame; `down: true` holds it, `down: false` lets it go |
| `pad_axis` | `axis`, `amount` (-1 to 1) | the axis was set and stays there |
| `text` | `text` | the text was delivered; fails when text input is not active |
| `wait_frames` | `frames` | that many frames passed |
| `wait_seconds` | `seconds` | `round(seconds * hz)` frames passed |
| `wait_until` | one of `visible`, `hidden`, `exists` (paths) or `text_equals` `{path, equals}`; `timeout_frames` (default 600) | the condition holds, or an error at the timeout |
| `expect` | one of `visible`, `not_visible`, `exists`, `text_equals` or `budget` (`{"metric":"frame_ms","op":"lt","value":16.6,"frames":60,"agg":"avg"}`, `op` one of `lt le gt ge eq`, `agg` one of `last avg max p95`) | at once |
| `shot` | `path` (optional) | the frame was captured (below) |
| `capture` | in a script, `.capture = .{ .frames = N }` or `.capture = .{ .spike = .{ .ms = T, .before = K } }` | the `.gkprof` file was written; the spike form waits for a frame over `T` ms |
| `call` | `name`, `args` (default "") | the game's command returned |
| `log` | `text` | at once |
| `clip` | `action` (`play` or `seek`), `name`, `seconds` (optional: `play` then starts where the clip starts, `seek` uses 0), `path` (optional), `speed` (default 1, for `play`) | the clip was played or posed, at once. The `clip` step of [agent-script.md](agent-script.md): `seek` poses the clip at `seconds` and holds it paused, `play` starts it there, `path` is the root of a component instance. With `action` `list` it is a live command, below |

A `target` is `{"path":"A/B"}` or `{"x":10,"y":20}` (drawable pixels). The same validation as at script load applies
(`frames` of 0, a target with both forms, `text` over 1023 bytes ...): a reply of `ok:false` with the validator's message.
A step that fails does not end the run; it is the reply to that command only.

Performance budgets accept the frame metrics (including `allocs`, `alloc_bytes`, `frees` and `free_bytes`, and the hardware counters `ipc`, `llc_miss`, `l1d_miss_pct`, ... listed in host.md), `scope:NAME`
for a named profiler scope in milliseconds, `zone:NAME` for named zone time in milliseconds, and `plot:NAME` for the
latest plotted value. Budgets use the newest finished frames. A name never interned in the timeline fails with
`unknown metric name`. A known name absent from a frame contributes zero unless the frame reported drops for that
metric type, in which case the budget fails with `data dropped`. A sample present in a frame with drops can under-report.

Games may register editor actions alongside legacy commands. A live `call` runs an action synchronously at the frame
boundary and returns the action's complete JSON envelope with the protocol `id` and `frame` fields added. An action
receives `args` as JSON text and writes either `{"ok":true,"result":...}` or
`{"ok":false,"error":"<message>","code":"<code>","hint":"<hint>"}` (see Failures). In scripts and `--check` runs, the same callback runs and its reply
must contain a boolean `ok`. A false flag, malformed JSON, or a callback error fails that step.

`gk-ctl call NAME --json '{...}'` validates that the supplied JSON is an object and sends its text in the `args`
string. Put `--json` immediately after `NAME`. Elsewhere it is part of the legacy argument string.

When an action exceeds the 56 KiB reply buffer, live control returns `code: "reply_too_large"` and recommends
`limit`/`offset` paging or the local `gk-scene` CLI. The scripted runner reports `reply_too_large` for the failed step.
A live `call` of a name that is neither a registered action nor a registered command fails with `not_found`.

`shot` without `path` renders to a temporary `<out>/gk-ctl/shot-<pid>.png` (removed again) and returns the PNG in the reply: `{"ok":true,"frame":N,"format":"png","bytes":N,"png_base64":"..."}`,
for PNGs up to 64 MiB (the reply buffer grows to the shot; an error beyond that: give a path). With `path` the host writes the file (the path is relative with no `..`, anything else is refused; it lands in
`--gk-out`, parent directories are created) and replies `{"ok":true,"path":"<resolved path>"}`.

### Dev tools `log` action and `log.recent` query

A game with dev tools attached also registers the action `log` and the query `log.recent` (`gk-ctl get log.recent`; an
action and a query never share a name, so `help` lists each once). They read the
structured console log the in-game drawer shows, so an agent and a person see the same entries. The query returns the
newest 50 entries. The action takes optional JSON `args`:

| Field | Meaning |
|---|---|
| `severity` | minimum severity: `info`, `warn` or `error` |
| `category` | one of `tune`, `cmd`, `agent`, `game`, `engine`, `build` |
| `search` | case-insensitive substring of the text or of the category name |
| `after` | only entries with a larger `seq` (poll with the last `seq` seen) |
| `limit` | newest matching entries to return, default 100, at most 256 |

```sh
gk-ctl call log --json '{"severity":"warn","limit":2}'
```

The reply is `{"ok":true,"log":{"total":N,"seen":{"info":N,"warn":N,"error":N},"entries":[...],"truncated":false}}`.
Entries are oldest first: `{"seq":N,"t":ms,"severity":"warn","category":"tune","count":N,"text":"..."}`. `t` is
milliseconds since SDL started (`SDL_GetTicks`), and `count` is greater than one when identical consecutive lines collapsed.
`total` is the `seq` of the newest entry ever created: it counts every entry, including ones the fixed-size ring (256 entries) dropped, and
the console's Clear never resets it, so polling with `after` keeps working. `seen` counts the lines written per severity (repeats included) since the last Clear. A collapsed repeat keeps its `seq` (only `count` and `t` change). `limit` 0 returns no entries. `truncated` is true when the
reply buffer held fewer entries than matched.

### Dev tools `playtest.mark` action

A game with dev tools attached registers the action `playtest.mark` (`gk-ctl mark [NOTE...]`). It saves a play-test mark, the
same as the F8 key and the console command `mark`: a new folder `<out>/playtest/<UTC time>-<note words>/` holding
`mark.json`, `tunables.txt`, `shot.png` and, when the engine keeps the rewind history, `state.gkimg` (docs/devtools.md
"Play-test mark"). Optional JSON `args`: `note` (text; a longer one is cut at 512 bytes, and a request over 2 KiB fails with `NoteTooLong`). The reply is `{"ok":true,"dir":"<folder>","state":true}`;
`state` is false when no state was saved (history off), and the manifest says why. The PNG is written by the host when the next
frame is drawn, by the engine's `captureFrame`, so it may appear a frame after the reply; `mark.json` has `"shot":null` when a
shot already waiting for the frame kept its place. `tick` in `mark.json` is the history's cursor: `replay-to` it after `--gk-restore`.

### Dev tools `playtest.bookmark` action

A game with dev tools attached registers the action `playtest.bookmark` (`gk-ctl bookmark [list | save [NAME] | jump NAME | delete NAME]`):
the named states of the Bookmarks window (docs/devtools.md "Bookmarks"). JSON `args`: `op` (`list`, the default, `save`, `jump` or
`delete`) and `name`. `list` replies `{"ok":true,"bookmarks":[{"name":"before-boss","kind":"bookmark","tick":3410,"offset":91234,"compat":"ok","loadable":true,"note":"","file":"artifacts/world/before-boss.gkimg"}],"more":0}`:
`kind` is `bookmark` or `mark`, `tick` and `offset` (the cursor's position in the history's log) are null when the file does not say, `compat` is `ok`, `other_build`, `other_layout`, `unreadable`, `unchecked` (its layout signature is longer than the part read, so opening decides) or `unknown`
(the rewind history is off), and `note` is the sentence the window shows. `save` replies `{"ok":true,"name":"...","tick":N}` (no name picks
`bm-DATE-TIME`), `jump` `{"ok":true,"tick":N,"in_history":B}` (paused in history when the state was saved in history; saved live it is the head, live and paused, with the `restored` hook run). A file that loaded but whose replay to the saved moment stopped early (a tick hook of the changed game failed) is still `ok`, with `"warning":"<reason>"` and the tick the replay reached, `delete` `{"ok":true}`. A file that cannot load, an unknown name,
a play-test mark to delete or history off is `{"ok":false,"code":"rejected","error":"<one sentence>"}` and changes nothing: a file that is refused leaves the run as it was.

### Live commands

| `cmd` | Request fields | Reply fields |
|---|---|---|
| `hello` | none | `version`, `name`, `pid`, `paused`, `speed`, `hz`, `headless`, `fixed_hz` (number or null), and `failure` (one line, `tick hook of game failed: Boom`) only while a game holds a failure |
| `query` | `path` | `path`, `visible`, `rect` `{x,y,w,h}` in drawable pixels (or null), `text` (string or null), `children` |
| `tree` | `path` (optional subtree root), `depth` (default 3, at most 32) | `nodes`: list of `{path, visible, rect, text, depth}`, parents before children; `truncated` when the reply limit (about 54 KiB) or a path longer than 512 bytes cut it short |
| `clip` with `action` `list` | `path` (optional: the root of a component instance) | `clips`: a list of `{screen, name, length, loop, state, time}` for every clip that plays on its own, of each registered screen (`screen` is its registered name, or an empty string), or `{on, name, ...}` with `on` the `path`, for the component instance at `path` (a node that is not an instance root is `invalid_arg`). `state` is `idle`, `playing`, `paused` or `held`, and `time` (seconds) comes with the last three. A clip a `then` moved on from is `idle`, and the clip it moved on to plays |
| `pause` / `resume` | none | `paused`. A failed hook of a [`host.engine`](../engine.md#errors) game pauses the run through this same state; `resume` clears the failure and runs on. In the rewind history `resume` branches: the future after the cursor is dropped and `branched_at` (the cursor tick) is in the reply |
| `step` | `n` (1 to 1000000) | `ticks`, after the last of `n` game ticks ran (a tick that failed or was skipped for a held failure is not counted, so a step can report fewer than `n`); an error unless paused |
| `speed` | `speed` (0.1 to 8) | `speed` |
| `logs` | `n` (default 50, at most 256) | `lines`: the last `n` log lines, oldest first, each at most 192 bytes |
| `profile` | optional `n` or read `frames` (default 30, at most 64); other actions have their own frame fields below; optional `action`: `read`, `top`, `zones`, `spikes`, `show`, `hide`, `toggle`, `gpu_sync_on`, `gpu_sync_off`, `gpu_split_on`, `gpu_split_off`, `gpu_passes_on`, `gpu_passes_off`, `gpu_passes_split_on`, `gpu_passes_split_off`, `capture` | default/read returns the newest profiler frames, oldest first, and a summary including `live_bytes` (latest bytes by allocation tag). The `overlay`, `gpu_sync`, `gpu_split`, `gpu_passes` and `gpu_passes_split` fields report the current switches (the last two are the per-pass GPU timing and its debug split of a 3D scene's pass; `get gpu` reads the list, see host.md "GPU pass timing"). `top` returns the busiest zones over `frames` (default 60, up to 240) with `total_ms`, `work_ms` (total minus the present waits inside the zone) and `wait` (true for `host.present.wait`, whose `work_ms` is always 0), ordered by `work_ms`; `zones` returns up to 128 zone events from the latest frame; `spikes` returns frames over `ms` (positive and finite, default 16.6 ms) in the newest `frames` (default 60, up to 240). `capture` accepts exactly one of `frames` (1 to 4096) or `ms` (positive finite spike threshold), optional `before` (0 to 240, default 60, only with `ms`) and optional `out` (a `.gkprof` basename with no path separators). It waits until the capture file is complete and replies with its `path`; files are written under `--gk-out` (`artifacts` by default). `gpu_split_on` enables split timing and GPU sync; `gpu_split_off` disables split timing. Existing `show`, `hide`, `toggle`, `gpu_sync_on` and `gpu_sync_off` actions are unchanged. Error when the build has no profiler (`-Dprofiler`, on in Debug). See host.md "Frame profiler" |
| `commands` | optional `name` | `commands`, `queries`, and `specs`: the registered names and their optional help metadata; when `name` is present only that name is returned |
| `get` | `name` | `value`: the JSON the game's query wrote; an error if the query fails or writes nothing |
| `push` | `action` `begin` (`name`, `size`), `chunk` (`offset`, `data`), `end` (`hash`, optional) or `abort` | see [Push](#push); an error unless the game installed an asset reloader |
| `record` | `action` `"start"` with `path`, or `"stop"` | `start`: `path`, `fixed_step`; `stop`: `steps`, `path`. `unsupported` in a build without `-Dcapture` (capture is on in Debug by default; `HostOptions.capture` for release). A recording holds input only: live `clip` commands are not recorded, as `call` is not |
| `run` | `source` (the script text) or `path` (a file the host reads); `name` | `steps`, when the script passed; its failure, as `step N (kind): reason`, is an error |
| `cancel` | none | `cancelled`: true when a command was running (it gets the error `cancelled`; a held press is cancelled, not released, and a pending profiler capture is abandoned unless file publication has already begun); false otherwise. Honoured as soon as it is the next line the host has read; a client that disconnects, or is replaced as described under Transport, cancels its command too |
| `quit` | none | the host stops after the reply is sent; exit code 0, or 2 when a `--gk-script` of this run had failed |

`gk-ctl help NAME` sends a `commands` request filtered by `name`. If the name matches no command, action, or query,
the host returns `code: "not_found"`. Older games ignore the filter and return the full list.

`gk-ctl profile [--frames N]` reads the existing frame summary (`profile N` remains accepted). `gk-ctl profile top
[--frames N]`, `gk-ctl profile zones`, and `gk-ctl profile spikes [--frames N] [--ms T]` expose the timeline queries (`zones`
and `spikes` also work as top-level commands). `gk-ctl profile capture N [--out FILE]` records a fixed number of
frames. `gk-ctl profile capture-spike --ms T [--before K] [--out FILE]` records the first frame over the threshold and
its preceding frames. `gk-ctl capture N` and `gk-ctl capture spike --ms T [--before K]` are aliases. Output names are basenames ending in `.gkprof`; the host
creates the output directories. Both capture commands wait for the file write and report the error name on failure.
For these commands, `--timeout SECONDS`
is a hard reply deadline; without it, fixed captures add their expected frame time and spike captures wait up to ten
minutes.

Capture failures include the cause in the `error` string when available.

`query` and `tree` use the screens the game registered with `ctx.agent.addScreen`; paths are the scripts' paths, and
the rect is where a `tap` would press. Current UI states are not readable from the runtime and are not reported.
`logs` returns what SDL's log output carried while listening, lines the game passed to `host.agent.logLine`, and
`log` steps; a game can also route `std.log` through `host.agent.logFn`.

`get engine` is registered by the `engine.agent` plugin of a `host.engine` game: `{"ticks":N,"seed":N,"seed_source":"given"|"entropy","paused":bool}`
and, while a hook failure is held, `"failure":{"hook":"tick","plugin":"game","error":"Boom"}`. In a build with the rewind
history (dev builds on desktop) it also has `"history":{"on":bool,"from":N,"head":N,"cursor":N,"in_history":bool}`
(only `on` when history is off). `paused` is true while
the agent's pause is on or a failure is held; `seed_source` is `entropy` only in a build without agent control (`-Dagent-control`, default off outside Debug) that nothing drives (no `--gk-seed`, script or `--gk-record`) where the engine took the seed from the OS (it logs it, so the run can repeat with `--gk-seed N`); anything else uses the given seed or `engine.default_seed`. A hook failure is held
only under live control that no script drives; with `--gk-script`, or with no live control, it ends the run with a
failure exit that names the hook, the plugin and the error.

`get power` is registered by the host in every build with live control: `{"thermal":"moderate","thermal_status":2,"headroom":0.71,"battery_pct":83,"battery":"on_battery","age_ms":420,"samples":912,"headroom_nan":1,"headroom_asks":91,"hint":{"state":"active","target_ns":16666667,"last_ns":4712000,"reports":5120,"failures":0}}`.
`thermal` is `unknown`, `none`, `light`, `moderate`, `severe`, `critical`, `emergency` or `shutdown` and `thermal_status` its number (-1 unknown);
`headroom`, `battery_pct` and `age_ms` (milliseconds since the sample, not since the headroom value) are `null` when unknown; `battery` is `unknown`, `on_battery`,
`no_battery`, `charging` or `charged`; `samples` counts power samples, `headroom_asks` the times the platform was asked for the headroom (once at start, then once per 10 s, so `headroom` can be 10 s old or more) and `headroom_nan` the asks the platform
answered NaN to (the last good value is kept; a NaN on every ask, the first included, means the device does not report headroom). The members `headroom_asks` and `hint` are additive. `hint` is the Android performance hint session (docs/host.md "Performance hint session"): `state` is `off`, `unsupported`, `failed`, `idle` or `active`, `target_ns` the frame period it is measured against (0 without one), `last_ns` the last reported CPU work, `reports` and `failures` count since start. On desktop `hint.state` is `unsupported` and `thermal` is `unknown` and `headroom` null.

`get exit` is registered the same way (`host.exit_info`, docs/analytics.md "Vendor kills and ANRs"): how the app's main process ended since the last launch, read once at start from `ApplicationExitInfo` (Android 11 and newer; only the main process, and only an exit recorded after the one reported before, so a relaunch with nothing new says `null`): `{"supported":true,"reason":"anr","reason_code":6,"status":0,"importance":100,"timestamp_ms":1796575504139,"description":"..."}`. `reason` is the lowercase name of `ApplicationExitInfo.REASON_*` (`reason_N` for a code the list lacks), `importance` 100 means the app was in the foreground, `timestamp_ms` is the wall clock, and `description` is the system's one line, cut to 160 printable ASCII characters. `{"supported":false,"reason":null}` on desktop and iOS. `{"supported":true,"reason":null}` means Android but no exit to report: nothing new since the last launch, a device before Android 11, a failed read, or `Config.exit_info` false.

`get haptics` is registered the same way: `{"supported":true,"enabled":true,"device":"ready","requested":12,"performed":9,"dropped_disabled":0,"dropped_muted":0,"dropped_rate":3,"dropped_unknown":0,"dropped_invalid":0,"dropped_unsupported":0,"failed":0}`. `device` is `unknown` (not asked yet), `ready`, `no_vibrator`, `permission_denied` (the APK lacks `Identity.vibrate`) or `unsupported` (desktop, iOS); the `dropped_*` counters and `failed` count since start (docs/host.md "Haptics").

### Rewind history actions

An engine game with the rewind history (docs/dev-loop.md "Rewind") registers these actions; `gk-ctl` has short forms.
Each is a `call` whose `args` is a JSON object. A call while history is off is `wrong_state`.

| Action | gk-ctl | Args | Reply |
|---|---|---|---|
| `engine.history` | `history [--hashes]` | `hashes` (bool) | `from`, `head`, `cursor`, `in_history`, `interval`, `images`, `bytes` (the image ring), `log_bytes`, `dropped` (images a full log or a cut forced out; the ring's rotation is not counted), `cuts`, `image_ticks` (ticks, or `{tick, cut, hash}` with `hashes`), and after a restart `carried` `{from_build, hashes, check, diverged, reset, added, dropped}` (`check`: the hash check runs; `diverged`: this pass already reported its first difference) |
| `engine.rewind` | `rewind T` | `tick`: a tick, or `-N` ticks before the cursor | `tick`, `image_tick` (the image it started from), `replayed`, `ms`, `in_history`. Paused |
| `engine.replay` | `replay-to T\|head [--check] [--stop-on-diverge]` | `tick` (a number or `"head"`), `check` (default: on after a live restart, off otherwise), `stop_on_diverge` | `tick`, `replayed`, `ms`, `checked`, `in_history`, `diverged` (null, or `{from, to, by, paths}`: `by` is `"image"` in the same build, which stops the replay, or `"hash"` after a restart into changed code, which goes on unless `stop_on_diverge`; `paths` are `{path, old, new}`, empty for `hash`), `stopped` when a record could not be replayed (also "a logged edit did not apply"), and `check_skipped` (why) when the restart changed a type or a repro file came from another build. Paused |
| `engine.history.verify` | `history verify [FROM TO]` | `from`, `to` | `deterministic` (false on a mismatch or a stop), `checked` (intervals), `mismatch` (null or as `diverged`), `stopped`. The live World is put back |
| `engine.history.diff` | `history diff T` | `tick`: an image tick | `tick`, `now`, `paths` `{path, then, now}` (at most 32); `not_found` when no image has that tick |
| `engine.history.save` | `history save NAME` | `name` (letters, digits, `-`, `_`, `.`) | `path` (`<out>/world/NAME.gkimg`), `bytes`, `images`, `from`, `head` |

A tick outside the window (`from` to `head`) is `wrong_state`, and so is `replay` while a hook failure is held. In history
the input steps (`tap`, `long_press`, `drag`, `hover`, `wheel`, `finger_down`, `finger_move`, `finger_up`, `finger_cancel`, `pinch`, `key`, `key_raw`, `text`, `pad_connect`, `pad_disconnect`, `pad_button`, `pad_axis`) and `run FLOW.zon` are
`wrong_state`: input is not sent into the past. `step` replays ticks from the log.

`specs` is a JSON object keyed by registered command, action or query name. Each value has `description`,
`args` (an array of `name`, `type`, `required`, `default` and `doc`), and `example`. A non-null `default`
is JSON literal text encoded as a string so clients can interpret it using the declared `type`. Specs are optional.

### Gallery actions

A game with the engine's `gallery` plugin (docs/dev-loop.md "Effect gallery"; dev builds) registers these actions, the query `gallery`
and the World conditions `gallery.idle` and `gallery.shots_ok`. `gk-ctl gallery SUB` is the short form of each. The scene and clock
changes land at the next frame. A change while a `gallery.shots` run is in progress is `wrong_state`; an unknown scene is `not_found`.

| Action | Args | Reply |
|---|---|---|
| `gallery.list` | none | `scene`, `index`, `time`, `length`, `paused`, `scenes` `[{name, length, still}]` |
| `gallery.scene` | `name`, or `next` or `prev` (bool) | `scene`, `index` |
| `gallery.time` | `t` seconds | `time` |
| `gallery.step` | `frames` (default 1, negative goes back) | `ok` |
| `gallery.pause`, `gallery.resume` | none | `ok` |
| `gallery.show` | `scene`, `time` (default the scene's still time) | `scene`, `time`. Paused, no HUD |
| `gallery.shot` | `path` (default `gallery/SCENE.png`) | `path` (resolved). The file is written by the end of the next frame. `wrong_state` while a scene is catching up |
| `gallery.shots` | `dir` (default `gallery`) | `scenes`, `dir`. Runs over the next frames; wait for `gallery.idle`, then expect `gallery.shots_ok` (no still failed and no two stills of a scene differed) |

`path` and `dir` follow the rule of every shot: relative with no `..`, landing under `--gk-out`; anything else is `invalid_arg`.

`get gallery` replies `{"scene","index","time","length","paused","scene_count","catching_up","shots":{"active","done","differ","failed"}}`:
the scene on screen, its clock, whether the gallery clock is paused, the number of scenes, whether a scene with a `tick` still has steps to run
to reach its time, and the last `gallery.shots` run (`done` is the scene it is at, `differ` and `failed` count scenes). The condition
`gallery.idle` is true when no shots run is active and no scene is catching up; `gallery.shots_ok` is true after a finished run with no
`differ` and no `failed`.

### Push

Uploads a file in pieces, for asset hot reload on a device ([assets.md](../assets.md#hot-reload-a3)). Only a game built with
`-Dasset-hot-reload` that called `Reload.attachAgent` understands it; any other game replies `ok:false` with an error
(a build without the option does not know the command at all). One upload at a time per game.

| `action` | Request fields | Reply fields |
|---|---|---|
| `begin` | `name` (the pack file name, e.g. `main.gkpack`; the game refuses another), `size` (1 to 268435456 bytes) | `received`: 0 |
| `chunk` | `offset` (the next expected byte), `data` (standard base64 of at most 32768 raw bytes) | `received`: bytes so far; out-of-order offsets and overruns are errors |
| `end` | `hash` (optional: xxHash3-64 of the whole file, 16 hex digits) | `push`: `{"queued":true,"bytes":N,"entries":N}` once the size, the hash and the pack's content hashes check out; the pack applies at the game's next frame |
| `abort` | none | none |

The token and the one-client rule apply as for every command, and a client that disconnects mid-upload abandons it (the
game frees the buffer). The upload buffer is the one heap allocation of this protocol after start-up (the size announced
by `begin`); chunks are decoded in the request scratch. `gk-ctl push FILE` does all four steps over one connection and prints
the reply to `end`. Adding the command keeps protocol version 1.

## Limits

| What | Limit |
|---|---|
| Request line | 65536 bytes |
| Reply (except a returned shot) | 56 KiB; a larger one becomes a `reply_too_large` failure |
| Returned shot | 64 MiB of PNG (the sanity ceiling; the reply buffer grows to the shot, `gk-ctl` reads a reply line up to 96 MiB) |
| `text` step | 1023 bytes |
| Registered commands and actions | 64 each |
| Registered queries | 32 |
| `push` | one chunk 32 KiB raw (about 43 KiB on the wire), one file 256 MiB |
| Log ring | 256 lines of 192 bytes |

Memory is fixed at startup (336 KiB, one allocation) plus the 48 KiB static log ring; registering the first action adds a
56 KiB reply buffer reused by scripted checks. A returned shot allocates its reply buffer (4/3 of the PNG, rounded up to 1 MiB) on first use and regrows it when a larger shot arrives; a 4K shot is a few tens of MiB, once.
Parsing a request, running a step and answering use no heap after that. The exceptions are the ones scripts already
have (and `push`'s upload buffer): `run` parses a script, `record` appends to a list, shots render and encode a PNG.

Known limit: a client that half-closes its sending side (for example `nc -N`) can be replaced by any new local connection, which cancels the half-closed client's running command before the newcomer authenticates. `gk-ctl` never half-closes.
