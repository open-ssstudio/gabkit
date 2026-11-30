//! `gk-dev`: the watcher behind `zig build dev` (docs/dev-loop.md). It runs `zig build STEP --watch -fincremental` for the dev
//! profile, parses every rebuild's result, writes `.gk-dev/status.zon` atomically and keeps the game running: after each
//! successful build it stops the old game and starts the new binary; after a failed build the old game keeps running.
//!
//! usage: gk-dev ZIG ROOT STEP BIN [--clean] [-- GAME_ARGS...]
//!   BIN is the dev binary's path under the install prefix (`bin/NAME`). `--clean` discards the dev cache first.
const std = @import("std");
const builtin = @import("builtin");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const posix = std.posix;

const usage = "usage: gk-dev ZIG ROOT STEP BIN [--clean] [-- GAME_ARGS...]\n";
const max_errors = 64;
const max_message = 1024;
/// A running game that ignores SIGTERM is killed after this long.
const stop_grace_ms = 1500;

pub const Error = struct { file: []const u8, line: u32, column: u32, message: []const u8 };
pub const Status = struct { build: u64, ok: bool, errors: []const Error, bin: []const u8 };

/// Pids the signal handler must reach; 0 when none.
var zig_pid: std.atomic.Value(i32) = .init(0);
var game_pid: std.atomic.Value(i32) = .init(0);

fn onSignal(_: posix.SIG) callconv(.c) void {
    inline for (.{ &game_pid, &zig_pid }) |pid| {
        const p = pid.load(.monotonic);
        if (p > 0) posix.kill(p, .TERM) catch {};
    }
    std.process.exit(0);
}

const Game = struct {
    child: std.process.Child,
    alive: std.atomic.Value(bool) = .init(true),
    /// Set before the watcher stops it, so its exit is not reported as the game's own.
    stopping: std.atomic.Value(bool) = .init(false),
    thread: std.Thread = undefined,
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
    game_args: []const []const u8,
    mutex: Io.Mutex = .init,
    build: u64 = 0,
    game: ?*Game = null,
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

    /// One line of the nested zig's output. Returns true on the line that ends a build.
    fn feed(w: *Watcher, line: []const u8) !bool {
        if (std.mem.startsWith(u8, line, "Build Summary:")) {
            const ok = std.mem.indexOf(u8, line, "failed") == null and w.pending.items.len == 0;
            try w.finishBuild(ok);
            return true;
        }
        if (w.pending.items.len >= max_errors) return false;
        if (parseError(line)) |e| {
            const file = try w.gpa.dupe(u8, e.file);
            errdefer w.gpa.free(file);
            const msg = try w.gpa.dupe(u8, e.message[0..@min(e.message.len, max_message)]);
            errdefer w.gpa.free(msg);
            try w.pending.append(w.gpa, .{ .file = file, .line = e.line, .column = e.column, .message = msg });
        }
        return false;
    }

    fn finishBuild(w: *Watcher, ok: bool) !void {
        defer w.clearPending();
        w.mutex.lockUncancelable(w.io);
        defer w.mutex.unlock(w.io);
        w.build += 1;
        var errors: []const Error = w.pending.items;
        const unparsed = [_]Error{.{ .file = "", .line = 0, .column = 0, .message = "the build failed without a parsed error; see the watcher output" }};
        if (!ok and errors.len == 0) errors = &unparsed;
        try w.writeStatus(if (ok) &.{} else errors, ok);
        if (ok) {
            w.log("build {d} ok", .{w.build});
            w.restartGame();
        } else {
            w.log("build {d} failed: {d} error(s); the game keeps running", .{ w.build, errors.len });
        }
    }

    fn writeStatus(w: *Watcher, errors: []const Error, ok: bool) !void {
        var aw: Io.Writer.Allocating = .init(w.gpa);
        defer aw.deinit();
        try std.zon.stringify.serialize(Status{ .build = w.build, .ok = ok, .errors = errors, .bin = w.bin }, .{}, &aw.writer);
        try aw.writer.writeByte('\n');
        const cwd = Io.Dir.cwd();
        try cwd.writeFile(w.io, .{ .sub_path = w.status_tmp, .data = aw.written() });
        try cwd.rename(w.status_tmp, cwd, w.status_path, w.io);
    }

    // The game ------------------------------------------------------------------------------------------------------

    /// Mutex held.
    fn restartGame(w: *Watcher) void {
        const restore = w.prepareRestore();
        w.stopGame();
        w.launchGame(restore);
    }

    /// Mutex held. E3 will ask the running game here for its World image and return the image's path.
    fn prepareRestore(w: *Watcher) Restore {
        _ = w;
        return .{};
    }

    fn stopGame(w: *Watcher) void {
        const game = w.game orelse return;
        w.game = null;
        defer {
            game.thread.join();
            w.gpa.destroy(game);
        }
        if (!game.alive.load(.acquire)) return;
        game.stopping.store(true, .release);
        if (builtin.os.tag == .windows) {
            // No graceful stop on Windows: the waiter thread's wait returns once the process is gone.
            if (game.child.id) |_| game.child.kill(w.io);
        } else {
            const pid = game_pid.load(.monotonic);
            if (pid > 0) posix.kill(pid, .TERM) catch {};
            var waited: u32 = 0;
            while (game.alive.load(.acquire)) : (waited += 5) {
                if (waited == stop_grace_ms and pid > 0) posix.kill(pid, .KILL) catch {};
                w.io.sleep(.fromMilliseconds(5), .awake) catch {};
            }
        }
        game_pid.store(0, .monotonic);
    }

    fn launchGame(w: *Watcher, restore: Restore) void {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(w.gpa);
        argv.append(w.gpa, w.bin) catch return;
        if (restore.image) |image| argv.appendSlice(w.gpa, &.{ "--gk-restore", image }) catch return;
        argv.appendSlice(w.gpa, w.game_args) catch return;
        const game = w.gpa.create(Game) catch return;
        game.* = .{ .child = std.process.spawn(w.io, .{
            .argv = argv.items,
            .cwd = .{ .path = w.root },
        }) catch |err| {
            w.gpa.destroy(game);
            w.log("cannot start {s}: {t}", .{ w.bin, err });
            return;
        } };
        if (game.child.id) |id| game_pid.store(if (builtin.os.tag == .windows) 0 else id, .monotonic);
        game.thread = std.Thread.spawn(.{}, waitGame, .{ w, game }) catch {
            game.child.kill(w.io);
            w.gpa.destroy(game);
            return;
        };
        w.game = game;
    }

    fn waitGame(w: *Watcher, game: *Game) void {
        const pid: i32 = if (builtin.os.tag == .windows) 0 else game.child.id orelse 0;
        const term = game.child.wait(w.io) catch std.process.Child.Term{ .unknown = 0 };
        _ = game_pid.cmpxchgStrong(pid, 0, .monotonic, .monotonic);
        game.alive.store(false, .release);
        const asked = game.stopping.load(.acquire);
        if (!asked) w.log("game {f}", .{term});
    }
};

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
        _ = w.feed(std.mem.trimEnd(u8, line, "\r")) catch |err| w.log("status not written: {t}", .{err});
    }
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const gpa = init.gpa;
    const argv = try init.minimal.args.toSlice(arena);
    if (argv.len < 5) {
        std.debug.print("{s}", .{usage});
        std.process.exit(1);
    }
    var clean = false;
    var game_args: []const []const u8 = &.{};
    var i: usize = 5;
    while (i < argv.len) : (i += 1) {
        if (std.mem.eql(u8, argv[i], "--clean")) {
            clean = true;
        } else if (std.mem.eql(u8, argv[i], "--")) {
            game_args = argv[i + 1 ..];
            break;
        } else {
            std.debug.print("gk-dev: unknown argument {s}\n{s}", .{ argv[i], usage });
            std.process.exit(1);
        }
    }

    const root = try Io.Dir.cwd().realPathFileAlloc(io, argv[2], arena);
    const state_dir = try std.fs.path.join(arena, &.{ root, ".gk-dev" });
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
    const lock_file = try cwd.createFile(io, lock_path, .{ .truncate = false });
    if (!try lock_file.tryLock(io, .exclusive)) {
        std.debug.print("gk-dev: another watcher already runs in {s}; stop it first\n", .{root});
        std.process.exit(1);
    }

    // Build numbers only go up across watcher runs, so a stale number never looks like a new build.
    if (cwd.readFileAlloc(io, w.status_path, arena, .limited(1 << 20))) |old| {
        const key = ".build = ";
        if (std.mem.indexOf(u8, old, key)) |at| {
            var end = at + key.len;
            while (end < old.len and std.ascii.isDigit(old[end])) end += 1;
            w.build = std.fmt.parseInt(u64, old[at + key.len .. end], 10) catch 0;
        }
    } else |_| {}
    cwd.deleteFile(io, w.status_path) catch {};
    if (clean) {
        w.log("clean: discarding {s}/cache and out; the next build compiles the dev profile from nothing", .{state_dir});
        inline for (.{ "cache", "out" }) |sub| {
            const path = try std.fs.path.join(arena, &.{ state_dir, sub });
            cwd.deleteTree(io, path) catch |err| w.log("cannot remove {s}: {t}", .{ path, err });
        }
    }

    if (builtin.os.tag != .windows) {
        const act: posix.Sigaction = .{
            .handler = .{ .handler = onSignal },
            .mask = posix.sigemptyset(),
            .flags = 0,
        };
        inline for (.{ posix.SIG.INT, posix.SIG.TERM, posix.SIG.HUP }) |sig| posix.sigaction(sig, &act, null);
        // `zig build dev` killed without a signal to us (it is our parent) must not leave a watcher and a game behind.
        if (builtin.os.tag == .linux) _ = std.os.linux.prctl(1, @intFromEnum(posix.SIG.TERM), 0, 0, 0);
    }

    const cache = try std.fs.path.join(arena, &.{ state_dir, "cache" });
    const nested = [_][]const u8{
        w.zig,             "build",   w.step,
        "--watch",         "-fincremental",
        "--color",         "off",
        "--summary",       "line",
        "--prefix",        prefix,
        "--cache-dir",     cache,
    };
    w.log("watching {s} (step {s}); status in {s}", .{ w.root, w.step, w.status_path });
    var last_failure_at: ?[]u8 = null;
    while (true) {
        var child = try std.process.spawn(io, .{
            .argv = &nested,
            .cwd = .{ .path = w.root },
            .stdin = .ignore,
            .stderr = .pipe,
        });
        if (child.id) |id| zig_pid.store(if (builtin.os.tag == .windows) 0 else id, .monotonic);
        const reader = try std.Thread.spawn(.{}, pump, .{ &w, child.stderr.? });
        const term = try child.wait(io);
        reader.join();
        zig_pid.store(0, .monotonic);

        // The build runner exits instead of watching when build.zig itself does not compile. Report it as a failed build,
        // then retry when a build file changes (or after a while).
        w.mutex.lockUncancelable(io);
        const text = try std.fmt.allocPrint(gpa, "zig build {f}", .{term});
        const errors = if (w.pending.items.len != 0) w.pending.items else &[_]Error{.{ .file = "", .line = 0, .column = 0, .message = text }};
        if (last_failure_at == null or !std.mem.eql(u8, last_failure_at.?, errors[0].message)) {
            w.build += 1;
            w.writeStatus(errors, false) catch |err| w.log("status not written: {t}", .{err});
            w.log("build {d} failed: the watcher stopped ({s}); retrying when build.zig changes", .{ w.build, text });
            if (last_failure_at) |old| gpa.free(old);
            last_failure_at = try gpa.dupe(u8, errors[0].message);
        }
        w.mutex.unlock(io);
        gpa.free(text);
        w.clearPending();
        try waitForBuildFileChange(&w, arena);
    }
}

fn waitForBuildFileChange(w: *Watcher, arena: Allocator) !void {
    const cwd = Io.Dir.cwd();
    const files = [_][]const u8{
        try std.fs.path.join(arena, &.{ w.root, "build.zig" }),
        try std.fs.path.join(arena, &.{ w.root, "build.zig.zon" }),
    };
    var before: [files.len]i96 = undefined;
    for (files, &before) |f, *t| t.* = mtime(w, cwd, f);
    var waited: u32 = 0;
    while (waited < 15000) : (waited += 200) {
        w.io.sleep(.fromMilliseconds(200), .awake) catch {};
        for (files, before) |f, t| if (mtime(w, cwd, f) != t) return;
    }
}

fn mtime(w: *Watcher, cwd: Io.Dir, path: []const u8) i96 {
    const stat = cwd.statFile(w.io, path, .{}) catch return 0;
    return stat.mtime.nanoseconds;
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
