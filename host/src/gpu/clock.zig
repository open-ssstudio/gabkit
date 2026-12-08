//! Keeps a desktop or phone GPU clocked up while it is measured (GKIT-99, docs/dev-loop.md "Measuring GPU time").
//!
//! A GPU that is idle between frames drops its clock: an RTX 3060 under a 60 Hz cap sat at 210 MHz of 2100 and every GPU pass read about
//! 8.5 times too slow. While a measurement is on (`profiler.measuring`: GPU sync, or `gk-ctl profile uncap-on`) the host presents with
//! IMMEDIATE (else MAILBOX) instead of VSYNC and drops the callback rate pacing hint (`power.setUncapped`), so the GPU always has
//! the next frame to chew on. The old mode returns when the measurement ends. Profiler builds only, on desktop and Android (iOS and macOS keep
//! their mode): a release build compiles all of this out. Android offers MAILBOX and not IMMEDIATE.
//!
//! The graphics clock is read on a sampler thread once a second, so the frame never waits for the driver. On a desktop it comes from NVML
//! (`libnvidia-ml.so.1`, `nvml.dll`, loaded at run time). On Android it comes from the GPU's devfreq node in sysfs, which most phones'
//! SELinux policy hides from an app. Missing library, no device, an unreadable node or any failed call leaves the clock unknown
//! (`gk-ctl get gpu` says why); nothing here is an error for the game.
const std = @import("std");
const builtin = @import("builtin");
const host = @import("../../root.zig");
const sdl = host.sdl;
const hostlog = @import("../log.zig");

const android = builtin.abi.isAndroid();
/// The present mode switch exists only in profiler builds, on Windows, Linux and Android: iOS and macOS keep their present mode.
pub const available = host.profiler.enabled and !(builtin.os.tag == .ios or builtin.os.tag == .macos);
const nvml_available = available and (builtin.os.tag == .linux or builtin.os.tag == .windows) and !android;
const devfreq_available = available and android;
const sampler_available = nvml_available or devfreq_available;
/// What `clock.source` says when a reading exists.
const source_name = if (devfreq_available) "devfreq" else "nvml";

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

/// Whether the swapchain call is due. A failed call may have left SDL holding the new mode (it stores the mode before it recreates the
/// swapchain), so while `failed` is set the call is made even when the wanted mode equals the recorded one.
fn needsSwitch(s: State, target: PresentMode) bool {
    return target != s.mode or s.failed;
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
    if (needsSwitch(state, target) and !sdl.SDL_SetGPUSwapchainParameters(device, window, state.composition, sdlMode(target))) {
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

/// Why the clock is unknown or known: `ok` means a reading exists.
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

fn publish(now: u32, max: u32) void {
    setReason(.ok);
    clock_mhz.store(now, .release);
    clock_max_mhz.store(max, .release);
    const low = clock_min_seen.load(.acquire);
    if (low == 0 or now < low) clock_min_seen.store(now, .release);
    clock_at_ms.store(@truncate(sdl.SDL_GetTicks()), .release);
    _ = clock_samples.fetchAdd(1, .release);
}

fn run() void {
    if (devfreq_available) return runDevfreq();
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
        } else publish(now, max);
        _ = sdl.SDL_WaitSemaphoreTimeout(stop_signal, 1000);
    }
}

// The Android clock: a devfreq node of the GPU (`<dir>/cur_freq`, in Hz).

const devfreq_root = "/sys/class/devfreq/";
/// Tried when no devfreq node qualifies.
const mali_fallback_dir = "/sys/class/misc/mali0/device";

/// Whether a devfreq node name belongs to the GPU itself: `3d00000.qcom,kgsl-3d0` (Adreno), `13040000.mali`, `60000000.gpu`. The names of
/// the GPU's bus bandwidth votes (`soc:qcom,gpubw`) carry the same words but are not a clock.
fn isGpuNode(name: []const u8) bool {
    const has = std.ascii.findIgnoreCase;
    if (has(name, "bw") != null or has(name, "bus") != null) return false;
    return has(name, "kgsl-3d0") != null or std.ascii.endsWithIgnoreCase(name, ".mali") or std.ascii.endsWithIgnoreCase(name, ".gpu");
}

fn hzToMhz(hz: u64) u32 {
    return @intCast(@min(hz / 1_000_000, std.math.maxInt(u32)));
}

/// A reading under 1 MHz is not a GPU clock in Hz (a bandwidth in MB/s, a clock in kHz): the node is skipped.
fn plausibleHz(hz: u64) bool {
    return hz >= 1_000_000;
}

const Devfreq = struct {
    dir: [128]u8 = undefined,
    len: usize = 0,

    fn setDir(self: *Devfreq, dir: []const u8) bool {
        if (dir.len > self.dir.len) return false;
        @memcpy(self.dir[0..dir.len], dir);
        self.len = dir.len;
        return true;
    }

    /// The value of a node file such as `cur_freq`, null when it cannot be opened (SELinux) or is not a number.
    fn read(self: Devfreq, file: []const u8) ?u64 {
        var path: [160]u8 = undefined;
        const p = std.fmt.bufPrintSentinel(&path, "{s}/{s}", .{ self.dir[0..self.len], file }, 0) catch return null;
        const io = sdl.SDL_IOFromFile(p.ptr, "r") orelse return null;
        defer _ = sdl.SDL_CloseIO(io);
        var buf: [32]u8 = undefined;
        const n = sdl.SDL_ReadIO(io, &buf, buf.len);
        return std.fmt.parseInt(u64, std.mem.trim(u8, buf[0..n], " \r\n\t"), 10) catch null;
    }

    /// Whether `cur_freq` reads as a clock in Hz.
    fn usable(self: Devfreq) bool {
        return if (self.read("cur_freq")) |hz| plausibleHz(hz) else false;
    }

    /// `SDL_EnumerateDirectory` callback: stops at the first GPU node whose `cur_freq` reads as a clock.
    fn visit(userdata: ?*anyopaque, _: [*c]const u8, fname: [*c]const u8) callconv(.c) sdl.SDL_EnumerationResult {
        const self: *Devfreq = @ptrCast(@alignCast(userdata.?));
        const name = std.mem.span(fname);
        if (!isGpuNode(name)) return sdl.SDL_ENUM_CONTINUE;
        var dir: [128]u8 = undefined;
        const d = std.fmt.bufPrint(&dir, "{s}{s}", .{ devfreq_root, name }) catch return sdl.SDL_ENUM_CONTINUE;
        if (!self.setDir(d)) return sdl.SDL_ENUM_CONTINUE;
        if (self.usable()) return sdl.SDL_ENUM_SUCCESS;
        self.len = 0;
        return sdl.SDL_ENUM_CONTINUE;
    }
};

fn runDevfreq() void {
    var node: Devfreq = .{};
    _ = sdl.SDL_EnumerateDirectory(devfreq_root, Devfreq.visit, &node);
    if (node.len == 0 and node.setDir(mali_fallback_dir) and !node.usable()) node.len = 0;
    if (node.len == 0) return setReason(.no_device);
    while (!stopping.load(.acquire)) {
        if (node.read("cur_freq")) |hz| {
            publish(hzToMhz(hz), hzToMhz(node.read("max_freq") orelse 0));
        } else setReason(.read_failed);
        _ = sdl.SDL_WaitSemaphoreTimeout(stop_signal, 1000);
    }
}

/// Starts the once-a-second clock sampler. Idempotent. The first measurement or the first `get gpu` starts it.
pub fn startSampler() void {
    if (!sampler_available) return setReason(.unsupported_platform);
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
/// without the profiler or on iOS and macOS.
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
    try w.print("\"clock\":{{\"source\":\"{s}\",\"state\":\"{s}\"", .{ if (r == .ok) source_name else "none", @tagName(r) });
    const samples = clock_samples.load(.acquire);
    if (r == .ok and samples > 0) {
        const age: u32 = @as(u32, @truncate(sdl.SDL_GetTicks())) -% clock_at_ms.load(.acquire);
        try w.print(",\"mhz\":{d},\"max_mhz\":", .{clock_mhz.load(.acquire)});
        const max = clock_max_mhz.load(.acquire);
        if (max > 0) try w.print("{d}", .{max}) else try w.writeAll("null");
        try w.print(",\"lowest_mhz\":{d},\"age_ms\":{d},\"samples\":{d}", .{ clock_min_seen.load(.acquire), age, samples });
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

test "a failed switch is called again even when the wanted mode equals the recorded one" {
    var s: State = .{};
    try std.testing.expect(!needsSwitch(s, .vsync));
    try std.testing.expect(needsSwitch(s, .mailbox));
    // SDL may hold MAILBOX after a failed recreate while the host still records vsync: ending the measurement must call it again.
    settle(&s, true, .mailbox, false, 0);
    try std.testing.expect(needsSwitch(s, .vsync));
    settle(&s, false, .vsync, true, 1000);
    try std.testing.expect(!needsSwitch(s, .vsync));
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

test "devfreq nodes: the GPU's are picked and Hz become MHz" {
    try std.testing.expect(isGpuNode("60000000.gpu"));
    try std.testing.expect(isGpuNode("13000000.Mali"));
    try std.testing.expect(isGpuNode("3d00000.qcom,kgsl-3d0"));
    try std.testing.expect(!isGpuNode("soc:qcom,gpubw"));
    try std.testing.expect(!isGpuNode("soc:qcom,gpu-bus"));
    try std.testing.expect(!isGpuNode("soc:dmc"));
    try std.testing.expect(!isGpuNode("1d84000.ufshc"));
    try std.testing.expect(plausibleHz(850_000_000));
    try std.testing.expect(!plausibleHz(0));
    try std.testing.expect(!plausibleHz(7_000));
    try std.testing.expectEqual(@as(u32, 850), hzToMhz(850_000_000));
    try std.testing.expectEqual(@as(u32, 0), hzToMhz(0));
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
