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
const host = @import("gabkit_host");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const dep = b.dependency("gabkit_host", .{ .target = target });
    const game = host.addGame(b, .{
        .name = "mygame",
        .target = target,
        .root_source_file = b.path("src/main.zig"), // imports `gk_host`
    });
    b.installArtifact(game.release); // the default step builds the release profile
    // Files the running dev game reads beside its binary go under `.bin` and hang on both steps:
    const assets = b.addInstallFileWithDir(b.path("assets/message.txt"), .bin, "message.txt");
    b.getInstallStep().dependOn(&assets.step);
    game.dev_build.dependOn(&assets.step);
    _ = dep;
}
```

`addGame` adds `gk_host` to the game module from each profile's own host dependency (`game.dev_dependency`,
`game.release_dependency` give `module("gk_devtools")` and the like) and registers three steps. Add `.gk-dev/` to the
game's `.gitignore`. Android and iOS builds do not use it: they stay on `addMobileApp` and `addAndroidApk` with their
own `-Doptimize`, which still works for every existing caller.

| Step | Does |
|---|---|
| `zig build release` | Builds and installs the release profile into `zig-out/bin` |
| `zig build dev` | The watcher (below) |
| `zig build dev-build` | The dev profile, installed into `.gk-dev/out`; what the watcher rebuilds. One-shot use is for the watcher's own sake: agents wait on the status file instead |

CI, the reviewer's full suite and every release build stay clean one-shot LLVM builds.

## `zig build dev`

```sh
zig build dev                      # watch, rebuild, relaunch
zig build dev -- --clean           # discard the dev cache first, then the same
zig build dev -- --clean -- ARGS   # arguments after the second `--` go to the game (for example --gk-listen)
```

`zig build dev` builds and execs `gk-dev` (`host/tools/gk-dev.zig`), which runs `zig build dev-build --watch -fincremental
--color off --summary line --prefix .gk-dev/out --cache-dir .gk-dev/cache` in the game's build root. The flags are fixed in
the wrapper, not options of yours. The watcher:

1. Reads the nested build's output. Every rebuild ends with a `Build Summary:` line; the errors printed before it are
   parsed into the status file.
2. Writes `.gk-dev/status.zon` for each build, atomically (a temporary file, then a rename).
3. On a successful build, stops the running game (SIGTERM, then SIGKILL after 1.5 s; Windows kills at once) and starts the
   new binary in the build root with the game arguments. The first success only starts it. On a failed build the old
   game keeps running.
4. Keeps one watcher per build root: a second `zig build dev` there exits with a message. The lock is released when the
   watcher dies, however it dies. It also stops its game and its zig child when it is killed or its parent `zig build`
   goes away (Linux).

The dev profile has its own cache (`.gk-dev/cache`), so a watcher never contends for cache locks with another
`zig build` in the same tree. The first start compiles SDL, FreeType and HarfBuzz for Debug once, which takes a minute.

If `build.zig` itself does not compile, `zig build` exits instead of watching. The watcher then writes a failed status
with the error and retries when `build.zig` or `build.zig.zon` changes (or after 15 s).

### `--clean`

Zig's incremental compilation is young. A wrong incremental build looks like a game bug, so `--clean` restarts from
nothing: it deletes `.gk-dev/cache` and `.gk-dev/out` (a one-shot cold build of the dev profile follows) and then watches
as usual. If a clean build and an incremental one disagree, that is a Zig bug to report, not a game bug. The build number
keeps counting up across clean restarts.

### `.gk-dev/status.zon`

```zig
.{
    .build = 12,
    .ok = false,
    .errors = .{
        .{ .file = "src/game.zig", .line = 41, .column = 13, .message = "use of undeclared identifier 'hp'" },
    },
    .bin = "/home/me/mygame/.gk-dev/out/bin/mygame",
}
```

| Field | Meaning |
|---|---|
| `.build` | Counts every finished build, successful or not. It only goes up, also across watcher restarts |
| `.ok` | The build succeeded and the binary at `.bin` is the one just built |
| `.errors` | One entry per `error:` line, in print order (at most 64). A location-less error has `.file = ""` and zeros. Notes and source excerpts are not included. Paths are as the compiler printed them, relative to the build root for the game's own files |
| `.bin` | The dev binary's absolute path. After a failed build it is the last good binary, if any |

The file is local only. It is deleted when a watcher starts, so a file that exists belongs to a watcher that finished at
least one build.

## The agent rule

Run one watcher per worktree (`zig build dev` in its own terminal or background process) and treat a new `.build` in
`.gk-dev/status.zon` as the compile check: after an edit, wait for the number to increase, then read `.ok` and `.errors`.
Do not run one-shot `zig build` for the dev profile. Never edit while the watcher is down and trust an old status. The
game's `--gk-listen` live control (`gk-ctl`) works on the relaunched game as before; pass the arguments after the
second `--`.

## Platforms

| Platform | Dev profile | Expected rebuild |
|---|---|---|
| Linux x86_64 | Own backend and linker, incremental | about 0.1 to 0.3 s for a game edit; about 1.6 s for an engine edit |
| Windows, macOS, Linux on another CPU | LLVM Debug, incremental | 10 to 16 s until Zig's own backends land there |

Zig's own backend measured here, on the consumer fixture and a one-line game edit: ReleaseSafe with LLVM 32 s, Debug with
LLVM 15.8 s, Debug with the own backend 8.7 s one-shot and 0.11 to 0.27 s per edit under `--watch -fincremental`.
The watcher itself, five one-line edits of the example game on that fixture, with the machine at load 20 on 20 cores:
the status file updated 0.20 s (median) and 0.35 s (worst) after the save, and the new game process started 0.44 s and
0.59 s after it, including the old game's exit. The first `zig build dev` of a watcher compiles the dev profile from the
empty incremental state (30 to 60 s; a clean start also recompiles SDL and the text libraries, a few minutes under load).
The dev binary is large (about 400 MB with debug info) and is copied into `.gk-dev/out` on every build.
Only Linux x86_64 was measured. Windows kills the game without a SIGTERM grace period and does not get the parent-death
cleanup.

## Later

- E3 restore: before stopping the old game the watcher will ask it for a World image and start the new binary with
  `--gk-restore IMAGE` (the hook is `Watcher.prepareRestore` and `Restore` in `gk-dev.zig`).
- A compile-error banner in the game's dev overlay: DevTools has no toast or banner facility yet. The status file is the
  data source.
