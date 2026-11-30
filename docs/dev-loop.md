# Dev loop

Game edits rebuild and relaunch in well under a second instead of half a minute. The build has two fixed profiles and a
watcher, `zig build dev`, that rebuilds on save, relaunches the game and reports every build in a status file. This is
milestone D0; the live restart with World state (E3) builds on it.

## Profiles

A desktop game gets two named profiles from `host.addGame` (`host/build.zig`). They are configuration in `build.zig`,
never a per-command flag: every agent and the reviewer share one build cache, and a flag would rebuild every dependency.

| Profile | Mode | Backend | Dev tools and agent control |
|---|---|---|---|
| **dev** | Debug | Zig's own x86_64 backend and linker on Linux x86_64; LLVM Debug elsewhere | on (`-Dagent-control` is passed as true to the host package; the profiler and the hot reloads follow Debug) |
| **release** | ReleaseSafe (`.release_optimize = .fast` for ReleaseFast) | LLVM and LLD, with a SHA-1 build id on Linux | off (the host's defaults for a release mode) |

C dependencies (SDL, FreeType, HarfBuzz) still compile through `zig cc` and are cached: only Zig code uses the own backend.

```zig
const std = @import("std");
const host = @import("gabkit_host");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const game = host.addGame(b, .{
        .name = "mygame",
        .target = target,
        .create_game = createGame,
    });
    b.installArtifact(game.release); // the default step builds the release profile
    // Files the running dev game reads beside its binary go beside each binary: `.bin` for release, `game.dev_bin` for dev.
    const assets = b.addInstallFileWithDir(b.path("assets/message.txt"), .bin, "message.txt");
    b.getInstallStep().dependOn(&assets.step);
    const dev_assets = b.addInstallFileWithDir(b.path("assets/message.txt"), game.dev_bin, "message.txt");
    game.dev_build.dependOn(&dev_assets.step);
}

/// Called once per profile with that profile's own host dependency, target and optimize mode.
fn createGame(b: *std.Build, dep: *std.Build.Dependency, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Module {
    _ = dep;
    return b.createModule(.{
        .root_source_file = b.path("src/main.zig"), // imports `gk_host`
        .target = target,
        .optimize = optimize,
    });
}
```

`create_game` has the shape of `addAndroidApk`'s: it returns the game's root module with the game's own imports, and takes
anything else it needs from the `dep` it is given, which is that profile's own host dependency (`dev` builds it with
agent control on). `addGame` then adds `gk_host` from the same dependency, so the game never mixes two builds of the host.
`addGame` calls `create_game` once per profile, so twice: the callback must not declare `b.option` or `b.step` (the second call
would collide) and should use options read before `addGame` and captured. After the callback `addGame` walks the game
module's import graph and panics if any module imports a `gk_host` that is not that profile's.
`game.dev_dependency` and `game.release_dependency` give `module("gk_devtools")` and the like. Add `.gk-dev*/` to the game's
`.gitignore`. Android and iOS builds do not use `addGame` (it panics for them): they stay on `addMobileApp` and
`addAndroidApk` with their own `-Doptimize`, which still works for every existing caller.

| Step | Does |
|---|---|
| `zig build release` | Builds and installs the release profile into `zig-out/bin` |
| `zig build dev` | The watcher (below) |
| `zig build dev-build` | The dev profile, installed into `dev/bin` under the install prefix (the watcher uses `.gk-dev/out/dev/bin`), so a one-shot run never replaces the release binary in `bin`. It is what the watcher rebuilds; agents wait on the status file instead of running it |

`GameOptions.step_prefix` (default none) puts a prefix on all three names (`"tool-"` gives `tool-dev`, `tool-dev-build`,
`tool-release`), so a second `addGame` in the same `build.zig` does not collide on step names. A prefixed game's watcher
keeps its state in `.gk-dev-tool` instead of `.gk-dev`.

CI, the reviewer's full suite and every release build stay clean one-shot LLVM builds.

## `zig build dev`

```sh
zig build dev                      # watch, rebuild, relaunch
zig build dev -- --clean           # discard the dev cache first, then the same
zig build dev -- --clean -- ARGS   # arguments after the second `--` go to the game (for example --gk-listen)
```

`zig build dev` runs `gk-dev` (`host/tools/gk-dev.zig`) as a child process and waits for it. `gk-dev` runs `zig build dev-build
--watch -fincremental --color off --summary line --prefix .gk-dev/out --cache-dir .gk-dev/cache` in the game's build root
(`-fno-incremental` on targets without Zig's own backend). The flags are fixed in the wrapper, not options of yours. The
watcher:

1. Reads the nested build's output. Every rebuild ends with a `Build Summary:` line; the errors printed before it are
   parsed into the status file. The nested zig prints nothing when a build starts, so the start comes from the build-start
   marker instead (see "The build-start marker").
2. Writes `.gk-dev/status.zon` for each build, atomically (a temporary file, then a rename), after saving the build
   counter to `.gk-dev/build`.
3. On a successful build, stops the running game (SIGTERM, then SIGKILL after 1.5 s) and starts the new binary in the
   build root with the game arguments. The first success only starts it. On a failed build the old game keeps running.
   If the status cannot be written the failure is logged and the game is relaunched anyway.
4. Keeps one watcher per build root: a second `zig build dev` there exits with a message. The lock is released when the
   watcher dies, however it dies.
5. Polls the mtimes of `build.zig` and `build.zig.zon` while the nested zig runs (every 200 ms). Zig's `--watch` does not
   reconfigure when they change, so a change stops the nested zig (SIGTERM to its process group, SIGKILL after 3 s) and
   starts it again, which reconfigures and builds with the new file; that build gets its own number.

The dev profile has its own cache (`.gk-dev/cache`), so a watcher never contends for cache locks with another
`zig build` in the same tree. The first start compiles SDL, FreeType and HarfBuzz for Debug once, which takes a minute.

If `build.zig` itself does not compile, `zig build` exits instead of watching. The watcher then writes a failed status
with the error and waits for `build.zig` or `build.zig.zon` to change before trying again, or 15 s, whichever comes first.
A retry that fails with the same message is not reported as a new build; a build that runs resets that memory.

### Cleanup and orphans

The nested zig and the game each run in their own process group, and `gk-dev` stops groups, so a compile server or a
helper the game forked goes with them. SIGINT, SIGTERM and SIGHUP (and, on Linux, the death of the parent `zig build`)
only set a flag; the main loop sees it within 200 ms and shuts down in order: SIGTERM to the game's group (SIGKILL after
3 s, so a game that ignores SIGTERM does not survive), then to the nested zig's group (SIGKILL after 3 s), then the
lock-file records are emptied and `gk-dev` exits. The shutdown waits for a game spawn in progress, so no child is ever
left unrecorded, and no game starts after it. (The signals are not blocked around spawns: a child inherits the signal
mask through exec and would then ignore SIGTERM.)

When `gk-dev` is killed without a chance to do that (SIGKILL, a panic, a scope stopped), the two groups are still
running. After the watcher takes the lock it records the groups' pids and their start times from `/proc`, with the boot
id, in `.gk-dev/watcher.lock` (a game that exits on its own is removed from the record); the next `zig build dev` in that
root reads the record first and kills every recorded group whose leader is still the recorded process: same pid, same
start time, same boot, and leading a group of that id. A group whose leader is gone is not killed, since nothing proves
its id still means ours (its members may linger until they exit on their own). A reused pid has another start time, so it
is never killed, and a record from an earlier boot is ignored. (The command line is not compared: `zig build`
re-executes itself as a cached maker binary.) It does this before it starts its own. This needs no wrapper: it works when
`gk-dev` is started directly. Linux only; elsewhere an orphan has to be stopped by hand.

### `--clean`

Zig's incremental compilation is young. A wrong incremental build looks like a game bug, so `--clean` restarts from
nothing: it deletes `.gk-dev/cache` and `.gk-dev/out` (a cold build of the dev profile follows) and then watches as
usual. If a clean build and an incremental one disagree, that is a Zig bug to report, not a game bug. The build number
keeps counting up across clean restarts.

### `.gk-dev/status.zon`

```zig
.{
    .build = 12,
    .ok = false,
    .errors = .{
        .{ .file = "src/game.zig", .line = 41, .column = 13, .message = "use of undeclared identifier 'hp'" },
    },
    .bin = "/home/me/mygame/.gk-dev/out/dev/bin/mygame",
    .finished = 1795000000123456789,
    .started = 1795000000023456789,
    .building = false,
}
```

| Field | Meaning |
|---|---|
| `.build` | Counts every finished build, successful or not. It only goes up: it is saved in `.gk-dev/build` before the status is written, so it survives a watcher killed in the middle of a build |
| `.ok` | The build succeeded and the binary at `.bin` is the one just built |
| `.errors` | One entry per `error:` line, in print order (at most 64). A location-less error has `.file = ""` and zeros. Notes and source excerpts are not included. Paths are as the compiler printed them, relative to the build root for the game's own files |
| `.bin` | The dev binary's absolute path. After a failed build it is the last good binary, if any |
| `.finished` | When the watcher saw the build end: nanoseconds of wall clock since the Unix epoch |
| `.started` | A lower bound, in the same clock, of the start of the build that `.ok` and `.errors` belong to; it only grows. While `.building` is true it is the start of the build in flight |
| `.building` | A build is in flight: its marker (or a restart of the nested zig) was seen and its summary has not. Then `.build`, `.ok`, `.errors` and `.finished` are still those of the previous build (after a watcher start: `.ok = false`, no errors, `.finished = 0`) |

The file is local only. A watcher does not delete it at startup: after a restart it shows `.building = true` and a fresh `.started` until the
first build finishes, so `.started` and `.building` (not the file's existence) say how fresh it is.

## The build-start marker

`zig build --watch` prints nothing when a rebuild begins (Zig 0.17.1: its progress pipe is not passed through, and `--watch`
excludes the build-server protocol), so the dev profile adds the start itself. `addGame` builds the helper
`tools/gk-dev-mark.zig` and runs it as a step that every step on the way to the dev binary depends on, the game's and the
engine's, so none of them reads a source before it ran. The step writes `SEQUENCE NANOSECONDS` (wall clock) to
`.gk-dev/build-started` through a temporary file and a rename. It re-runs whenever anything in its watched directories
changes, and the watcher publishes what it reads as `.started` and `.building` within 25 ms.

The marker stamps before any input of that build is read, so `.started` is never later than the true start. An edit that
fires no marker leaves `.started` where it was, and the agent rule below then waits instead of reading the wrong build.

**Watched roots.** Every directory below these roots, found at configure time:

- the game's build root (where `zig build dev` runs),
- the host package root (`host/`),
- the GabKit core root (the host's parent directory), and
- the module tree (the directory of the root source file) of every module in the dev executable's import graph, wherever it
  lives.

Not watched: `.git`, `.zig-cache`, `zig-cache`, `zig-out`, `zig-pkg`, `node_modules`, `.gk-dev*` (the watcher's own state),
`docs` and `artifacts` (no module root is below them; agents write there constantly), and fetched packages in Zig's global
cache (immutable by hash). Plus `build.zig` and `build.zig.zon`: the watcher polls them, restarts the nested zig and stamps
`.started` at that moment, since the restarted build may run no marker.

Zig 0.17.1 watches a directory non-recursively and has no custom steps, so the marker is a Run step whose inputs are one
directory input per watched directory (an `Options` path-directory input each); any entry added, removed or changed in a
watched directory re-runs it. The marker step is `has_side_effects`, so it is never skipped as cached.

**Known gaps** (each makes `.started` stay low, so the agent rule waits; none makes it read the wrong build):

- A directory created after the last configure is not watched until `build.zig` changes: edits of files inside it fire no
  marker (creating it does, in its parent). `touch build.zig` reconfigures.
- An edit outside the roots, or in an excluded directory, that the build still reads (an `@embedFile` or a build step input
  from another checkout) fires no marker. Zig only lets a module import below its root source file's directory, so source
  files stay inside the module trees; a build step reading a file outside them is the case.
- Writes inside a watched directory by anything, including the game, rebuild and relaunch it. Keep runtime files (saves,
  logs) under `.gk-dev` or outside the roots.
- A build that ran no marker, and whose end the watcher reads after the next build's marker already appeared, can take that
  marker as its own. That needs a build with no marker followed by a build starting before the watcher reads the previous summary
  line.

The marker costs nothing the build was not doing: see "Marker overhead" at the end of the Platforms section for the measurement.

## The agent rule

Run one watcher per worktree (`zig build dev` in its own terminal or background process). After a batch of edits:

1. Note the time of your last save, `save_time` (wall clock, nanoseconds since the epoch, as `date +%s%N`).
2. Poll `.gk-dev/status.zon` until `.started > save_time` and `.building == false`: the build that finished began after your
   save, so it saw your edit. A build that was running when you saved has a `.started` at or below `save_time` and is never
   taken for the answer; the rebuild for your edit fires a later marker.
3. Read `.ok` and `.errors` of that status.

If `.started` does not pass `save_time` within a few seconds (about three times the usual rebuild), the edit was outside the
watched roots (see the gaps above) or the watcher is down: do not trust an older status; touch `build.zig` or restart the
watcher.

Do not run one-shot `zig build` for the dev profile. Never edit while the watcher is down and trust an old status. The
game's `--gk-listen` live control (`gk-ctl`) works on the relaunched game as before; pass the arguments after the
second `--`.

## Platforms

| Platform | Dev profile | Expected rebuild |
|---|---|---|
| Linux x86_64 | Own backend and linker, incremental | about 0.1 to 0.3 s for a game edit; about 1.6 s for an engine edit |
| Windows, macOS, Linux on another CPU | LLVM Debug, not incremental (`-fno-incremental`: with LLVM, Zig prints "TODO implement saving linker state for lld") | not measured; a full LLVM Debug link per edit |

Zig's own backend measured here, on the consumer fixture and a one-line game edit: ReleaseSafe with LLVM 32 s, Debug with
LLVM 15.8 s, Debug with the own backend 8.7 s one-shot and 0.11 to 0.27 s per edit under `--watch -fincremental`.
The watcher itself, five one-line edits of the example game on that fixture, with the machine at load 22 to 24 on 20 cores:
the status file updated 0.10 s (median) and 0.16 s (worst) after the save, and the new game process started 0.24 s and
0.34 s after it, including the old game's exit. A compile error is reported 0.09 s after the save and the old game keeps
running. An edit of the game's `build.zig` restarts the nested zig, which reconfigures and builds from an empty incremental
state: 25 s on the consumer fixture at that load. The first `zig build dev` of a watcher compiles the dev profile from the
empty incremental state (15 to 60 s; a clean start also recompiles SDL and the text libraries, a few minutes under load).
The dev binary is large (about 400 MB with debug info) and is copied into `.gk-dev/out` on every build.

Marker overhead, same fixture (Linux x86_64, machine at load 11 to 21, 4 comment-only edits of a game, host and core file):
the marker process takes 4.6 ms (median of 50 runs, 6.6 ms at p90: spawn, one read, one write and a rename). A whole build
from the marker's stamp to the watcher's status, including the marker and the re-check of every step that depends on it, took
21 to 26 ms, and the status followed the save by 80 to 93 ms (0.10 s median before the marker existed, at a similar load), so
the marker adds no measurable time over that noise. The 20 ms budget holds with room.
Only Linux x86_64 was measured. On Windows a running exe cannot be replaced, so the watcher starts every build from its own
copy, `.gk-dev/run/NAME-<build>.exe`, deletes the copy when that game exits and clears the folder at startup, so the
install target is never the running image. It ends the game with TerminateProcess (no SIGTERM grace period) and has no
orphan cleanup or parent-death handling. The Windows path is cross-compiled but has not been run.

## Later

- E3 restore: before stopping the old game the watcher will ask it for a World image and start the new binary with
  `--gk-restore IMAGE` (the hook is `Watcher.prepareRestore` and `Restore` in `gk-dev.zig`).
- A compile-error banner in the game's dev overlay: DevTools has no toast or banner facility yet. The status file is the
  data source.
