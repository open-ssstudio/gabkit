//! `gk-dev`: the watcher behind `zig build dev` (docs/dev-loop.md). It runs `zig build STEP --watch -fincremental` for the dev
//! profile, parses every rebuild's result, writes `.gk-dev/status.zon` atomically and keeps the game running: after each
//! successful build that changed the game binary it stops the old game and starts the new binary; after a failed build the old
//! game keeps running. A build whose compiler process died silently is reported as failed and the nested zig restarts (Linux).
//! A game that announced it can restart with state (E3, `.gk-dev/restart/NAME.live`) is asked to write its World image and exit
//! instead, and the new binary starts with `--gk-restore IMAGE` (docs/dev-loop.md "Live restart with state").
//!
//! usage: gk-dev ZIG ROOT STEP BIN [--state NAME] [--no-incremental] [--clean] [--no-run] [-- GAME_ARGS...]
//!   BIN is the dev binary's path under the install prefix. `--clean` discards the dev cache first. `--no-run` builds and writes
//!   the status but never launches the game. The game always runs from a per-build copy of BIN (`runCopy`), never from BIN itself.
//!        gk-dev wait [--status FILE] [--timeout SECONDS] FILE...
//!   The agent's compile check: waits for the first build that began after the last save of the FILEs and prints its result as
//!   JSON (docs/dev-loop.md "The agent rule"). The watcher links itself to `.gk-dev/gk-dev`, which finds `status.zon` beside itself.
const std = @import("std");
const builtin = @import("builtin");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const posix = std.posix;
const windows = builtin.os.tag == .windows;

const usage = "usage: gk-dev ZIG ROOT STEP BIN [--state NAME] [--no-incremental] [--clean] [--no-run] [-- GAME_ARGS...]\n" ++
    "       gk-dev wait [--status FILE] [--timeout SECONDS] FILE...\n";
const max_errors = 64;
const max_message = 1024;
/// A running game that ignores SIGTERM is killed after this long when a rebuild replaces it.
const stop_grace_ms = 1500;
/// The same on an orderly shutdown of the watcher, for the game and for the nested zig.
const shutdown_grace_ms = 3000;
/// How often the main loop looks for `build.zig` changes.
const poll_ms = 200;
/// The main loop's tick: how long a finished build waits for its game restart to start.
const tick_ms = 10;
/// How long a restart-capable game has to write its image and exit after it was asked; then the kill path runs.
const restart_wait_ms = 2000;
/// Exit codes of a restart-capable game (`host/src/engine/live.zig`): it wrote its image when asked, or it asks for a fresh
/// World (`gk-ctl fresh`, the overlay key), which the watcher relaunches at once without an image.
pub const exit_restart: u8 = 76;
pub const exit_fresh: u8 = 75;
/// `gk-dev wait` adds this to the newest save: file times come from a coarse kernel clock (up to 10 ms behind the wall clock).
const save_margin_ns = 10 * std.time.ns_per_ms;

pub const Error = struct { file: []const u8, line: u32, column: u32, message: []const u8 };
/// `finished` is the wall clock (nanoseconds since the Unix epoch) at the moment the watcher saw the build end. `started` is a
/// lower bound (same clock) of the start of the build that `ok` and `errors` belong to; while `building` is true it is the start of
/// the build in flight and the result fields are those of the previous build. See `Phase`. `restart` is the build a running
/// restart-capable game is asked to restart into (0: none yet): a game launched for an older build writes its image and exits.
pub const Status = struct { build: u64, ok: bool, errors: []const Error, bin: []const u8, finished: i64, started: i64, restart: u64 = 0, building: bool };

/// The line `gk-dev-mark` prints on stderr when a build starts (`tools/gk-dev-mark.zig`): `gk-dev-mark NANOSECONDS`, wall clock.
fn parseMarkerLine(line: []const u8) ?i64 {
    const prefix = "gk-dev-mark ";
    if (!std.mem.startsWith(u8, line, prefix)) return null;
    return std.fmt.parseInt(i64, std.mem.trim(u8, line[prefix.len..], " \r\n"), 10) catch null;
}

/// The build-start bookkeeping behind `.started` and `.building` (docs/dev-loop.md "The agent rule"). One thread, the pump, feeds it
/// the nested zig's stderr, where each marker line precedes the summary of the build it started (the marker runs before the build
/// reads a source, and the summary is printed after the build), so a marker belongs to the next summary and a summary with no marker
/// since the last one is a build that ran none. The invariant that makes the agent rule sound: `started` is a lower bound of the start
/// of the build whose result is published, and it is only set together with that result. A result without a marker (a build that read
/// nothing the marker watches) keeps the old `started`, so an agent waiting for `started > save_time` waits on, never reads the
/// wrong build.
const Phase = struct {
    /// The published `.started`.
    started: i64 = 0,
    /// A build is in flight: the nested zig was started, or a marker was seen, since the last result.
    building: bool = true,
    /// Lower bound of the start of the build in flight: its marker, else the instant the nested zig was spawned (every build of a
    /// fresh nested zig reads its sources after that); null for a build with neither.
    pending: ?i64 = null,
    /// `pending` is a marker's, not a spawn stamp.
    marked: bool = false,

    /// A marker line: the build in flight started at `ns`. True when `building` turned on.
    fn onMarker(p: *Phase, ns: i64) bool {
        // A marker is a better bound than a spawn stamp. Two markers in one build cannot be told apart: the older is the safe one.
        p.pending = if (p.marked) @min(p.pending.?, ns) else ns;
        p.marked = true;
        const turned = !p.building;
        p.building = true;
        return turned;
    }

    /// The nested zig is about to be spawned at `now` (after the old one is gone): its first build starts after this instant.
    /// Whatever the old one left unfinished is dropped.
    fn onSpawn(p: *Phase, now: i64) void {
        p.pending = now;
        p.marked = false;
        p.building = true;
    }

    /// The build summary arrived (or the nested zig ended): the result belongs to the build that began at `pending`, if known.
    fn onFinish(p: *Phase) void {
        if (p.pending) |ns| p.started = ns;
        p.pending = null;
        p.marked = false;
        p.building = false;
    }
};

/// What identifies a version of the game: a build that leaves the binary's content and the files installed beside it alone does
/// not relaunch a running game. The binary's size and modification time cannot say: the incremental linker rewrites the output on
/// every update and the install step copies it to a new file, whatever changed. `files` covers the other files a build installed
/// below the binary's directory (`game.dev_bin`, see `Installed`): each one's path, size and modification time (the install step
/// copies the source's), and the content of the small ones. XxHash64, not Wyhash: a Wyhash lane forgets everything before a
/// block whose word equals one of Wyhash's secrets, and a binary that links Wyhash holds those secrets as immediates, so two dev
/// binaries one byte apart can hash the same. `complete` is false when a file could not be read: such an identity equals none.
const BinId = struct { size: u64, hash: u64, files: u64, complete: bool };
/// Files beside the binary up to this size are hashed by content; larger ones by size and modification time.
const small_file = 1 << 20;

/// The files below `game.dev_bin` that a build wrote, by path relative to that directory, with the change time they had when it
/// wrote them. The watcher cannot ask the build what it installed, so it looks after every build summary: a file whose change time
/// falls within the build (from its marker, or the spawn of the nested zig, to the summary) is one the build installed; a file
/// written while no build ran (a save or a log the game writes beside its exe) is not, and a known one that changed outside a
/// build is dropped. Dotfiles and the 16-hex-digit temporary names a killed install leaves are never counted. A runtime file the
/// game writes during a build is taken for an installed one (docs/dev-loop.md: runtime files never go under `dev_bin`).
const Installed = std.StringArrayHashMapUnmanaged(Seen);
const Seen = struct { time: i96, seen: bool = true };
/// A crash of the compiler or of the nested zig is retried at once only the first time after a build that ran (or an edit). A
/// repeat waits this long, doubling up to `backoff_max_ms`.
const backoff_first_ms = 15_000;
const backoff_max_ms = 120_000;

/// Consecutive crashes: a build whose compiler process died (`Watcher.finishDead`) or a watching nested zig that ended. A build
/// that runs, an edit (a marker of a watching nested zig) and a change of `build.zig` or `build.zig.zon` reset it.
const Crashes = struct {
    count: u32 = 0,

    /// One more crash: how long to wait before the restart, 0 for at once.
    fn onCrash(c: *Crashes) u32 {
        c.count +|= 1;
        if (c.count == 1) return 0;
        const doublings: u5 = @intCast(@min(c.count - 2, 4));
        return @min(@as(u32, backoff_first_ms) << doublings, backoff_max_ms);
    }

    fn reset(c: *Crashes) void {
        c.count = 0;
    }
};

/// Process group ids (each child leads its own group, so the pid is the id); 0 when none.
var zig_pid: std.atomic.Value(i32) = .init(0);
var game_pid: std.atomic.Value(i32) = .init(0);
/// A compiler process of the nested zig died during a build, or a build ran with an old build.zig (`Watcher.feed`): the main
/// loop restarts the nested zig.
var restart_requested: std.atomic.Value(bool) = .init(false);
/// A repeated compiler crash (`Watcher.finishDead`) backs off: the main loop restarts the nested zig at this instant (awake clock,
/// milliseconds) unless an edit or a build that runs clears it first. 0 when none is due.
var restart_at: std.atomic.Value(i64) = .init(0);

fn awakeMs(io: Io) i64 {
    return @intCast(@divTrunc(Io.Clock.awake.now(io).nanoseconds, std.time.ns_per_ms));
}
/// SIGINT, SIGTERM or SIGHUP arrived (or the parent died). The handler only sets this: the main loop sees it within `tick_ms` (a
/// game restart or a stop of the nested zig in progress finishes first) and runs the orderly shutdown. The signals are not blocked
/// around spawns: a child inherits the signal mask through exec, so it would ignore SIGTERM. The main loop is the only thread that
/// starts or stops a game, so the shutdown never overlaps a spawn.
var shutdown_requested: std.atomic.Value(bool) = .init(false);

fn onSignal(_: posix.SIG) callconv(.c) void {
    shutdown_requested.store(true, .release);
}

/// A child the watcher started. The lock file lists them so that a later watcher can find what a killed one left.
const Record = struct {
    kind: enum { zig, game },
    pid: i32,
    /// Field 22 of /proc/PID/stat: tells a reused pid from ours.
    start: u64,
    exe: []const u8,
};

/// What tells one image file from another: the game renames a new file into place (`live.writeAtomic`), so a new image
/// has a new inode even where timestamps are coarse or the clock stepped back.
const ImageId = struct { inode: Io.File.INode, size: u64, mtime: i96 };

/// An image is at the path now that was not there, or not this one, when the restart was asked for.
fn imageChanged(before: ?ImageId, after: ?ImageId) bool {
    const a = after orelse return false;
    const b = before orelse return true;
    return a.inode != b.inode or a.size != b.size or a.mtime != b.mtime;
}

const Reuse = enum { none, current, maybe_stale };

/// Whether a new build restores the image a running restored game has not announced yet. Within `restart_wait_ms` of its
/// launch it is still starting and has not ticked, so the image is current; later its announce failed and it may have
/// ticked, but a few ticks of rewind beat a fresh World.
fn reuseRestored(restored: bool, image_ok: bool, age_ms: i64) Reuse {
    if (!restored or !image_ok) return .none;
    return if (age_ms < restart_wait_ms) .current else .maybe_stale;
}

const Game = struct {
    child: std.process.Child,
    alive: std.atomic.Value(bool) = .init(true),
    /// Set before the watcher stops it, so its exit is not reported as the game's own.
    stopping: std.atomic.Value(bool) = .init(false),
    thread: std.Thread = undefined,
    /// The per-build copy this game runs (`runCopy`), deleted when it exits: the install path is never the executing image.
    copy: ?[]u8 = null,
    /// Set before the watcher asks it to restart with state, so its exit is not reported as the game's own.
    asked: std.atomic.Value(bool) = .init(false),
    /// How it ended; written by its waiter before `alive` turns false.
    term: std.process.Child.Term = .{ .unknown = 0 },
    /// Launched with `--gk-restore`: until it announces, it has not ticked, so the image it restored is still current.
    restored: bool = false,
    /// When it was launched (`awakeMs`): a restored game that has not announced is taken as still starting only for
    /// `restart_wait_ms`; after that it is a game whose announce failed, which may have ticked (`reuseRestored`).
    launched_ms: i64 = 0,
};

/// Names of the per-build copies the games run from (`Watcher.runCopy`); a sweep at start removes what a killed watcher left.
const run_prefix = ".gk-run-";

/// The image the new game restores with `--gk-restore IMAGE`, or null for a fresh start.
const Restore = struct { image: ?[]const u8 = null };

/// What a game's own exit means for the live restart.
const LiveExit = enum { restarted, fresh, quit, crashed };

fn liveExit(term: std.process.Child.Term) LiveExit {
    return switch (term) {
        .exited => |code| switch (code) {
            exit_restart => .restarted,
            exit_fresh => .fresh,
            0 => .quit,
            else => .crashed,
        },
        else => .crashed,
    };
}

/// The build in a game's announce line (`build N`), or null when the text is not one.
fn liveBuild(text: []const u8) ?u64 {
    return liveField(text, "build ");
}

/// The build in the line a game writes once its image is in place (`restarted N`, N the build it was asked to restart
/// into), or null.
fn liveRestarted(text: []const u8) ?u64 {
    return liveField(text, "restarted ");
}

fn liveField(text: []const u8, key: []const u8) ?u64 {
    const line = std.mem.trim(u8, text, " \t\r\n");
    if (!std.mem.startsWith(u8, line, key)) return null;
    return std.fmt.parseInt(u64, line[key.len..], 10) catch null;
}

const Watcher = struct {
    io: Io,
    gpa: Allocator,
    zig: []const u8,
    root: []const u8,
    step: []const u8,
    state_dir: []const u8,
    prefix: []const u8,
    bin: []const u8,
    status_path: []const u8,
    status_tmp: []const u8,
    /// The dev install tree: the first directory of BIN below the prefix (`PREFIX/dev` for `dev/bin/NAME`). What a build installs
    /// anywhere in it belongs to the game (`bin/` files and `assets/` packs alike); the identity and the scan cover all of it.
    install_dir: []const u8 = "",
    /// The game's environment: ours plus `GK_DEV_STATUS`, the absolute path of `status.zon` (the game's toolbar reads it).
    /// `GK_DEV_IMAGE` (the image path) is set once; `GK_DEV_BUILD`, the build a game is launched for, before each launch.
    game_env: ?*std.process.Environ.Map = null,
    lock_file: Io.File = undefined,
    game_args: []const []const u8,
    /// `--no-run`: build and write the status, never launch the game.
    no_run: bool = false,
    /// Guards the build counter, the phase, the last result and the status file. Held briefly: never across a game spawn or stop,
    /// so the pump publishes the next build while the game restarts.
    mutex: Io.Mutex = .init,
    /// Guards `zig_rec`, `game_rec` and the lock file's content. Never held while waiting for a process, so the game's waiter
    /// thread can take it while a stop joins that thread.
    rec_mutex: Io.Mutex = .init,
    build: u64 = 0,
    phase: Phase = .{},
    /// Owned copy of the last result, rewritten into the status while the next build is in flight.
    last_ok: bool = false,
    last_errors: []Error = &.{},
    last_finished: i64 = 0,
    /// A build succeeded and the main loop has not compared the game binary with the running game's yet (mutex held).
    want_check: bool = false,
    /// The binary the running (or last started) game was launched from; main loop only.
    launched: ?BinId = null,
    /// Only the main loop touches the game: it restarts it and stops it on shutdown.
    game: ?*Game = null,
    zig_rec: ?Record = null,
    game_rec: ?Record = null,
    /// First message of the last failure of a stopped nested zig, so a retry that fails the same way is not a new build.
    last_failure: ?[]u8 = null,
    /// Errors of the build in progress, in print order.
    pending: std.ArrayList(Error) = .empty,
    /// `build.zig` and `build.zig.zon`, and their change times when the running nested zig was spawned (set by the main loop
    /// before the spawn, read by the pump).
    build_files: [2][]const u8 = undefined,
    build_before: [2]i96 = .{ 0, 0 },
    /// Consecutive crashes (mutex held).
    crashes: Crashes = .{},
    /// Build summaries of the running nested zig (mutex held): once there is one, it watches, and a marker is an edit.
    summaries: u32 = 0,
    /// What the builds installed beside the binary (mutex held; `Installed`).
    installed: Installed = .empty,
    /// Lower bound of the start of the oldest build since the last scan of `installed`: its marker or the nested zig's spawn
    /// (mutex held). A build stopped before its summary leaves it for the next scan.
    scan_from: ?i96 = null,
    /// A scan could not read an entry: the next identity is a change (mutex held).
    unreadable: bool = false,
    /// Live restart with state: `.gk-dev/restart/NAME.gkimg`, the image a restart-capable game writes before it exits, and
    /// `NAME.live`, the line `build N` it writes once it runs.
    image_path: []const u8 = "",
    live_path: []const u8 = "",
    /// The build a running restart-capable game is asked to restart into: `.restart` in the status (mutex held).
    restart: u64 = 0,
    /// The build the running (or last started) game was launched for; main loop only.
    game_build: u64 = 0,
    /// The image at `image_path` is the state the next start should restore: a game wrote it when asked, and no game since
    /// quit by itself or asked for a fresh World. A game that crashes after a restart keeps it, so the next start repeats it.
    image_ok: std.atomic.Value(bool) = .init(false),
    /// The game exited asking for a fresh World; the main loop relaunches it without an image.
    fresh_wanted: std.atomic.Value(bool) = .init(false),

    fn log(w: *Watcher, comptime fmt: []const u8, args: anytype) void {
        _ = w;
        std.debug.print("[gk-dev] " ++ fmt ++ "\n", args);
    }

    fn clearPending(w: *Watcher) void {
        for (w.pending.items) |e| {
            w.gpa.free(e.file);
            w.gpa.free(e.message);
        }
        w.pending.clearRetainingCapacity();
    }

    /// One line of the nested zig's output (not a marker line).
    fn feed(w: *Watcher, line: []const u8) !void {
        if (std.mem.startsWith(u8, line, "Build Summary:")) {
            w.onSummary();
            // The nested zig never reconfigures (Zig 0.17.1 `--watch` does not watch build.zig in practice: the `zig build` driver
            // configures and hands the maker a finished configuration). A build that ends after build.zig changed ran with the old
            // one, maybe started by the same save (the build root is a watched directory): it is not the answer for that save.
            if (changed(w, Io.Dir.cwd(), &w.build_files, &w.build_before)) return w.dropStale();
            // Zig 0.17.1 reports a compiler process that died without a word (SIGSEGV, SIGKILL, an OOM kill) as a step that
            // succeeded with no output, and restarts it only at the next update (docs/dev-loop.md "A compiler that dies"). The dead process
            // stays a zombie in the nested zig's group until then, so the result is checked for one before it is published.
            if (zombieInGroup(w.io, zig_pid.load(.monotonic))) |pid| return w.finishDead(pid);
            const ok = std.mem.indexOf(u8, line, "failed") == null and w.pending.items.len == 0;
            return w.finishBuild(ok);
        }
        // The build runner found the compiler of the last update dead and starts a new one: that update's ok is void.
        if (std.mem.indexOf(u8, line, "restart required:") != null) return w.correctDeadCompiler();
        if (w.pending.items.len >= max_errors) return;
        if (parseError(line)) |e| {
            const file = try w.gpa.dupe(u8, e.file);
            errdefer w.gpa.free(file);
            const msg = try w.gpa.dupe(u8, e.message[0..@min(e.message.len, max_message)]);
            errdefer w.gpa.free(msg);
            try w.pending.append(w.gpa, .{ .file = file, .line = e.line, .column = e.column, .message = msg });
        }
    }

    /// A marker line: a build that reads sources has begun at `ns`.
    fn onMarker(w: *Watcher, ns: i64) void {
        w.mutex.lockUncancelable(w.io);
        defer w.mutex.unlock(w.io);
        if (w.scan_from == null) w.scan_from = ns;
        // A watching nested zig began a build: something was edited, so a crash is a first one again and a pending back-off
        // restart is not needed (this build is the retry). The first build of a fresh nested zig is no edit.
        if (w.summaries != 0) {
            w.crashes.reset();
            restart_at.store(0, .release);
        }
        if (w.phase.onMarker(ns)) w.writeStatus() catch |err| w.log("status not written: {t}", .{err});
    }

    /// A build summary: counts it and records what the build installed beside the binary.
    fn onSummary(w: *Watcher) void {
        w.mutex.lockUncancelable(w.io);
        defer w.mutex.unlock(w.io);
        w.summaries +|= 1;
        const from = w.scan_from;
        w.scan_from = null;
        const now: i96 = Io.Clock.real.now(w.io).nanoseconds;
        if (!scanInstalled(w.io, w.gpa, w.install_dir, w.bin, from, now, &w.installed)) w.unreadable = true;
    }

    fn finishBuild(w: *Watcher, ok: bool) !void {
        defer w.clearPending();
        w.mutex.lockUncancelable(w.io);
        defer w.mutex.unlock(w.io);
        // A build that ran is a fresh start for the retry bookkeeping of a stopped nested zig and for the crash count.
        if (w.last_failure) |old| w.gpa.free(old);
        w.last_failure = null;
        w.crashes.reset();
        restart_at.store(0, .release);
        const unparsed = [_]Error{.{ .file = "", .line = 0, .column = 0, .message = "the build failed without a parsed error; see the watcher output" }};
        var errors: []const Error = w.pending.items;
        if (!ok and errors.len == 0) errors = &unparsed;
        w.phase.onFinish();
        w.publish(if (ok) &.{} else errors, ok);
        if (!ok) {
            w.log("build {d} failed: {d} error(s); the game keeps running", .{ w.build, errors.len });
        } else {
            w.log("build {d} ok", .{w.build});
            w.want_check = true;
        }
    }

    /// The build ended while a compiler process of the nested zig was dead (`pid`, a zombie): its result is void and the game is
    /// not relaunched. The first crash since a build that ran (or an edit) is published as failed with `.building` still on, and the
    /// main loop restarts the nested zig at once, whose first build (stamped at its spawn) gives the real result. A repeat is the
    /// answer: published with `.building` off, and the restart backs off (`Crashes`) while the nested zig keeps watching, so an
    /// edit starts a build before then.
    fn finishDead(w: *Watcher, pid: i32) void {
        defer w.clearPending();
        w.mutex.lockUncancelable(w.io);
        defer w.mutex.unlock(w.io);
        if (w.last_failure) |old| w.gpa.free(old);
        w.last_failure = null;
        w.want_check = false;
        const delay = w.crashes.onCrash();
        w.phase.onFinish();
        w.phase.building = delay == 0;
        var buf: [160]u8 = undefined;
        const message = if (delay == 0)
            "compiler process died during the build; restarting"
        else
            std.fmt.bufPrint(&buf, "compiler process died during the build again; retrying in {d} s or at the next edit", .{delay / 1000}) catch unreachable;
        w.publish(&.{.{ .file = "", .line = 0, .column = 0, .message = message }}, false);
        if (delay == 0) {
            w.log("build {d} failed: a compiler process (pid {d}) died during the build; restarting the nested build", .{ w.build, pid });
            restart_requested.store(true, .release);
        } else {
            w.log("build {d} failed: a compiler process (pid {d}) died again ({d} in a row); restarting the nested build in {d} s or at the next edit", .{ w.build, pid, w.crashes.count, delay / 1000 });
            restart_at.store(awakeMs(w.io) + delay, .release);
        }
    }

    /// A build that ran with a `build.zig` older than the one on disk: its result is not published, `.building` stays on, and the
    /// main loop restarts the nested zig, whose first build answers.
    fn dropStale(w: *Watcher) void {
        defer w.clearPending();
        w.mutex.lockUncancelable(w.io);
        defer w.mutex.unlock(w.io);
        w.phase.building = true;
        w.want_check = false;
        w.crashes.reset();
        w.log("a build ran with the old build.zig or build.zig.zon; its result is dropped", .{});
        restart_requested.store(true, .release);
    }

    /// A `restart required:` line: a compiler process found dead at the start of an update died after (or during) the build
    /// before it. An ok of that build that is still the published result is replaced by a failure under a new build number, so a
    /// later `wait` does not take it, and its pending game restart is dropped; the build in flight publishes the real result.
    fn correctDeadCompiler(w: *Watcher) void {
        w.mutex.lockUncancelable(w.io);
        defer w.mutex.unlock(w.io);
        w.want_check = false;
        if (!w.last_ok) return;
        const void_ok = [_]Error{.{ .file = "", .line = 0, .column = 0, .message = "the compiler process died during the last build; the build in progress replaces its result" }};
        w.publish(&void_ok, false);
        w.log("build {d}: the last build's compiler process had died; its ok is withdrawn and the game is not relaunched", .{w.build});
    }

    /// Mutex held. Counts the build, persists the counter, then writes the status.
    fn publish(w: *Watcher, errors: []const Error, ok: bool) void {
        w.build +|= 1;
        storeBuild(w.io, w.state_dir, w.build) catch |err| w.log("build counter not saved: {t}", .{err});
        w.keepResult(errors, ok);
        w.last_finished = @intCast(Io.Clock.real.now(w.io).nanoseconds);
        w.writeStatus() catch |err| w.log("status not written: {t}", .{err});
    }

    fn keepResult(w: *Watcher, errors: []const Error, ok: bool) void {
        const copy = w.gpa.alloc(Error, errors.len) catch {
            w.last_ok = false; // out of memory: say failed rather than keep a result that does not match
            return;
        };
        var n: usize = 0;
        for (errors) |e| {
            const file = w.gpa.dupe(u8, e.file) catch break;
            const message = w.gpa.dupe(u8, e.message) catch {
                w.gpa.free(file);
                break;
            };
            copy[n] = .{ .file = file, .line = e.line, .column = e.column, .message = message };
            n += 1;
        }
        for (w.last_errors) |e| {
            w.gpa.free(e.file);
            w.gpa.free(e.message);
        }
        w.gpa.free(w.last_errors);
        w.last_errors = copy[0..n];
        w.last_ok = ok and n == errors.len;
    }

    /// The nested zig is about to restart because `build.zig` changed: say a build is in flight, `started` stays.
    fn publishBuilding(w: *Watcher) void {
        w.mutex.lockUncancelable(w.io);
        defer w.mutex.unlock(w.io);
        w.phase.building = true;
        w.writeStatus() catch |err| w.log("status not written: {t}", .{err});
    }

    /// `build.zig` or `build.zig.zon` changed: a crash after it is a first one again.
    fn resetCrashes(w: *Watcher) void {
        w.mutex.lockUncancelable(w.io);
        defer w.mutex.unlock(w.io);
        w.crashes.reset();
    }

    /// The old nested zig is gone and the next one is about to be spawned: stamp the start of the build it will run.
    fn stampSpawn(w: *Watcher) void {
        w.mutex.lockUncancelable(w.io);
        defer w.mutex.unlock(w.io);
        const now: i64 = @intCast(Io.Clock.real.now(w.io).nanoseconds);
        w.phase.onSpawn(now);
        w.summaries = 0;
        if (w.scan_from == null) w.scan_from = now;
        restart_at.store(0, .release);
        w.writeStatus() catch |err| w.log("status not written: {t}", .{err});
    }

    /// The nested zig crashed: it ended by itself after it had watched (it printed a build summary), or it ended by a signal. Zig
    /// 0.17.1's build runner can panic when a compiler process dies under it. Handled like `finishDead`: the first time `.building`
    /// stays on and the restart is at once; a repeat is published as the answer and waits `Crashes`' back-off. Returns the wait in
    /// milliseconds.
    fn finishCrashed(w: *Watcher, text: []const u8) u32 {
        defer w.clearPending();
        w.mutex.lockUncancelable(w.io);
        defer w.mutex.unlock(w.io);
        if (w.last_failure) |old| w.gpa.free(old);
        w.last_failure = null;
        w.want_check = false;
        const delay = w.crashes.onCrash();
        w.phase.onFinish();
        w.phase.building = delay == 0;
        var buf: [200]u8 = undefined;
        const message = (if (delay == 0)
            std.fmt.bufPrint(&buf, "{s}; restarting", .{text})
        else
            std.fmt.bufPrint(&buf, "{s} again; retrying in {d} s or when build.zig changes", .{ text, delay / 1000 })) catch text;
        w.publish(&.{.{ .file = "", .line = 0, .column = 0, .message = message }}, false);
        if (delay == 0) {
            w.log("build {d} failed: the nested build ended ({s}); restarting it", .{ w.build, text });
        } else {
            w.log("build {d} failed: the nested build ended again ({s}, {d} in a row); restarting it in {d} s or when build.zig changes", .{ w.build, text, w.crashes.count, delay / 1000 });
        }
        return delay;
    }

    fn writeStatus(w: *Watcher) !void {
        var aw: Io.Writer.Allocating = .init(w.gpa);
        defer aw.deinit();
        try std.zon.stringify.serialize(Status{
            .build = w.build,
            .ok = w.last_ok,
            .errors = w.last_errors,
            .bin = w.bin,
            .finished = w.last_finished,
            .started = w.phase.started,
            .restart = w.restart,
            .building = w.phase.building,
        }, .{}, &aw.writer);
        try aw.writer.writeByte('\n');
        const cwd = Io.Dir.cwd();
        try cwd.writeFile(w.io, .{ .sub_path = w.status_tmp, .data = aw.written() });
        try cwd.rename(w.status_tmp, cwd, w.status_path, w.io);
    }

    /// Sets (or with null clears) one child's record and rewrites the lock file.
    fn setRecord(w: *Watcher, comptime kind: @FieldType(Record, "kind"), rec: ?Record) void {
        w.rec_mutex.lockUncancelable(w.io);
        defer w.rec_mutex.unlock(w.io);
        switch (kind) {
            .zig => w.zig_rec = rec,
            .game => w.game_rec = rec,
        }
        w.writeRecords();
    }

    /// The game with this pid is gone: forget it, unless a newer game already replaced the record.
    fn forgetGame(w: *Watcher, pid: i32) void {
        w.rec_mutex.lockUncancelable(w.io);
        defer w.rec_mutex.unlock(w.io);
        const r = w.game_rec orelse return;
        if (r.pid != pid) return;
        w.game_rec = null;
        w.writeRecords();
    }

    /// `rec_mutex` held. Rewrites the lock file's content with the live children.
    fn writeRecords(w: *Watcher) void {
        var aw: Io.Writer.Allocating = .init(w.gpa);
        defer aw.deinit();
        var boot_buf: [64]u8 = undefined;
        if (w.zig_rec != null or w.game_rec != null)
            aw.writer.print("boot {s}\n", .{bootId(w.io, w.gpa, &boot_buf)}) catch return;
        for ([_]?Record{ w.zig_rec, w.game_rec }) |maybe| if (maybe) |r|
            aw.writer.print("{t} {d} {d} {s}\n", .{ r.kind, r.pid, r.start, r.exe }) catch return;
        // Content first, then the length: a crash in between leaves the new records followed by a stale tail of the old content (a
        // fragment that does not parse, or a whole old record, which `killLeftovers` checks like any other), never an empty file
        // with children running.
        w.lock_file.writePositionalAll(w.io, aw.written(), 0) catch return;
        w.lock_file.setLength(w.io, aw.written().len) catch return;
    }

    // The game ------------------------------------------------------------------------------------------------------

    /// Main loop only. After a successful build: restarts the game when the installed binary or a file installed beside it differs
    /// from what it was launched with, or when no game is running. A running game is left alone when the build left them as they
    /// were (a build triggered by a file the game does not use). Takes no lock across the compare or the stop, so builds keep being
    /// published meanwhile.
    fn launchIfChanged(w: *Watcher) void {
        w.mutex.lockUncancelable(w.io);
        const wanted = w.want_check;
        w.want_check = false;
        const build = w.build;
        w.mutex.unlock(w.io);
        if (!wanted or w.no_run) return;
        const id = w.currentId() orelse return;
        const running = if (w.game) |g| g.alive.load(.acquire) else false;
        if (running) if (w.launched) |before| if (id.complete and std.meta.eql(id, before))
            return w.log("build {d}: the game and its files are unchanged, so the game keeps running", .{build});
        // Recorded before the stop: a build that replaces the binary meanwhile is a change again.
        w.launched = id;
        w.restartGame(build);
    }

    /// Main loop only. The game's identity now; null when the binary cannot be read.
    fn currentId(w: *Watcher) ?BinId {
        var arena_state: std.heap.ArenaAllocator = .init(w.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        w.mutex.lockUncancelable(w.io);
        const unreadable = w.unreadable;
        w.unreadable = false;
        const paths = arena.dupe([]const u8, w.installed.keys()) catch {
            w.mutex.unlock(w.io);
            return null;
        };
        for (paths) |*p| p.* = arena.dupe(u8, p.*) catch {
            w.mutex.unlock(w.io);
            return null;
        };
        w.mutex.unlock(w.io);
        var id = binId(w.io, w.install_dir, w.bin, paths) orelse return null;
        if (unreadable) id.complete = false;
        return id;
    }

    /// Main loop only.
    fn restartGame(w: *Watcher, build: u64) void {
        // The copy is made while the old game still runs (and while it writes its image): its name is per build, so it cannot clash,
        // and the downtime is the stop and the start only, not a copy of a 400 MB binary.
        const copy = w.runCopy(build) catch |err| {
            // The old game keeps running; the next successful build tries again (it compares with what was launched).
            w.log("cannot copy {s}: {t}; the game is not restarted", .{ w.bin, err });
            w.launched = null;
            return;
        };
        const restore = w.prepareRestore(build);
        w.stopGame(stop_grace_ms);
        w.launchGame(restore, build, copy);
    }

    /// Main loop only. A running game that announced it can restart with state is asked to (the status's `.restart`), and
    /// gets `restart_wait_ms` to write its image: it says so in `live_path` (`restarted N`) once the image is renamed into
    /// place, then exits. The image is used from that line on; the game then gets `stop_grace_ms` to exit by itself before
    /// the kill path, which no longer loses it. Without the line in time, or when the game ends without an image, the kill
    /// path and a fresh start follow. A game restored from the image that has not announced yet has not ticked, so the
    /// image is still current and the new build restores it too (a build that lands during a restart; past the start
    /// window, maybe a few ticks stale: `reuseRestored`). With no game running, the image a restart left is used again (a
    /// crash after a restart repeats it).
    fn prepareRestore(w: *Watcher, build: u64) Restore {
        const game = w.game orelse return w.leftImage();
        if (!game.alive.load(.acquire)) return w.leftImage();
        if (!w.canRestart()) {
            const age_ms = awakeMs(w.io) - game.launched_ms;
            switch (reuseRestored(game.restored, w.image_ok.load(.acquire), age_ms)) {
                .current => w.log("build {d}: the game restored from the image has not announced yet; the new build restores the same image", .{build}),
                .maybe_stale => w.log("build {d}: the game restored from the image has not announced after {d} ms; the new build restores the same image, which may be a few ticks stale", .{ build, age_ms }),
                .none => {
                    w.image_ok.store(false, .release);
                    return .{};
                },
            }
            return .{ .image = w.image_path };
        }
        game.asked.store(true, .release);
        // An image renamed into place after this is this restart's, even if the game dies before it writes `restarted N`.
        const before = w.imageId();
        w.mutex.lockUncancelable(w.io);
        w.restart = build;
        w.writeStatus() catch |err| w.log("status not written: {t}", .{err});
        w.mutex.unlock(w.io);
        var waited: u32 = 0;
        var written = false;
        while (game.alive.load(.acquire) and waited < restart_wait_ms) : (waited += 2) {
            if (w.imageWritten(build)) {
                written = true;
                break;
            }
            w.io.sleep(.fromMilliseconds(2), .awake) catch {};
        }
        if (written) {
            var grace: u32 = 0;
            while (game.alive.load(.acquire) and grace < stop_grace_ms) : (grace += 2) w.io.sleep(.fromMilliseconds(2), .awake) catch {};
            if (game.alive.load(.acquire)) w.log("build {d}: the game wrote its image but did not exit within {d} ms; stopping it", .{ build, stop_grace_ms });
            w.image_ok.store(true, .release);
            return .{ .image = w.image_path };
        }
        if (!game.alive.load(.acquire) and (liveExit(game.term) == .restarted or w.imageWritten(build) or imageChanged(before, w.imageId()))) {
            w.image_ok.store(true, .release);
            return .{ .image = w.image_path };
        }
        w.image_ok.store(false, .release);
        if (game.alive.load(.acquire))
            w.log("build {d}: the game did not write its image within {d} ms; stopping it, the new build starts fresh", .{ build, restart_wait_ms })
        else
            w.log("build {d}: the game ended without an image ({f}); the new build starts fresh", .{ build, game.term });
        return .{};
    }

    /// The game wrote `restarted BUILD` to `live_path`: the image for this restart is in place.
    fn imageWritten(w: *Watcher, build: u64) bool {
        const text = Io.Dir.cwd().readFileAlloc(w.io, w.live_path, w.gpa, .limited(64)) catch return false;
        defer w.gpa.free(text);
        return liveRestarted(text) == build;
    }

    fn imageId(w: *Watcher) ?ImageId {
        const stat = Io.Dir.cwd().statFile(w.io, w.image_path, .{}) catch return null;
        return .{ .inode = stat.inode, .size = stat.size, .mtime = stat.mtime.nanoseconds };
    }

    fn leftImage(w: *Watcher) Restore {
        if (!w.image_ok.load(.acquire)) return .{};
        w.log("restoring the image the last restart left: {s}", .{w.image_path});
        return .{ .image = w.image_path };
    }

    /// The running game wrote `build N` to `live_path` for the build it was launched for: it can restart with state.
    fn canRestart(w: *Watcher) bool {
        const text = Io.Dir.cwd().readFileAlloc(w.io, w.live_path, w.gpa, .limited(64)) catch return false;
        defer w.gpa.free(text);
        return liveBuild(text) == w.game_build;
    }

    /// Main loop only. A game that exited asking for a fresh World starts again at once, without an image.
    fn relaunchFresh(w: *Watcher) void {
        if (!w.fresh_wanted.swap(false, .acq_rel)) return;
        w.stopGame(stop_grace_ms);
        // The game that asked has exited and its copy is gone, so its build number is free again.
        const copy = w.runCopy(w.game_build) catch |err| return w.log("cannot copy {s}: {t}", .{ w.bin, err });
        w.launchGame(.{}, w.game_build, copy);
    }

    fn stopGame(w: *Watcher, grace_ms: u32) void {
        const game = w.game orelse return;
        w.game = null;
        defer {
            game.thread.join();
            // The lock record borrows the copy's path (`launchGame`): clear it before the path is freed.
            w.setRecord(.game, null);
            if (game.copy) |c| w.gpa.free(c);
            w.gpa.destroy(game);
        }
        if (!game.alive.load(.acquire)) return;
        game.stopping.store(true, .release);
        if (windows) {
            // No graceful stop on Windows. Only the termination is requested here: the waiter thread reaps the process.
            terminate(game.child.id);
            while (game.alive.load(.acquire)) w.io.sleep(.fromMilliseconds(5), .awake) catch {};
        } else {
            const pid = game_pid.load(.monotonic);
            if (pid > 0) posix.kill(-pid, .TERM) catch {};
            var waited: u32 = 0;
            while (game.alive.load(.acquire)) : (waited += 5) {
                if (waited == grace_ms and pid > 0) posix.kill(-pid, .KILL) catch {};
                w.io.sleep(.fromMilliseconds(5), .awake) catch {};
            }
        }
        game_pid.store(0, .monotonic);
    }

    /// Starts the game from `copy` (`runCopy`), whose ownership passes to this call: it ends up in the game, which deletes it when
    /// it exits, or it is deleted here on every path that starts no game.
    fn launchGame(w: *Watcher, restore: Restore, build: u64, copy: []u8) void {
        var started = false;
        defer if (!started) {
            Io.Dir.cwd().deleteFile(w.io, copy) catch {};
            w.gpa.free(copy);
        };
        // A stale announce must not make the new game look restart-capable before it says so itself.
        Io.Dir.cwd().deleteFile(w.io, w.live_path) catch {};
        w.game_build = build;
        if (w.game_env) |env| {
            var digits: [24]u8 = undefined;
            env.put("GK_DEV_BUILD", std.fmt.bufPrint(&digits, "{d}", .{build}) catch unreachable) catch return;
        }
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(w.gpa);
        argv.append(w.gpa, copy) catch return;
        if (restore.image) |image| argv.appendSlice(w.gpa, &.{ "--gk-restore", image }) catch return;
        argv.appendSlice(w.gpa, w.game_args) catch return;
        const game = w.gpa.create(Game) catch return;
        game.* = .{
            .copy = copy,
            .restored = restore.image != null,
            .launched_ms = awakeMs(w.io),
            .child = std.process.spawn(w.io, .{
                .argv = argv.items,
                .environ_map = w.game_env,
                .cwd = .{ .path = w.root },
                // Its own group, so a stop reaches everything it started and a terminal Ctrl-C reaches only the watcher.
                .pgid = if (comptime windows) null else 0,
                .stdin = .ignore,
            }) catch |err| {
                w.gpa.destroy(game);
                w.log("cannot start {s}: {t}", .{ copy, err });
                return;
            },
        };
        if (!windows) if (game.child.id) |id| {
            game_pid.store(id, .monotonic);
            // The record borrows `copy`: `stopGame` clears it before freeing the path.
            w.setRecord(.game, .{ .kind = .game, .pid = id, .start = procStart(w.io, id), .exe = copy });
        };
        game.thread = std.Thread.spawn(.{}, waitGame, .{ w, game }) catch |err| {
            w.log("cannot watch the game: {t}; stopping it", .{err});
            if (!windows) if (game.child.id) |id| posix.kill(-id, .KILL) catch {};
            terminate(game.child.id);
            _ = game.child.wait(w.io) catch {};
            game_pid.store(0, .monotonic);
            w.setRecord(.game, null);
            w.gpa.destroy(game);
            return;
        };
        w.game = game;
        started = true;
    }

    /// `.gk-run-NAME-BUILD.EXT` beside the installed binary: this build's private copy, which the game executes. It sits in the
    /// install directory, not under `.gk-dev/run`, because the host resolves the game's files from the executable's directory
    /// (`SDL_GetBasePath`: the asset root `../assets`, files installed beside the binary), and those are the install directory's.
    /// A dotfile, so the installed-file scan never counts it (`skipInstalled`). `copyFile` is atomic and may reflink.
    fn runCopy(w: *Watcher, build: u64) ![]u8 {
        const base = std.fs.path.basename(w.bin);
        const ext = std.fs.path.extension(base);
        const name = try std.fmt.allocPrint(w.gpa, "{s}{s}-{d}{s}", .{ run_prefix, base[0 .. base.len - ext.len], build, ext });
        defer w.gpa.free(name);
        const path = try std.fs.path.join(w.gpa, &.{ std.fs.path.dirname(w.bin) orelse ".", name });
        errdefer w.gpa.free(path);
        try Io.Dir.cwd().copyFile(w.bin, Io.Dir.cwd(), path, w.io, .{});
        return path;
    }

    fn waitGame(w: *Watcher, game: *Game) void {
        const pid: i32 = if (windows) 0 else game.child.id orelse 0;
        const term = game.child.wait(w.io) catch std.process.Child.Term{ .unknown = 0 };
        _ = game_pid.cmpxchgStrong(pid, 0, .monotonic, .monotonic);
        if (pid > 0) w.forgetGame(pid);
        if (game.copy) |c| Io.Dir.cwd().deleteFile(w.io, c) catch {};
        game.term = term;
        game.alive.store(false, .release);
        if (game.stopping.load(.acquire) or game.asked.load(.acquire)) return;
        switch (liveExit(term)) {
            .restarted => w.image_ok.store(true, .release),
            .fresh => {
                w.image_ok.store(false, .release);
                w.fresh_wanted.store(true, .release);
                w.log("the game asked for a fresh World; starting it again without an image", .{});
            },
            .quit => {
                w.image_ok.store(false, .release);
                w.log("game {f}", .{term});
            },
            .crashed => w.log("game {f}", .{term}),
        }
    }
};

/// Ends a Windows process through its handle only; whoever waits on the child reaps it. A no-op elsewhere.
fn terminate(id: ?std.process.Child.Id) void {
    if (!windows) return;
    const handle = id orelse return;
    _ = std.os.windows.ntdll.NtTerminateProcess(handle, @fromBackingInt(@intCast(1)));
}

/// `FILE:LINE:COL: error: MESSAGE` or `error: MESSAGE`; null for every other line (notes, source excerpts, steps).
pub fn parseError(line: []const u8) ?Error {
    const marker = ": error: ";
    if (std.mem.startsWith(u8, line, "error: ")) return generic(line["error: ".len..]);
    const at = std.mem.indexOf(u8, line, marker) orelse return null;
    const message = line[at + marker.len ..];
    const head = line[0..at];
    const col_at = std.mem.lastIndexOfScalar(u8, head, ':') orelse return generic(message);
    const column = std.fmt.parseInt(u32, head[col_at + 1 ..], 10) catch return generic(message);
    const line_at = std.mem.lastIndexOfScalar(u8, head[0..col_at], ':') orelse return generic(message);
    const row = std.fmt.parseInt(u32, head[line_at + 1 .. col_at], 10) catch return generic(message);
    return .{ .file = head[0..line_at], .line = row, .column = column, .message = message };
}

fn generic(message: []const u8) ?Error {
    // The build runner's own framing around a compile failure, not an error of the game.
    if (std.mem.startsWith(u8, message, "the following ")) return null;
    if (std.mem.endsWith(u8, message, " compilation errors") or std.mem.endsWith(u8, message, " compilation error")) return null;
    return .{ .file = "", .line = 0, .column = 0, .message = message };
}

// Build counter ---------------------------------------------------------------------------------------------------

/// A counter above this is a corrupt file, not a count of builds.
const max_build = 1_000_000_000;

/// The counter lives in `.gk-dev/build` so it only goes up across watcher runs; an older status file is the fallback. A value
/// above `max_build` in either file is ignored.
fn loadBuild(io: Io, arena: Allocator, state_dir: []const u8) u64 {
    const cwd = Io.Dir.cwd();
    var best: u64 = 0;
    const counter = std.fs.path.join(arena, &.{ state_dir, "build" }) catch return 0;
    if (cwd.readFileAlloc(io, counter, arena, .limited(64))) |text| {
        best = std.fmt.parseInt(u64, std.mem.trim(u8, text, " \r\n"), 10) catch 0;
        if (best > max_build) best = 0;
    } else |_| {}
    const status = std.fs.path.join(arena, &.{ state_dir, "status.zon" }) catch return best;
    if (cwd.readFileAlloc(io, status, arena, .limited(1 << 20))) |old| {
        const key = ".build = ";
        if (std.mem.indexOf(u8, old, key)) |at| {
            var end = at + key.len;
            while (end < old.len and std.ascii.isDigit(old[end])) end += 1;
            const from_status = std.fmt.parseInt(u64, old[at + key.len .. end], 10) catch 0;
            if (from_status <= max_build) best = @max(best, from_status);
        }
    } else |_| {}
    return best;
}

fn storeBuild(io: Io, state_dir: []const u8, build: u64) !void {
    var path: [std.fs.max_path_bytes]u8 = undefined;
    var tmp: [std.fs.max_path_bytes]u8 = undefined;
    const final = try std.fmt.bufPrint(&path, "{s}{c}build", .{ state_dir, std.fs.path.sep });
    const temp = try std.fmt.bufPrint(&tmp, "{s}.tmp", .{final});
    var number: [24]u8 = undefined;
    const cwd = Io.Dir.cwd();
    try cwd.writeFile(io, .{ .sub_path = temp, .data = try std.fmt.bufPrint(&number, "{d}\n", .{build}) });
    try cwd.rename(temp, cwd, final, io);
}

// Leftovers of a killed watcher ------------------------------------------------------------------------------------

fn parseRecord(line: []const u8) ?Record {
    var it = std.mem.splitScalar(u8, line, ' ');
    const kind = std.meta.stringToEnum(@FieldType(Record, "kind"), it.next() orelse return null) orelse return null;
    const pid = std.fmt.parseInt(i32, it.next() orelse return null, 10) catch return null;
    const start = std.fmt.parseInt(u64, it.next() orelse return null, 10) catch return null;
    const exe = it.rest();
    if (pid <= 1 or exe.len == 0) return null;
    return .{ .kind = kind, .pid = pid, .start = start, .exe = exe };
}

/// /proc files report size 0, so they are read as a stream.
fn readProc(io: Io, gpa: Allocator, path: []const u8, limit: usize) ?[]u8 {
    var file = Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer file.close(io);
    var reader = file.readerStreaming(io, &.{});
    return reader.interface.allocRemaining(gpa, .limited(limit)) catch null;
}

/// `pgrp` and `starttime` of /proc/PID/stat, or null when the process is gone.
/// `state`, `pgrp` and `starttime` of /proc/PID/stat.
const ProcStat = struct { state: u8, pgrp: i32, start: u64 };

/// Null when the process is gone.
fn procStat(io: Io, pid: i32) ?ProcStat {
    if (builtin.os.tag != .linux) return null;
    var path: [32]u8 = undefined;
    const p = std.fmt.bufPrint(&path, "/proc/{d}/stat", .{pid}) catch return null;
    var file = Io.Dir.cwd().openFile(io, p, .{}) catch return null;
    defer file.close(io);
    // One read returns the whole line (the command name is at most 64 bytes).
    var buf: [1024]u8 = undefined;
    const len = file.readStreaming(io, &.{&buf}) catch return null;
    return parseStat(buf[0..len]);
}

fn parseStat(text: []const u8) ?ProcStat {
    // The command name is in parentheses and may hold spaces: the fields start after the last ')'.
    const close = std.mem.lastIndexOfScalar(u8, text, ')') orelse return null;
    var it = std.mem.tokenizeAny(u8, text[close + 1 ..], " \n");
    var field: usize = 0; // 0 is the state, field 3 of the file
    var state: u8 = 0;
    var pgrp: ?i32 = null;
    while (it.next()) |token| : (field += 1) {
        if (field == 0) state = token[0];
        if (field == 2) pgrp = std.fmt.parseInt(i32, token, 10) catch return null;
        if (field == 19) return .{ .state = state, .pgrp = pgrp orelse return null, .start = std.fmt.parseInt(u64, token, 10) catch return null };
    }
    return null;
}

fn procStart(io: Io, pid: i32) u64 {
    return if (procStat(io, pid)) |s| s.start else 0;
}

/// Linux: the pid of a zombie in process group `pgid` other than its leader, or null. In the nested zig's group, once a build
/// summary is printed, every child the build runner waits for is reaped, so a zombie is a compiler process (a `--listen` server)
/// that died and that the runner will only reap at its next update. Elsewhere always null.
fn zombieInGroup(io: Io, pgid: i32) ?i32 {
    if (builtin.os.tag != .linux or pgid <= 0) return null;
    var proc = Io.Dir.cwd().openDir(io, "/proc", .{ .iterate = true }) catch return null;
    defer proc.close(io);
    var it = proc.iterate();
    while (it.next(io) catch return null) |entry| {
        const pid = std.fmt.parseInt(i32, entry.name, 10) catch continue;
        if (pid == pgid) continue;
        const s = procStat(io, pid) orelse continue;
        if (s.pgrp == pgid and s.state == 'Z') return pid;
    }
    return null;
}

/// Deletes the run copies (`run_prefix`) in `dir`: a killed watcher never deleted the ones its games ran from.
fn sweepRunCopies(io: Io, gpa: Allocator, dir_path: []const u8) void {
    var dir = Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |n| gpa.free(n);
        names.deinit(gpa);
    }
    var it = dir.iterate();
    while (it.next(io) catch return) |entry| {
        if (entry.kind != .file or !std.mem.startsWith(u8, entry.name, run_prefix)) continue;
        const copy = gpa.dupe(u8, entry.name) catch return;
        names.append(gpa, copy) catch {
            gpa.free(copy);
            return;
        };
    }
    for (names.items) |name| {
        dir.deleteFile(io, name) catch |err| note("cannot remove {s}: {t}", .{ name, err });
    }
}

fn note(comptime fmt: []const u8, args: anytype) void {
    if (!builtin.is_test) std.debug.print("[gk-dev] " ++ fmt ++ "\n", args);
}

/// The directory of the install tree for `bin_rel`, the BIN argument (relative to `prefix`): its first directory (`dev` for
/// `dev/bin/NAME`), or `prefix` itself for a bare name.
fn installRoot(arena: Allocator, prefix: []const u8, bin_rel: []const u8) ![]const u8 {
    const at = std.mem.indexOfAny(u8, bin_rel, "/\\") orelse return prefix;
    return std.fs.path.join(arena, &.{ prefix, bin_rel[0..at] });
}

/// The game's identity (`BinId`): the binary at `bin` and the `installed` files, paths relative to the install tree `root`. A file
/// that cannot be read makes the identity incomplete (a change). Null when the binary cannot be read.
fn binId(io: Io, root: []const u8, bin: []const u8, installed: []const []const u8) ?BinId {
    const cwd = Io.Dir.cwd();
    var size: u64 = 0;
    const hash = hashFile(io, cwd, bin, &size) orelse return null;
    var id: BinId = .{ .size = size, .hash = hash, .files = 0, .complete = true };
    const dir_path = root;
    var dir = cwd.openDir(io, dir_path, .{}) catch |err| {
        note("cannot open {s}: {t}; taking the game as changed", .{ dir_path, err });
        id.complete = false;
        return id;
    };
    defer dir.close(io);
    for (installed) |path| {
        var h: std.hash.XxHash64 = .init(0);
        h.update(path);
        if (dir.statFile(io, path, .{})) |stat| {
            h.update(std.mem.asBytes(&stat.size));
            h.update(std.mem.asBytes(&stat.mtime.nanoseconds));
            if (stat.size <= small_file) {
                var n: u64 = 0;
                if (hashFile(io, dir, path, &n)) |content| h.update(std.mem.asBytes(&content)) else {
                    note("cannot read {s}/{s}; taking the game as changed", .{ dir_path, path });
                    id.complete = false;
                }
            }
        } else |err| switch (err) {
            error.FileNotFound => h.update("gone"), // removed since the last scan: its own state, compared like any other
            else => {
                note("cannot stat {s}/{s}: {t}; taking the game as changed", .{ dir_path, path, err });
                id.complete = false;
            },
        }
        // A sum, so the order of the entries does not matter.
        id.files +%= h.final();
    }
    return id;
}

/// A file below the dev install tree that is never part of the game: a dotfile (anywhere in the path) or a 16-hex-digit name, the
/// temporary file of Zig's install (`std.Io.File.Atomic`) that a killed install leaves.
fn skipInstalled(path: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, path, "/\\");
    while (it.next()) |part| if (part[0] == '.') return true;
    const base = std.fs.path.basename(path);
    if (base.len != 16) return false;
    for (base) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}

/// Updates `installed` (`Installed`) after a build whose start is at or after `from` (null: no build start was seen, so this
/// build wrote nothing new) and whose summary came at `now`, both wall clock. Entries it cannot read are kept and logged; false
/// then, and the caller takes the next identity as a change.
fn scanInstalled(io: Io, gpa: Allocator, root: []const u8, bin: []const u8, from: ?i96, now: i96, installed: *Installed) bool {
    var complete = true;
    for (installed.values()) |*v| v.seen = false;
    const dir_path = root;
    // The binary's path below the tree, with the separators `walk` reports.
    const base = if (std.mem.startsWith(u8, bin, root) and bin.len > root.len + 1) bin[root.len + 1 ..] else std.fs.path.basename(bin);
    scan: {
        var dir = Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => break :scan, // nothing installed yet
            else => {
                note("cannot open {s}: {t}", .{ dir_path, err });
                complete = false;
                break :scan;
            },
        };
        defer dir.close(io);
        var walker = dir.walk(gpa) catch {
            complete = false;
            break :scan;
        };
        defer walker.deinit();
        while (true) {
            // An error leaves the directory that failed; the walk goes on with the rest.
            const next = walker.next(io) catch |err| {
                note("cannot list an entry below {s}: {t}; taking the game as changed", .{ dir_path, err });
                complete = false;
                continue;
            };
            const entry = next orelse break;
            if (entry.kind != .file or std.mem.eql(u8, entry.path, base) or skipInstalled(entry.path)) continue;
            const known = installed.getPtr(entry.path);
            const stat = entry.dir.statFile(io, entry.basename, .{}) catch |err| {
                if (err == error.FileNotFound) continue; // removed since it was listed: gone, like one not listed
                note("cannot stat {s}/{s}: {t}; taking the game as changed", .{ dir_path, entry.path, err });
                if (known) |k| k.seen = true;
                complete = false;
                continue;
            };
            // The change time alone: the install step copies the source's modification time, which can be in the future.
            // File times come from a coarse kernel clock, up to `save_margin_ns` behind the wall clock.
            const time: i96 = stat.ctime.nanoseconds;
            const by_build = if (from) |f| time >= f - save_margin_ns and time <= now + save_margin_ns else false;
            if (by_build) {
                if (known) |k| {
                    k.* = .{ .time = time };
                } else {
                    const key = gpa.dupe(u8, entry.path) catch {
                        complete = false;
                        continue;
                    };
                    installed.put(gpa, key, .{ .time = time }) catch {
                        gpa.free(key);
                        complete = false;
                    };
                }
            } else if (known) |k| {
                // Unchanged since a build wrote it; one rewritten while no build ran is a runtime file after all.
                if (k.time == time) k.seen = true;
            }
        }
    }
    if (!complete) {
        // A failed walk cannot tell a removed file from one it did not reach: keep them all.
        for (installed.values()) |*v| v.seen = true;
    }
    var i: usize = 0;
    while (i < installed.count()) {
        if (installed.values()[i].seen) {
            i += 1;
            continue;
        }
        const key = installed.keys()[i];
        installed.swapRemoveAt(i);
        gpa.free(key);
    }
    return complete;
}

fn hashFile(io: Io, dir: Io.Dir, path: []const u8, size: *u64) ?u64 {
    var file = dir.openFile(io, path, .{}) catch return null;
    defer file.close(io);
    var buffer: [1 << 16]u8 = undefined;
    var reader = file.readerStreaming(io, &buffer);
    var hash: std.hash.XxHash64 = .init(0);
    size.* = 0;
    while (true) {
        const chunk = reader.interface.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => break,
            error.ReadFailed => return null,
        };
        hash.update(chunk);
        size.* += chunk.len;
        reader.interface.toss(chunk.len);
    }
    return hash.final();
}

/// Identifies this boot: process start times only mean something within one.
fn bootId(io: Io, gpa: Allocator, out: *[64]u8) []const u8 {
    const text = readProc(io, gpa, "/proc/sys/kernel/random/boot_id", 64) orelse return "";
    defer gpa.free(text);
    const id = std.mem.trim(u8, text, " \r\n");
    @memcpy(out[0..id.len], id);
    return out[0..id.len];
}

/// Kills the process groups a killed watcher left behind (`text` is the old lock file). A group is ours only when its leader is
/// still the recorded process: the same pid with the same start time within the same boot, and leading its own group (a reused
/// pid has another start time; the command line cannot be compared, because `zig build` re-executes itself as the cached maker
/// binary). A group whose leader is gone is left alone, since nothing proves its id still means ours. Returns the number of
/// groups killed. Linux only.
fn killLeftovers(io: Io, gpa: Allocator, text: []const u8) u32 {
    if (builtin.os.tag != .linux) return 0;
    var boot_buf: [64]u8 = undefined;
    const boot = bootId(io, gpa, &boot_buf);
    var killed: u32 = 0;
    var same_boot = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (std.mem.startsWith(u8, line, "boot ")) {
            same_boot = boot.len != 0 and std.mem.eql(u8, line["boot ".len..], boot);
            continue;
        }
        if (!same_boot) continue;
        const r = parseRecord(line) orelse continue;
        const leader = procStat(io, r.pid) orelse continue;
        if (leader.start != r.start or leader.pgrp != r.pid) continue;
        posix.kill(-r.pid, .KILL) catch continue;
        killed += 1;
        if (!builtin.is_test) std.debug.print("[gk-dev] killed a leftover {t} (process group {d}) of an earlier watcher\n", .{ r.kind, r.pid });
    }
    return killed;
}

// The nested zig ---------------------------------------------------------------------------------------------------

/// Reads the nested zig's stderr line by line: echoes it, and feeds the parser. It is the only reader: the marker lines and the
/// build summaries arrive on this one pipe, in the order the builds ran.
fn pump(w: *Watcher, file: Io.File) void {
    var buffer: [64 * 1024]u8 = undefined;
    var reader = file.readerStreaming(w.io, &buffer);
    while (true) {
        const line = reader.interface.takeDelimiter('\n') catch |err| switch (err) {
            error.StreamTooLong => blk: {
                const chunk = reader.interface.buffered();
                reader.interface.toss(chunk.len);
                break :blk chunk;
            },
            error.ReadFailed => return,
        } orelse return;
        const text = std.mem.trimEnd(u8, line, "\r");
        if (parseMarkerLine(text)) |ns| {
            w.onMarker(ns);
            continue;
        }
        std.debug.print("{s}\n", .{line});
        w.feed(text) catch |err| w.log("status not written: {t}", .{err});
    }
}

const ZigRun = struct {
    child: std.process.Child,
    exited: std.atomic.Value(bool) = .init(false),
    term: std.process.Child.Term = .{ .unknown = 0 },
};

fn waitZig(w: *Watcher, run: *ZigRun) void {
    run.term = run.child.wait(w.io) catch .{ .unknown = 0 };
    run.exited.store(true, .release);
}

/// Stops the nested zig and its compile servers: SIGTERM to its group, SIGKILL after a grace period. The waiter thread
/// reaps it.
fn stopZig(w: *Watcher, run: *ZigRun) void {
    if (windows) {
        terminate(run.child.id);
    } else {
        const pid = zig_pid.load(.monotonic);
        if (pid > 0 and !run.exited.load(.acquire)) posix.kill(-pid, .TERM) catch {};
        var waited: u32 = 0;
        while (!run.exited.load(.acquire)) : (waited += 10) {
            if (waited == shutdown_grace_ms and pid > 0) posix.kill(-pid, .KILL) catch {};
            w.io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
    }
}

/// The orderly end after SIGINT, SIGTERM or SIGHUP: stops the game, then the nested zig (each SIGTERM, then SIGKILL after
/// `shutdown_grace_ms`), empties the lock file's records and exits. It runs on the main thread, which is also the only one that
/// starts a game, so no spawn is in progress and none follows.
fn shutdown(w: *Watcher, run: ?*ZigRun) noreturn {
    w.log("shutting down", .{});
    w.stopGame(shutdown_grace_ms);
    if (run) |r| stopZig(w, r);
    w.setRecord(.zig, null);
    w.setRecord(.game, null);
    std.process.exit(0);
}

/// When the file last changed: the later of its modification and change times (see `saveTime`); 0 when it is gone.
fn changeTime(w: *Watcher, cwd: Io.Dir, path: []const u8) i96 {
    const stat = cwd.statFile(w.io, path, .{}) catch return 0;
    return statTime(stat);
}

fn statTime(stat: Io.File.Stat) i96 {
    return @max(stat.mtime.nanoseconds, stat.ctime.nanoseconds);
}

fn changed(w: *Watcher, cwd: Io.Dir, files: []const []const u8, before: []const i96) bool {
    for (files, before) |f, t| if (changeTime(w, cwd, f) != t) return true;
    return false;
}

// gk-dev wait -------------------------------------------------------------------------------------------------------

/// The watcher links itself as `STATE/gk-dev` (a copy on Windows), so an agent finds `wait` beside the status it reads.
fn linkSelf(w: *Watcher, arena: Allocator) void {
    const link = std.fs.path.join(arena, &.{ w.state_dir, "gk-dev" }) catch return;
    const exe = std.process.executablePathAlloc(w.io, arena) catch |err| return w.log("cannot link {s}: {t}", .{ link, err });
    const cwd = Io.Dir.cwd();
    if (windows) {
        cwd.copyFile(exe, cwd, link, w.io, .{}) catch |err| w.log("cannot copy {s}: {t}", .{ link, err });
    } else {
        cwd.symLinkAtomic(w.io, exe, link, .{}) catch |err| w.log("cannot link {s}: {t}", .{ link, err });
    }
}

/// The agent rule's `save_time` (docs/dev-loop.md): the newest change time of the files, plus a margin. The change time (ctime),
/// not the modification time: a rename into place (`mv`, `cp -p`, `rsync -a`, tar) keeps an old modification time but sets the
/// change time, which cannot be set backwards. The later of the two is taken, for a platform whose ctime is the creation time. A
/// file that is gone counts by its directory, whose times moved when it was removed. Null when neither exists.
fn saveTime(io: Io, files: []const []const u8) ?i96 {
    const cwd = Io.Dir.cwd();
    var newest: ?i96 = null;
    for (files) |file| {
        const stat = cwd.statFile(io, file, .{}) catch cwd.statFile(io, std.fs.path.dirname(file) orelse ".", .{}) catch return null;
        newest = @max(newest orelse statTime(stat), statTime(stat));
    }
    return (newest orelse return null) + save_margin_ns;
}

/// The agent rule: the published result is the answer for a save at `save_time` when its build began after the save.
fn answers(status: Status, save_time: i96) bool {
    return status.started > save_time and !status.building;
}

const Answer = struct { ok: bool, build: u64, errors: []const Error, started: i64, finished: i64, save_time: i64 };
const NoAnswer = struct { timeout: bool = true, build: u64, building: bool, started: i64, save_time: i64 };

fn readStatus(io: Io, gpa: Allocator, arena: Allocator, path: []const u8) ?Status {
    const text = Io.Dir.cwd().readFileAllocOptions(io, path, gpa, .limited(1 << 20), .of(u8), 0) catch return null;
    defer gpa.free(text);
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    return std.zon.parse.fromSlice(Status, .{ .gpa = gpa, .arena = arena, .source = text, .diagnostics = &diagnostics, .ignore_unknown_fields = true }) catch null;
}

const wait_usage = "usage: gk-dev wait [--status FILE] [--timeout SECONDS] FILE...\n" ++
    "  Waits for the first watcher build that began after the newest save of the FILEs, prints {\"ok\":..,\"build\":..,\"errors\":[..]}\n" ++
    "  and exits 0 (build ok), 1 (build failed) or 2 (timeout, default 120 s).\n";

fn waitMain(init: std.process.Init, argv: []const []const u8) !void {
    const io = init.io;
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    var status_path: ?[]const u8 = null;
    var timeout_s: u64 = 120;
    var files: std.ArrayList([]const u8) = .empty;
    var i: usize = 2;
    while (i < argv.len) : (i += 1) {
        if (std.mem.eql(u8, argv[i], "--status") and i + 1 < argv.len) {
            i += 1;
            status_path = argv[i];
        } else if (std.mem.eql(u8, argv[i], "--timeout") and i + 1 < argv.len) {
            i += 1;
            timeout_s = std.fmt.parseInt(u64, argv[i], 10) catch return fail(wait_usage);
        } else if (std.mem.startsWith(u8, argv[i], "--")) {
            return fail(wait_usage);
        } else try files.append(arena, argv[i]);
    }
    if (files.items.len == 0) return fail(wait_usage);
    // Beside the link the watcher made (`.gk-dev/gk-dev`); `.gk-dev` of the current directory when run by another path.
    const path = status_path orelse blk: {
        const dir = if (std.fs.path.dirname(argv[0])) |d| d else ".gk-dev";
        break :blk try std.fs.path.join(arena, &.{ dir, "status.zon" });
    };
    const save = saveTime(io, files.items) orelse {
        std.debug.print("gk-dev wait: cannot read the modification time of the files or their directory\n", .{});
        std.process.exit(64);
    };
    var no_answer: NoAnswer = .{ .build = 0, .building = false, .started = 0, .save_time = @intCast(save) };
    var waited: u64 = 0;
    while (true) {
        var poll: std.heap.ArenaAllocator = .init(gpa);
        defer poll.deinit();
        if (readStatus(io, gpa, poll.allocator(), path)) |st| {
            if (answers(st, save)) {
                const report: Answer = .{ .ok = st.ok, .build = st.build, .errors = st.errors, .started = st.started, .finished = st.finished, .save_time = @intCast(save) };
                try printJson(io, gpa, report);
                std.process.exit(if (st.ok) 0 else 1);
            }
            no_answer.build = st.build;
            no_answer.building = st.building;
            no_answer.started = st.started;
        }
        if (waited >= timeout_s * 1000) break;
        io.sleep(.fromMilliseconds(20), .awake) catch {};
        waited += 20;
    }
    try printJson(io, gpa, no_answer);
    std.process.exit(2);
}

fn fail(text: []const u8) noreturn {
    std.debug.print("{s}", .{text});
    std.process.exit(64);
}

fn printJson(io: Io, gpa: Allocator, value: anytype) !void {
    var aw: Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try std.json.Stringify.value(value, .{}, &aw.writer);
    try aw.writer.writeByte('\n');
    try Io.File.stdout().writeStreamingAll(io, aw.written());
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const gpa = init.gpa;
    const parent = if (windows) 0 else posix.getppid();
    const argv = try init.minimal.args.toSlice(arena);
    if (argv.len >= 2 and std.mem.eql(u8, argv[1], "wait")) return waitMain(init, argv);
    if (argv.len < 5) {
        std.debug.print("{s}", .{usage});
        std.process.exit(1);
    }
    var clean = false;
    var incremental = true;
    var no_run = false;
    var state_name: []const u8 = ".gk-dev";
    var game_args: []const []const u8 = &.{};
    var i: usize = 5;
    while (i < argv.len) : (i += 1) {
        if (std.mem.eql(u8, argv[i], "--clean")) {
            clean = true;
        } else if (std.mem.eql(u8, argv[i], "--no-incremental")) {
            incremental = false;
        } else if (std.mem.eql(u8, argv[i], "--no-run")) {
            no_run = true;
        } else if (std.mem.eql(u8, argv[i], "--state") and i + 1 < argv.len) {
            i += 1;
            state_name = argv[i];
        } else if (std.mem.eql(u8, argv[i], "--")) {
            game_args = argv[i + 1 ..];
            break;
        } else {
            std.debug.print("gk-dev: unknown argument {s}\n{s}", .{ argv[i], usage });
            std.process.exit(1);
        }
    }

    const root = try Io.Dir.cwd().realPathFileAlloc(io, argv[2], arena);
    const state_dir = try std.fs.path.join(arena, &.{ root, state_name });
    const prefix = try std.fs.path.join(arena, &.{ state_dir, "out" });
    var w: Watcher = .{
        .io = io,
        .gpa = gpa,
        .zig = argv[1],
        .root = root,
        .step = argv[3],
        .state_dir = state_dir,
        .prefix = prefix,
        .bin = try std.fs.path.join(arena, &.{ prefix, argv[4] }),
        .install_dir = try installRoot(arena, prefix, argv[4]),
        .status_path = try std.fs.path.join(arena, &.{ state_dir, "status.zon" }),
        .status_tmp = try std.fs.path.join(arena, &.{ state_dir, "status.zon.tmp" }),
        .game_args = game_args,
        .no_run = no_run,
    };

    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, state_dir);
    // One watcher per worktree: the lock goes away with the process, however it ends.
    const lock_path = try std.fs.path.join(arena, &.{ state_dir, "watcher.lock" });
    w.lock_file = try cwd.createFile(io, lock_path, .{ .truncate = false, .read = true });
    if (!try w.lock_file.tryLock(io, .exclusive)) {
        std.debug.print("gk-dev: another watcher already runs in {s}; stop it first\n", .{root});
        std.process.exit(1);
    }
    // The lock file lists the children of the watcher that held it before; if that one was killed, they may still run.
    var old: [4096]u8 = undefined;
    const old_len = w.lock_file.readPositionalAll(io, &old, 0) catch 0;
    _ = killLeftovers(io, gpa, old[0..old_len]);
    w.lock_file.setLength(io, 0) catch {};

    // Build numbers only go up: the previous run's status stays in place and its number is the floor.
    w.build = loadBuild(io, arena, state_dir);
    // The first build is the one in flight; it starts after the watcher did.
    w.phase.started = @intCast(Io.Clock.real.now(io).nanoseconds);
    if (clean) {
        w.log("clean: discarding {s}/cache and out; the next build compiles the dev profile from nothing", .{state_dir});
        inline for (.{ "cache", "out" }) |sub| {
            const path = try std.fs.path.join(arena, &.{ state_dir, sub });
            cwd.deleteTree(io, path) catch |err| w.log("cannot remove {s}: {t}", .{ path, err });
        }
    }
    // Copies a killed watcher left (its games were killed above, or are gone), and the folder older versions used.
    sweepRunCopies(io, gpa, std.fs.path.dirname(w.bin) orelse ".");
    cwd.deleteTree(io, try std.fs.path.join(arena, &.{ state_dir, "run" })) catch {};

    if (!windows) {
        const act: posix.Sigaction = .{
            .handler = .{ .handler = onSignal },
            .mask = posix.sigemptyset(),
            .flags = 0,
        };
        inline for (.{ posix.SIG.INT, posix.SIG.TERM, posix.SIG.HUP }) |sig| posix.sigaction(sig, &act, null);
        // `zig build dev` (our parent) killed without a signal to us must not leave a watcher and a game behind.
        if (builtin.os.tag == .linux) {
            _ = std.os.linux.prctl(@backingInt(std.os.linux.PR.SET_PDEATHSIG), @backingInt(posix.SIG.TERM), 0, 0, 0);
            if (posix.getppid() != parent) shutdown_requested.store(true, .release);
        }
    }

    linkSelf(&w, arena);
    // The marker steps of the nested build print only when they find this key: a build outside the watcher, or another game's
    // marker, stays silent.
    var env = try init.environ_map.clone(arena);
    try env.put("GK_DEV_MARK", state_dir);
    // The game finds the status file by this variable (host/src/devtools/build_status.zig); the marker key stays with the build.
    var game_env = try init.environ_map.clone(arena);
    try game_env.put("GK_DEV_STATUS", w.status_path);
    // Live restart with state: a restart-capable game writes its image here and announces itself beside it.
    const restart_dir = try std.fs.path.join(arena, &.{ state_dir, "restart" });
    cwd.createDirPath(io, restart_dir) catch |err| w.log("cannot create {s}: {t}", .{ restart_dir, err });
    const game_name = blk: {
        const base = std.fs.path.basename(w.bin);
        break :blk base[0 .. base.len - std.fs.path.extension(base).len];
    };
    w.image_path = try std.fs.path.join(arena, &.{ restart_dir, try std.fmt.allocPrint(arena, "{s}.gkimg", .{game_name}) });
    w.live_path = try std.fs.path.join(arena, &.{ restart_dir, try std.fmt.allocPrint(arena, "{s}.live", .{game_name}) });
    try game_env.put("GK_DEV_IMAGE", w.image_path);
    w.game_env = &game_env;

    const cache = try std.fs.path.join(arena, &.{ state_dir, "cache" });
    const nested = [_][]const u8{
        w.zig,                                                    "build",
        w.step,                                                   "--watch",
        if (incremental) "-fincremental" else "-fno-incremental", "--color",
        "off",                                                    "--summary",
        "line",                                                   "--prefix",
        prefix,                                                   "--cache-dir",
        cache,
    };
    // Zig 0.17.1's --watch does not reconfigure when build.zig changes (measured; docs/dev-loop.md "build.zig edits"), and if it
    // did, the build-start marker would print only after the new configuration was read, pairing a build.zig saved during the
    // reconfigure with a build that read the old one. The watcher polls these and restarts the nested zig, stamping the restarted
    // build's start before the spawn. A reconfigure would kill the compiler processes too, so the restart costs no more.
    const build_files = [_][]const u8{
        try std.fs.path.join(arena, &.{ root, "build.zig" }),
        try std.fs.path.join(arena, &.{ root, "build.zig.zon" }),
    };
    w.log("watching {s} (step {s}); status in {s}", .{ root, w.step, w.status_path });
    w.mutex.lockUncancelable(io);
    w.writeStatus() catch |err| w.log("status not written: {t}", .{err});
    w.mutex.unlock(io);
    while (true) {
        var before: [build_files.len]i96 = undefined;
        for (build_files, &before) |f, *t| t.* = changeTime(&w, cwd, f);
        w.build_files = build_files;
        w.build_before = before;
        if (shutdown_requested.load(.acquire)) shutdown(&w, null);
        // A request from the old nested zig's builds is served by this spawn.
        restart_requested.store(false, .release);
        // The old nested zig and its threads are gone (or there was none): the build this one runs starts after this instant.
        w.stampSpawn();
        var run: ZigRun = .{ .child = try std.process.spawn(io, .{
            .argv = &nested,
            .environ_map = &env,
            .cwd = .{ .path = root },
            .pgid = if (comptime windows) null else 0,
            .stdin = .ignore,
            .stderr = .pipe,
        }) };
        if (!windows) if (run.child.id) |id| {
            zig_pid.store(id, .monotonic);
            w.setRecord(.zig, .{ .kind = .zig, .pid = id, .start = procStart(io, id), .exe = w.zig });
        };
        const pump_thread = try std.Thread.spawn(.{}, pump, .{ &w, run.child.stderr.? });
        const wait_thread = try std.Thread.spawn(.{}, waitZig, .{ &w, &run });
        var restart = false;
        var tick: u32 = 0;
        while (!run.exited.load(.acquire)) : (tick +%= 1) {
            w.io.sleep(.fromMilliseconds(tick_ms), .awake) catch {};
            if (shutdown_requested.load(.acquire)) shutdown(&w, &run);
            w.launchIfChanged();
            w.relaunchFresh();
            if (restart) continue;
            const due = restart_at.load(.acquire);
            if (restart_requested.load(.acquire)) {
                // `finishDead` or `dropStale` logged the reason.
            } else if (due != 0 and awakeMs(io) >= due) {
                w.log("restarting the nested build after the back-off", .{});
            } else if (tick % (poll_ms / tick_ms) == 0 and changed(&w, cwd, &build_files, &before)) {
                w.log("build.zig or build.zig.zon changed; restarting the nested build", .{});
                w.resetCrashes();
            } else continue;
            restart = true;
            w.publishBuilding();
            stopZig(&w, &run);
        }
        wait_thread.join();
        pump_thread.join();
        zig_pid.store(0, .monotonic);
        w.setRecord(.zig, null);
        // A build that ended just before the nested zig did may still want its game.
        w.launchIfChanged();
        if (restart) {
            w.clearPending();
            continue;
        }

        // The nested zig ended by itself. One that had watched (printed a build summary) or that a signal ended crashed: Zig
        // 0.17.1's build runner can panic when a compiler process dies under it. It is restarted at once the first time, then with
        // a back-off (`finishCrashed`); a change of build.zig or build.zig.zon restarts it at once. While it is down nothing
        // watches the sources, so an edit is built when the back-off ends.
        const text = try std.fmt.allocPrint(gpa, "zig build {f}", .{run.term});
        defer gpa.free(text);
        w.mutex.lockUncancelable(io);
        const watched = w.summaries != 0;
        w.mutex.unlock(io);
        if (watched or run.term == .signal) {
            const delay = w.finishCrashed(text);
            var waited: u32 = 0;
            while (waited < delay) : (waited += poll_ms) {
                if (changed(&w, cwd, &build_files, &before)) {
                    w.log("build.zig or build.zig.zon changed; restarting the nested build", .{});
                    w.resetCrashes();
                    break;
                }
                w.io.sleep(.fromMilliseconds(poll_ms), .awake) catch {};
                if (shutdown_requested.load(.acquire)) shutdown(&w, null);
            }
            continue;
        }

        // The build runner exits instead of watching when build.zig itself does not compile. Report it as a failed build, then
        // retry when a build file changes or 15 s after the exit.
        w.mutex.lockUncancelable(io);
        const errors = if (w.pending.items.len != 0) w.pending.items else &[_]Error{.{ .file = "", .line = 0, .column = 0, .message = text }};
        w.phase.onFinish();
        if (w.last_failure == null or !std.mem.eql(u8, w.last_failure.?, errors[0].message)) {
            w.publish(errors, false);
            w.log("build {d} failed: the nested build ended before it watched ({s}); retrying when build.zig changes or in 15 s", .{ w.build, text });
            if (w.last_failure) |prev| gpa.free(prev);
            w.last_failure = try gpa.dupe(u8, errors[0].message);
        } else w.writeStatus() catch |err| w.log("status not written: {t}", .{err});
        w.mutex.unlock(io);
        w.clearPending();
        var waited: u32 = 0;
        while (waited < 15000 and !changed(&w, cwd, &build_files, &before)) : (waited += poll_ms) {
            w.io.sleep(.fromMilliseconds(poll_ms), .awake) catch {};
            if (shutdown_requested.load(.acquire)) shutdown(&w, null);
        }
        w.publishBuilding();
    }
}

test "a marker line parses, anything else does not" {
    try std.testing.expectEqual(@as(?i64, 1796037883462388463), parseMarkerLine("gk-dev-mark 1796037883462388463"));
    try std.testing.expectEqual(@as(?i64, 5), parseMarkerLine("gk-dev-mark 5\r"));
    try std.testing.expectEqual(@as(?i64, null), parseMarkerLine("gk-dev-mark"));
    try std.testing.expectEqual(@as(?i64, null), parseMarkerLine("gk-dev-mark x"));
    try std.testing.expectEqual(@as(?i64, null), parseMarkerLine("Build Summary: 3/3 steps succeeded"));
}

test "a result takes the start of the build that ran, and a build without a marker keeps the old one" {
    var p: Phase = .{};
    // The first build of a nested zig: the spawn stamp bounds it; its marker is the better bound.
    p.onSpawn(100);
    try std.testing.expect(p.building);
    try std.testing.expect(!p.onMarker(200)); // already building: nothing new to publish
    p.onFinish();
    try std.testing.expect(!p.building);
    try std.testing.expectEqual(@as(i64, 200), p.started);
    // A marker while idle turns `building` on; `started` stays until the result.
    try std.testing.expect(p.onMarker(300));
    try std.testing.expect(p.building);
    try std.testing.expectEqual(@as(i64, 200), p.started);
    p.onFinish();
    try std.testing.expectEqual(@as(i64, 300), p.started);
    // A build that ran no marker (nothing it reads changed) is published with the old start: an agent that saved after 300 waits.
    p.onFinish();
    try std.testing.expect(!p.building);
    try std.testing.expectEqual(@as(i64, 300), p.started);
    // Two markers in one build: the older one is the safe bound.
    _ = p.onMarker(500);
    _ = p.onMarker(450);
    p.onFinish();
    try std.testing.expectEqual(@as(i64, 450), p.started);
}

test "a spawn stamp bounds a build without a marker and drops what the old nested zig left" {
    var p: Phase = .{ .started = 100, .building = false };
    _ = p.onMarker(400); // a build of the old nested zig that never ended
    p.onSpawn(250);
    try std.testing.expect(p.building);
    // The new nested zig's first build ends without any marker (build.zig did not compile, or nothing was watched).
    p.onFinish();
    try std.testing.expect(!p.building);
    try std.testing.expectEqual(@as(i64, 250), p.started);
}

test "the agent rule needs a start after the save and no build in flight" {
    const base: Status = .{ .build = 1, .ok = true, .errors = &.{}, .bin = "", .finished = 0, .started = 1000, .building = false };
    try std.testing.expect(answers(base, 999));
    try std.testing.expect(!answers(base, 1000)); // began at the save: it may have missed it
    var flying = base;
    flying.building = true;
    try std.testing.expect(!answers(flying, 0));
}

test "save_time is the newest change time of the files plus the margin" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const gpa = std.testing.allocator;
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = "1" });
    const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir);
    const a = try std.fs.path.join(gpa, &.{ dir, "a.zig" });
    defer gpa.free(a);
    const gone = try std.fs.path.join(gpa, &.{ dir, "gone.zig" });
    defer gpa.free(gone);
    const stat = try Io.Dir.cwd().statFile(io, a, .{});
    try std.testing.expectEqual(statTime(stat) + save_margin_ns, saveTime(io, &.{a}).?);
    // A removed file counts by its directory; the newest file decides.
    const dir_stat = try Io.Dir.cwd().statFile(io, dir, .{});
    try std.testing.expectEqual(@max(statTime(stat), statTime(dir_stat)) + save_margin_ns, saveTime(io, &.{ a, gone }).?);
    try std.testing.expect(saveTime(io, &.{"/nonexistent-gk-dev/x.zig"}) == null);
    // A file renamed into place with an old modification time (`mv`, `cp -p`) counts from the rename.
    try tmp.dir.writeFile(io, .{ .sub_path = "old.zig", .data = "2" });
    const old = try std.fs.path.join(gpa, &.{ dir, "old.zig" });
    defer gpa.free(old);
    try setMtime(io, tmp.dir, "old.zig", .{ .nanoseconds = 1_000_000_000 });
    try Io.Dir.cwd().rename(old, Io.Dir.cwd(), a, io);
    const moved = try Io.Dir.cwd().statFile(io, a, .{});
    try std.testing.expectEqual(@as(i96, 1_000_000_000), moved.mtime.nanoseconds);
    try std.testing.expect(saveTime(io, &.{a}).? >= stat.mtime.nanoseconds + save_margin_ns);
}

fn setMtime(io: Io, dir: Io.Dir, path: []const u8, time: Io.Timestamp) !void {
    var file = try dir.openFile(io, path, .{ .mode = .read_write });
    defer file.close(io);
    try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = time } });
}

test "a /proc stat line parses" {
    const s = parseStat("1234 (zig build (x)) Z 1 1200 1200 0 -1 4194304 0 0 0 0 0 0 0 0 20 0 1 0 98765 0 0\n").?;
    try std.testing.expectEqual(@as(u8, 'Z'), s.state);
    try std.testing.expectEqual(@as(i32, 1200), s.pgrp);
    try std.testing.expectEqual(@as(u64, 98765), s.start);
    try std.testing.expect(parseStat("garbage") == null);
}

test "a dead child in the nested zig's group is found" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    // The shell starts a short child and replaces itself with a sleep that never reaps it: a zombie in the group.
    var leader = try std.process.spawn(io, .{ .argv = &.{ "sh", "-c", "sleep 0 & exec sleep 60" }, .pgid = 0, .stdin = .ignore });
    const pgid = leader.id.?;
    defer if (leader.id != null) leader.kill(io);
    var found: ?i32 = null;
    var tries: u32 = 0;
    while (found == null and tries < 200) : (tries += 1) {
        found = zombieInGroup(io, pgid);
        if (found == null) try io.sleep(.fromMilliseconds(10), .awake);
    }
    try std.testing.expect(found != null and found.? != pgid);
    // Without one there is none, and a group that does not exist has none.
    var quiet = try std.process.spawn(io, .{ .argv = &.{ "sleep", "60" }, .pgid = 0, .stdin = .ignore });
    defer if (quiet.id != null) quiet.kill(io);
    try std.testing.expect(zombieInGroup(io, quiet.id.?) == null);
    try std.testing.expect(zombieInGroup(io, 0) == null);
}

test "the game's identity covers the binary and the files installed beside it" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "game", .data = "binary v1" });
    try tmp.dir.createDirPath(io, "fixture");
    try tmp.dir.writeFile(io, .{ .sub_path = "fixture/message.txt", .data = "hello" });
    const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir);
    const bin = try std.fs.path.join(gpa, &.{ dir, "game" });
    defer gpa.free(bin);
    const files = [_][]const u8{"fixture/message.txt"};
    const a = binId(io, dir, bin, &files).?;
    try std.testing.expectEqual(@as(u64, 9), a.size);
    try std.testing.expect(a.complete);
    try std.testing.expect(std.meta.eql(a, binId(io, dir, bin, &files).?));
    // An asset with new content (and the same size and modification time) is a new version of the game.
    const before = try tmp.dir.statFile(io, "fixture/message.txt", .{});
    try tmp.dir.writeFile(io, .{ .sub_path = "fixture/message.txt", .data = "howdy" });
    try setMtime(io, tmp.dir, "fixture/message.txt", before.mtime);
    const b = binId(io, dir, bin, &files).?;
    try std.testing.expectEqual(a.hash, b.hash);
    try std.testing.expect(a.files != b.files);
    // A file that is not installed does not count.
    try tmp.dir.writeFile(io, .{ .sub_path = "save.dat", .data = "runtime" });
    try std.testing.expect(std.meta.eql(b, binId(io, dir, bin, &files).?));
    // So is a new binary; a missing binary has no identity.
    try tmp.dir.writeFile(io, .{ .sub_path = "game", .data = "binary v2" });
    try std.testing.expect(binId(io, dir, bin, &files).?.hash != b.hash);
    try tmp.dir.deleteFile(io, "game");
    try std.testing.expect(binId(io, dir, bin, &files) == null);
}

test "a file hash tells apart one changed byte that Wyhash forgets" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // Two inputs one byte apart (byte 32, lane 2 of the first 48-byte block); a later block holds Wyhash's secret[3] at
    // offset 32, which wipes lane 2's state.
    var a: [48 * 4]u8 = @splat(0);
    std.mem.writeInt(u64, a[48 * 2 + 32 ..][0..8], 0x589965cc75374cc3, .little);
    var b = a;
    a[32] = 1;
    b[32] = 2;
    try std.testing.expectEqual(std.hash.Wyhash.hash(0, &a), std.hash.Wyhash.hash(0, &b));
    var hashes: [2]u64 = undefined;
    for ([_][]const u8{ &a, &b }, &hashes) |data, *h| {
        try tmp.dir.writeFile(io, .{ .sub_path = "bin", .data = data });
        var size: u64 = 0;
        h.* = hashFile(io, tmp.dir, "bin", &size).?;
        try std.testing.expectEqual(@as(u64, data.len), size);
        // The streamed hash is the hash of the whole content.
        try std.testing.expectEqual(std.hash.XxHash64.hash(0, data), h.*);
    }
    try std.testing.expect(hashes[0] != hashes[1]);
}

test "only files a build wrote count as installed" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var installed: Installed = .empty;
    defer {
        for (installed.keys()) |k| gpa.free(k);
        installed.deinit(gpa);
    }
    const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir);
    const bin = try std.fs.path.join(gpa, &.{ dir, "game" });
    defer gpa.free(bin);
    const now = struct {
        fn f() i96 {
            return Io.Clock.real.now(std.testing.io).nanoseconds;
        }
    }.f;
    // Before any build: nothing is installed yet, and there is no directory either.
    try std.testing.expect(scanInstalled(io, gpa, "/nonexistent-gk-dev", "/nonexistent-gk-dev/game", now(), now(), &installed));
    // A build writes the binary, an asset, a dotfile and a temporary file of a killed install.
    const start = now();
    try tmp.dir.writeFile(io, .{ .sub_path = "game", .data = "binary" });
    try tmp.dir.createDirPath(io, "data");
    try tmp.dir.writeFile(io, .{ .sub_path = "data/message.txt", .data = "hello" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".hidden", .data = "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = "0123456789abcdef", .data = "" });
    try std.testing.expect(scanInstalled(io, gpa, dir, bin, start, now(), &installed));
    try std.testing.expectEqual(@as(usize, 1), installed.count());
    try std.testing.expect(installed.contains("data/message.txt"));
    // The game writes beside its exe while no build runs; a build without a start writes nothing new.
    try tmp.dir.writeFile(io, .{ .sub_path = "save.dat", .data = "runtime" });
    try std.testing.expect(scanInstalled(io, gpa, dir, bin, null, now(), &installed));
    try std.testing.expectEqual(@as(usize, 1), installed.count());
    // A build that runs after the write does not take it either: it was written before the build began.
    try io.sleep(.fromMilliseconds(30), .awake);
    try std.testing.expect(scanInstalled(io, gpa, dir, bin, now(), now(), &installed));
    try std.testing.expectEqual(@as(usize, 1), installed.count());
    // An installed file rewritten while no build ran is a runtime file after all; a removed one is gone.
    try io.sleep(.fromMilliseconds(30), .awake);
    try tmp.dir.writeFile(io, .{ .sub_path = "data/message.txt", .data = "edited" });
    try std.testing.expect(scanInstalled(io, gpa, dir, bin, null, now(), &installed));
    try std.testing.expectEqual(@as(usize, 0), installed.count());
    const again = now();
    try tmp.dir.writeFile(io, .{ .sub_path = "data/message.txt", .data = "hello" });
    try std.testing.expect(scanInstalled(io, gpa, dir, bin, again, now(), &installed));
    try std.testing.expectEqual(@as(usize, 1), installed.count());
    try tmp.dir.deleteFile(io, "data/message.txt");
    try std.testing.expect(scanInstalled(io, gpa, dir, bin, null, now(), &installed));
    try std.testing.expectEqual(@as(usize, 0), installed.count());
    try std.testing.expect(skipInstalled("a/.cache/x"));
    try std.testing.expect(!skipInstalled("0123456789abcdeg"));
    try std.testing.expect(!skipInstalled("message.txt"));
}

test "a crash restarts at once only the first time, then backs off up to two minutes" {
    var c: Crashes = .{};
    const expected = [_]u32{ 0, 15_000, 30_000, 60_000, 120_000, 120_000, 120_000 };
    for (expected) |ms| try std.testing.expectEqual(ms, c.onCrash());
    // A build that runs, an edit or a build file change resets it.
    c.reset();
    try std.testing.expectEqual(@as(u32, 0), c.onCrash());
    try std.testing.expectEqual(@as(u32, 15_000), c.onCrash());
    c.count = std.math.maxInt(u32);
    try std.testing.expectEqual(@as(u32, 120_000), c.onCrash());
}

test "parseError reads located and bare errors, skips framing" {
    const e = parseError("src/game.zig:12:5: error: use of undeclared identifier 'x'").?;
    try std.testing.expectEqualStrings("src/game.zig", e.file);
    try std.testing.expectEqual(@as(u32, 12), e.line);
    try std.testing.expectEqual(@as(u32, 5), e.column);
    try std.testing.expectEqualStrings("use of undeclared identifier 'x'", e.message);
    const bare = parseError("error: unable to find 'x'").?;
    try std.testing.expectEqualStrings("", bare.file);
    try std.testing.expectEqual(@as(?Error, null), parseError("src/a.zig:1:1: note: declared here"));
    try std.testing.expectEqual(@as(?Error, null), parseError("error: the following command failed with 1 compilation errors:"));
    try std.testing.expectEqual(@as(?Error, null), parseError("    const y = x;"));
}

test "the build counter survives a restart and never drops below the old status" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqual(@as(u64, 0), loadBuild(io, arena, dir));
    try storeBuild(io, dir, 41);
    try std.testing.expectEqual(@as(u64, 41), loadBuild(io, arena, dir));
    try storeBuild(io, dir, 42);
    try std.testing.expectEqual(@as(u64, 42), loadBuild(io, arena, dir));
    // A status file ahead of the counter (an older watcher's) is the floor.
    try tmp.dir.writeFile(io, .{ .sub_path = "status.zon", .data = ".{ .build = 50, .ok = true }\n" });
    try std.testing.expectEqual(@as(u64, 50), loadBuild(io, arena, dir));
    // An absurd counter is ignored; the status is the floor again.
    try tmp.dir.writeFile(io, .{ .sub_path = "build", .data = "99999999999999\n" });
    try std.testing.expectEqual(@as(u64, 50), loadBuild(io, arena, dir));
}

test "records parse" {
    const r = parseRecord("zig 1234 99887 /opt/zig dir/zig").?;
    try std.testing.expectEqual(@as(i32, 1234), r.pid);
    try std.testing.expectEqual(@as(u64, 99887), r.start);
    try std.testing.expectEqualStrings("/opt/zig dir/zig", r.exe);
    try std.testing.expect(parseRecord("game x 1 /a") == null);
    try std.testing.expect(parseRecord("game 1 1 /a") == null);
    try std.testing.expect(parseRecord("") == null);
}

test "leftover groups of a killed watcher are killed, reused pids are not" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var sleeper = try std.process.spawn(io, .{
        .argv = &.{ "sleep", "60" },
        .pgid = 0,
        .stdin = .ignore,
    });
    const pid = sleeper.id.?;
    defer if (sleeper.id != null) sleeper.kill(io);
    const start = procStart(io, pid);
    try std.testing.expect(start != 0);

    var boot_buf: [64]u8 = undefined;
    const boot = bootId(io, gpa, &boot_buf);
    try std.testing.expect(boot.len != 0);

    // The same pid with another start time is a reused pid: left alone.
    const stale = try std.fmt.allocPrint(gpa, "boot {s}\ngame {d} {d} sleep\n", .{ boot, pid, start + 1 });
    defer gpa.free(stale);
    try std.testing.expectEqual(@as(u32, 0), killLeftovers(io, gpa, stale));
    try std.testing.expect(procStat(io, pid) != null);
    // A record from another boot (or without a boot line) is never trusted.
    const other_boot = try std.fmt.allocPrint(gpa, "boot not-this-one\nzig {d} {d} sleep\n", .{ pid, start });
    defer gpa.free(other_boot);
    try std.testing.expectEqual(@as(u32, 0), killLeftovers(io, gpa, other_boot));
    const no_boot = try std.fmt.allocPrint(gpa, "zig {d} {d} sleep\n", .{ pid, start });
    defer gpa.free(no_boot);
    try std.testing.expectEqual(@as(u32, 0), killLeftovers(io, gpa, no_boot));
    try std.testing.expect(procStat(io, pid) != null);

    const text = try std.fmt.allocPrint(gpa, "boot {s}\ngarbage\nzig {d} {d} sleep\n", .{ boot, pid, start });
    defer gpa.free(text);
    try std.testing.expectEqual(@as(u32, 1), killLeftovers(io, gpa, text));
    const term = try sleeper.wait(io);
    try std.testing.expect(term == .signal and term.signal == .KILL);
    // A group whose leader is gone is never killed, even with members left; a process that does not lead its group neither.
    var shell = try std.process.spawn(io, .{
        .argv = &.{ "sh", "-c", "sleep 60 & exit 0" },
        .pgid = 0,
        .stdin = .ignore,
    });
    const shell_pid = shell.id.?;
    const shell_start = procStart(io, shell_pid);
    _ = try shell.wait(io);
    defer posix.kill(-shell_pid, .KILL) catch {};
    const orphaned = try std.fmt.allocPrint(gpa, "boot {s}\ngame {d} {d} sleep\n", .{ boot, shell_pid, shell_start });
    defer gpa.free(orphaned);
    try std.testing.expectEqual(@as(u32, 0), killLeftovers(io, gpa, orphaned));

    var member = try std.process.spawn(io, .{ .argv = &.{ "sleep", "60" }, .stdin = .ignore });
    defer if (member.id != null) member.kill(io);
    const member_pid = member.id.?;
    const not_leader = try std.fmt.allocPrint(gpa, "boot {s}\ngame {d} {d} sleep\n", .{ boot, member_pid, procStart(io, member_pid) });
    defer gpa.free(not_leader);
    try std.testing.expectEqual(@as(u32, 0), killLeftovers(io, gpa, not_leader));
    try std.testing.expect(procStat(io, member_pid) != null);
}

test "a restored game that has not announced: its image is reused, past the start window as maybe stale" {
    try std.testing.expectEqual(Reuse.current, reuseRestored(true, true, 0));
    try std.testing.expectEqual(Reuse.current, reuseRestored(true, true, restart_wait_ms - 1));
    try std.testing.expectEqual(Reuse.maybe_stale, reuseRestored(true, true, restart_wait_ms));
    try std.testing.expectEqual(Reuse.maybe_stale, reuseRestored(true, true, 60_000));
    try std.testing.expectEqual(Reuse.none, reuseRestored(false, true, 0));
    try std.testing.expectEqual(Reuse.none, reuseRestored(true, false, 0));
}

test "an image counts as new when its identity changed, whatever its timestamp" {
    const old: ImageId = .{ .inode = 10, .size = 100, .mtime = 5_000 };
    try std.testing.expect(!imageChanged(old, old));
    try std.testing.expect(!imageChanged(old, null));
    try std.testing.expect(!imageChanged(null, null));
    try std.testing.expect(imageChanged(null, old));
    // Renamed into place with the same size and a timestamp that did not move (coarse, or a clock step back).
    try std.testing.expect(imageChanged(old, .{ .inode = 11, .size = 100, .mtime = 5_000 }));
    try std.testing.expect(imageChanged(old, .{ .inode = 11, .size = 100, .mtime = 4_000 }));
}

test "a live restart: the announce line names the build, and a game's exit code says what it did" {
    try std.testing.expectEqual(@as(?u64, 12), liveBuild("build 12\n"));
    try std.testing.expectEqual(@as(?u64, 3), liveBuild("  build 3"));
    try std.testing.expectEqual(@as(?u64, null), liveBuild("build"));
    try std.testing.expectEqual(@as(?u64, null), liveBuild("build x"));
    try std.testing.expectEqual(@as(?u64, null), liveBuild(""));
    try std.testing.expectEqual(@as(?u64, 13), liveRestarted("restarted 13\n"));
    try std.testing.expectEqual(@as(?u64, null), liveRestarted("build 13\n"));
    try std.testing.expectEqual(@as(?u64, null), liveBuild("restarted 13\n"));
    try std.testing.expectEqual(LiveExit.restarted, liveExit(.{ .exited = exit_restart }));
    try std.testing.expectEqual(LiveExit.fresh, liveExit(.{ .exited = exit_fresh }));
    try std.testing.expectEqual(LiveExit.quit, liveExit(.{ .exited = 0 }));
    try std.testing.expectEqual(LiveExit.crashed, liveExit(.{ .exited = 1 }));
    try std.testing.expectEqual(LiveExit.crashed, liveExit(.{ .unknown = 0 }));
}

test "the status carries the restart build before building, and an older status without it still parses" {
    const gpa = std.testing.allocator;
    var aw: Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try std.zon.stringify.serialize(Status{ .build = 4, .ok = true, .errors = &.{}, .bin = "/b", .finished = 1, .started = 2, .restart = 4, .building = false }, .{}, &aw.writer);
    const text = aw.written();
    try std.testing.expect(std.mem.indexOf(u8, text, ".restart = 4").? < std.mem.indexOf(u8, text, ".building").?);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const old = ".{ .build = 3, .ok = true, .errors = .{}, .bin = \"/b\", .finished = 1, .started = 2, .building = false }";
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const parsed = try std.zon.parse.fromSlice(Status, .{ .gpa = gpa, .arena = arena_state.allocator(), .source = old, .diagnostics = &diagnostics, .ignore_unknown_fields = true });
    try std.testing.expectEqual(@as(u64, 0), parsed.restart);
}

test "a run copy sits beside the install path, never counts as installed, and the start sweep removes it" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir);
    const bin = try std.fs.path.join(gpa, &.{ dir, "game" });
    defer gpa.free(bin);
    try tmp.dir.writeFile(io, .{ .sub_path = "game", .data = "binary", .flags = .{ .permissions = .executable_file } });
    var w: Watcher = .{ .io = io, .gpa = gpa, .zig = "zig", .root = dir, .step = "dev-build", .state_dir = dir, .prefix = dir, .bin = bin, .install_dir = dir, .status_path = "", .status_tmp = "", .game_args = &.{} };
    const copy = try w.runCopy(7);
    defer gpa.free(copy);
    try std.testing.expect(!std.mem.eql(u8, copy, bin));
    try std.testing.expectEqualStrings(dir, std.fs.path.dirname(copy).?);
    try std.testing.expectEqualStrings(".gk-run-game-7", std.fs.path.basename(copy));
    try std.testing.expect(skipInstalled(std.fs.path.basename(copy)));
    var content: [16]u8 = undefined;
    try std.testing.expectEqualStrings("binary", try tmp.dir.readFile(io, ".gk-run-game-7", &content));
    try tmp.dir.writeFile(io, .{ .sub_path = ".gk-run-game-8", .data = "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = "keep.txt", .data = "x" });
    sweepRunCopies(io, gpa, dir);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, ".gk-run-game-7", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, ".gk-run-game-8", .{}));
    try tmp.dir.access(io, "game", .{});
    try tmp.dir.access(io, "keep.txt", .{});
}

test "the install tree is the first directory of BIN" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("/p/dev", try installRoot(arena, "/p", "dev/bin/game"));
    try std.testing.expectEqualStrings("/p/bin", try installRoot(arena, "/p", "bin/live"));
    try std.testing.expectEqualStrings("/p", try installRoot(arena, "/p", "game"));
}

test "a change of a pack under dev/assets changes the game's identity, and a run copy does not" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var installed: Installed = .empty;
    defer {
        for (installed.keys()) |k| gpa.free(k);
        installed.deinit(gpa);
    }
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const now = struct {
        fn f() i96 {
            return Io.Clock.real.now(std.testing.io).nanoseconds;
        }
    }.f;
    const build = struct {
        /// One build: it writes the binary and the pack, then the watcher scans and takes the identity.
        fn run(t: anytype, installed_: *Installed, pack: ?[]const u8) !BinId {
            const start = now();
            if (pack) |bytes| {
                try t.dir.createDirPath(io, "bin");
                try t.dir.createDirPath(io, "assets");
                try t.dir.writeFile(io, .{ .sub_path = "bin/game", .data = "binary" });
                try t.dir.writeFile(io, .{ .sub_path = "assets/main.gkpack", .data = bytes });
            }
            const root_path = try t.dir.realPathFileAlloc(io, ".", gpa);
            defer gpa.free(root_path);
            const bin_path = try std.fs.path.join(gpa, &.{ root_path, "bin", "game" });
            defer gpa.free(bin_path);
            try std.testing.expect(scanInstalled(io, gpa, root_path, bin_path, if (pack == null) null else start, now(), installed_));
            var paths: [8][]const u8 = undefined;
            for (installed_.keys(), 0..) |k, i| paths[i] = k;
            return binId(io, root_path, bin_path, paths[0..installed_.count()]).?;
        }
    }.run;
    const first = try build(&tmp, &installed, "pack one");
    try std.testing.expectEqual(@as(usize, 1), installed.count());
    try std.testing.expectEqualStrings("assets/main.gkpack", installed.keys()[0]);
    // The same binary and a different pack: a changed game.
    const second = try build(&tmp, &installed, "pack two!");
    try std.testing.expect(!std.meta.eql(first, second));
    // A run copy beside the binary appears between builds: it is not part of the game.
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/.gk-run-game-3", .data = "copy" });
    const third = try build(&tmp, &installed, null);
    try std.testing.expect(std.meta.eql(second, third));
    try std.testing.expectEqual(@as(usize, 1), installed.count());
}
