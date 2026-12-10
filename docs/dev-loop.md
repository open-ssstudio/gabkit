# Dev loop

Game edits rebuild and relaunch in well under a second instead of half a minute. The build has two fixed profiles and a
watcher, `zig build dev`, that rebuilds on save, relaunches the game and reports every build in a status file. This is
milestone D0; the live restart with World state (E3) builds on it.

## Profiles

A desktop game gets two named profiles from `host.addGame` (`host/build.zig`). They are configuration in `build.zig`,
never a per-command flag: every agent and the reviewer share one build cache, and a flag would rebuild every dependency.

| Profile | Mode | Backend | Dev tools and agent control |
|---|---|---|---|
| **dev** | Debug | Zig's own x86_64 backend and linker on Linux x86_64; LLVM Debug elsewhere | on (`-Dagent-control` is passed as true to the host package; the profiler and the hot reloads follow Debug unless `GameOptions.host` sets them) |
| **release** | ReleaseSafe (`.release_optimize = .fast` for ReleaseFast) | LLVM and LLD, with a SHA-1 build id on Linux | off (the host's defaults for a release mode, except what `GameOptions.host` sets) |

An Android app has the same two profiles (`host.addAndroidApp`, `profile = .dev | .release`). Its native ABIs follow the profile:
the **dev** APK builds `arm64-v8a` only and the **release** APK and AAB build `arm64-v8a` and `x86_64`
(`Options.abis` overrides either; `docs/host.md` "Android APK"). A dev APK does not run on an x86_64 emulator unless the game opts in.

C dependencies (SDL, FreeType, HarfBuzz) still compile through `zig cc` and are cached: only Zig code uses the own backend. The dev profile builds SDL with ReleaseFast and the host's stb image and Vorbis decoders at `-O2`, because Debug C (no optimization) made every restart wait on them: SDL's audio resampler alone took about 280 ms of a game's first tick. This applies to every desktop Debug build of the host (tests, tools, a game's one-shot Debug build), not to Android or iOS: SDL's own asserts drop to release level and its UBSan traps are gone in those builds. The release profile is unchanged.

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
    b.getInstallStep().dependOn(game.release_step); // the default step builds the release profile
    // The baked packs go beside each profile (`assets` and `dev/assets` of the prefix): see "Assets".
    game.installAssets(b, baked); // `baked` is what `addAssets` returned in `createGame`
    // Any other file the running dev game reads beside its binary goes beside each binary: `.bin` for release, `game.dev_bin` for dev.
    const extra = b.addInstallFileWithDir(b.path("assets/message.txt"), game.dev_bin, "message.txt");
    extra.step.dependOn(game.marker); // it reads a file the edits change: see "The build-start marker"
    game.dev_build.dependOn(&extra.step);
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
would collide). Declare options in `build()` before `addGame` and keep them in a file-level `var` the callback reads (a plain
function pointer has no closure); `templates/minimal/build.zig` passes one as a `build_options` module. `addAssets` may be called
in the callback with or without a `.cache_name`: the second profile's call, with the same source, packs, `ui_bake` and baker
(the default baker of either profile's core dependency counts as the same), shares the first one's bake and gets its own
typed-id module over it, importing that profile's core. After the callback `addGame` walks the game
module's import graph and panics if any module imports a `gk_host` that is not that profile's.

`GameOptions.host` sets the host package's build options for both profiles:
`.host = .{ .effekseer = true, .profiler = true }`. Its fields are `effekseer` (default false), and `profiler`,
`check_revision`, `asset_hot_reload` and `ui_hot_reload`, where `null` (the default) keeps the package's default for the
profile (on in dev, off in release). `.profiler = true` keeps the frame profiler in the release binary. `agent_control` (the
live-control server, `--gk-listen`, `gk-ctl`) and `capture` work the same way: the dev profile always has agent control on, and
release has it only with `.agent_control = true`. To keep all three in a release binary:
`.host = .{ .profiler = true, .capture = true, .agent_control = true }`. `.harden = true` is the opposite: a release binary with no
unsaved World names, error names or debug log strings, stripped on install, refused together with the three above
and with `asset_hot_reload` or `ui_hot_reload` (docs/host.md "Hardened builds").
`templates/minimal/build.zig` is a complete working caller: copy it (desktop through `addGame`, Android through `addMobileApp`).
`game.dev_dependency` and `game.release_dependency` give `module("gk_devtools")` and the like. Add `.gk-dev*/` to the game's
`.gitignore`. Android and iOS builds do not use `addGame` (it panics for them): they stay on `addMobileApp` and
`addAndroidApk` with their own `-Doptimize`, which still works for every existing caller.

**Android profiles.** `addAndroidApp` takes the same two profiles and the same `.host` type, as two apps in one `build.zig`
(`.profile = .release`, the default, and `.profile = .dev`), never a command flag. The dev APK keeps the caller's optimize mode and is
debuggable, with agent control, profiler and capture on and a `MainActivity` that starts live control; `AndroidApp.gk_ctl` is
`gk-ctl --adb` for it (docs/host.md "Android dev loop"). There is no watcher on a device: rebuild, reinstall (or distribute) and
relaunch. A release app refuses agent control and capture at configure time.

| Step | Does |
|---|---|
| `zig build release` | Builds and installs the release profile into `zig-out/bin` |
| `zig build dev` | The watcher (below) |
| `zig build dev-build` | The dev profile, installed into `dev/bin` under the install prefix (the watcher uses `.gk-dev/out/dev/bin`), so a one-shot run never replaces the release binary in `bin`. It is what the watcher rebuilds; agents wait on the status file instead of running it |
| `zig build gk-ctl -- <args>` | The convenience form: builds the live-control client from the GabKit dependency (for the build host) and runs it from the build root, where the watcher runs the game, so it finds the game's `artifacts/gk-ctl` discovery file with no flags: `zig build gk-ctl -- wait-ready --timeout 60`, `zig build gk-ctl -- quit`. The game must listen: start it with `zig build dev -- -- --gk-listen` (add `--gk-headless --gk-fixed-step 60` without a display). Relative arguments (`shot out.png`, `push FILE`, `--dir rel`) resolve against the build root, and a game started from another directory writes its discovery file there, which this step does not find (pass `--dir`). `zig build` maps every failure to exit 1 and pays a configure (about 7 s) per call, so it cannot tell a failed step or expect (gk-ctl exit 2) from no game (exit 3) |
| `zig build gk-ctl-bin` | Installs the same client to `zig-out/bin/gk-ctl`. Scripted loops and exit-code checks run that binary from the build root (`zig-out/bin/gk-ctl wait-ready`; exit 2 is a failed step or expect, 3 no game or no reply), not the `gk-ctl` step |
| `zig build check` | A compile-only build of the dev profile, for the fastest error check: a second compile over the dev game's module that nothing asks a binary of, so Zig runs it with `-fno-emit-bin` (verified with `--verbose`): it analyses the whole program and reports every error, generates no code and links nothing. Its C dependencies (SDL and the text libraries) still build, from the same cache as `dev-build`. It has no marker dependency of its own, but the shared dev root module's dependencies do, so the marker step runs too; it is harmless (it prints nothing without the watcher's `GK_DEV_MARK`). `Game.check` is the step. `GameOptions.check_step` renames it (default `"check"`, with `step_prefix` in front); `null` registers no top-level step, for a game with its own broader `check` (a second step of that name panics at configure time). `Game.check` is still the compile-only step, so wire it in: `.check_step = null` in `addGame`, then `my_check.dependOn(game.check)` |
| `zig build gk-prof -- <args>` | The offline profiler ([gkprof.md](formats/gkprof.md)), built from the GabKit dependency for the build host and run from the build root, where the dev game writes its captures: `zig build gk-prof -- summary artifacts/x.gkprof`, `-- export artifacts/x.gkprof --chrome x.json`, `-- diff a.gkprof b.gkprof`. Built only when the step runs, and again on every call, so a loop that profiles many captures installs it once with `gk-prof-bin` |
| `zig build gk-prof-bin` | Installs the same profiler to `zig-out/bin/gk-prof`, like `gk-ctl-bin`: run `zig-out/bin/gk-prof` from the build root with no configure per call |

`GameOptions.step_prefix` (default none) puts a prefix on all eight names (`"tool-"` gives `tool-dev`, `tool-dev-build`,
`tool-check`, `tool-release`, `tool-gk-ctl`, `tool-gk-ctl-bin`, `tool-gk-prof`, `tool-gk-prof-bin`), so a second `addGame` in the same `build.zig` does not collide on step names. A prefixed game's watcher
keeps its state in `.gk-dev-tool` instead of `.gk-dev`.

The stage-3 suite (`suite/`: `test-all`, `cross`) and every release build run one-shot, not under the watcher; `zig build release` is the clean LLVM build.

## `zig build dev`

```sh
zig build dev                      # watch, rebuild, relaunch
zig build dev -- --clean           # discard the dev cache first, then the same
zig build dev -- --no-run          # build and watch, write status.zon, never start the game
zig build dev -- --clean -- ARGS   # arguments after the second `--` go to the game (for example --gk-listen)
```

`zig build dev` runs `gk-dev` (`host/tools/gk-dev.zig`) as a child process and waits for it. `gk-dev` runs `zig build dev-build
--watch -fincremental --color off --summary line --prefix .gk-dev/out --cache-dir .gk-dev/cache` in the game's build root
(`-fno-incremental` on targets without Zig's own backend). The flags are fixed in the wrapper, not options of yours. The
watcher:

1. Reads the nested build's output on one pipe, from one thread. Every rebuild ends with a `Build Summary:` line; the errors
   printed before it are parsed into the status file. The nested zig prints nothing when a build starts, so the start comes
   from the build-start marker, a line the build itself prints on the same pipe (see "The build-start marker").
2. Writes `.gk-dev/status.zon` for each build, atomically (a temporary file, then a rename), after saving the build
   counter to `.gk-dev/build`.
3. On a successful build that changed the game, stops the running game (SIGTERM, then SIGKILL after 1.5 s) and starts the
   new binary in the build root with the game arguments. The game runs from a per-build copy of the installed binary
   (see "The game runs from a copy"), never from the install path. The game's identity is the installed binary's size and XxHash64 of its
   content, plus every other file the builds installed anywhere in the dev install tree (`dev/` of the prefix: `dev/bin` and `dev/assets`, so a changed pack counts): its path, size and
   modification time, and the content of files up to 1 MiB. (Not Wyhash: a Wyhash lane forgets everything before a
   48-byte block whose word equals one of its secrets, and a binary that links Wyhash holds those secrets, so dev builds one
   byte apart hashed the same and 9 of 10 edits did not relaunch. XxHash64 costs the same.) The watcher cannot ask the build
   what it installed, so after every build summary it lists that tree: a file whose change time falls within the build
   (from its marker, or the spawn of the nested zig, to the summary) was installed by it; a file written while no build ran is
   not part of the game, and an installed file rewritten while no build ran stops being one. Dotfiles and the 16-hex-digit
   temporary files a killed install leaves are never counted. An entry that cannot be read is logged and counts as a change.
   An edit of an asset that the dev build installs in the tree (beside the binary, or a baked pack in `dev/assets`) therefore relaunches the game too. The first success only starts it, and a successful build starts the game whenever none is running
   (it exited or crashed), changed or not. On a failed build, or a successful one that left the game as it was, a running game
   keeps running.
   The restart runs on the watcher's main thread, within 10 ms of the build ending plus the compare of the game (about 40 ms), so the next build is published while the
   old game is still stopping. If the status cannot be written the failure is logged and the game is relaunched anyway.
   The whole checkout is watched (see "Watched roots"), so a write anywhere in it starts a build, which is cheap; only a
   changed game relaunches a running one.
4. Keeps one watcher per build root: a second `zig build dev` there exits with a message. The lock is released when the
   watcher dies, however it dies.
5. Polls the change times of `build.zig` and `build.zig.zon` while the nested zig runs (every 200 ms). A change stops the
   nested zig (SIGTERM to its process group, SIGKILL after 3 s) and starts it again, which reconfigures and builds with the new
   file; that build gets its own number. The watcher publishes `.building = true` when it sees the change and stamps the
   restarted build's start just before it spawns the new nested zig, after the old one and its reader are gone. See
   "build.zig edits" for why this is not left to Zig's own reconfigure.
6. Checks every build for a compiler process that died during it, and restarts the nested zig the same way (see "A compiler
   that dies").

The dev profile has its own cache (`.gk-dev/cache`), so a watcher never contends for cache locks with another
`zig build` in the same tree. The first start compiles SDL, FreeType and HarfBuzz for Debug once, which takes a minute.

If `build.zig` itself does not compile, `zig build` exits instead of watching. The watcher then writes a failed status
with the error and waits for `build.zig` or `build.zig.zon` to change before trying again, or 15 s after the nested zig
ended, whichever comes first. A retry that fails with the same message is not reported as a new build; a build that runs
resets that memory.

A nested zig that ends after it watched (it printed a build summary), or that a signal ends, crashed: Zig 0.17.1's build
runner can panic (`attempt to use null value`, `zig build terminated with signal ABRT`) when a compiler process dies under
it. That is handled like a compiler that dies (below): the first crash since a build that ran, an edit or a `build.zig`
change is published as failed with `.building` still on and the nested zig restarts at once; a repeat is published with
`.building = false`, so `wait` answers it, and the restart backs off, 15 s doubling to 2 min. A change of `build.zig` or
`build.zig.zon` restarts it at once. While the nested zig is down nothing watches the sources: an edit made during the
back-off is built when it ends.

### `build.zig` edits

The nested zig never reconfigures by itself. Zig 0.17.1's maker has code for it (`error.MustReconfigure` in
`lib/compiler/Maker.zig`), but measured here it does not fire: two edits of the consumer's `build.zig` under a bare
`zig build dev-build --watch` each ran one build with the old configuration (the build root is a watched directory, so the edit
fires the marker) and no reconfigure followed. A likely reason is that the `zig build` driver configures and hands the maker a
finished configuration, so the maker has no configure inputs to watch; this was not traced further. The watcher's restart
would be needed even if Zig reconfigured:

- The marker prints after the new configuration was read, so a `build.zig` saved during Zig's reconfigure would pair with a
  build that read the old one. The watcher instead stamps the restarted build's start before it spawns the nested zig.
- Zig's reconfigure discards the build runner's steps, and with them its compiler processes (`Maker.deinit` kills them), so
  it would cost the same cold build as the restart: nothing would be saved.

A build that ends after `build.zig` or `build.zig.zon` changed (since the nested zig was spawned) ran with the old file, maybe
started by the very save the agent waits on. Its result is never published: `.building` stays on and the nested zig restarts,
whether the poll or the summary sees the change first.

### A compiler that dies

Zig 0.17.1 reports a compiler process that dies in the middle of a watch-mode update without a word on stderr (SIGSEGV,
SIGKILL, an OOM kill) as a step that succeeded and produced nothing, and the install step then copies whatever the linker left.
This was seen for real: the incremental compiler segfaulted three times, and a relaunched game crashed in `ld-linux` on the half
written binary. On Linux the watcher checks every build before publishing it: if a process of the nested zig's process group
is a zombie when the `Build Summary:` line arrives (the dead compiler stays one until the runner reaps it at its next update,
at least 50 ms of debounce later; every other child of the runner is reaped before the summary is printed), the build is
published as failed (`"compiler process died during the build; restarting"`) with `.building` still on, the game is not
relaunched, and the nested zig is restarted the same way as for a `build.zig` edit. `wait` therefore answers with the
restarted build's result (a cold build). A compiler that dies again before a build ran (or an edit, or a `build.zig` change)
is not restarted at once forever: the repeat is published as failed with `.building = false`, which `wait` answers, and the
restart backs off, 15 s doubling to 2 min. The nested zig keeps watching meanwhile, so an edit starts a build (and resets the
back-off) before then. The runner itself prints `restart required: BrokenPipe` at the next update, when it
finds the compiler dead; the watcher treats that line as a correction everywhere: an ok that is still the published result is
replaced by a failure under a new build number (so a later `wait` does not take it), and a game relaunch that has not started
yet is dropped. The relaunch runs about 10 ms after the summary, so off Linux, where the correction comes only once the next
build begins, a half-written binary can already have been launched. Depending on when the compiler dies,
the runner may instead panic (`attempt to use null value`, seen in two of three live kills); the watcher then handles it as a
crashed nested zig (see above), and the restarted build reports the real result.

Upstream bug, for a report (not filed): in `lib/compiler/Maker/Step.zig`, `zigProcessUpdate` (around lines 619-627) breaks out
of its message loop on `error.EndOfStream` with an empty buffer and returns `.{ .bin = null }`; with no error bundle and no
`result_error_msgs`, `evalZigProcess` does not take its crash path (which needs stderr output) and the step succeeds with no
output. The dead child is waited for only at the next update (`restart required: BrokenPipe`), which needs another file change.
Expected: in watch mode an end of stream before `error_bundle` or `emit_digest` should wait for the child and fail the step
with its termination, as the crash path does.

### Cleanup and orphans

The nested zig and the game each run in their own process group, and `gk-dev` stops groups, so a compile server or a
helper the game forked goes with them. SIGINT, SIGTERM and SIGHUP (and, on Linux, the death of the parent `zig build`)
only set a flag; the main loop sees it within 10 ms (after a game restart or a stop of the nested zig in progress) and shuts down in order: SIGTERM to the game's group (SIGKILL after
3 s, so a game that ignores SIGTERM does not survive), then to the nested zig's group (SIGKILL after 3 s), then the
lock-file records are emptied and `gk-dev` exits. The main loop is the only thread that starts or stops a game, so the shutdown never overlaps a spawn: no child is ever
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

### `--no-run`

`zig build dev -- --no-run` builds and watches as usual and writes `status.zon` and the build counter for every build, but never
starts the game: for an agent that only wants build results (`gk-dev wait`) or that starts the game itself. No game, no copy and no
game record are made, and the image and live restart machinery has nothing to do. It combines with `--clean` and goes before the
second `--`.

### The game runs from a copy

Every game, on every OS, runs from its own copy of the installed binary, `.gk-run-NAME-BUILD` (`.exe` on Windows) in the install
directory (`.gk-dev/out/dev/bin`), never from the install path itself. The copy is made with `copyFile`
(atomic) before the old game is stopped or asked for its image, so the downtime is the stop and the start only. The names differ per
build; a restart that finds the build number reused (`gk-ctl fresh`) copies after the old game, whose copy is gone by then. Only a
filesystem that reflinks (btrfs, XFS, APFS) makes the copy cheap: a clone took about 20 ms for a 560 MB Debug binary here. On ext4 or NTFS it
is a full copy of the whole binary (hundreds of MB), which costs build-to-launch time even though it no longer adds downtime. It is deleted when its game exits, however it exits. The watcher sweeps the leftovers at start (after it killed the games a dead
watcher left: the lock file knows them), so a killed watcher does not leave 400 MB copies behind; a copy is also never counted as an
installed file (it is a dotfile).

Why: the install path is the build's output, rewritten by every build (and on Windows a running exe cannot be replaced at all), and the
incremental linker rewrites its own output in place in the cache. A running game must never share a file with either. Measured here
(btrfs, Linux x86_64): the install step replaces the install path with a new inode each build (`createFileAtomic` and a rename), so the
old game's mapped image stayed intact; the copy removes the question for good, including a filesystem or a Zig change that updates in place.

The copy sits beside the install path, not under `.gk-dev/run`, because the host resolves a game's files from the executable's
directory (`SDL_GetBasePath`): the asset root `../assets` (`dev/assets`) and the files installed beside the binary are the install
directory's, and a binary in another folder would not find them. What compares the running game with the installed one is unchanged:
the identity (`BinId`) hashes the installed binary and the files installed beside it, and the live restart image does not name a binary.
The lock file's `game` record carries the copy's path. `Status.bin` stays the install path.

### Assets

The game opens its baked packs through `host.assets`, whose desktop root is relative to the executable: `Config.asset_root =
"../assets"` finds `main.gkpack` at `assets/main.gkpack` of the release prefix and at `dev/assets/main.gkpack` of the dev one (the dev binary is in
`dev/bin`). `Game.installAssets(b, baked)` installs a bake's `*.gkpack` files (`baked` is what `addAssets` returned; the two profiles
share one bake, so either profile's result will do) into both: `dev/assets`, a dependency of `dev_build` and after the marker (the
packs come from files the edits change), and `assets`, a dependency of `release_step`. Make the default install step depend on
`release_step` for `zig build` to install the release binary and its packs. The folders are not prefixed by `step_prefix`: two games in one build.zig that each call `installAssets` write the same
`assets/` and `dev/assets/` folders, and a pack name both bakes use is overwritten by whichever installs last. Give each game's packs
distinct names (a bake's pack names are not known when the build is configured, so this cannot be checked).
`templates/minimal` is the working example.

### `--clean`

Zig's incremental compilation is young. A wrong incremental build looks like a game bug, so `--clean` restarts from
nothing: it deletes `.gk-dev/cache` and `.gk-dev/out` (a cold build of the dev profile follows) and then watches as
usual. If a clean build and an incremental one disagree, that is a Zig bug to report, not a game bug. The build number
keeps counting up across clean restarts.

### `.gk-dev/status.zon`

Written by the watcher; next to it the watcher keeps `.gk-dev/gk-dev`, a link to its own executable that serves `gk-dev wait` (see
"The agent rule").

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
    .restart = 12,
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
| `.started` | A lower bound, in the same clock, of the start of the build that `.ok` and `.errors` belong to. It changes only together with a result (never while `.building`), to that build's marker, or to the spawn of the nested zig for a build that ran none; a result with no marker at all leaves it as it was |
| `.restart` | The build a running restart-capable game is asked to restart into (0: none yet; see "Live restart with state"). A game launched for an older build writes its World image and exits. Readers that do not know the field ignore it |
| `.building` | A build is in flight: the nested zig was started or its marker was seen, and its summary was not. Then `.build`, `.ok`, `.errors`, `.finished` and `.started` are still those of the previous build (after a watcher start: `.ok = false`, no errors, `.finished = 0`, `.started` = the watcher's start) |

The file is local only. A watcher does not delete it at startup: after a restart it shows `.building = true` until the
first build finishes, so `.started` and `.building` (not the file's existence) say how fresh it is.

### What the game shows

The watcher starts the game with `GK_DEV_STATUS` set to the absolute path of `.gk-dev/status.zon` (the game's other
environment is the watcher's own). A game built with the dev tools (the dev profile) polls that file about four times a second
on the host thread (`host/src/devtools/build_status.zig`: a stat of the file, a read only when it changed, fixed buffers, no
allocation) and fills the toolbar's build slot with `dev.setBuildStatus`:

| Status file | Toolbar slot | Console log (category `build`) |
|---|---|---|
| `.building = true` | `build N running`, N the build in flight (`.build + 1`) | nothing |
| `.ok = true` | `build N ok` | `build N ok` (info) |
| `.ok = false` | `build N failed: file:line: message`, cut to 48 bytes | `build N failed: file:line: message` (error, up to 192 bytes) |

A successful build relaunches the game, so the running game mostly sees `running` and `failed`: a failed build keeps the old
game on screen and now says why, with the first error in the toolbar and the console. A missing file changes nothing; a file the
reader cannot make sense of logs one warning under `build` and
leaves the slot alone until the next good file. A game run outside the watcher has no `GK_DEV_STATUS` and shows `no dev build`.

**The failure banner.** The toolbar can be closed, so a failed build also draws a red bar along the bottom of the window,
over the game and under the dev panel: `BUILD N FAILED - FIX AND SAVE` and the first error as `file:line: message`, wrapped
to three lines (`Dev.buildBanner`, drawn by the `engine.devtools` plugin; `host/src/devtools/banner.zig`). It stays while the
next build runs (`BUILD N FAILED - REBUILDING`) and goes with the next good build, which relaunches the game anyway. It is plain
overlay quads: it takes no input and no hit test, builds its quads again only when the status or the window size changes, and
allocates nothing. It is part of the dev tools, so a build without `-Dagent-control` (release) does not contain it. It uses the
profiler overlay's 3 x 5 bitmap font (letters in one case, digits and the punctuation of compiler errors and file names; a few other characters leave a gap), so it needs the
profiler, which the dev profile has by default. A game on `host.app.Callbacks` and not the engine App does not get it; it still
has the toolbar slot and the console line.

## The build-start marker

`zig build --watch` prints nothing when a rebuild begins (Zig 0.17.1: its progress pipe is not passed through, and `--watch`
excludes the build-server protocol), so the dev profile adds the start itself. `addGame` builds the helper
`tools/gk-dev-mark.zig` and runs it as a step (`game.marker`) that every step on the way to the dev binary depends on, so none
of them reads a source before it ran. The step prints `gk-dev-mark NANOSECONDS` (wall clock) on stderr, which it inherits, so the line
reaches the watcher on the same pipe as the nested zig's errors and `Build Summary:` lines, in the order the builds ran: a
marker belongs to the next summary, and a summary with no marker since the previous one is a build that ran none. There is no marker
file and nothing to poll.

The marker prints only when the environment variable `GK_DEV_MARK` equals the state directory it was built for (`.gk-dev` of its
game); the watcher sets it for the nested zig and nothing else does. A one-shot `zig build dev-build` from another shell, or the
marker of another game of the same `build.zig` (or of another checkout sharing a host step), prints nothing and never moves
`.started`. The step stays `has_side_effects`, so it is never skipped as cached.

**Which steps depend on it.** Zig 0.17.1 adds the edges between a compile step and the steps that generate files of its module
graph (root sources, include and library paths, C sources, linked objects) only while it serializes the build, after `build()`
returned. `addGame` makes them explicit first (`addModuleStepDependencies` in `host/build.zig`, a copy of Zig's
`createModuleDependenciesForStep`), then walks everything that leads to the dev binary and makes each step but the top-level
step depend on the marker: every compile (the game, SDL, FreeType, HarfBuzz, `gk_ui_text_native`, `ui-bake`), `translate-c`, the
`options` and `WriteFile` steps, the `ui-bake` run and the install. `zig build dev-build --summary all` shows it: each of those has a
`run exe gk-dev-mark` beneath it (a repeat is folded into "reused dependencies"). A step both profiles share (a shared
`addAssets` bake, an `options` module made in `build()`) keeps that edge, so `zig build release` also compiles the small Debug
`gk-dev-mark` helper and runs it once; outside the watcher it prints nothing.

A step you add **after** `addGame` returns is not in that walk. If it reads a file that the dev build reads (an asset install, a
generator), call `step.dependOn(game.marker)`; otherwise it can read an edit before the marker stamps, and the agent rule can
pair that edit with an earlier build. Edits to `build.zig` itself are the watcher's job (below).

**Watched roots.** Every directory below these roots, found at configure time:

- the game's build root (where `zig build dev` runs),
- the host package root (`host/`),
- the GabKit core root (the host's parent directory), and
- the module tree (the directory of the root source file) of every module of every compile step leading to the dev binary,
  wherever it lives.

Not watched: `.git`, `.zig-cache`, `zig-cache`, `zig-out`, `zig-pkg`, `node_modules` and `.gk-dev*` (the watcher's own state) at any
depth; `docs` and `artifacts` only directly below a root (no module root is below them; agents write there constantly); and
fetched packages (below the project's `zig-pkg/`, immutable by hash). Plus `build.zig` and `build.zig.zon`: the watcher polls them,
restarts the nested zig, and stamps the new build's start when it spawns it.

Zig 0.17.1 watches a directory non-recursively and has no custom steps, so the marker is a Run step whose inputs are one
directory input per watched directory (an `Options` path-directory input each); any entry added, removed or changed in a
watched directory re-runs it. The checkout is watched as a whole, so a write by anything (a scratch file in `tools/`, a game
saving into the tree) starts a build, which is cheap, but only a changed game relaunches a running game. Keep runtime files
(saves, logs) under `.gk-dev` or outside the roots anyway.

Runtime files never go under `dev/` of the prefix (`game.dev_bin`, `dev/assets`): that tree is the build's install output. Use
`SDL_GetPrefPath` (the release location as well), or `.gk-dev/data` in the build root (the game runs there) for dev-only
files. A file the game writes there while no build runs does not relaunch it, but one written while a build runs is taken
for an installed file, and a later rewrite then relaunches the game once.

**One build per edit.** A rebuild that runs the marker re-makes every step that depends on it: Zig 0.17.1 invalidates all
dependants of a dirty step. Under `-fincremental` a re-made compile is an update of its compiler server, which rewrites its
output even when nothing changed; the game's compile watches the libraries it links (SDL, `gk_ui_text_native`), so each edit
used to start a second build with no marker. `addGame` therefore builds every compile on the way to the dev binary except the
game itself with `incremental = false`: a one-shot compile whose cache hit writes nothing. Each edit now gives one build
(three edits measured, one build each, the summary 0.25 to 0.36 s after the save on the consumer fixture).

**Known gaps** (each leaves `.started` low, so the agent rule waits or times out; none makes it read a build that lacks the edit):

- A directory created after the last configure is not watched until `build.zig` changes: edits of files inside it fire no
  marker (creating it does, in its parent). Reconfigure by editing `build.zig`, or restart the watcher.
- An edit outside the roots, or in an excluded directory, that the build still reads (an `@embedFile` or a build step input
  from another checkout) fires no marker. Zig only lets a module import below its root source file's directory, so source
  files stay inside the module trees; a build step reading a file outside them is the case. If such a build reinstalls a
  file beside the binary, the watcher has no build window for it and stops counting the file as installed: that build and
  later edits of it do not relaunch the game.
- A chmod alone moves a file's change time but starts no build: `wait` on it times out.
- After a nested zig crashed twice in a row (see "`zig build dev`"), it is down for its back-off (up to 2 min): an edit made
  then is built when the back-off ends, so `wait` with a shorter `--timeout` times out.

Other gaps, which do not leave `.started` low:

- A compiler that dies is caught only on Linux (the watcher reads `/proc`); elsewhere a dead compiler's build can be published
  as ok until the next build begins (see "A compiler that dies").
- Zig 0.17.1's incremental compiler can be left in a bad state that a rebuild does not clear: with a 200-million-iteration
  comptime loop it reported bogus errors in `std` that stayed after the source was restored, and its runner panicked. Smaller
  loops (5 to 20 million iterations) behaved. Restart the watcher if errors make no sense.

The marker costs nothing the build was not doing: see "Marker overhead" at the end of the Platforms section for the measurement.

## The agent rule

Run one watcher per worktree (`zig build dev` in its own terminal or background process). After a batch of edits, call

```sh
.gk-dev/gk-dev wait FILE...        # every file you wrote, created or deleted; --timeout SECONDS (default 120)
```

The watcher links itself there. `wait` takes `save_time` = the newest change time (ctime) of the files plus 10 ms (a file that is
gone counts by its directory), polls `.gk-dev/status.zon` until `.started > save_time and .building == false`, and prints
`{"ok":true,"build":13,"errors":[],"started":...,"finished":...,"save_time":...}` (exit 0), the same with `"ok":false` and the
compiler's errors (exit 1), or `{"timeout":true,"build":..,"building":..,"started":..,"save_time":..}` after the timeout (exit 2).
The change time, not the modification time: a file moved into place (`mv`, `cp -p`, `rsync -a`, tar) keeps an old
modification time, but its change time is the move's, and nothing can set a change time backwards. A chmod alone moves the
change time without starting a build, so `wait` on it times out (the safe direction). The file times, not the clock of your next
command, decide `save_time`: a later `date` would be after the build that has your
edit and the rule would never be met. By hand, the same is

```sh
save=$(( $(stat -c %.9Z FILE... | tr -d . | sort -n | tail -1) + 10000000 ))   # ns: the change time, not %.9Y
# then wait for .started > $save and .building = false in .gk-dev/status.zon
```

Why it is sound: `.started` changes only together with a result, to a lower bound of the start of the build that produced it
(the marker of that build, which ran before the build read any source, or, for a restarted nested zig, the instant it was
spawned). A build whose `.started` is above the newest save began after your edit was on disk, so it read it. A build that
was running when you saved has a `.started` at or below it and is never taken for the answer, and a build that ran no marker
keeps the old `.started`. File times come from a coarse kernel clock that can lag the wall clock by up to 10 ms: the margin
covers that.

If `wait` times out (exit 2) the edit was outside the watched roots (see the gaps above), or the watcher is down or busy
with a long build (`"building":true`): do not trust an older status. Look at the watcher output, extend `--timeout`, or restart
the watcher. There is no touch-`build.zig` fallback: editing `build.zig` is itself a build that `wait` answers.

Do not run one-shot `zig build` for the dev profile (it would also pay the full cold build in another cache). Never edit while
the watcher is down and trust an old status. The game's `--gk-listen` live control (`zig build gk-ctl -- <args>`) works on the relaunched game as
before; pass the game's arguments after the second `--`.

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

Marker overhead (Linux x86_64, the consumer fixture, machine at load 5 to 20): the marker is a process that reads one environment
variable and writes one line; the helper took 4.6 ms (median of 50 runs) when it also read and wrote a file. A game edit
reached `.started` 0.05 to 0.14 s after the save (Zig's own change debounce) and `.finished` 0.19 s (a scratch file) to 1.1 s
(the first edit after a restart of the watcher) after the save. Nothing polls: the marker line and the summary arrive on the pipe. A relaunch decision
reads the installed binary once: XxHash64 of the 400 MB Debug binary takes 36 ms (measured ReleaseFast; the watcher is built ReleaseSafe), on
the watcher's main thread, while the next build can already be published.
Only Linux x86_64 was measured. The watcher starts every build from its own copy on every OS (see "The game runs from a copy");
on Windows that is what lets the install replace a running exe. It ends the game with TerminateProcess (no SIGTERM grace period) and has no
orphan cleanup or parent-death handling. The Windows path is cross-compiled but has not been run.

## Measuring GPU time

A GPU that has nothing to do between frames lowers its clock. Under a 60 Hz cap an RTX 3060 idled at 210 MHz of 2100 and every GPU pass in
`gk-ctl gpu` read about 8.5 times too slow (GKIT-99). So while a GPU measurement is on, the host presents uncapped:

- **When.** `gk-ctl profile gpu-sync-on` (also the overlay's GPU sync switch) or
  `gk-ctl profile uncap-on`. Use `uncap-on` alone when you read the pass list of a normal run and want its clock up without the fence
  waits of GPU sync. `uncap-off` and `gpu-sync-off` end it.
- **What changes.** The swapchain switches from vsync to IMMEDIATE, or MAILBOX when the window cannot do that, and the pacing hint of
  `Config.frame_cap_hz` is cleared (`host.power.setUncapped`). On Android the display rate request (`ANativeWindow_setFrameRate`) is cleared too. Android's Vulkan offers MAILBOX and not
  IMMEDIATE, so a phone measures with MAILBOX: the GPU renders back to back and the compositor shows the newest frame. On the test phone (Redmi, Mali-G57, 0.2.2 stage 6) the light `fx2d-live` scene went from a frame every 16.7 ms and a `busy` of 0.36 under vsync to a frame every 5.5 ms and a `busy` of 0.99 with MAILBOX; another OEM compositor may still pace MAILBOX. The game's own mode returns when the measurement ends, and a switch that fails is tried again once a second. With no measurement on,
  nothing differs. `gk-ctl profile` reports `uncap` and `present_mode`. Immediate present can tear, so look at pictures with the
  measurement off.
- **Off switch.** `Config.uncap_when_measuring = false` keeps the game's present mode.
- **A game's own present mode.** SDL cannot be asked which mode or composition is set, so a game that calls
  `SDL_SetGPUSwapchainParameters` itself tells `host.gpu.gpu_clock.noteGamePresent(mode, composition)` after each change. The host restores
  that mode, keeps that composition, and does not switch a game that already presents uncapped. A game that does not tell is assumed to use
  vsync and SDR.
- **Where.** Profiler builds on Linux, Windows and Android (Debug by default). A release build without `-Dprofiler=true` compiles it out, and
  iOS and macOS keep their present mode. If the phone offers neither IMMEDIATE nor MAILBOX, the mode stays vsync and `present.mode` says so.

`gk-ctl gpu` (`get gpu`) says how it went. `gpu_timing.interval_ms` is the frame-to-frame time and `gpu_timing.busy` is the GPU's frame
span over it: a `busy` well under 0.5 means the GPU sat idle and may have downclocked. Two members are new:

```text
"present":{"mode":"immediate","uncapped":true,"uncap_enabled":true,"measuring":true,"active":true},
"clock":{"source":"nvml","state":"ok","mhz":1950,"max_mhz":2100,"lowest_mhz":210,"age_ms":420,"samples":14}
```

`measuring` is the profiler's request and `active` says the host has switched for it (`active` is true after a switch to the same mode too, so read `mode`).
On a phone `mode` is `mailbox` and `interval_ms` is the real frame time: a compositor that still paces MAILBOX (some OEMs may) shows as an interval near 16.7 ms, and `busy` stays low.
`clock` is the NVIDIA graphics clock from NVML (`libnvidia-ml.so.1`, `nvml.dll`), loaded with `dlopen` on a thread, started with the first measurement or the first `get gpu`, that reads it once
a second (it needs no root, and the frame never waits for it). It reads the first NVIDIA device. With another GPU, no NVIDIA driver
or no library, `source` is `none`, `state` says why (`library_missing`, `no_device`, ...) and `mhz` is null; nothing else changes. The clock
is a once-a-second sample, so read it after a few seconds of measuring. `lowest_mhz` is the lowest value since the measurement began: a
number far under `max_mhz` there, with `busy` low, is the downclock this section is about.

**On a phone** `clock` reads the GPU's devfreq node (`/sys/class/devfreq/<name>/cur_freq`, with `max_freq`, in Hz, shown in MHz) with `source` `devfreq`. The node is the one named `*.mali`, `*.gpu` or `*kgsl-3d0` (bus bandwidth nodes such as `qcom,gpubw` are skipped, as is any reading under 1 MHz), with `/sys/class/misc/mali0/device` as a fallback. Most
phones' SELinux policy hides it from an app, and then `source` is `none` and `state` is `no_device` (no readable GPU node) or `read_failed`: the clock is unavailable
from the app, and the number to trust is `busy`, which reached 0.99 while uncapped on the test phone (its devfreq node is hidden: `no_device`). The same nodes can be read from the shell without root on some phones
(`adb shell cat /sys/class/devfreq/*/cur_freq`). Uncapped rendering heats a phone fast, so keep rows short (about 240 frames) and log the thermal headroom between rows: `host.power` refreshes it only every 10 s, so it cannot follow a short row. A phone that
still throttles under uncap can be steadied with `adb shell cmd power set-fixed-performance-mode-enabled true` (API 30, no root; it fixes the CPU and GPU clocks at a
sustainable point, not the peak), and `false` to end it.

Nsight Graphics and NVIDIA's SetStablePowerState lock the clock to base, which needs the vendor tool or root. This host keeps the clock up
by never letting the GPU idle, and shows the clock so a reader sees whether it worked.

## Live shaders

A dev build reloads edited shaders without a restart: a game's materials and post effects and GabKit's own post, 3D and UI
shaders. The compile runs `scripts/shaders.sh` on a worker thread, a failure keeps the old shader drawing and shows in the
console and in `gk-ctl get shaders`. Releases and the mobile hosts compile it out. Details: [host.md](host.md) "Live shaders".

## Live restart with state

An engine game (`host.engine`, docs/engine.md) built with agent control on a desktop OS keeps its World across a rebuild:
the new binary starts at the same tick with the old World, migrated to the new World type. Games on `host.app.Callbacks`
alone, release builds and devices keep the plain relaunch.

The handshake, all in the build root's `.gk-dev` (game name `NAME` = the dev binary's file name without its extension):

1. The watcher starts the game with `GK_DEV_IMAGE` (the absolute path of `.gk-dev/restart/NAME.gkimg`) and `GK_DEV_BUILD`
   (the build it is launched for) next to `GK_DEV_STATUS`. It deletes `.gk-dev/restart/NAME.live` before each launch.
2. Once its `start` (or restore) and the plugins' `ready` hooks ran, the game announces itself: it writes `build N` to
   `.gk-dev/restart/NAME.live`, N its `GK_DEV_BUILD`. A failed write is retried about once a second (logged once). A
   game that never writes it is restarted the old way.
3. At every frame boundary (also while minimized) the game stats the status file every 50 ms and, when it changed, reads its
   last 160 bytes for `.restart`; nothing is allocated. That is faster than the toolbar's 4 Hz poll so the restart fits its
   budget. A read that fails is retried at the next poll.
4. When a successful build changed the binary and the running game announced the build it was launched for, the watcher
   writes `.restart = BUILD` to the status and waits up to 2 s for the game to exit.
5. The game sees `.restart` above its own build, writes its image to `NAME.gkimg` (a temporary file, then a rename),
   then `restarted BUILD` to `NAME.live` (BUILD the `.restart` it saw), and stops cleanly (game `quit`, plugin `deinit`, SDL
   shutdown) with exit code 76.
6. The image counts from the `restarted BUILD` line (or exit 76): the watcher then gives the game 1.5 s more to exit before
   stopping it the usual way, and starts the new binary with `--gk-restore .gk-dev/restart/NAME.gkimg` (an absolute path)
   either way. So the 2 s cover writing the image, not the shutdown. A game that dies after the rename but before the
   line still counts when the image at the path is a new file (its inode, size or time changed since the request). If
   the game ends without an image, or has not written it after 2 s, it is stopped and the new build starts fresh.

A build that lands while a restored game is starting, before it announced, does not lose the World: that game has not
ticked, so its image is still current, and the watcher stops it and starts the newer build on the same image (the log says
"has not announced yet"). Past 2 s from its launch it may have ticked with an announce that failed; the watcher still
restores the same image and logs that it may be a few ticks stale, since a small rewind beats a fresh World.

The image is a World image (docs/formats/world-image.md, unchanged): the World plus the `gk.app` state (tick count and seed)
and one more state entry, `gk.live`: version u32 (1), has-window u8, the window's x, y, width and height (i32, window
coordinates), and the game's name (u32 length, bytes: `Config.app_name`, else `Config.title`). Unknown state entries are
ignored by restores, so the format does not change. Audio is not kept (GKIT-D70), nor GPU caches.

`--gk-restore IMAGE` exists only in builds with agent control; a release build rejects it like any unknown `--gk-*` flag
(exit 2). The host reads the image before it creates the window, so a restored window opens hidden, is moved and sized to
the old rectangle (Wayland ignores the position) and is then shown. The engine then runs the plugins' `start` hooks, the
game's `start` on a fresh World (containers sized, agent queries, tunables and UI registered, as on any launch), restores
the image over that World with migration, and runs the `ready` hooks (GKIT-D82). The restore overwrites the World data
`start` wrote; the tick count, the seed and the World's `Rng`s are the image's, so the first tick is the one after the last
tick of the old build. The image overwrites only what it holds (`lacking = .take`, docs/world.md): a field new in this
build keeps the value `start` gave it (an `Rng` from `ctx.rng`, a sized container), a container the old build never
started is the one `start` made, and raising a capacity in `start` takes effect on restart. An id or pointer that `start`
took into a container the image holds is not valid after the restore: set those in `ready`. A plugin's `start` sees the World before the restore, its `ready` the restored one.
Restoring uses `on_field_error = .default` (GKIT-D68, docs/world.md): a field that cannot migrate takes its default and is
listed in the report. Every reset, added, dropped, renamed and converted field is printed to the log (`live restore: PATH reset
to its default`, and so on) and to the dev console (category `engine`, resets as warnings), and the overlay shows the reset
fields for 10 s. An image that cannot be used (bad header or sections, another image version, no `gk.app`, a damaged `gk.live`,
another game's name, or a restore that fails anyway) leaves the fresh World the game's `start` made, at the launch seed
(a restore is all or nothing, so nothing from the image stays), and logs why.

The image stays where it is after a successful restore. If the restored game crashes, the next successful build (or any
build that starts the game again) restores the same image, so the crash repeats with the same state. A game that quits by
itself (exit 0) clears that: the next start is fresh. A fresh World on request: F5 in the game while the watcher runs it, or
`gk-ctl fresh`; the game deletes the image and exits with code 75 and the watcher starts it again at once without one.
The game does not see that F5.
Outside the watcher `gk-ctl fresh` replies with an error. gk-ctl finds the restarted game through its new discovery file
like any relaunch (the old game removed its own when it stopped).

A tick failure that live control holds (docs/engine.md "Errors") is a common reason to rebuild. A restart while a tick
failure is held rebuilds the World from before that tick from the rewind history (below), so the fixed build runs the
failed tick again from clean state (GKIT-D69):
- Live, the newest image replayed through the log to its end (a live tick that fails writes no record).
- In history (the tick failed while replaying the carried log), the World at the cursor: its image replayed to the
  cursor. The restart stays in history and carries the log from the cursor, the failed tick included, so `replay-to
  head` on the fixed build runs it again.

With history off the image is the current World, partial effects included, and the log warns. A held failure in
another hook writes the current World.

`zig build test-live-restart` (host, Linux) runs the watcher with a fake `zig build --watch` that installs version 1 and then
version 2 of `host/tests/live/game.zig` (a field added, one removed, a `u32` turned into an enum its value does not fit, a
field added to 100 units, a list version 1 never starts and version 2's `start` sizes) and checks the restored state,
the tick, the report, a plugin's `ready`, gk-ctl, two builds landing back to back (the second before the restored game
announces), `fresh`, and a held tick failure followed by a fixed build that runs that tick again. It also rewinds before
each restart: version 1 into version 2 (a type changed, so the replay says the hash check is skipped) and build 2 into
build 4 (the same type, other behaviour, so the replay reports where the run first differs). `zig build
live-restart-bench` does the same with 10,000 units on a ReleaseFast host with live control and prints the time from the
build's end (`.finished`) to the first restored frame.

### Where a restart's time goes

Measured on this machine (Linux x86_64, RTX 3060, Debug dev profile, a restored restart of resss04, GKIT-81; `start` is the new
game's process start to its `live` announce). The watcher edit-to-announce time is the whole restart: build, old game stop, new
game start.

| Phase | Time | Owner |
|---|---:|---|
| Rebuild after a game edit (incremental) | 0.3 to 0.45 s | build |
| Old game stops (image write, `quit`, Vulkan device teardown) | 0.23 s | engine |
| Process start, then SDL video init | 0.06 to 0.09 s, then 0.07 to 0.09 s | driver |
| Vulkan probe and device creation | 0.30 s (0.09 and 0.21) | driver |
| Pack read and verify, textures, meshes, VAT | 0.12 s | engine |
| Effekseer pipelines, post passes, particles | 0.11 s | engine |
| The game's map generation and World setup (Debug game code) | 1.0 s | game |
| World image restore, rewind history start | 0.03 s, 0.04 s | engine |
| Audio clips decode (first tick, SDL resampler) | 0.38 s before, 0.10 s after | engine |
| `start` total | 4.5 s before, 2.0 s after | |
| Edit to new game announced | 7.4 s before (6.5 to 11.6), 3.2 s after (3.05 to 3.5) | |

Two things made the "before" column. A dev binary linked by Zig's own linker with `-fincremental` has a null C `environ`: the
linker emits a copy relocation (`R_X86_64_COPY`) for it whose dynamic symbol is undefined, so the executable reads a null
pointer while libc fills its own object (glibc's `getenv` is correct; a one-shot build links `environ` through the GOT and is
fine, and a PIE dev executable still has the copy relocation). `SDL_GetPrefPath` then failed: no crash reports and no GabKit
pipeline cache, and the GPU driver could not find its own shader disk cache either, so every restart compiled every pipeline
again (2.5 s, in `prepareLights` and `preparePasses`). The first call of the host now repairs it (`host/src/environ_fix.zig`, a
snapshot taken at startup). The linker bug is to report upstream (text in `artifacts/zig-issue-environ.md` of the GKIT-81
worktree). The second cause was SDL built as Debug C, which made the audio resampler slow; the dev profile builds SDL with
ReleaseFast.

What is left is mostly not the engine's. The game's own Debug code is half of `start`; a game that wants a faster restart can
make its map and World setup cheaper, or skip them when a restore follows (GKIT-79 would give that to games that adopt its
hook, about 0.5 s of the 1.0 s). A cold page cache for the binary and pack changed nothing measurable, and neither did an empty
GabKit pipeline cache file (the driver's own cache answers).

## Effect gallery

An effect is judged by looking at it, again and again, at one moment of its life. The engine's `gallery` plugin is a preview
program inside the game: one looping scene at a time, a clock you can pause, scrub and step, and a still of every scene.
It is the Unity VFX Graph preview window, Godot's "run this scene" and a Storybook story for effects, and it is in a dev
build only (`-Dagent-control`, like the dev tools). In any other build `engine.gallery` is `add` and nothing else, so a game
needs no guard and ships nothing. Code: `host/src/engine/gallery.zig`; example: `host/tools/gallery-demo.zig`.

The game owns the scenes. A scene is a name and up to three functions, and it keeps any state of its own in `userdata`: the plugin
never writes the World, so the rewind history and `history verify` see the same World with or without a gallery.

```zig
pub fn plugins(app: *engine.App) !void {
    try app.add(engine.defaults);
    try app.add(engine.gallery);
}

pub fn start(world: *World, ctx: *engine.Ctx) !void {
    const g = ctx.get(engine.gallery).?;
    try g.add(.{ .name = "sparks", .length = 1.6, .still = 0.35, .userdata = &sparks, .draw = drawSparks });
    try g.add(.{ .name = "embers", .still = 2, .userdata = &embers, .draw = drawFx });   // no length: it loops with no seam
}

fn drawSparks(userdata: ?*anyopaque, f: *engine.Frame, t: f64) !void {
    f.clear = bg;
    const n = particles.stateless.emit(&effect, .{ .seed = 1, .at = centre }, t, &instances);
    ...                                                  // then push the shapes with f.world(.{ .shape = shape })
}
```

| Scene field | Meaning |
|---|---|
| `name` | What `gallery scene NAME` takes, and the file name of its still. Unique, no `/`, `\` or `..` |
| `length` | Seconds in one loop; the clock wraps at it. Zero wraps at 600 s, which suits a looping effect |
| `still` | The time of the scene's still (`gallery shots`, the shot gate). Less than `length` when there is one |
| `draw(userdata, f, t)` | Draws the scene at clock time `t` into the frame. Read the World with `f.readWorld`. Null: the game's own `draw` draws it |
| `init(userdata)` | Resets `userdata`. Runs when the scene starts (and again when a scene with a `tick` goes back to time 0) |
| `tick(userdata, t)` | For a scene that keeps state: advances `userdata` by one fixed step of 1/60 s; `t` is the time at the start of the step |

A name is at most 128 bytes. `add` refuses a bad name, a duplicate, a `still` that is not inside the `length`, and more than 64 scenes.
A scene whose `init`, `tick` or `draw` returns an error is logged once and draws nothing until it is started again; the text line
says `failed`, and a shots run counts it as failed and goes on.

**A still at `t` is exact.** `particles.stateless.emit` ([particles.md](particles.md#stateless-mode)) and the beams and bolts
(`gpu.Beam`, `gpu.Bolt` with `.time = t`, [host.md](host.md)) are pure functions of time, so a `draw` that passes them `t`
shows the same pixels however the clock got there: playing, scrubbing, stepping or jumping. A scene that keeps state gives a `tick`:
the plugin then builds the state for any time from `init` and fixed steps, going back to `init` when the time goes back, so
its stills are exact too. The cost is the steps replayed (36,000 for a jump to 600 s of a scene with no length), so keep a
stateful scene short or give it a `length`. A frame runs at most 2000 steps: a longer jump finishes over the next frames, the text line
says `catching up`, the query `gallery.idle` is false and `gallery.shot` is refused until it is done. A held Down or `,` key does
not repeat in a stateful scene, because each step back restarts it from `init`.

**Keys in the window.** Left and Right change the scene, Space pauses, `,` and `.` step one frame back and forward (they
pause), Down and Up scrub a quarter second, Home restarts the scene, H hides the line of text (scene, number, time, paused)
in the corner. The keys are handled before the game's `event`, so a game that wants them for itself can see them too. They do
nothing while a text field has the keyboard (`SDL_TextInputActive`).
`--gallery-scene NAME`, `--gallery-time T` and `--gallery-paused` start the program on a scene, as "run the current scene".

**`gk-ctl gallery`.** Each is the call of a `gallery.*` action ([agent-control.md](formats/agent-control.md)); a change lands at
the next frame.

| Command | Action | What it does |
|---|---|---|
| `gallery list` | `gallery.list` | The scenes (name, length, still), the scene on screen, its time and whether it is paused |
| `gallery scene NAME` / `next` / `prev` | `gallery.scene` | Shows a scene from time 0 |
| `gallery time T` | `gallery.time` | Sets the clock (wrapped into the length) |
| `gallery step [N]` | `gallery.step` | Pauses and moves N frames of 1/60 s, negative goes back (default 1) |
| `gallery pause` / `resume` | `gallery.pause`, `gallery.resume` | Stops and runs the clock. They are the gallery's, not the game's `pause` |
| `gallery show NAME [T]` | `gallery.show` | A still setup: the scene at T (default its `still`), paused, with no HUD |
| `gallery shot [PATH]` | `gallery.shot` | A PNG of the next frame without the HUD, default `gallery/SCENE.png` under `--gk-out` |
| `gallery shots [DIR]` | `gallery.shots` | Every scene at its `still` time into `DIR/SCENE.png` (default `gallery`), see below |

`get gallery` answers the scene, time, whether it is paused, the scene count and the state of a shots run
([agent-control.md](formats/agent-control.md#gallery-actions)).

**`gallery shots`** runs over the next frames: for each scene it shows the still time, takes the shot, shows another
time, comes back to the still time and takes a second shot. It then compares the two files byte for byte, logs one line per
scene (`gallery: sparks: identical at t=0.350`), deletes the second file when they match and keeps it as `SCENE.again.png` when
they do not. A scene that does not come back to the same pixels is not a function of its clock: that is the bug to fix. The
gallery goes back to the scene, time and pause it had. `gk-ctl gallery shots` sends a script that starts the run, waits for the
query `gallery.idle` and expects `gallery.shots_ok`, so its exit code is 2 when a scene differs, fails or does not finish in 20000
frames. The run moves one step per frame and waits for the scene to catch up and for each shot to be written before it moves on, so a
still is always of the frame it asked for. The same query pair works in a script of your own. A shot or `DIR` is relative with no `..`
and lands under `--gk-out`. Shots allocate (like every shot); the clock, the keys and the draws do not.

`gk-ctl` needs a game started with `--gk-listen` (or under `zig build dev`). Run the example:

```bash
cd host
zig build gk-ctl                                         # once: zig-out/bin/gk-ctl
zig build gallery-demo                                   # a window; Left and Right change the scene
zig build gallery-demo -- --gk-listen --gk-out artifacts/gallery &    # then, from another shell:
zig-out/bin/gk-ctl --dir artifacts/gallery gallery shots
```

The stills feed the shot gate ([shot-gate.md](shot-gate.md#gallery-stills)). A scene is not saved by a live restart: after one
the gallery starts on the first scene again (use `--gallery-scene`, or `gallery scene NAME`).

## Rewind

A dev build of an engine game keeps a rewind history: a ring of World images and a log of everything that changed the
World between them. Any tick in the window can be put back, looked at, stepped through, and replayed forward, in the
same build or after a live restart into changed code. Release builds, Android and iOS compile it out (the Loop holds no
history field at all).

**When it is on.** Under the `zig build dev` watcher, or with `--gk-listen`, unless a script drives the run.
`--gk-history SECONDS` sets the depth for one run and wins over both (0 turns it off), so a headless or scripted run can
have one. A repro file opened with `--gk-restore` turns it on. The defaults are build-profile options of the dev
profile: `HostOptions.history_seconds` (30) and `history_mb` (256), passed by `addGame` as the host's
`-Dhistory-seconds` and `-Dhistory-mb`; `Config.history` overrides them per game (`.seconds`, `.max_bytes`,
`.log_bytes` (16 MiB)) and `Config.history = null` turns history off for the game.

**What it holds.**
- One image a second (every `hz` ticks): a raw copy of the World (`gk_world.memory.copy`) into a slot allocated when
  history starts. The ring has `seconds + 1` slots, fewer when `max_bytes` cannot hold them, at least 2.
- Each image's run seed, taken with it, and its World hash, computed only on first need (a replay check, `verify`,
  `history --hashes`, a restart in history) and kept until the slot is reused. The capture never hashes.
- A fixed log ring (`log_bytes`, clamped to 4 KiB .. 4 GiB), records of 1 to 11 bytes for the usual frame: each `tick`;
  each frame's `alpha` and `frame_dt` (the `frame` hooks are replayed, so a game whose `frame` writes the World replays
  exactly); each event the game took; each World edit from `gk-ctl world set|spawn|despawn` or the World panel; and a
  `cut` where the World changed in a way the log cannot replay, with an image of the World after it. Cuts are a
  snapshot load, resume after a held failure, an event over 4 KiB of text, a game command from the dev tools that
  changed the World's hash, a failing one included (a command that wrote nothing is not one; a console `set` inside
  it is a logged edit, and only what the command writes besides is a cut), or a tunable whose value lives in the World
  (settings outside the World, such as audio or render ones, are not). A tunable registered by hand inside a World
  container's storage is caught by the World's hash when it applies; the ones the engine registers are plain World
  fields.
- A snapshot load to an earlier tick than the newest image starts the window at the load: the older images were
  another timeline, so they are dropped and the cut image is the oldest.
- When the log is full the oldest images go first, and the window starts at the oldest image left.
- Nothing is allocated per tick or per frame once history started (GKIT-D101); an image slot is reallocated only when a
  runtime container's capacity changed.

**Rewind.** `gk-ctl rewind T` (T a tick, or `-N` ticks back), the console's `rewind T`, or the toolbar's **Back** (one
tick; Shift: back to the previous image). The newest image at or before T is copied into the live World
(`memory.copyWhole`: all or nothing), the log is replayed to T, and the game waits paused **in history**. The status line
says `hist 30 s | 3410 / 3600 | IN HISTORY` (the window, the cursor tick, the head). A held hook failure is cleared: it
lies in the future the rewind left.

**In history.**
- `gk-ctl step N` and the toolbar's step replay the next ticks from the log, with their frames and events.
- `gk-ctl replay-to T|head` (console `replay [T]`) replays forward, paused. The toolbar's **Live** replays to the head;
  in the same build it jumps straight to the newest image.
- Only `draw` runs while paused in history; no input reaches the game (`gk-ctl tap`, `run FLOW.zon` and the other input
  steps reply `wrong_state`). Lifecycle events reach the plugins only, unlogged: the game's `event` could write the past.
  The latest `resized` and the latest `background`/`foreground` are kept and delivered to the game, and logged, once
  the run is live again, so its window metrics and foreground state are current after a branch.
- **Play branches.** Unpausing (the toolbar, `gk-ctl resume`), a tick from a headless caller, or a World edit that
  applied (`gk-ctl world set|spawn|despawn`, the World panel; a refused edit changes nothing) drops the future after the
  cursor and runs live from there. `resume` replies `branched_at`.
- **Other dev-tools writes are undone or held, never a branch.** A game command that changes the World is put back:
  the World returns to the cursor's (its image replayed to the cursor) and the log says so. A World tunable (the
  overrides file loading after a restart, a settings edit) stays pending and applies once Play branches. The future is
  kept, so a restart's carried log is never dropped by a dev-tools write.
- Replay runs muted (the dev gains of the master and every bus at 0) and, when it ends, stops the voices it started
  (`Mixer.stopFrom`); the game's music and loops from before it play on. A rewind stops every voice, since they belong
  to the future it left.
- Replay past the newest image takes images as the live run would (one each `hz` ticks, into the existing slots), so
  after replaying a carried log the next rewind starts near its target.

**Replay after a live restart (changed code).** A restart while the game is in history carries the World at the cursor
(the restart image, as always), the log from the cursor to the head, and the World hash of each ring image after the
cursor (8 bytes each). The past before the cursor is gone. The new build starts paused in history at the cursor; `gk-ctl
replay-to head` runs the old inputs through the new code. The main flow: rewind to before the bug, fix the code, save,
replay. The cut images after the cursor travel with it, so replay crosses the cuts in the carried log (each dev-tools
command that wrote the World is one). When the restore's migration report is empty, replay compares the World hash at each carried image tick and
reports the first interval that differs (`"diverged":{"from":90,"to":145,"by":"hash"}`), then goes on; `--stop-on-diverge`
stops there. Later differences follow from the first, so a pass reports one (`history` shows `carried.diverged`); a rewind
starts a new pass. With a type change the check is skipped and the reply says why (`check_skipped`), as it does for a
repro file from another build (it carries images, not hashes). A logged World edit that no longer applies stops replay
(`stopped`: "a logged edit did not apply"). A restart that is not in history carries nothing more than before.

**Divergence in the same build** is a bug: the game reads state outside the World (a global, the wall clock, a platform
random), or `frame` does something replay cannot repeat. `gk-ctl replay-to T --check` compares the World with each image
it passes and stops at the first difference, puts the recorded image back, and names up to 32 field paths
(`gk_world.diff`). `gk-ctl history verify [FROM TO]` replays every image interval of the window and compares the result
with the next image, then puts the live World, clock, seed and cursor back (also when it fails midway): run it once per
game. `gk-ctl history diff T` lists the paths that
differ between the image at T and the World now.

**Repro files.** `gk-ctl history save NAME` writes `<out>/world/NAME.gkimg`: a World image of the oldest ring image whose
`gk.history` state holds every image and the whole log (docs/formats/history.md), with no size budget. `game --gk-restore
FILE` opens it paused in history at the oldest image; `replay-to head` runs the recorded run, on this build or a fixed one.

A play-test mark (F8, console `mark NOTE`, `gk-ctl mark NOTE`) saves the same repro file as `state.gkimg` in
`<out>/playtest/<time>-<note>/`, beside a screenshot, the note and the changed tunables (docs/devtools.md "Play-test mark").

**Bookmarks** open a repro file in the running game instead of at start: the toolbar's Bookmarks window, the console's
`bookmark jump NAME` and `gk-ctl bookmark jump NAME` restore its World, tick and seed, start the history again from it, and
land at the saved moment: paused in history when it was saved in history, live and paused (the `restored` hook has run) when it was
saved live. A file whose World layout differs from the running game's is refused before
anything changes; a restart with `--gk-restore FILE` migrates it instead (docs/devtools.md "Bookmarks").

**Plugin state.** There is no `rewound` hook: state a plugin or the game derives from the World (an index of units, UI
motions, particles) is not rewound and may be stale after a rewind until the plugin rebuilds it. The built-in audio
plugin stops its voices on a rewind and after a replay (above). The built-in plugins hold no World-derived state that
breaks. A failure to set up history (its agent actions, the toolbar) is logged and the game runs on.

**Costs** (`zig build history-bench`, ReleaseFast host with live control, instruction counts pinned to one core):

| Entities | Image | Capture per tick | Frame record | Rewind (image + 59 ticks) |
|---:|---:|---:|---:|---:|
| 1k | 31 KiB | 125 instructions (5.6%), 0.1 to 0.2 us | 202 instructions | 227k instructions, 0.1 ms |
| 10k | 313 KiB | 502 instructions (2.4%), about 1.5 us | 202 instructions | 1.29M instructions, 0.2 ms |

The capture per tick is the tick record plus one image copy a second, spread over its 60 ticks. The image copy is a
`memcpy`, which counts as few instructions: compare its wall time.

A restart in history writes the carried log and the hash of each image after the cursor that no replay check has
hashed yet, so its cost grows with how far back the cursor is; the new build then reads the carry. Replay back to the
head is not part of it. At 10k entities, no hash cached (`history-bench`, and `history-bench-debug` for the Debug dev
profile):

| Cursor | Write, ReleaseFast | Read, ReleaseFast | Write, Debug | Read, Debug |
|---:|---:|---:|---:|---:|
| 5 s back (5 hashes) | 5.3M instructions, 0.33 ms | 0.76M instructions, 0.34 ms | 57M instructions, 5.3 ms | 9.6M instructions, 11 ms |
| 25 s back (25 hashes) | 21.6M instructions, 1.0 ms | 0.76M instructions, 0.31 ms | 243M instructions, 22 ms | 9.6M instructions, 11 ms |

A Debug image hash at 10k is about 0.9 ms. `live-restart-bench` (10k entities, ReleaseFast) stays at about 150 ms from
the build's end to the first restored frame.

Each cut image after the cursor adds a World image to the carry: at 10k entities about 195 KiB, 1.2M instructions
(0.15 ms) to write and 0.7M (0.1 ms) to read in ReleaseFast, 10.5M instructions (about 1 ms) to write and 9.3M to read
in Debug.

## Later

- A compile-error banner in the game's dev overlay: DevTools has no toast or banner facility yet. The status file is the
  data source.
