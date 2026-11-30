//! `gk-dev`: the watcher behind `zig build dev` (docs/dev-loop.md). It runs `zig build STEP --watch -fincremental` for the dev
//! profile, parses every rebuild's result, writes `.gk-dev/status.zon` atomically and keeps the game running: after each
//! successful build that changed the game binary it stops the old game and starts the new binary; after a failed build the old
//! game keeps running.
//!
//! usage: gk-dev ZIG ROOT STEP BIN [--state NAME] [--no-incremental] [--clean] [-- GAME_ARGS...]
//!   BIN is the dev binary's path under the install prefix. `--clean` discards the dev cache first.
//!        gk-dev wait [--status FILE] [--timeout SECONDS] FILE...
//!   The agent's compile check: waits for the first build that began after the last save of the FILEs and prints its result as
//!   JSON (docs/dev-loop.md "The agent rule"). The watcher links itself to `.gk-dev/gk-dev`, which finds `status.zon` beside itself.
const std = @import("std");
const builtin = @import("builtin");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const posix = std.posix;
const windows = builtin.os.tag == .windows;

const usage = "usage: gk-dev ZIG ROOT STEP BIN [--state NAME] [--no-incremental] [--clean] [-- GAME_ARGS...]\n" ++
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
/// `gk-dev wait` adds this to the newest save: file times come from a coarse kernel clock (up to 10 ms behind the wall clock).
const save_margin_ns = 10 * std.time.ns_per_ms;

pub const Error = struct { file: []const u8, line: u32, column: u32, message: []const u8 };
/// `finished` is the wall clock (nanoseconds since the Unix epoch) at the moment the watcher saw the build end. `started` is a
/// lower bound (same clock) of the start of the build that `ok` and `errors` belong to; while `building` is true it is the start of
/// the build in flight and the result fields are those of the previous build. See `Phase`.
pub const Status = struct { build: u64, ok: bool, errors: []const Error, bin: []const u8, finished: i64, started: i64, building: bool };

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

/// What identifies a version of the game binary: a build that leaves its content alone does not relaunch the game. The size and
/// the modification time cannot say: the incremental linker rewrites the output on every update and the install step copies it
/// to a new file, whatever changed.
const BinId = struct { size: u64, hash: u64 };

/// Process group ids (each child leads its own group, so the pid is the id); 0 when none.
var zig_pid: std.atomic.Value(i32) = .init(0);
var game_pid: std.atomic.Value(i32) = .init(0);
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

const Game = struct {
    child: std.process.Child,
    alive: std.atomic.Value(bool) = .init(true),
    /// Set before the watcher stops it, so its exit is not reported as the game's own.
    stopping: std.atomic.Value(bool) = .init(false),
    thread: std.Thread = undefined,
    /// Windows: the per-build copy this game runs, deleted when it exits (a running exe cannot be replaced).
    copy: ?[]u8 = null,
};

/// E3 hook: before the old game stops, the watcher will ask it for a state image and the new game starts with
/// `--gk-restore IMAGE`. Until E3 exists the image is always null and the game starts from scratch.
const Restore = struct { image: ?[]const u8 = null };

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
    lock_file: Io.File = undefined,
    game_args: []const []const u8,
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
            const ok = std.mem.indexOf(u8, line, "failed") == null and w.pending.items.len == 0;
            return w.finishBuild(ok);
        }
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
        if (w.phase.onMarker(ns)) w.writeStatus() catch |err| w.log("status not written: {t}", .{err});
    }

    fn finishBuild(w: *Watcher, ok: bool) !void {
        defer w.clearPending();
        w.mutex.lockUncancelable(w.io);
        defer w.mutex.unlock(w.io);
        // A build that ran is a fresh start for the retry bookkeeping of a stopped nested zig.
        if (w.last_failure) |old| w.gpa.free(old);
        w.last_failure = null;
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

    /// The old nested zig is gone and the next one is about to be spawned: stamp the start of the build it will run.
    fn stampSpawn(w: *Watcher) void {
        w.mutex.lockUncancelable(w.io);
        defer w.mutex.unlock(w.io);
        w.phase.onSpawn(@intCast(Io.Clock.real.now(w.io).nanoseconds));
        w.writeStatus() catch |err| w.log("status not written: {t}", .{err});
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

    /// The installed game binary's size and content hash (null when it cannot be read).
    fn binId(w: *Watcher) ?BinId {
        var file = Io.Dir.cwd().openFile(w.io, w.bin, .{}) catch return null;
        defer file.close(w.io);
        var buffer: [1 << 16]u8 = undefined;
        var reader = file.readerStreaming(w.io, &buffer);
        var hash: std.hash.Wyhash = .init(0);
        var size: u64 = 0;
        while (true) {
            const chunk = reader.interface.peekGreedy(1) catch |err| switch (err) {
                error.EndOfStream => break,
                error.ReadFailed => return null,
            };
            hash.update(chunk);
            size += chunk.len;
            reader.interface.toss(chunk.len);
        }
        return .{ .size = size, .hash = hash.final() };
    }

    /// Main loop only. After a successful build: restarts the game when the installed binary differs from the one it was
    /// launched from, and leaves it running when the build left the binary as it was (a build triggered by a file the game does
    /// not contain). Takes no lock across the compare or the stop, so builds keep being published meanwhile.
    fn launchIfChanged(w: *Watcher) void {
        w.mutex.lockUncancelable(w.io);
        const wanted = w.want_check;
        w.want_check = false;
        const build = w.build;
        w.mutex.unlock(w.io);
        if (!wanted) return;
        const id = w.binId() orelse return;
        if (w.launched) |before| if (std.meta.eql(id, before)) return w.log("build {d}: the game binary is unchanged, so the game keeps running", .{build});
        // Recorded before the stop: a build that replaces the binary meanwhile is a change again.
        w.launched = id;
        w.restartGame(build);
    }

    /// Main loop only.
    fn restartGame(w: *Watcher, build: u64) void {
        const restore = w.prepareRestore();
        w.stopGame(stop_grace_ms);
        w.launchGame(restore, build);
    }

    /// E3 will ask the running game here for its World image and return the image's path.
    fn prepareRestore(w: *Watcher) Restore {
        _ = w;
        return .{};
    }

    fn stopGame(w: *Watcher, grace_ms: u32) void {
        const game = w.game orelse return;
        w.game = null;
        defer {
            game.thread.join();
            if (game.copy) |c| w.gpa.free(c);
            w.gpa.destroy(game);
            w.setRecord(.game, null);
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

    fn launchGame(w: *Watcher, restore: Restore, build: u64) void {
        var copy: ?[]u8 = null;
        // A running exe cannot be replaced on Windows, so each build runs from a copy and the install path stays free.
        if (windows) copy = w.runCopy(build) catch |err| {
            w.log("cannot copy {s}: {t}", .{ w.bin, err });
            return;
        };
        const exe: []const u8 = copy orelse w.bin;
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(w.gpa);
        argv.append(w.gpa, exe) catch return;
        if (restore.image) |image| argv.appendSlice(w.gpa, &.{ "--gk-restore", image }) catch return;
        argv.appendSlice(w.gpa, w.game_args) catch return;
        const game = w.gpa.create(Game) catch return;
        game.* = .{
            .copy = copy,
            .child = std.process.spawn(w.io, .{
                .argv = argv.items,
                .cwd = .{ .path = w.root },
                // Its own group, so a stop reaches everything it started and a terminal Ctrl-C reaches only the watcher.
                .pgid = if (comptime windows) null else 0,
                .stdin = .ignore,
            }) catch |err| {
                w.gpa.destroy(game);
                if (copy) |c| {
                    Io.Dir.cwd().deleteFile(w.io, c) catch {};
                    w.gpa.free(c);
                }
                w.log("cannot start {s}: {t}", .{ exe, err });
                return;
            },
        };
        if (!windows) if (game.child.id) |id| {
            game_pid.store(id, .monotonic);
            w.setRecord(.game, .{ .kind = .game, .pid = id, .start = procStart(w.io, w.gpa, id), .exe = exe });
        };
        game.thread = std.Thread.spawn(.{}, waitGame, .{ w, game }) catch |err| {
            w.log("cannot watch the game: {t}; stopping it", .{err});
            if (!windows) if (game.child.id) |id| posix.kill(-id, .KILL) catch {};
            terminate(game.child.id);
            _ = game.child.wait(w.io) catch {};
            game_pid.store(0, .monotonic);
            w.setRecord(.game, null);
            if (copy) |c| {
                Io.Dir.cwd().deleteFile(w.io, c) catch {};
                w.gpa.free(c);
            }
            w.gpa.destroy(game);
            return;
        };
        w.game = game;
    }

    /// `.gk-dev/run/NAME-BUILD.EXT`: this build's private copy of the dev binary.
    fn runCopy(w: *Watcher, build: u64) ![]u8 {
        const cwd = Io.Dir.cwd();
        const dir = try std.fs.path.join(w.gpa, &.{ w.state_dir, "run" });
        defer w.gpa.free(dir);
        try cwd.createDirPath(w.io, dir);
        const base = std.fs.path.basename(w.bin);
        const ext = std.fs.path.extension(base);
        const name = try std.fmt.allocPrint(w.gpa, "{s}-{d}{s}", .{ base[0 .. base.len - ext.len], build, ext });
        defer w.gpa.free(name);
        const path = try std.fs.path.join(w.gpa, &.{ dir, name });
        errdefer w.gpa.free(path);
        try cwd.copyFile(w.bin, cwd, path, w.io, .{});
        return path;
    }

    fn waitGame(w: *Watcher, game: *Game) void {
        const pid: i32 = if (windows) 0 else game.child.id orelse 0;
        const term = game.child.wait(w.io) catch std.process.Child.Term{ .unknown = 0 };
        _ = game_pid.cmpxchgStrong(pid, 0, .monotonic, .monotonic);
        if (pid > 0) w.forgetGame(pid);
        if (game.copy) |c| Io.Dir.cwd().deleteFile(w.io, c) catch {};
        game.alive.store(false, .release);
        if (!game.stopping.load(.acquire)) w.log("game {f}", .{term});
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
fn procStat(io: Io, gpa: Allocator, pid: i32) ?struct { pgrp: i32, start: u64 } {
    if (builtin.os.tag != .linux) return null;
    var path: [32]u8 = undefined;
    const p = std.fmt.bufPrint(&path, "/proc/{d}/stat", .{pid}) catch return null;
    const text = readProc(io, gpa, p, 4096) orelse return null;
    defer gpa.free(text);
    // The command name is in parentheses and may hold spaces: the fields start after the last ')'.
    const close = std.mem.lastIndexOfScalar(u8, text, ')') orelse return null;
    var it = std.mem.tokenizeScalar(u8, text[close + 1 ..], ' ');
    var field: usize = 0; // 0 is the state, field 3 of the file
    var pgrp: ?i32 = null;
    while (it.next()) |token| : (field += 1) {
        if (field == 2) pgrp = std.fmt.parseInt(i32, token, 10) catch return null;
        if (field == 19) return .{ .pgrp = pgrp orelse return null, .start = std.fmt.parseInt(u64, token, 10) catch return null };
    }
    return null;
}

fn procStart(io: Io, gpa: Allocator, pid: i32) u64 {
    return if (procStat(io, gpa, pid)) |s| s.start else 0;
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
        const leader = procStat(io, gpa, r.pid) orelse continue;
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

fn mtime(w: *Watcher, cwd: Io.Dir, path: []const u8) i96 {
    const stat = cwd.statFile(w.io, path, .{}) catch return 0;
    return stat.mtime.nanoseconds;
}

fn changed(w: *Watcher, cwd: Io.Dir, files: []const []const u8, before: []const i96) bool {
    for (files, before) |f, t| if (mtime(w, cwd, f) != t) return true;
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

/// The agent rule's `save_time` (docs/dev-loop.md): the newest modification time of the files, plus a margin. A file that is gone
/// counts by its directory, whose time moved when it was removed. Null when neither exists.
fn saveTime(io: Io, files: []const []const u8) ?i96 {
    const cwd = Io.Dir.cwd();
    var newest: ?i96 = null;
    for (files) |file| {
        const stat = cwd.statFile(io, file, .{}) catch cwd.statFile(io, std.fs.path.dirname(file) orelse ".", .{}) catch return null;
        newest = @max(newest orelse stat.mtime.nanoseconds, stat.mtime.nanoseconds);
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
    var state_name: []const u8 = ".gk-dev";
    var game_args: []const []const u8 = &.{};
    var i: usize = 5;
    while (i < argv.len) : (i += 1) {
        if (std.mem.eql(u8, argv[i], "--clean")) {
            clean = true;
        } else if (std.mem.eql(u8, argv[i], "--no-incremental")) {
            incremental = false;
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
        .status_path = try std.fs.path.join(arena, &.{ state_dir, "status.zon" }),
        .status_tmp = try std.fs.path.join(arena, &.{ state_dir, "status.zon.tmp" }),
        .game_args = game_args,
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
    if (windows) cwd.deleteTree(io, try std.fs.path.join(arena, &.{ state_dir, "run" })) catch {};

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
    // Zig's --watch does not reconfigure when build.zig changes, so the watcher polls these and restarts the nested build.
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
        for (build_files, &before) |f, *t| t.* = mtime(&w, cwd, f);
        if (shutdown_requested.load(.acquire)) shutdown(&w, null);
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
            w.setRecord(.zig, .{ .kind = .zig, .pid = id, .start = procStart(io, gpa, id), .exe = w.zig });
        };
        const pump_thread = try std.Thread.spawn(.{}, pump, .{ &w, run.child.stderr.? });
        const wait_thread = try std.Thread.spawn(.{}, waitZig, .{ &w, &run });
        var restart = false;
        var tick: u32 = 0;
        while (!run.exited.load(.acquire)) : (tick +%= 1) {
            w.io.sleep(.fromMilliseconds(tick_ms), .awake) catch {};
            if (shutdown_requested.load(.acquire)) shutdown(&w, &run);
            w.launchIfChanged();
            if (tick % (poll_ms / tick_ms) != 0) continue;
            if (!restart and changed(&w, cwd, &build_files, &before)) {
                w.log("build.zig or build.zig.zon changed; restarting the nested build", .{});
                restart = true;
                w.publishBuilding();
                stopZig(&w, &run);
            }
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

        // The build runner exits instead of watching when build.zig itself does not compile. Report it as a failed build,
        // then retry when a build file changes (or after a while).
        const text = try std.fmt.allocPrint(gpa, "zig build {f}", .{run.term});
        defer gpa.free(text);
        w.mutex.lockUncancelable(io);
        const errors = if (w.pending.items.len != 0) w.pending.items else &[_]Error{.{ .file = "", .line = 0, .column = 0, .message = text }};
        w.phase.onFinish();
        if (w.last_failure == null or !std.mem.eql(u8, w.last_failure.?, errors[0].message)) {
            w.publish(errors, false);
            w.log("build {d} failed: the watcher stopped ({s}); retrying when build.zig changes", .{ w.build, text });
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

test "save_time is the newest modification time of the files plus the margin" {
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
    try std.testing.expectEqual(stat.mtime.nanoseconds + save_margin_ns, saveTime(io, &.{a}).?);
    // A removed file counts by its directory; the newest file decides.
    const dir_stat = try Io.Dir.cwd().statFile(io, dir, .{});
    try std.testing.expectEqual(@max(stat.mtime.nanoseconds, dir_stat.mtime.nanoseconds) + save_margin_ns, saveTime(io, &.{ a, gone }).?);
    try std.testing.expect(saveTime(io, &.{"/nonexistent-gk-dev/x.zig"}) == null);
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
    const start = procStart(io, gpa, pid);
    try std.testing.expect(start != 0);

    var boot_buf: [64]u8 = undefined;
    const boot = bootId(io, gpa, &boot_buf);
    try std.testing.expect(boot.len != 0);

    // The same pid with another start time is a reused pid: left alone.
    const stale = try std.fmt.allocPrint(gpa, "boot {s}\ngame {d} {d} sleep\n", .{ boot, pid, start + 1 });
    defer gpa.free(stale);
    try std.testing.expectEqual(@as(u32, 0), killLeftovers(io, gpa, stale));
    try std.testing.expect(procStat(io, gpa, pid) != null);
    // A record from another boot (or without a boot line) is never trusted.
    const other_boot = try std.fmt.allocPrint(gpa, "boot not-this-one\nzig {d} {d} sleep\n", .{ pid, start });
    defer gpa.free(other_boot);
    try std.testing.expectEqual(@as(u32, 0), killLeftovers(io, gpa, other_boot));
    const no_boot = try std.fmt.allocPrint(gpa, "zig {d} {d} sleep\n", .{ pid, start });
    defer gpa.free(no_boot);
    try std.testing.expectEqual(@as(u32, 0), killLeftovers(io, gpa, no_boot));
    try std.testing.expect(procStat(io, gpa, pid) != null);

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
    const shell_start = procStart(io, gpa, shell_pid);
    _ = try shell.wait(io);
    defer posix.kill(-shell_pid, .KILL) catch {};
    const orphaned = try std.fmt.allocPrint(gpa, "boot {s}\ngame {d} {d} sleep\n", .{ boot, shell_pid, shell_start });
    defer gpa.free(orphaned);
    try std.testing.expectEqual(@as(u32, 0), killLeftovers(io, gpa, orphaned));

    var member = try std.process.spawn(io, .{ .argv = &.{ "sleep", "60" }, .stdin = .ignore });
    defer if (member.id != null) member.kill(io);
    const member_pid = member.id.?;
    const not_leader = try std.fmt.allocPrint(gpa, "boot {s}\ngame {d} {d} sleep\n", .{ boot, member_pid, procStart(io, gpa, member_pid) });
    defer gpa.free(not_leader);
    try std.testing.expectEqual(@as(u32, 0), killLeftovers(io, gpa, not_leader));
    try std.testing.expect(procStat(io, gpa, member_pid) != null);
}
