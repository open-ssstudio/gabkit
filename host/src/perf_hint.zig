//! Android performance hint session (ADPF), docs/host.md "Performance hint session". One session holds the frame thread. Each
//! frame reports the CPU work the thread did (its time in `advance` minus the time it was blocked in the swapchain acquire,
//! the presenting submit and frame fence waits) against a target of one frame period, and the system sets CPU clocks from
//! that. Everything is the NDK C API (API 33, looked up with `dlsym` so `min_sdk` 29 still loads): no JNI and no allocation
//! per frame. Where the symbols do not exist, and on desktop and iOS, every call is a no-op.
//!
//! Main thread only, except `stamp`, `noteSince` and `writeJson`, which are safe from any thread.
const std = @import("std");
const builtin = @import("builtin");
const host = @import("../root.zig");
const sdl = host.sdl;

/// What `get power` reports as `hint.state`.
pub const State = enum(u8) {
    /// Switched off by `Config.power.performance_hints` or `setEnabled(false)`.
    off,
    /// The platform has no performance hint API (desktop, iOS, Android below API 33).
    unsupported,
    /// The platform refused to create a session; not retried.
    failed,
    /// Enabled, with no session right now: in the background, or no frame target (an uncapped GPU measurement).
    idle,
    /// A session is open and each frame reports its CPU work to it.
    active,
};

const Session = anyopaque;

/// The NDK entry points, looked up at run time. A test fills it with fakes.
const Api = struct {
    get_manager: *const fn () callconv(.c) ?*anyopaque,
    create: *const fn (*anyopaque, [*]const i32, usize, i64) callconv(.c) ?*Session,
    update_target: *const fn (*Session, i64) callconv(.c) c_int,
    report: *const fn (*Session, i64) callconv(.c) c_int,
    close: *const fn (*Session) callconv(.c) void,
    /// API 35; null before.
    prefer_efficiency: ?*const fn (*Session, bool) callconv(.c) c_int,
};

var api: ?Api = null;
var api_resolved = false;

var wanted = false;
var efficiency = false;
/// Where the NDK API can exist; a unit test counts, with its fake table.
const platform_supported = builtin.abi.isAndroid() or builtin.is_test;
/// Nothing more to try: the platform has no API, the system refused the session or a report failed.
var dead: State = if (platform_supported) .idle else .unsupported;
/// The frame period in nanoseconds the work is measured against; 0 means no target, so no session.
var target_ns: u64 = 0;
var session: ?*Session = null;
var frame_start: u64 = 0;

// Written on the main thread, read by `get power` from any thread.
var recording: std.atomic.Value(bool) = .init(false);
var blocked_ns: std.atomic.Value(u64) = .init(0);
var last_ns: std.atomic.Value(u64) = .init(0);
var reports: std.atomic.Value(u32) = .init(0);
var failures: std.atomic.Value(u32) = .init(0);
var target_published: std.atomic.Value(u64) = .init(0);
var state_published: std.atomic.Value(State) = .init(.off);

fn nowNs() u64 {
    return sdl.SDL_GetTicksNS();
}

fn publishState() void {
    state_published.store(if (!wanted) .off else if (session != null) .active else if (dead != .idle) dead else .idle, .release);
}

/// The frame period the work is measured against: the cap, or the display rate when uncapped, and the display rate when it
/// is slower than the cap. 0 (no session) for an uncapped GPU measurement or when neither rate is known.
pub fn targetFor(cap_hz: u16, refresh_hz: f32, uncapped: bool) u64 {
    if (uncapped) return 0;
    const refresh: f64 = if (refresh_hz > 0 and std.math.isFinite(refresh_hz)) refresh_hz else 0;
    var hz: f64 = @floatFromInt(cap_hz);
    if (cap_hz == 0 or (refresh > 0 and refresh < hz)) hz = refresh;
    if (!(hz > 0)) return 0;
    return @intFromFloat(@round(1e9 / hz));
}

/// Applies the config. `power_efficiency` asks the system to prefer efficiency cores for the frame thread (API 35). Call
/// before the first frame; it does not open a session by itself.
pub fn configure(on: bool, power_efficiency: bool) void {
    efficiency = power_efficiency;
    if (!platform_supported) dead = .unsupported;
    setEnabled(on);
}

/// A settings or benchmark switch. Off closes the session at once; on lets the next frame open it. Main thread only.
pub fn setEnabled(on: bool) void {
    wanted = on;
    if (!on) closeSession();
    publishState();
}

/// Sets the frame period (`targetFor`). A session in use follows it; 0 closes the session. Cheap enough for a display mode change.
pub fn retarget(ns: u64) void {
    if (ns == target_ns) return;
    target_ns = ns;
    target_published.store(ns, .release);
    if (ns == 0) {
        closeSession();
    } else if (session) |s| {
        if (api.?.update_target(s, @intCast(ns)) != 0) _ = failures.fetchAdd(1, .monotonic);
    }
    publishState();
}

/// Closes the session for the background; the next frame after the app is back opens a new one.
pub fn suspended() void {
    closeSession();
    publishState();
}

/// Forgets the config, the target and the lookups: a relaunch in the same process starts clean.
pub fn reset() void {
    closeSession();
    wanted = false;
    efficiency = false;
    dead = if (platform_supported) .idle else .unsupported;
    target_ns = 0;
    target_published.store(0, .release);
    api = null;
    api_resolved = false;
    last_ns.store(0, .release);
    reports.store(0, .release);
    failures.store(0, .release);
    publishState();
}

fn closeSession() void {
    recording.store(false, .release);
    const s = session orelse return;
    session = null;
    api.?.close(s);
}

fn resolve() ?Api {
    if (api_resolved) return api;
    api_resolved = true;
    if (!builtin.abi.isAndroid()) return null;
    const lib = std.c.dlopen("libandroid.so", .{ .LAZY = true }) orelse return null;
    const symbol = struct {
        fn get(l: *anyopaque, comptime T: type, name: [*:0]const u8) ?T {
            return @ptrCast(@alignCast(std.c.dlsym(l, name) orelse return null));
        }
    }.get;
    api = .{
        .get_manager = symbol(lib, @FieldType(Api, "get_manager"), "APerformanceHint_getManager") orelse return null,
        .create = symbol(lib, @FieldType(Api, "create"), "APerformanceHint_createSession") orelse return null,
        .update_target = symbol(lib, @FieldType(Api, "update_target"), "APerformanceHint_updateTargetWorkDuration") orelse return null,
        .report = symbol(lib, @FieldType(Api, "report"), "APerformanceHint_reportActualWorkDuration") orelse return null,
        .close = symbol(lib, @FieldType(Api, "close"), "APerformanceHint_closeSession") orelse return null,
        .prefer_efficiency = symbol(lib, *const fn (*Session, bool) callconv(.c) c_int, "APerformanceHint_setPreferPowerEfficiency"),
    };
    return api;
}

fn threadId() i32 {
    return if (builtin.os.tag == .linux) std.os.linux.gettid() else 0;
}

/// Opens the session if it is wanted and none is open. Called on the thread that runs the frames, so that thread is the one
/// registered. A refusal is final.
fn open() void {
    if (!wanted or target_ns == 0 or dead != .idle) return;
    const a = resolve() orelse {
        dead = .unsupported;
        publishState();
        return;
    };
    const tids = [_]i32{threadId()};
    const manager = a.get_manager() orelse {
        dead = .failed;
        publishState();
        return;
    };
    session = a.create(manager, &tids, tids.len, @intCast(target_ns)) orelse {
        dead = .failed;
        publishState();
        return;
    };
    if (efficiency) if (a.prefer_efficiency) |prefer| {
        _ = prefer(session.?, true);
    };
    recording.store(true, .release);
    publishState();
}

/// The start of a frame's work: the top of the host's `advance`, before anything the frame does. Takes the start time and
/// clears the wait total. It reads no clock where no session can exist (desktop, iOS, no target, a refused session).
pub fn markStart() void {
    if (!wanted or target_ns == 0 or dead != .idle) return;
    blocked_ns.store(0, .monotonic);
    frame_start = nowNs();
}

/// Opens the session if it is wanted and none is open: on the first frame that runs after enabling, a target or a resume.
/// The thread that calls it is the one registered. A frame that does not reach it reports nothing.
pub fn ensureSession() void {
    if (session == null) open();
}

/// The end of the frame's work: reports its CPU time to the system. A frame that returns early reports nothing.
pub fn endFrame() void {
    const s = session orelse return;
    const work = @max((nowNs() -| frame_start) -| blocked_ns.load(.monotonic), 1);
    last_ns.store(work, .release);
    _ = reports.fetchAdd(1, .monotonic);
    if (api.?.report(s, @intCast(work)) != 0) {
        // The system service is gone or refuses the session: stop reporting rather than fail every frame.
        _ = failures.fetchAdd(1, .monotonic);
        closeSession();
        dead = .failed;
        publishState();
    }
}

/// A timestamp to pass to `noteSince` after a call that blocks the frame thread, or 0 when nothing is recording, so a game
/// without a session pays one atomic load.
pub fn stamp() u64 {
    return if (recording.load(.monotonic)) nowNs() else 0;
}

/// Counts the time since `stamp` as waiting, not work.
pub fn noteSince(start: u64) void {
    if (start != 0) _ = blocked_ns.fetchAdd(nowNs() -| start, .monotonic);
}

/// The `hint` object of `gk-ctl get power`.
pub fn writeJson(w: *std.Io.Writer) !void {
    try w.print("{{\"state\":\"{s}\",\"target_ns\":{d},\"last_ns\":{d},\"reports\":{d},\"failures\":{d}}}", .{
        @tagName(state_published.load(.acquire)),
        target_published.load(.acquire),
        last_ns.load(.acquire),
        reports.load(.acquire),
        failures.load(.acquire),
    });
}

const Fake = struct {
    var sessions: u32 = 0;
    var closed: u32 = 0;
    var created_with: i64 = 0;
    var created_tids: usize = 0;
    var updated: i64 = 0;
    var reported: i64 = 0;
    var efficiency_calls: u32 = 0;
    var refuse = false;
    var report_result: c_int = 0;
    var token: u8 = 0;

    fn manager() callconv(.c) ?*anyopaque {
        return &token;
    }
    fn create(_: *anyopaque, _: [*]const i32, n: usize, target: i64) callconv(.c) ?*Session {
        if (refuse) return null;
        sessions += 1;
        created_with = target;
        created_tids = n;
        return &token;
    }
    fn update(_: *Session, target: i64) callconv(.c) c_int {
        updated = target;
        return 0;
    }
    fn report(_: *Session, ns: i64) callconv(.c) c_int {
        reported = ns;
        return report_result;
    }
    fn close(_: *Session) callconv(.c) void {
        closed += 1;
    }
    fn prefer(_: *Session, on: bool) callconv(.c) c_int {
        if (on) efficiency_calls += 1;
        return 0;
    }

    fn install(with_efficiency: bool) void {
        reset();
        sessions = 0;
        closed = 0;
        updated = 0;
        reported = 0;
        efficiency_calls = 0;
        refuse = false;
        report_result = 0;
        api = .{ .get_manager = manager, .create = create, .update_target = update, .report = report, .close = close, .prefer_efficiency = if (with_efficiency) prefer else null };
        api_resolved = true;
    }
};

test "perf_hint target is the cap, or the slower display rate, or the display rate uncapped" {
    try std.testing.expectEqual(@as(u64, 16_666_667), targetFor(60, 120, false));
    try std.testing.expectEqual(@as(u64, 16_666_667), targetFor(60, 0, false));
    try std.testing.expectEqual(@as(u64, 33_333_333), targetFor(30, 60, false));
    try std.testing.expectEqual(@as(u64, 16_666_667), targetFor(120, 60, false));
    try std.testing.expectEqual(@as(u64, 8_333_333), targetFor(0, 120, false));
    try std.testing.expectEqual(@as(u64, 0), targetFor(0, 0, false));
    try std.testing.expectEqual(@as(u64, 0), targetFor(0, std.math.nan(f32), false));
    try std.testing.expectEqual(@as(u64, 0), targetFor(60, 120, true));
}

test "perf_hint is a no-op where the platform has no API" {
    reset();
    defer reset();
    configure(true, false);
    retarget(16_666_667);
    markStart();
    ensureSession();
    endFrame();
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeJson(&w);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, w.buffered(), .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings(if (builtin.abi.isAndroid()) "active" else "unsupported", parsed.value.object.get("state").?.string);
    try std.testing.expectEqual(@as(i64, 0), parsed.value.object.get("reports").?.integer);
}

test "perf_hint opens one session, reports work without waits and follows the target" {
    Fake.install(true);
    defer reset();
    configure(true, true);
    ensureSession();
    try std.testing.expectEqual(@as(u32, 0), Fake.sessions);
    retarget(16_666_667);
    markStart();
    ensureSession();
    try std.testing.expectEqual(@as(u32, 1), Fake.sessions);
    try std.testing.expectEqual(@as(i64, 16_666_667), Fake.created_with);
    try std.testing.expectEqual(@as(usize, 1), Fake.created_tids);
    try std.testing.expectEqual(@as(u32, 1), Fake.efficiency_calls);

    // A frame that only waited reports almost nothing; one that did work reports about that work.
    const waiting = stamp();
    try std.testing.expect(waiting != 0);
    sdl.SDL_DelayNS(2_000_000);
    noteSince(waiting);
    endFrame();
    try std.testing.expect(Fake.reported >= 1);
    markStart();
    sdl.SDL_DelayNS(2_000_000);
    endFrame();
    try std.testing.expect(Fake.reported >= 2_000_000);
    try std.testing.expectEqual(@as(u32, 1), Fake.sessions);

    retarget(33_333_333);
    try std.testing.expectEqual(@as(i64, 33_333_333), Fake.updated);

    // Background closes it, the next frame opens a new one; no target closes it.
    suspended();
    try std.testing.expectEqual(@as(u32, 1), Fake.closed);
    try std.testing.expectEqual(@as(u64, 0), stamp());
    ensureSession();
    try std.testing.expectEqual(@as(u32, 2), Fake.sessions);
    retarget(0);
    try std.testing.expectEqual(@as(u32, 2), Fake.closed);
    setEnabled(false);
    retarget(16_666_667);
    ensureSession();
    try std.testing.expectEqual(@as(u32, 2), Fake.sessions);
}

test "perf_hint a refused session is final and a failed report closes the session for good" {
    Fake.install(false);
    defer reset();
    configure(true, true);
    retarget(16_666_667);
    Fake.refuse = true;
    ensureSession();
    ensureSession();
    try std.testing.expectEqual(@as(u32, 0), Fake.sessions);
    try std.testing.expectEqual(State.failed, state_published.load(.acquire));
    endFrame();
    try std.testing.expectEqual(@as(u32, 0), reports.load(.acquire));

    Fake.install(false);
    configure(true, true);
    retarget(16_666_667);
    Fake.report_result = 32;
    markStart();
    ensureSession();
    endFrame();
    try std.testing.expectEqual(@as(u32, 1), failures.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), Fake.closed);
    try std.testing.expectEqual(State.failed, state_published.load(.acquire));
    ensureSession();
    try std.testing.expectEqual(@as(u32, 1), Fake.sessions);
    try std.testing.expectEqual(@as(u32, 0), Fake.efficiency_calls);
}
