//! Live restart with state (E3, docs/dev-loop.md "Live restart with state"), desktop dev builds. The `zig build dev`
//! watcher (`tools/gk-dev.zig`) starts an engine game with `GK_DEV_STATUS`, `GK_DEV_IMAGE` and `GK_DEV_BUILD`. The game
//! announces that it can restart with state (`NAME.live` beside the image: `build N`), watches the status file's
//! `.restart` at the frame boundary, and when the watcher asks it to restart into a newer build it writes its World image
//! (the `gk.app` snapshot plus this module's `gk.live` state: the window rectangle and the game's name) atomically and
//! exits with `exit_restart`. The new binary starts with `--gk-restore IMAGE` and the Loop restores it with migration.
//! Nothing here allocates per frame: the status poll is a stat every `poll_interval_ns` and a read of the file's tail.
const std = @import("std");
const builtin = @import("builtin");
const host = @import("../../root.zig");
const Watch = @import("../file_watch.zig").Watch;
const build_status = @import("../devtools/build_status.zig");

/// Desktop dev builds only: `--gk-restore` is a dev flag (release rejects it), and devices use snapshot push and load.
pub const enabled = host.devtools.enabled and !builtin.abi.isAndroid() and builtin.os.tag != .ios;

/// Exit codes the watcher reads (`tools/gk-dev.zig` keeps the same values): the image was written as asked, or the game
/// asks for a fresh World and the watcher starts it again without an image.
pub const exit_restart: u8 = 76;
pub const exit_fresh: u8 = 75;

/// The image state entry beside `gk.app`.
pub const state_name = "gk.live";
const state_version: u32 = 1;
/// How often the status file is looked at. A few times a second is enough to notice a build; this is faster so a restart
/// stays inside its 500 ms budget (a stat costs about a microsecond).
pub const poll_interval_ns = 50 * std.time.ns_per_ms;
/// The F5 key while the watcher runs the game (and `gk-ctl fresh`): start again with a fresh World.
pub const fresh_key = host.sdl.SDLK_F5;
/// How long the overlay names the fields a restore reset.
pub const notice_ns = 10 * std.time.ns_per_s;

pub const Rect = struct { x: i32, y: i32, w: i32, h: i32 };

/// The `gk.live` state: u32 version, u8 has-window, i32 x, y, w, h, u32 name length, name bytes (little-endian).
pub const max_state = 4 + 1 + 16 + 4 + max_name;
const max_name = 128;

pub fn encodeState(buf: *[max_state]u8, window: ?Rect, game: []const u8) []const u8 {
    const name = game[0..@min(game.len, max_name)];
    std.mem.writeInt(u32, buf[0..4], state_version, .little);
    buf[4] = @intFromBool(window != null);
    const r = window orelse Rect{ .x = 0, .y = 0, .w = 0, .h = 0 };
    inline for (.{ r.x, r.y, r.w, r.h }, 0..) |v, i| std.mem.writeInt(i32, buf[5 + 4 * i ..][0..4], v, .little);
    std.mem.writeInt(u32, buf[21..25], @intCast(name.len), .little);
    @memcpy(buf[25..][0..name.len], name);
    return buf[0 .. 25 + name.len];
}

pub const Decoded = struct { window: ?Rect, game: []const u8 };

/// Null when the bytes are not a `gk.live` state this build reads.
pub fn decodeState(bytes: []const u8) ?Decoded {
    if (bytes.len < 25 or std.mem.readInt(u32, bytes[0..4], .little) != state_version or bytes[4] > 1) return null;
    const n = std.mem.readInt(u32, bytes[21..25], .little);
    if (n > max_name or bytes.len != 25 + n) return null;
    var r: Rect = undefined;
    inline for (.{ &r.x, &r.y, &r.w, &r.h }, 0..) |p, i| p.* = std.mem.readInt(i32, bytes[5 + 4 * i ..][0..4], .little);
    const window: ?Rect = if (bytes[4] == 1 and r.w > 0 and r.h > 0) r else null;
    return .{ .window = window, .game = bytes[25..] };
}

/// What an image given to `--gk-restore` allows, read before anything starts: restore it (with the image's seed and
/// window), or start a fresh World and say why.
pub const Plan = union(enum) {
    restore: struct { seed: u64, ticks: u64, window: ?Rect, game_build: u64 },
    fresh: []const u8,
};

pub fn plan(image: []const u8, game: []const u8) Plan {
    const info = host.engine.world.snapshot.inspect(image) catch |err| return .{ .fresh = switch (err) {
        error.UnsupportedVersion => "the image is of another World image version",
        else => "the image is not a World image (bad header or sections)",
    } };
    const app = info.state("gk.app") orelse return .{ .fresh = "the image has no gk.app state" };
    if (app.len != 16) return .{ .fresh = "the image's gk.app state is damaged" };
    var window: ?Rect = null;
    if (info.state(state_name)) |bytes| {
        const d = decodeState(bytes) orelse return .{ .fresh = "the image's gk.live state is damaged" };
        if (!std.mem.eql(u8, d.game, game[0..@min(game.len, max_name)])) return .{ .fresh = "the image is of another game" };
        window = d.window;
    }
    return .{ .restore = .{
        .ticks = std.mem.readInt(u64, app[0..8], .little),
        .seed = std.mem.readInt(u64, app[8..16], .little),
        .window = window,
        .game_build = info.game_build,
    } };
}

/// An image `plan` allows restoring, with the run it continues.
pub const Restore = struct { image: []const u8, seed: u64, ticks: u64 };

/// The `.restart = N` field in the tail of the watcher's status file, or null.
pub fn parseRestart(tail: []const u8) ?u64 {
    const key = ".restart = ";
    const at = std.mem.lastIndexOf(u8, tail, key) orelse return null;
    const rest = tail[at + key.len ..];
    const end = std.mem.indexOfNone(u8, rest, "0123456789") orelse rest.len;
    if (end == 0) return null;
    return std.fmt.parseInt(u64, rest[0..end], 10) catch null;
}

/// An environment variable copied into `buf`, or null when it is unset, empty or does not fit.
fn env(comptime name: [:0]const u8, buf: []u8) ?[]const u8 {
    if (comptime builtin.os.tag == .windows) {
        const environ: std.process.Environ = .{ .block = .global };
        const wide = environ.getWindows(std.unicode.utf8ToUtf16LeStringLiteral(name)) orelse return null;
        if (wide.len == 0 or wide.len * 3 > buf.len) return null;
        return buf[0..std.unicode.wtf16LeToWtf8(buf, wide)];
    }
    const value = std.mem.span(std.c.getenv(name) orelse return null);
    if (value.len == 0 or value.len > buf.len) return null;
    @memcpy(buf[0..value.len], value);
    return buf[0..value.len];
}

const io = std.Io.Threaded.global_single_threaded.io();
const path_bytes = 4096;
const tail_bytes = 160;
/// How often a failed announce is tried again.
pub const announce_retry_ns: u64 = std.time.ns_per_s;

/// The running game's side of the live restart, kept by the Loop. `active` only under the watcher (all three variables
/// set) in a desktop dev build.
pub const Live = struct {
    active: bool = false,
    /// `--gk-restore`: the image the Loop restores over the World after the game's `start`; borrowed from the host during init.
    restore: ?Restore = null,
    /// The image restored (`report` says what migration did), or it failed and the game started fresh.
    restored: bool = false,
    report: host.engine.world.RestoreReport = .{},
    /// The build this game was launched for (`GK_DEV_BUILD`); a `.restart` above it asks for a restart.
    build: u64 = 0,
    /// The `.restart` build that asked for the restart in progress.
    restart_to: u64 = 0,
    /// `build N` is in `NAME.live`; until it is, `announce` retries at most once per `announce_retry_ns`.
    announced: bool = false,
    /// When `announce` may try again after a failed write (`SDL_GetTicksNS`); 0 before the first failure.
    announce_next_ns: u64 = 0,
    status_buf: [path_bytes]u8 = undefined,
    image_buf: [path_bytes]u8 = undefined,
    status_path: []const u8 = "",
    image_path: []const u8 = "",
    watch: ?Watch = null,
    tail: [tail_bytes]u8 = undefined,
    /// A fresh World was asked for (`gk-ctl fresh`, the F5 key); the next boundary exits with `exit_fresh`.
    fresh_requested: bool = false,
    /// The Loop's copy of the World before the tick in progress is whole (GKIT-D69): a held tick failure restarts from
    /// it, so the fixed code runs that tick again.
    pre_ok: bool = false,
    /// Time spent in the pre-tick capture and the ticks it ran for, logged at the restart.
    pre_ns: u64 = 0,
    pre_ticks: u64 = 0,
    /// The overlay notice after a restore that reset fields, until `notice_until` (SDL ticks).
    notice: [192]u8 = undefined,
    notice_len: usize = 0,
    notice_until: u64 = 0,
    note: host.profiler.Overlay = .{},

    /// Reads the watcher's variables. Inactive outside the watcher.
    pub fn attach(l: *Live) void {
        if (!enabled) return;
        l.status_path = build_status.pathFromEnv() orelse return;
        if (l.status_path.len > l.status_buf.len) return;
        @memcpy(l.status_buf[0..l.status_path.len], l.status_path);
        l.status_path = l.status_buf[0..l.status_path.len];
        l.image_path = env("GK_DEV_IMAGE", &l.image_buf) orelse return;
        var digits: [24]u8 = undefined;
        l.build = std.fmt.parseInt(u64, env("GK_DEV_BUILD", &digits) orelse return, 10) catch return;
        l.watch = .{ .path = l.status_path, .dir = std.Io.Dir.cwd(), .interval_ns = poll_interval_ns };
        l.active = true;
    }

    /// True once the watcher asked for a restart into a newer build. A stat every `poll_interval_ns`; the file's tail is
    /// read only when it changed.
    pub fn restartWanted(l: *Live, now_ns: u64) bool {
        const watch = &(l.watch orelse return false);
        const before = watch.seen;
        if (!watch.poll(io, now_ns)) return false;
        const n = l.readTail(watch) catch {
            // Not seen yet: the next poll reads it again.
            watch.seen = before;
            return false;
        };
        const restart = parseRestart(l.tail[0..n]) orelse return false;
        if (restart <= l.build) return false;
        l.restart_to = restart;
        return true;
    }

    fn readTail(l: *Live, watch: *const Watch) !usize {
        const file = try watch.dir.openFile(io, watch.path, .{});
        defer file.close(io);
        const size = try file.length(io);
        const t: usize = @intCast(@min(size, tail_bytes));
        return file.readPositionalAll(io, l.tail[0..t], size - t);
    }

    /// `NAME.live` beside the image: `build N`. Written once the game runs, so the watcher knows it can ask for an image.
    /// The Loop calls this at every boundary until `announced`; a failed write is retried once `announce_retry_ns` has
    /// passed, and only the first failure is logged.
    pub fn announce(l: *Live, now_ns: u64) void {
        if (l.announced or now_ns < l.announce_next_ns) return;
        l.announced = l.writeLive("build", l.build, l.announce_next_ns == 0);
        if (!l.announced) l.announce_next_ns = @max(now_ns, 1) + announce_retry_ns;
    }

    /// The image at `image_path`, atomically (a temporary file, then a rename); then `restarted N` in `NAME.live`, so the
    /// watcher uses the image without waiting for the exit.
    pub fn writeImage(l: *const Live, bytes: []const u8) !void {
        try writeAtomic(l.image_path, bytes);
        // Not fatal: the watcher also takes an image newer than its request once the game exits.
        _ = l.writeLive("restarted", l.restart_to, true);
    }

    fn writeLive(l: *const Live, comptime key: []const u8, build: u64, log_failure: bool) bool {
        if (!l.active) return true;
        var path_buf: [path_bytes + 8]u8 = undefined;
        const path = livePath(&path_buf, l.image_path) orelse return true;
        var line: [48]u8 = undefined;
        const text = std.fmt.bufPrint(&line, key ++ " {d}\n", .{build}) catch unreachable;
        writeAtomic(path, text) catch |err| {
            if (log_failure) log("live: cannot write {s} ({s}); retrying", .{ path, @errorName(err) });
            return false;
        };
        return true;
    }

    pub fn deleteImage(l: *const Live) void {
        std.Io.Dir.cwd().deleteFile(io, l.image_path) catch {};
    }

    pub fn setNotice(l: *Live, now_ns: u64, text: []const u8) void {
        l.notice_len = @min(text.len, l.notice.len);
        @memcpy(l.notice[0..l.notice_len], text[0..l.notice_len]);
        l.notice_until = now_ns + notice_ns;
    }
};

/// `X.gkimg` -> `X.live`.
pub fn livePath(buf: []u8, image_path: []const u8) ?[]const u8 {
    const stem = if (std.mem.endsWith(u8, image_path, ".gkimg")) image_path[0 .. image_path.len - ".gkimg".len] else image_path;
    return std.fmt.bufPrint(buf, "{s}.live", .{stem}) catch null;
}

fn writeAtomic(path: []const u8, bytes: []const u8) !void {
    var tmp_buf: [path_bytes + 8]u8 = undefined;
    const tmp = try std.fmt.bufPrint(&tmp_buf, "{s}.tmp", .{path});
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |dir| cwd.createDirPath(io, dir) catch {};
    try cwd.writeFile(io, .{ .sub_path = tmp, .data = bytes });
    try cwd.rename(tmp, cwd, path, io);
}

/// Reads the image `--gk-restore` names; null (and logged) when it cannot be read: the game then starts fresh.
pub fn readImage(gpa: std.mem.Allocator, path: []const u8) ?[]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 30)) catch |err| {
        log("live: cannot read the restore image {s} ({s}); starting a fresh World", .{ path, @errorName(err) });
        return null;
    };
}

pub fn log(comptime fmt: []const u8, args: anytype) void {
    var buf: [320]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, fmt, args) catch buf[0..];
    host.sdl.SDL_Log("%.*s", @as(c_int, @intCast(text.len)), text.ptr);
}

test "live: the gk.live state round trips, and damage or another game is refused" {
    var buf: [max_state]u8 = undefined;
    const bytes = encodeState(&buf, .{ .x = -10, .y = 20, .w = 540, .h = 1080 }, "units");
    const d = decodeState(bytes).?;
    try std.testing.expectEqual(Rect{ .x = -10, .y = 20, .w = 540, .h = 1080 }, d.window.?);
    try std.testing.expectEqualStrings("units", d.game);
    try std.testing.expect(decodeState(encodeState(&buf, null, "x")).?.window == null);
    try std.testing.expect(decodeState(bytes[0 .. bytes.len - 1]) == null);
    var bad = buf;
    bad[0] = 9;
    try std.testing.expect(decodeState(bad[0..bytes.len]) == null);
}

test "live: a failed announce is retried at most once a second, and logged once" {
    var path_buf: [64]u8 = undefined;
    // A directory that does not exist: every write fails.
    var l: Live = .{ .active = true, .image_path = try std.fmt.bufPrint(&path_buf, "/nonexistent-gk-live-test/x.gkimg", .{}) };
    l.announce(5);
    try std.testing.expect(!l.announced);
    try std.testing.expectEqual(5 + announce_retry_ns, l.announce_next_ns);
    l.announce(5 + announce_retry_ns - 1); // too soon: not tried
    try std.testing.expectEqual(5 + announce_retry_ns, l.announce_next_ns);
    l.announce(5 + announce_retry_ns);
    try std.testing.expectEqual(5 + 2 * announce_retry_ns, l.announce_next_ns);
    l.active = false; // inactive: nothing to write, so it counts as announced
    l.announce(5 + 2 * announce_retry_ns);
    try std.testing.expect(l.announced);
}

test "live: the status tail names the restart build" {
    try std.testing.expectEqual(@as(?u64, 12), parseRestart(".started = 5,\n    .restart = 12,\n    .building = false,\n}\n"));
    try std.testing.expectEqual(@as(?u64, null), parseRestart(".started = 5,\n    .building = false,\n}\n"));
    try std.testing.expectEqual(@as(?u64, null), parseRestart(".restart = x"));
    var path_buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("/a/.gk-dev/restart/game.live", livePath(&path_buf, "/a/.gk-dev/restart/game.gkimg").?);
}
