//! `gk-dev`: the watcher behind `zig build dev` (docs/dev-loop.md). It runs `zig build STEP --watch -fincremental` for the dev
//! profile, parses every rebuild's result, writes `.gk-dev/status.zon` atomically and keeps the game running: after each
//! successful build it stops the old game and starts the new binary; after a failed build the old game keeps running.
//!
//! usage: gk-dev ZIG ROOT STEP BIN [--state NAME] [--no-incremental] [--clean] [-- GAME_ARGS...]
//!   BIN is the dev binary's path under the install prefix. `--clean` discards the dev cache first.
const std = @import("std");
const builtin = @import("builtin");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const posix = std.posix;
const windows = builtin.os.tag == .windows;

const usage = "usage: gk-dev ZIG ROOT STEP BIN [--state NAME] [--no-incremental] [--clean] [-- GAME_ARGS...]\n";
const max_errors = 64;
const max_message = 1024;
/// A running game that ignores SIGTERM is killed after this long when a rebuild replaces it.
const stop_grace_ms = 1500;
/// The same on an orderly shutdown of the watcher, for the game and for the nested zig.
const shutdown_grace_ms = 3000;
const poll_ms = 200;
/// How often the main loop reads the build-start marker; a build shorter than this may only be seen when it ends.
const marker_poll_ms = 25;

pub const Error = struct { file: []const u8, line: u32, column: u32, message: []const u8 };
/// `finished` is the wall clock (nanoseconds since the Unix epoch) at the moment the watcher saw the build end. `started` is a
/// lower bound (same clock) of the start of the build that `ok` and `errors` belong to; while `building` is true it is the start of
/// the build in flight and the result fields are those of the previous build. See `Phase`.
pub const Status = struct { build: u64, ok: bool, errors: []const Error, bin: []const u8, finished: i64, started: i64, building: bool };

/// What `gk-dev-mark` wrote: a counter and the wall clock of the start of a build.
const Marker = struct { seq: u64, ns: i64 };

fn parseMarker(text: []const u8) ?Marker {
    var it = std.mem.tokenizeAny(u8, text, " \r\n");
    const seq = std.fmt.parseInt(u64, it.next() orelse return null, 10) catch return null;
    const ns = std.fmt.parseInt(i64, it.next() orelse return null, 10) catch return null;
    return .{ .seq = seq, .ns = ns };
}

/// The build-start bookkeeping behind `.started` and `.building` (docs/dev-loop.md "The agent rule"). The invariant that makes the
/// agent rule sound: `started` never exceeds the true start of the build whose result is published, and it only grows. A marker
/// belongs to the build that wrote it. A result with no marker (a build outside the watched roots) keeps the old `started`, so an
/// agent waiting for `started > save_time` waits on, never reads the wrong build.
const Phase = struct {
    /// Counter of the last consumed marker.
    seq: u64 = 0,
    started: i64 = 0,
    /// A build is in flight: a marker (or a restart) has been seen since the last result.
    building: bool = true,
    /// The build in flight has its marker (or a restart stamp).
    marked: bool = false,

    /// A marker was read (null when there is none). True when the published state changes.
    fn onMarker(p: *Phase, m: ?Marker) bool {
        const mk = m orelse return false;
        if (mk.seq <= p.seq) return false;
        p.seq = mk.seq;
        p.started = @max(p.started, mk.ns);
        p.building = true;
        p.marked = true;
        return true;
    }

    /// The nested zig restarted at `now` (build.zig changed; the next build starts after this instant).
    fn onRestart(p: *Phase, now: i64) void {
        p.started = @max(p.started, now);
        p.building = true;
        p.marked = true;
    }

    /// The build summary arrived. A build faster than the marker poll may not have been seen in flight: the first unseen marker
    /// is its own. Two or more unseen ones are not attributable here and stay for `onMarker`, which reads them as the next build's.
    fn onFinish(p: *Phase, m: ?Marker) void {
        if (!p.marked) if (m) |mk| if (mk.seq == p.seq + 1) {
            p.seq = mk.seq;
            p.started = @max(p.started, mk.ns);
        };
        p.building = false;
        p.marked = false;
    }
};

/// Process group ids (each child leads its own group, so the pid is the id); 0 when none.
var zig_pid: std.atomic.Value(i32) = .init(0);
var game_pid: std.atomic.Value(i32) = .init(0);
/// SIGINT, SIGTERM or SIGHUP arrived (or the parent died). The handler only sets this: the main loop sees it within `poll_ms`
/// and runs the orderly shutdown. The signals are not blocked around spawns: a child inherits the signal mask through exec,
/// so it would ignore SIGTERM. `Watcher.mutex` covers each spawn and its record instead, and the shutdown takes it.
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
    /// Guards the game, the build counter and the status; held across a game spawn and its record.
    mutex: Io.Mutex = .init,
    /// Guards `zig_rec`, `game_rec` and the lock file's content. Never held while waiting for a process, so the game's waiter
    /// thread can take it while a stop joins that thread.
    rec_mutex: Io.Mutex = .init,
    build: u64 = 0,
    /// `build-started`, and the start bookkeeping (mutex held).
    marker_path: []const u8 = "",
    phase: Phase = .{},
    /// Owned copy of the last result, rewritten into the status while the next build is in flight.
    last_ok: bool = false,
    last_errors: []Error = &.{},
    last_finished: i64 = 0,
    game: ?*Game = null,
    /// Set by the shutdown (mutex held): no game starts after it.
    closing: bool = false,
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

    /// One line of the nested zig's output.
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
        w.phase.onFinish(w.readMarker());
        w.publish(if (ok) &.{} else errors, ok);
        if (ok) {
            w.log("build {d} ok", .{w.build});
            w.restartGame();
        } else {
            w.log("build {d} failed: {d} error(s); the game keeps running", .{ w.build, errors.len });
        }
    }

    /// Mutex held. Counts the build, persists the counter, then writes the status.
    fn publish(w: *Watcher, errors: []const Error, ok: bool) void {
        w.build +|= 1;
        storeBuild(w.io, w.state_dir, w.build) catch |err| w.log("build counter not saved: {t}", .{err});
        w.keepResult(errors, ok);
        w.last_finished = @intCast(Io.Clock.real.now(w.io).nanoseconds);
        w.writeStatus() catch |err| w.log("status not written: {t}", .{err});
        // The next build's marker may already be there.
        w.observe();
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

    fn readMarker(w: *Watcher) ?Marker {
        const text = Io.Dir.cwd().readFileAlloc(w.io, w.marker_path, w.gpa, .limited(64)) catch return null;
        defer w.gpa.free(text);
        return parseMarker(text);
    }

    /// Mutex held. Picks up a new build-start marker and publishes `building`.
    fn observe(w: *Watcher) void {
        if (!w.phase.onMarker(w.readMarker())) return;
        w.writeStatus() catch |err| w.log("status not written: {t}", .{err});
    }

    /// Called by the main loop between ticks; skips the tick when a game spawn or stop holds the mutex.
    fn pollMarker(w: *Watcher) void {
        if (!w.mutex.tryLock()) return;
        defer w.mutex.unlock(w.io);
        w.observe();
    }

    /// Mutex held: the nested zig is about to restart, so a build that does not run the marker (build.zig changed) starts now.
    fn markRestart(w: *Watcher) void {
        w.phase.onRestart(@intCast(Io.Clock.real.now(w.io).nanoseconds));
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
        // Content first, then the length: a crash in between leaves the new records (and maybe a stale tail line that cannot
        // parse), never an empty file with children running.
        w.lock_file.writePositionalAll(w.io, aw.written(), 0) catch return;
        w.lock_file.setLength(w.io, aw.written().len) catch return;
    }

    // The game ------------------------------------------------------------------------------------------------------

    /// Mutex held.
    fn restartGame(w: *Watcher) void {
        if (w.closing) return;
        const restore = w.prepareRestore();
        w.stopGame(stop_grace_ms);
        w.launchGame(restore);
    }

    /// Mutex held. E3 will ask the running game here for its World image and return the image's path.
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

    fn launchGame(w: *Watcher, restore: Restore) void {
        var copy: ?[]u8 = null;
        // A running exe cannot be replaced on Windows, so each build runs from a copy and the install path stays free.
        if (windows) copy = w.runCopy() catch |err| {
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
    fn runCopy(w: *Watcher) ![]u8 {
        const cwd = Io.Dir.cwd();
        const dir = try std.fs.path.join(w.gpa, &.{ w.state_dir, "run" });
        defer w.gpa.free(dir);
        try cwd.createDirPath(w.io, dir);
        const base = std.fs.path.basename(w.bin);
        const ext = std.fs.path.extension(base);
        const name = try std.fmt.allocPrint(w.gpa, "{s}-{d}{s}", .{ base[0 .. base.len - ext.len], w.build, ext });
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

/// Reads the nested zig's stderr line by line: echoes it, and feeds the parser.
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
        std.debug.print("{s}\n", .{line});
        w.feed(std.mem.trimEnd(u8, line, "\r")) catch |err| w.log("status not written: {t}", .{err});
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
/// `shutdown_grace_ms`), empties the lock file's records and exits. Taking `mutex` waits out a game spawn in progress; once
/// `closing` is set no game starts.
fn shutdown(w: *Watcher, run: ?*ZigRun) noreturn {
    w.log("shutting down", .{});
    w.mutex.lockUncancelable(w.io);
    w.closing = true;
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

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const gpa = init.gpa;
    const parent = if (windows) 0 else posix.getppid();
    const argv = try init.minimal.args.toSlice(arena);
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
        .marker_path = try std.fs.path.join(arena, &.{ state_dir, "build-started" }),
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
    // The first build is the one in flight. A marker left by an earlier run is not its marker.
    w.phase.started = @intCast(Io.Clock.real.now(io).nanoseconds);
    if (w.readMarker()) |m| w.phase.seq = m.seq;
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
        var run: ZigRun = .{ .child = try std.process.spawn(io, .{
            .argv = &nested,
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
            w.io.sleep(.fromMilliseconds(marker_poll_ms), .awake) catch {};
            if (shutdown_requested.load(.acquire)) shutdown(&w, &run);
            w.pollMarker();
            if (tick % (poll_ms / marker_poll_ms) != 0) continue;
            if (!restart and changed(&w, cwd, &build_files, &before)) {
                w.log("build.zig or build.zig.zon changed; restarting the nested build", .{});
                restart = true;
                w.mutex.lockUncancelable(io);
                w.markRestart();
                w.mutex.unlock(io);
                stopZig(&w, &run);
            }
        }
        wait_thread.join();
        pump_thread.join();
        zig_pid.store(0, .monotonic);
        w.setRecord(.zig, null);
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
        w.phase.onFinish(null);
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
        // A build.zig edit starts a build that may not run the marker (nothing it watches changed).
        if (changed(&w, cwd, &build_files, &before)) {
            w.mutex.lockUncancelable(io);
            w.markRestart();
            w.mutex.unlock(io);
        }
    }
}

test "parseMarker reads the counter and the time, rejects anything else" {
    const m = parseMarker("7 1796037883462388463\n").?;
    try std.testing.expectEqual(@as(u64, 7), m.seq);
    try std.testing.expectEqual(@as(i64, 1796037883462388463), m.ns);
    try std.testing.expect(parseMarker("") == null);
    try std.testing.expect(parseMarker("7") == null);
    try std.testing.expect(parseMarker("x 5") == null);
}

test "the start only grows, and only a marker of the build in flight sets it" {
    var p: Phase = .{ .seq = 4, .started = 100 };
    // A stale marker (or none) changes nothing.
    try std.testing.expect(!p.onMarker(.{ .seq = 4, .ns = 90 }));
    try std.testing.expect(!p.onMarker(null));
    try std.testing.expectEqual(@as(i64, 100), p.started);
    // Build 5 starts: building, started moves to its marker.
    try std.testing.expect(p.onMarker(.{ .seq = 5, .ns = 200 }));
    try std.testing.expect(p.building and p.marked);
    try std.testing.expectEqual(@as(i64, 200), p.started);
    // It ends with its marker already consumed: the result belongs to started = 200.
    p.onFinish(.{ .seq = 5, .ns = 200 });
    try std.testing.expect(!p.building);
    try std.testing.expectEqual(@as(i64, 200), p.started);
    // A build without a marker (outside the watched roots) leaves started alone: an agent waiting for a later start waits on.
    p.onFinish(null);
    try std.testing.expectEqual(@as(i64, 200), p.started);
    // A build faster than the poll is seen only at its end: its marker is the next one.
    p.onFinish(.{ .seq = 6, .ns = 300 });
    try std.testing.expectEqual(@as(i64, 300), p.started);
    try std.testing.expectEqual(@as(u64, 6), p.seq);
    // Two unseen markers cannot be told apart: the result keeps the old start and both stay for the next poll, which reads the
    // newer one as the build now in flight.
    p.onFinish(.{ .seq = 8, .ns = 500 });
    try std.testing.expectEqual(@as(i64, 300), p.started);
    try std.testing.expectEqual(@as(u64, 6), p.seq);
    try std.testing.expect(p.onMarker(.{ .seq = 8, .ns = 500 }));
    try std.testing.expect(p.building);
    try std.testing.expectEqual(@as(i64, 500), p.started);
}

test "a restart stamps the start without a marker" {
    var p: Phase = .{ .started = 100, .building = false };
    p.onRestart(250);
    try std.testing.expect(p.building and p.marked);
    try std.testing.expectEqual(@as(i64, 250), p.started);
    // A clock that went back never lowers it.
    p.onRestart(10);
    try std.testing.expectEqual(@as(i64, 250), p.started);
    // The restarted build ends without any marker.
    p.onFinish(null);
    try std.testing.expect(!p.building);
    try std.testing.expectEqual(@as(i64, 250), p.started);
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
