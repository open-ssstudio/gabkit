//! Live restart with state, end to end (docs/dev-loop.md "Live restart with state"), Linux: the gk-dev watcher runs a fake
//! `zig build --watch` (`tests/live/fake_zig.zig`) that installs version 1 of `tests/live/game.zig`, then version 2 with a
//! changed World. Checks that the running game wrote its image and exited when asked, that version 2 restored it (kept
//! fields survive, the field that cannot convert is reset and listed, the removed one dropped, the added one keeping the
//! value `start` gave it, the game's `start` ran first and the image overwrote what it wrote, a list version 1 never
//! started is the one version 2's `start` sized, a plugin's `ready` sees the restored World, the tick continues), that
//! gk-ctl re-attaches through the discovery file, that a build landing while the restored game starts (before it
//! announces) restores the same image again, that `gk-ctl fresh` starts a fresh World, and that a held tick failure
//! restarts the next build from the World before that tick (GKIT-D69), which runs the tick again. It also checks that the game runs
//! from its per-build copy beside the install path (`.gk-run-live-N`, never `bin/live` itself), that each copy goes with its game, and that
//! `--no-run` builds and writes the status but starts no game (first, without a GPU). Prints the time from the build's end to the first restored frame.
//! Arguments: gk-dev, the fake zig, game v1, game v2, gk-ctl, a scratch directory, a label for the timing line.
const std = @import("std");
const Io = std.Io;

const H = struct {
    a: std.mem.Allocator,
    io: Io,
    work: []const u8,
    log_path: []const u8,
    ctl: []const u8,
    out: []const u8,

    fn log(h: H) []const u8 {
        return Io.Dir.cwd().readFileAlloc(h.io, h.log_path, h.a, .limited(64 << 20)) catch "";
    }

    /// Waits until the watcher's log holds `needle` after byte `from`; returns where it starts.
    fn waitFor(h: H, needle: []const u8, from: usize, seconds: u32) !usize {
        var waited: u32 = 0;
        while (waited < seconds * 100) : (waited += 1) {
            const text = h.log();
            if (text.len > from) if (std.mem.indexOfPos(u8, text, from, needle)) |at| return at;
            for ([_][]const u8{ "SwapchainInit", "GpuUnavailable" }) |reason| if (std.mem.indexOf(u8, text, reason) != null) return error.NoGpu;
            if (std.mem.indexOf(u8, text, "\nerror: ") != null) {
                std.debug.print("live restart: the watcher or the game failed; watcher log:\n{s}\n", .{text});
                return error.Failed;
            }
            try h.io.sleep(.fromMilliseconds(10), .awake);
        }
        std.debug.print("live restart: timed out waiting for \"{s}\"; watcher log:\n{s}\n", .{ needle, h.log() });
        return error.Timeout;
    }

    fn gk(h: H, args: []const []const u8) !std.process.RunResult {
        const argv = try h.a.alloc([]const u8, args.len + 3);
        argv[0] = h.ctl;
        argv[1] = "--dir";
        argv[2] = h.out;
        @memcpy(argv[3..], args);
        return std.process.run(h.a, h.io, .{ .argv = argv, .timeout = .{ .duration = .{ .raw = .fromSeconds(30), .clock = .awake } } });
    }

    /// The game's tick count from `gk-ctl get engine`.
    fn ticks(h: H) !u64 {
        const r = try h.gk(&.{ "get", "engine" });
        return number(r.stdout, "\"ticks\":") catch {
            std.debug.print("gk-ctl get engine: {s} {s}\n", .{ r.stdout, r.stderr });
            return error.UnexpectedReply;
        };
    }

    /// Waits until the game has run `n` ticks.
    fn waitTicks(h: H, n: u64) !void {
        var waited: u32 = 0;
        while (try h.ticks() < n) : (waited += 1) {
            if (waited > 3000) return error.Timeout;
            try h.io.sleep(.fromMilliseconds(10), .awake);
        }
    }

    fn expectCtl(h: H, args: []const []const u8, needle: []const u8) !void {
        const r = try h.gk(args);
        if (!std.meta.eql(r.term, std.process.Child.Term{ .exited = 0 }) or std.mem.indexOf(u8, r.stdout, needle) == null) {
            std.debug.print("gk-ctl {s}: {any}\nstdout: {s}\nstderr: {s}\n", .{ args[0], r.term, r.stdout, r.stderr });
            return error.UnexpectedReply;
        }
    }
};

fn field(line: []const u8, key: []const u8) ?[]const u8 {
    const at = std.mem.indexOf(u8, line, key) orelse return null;
    const rest = line[at + key.len ..];
    return rest[0 .. std.mem.indexOfAny(u8, rest, " \n,") orelse rest.len];
}

fn number(line: []const u8, key: []const u8) !u64 {
    return std.fmt.parseInt(u64, field(line, key) orelse return error.MissingField, 10);
}

/// The record of the running game in the watcher's lock file: `game PID START EXE`. Null when none is listed.
const GameRecord = struct { pid: i32, exe: []const u8 };

fn gameRecord(a: std.mem.Allocator, io: Io, lock_path: []const u8) !?GameRecord {
    const text = Io.Dir.cwd().readFileAlloc(io, lock_path, a, .limited(1 << 16)) catch return null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "game ")) continue;
        var parts = std.mem.splitScalar(u8, line["game ".len..], ' ');
        const pid = try std.fmt.parseInt(i32, parts.next() orelse return null, 10);
        _ = parts.next();
        return .{ .pid = pid, .exe = parts.rest() };
    }
    return null;
}

/// Whether `dir` holds a file whose name starts with `.gk-run-`.
fn hasRunCopy(io: Io, dir: []const u8) !bool {
    var d = try Io.Dir.cwd().openDir(io, dir, .{ .iterate = true });
    defer d.close(io);
    var it = d.iterate();
    while (try it.next(io)) |entry| if (std.mem.startsWith(u8, entry.name, ".gk-run-")) return true;
    return false;
}

/// The game runs from `exe`, a copy named for the build beside the install path `bin`, and not from `bin` itself.
fn expectRunsFromCopy(a: std.mem.Allocator, io: Io, lock_path: []const u8, bin: []const u8, build: u64) !GameRecord {
    const rec = (try gameRecord(a, io, lock_path)) orelse {
        std.debug.print("live restart: the lock file lists no game\n", .{});
        return error.NoGame;
    };
    const want = try std.fmt.allocPrint(a, "{s}/.gk-run-live-{d}", .{ std.fs.path.dirname(bin).?, build });
    var link: [std.fs.max_path_bytes]u8 = undefined;
    const target = try std.fmt.bufPrint(&link, "/proc/{d}/exe", .{rec.pid});
    var real: [std.fs.max_path_bytes]u8 = undefined;
    const n = try Io.Dir.cwd().readLink(io, target, &real);
    if (!std.mem.eql(u8, rec.exe, want) or !std.mem.eql(u8, real[0..n], want) or std.mem.eql(u8, real[0..n], bin)) {
        std.debug.print("live restart: the game runs from {s} (record {s}), want {s}, never {s}\n", .{ real[0..n], rec.exe, want, bin });
        return error.WrongExe;
    }
    return rec;
}

fn lineAt(text: []const u8, at: usize) []const u8 {
    return text[at .. std.mem.indexOfScalarPos(u8, text, at, '\n') orelse text.len];
}

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const given = try init.minimal.args.toSlice(a);
    if (given.len != 8) return error.Usage;
    const args = try a.dupe([]const u8, given);
    // The watcher runs the fake zig and the game from other directories.
    for (args[1..6]) |*path| path.* = try Io.Dir.cwd().realPathFileAlloc(io, path.*, a);
    const work = try Io.Dir.cwd().realPathFileAlloc(io, blk: {
        try Io.Dir.cwd().createDirPath(io, args[6]);
        break :blk args[6];
    }, a);
    const cwd = Io.Dir.cwd();
    const root = try std.fs.path.join(a, &.{ work, "root" });
    // A rerun starts from nothing: no state, no discovery files, no trigger.
    cwd.deleteTree(io, root) catch {};
    const out = try std.fs.path.join(a, &.{ work, "out" });
    cwd.deleteTree(io, out) catch {};
    try cwd.createDirPath(io, root);
    const trigger = try std.fs.path.join(a, &.{ work, "trigger" });
    cwd.deleteFile(io, trigger) catch {};
    const trigger2 = try std.fs.path.join(a, &.{ work, "trigger2" });
    cwd.deleteFile(io, trigger2) catch {};
    const log_path = try std.fs.path.join(a, &.{ work, "watcher.log" });
    cwd.deleteFile(io, log_path) catch {};
    const h: H = .{ .a = a, .io = io, .work = work, .log_path = log_path, .ctl = args[5], .out = out };

    const env = init.environ_map;
    // The build runner's progress pipe is not the watcher's to hand down.
    _ = env.swapRemove("ZIG_PROGRESS");
    try env.put("LIVE_V1", args[3]);
    try env.put("LIVE_V2", args[4]);
    try env.put("LIVE_BIN", "bin/live");
    try env.put("LIVE_TRIGGER", trigger);
    try env.put("LIVE_TRIGGER2", trigger2);
    const trigger3 = try std.fs.path.join(a, &.{ work, "trigger3" });
    cwd.deleteFile(io, trigger3) catch {};
    try env.put("LIVE_TRIGGER3", trigger3);
    const fail = try std.fs.path.join(a, &.{ work, "fail" });
    cwd.deleteFile(io, fail) catch {};
    try env.put("LIVE_FAIL", fail);
    try env.put("LIVE_ANNOUNCE", try std.fs.path.join(a, &.{ root, ".gk-dev", "restart", "live.live" }));
    try env.put("XDG_DATA_HOME", try std.fs.path.join(a, &.{ work, "prefs" }));
    try noRun(a, io, args, work, h, env);
    var watcher = try std.process.spawn(io, .{
        .argv = &.{ "sh", "-c", try std.fmt.allocPrint(a, "exec \"$0\" \"$@\" > '{s}' 2>&1", .{log_path}), args[1], args[2], root, "dev", "bin/live", "--", "--gk-headless", "--gk-listen=0", "--gk-out", out },
        .environ_map = env,
        .stdin = .ignore,
    });
    const pid = watcher.id.?;
    var stopped = false;
    defer if (!stopped) {
        std.posix.kill(pid, .TERM) catch {};
        _ = watcher.wait(io) catch {};
    };

    _ = h.waitFor("live v1 tick 30", 0, 120) catch |err| switch (err) {
        error.NoGpu => {
            std.debug.print("live restart test skipped (no GPU)\n", .{});
            return;
        },
        else => return err,
    };
    const restart_dir = try std.fs.path.join(a, &.{ root, ".gk-dev", "restart" });
    const image = try std.fs.path.join(a, &.{ restart_dir, "live.gkimg" });
    try cwd.access(io, try std.fs.path.join(a, &.{ restart_dir, "live.live" }), .{});
    try h.expectCtl(&.{ "get", "engine" }, "\"history\":{\"on\":true");
    // D1: version 1 rewinds to tick 25 and waits paused in history; the restart carries the World at 25 and the log
    // after it to version 2, whose World type changed, so its replay skips the hash check and says so.
    try h.expectCtl(&.{ "rewind", "25" }, "\"in_history\":true");
    // The game runs from its copy of the install path, never from it: the incremental linker rewrites the install path's source.
    const bin = try std.fs.path.join(a, &.{ root, ".gk-dev", "out", "bin", "live" });
    const lock = try std.fs.path.join(a, &.{ root, ".gk-dev", "watcher.lock" });
    _ = try expectRunsFromCopy(a, io, lock, bin, 1);

    const mark = h.log().len;
    try cwd.writeFile(io, .{ .sub_path = trigger, .data = "" });
    const frame_at = try h.waitFor("live v2 first frame build=2", mark, 60);
    _ = try h.waitFor("history: carried", mark, 60);
    try h.expectCtl(&.{ "get", "engine" }, "\"in_history\":true");
    try h.expectCtl(&.{ "replay-to", "head" }, "\"check_skipped\"");
    const first = try h.waitFor("live v2 first tick build=2", mark, 60);
    try h.expectCtl(&.{"resume"}, "\"paused\":false");
    const text = h.log();
    const tick_line = lineAt(text, first);
    const ticks = try number(tick_line, "ticks=");
    const counter = try number(tick_line, "counter=");
    var bad = false;
    if (counter != ticks or ticks != 25) bad = true; // the restored tick continues where version 1 stopped (its rewind)
    if (try number(tick_line, "kept=") != 42) bad = true; // the image's value over the 1 that `start` wrote
    if (!std.mem.eql(u8, field(tick_line, "push=") orelse "", "ok") or !std.mem.eql(u8, field(tick_line, "drops=") orelse "", "2/64")) bad = true;
    if (try number(tick_line, "added=") != 11) bad = true; // `start`'s value, not the default 9
    if (!std.mem.eql(u8, field(tick_line, "kind=") orelse "", "b")) bad = true;
    if (!std.mem.eql(u8, field(tick_line, "units=") orelse "", "ok")) bad = true;
    const after = text[mark..];
    for ([_][]const u8{ ".kind reset to its default", ".removed dropped", ".added added", "live: restored the World", "live v2 start build=2", "live v2 probe ready build=2 kept=42" }) |needle| {
        if (std.mem.indexOf(u8, after, needle) == null) {
            std.debug.print("live restart: the log after the rebuild lacks \"{s}\"\n", .{needle});
            bad = true;
        }
    }
    if (bad) {
        std.debug.print("live restart: wrong restored state: {s}\nwatcher log:\n{s}\n", .{ tick_line, text });
        return error.WrongState;
    }
    // Build 2 runs from its own copy, and build 1's went with its game.
    _ = try expectRunsFromCopy(a, io, lock, bin, 2);
    if (cwd.access(io, try std.fs.path.join(a, &.{ root, ".gk-dev", "out", "bin", ".gk-run-live-1" }), .{})) |_| return error.CopyKept else |_| {}
    // The image stays until the next restart, so a crash repeats it.
    try cwd.access(io, image, .{});

    // Build finished (the watcher's status) to the first restored frame.
    const status = try cwd.readFileAlloc(io, try std.fs.path.join(a, &.{ root, ".gk-dev", "status.zon" }), a, .limited(1 << 20));
    const finished: i64 = @intCast(try number(status, ".finished = "));
    const frame_ns: i64 = @intCast(try number(lineAt(text, frame_at), "real_ns="));
    std.debug.print("live restart ({s}): build finished -> first restored frame {d:.1} ms\n", .{ args[7], @as(f64, @floatFromInt(frame_ns - finished)) / std.time.ns_per_ms });

    // gk-ctl finds the restarted game through its discovery file.
    try h.expectCtl(&.{ "get", "engine" }, "\"ticks\":");

    // Two builds back to back: the second lands while the game restored for the first starts, before it announces. The
    // image is still current, so the last build restores it too and the state survives. The game is in history first:
    // build 4 has the same World type but changes `added` every tick, so its replay of the carried log reports where
    // the run first differs from build 2's (the hash of each image after the cursor).
    try h.waitTicks(220);
    try h.expectCtl(&.{ "rewind", "-130" }, "\"in_history\":true");
    // Either wording: within the start window the image is current, past it maybe a few ticks stale; both reuse it.
    const reuse_msg = "build 4: the game restored from the image has not announced";
    const mark2 = h.log().len;
    try cwd.writeFile(io, .{ .sub_path = trigger2, .data = "" });
    const announced = try h.waitFor(reuse_msg, mark2, 60);
    _ = try h.waitFor("history: carried", announced, 60);
    _ = try h.waitFor("live v2 first frame build=4", announced, 60);
    try h.expectCtl(&.{ "replay-to", "head" }, "\"diverged\":{\"from\":");
    const last_at = try h.waitFor("live v2 first tick build=4", mark2, 60);
    try h.expectCtl(&.{"resume"}, "\"paused\":false");
    const log2 = h.log();
    const last_line = lineAt(log2, last_at);
    const reused = std.mem.indexOfPos(u8, log2, mark2, reuse_msg) != null;
    const probed = std.mem.indexOfPos(u8, log2, mark2, "live v2 probe ready build=4 kept=42") != null;
    if (!reused or !probed or try number(last_line, "kept=") != 42 or try number(last_line, "counter=") != try number(last_line, "ticks=") or
        try number(last_line, "ticks=") < ticks or !std.mem.eql(u8, field(last_line, "push=") orelse "", "ok"))
    {
        std.debug.print("live restart: the state did not survive two quick builds: {s}\nwatcher log:\n{s}\n", .{ last_line, h.log() });
        return error.WrongState;
    }
    try h.expectCtl(&.{ "get", "engine" }, "\"ticks\":");

    // A fresh World: the game exits and the watcher starts it again without the image.
    const fresh_mark = h.log().len;
    try h.expectCtl(&.{"fresh"}, "\"ok\":true");
    const fresh_at = try h.waitFor("live v2 first tick build=4", fresh_mark, 60);
    const fresh_line = lineAt(h.log(), fresh_at);
    if (try number(fresh_line, "kept=") != 1 or try number(fresh_line, "ticks=") != 0) {
        std.debug.print("live restart: `fresh` did not start a fresh World: {s}\n", .{fresh_line});
        return error.WrongState;
    }
    if (cwd.access(io, image, .{})) |_| return error.ImageKeptAfterFresh else |_| {}
    try h.expectCtl(&.{ "get", "engine" }, "\"ticks\":");

    // A tick fails (adding 1000 to the counter first) and is held; the fixed build 5 restarts from the World before it.
    const fail_mark = h.log().len;
    try cwd.writeFile(io, .{ .sub_path = fail, .data = "" });
    const failed_at = try h.waitFor("live v2 tick failed build=4", fail_mark, 60);
    const failed_tick = try number(lineAt(h.log(), failed_at), "ticks=");
    try cwd.writeFile(io, .{ .sub_path = trigger3, .data = "" });
    const fixed_at = try h.waitFor("live v2 first tick build=5", failed_at, 60);
    const log3 = h.log();
    const fixed_line = lineAt(log3, fixed_at);
    const held_note = try std.fmt.allocPrint(a, "the image is the World before that tick (tick {d})", .{failed_tick});
    if (std.mem.indexOfPos(u8, log3, failed_at, held_note) == null or try number(fixed_line, "ticks=") != failed_tick or
        try number(fixed_line, "counter=") != failed_tick)
    {
        std.debug.print("live restart: the held tick failure did not restart from the World before tick {d}: {s}\nwatcher log:\n{s}\n", .{ failed_tick, fixed_line, log3 });
        return error.WrongState;
    }
    // The watcher's orderly stop takes the game and its copy with it.
    std.posix.kill(pid, .TERM) catch {};
    _ = watcher.wait(io) catch {};
    stopped = true;
    if (try hasRunCopy(io, std.fs.path.dirname(bin).?)) {
        std.debug.print("live restart: a run copy is left after the watcher stopped\n", .{});
        return error.CopyKept;
    }
    std.debug.print("live restart test passed\n", .{});
}

/// `--no-run`: the watcher builds (the fake zig installs version 1) and writes the status, and starts no game.
fn noRun(a: std.mem.Allocator, io: Io, args: []const []const u8, work: []const u8, h: H, env: *std.process.Environ.Map) !void {
    const cwd = Io.Dir.cwd();
    const root = try std.fs.path.join(a, &.{ work, "root-no-run" });
    cwd.deleteTree(io, root) catch {};
    try cwd.createDirPath(io, root);
    const log_path = try std.fs.path.join(a, &.{ work, "no-run.log" });
    var watcher = try std.process.spawn(io, .{
        .argv = &.{ "sh", "-c", try std.fmt.allocPrint(a, "exec \"$0\" \"$@\" > '{s}' 2>&1", .{log_path}), args[1], args[2], root, "dev", "bin/live", "--no-run", "--", "--gk-headless", "--gk-out", h.out },
        .environ_map = env,
        .stdin = .ignore,
    });
    const pid = watcher.id.?;
    defer {
        std.posix.kill(pid, .TERM) catch {};
        _ = watcher.wait(io) catch {};
    }
    const status_path = try std.fs.path.join(a, &.{ root, ".gk-dev", "status.zon" });
    var waited: u32 = 0;
    while (true) : (waited += 1) {
        const status = cwd.readFileAlloc(io, status_path, a, .limited(1 << 20)) catch "";
        if (std.mem.indexOf(u8, status, ".ok = true") != null and std.mem.indexOf(u8, status, ".building = false") != null) break;
        if (waited > 3000) {
            std.debug.print("live restart: --no-run published no build; log:\n{s}\n", .{cwd.readFileAlloc(io, log_path, a, .limited(1 << 20)) catch ""});
            return error.Timeout;
        }
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    // Long enough for the launch the build would have caused (it follows within about 10 ms plus the hash of the binary).
    try io.sleep(.fromMilliseconds(1500), .awake);
    const bin_dir = try std.fs.path.join(a, &.{ root, ".gk-dev", "out", "bin" });
    const lock = try std.fs.path.join(a, &.{ root, ".gk-dev", "watcher.lock" });
    const log = cwd.readFileAlloc(io, log_path, a, .limited(1 << 20)) catch "";
    try cwd.access(io, try std.fs.path.join(a, &.{ bin_dir, "live" }), .{});
    if ((try gameRecord(a, io, lock)) != null or try hasRunCopy(io, bin_dir) or std.mem.indexOf(u8, log, "live v1") != null) {
        std.debug.print("live restart: --no-run started a game; log:\n{s}\n", .{log});
        return error.GameStarted;
    }
    std.debug.print("live restart: --no-run built and started no game\n", .{});
}
