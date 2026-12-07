//! Keeps a desktop GPU clocked up while it is measured (GKIT-99, docs/dev-loop.md "Measuring GPU time").
//!
//! A GPU that is idle between frames drops its clock: an RTX 3060 under a 60 Hz cap sat at 210 MHz of 2100 and every GPU pass read about
//! 8.5 times too slow. While a measurement is on (`profiler.measuring`: GPU sync, or `gk-ctl profile uncap-on`) the host presents with
//! IMMEDIATE (else MAILBOX) instead of VSYNC and drops the callback rate pacing hint (`power.setUncapped`), so the GPU always has
//! the next frame to chew on. The old mode returns when the measurement ends. Profiler builds only, desktop only: a release build
//! compiles all of this out.
//!
//! The NVIDIA graphics clock comes from NVML (`libnvidia-ml.so.1`, `nvml.dll`), loaded at run time on a sampler thread that reads it once a
//! second, so the frame never waits for the driver. Missing library, no NVIDIA device or any failed call leaves the clock unknown
//! (`gk-ctl get gpu` says why); nothing here is an error for the game.
const std = @import("std");
const builtin = @import("builtin");
const host = @import("../../root.zig");
const sdl = host.sdl;
const hostlog = @import("../log.zig");

const desktop = !(builtin.abi.isAndroid() or builtin.os.tag == .ios or builtin.os.tag == .macos);
/// The present mode switch and the sampler exist only in profiler builds on a desktop other than macOS.
pub const available = host.profiler.enabled and desktop;
const nvml_available = available and (builtin.os.tag == .linux or builtin.os.tag == .windows);

/// How the swapchain presents: waiting for the display (`vsync`), at once (`immediate`), or replacing the queued frame (`mailbox`).
pub const PresentMode = enum(u8) { vsync, immediate, mailbox };

/// `Config.uncap_when_measuring`: false keeps the present mode as the game set it even while measuring.
pub var enabled: bool = true;

/// What the swapchain is set to and what the host last decided. SDL has no getter, so a game that sets its own present mode or
/// composition tells `noteGamePresent`; the host then restores that mode, not vsync, when a measurement ends.
const State = struct {
    /// The mode the swapchain is in now.
    mode: PresentMode = .vsync,
    /// The game's own mode and composition, the ones restored after a measurement and kept while one runs.
    game_mode: PresentMode = .vsync,
    composition: sdl.SDL_GPUSwapchainComposition = sdl.SDL_GPU_SWAPCHAINCOMPOSITION_SDR,
    /// The `want` the swapchain and the pacing hint were last settled for.
    settled: bool = false,
    /// A switch failed: try again at `retry_ms`, at most once a second, unless `want` changed.
    failed: bool = false,
    retry_ms: u64 = 0,
    failed_want: bool = false,
    logged: bool = false,
    /// `power.setUncapped(true)` is in force.
    hint: bool = false,
    /// The game changed the swapchain behind the host's back: a measurement puts its mode back at the next `sync`.
    dirty: bool = false,
};
var state: State = .{};

/// Whether `sync` has work this frame: `want` changed, or a failed switch is due for its retry.
fn due(s: State, want: bool, now_ms: u64) bool {
    if (s.failed) return want != s.failed_want or now_ms >= s.retry_ms;
    return want != s.settled or (want and s.dirty);
}

/// The mode to be in: while measuring the best uncapped one the window supports, else the game's own. A game that already
/// presents uncapped keeps its mode.
fn targetMode(s: State, want: bool, immediate_ok: bool, mailbox_ok: bool) PresentMode {
    if (!want or s.game_mode != .vsync) return s.game_mode;
    if (immediate_ok) return .immediate;
    if (mailbox_ok) return .mailbox;
    return s.game_mode;
}

/// Records the outcome of settling for `want` into `target`: `ok` false is a failed switch that retries in a second.
fn settle(s: *State, want: bool, target: PresentMode, ok: bool, now_ms: u64) void {
    if (!ok) {
        s.failed = true;
        s.failed_want = want;
        s.retry_ms = now_ms + 1000;
        return;
    }
    s.mode = target;
    s.settled = want;
    s.dirty = false;
    s.failed = false;
    s.logged = false;
}

fn sdlMode(m: PresentMode) sdl.SDL_GPUPresentMode {
    return switch (m) {
        .vsync => sdl.SDL_GPU_PRESENTMODE_VSYNC,
        .immediate => sdl.SDL_GPU_PRESENTMODE_IMMEDIATE,
        .mailbox => sdl.SDL_GPU_PRESENTMODE_MAILBOX,
    };
}

/// A game that sets its own swapchain parameters (`SDL_SetGPUSwapchainParameters`) calls this after each change, because SDL has
/// no getter. A measurement then restores these, and keeps the composition while it presents uncapped. A change made during a
/// measurement is overridden until the measurement ends. It is safe and free in a build without the profiler. Main thread.
pub fn noteGamePresent(present: sdl.SDL_GPUPresentMode, composition: sdl.SDL_GPUSwapchainComposition) void {
    if (!available) return;
    const m: PresentMode = if (present == sdl.SDL_GPU_PRESENTMODE_IMMEDIATE) .immediate else if (present == sdl.SDL_GPU_PRESENTMODE_MAILBOX) .mailbox else .vsync;
    note(&state, m, composition);
}

fn note(s: *State, m: PresentMode, composition: sdl.SDL_GPUSwapchainComposition) void {
    s.game_mode = m;
    s.composition = composition;
    s.mode = m;
    s.dirty = true;
}

/// Called once a frame on the main thread, between frames, with whether a measurement is on. Does work only when that changes,
/// and not at all once the device is lost.
pub fn sync(device: *sdl.SDL_GPUDevice, window: *sdl.SDL_Window, measuring: bool) void {
    if (!available) return;
    if (@import("device.zig").Health.lost()) return;
    const want = measuring and enabled;
    const now = sdl.SDL_GetTicks();
    if (!due(state, want, now)) return;
    if (want) {
        startSampler();
        if (!state.settled) clock_min_seen.store(0, .release);
    }
    const target = targetMode(
        state,
        want,
        sdl.SDL_WindowSupportsGPUPresentMode(device, window, sdl.SDL_GPU_PRESENTMODE_IMMEDIATE),
        sdl.SDL_WindowSupportsGPUPresentMode(device, window, sdl.SDL_GPU_PRESENTMODE_MAILBOX),
    );
    var ok = true;
    if (target != state.mode and !sdl.SDL_SetGPUSwapchainParameters(device, window, state.composition, sdlMode(target))) {
        ok = false;
        if (!state.logged) hostlog.line(.warn, "GabKit present mode switch failed: %s", .{sdl.SDL_GetError()});
        state.logged = true;
    }
    settle(&state, want, target, ok, now);
    if (ok) {
        state.hint = want;
        host.power.setUncapped(want);
    }
}

/// The present mode the swapchain is in now.
pub fn presentMode() PresentMode {
    return state.mode;
}

// The sampler.

/// Why the NVIDIA clock is unknown or known: `ok` means a reading exists.
pub const Reason = enum(u8) { not_started, ok, unsupported_platform, library_missing, symbol_missing, init_failed, no_device, read_failed };

const Api = struct {
    lib: *sdl.SDL_SharedObject,
    init: *const fn () callconv(.c) c_int,
    shutdown: *const fn () callconv(.c) c_int,
    handle_by_index: *const fn (c_uint, *?*anyopaque) callconv(.c) c_int,
    clock_info: *const fn (?*anyopaque, c_int, *c_uint) callconv(.c) c_int,
    max_clock_info: *const fn (?*anyopaque, c_int, *c_uint) callconv(.c) c_int,

    const clock_graphics: c_int = 0;

    fn fn_(comptime T: type, lib: *sdl.SDL_SharedObject, name: [*:0]const u8) ?T {
        const symbol = sdl.SDL_LoadFunction(lib, name) orelse return null;
        return @ptrCast(symbol);
    }

    /// Loads `library` and resolves the five calls; null with the reason otherwise.
    fn open(library: [*:0]const u8, why: *Reason) ?Api {
        const lib = sdl.SDL_LoadObject(library) orelse {
            why.* = .library_missing;
            return null;
        };
        const api: Api = .{
            .lib = lib,
            .init = fn_(@FieldType(Api, "init"), lib, "nvmlInit_v2") orelse return missing(lib, why),
            .shutdown = fn_(@FieldType(Api, "shutdown"), lib, "nvmlShutdown") orelse return missing(lib, why),
            .handle_by_index = fn_(@FieldType(Api, "handle_by_index"), lib, "nvmlDeviceGetHandleByIndex_v2") orelse return missing(lib, why),
            .clock_info = fn_(@FieldType(Api, "clock_info"), lib, "nvmlDeviceGetClockInfo") orelse return missing(lib, why),
            .max_clock_info = fn_(@FieldType(Api, "max_clock_info"), lib, "nvmlDeviceGetMaxClockInfo") orelse return missing(lib, why),
        };
        return api;
    }

    fn missing(lib: *sdl.SDL_SharedObject, why: *Reason) ?Api {
        sdl.SDL_UnloadObject(lib);
        why.* = .symbol_missing;
        return null;
    }
};

const library_name: [*:0]const u8 = if (builtin.os.tag == .windows) "nvml.dll" else "libnvidia-ml.so.1";

var sampler: ?std.Thread = null;
var stop_signal: ?*sdl.SDL_Semaphore = null;
var stopping: std.atomic.Value(bool) = .init(false);
var reason: std.atomic.Value(u8) = .init(@intFromEnum(Reason.not_started));
var clock_mhz: std.atomic.Value(u32) = .init(0);
var clock_max_mhz: std.atomic.Value(u32) = .init(0);
var clock_samples: std.atomic.Value(u32) = .init(0);
var clock_at_ms: std.atomic.Value(u32) = .init(0);
/// The lowest graphics clock seen since the last measurement began (or since the sampler started, before one), to show the idle clock-down next to the busy clock.
var clock_min_seen: std.atomic.Value(u32) = .init(0);

fn setReason(r: Reason) void {
    reason.store(@intFromEnum(r), .release);
}

fn run() void {
    var why: Reason = .library_missing;
    const api = Api.open(library_name, &why) orelse return setReason(why);
    defer sdl.SDL_UnloadObject(api.lib);
    if (api.init() != 0) return setReason(.init_failed);
    defer _ = api.shutdown();
    var device: ?*anyopaque = null;
    if (api.handle_by_index(0, &device) != 0) return setReason(.no_device);
    while (!stopping.load(.acquire)) {
        var now: c_uint = 0;
        var max: c_uint = 0;
        if (api.clock_info(device, Api.clock_graphics, &now) != 0 or api.max_clock_info(device, Api.clock_graphics, &max) != 0) {
            setReason(.read_failed);
        } else {
            setReason(.ok);
            clock_mhz.store(now, .release);
            clock_max_mhz.store(max, .release);
            const low = clock_min_seen.load(.acquire);
            if (low == 0 or now < low) clock_min_seen.store(now, .release);
            clock_at_ms.store(@truncate(sdl.SDL_GetTicks()), .release);
            _ = clock_samples.fetchAdd(1, .release);
        }
        _ = sdl.SDL_WaitSemaphoreTimeout(stop_signal, 1000);
    }
}

/// Starts the once-a-second NVML sampler. Idempotent. The host app starts it at launch in a profiler build; a measurement or `get gpu` starts it otherwise.
pub fn startSampler() void {
    if (!nvml_available) return setReason(.unsupported_platform);
    if (sampler != null) return;
    stopping.store(false, .release);
    stop_signal = sdl.SDL_CreateSemaphore(0) orelse return setReason(.init_failed);
    sampler = std.Thread.spawn(.{}, run, .{}) catch {
        sdl.SDL_DestroySemaphore(stop_signal);
        stop_signal = null;
        return setReason(.init_failed);
    };
    sampler.?.setName(std.Io.Threaded.global_single_threaded.io(), "gk-gpuclock") catch {};
}

/// Stops and joins the sampler and returns the bookkeeping to its start. Safe without `startSampler`, and nothing at all in a build
/// without the profiler or off the desktop.
pub fn stop() void {
    if (!available) return;
    if (state.hint) host.power.setUncapped(false);
    state = .{};
    const t = sampler orelse return;
    stopping.store(true, .release);
    sdl.SDL_SignalSemaphore(stop_signal);
    t.join();
    sampler = null;
    sdl.SDL_DestroySemaphore(stop_signal);
    stop_signal = null;
    clock_samples.store(0, .release);
    clock_min_seen.store(0, .release);
    setReason(.not_started);
}

/// `"present":{...},"clock":{...}`: the members `gk-ctl get gpu` appends (no braces, no leading comma).
pub fn writeJson(w: *std.Io.Writer) std.Io.Writer.Error!void {
    if (available and sampler == null and reason.load(.acquire) == @intFromEnum(Reason.not_started)) startSampler();
    try w.print("\"present\":{{\"mode\":\"{s}\",\"uncapped\":{},\"uncap_enabled\":{},\"measuring\":{},\"active\":{}}},", .{ @tagName(state.mode), state.mode != .vsync, enabled, host.profiler.global.measuring(), state.settled });
    const r: Reason = std.enums.fromInt(Reason, reason.load(.acquire)) orelse .not_started;
    try w.print("\"clock\":{{\"source\":\"{s}\",\"state\":\"{s}\"", .{ if (r == .ok) "nvml" else "none", @tagName(r) });
    const samples = clock_samples.load(.acquire);
    if (r == .ok and samples > 0) {
        const age: u32 = @as(u32, @truncate(sdl.SDL_GetTicks())) -% clock_at_ms.load(.acquire);
        try w.print(",\"mhz\":{d},\"max_mhz\":{d},\"lowest_mhz\":{d},\"age_ms\":{d},\"samples\":{d}", .{ clock_mhz.load(.acquire), clock_max_mhz.load(.acquire), clock_min_seen.load(.acquire), age, samples });
    } else try w.writeAll(",\"mhz\":null,\"max_mhz\":null");
    try w.writeAll("}");
}

test "a measurement picks immediate, then mailbox, then the game's own mode" {
    const s: State = .{};
    try std.testing.expectEqual(PresentMode.vsync, targetMode(s, false, true, true));
    try std.testing.expectEqual(PresentMode.immediate, targetMode(s, true, true, true));
    try std.testing.expectEqual(PresentMode.mailbox, targetMode(s, true, false, true));
    try std.testing.expectEqual(PresentMode.vsync, targetMode(s, true, false, false));
}

test "a game's own mode comes back after a measurement, and an uncapped game keeps its mode" {
    var s: State = .{ .game_mode = .mailbox, .mode = .mailbox };
    try std.testing.expectEqual(PresentMode.mailbox, targetMode(s, true, true, true));
    try std.testing.expectEqual(PresentMode.mailbox, targetMode(s, false, true, true));
    s = .{};
    // on, then off: the switch back goes to the game's vsync.
    try std.testing.expect(due(s, true, 0));
    settle(&s, true, targetMode(s, true, true, true), true, 0);
    try std.testing.expectEqual(PresentMode.immediate, s.mode);
    try std.testing.expect(!due(s, true, 1));
    try std.testing.expect(due(s, false, 2));
    settle(&s, false, targetMode(s, false, true, true), true, 2);
    try std.testing.expectEqual(PresentMode.vsync, s.mode);
    try std.testing.expect(!due(s, false, 3));
}

test "a game that changes the swapchain during a measurement gets the uncapped mode put back" {
    var s: State = .{};
    settle(&s, true, targetMode(s, true, true, true), true, 0);
    try std.testing.expectEqual(PresentMode.immediate, s.mode);
    try std.testing.expect(!due(s, true, 1));
    note(&s, .vsync, sdl.SDL_GPU_SWAPCHAINCOMPOSITION_SDR);
    try std.testing.expectEqual(PresentMode.vsync, s.mode);
    try std.testing.expect(due(s, true, 2));
    try std.testing.expectEqual(PresentMode.immediate, targetMode(s, true, true, true));
    settle(&s, true, .immediate, true, 2);
    try std.testing.expect(!due(s, true, 3));
    // Out of a measurement the note only records the game's mode.
    settle(&s, false, targetMode(s, false, true, true), true, 4);
    note(&s, .mailbox, sdl.SDL_GPU_SWAPCHAINCOMPOSITION_SDR);
    try std.testing.expect(!due(s, false, 5));
    try std.testing.expectEqual(PresentMode.mailbox, s.mode);
}

test "a failed switch retries once a second, at once when the want changes, and clears on success" {
    var s: State = .{};
    settle(&s, true, .immediate, true, 0);
    // The switch back fails: the mode stays, the next try is a second away.
    settle(&s, false, .vsync, false, 100);
    try std.testing.expectEqual(PresentMode.immediate, s.mode);
    try std.testing.expect(s.failed);
    try std.testing.expect(!due(s, false, 600));
    try std.testing.expect(due(s, false, 1100));
    try std.testing.expect(due(s, true, 600));
    settle(&s, false, .vsync, true, 1100);
    try std.testing.expectEqual(PresentMode.vsync, s.mode);
    try std.testing.expect(!s.failed and !s.logged);
    try std.testing.expect(!due(s, false, 1200));
}

test "disabled and stopped: nothing is due and stop without start is harmless" {
    // `sync` passes want = measuring and enabled, so a disabled host never wants.
    const s: State = .{};
    try std.testing.expect(!due(s, false, 0));
    stop();
    stop();
    try std.testing.expectEqual(PresentMode.vsync, presentMode());
}

test "a missing NVML library is a reason, not an error" {
    var why: Reason = .ok;
    try std.testing.expect(Api.open("libgk-no-such-nvml.so.0", &why) == null);
    try std.testing.expectEqual(Reason.library_missing, why);
}

test "the report is valid JSON with the clock unknown" {
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try w.writeAll("{");
    try writeJson(&w);
    try w.writeAll("}");
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, w.buffered(), .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("vsync", parsed.value.object.get("present").?.object.get("mode").?.string);
    try std.testing.expect(parsed.value.object.get("clock").?.object.get("source") != null);
    stop();
}
