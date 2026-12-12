//! Device power: battery, thermal status and thermal headroom, and the frame cap (docs/host.md "Device power and
//! thermal"). A `gk-power` thread samples once a second; the binder calls (battery and thermal) never run on the
//! frame thread. The thread publishes one packed atomic word, so `status()` is one load from any thread.
//!
//! Power status is device state, not game state: read it in `frame` or `draw`, never in `tick`, and never write it
//! into the World, or a replay and a rewind diverge (docs/architecture.md determinism).
const std = @import("std");
const builtin = @import("builtin");
const host = @import("../root.zig");
const sdl = host.sdl;
const android = @import("power_android.zig");
const perf_hint = @import("perf_hint.zig");
/// The Android performance hint session (docs/host.md "Performance hint session"). The host drives the rest of
/// `perf_hint.zig` itself.
pub const hint = struct {
    /// Whether a session runs, and why not: what `gk-ctl get power` reports as `hint.state`.
    pub const State = perf_hint.State;
    /// Turns the session on or off at run time, for a settings toggle or a benchmark. Main thread only.
    pub const setEnabled = perf_hint.setEnabled;
    /// The frame period, in nanoseconds, that the CPU work of a frame is measured against, from the frame cap and the
    /// display rate.
    pub const targetFor = perf_hint.targetFor;
};

/// `PowerManager.THERMAL_STATUS_*`; `.unknown` where the platform gives none (desktop, or a failed read).
pub const Thermal = enum(i8) { unknown = -1, none, light, moderate, severe, critical, emergency, shutdown };
pub const Battery = enum(u8) { unknown, on_battery, no_battery, charging, charged };

pub const Status = struct {
    thermal: Thermal = .unknown,
    /// `PowerManager.getThermalHeadroom`: about 1.0 is where the platform starts to throttle. Null when unavailable. It is asked for
    /// once at start and then once per `headroom_gate_ms`, so the value can be 10 s old or more (`age_ms` is the age of the sample, not
    /// of this value; `get power` counts the asks in `headroom_asks`). With `Config.headroom_forecast_s` above 0 the platform may answer
    /// with the current headroom instead of a forecast at that cadence.
    headroom: ?f32 = null,
    battery_pct: ?u8 = null,
    battery: Battery = .unknown,
    /// Milliseconds since the last sample; null before the first.
    age_ms: ?u32 = null,
};

pub const Config = struct {
    /// Off: no thread, every reading `.unknown`.
    enabled: bool = true,
    interval_ms: u32 = 1000,
    /// The forecast `getThermalHeadroom` is asked for. 0 is the current headroom. A forecast needs a few recent temperature samples, and at
    /// one ask per 10 s the platform may have stopped sampling in between, so a value above 0 may get the current headroom instead.
    headroom_forecast_s: u8 = 0,
    /// Android: report each frame's CPU work to the system so it sets CPU clocks (API 33 and newer; a no-op elsewhere). Independent of
    /// `enabled`, which only controls the sampler thread. `host.power.hint.setEnabled` switches it at run time.
    performance_hints: bool = true,
    /// Also tell the system the frame thread may prefer efficiency cores (API 35). Off: it can cost frame time on a busy device.
    hint_power_efficiency: bool = false,
};

/// The frame cap a game gets without setting `Config.frame_cap_hz`: 60 on mobile, display rate (0) on desktop.
pub const mobile_default_cap: u16 = 60;
const is_mobile = builtin.abi.isAndroid() or builtin.os.tag == .ios;

pub fn defaultFrameCap(mobile: bool) u16 {
    return if (mobile) mobile_default_cap else 0;
}

/// `Config.frame_cap_hz` resolved: an explicit value wins (0 is display rate, the opt-out), null is the platform default.
pub fn resolveFrameCap(requested: ?u16) u16 {
    return requested orelse defaultFrameCap(is_mobile);
}

/// Android's thermal guide says to call `getThermalHeadroom` no more than once every 10 s, from one thread: asked more often it answers NaN
/// (the API reference is looser, only "significantly more" often than once a second). The first call is made at start, so the first value
/// does not wait for the gate. A NaN on that first call means the device does not report headroom.
pub const headroom_gate_ms = 10_000;

/// Everything one published sample carries, in one atomic word.
const Packed = packed struct(u64) {
    thermal: i8 = -1,
    battery: u8 = 0,
    /// -1 unknown.
    pct: i8 = -1,
    has_headroom: bool = false,
    _pad: u7 = 0,
    headroom_bits: u32 = 0,

    pub fn pack(thermal: Thermal, battery: Battery, pct: ?u8, headroom: ?f32) Packed {
        const usable = if (headroom) |h| std.math.isFinite(h) else false;
        return .{
            .thermal = @intFromEnum(thermal),
            .battery = @intFromEnum(battery),
            .pct = if (pct) |p| @intCast(@min(p, 100)) else -1,
            .has_headroom = usable,
            .headroom_bits = if (usable) @bitCast(headroom.?) else 0,
        };
    }

    pub fn status(p: Packed) Status {
        const headroom: f32 = @bitCast(p.headroom_bits);
        return .{
            .thermal = std.enums.fromInt(Thermal, p.thermal) orelse .unknown,
            .headroom = if (p.has_headroom and std.math.isFinite(headroom)) headroom else null,
            .battery_pct = if (p.pct >= 0) @intCast(p.pct) else null,
            .battery = std.enums.fromInt(Battery, p.battery) orelse .unknown,
        };
    }
};

/// The sampler's own memory: which headroom reading is the last good one and when the platform was last asked.
const Fold = struct {
    headroom: ?f32 = null,
    asked_ms: ?u64 = null,
    nan: u32 = 0,
    /// How many times the platform was asked.
    asks: u32 = 0,

    pub fn headroomDue(f: Fold, now_ms: u64) bool {
        const asked = f.asked_ms orelse return true;
        return now_ms -| asked >= headroom_gate_ms;
    }
};

const Reading = struct {
    thermal: Thermal,
    battery: Battery,
    battery_pct: ?u8,
    /// The raw `getThermalHeadroom` value if the platform was asked this sample, NaN included; null if not asked.
    headroom_raw: ?f32 = null,
};

/// Folds one reading into the sampler memory. A NaN or infinite headroom keeps the last good value and is counted.
fn fold(f: *Fold, now_ms: u64, r: Reading) Packed {
    if (r.headroom_raw) |raw| {
        f.asked_ms = now_ms;
        f.asks +|= 1;
        if (std.math.isFinite(raw)) f.headroom = raw else f.nan +|= 1;
    }
    return .pack(r.thermal, r.battery, r.battery_pct, f.headroom);
}

var published: std.atomic.Value(u64) = .init(@bitCast(Packed{}));
var sampled_at: std.atomic.Value(u32) = .init(0);
var sample_count: std.atomic.Value(u32) = .init(0);
var nan_count: std.atomic.Value(u32) = .init(0);
var ask_count: std.atomic.Value(u32) = .init(0);

fn nowMs() u64 {
    return sdl.SDL_GetTicks();
}

fn publish(p: Packed, now_ms: u64, nan: u32, asks: u32) void {
    published.store(@bitCast(p), .release);
    sampled_at.store(@truncate(now_ms), .release);
    nan_count.store(nan, .release);
    ask_count.store(asks, .release);
    _ = sample_count.fetchAdd(1, .release);
}

/// The latest sample. Any thread. Allocation-free.
pub fn status() Status {
    const count = sample_count.load(.acquire);
    var s = (Packed{}).status();
    if (count == 0) return s;
    s = @as(Packed, @bitCast(published.load(.acquire))).status();
    // Loaded before the clock, so a sample published in between cannot make the age negative (a wrap to ~4.3e9).
    const at = sampled_at.load(.acquire);
    s.age_ms = @as(u32, @truncate(nowMs())) -% at;
    return s;
}

fn batteryOf(state: sdl.SDL_PowerState) Battery {
    return switch (state) {
        sdl.SDL_POWERSTATE_ON_BATTERY => .on_battery,
        sdl.SDL_POWERSTATE_NO_BATTERY => .no_battery,
        sdl.SDL_POWERSTATE_CHARGING => .charging,
        sdl.SDL_POWERSTATE_CHARGED => .charged,
        else => .unknown,
    };
}

/// One sample, published. The sampler thread calls it; a test may call it with its own `Fold`.
fn sampleNow(f: *Fold, config: Config) void {
    const now = nowMs();
    var pct: c_int = -1;
    const state = sdl.SDL_GetPowerInfo(null, &pct);
    const thermal: Thermal = if (android.thermalStatus()) |v| std.enums.fromInt(Thermal, v) orelse .unknown else .unknown;
    const raw = if (android.supported and f.headroomDue(now)) android.headroom(config.headroom_forecast_s) else null;
    publish(fold(f, now, .{
        .thermal = thermal,
        .battery = batteryOf(state),
        .battery_pct = if (pct >= 0) @intCast(@min(pct, 100)) else null,
        .headroom_raw = raw,
    }), now, f.nan, f.asks);
}

var active: Config = .{};
var thread: ?std.Thread = null;
var stop_signal: ?*sdl.SDL_Semaphore = null;
var stopping: std.atomic.Value(bool) = .init(false);

fn run() void {
    var f: Fold = .{};
    while (!stopping.load(.acquire)) {
        sampleNow(&f, active);
        _ = sdl.SDL_WaitSemaphoreTimeout(stop_signal, @intCast(@min(active.interval_ms, std.math.maxInt(i32))));
    }
}

/// Starts the sampler thread. Call once after SDL is initialised; a second call is ignored. A zero interval is
/// `error.InvalidInterval`; a thread that cannot start leaves the status `.unknown`: power is advisory, so the host
/// logs it and goes on.
pub fn start(cfg: Config) !void {
    if (!cfg.enabled or thread != null) return;
    if (cfg.interval_ms == 0) return error.InvalidInterval;
    active = cfg;
    stopping.store(false, .release);
    stop_signal = sdl.SDL_CreateSemaphore(0) orelse return error.SemaphoreInit;
    errdefer {
        sdl.SDL_DestroySemaphore(stop_signal);
        stop_signal = null;
    }
    thread = try std.Thread.spawn(.{}, run, .{});
    thread.?.setName(std.Io.Threaded.global_single_threaded.io(), "gk-power") catch {};
}

/// Stops and joins the sampler and forgets the frame cap and window: a relaunch in the same process starts from the
/// defaults, after SDL has dropped its hints. Safe to call without `start`.
pub fn stop() void {
    cap_hz = 0;
    uncapped = false;
    cap_window = null;
    perf_hint.reset();
    const t = thread orelse return;
    stopping.store(true, .release);
    sdl.SDL_SignalSemaphore(stop_signal);
    t.join();
    thread = null;
    sdl.SDL_DestroySemaphore(stop_signal);
    stop_signal = null;
    android.release();
}

/// Writes `status()` for `gk-ctl get power`.
pub fn query(_: ?*anyopaque, w: *std.Io.Writer) !void {
    const s = status();
    try w.print("{{\"thermal\":\"{s}\",\"thermal_status\":{d},\"headroom\":", .{ @tagName(s.thermal), @intFromEnum(s.thermal) });
    if (s.headroom) |h| try w.print("{d}", .{h}) else try w.writeAll("null");
    try w.writeAll(",\"battery_pct\":");
    if (s.battery_pct) |p| try w.print("{d}", .{p}) else try w.writeAll("null");
    try w.print(",\"battery\":\"{s}\",\"age_ms\":", .{@tagName(s.battery)});
    if (s.age_ms) |a| try w.print("{d}", .{a}) else try w.writeAll("null");
    try w.print(",\"samples\":{d},\"headroom_nan\":{d},\"headroom_asks\":{d},\"hint\":", .{ sample_count.load(.acquire), nan_count.load(.acquire), ask_count.load(.acquire) });
    try perf_hint.writeJson(w);
    try w.writeByte('}');
}

/// Plots the status on the profiler timeline, once a frame (-1 = unknown). Nothing without the profiler.
pub fn plotFrame() void {
    if (!host.profiler.enabled) return;
    const s = status();
    host.profiler.plot("power.thermal", @intFromEnum(s.thermal));
    host.profiler.plot("power.headroom", s.headroom orelse -1);
    host.profiler.plot("power.battery_pct", if (s.battery_pct) |p| @as(i32, p) else -1);
}

var cap_hz: u16 = 0;
/// A GPU measurement runs uncapped (`gpu.clock`): the pacing hint stays cleared whatever the cap.
var uncapped = false;
var cap_window: ?*sdl.SDL_Window = null;
var set_frame_rate: ?*const fn (?*anyopaque, f32, i8) callconv(.c) i32 = null;
var frame_rate_resolved = false;

/// Applies `Config.performance_hints` and `hint_power_efficiency` and sets the first frame target. Call once, after the window and
/// the frame cap are set.
pub fn configureHint(cfg: Config) void {
    perf_hint.configure(cfg.performance_hints, cfg.hint_power_efficiency);
    perf_hint.retarget(perf_hint.targetFor(cap_hz, windowRefreshHz(), uncapped));
}

/// The window whose display rate is asked for the cap (Android) and whose refresh rate decides the pacing hint.
pub fn setWindow(window: *sdl.SDL_Window) void {
    cap_window = window;
}

/// The frame cap in force, 0 = display rate.
pub fn frameCap() u16 {
    return cap_hz;
}

/// A refresh rate within this of the cap counts as at the cap (59.94 Hz panels, rounding).
const refresh_tolerance_hz: f32 = 1;

/// The `SDL_HINT_MAIN_CALLBACK_RATE` value for a cap on a display refreshing at `refresh_hz`, null to clear it. SDL's
/// generic loop paces with 1 ms delay slices on top of vsync, which costs CPU and can drift against the panel, so
/// the hint is only worth it where the display runs faster than the cap and cannot be asked to slow down itself.
/// An unknown refresh rate (0) keeps the hint: the cap is honoured at any cost.
pub fn callbackRateHint(refresh_hz: f32, cap: u16) ?u16 {
    if (cap == 0) return null;
    if (!(refresh_hz > 0) or !std.math.isFinite(refresh_hz)) return cap;
    return if (refresh_hz > @as(f32, @floatFromInt(cap)) + refresh_tolerance_hz) cap else null;
}

fn windowRefreshHz() f32 {
    const window = cap_window orelse return 0;
    const mode = sdl.SDL_GetCurrentDisplayMode(sdl.SDL_GetDisplayForWindow(window)) orelse return 0;
    return mode.*.refresh_rate;
}

/// While true the frame cap's pacing hint and the display rate request are cleared, so the loop runs as fast as the present allows. Main thread.
pub fn setUncapped(on: bool) void {
    uncapped = on;
    reapplyFrameCap();
}

/// Caps the frame rate to `hz`, 0 for the display rate. Main thread; applies at once. On Android the display itself
/// is asked for `hz` (API 30, `ANativeWindow_setFrameRate`), so a 120 Hz panel runs at 60 Hz. The pacing hint
/// (`SDL_HINT_MAIN_CALLBACK_RATE`) is set only while the display still refreshes faster than `hz` (`callbackRateHint`),
/// and re-evaluated by `reapplyFrameCap`. A no-op on iOS until its host loop honours the hint.
pub fn setFrameCap(hz: u16) void {
    cap_hz = hz;
    reapplyFrameCap();
}

/// Re-requests the display rate and re-decides the hint: a new surface (resume) forgets the first, and a display mode
/// change (`SDL_EVENT_DISPLAY_CURRENT_MODE_CHANGED`) moves the second.
pub fn reapplyFrameCap() void {
    applyDisplayRate();
    perf_hint.retarget(perf_hint.targetFor(cap_hz, windowRefreshHz(), uncapped));
    var buf: [8]u8 = undefined;
    const rate = (if (uncapped) null else callbackRateHint(windowRefreshHz(), cap_hz)) orelse {
        _ = sdl.SDL_SetHint(sdl.SDL_HINT_MAIN_CALLBACK_RATE, null);
        return;
    };
    const text = std.fmt.bufPrintSentinel(&buf, "{d}", .{rate}, 0) catch unreachable;
    _ = sdl.SDL_SetHint(sdl.SDL_HINT_MAIN_CALLBACK_RATE, text.ptr);
}

fn applyDisplayRate() void {
    if (!builtin.abi.isAndroid()) return;
    const window = cap_window orelse return;
    if (!frame_rate_resolved) {
        frame_rate_resolved = true;
        if (std.c.dlopen("libandroid.so", .{ .LAZY = true })) |lib| {
            if (std.c.dlsym(lib, "ANativeWindow_setFrameRate")) |symbol| set_frame_rate = @ptrCast(@alignCast(symbol));
        }
    }
    const request = set_frame_rate orelse return;
    const native = sdl.SDL_GetPointerProperty(sdl.SDL_GetWindowProperties(window), sdl.SDL_PROP_WINDOW_ANDROID_WINDOW_POINTER, null) orelse return;
    // Compatibility 0 is ANATIVEWINDOW_FRAME_RATE_COMPATIBILITY_DEFAULT; 0 Hz clears the request, which a GPU measurement does.
    _ = request(native, if (uncapped) 0 else @floatFromInt(cap_hz), 0);
}

fn resetForTest() void {
    published.store(@bitCast(Packed{}), .release);
    sampled_at.store(0, .release);
    sample_count.store(0, .release);
    nan_count.store(0, .release);
    ask_count.store(0, .release);
}

test "power pack round trips, unknown and NaN included" {
    const unknown = (Packed{}).status();
    try std.testing.expectEqual(Thermal.unknown, unknown.thermal);
    try std.testing.expectEqual(@as(?f32, null), unknown.headroom);
    try std.testing.expectEqual(@as(?u8, null), unknown.battery_pct);
    try std.testing.expectEqual(Battery.unknown, unknown.battery);

    const p = Packed.pack(.severe, .charging, 83, 0.71);
    const s = p.status();
    try std.testing.expectEqual(Thermal.severe, s.thermal);
    try std.testing.expectEqual(@as(?f32, 0.71), s.headroom);
    try std.testing.expectEqual(@as(?u8, 83), s.battery_pct);
    try std.testing.expectEqual(Battery.charging, s.battery);

    const word: u64 = @bitCast(Packed.pack(.shutdown, .charged, 100, 1.4));
    try std.testing.expectEqual(Thermal.shutdown, @as(Packed, @bitCast(word)).status().thermal);

    const nan = Packed.pack(.none, .on_battery, 0, std.math.nan(f32));
    try std.testing.expectEqual(@as(?f32, null), nan.status().headroom);
    try std.testing.expectEqual(@as(?u8, 0), nan.status().battery_pct);
    // A corrupt word never yields a NaN headroom or a bad enum.
    const corrupt: Packed = .{ .thermal = 99, .battery = 99, .has_headroom = true, .headroom_bits = 0x7fc00000 };
    try std.testing.expectEqual(Thermal.unknown, corrupt.status().thermal);
    try std.testing.expectEqual(@as(?f32, null), corrupt.status().headroom);
    try std.testing.expectEqual(Battery.unknown, corrupt.status().battery);
}

test "power fold keeps the last good headroom on NaN and gates calls under 10 s" {
    var f: Fold = .{};
    try std.testing.expect(f.headroomDue(0));
    var r: Reading = .{ .thermal = .light, .battery = .on_battery, .battery_pct = 50, .headroom_raw = 0.6 };
    try std.testing.expectEqual(@as(?f32, 0.6), fold(&f, 1000, r).status().headroom);
    try std.testing.expect(!f.headroomDue(1000));
    try std.testing.expect(!f.headroomDue(10_999));
    try std.testing.expect(f.headroomDue(11_000));
    r.headroom_raw = std.math.nan(f32);
    const kept = fold(&f, 11_000, r).status();
    try std.testing.expectEqual(@as(?f32, 0.6), kept.headroom);
    try std.testing.expectEqual(@as(u32, 1), f.nan);
    try std.testing.expectEqual(@as(u32, 2), f.asks);
    // The NaN call counted as asked: the gate restarts from it.
    try std.testing.expect(!f.headroomDue(20_999));
    try std.testing.expect(f.headroomDue(21_000));
    r.headroom_raw = std.math.inf(f32);
    _ = fold(&f, 21_000, r);
    try std.testing.expectEqual(@as(u32, 2), f.nan);
    // Not asked this sample: nothing changes.
    r.headroom_raw = null;
    try std.testing.expectEqual(@as(?f32, 0.6), fold(&f, 21_100, r).status().headroom);
    try std.testing.expectEqual(@as(u32, 2), f.nan);
    // No good value yet and NaN: stays unknown.
    var fresh: Fold = .{};
    r.headroom_raw = std.math.nan(f32);
    try std.testing.expectEqual(@as(?f32, null), fold(&fresh, 0, r).status().headroom);
}

test "power query is valid JSON and a desktop reads thermal unknown" {
    resetForTest();
    defer resetForTest();
    var f: Fold = .{};
    sampleNow(&f, .{});
    const s = status();
    if (!android.supported) {
        try std.testing.expectEqual(Thermal.unknown, s.thermal);
        try std.testing.expectEqual(@as(?f32, null), s.headroom);
    }
    try std.testing.expect(s.age_ms != null);
    try std.testing.expect(@intFromEnum(s.battery) <= @intFromEnum(Battery.charged));

    var buf: [768]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try query(null, &w);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, w.buffered(), .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    if (!android.supported) {
        try std.testing.expectEqualStrings("unknown", obj.get("thermal").?.string);
        try std.testing.expectEqual(@as(i64, -1), obj.get("thermal_status").?.integer);
        try std.testing.expect(obj.get("headroom").? == .null);
    }
    try std.testing.expectEqual(@as(i64, 1), obj.get("samples").?.integer);
    try std.testing.expectEqual(@as(i64, 0), obj.get("headroom_nan").?.integer);
    try std.testing.expectEqual(@as(i64, 0), obj.get("headroom_asks").?.integer);
    try std.testing.expect(obj.get("hint").?.object.get("state") != null);
    try std.testing.expect(obj.get("battery") != null and obj.get("battery_pct") != null and obj.get("age_ms") != null);

    resetForTest();
    w = .fixed(&buf);
    try query(null, &w);
    const unsampled = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, w.buffered(), .{});
    defer unsampled.deinit();
    try std.testing.expect(unsampled.value.object.get("age_ms").? == .null);
    try std.testing.expectEqualStrings("unknown", unsampled.value.object.get("battery").?.string);
}

test "power the sampler thread publishes and stops" {
    resetForTest();
    defer resetForTest();
    try start(.{ .interval_ms = 20 });
    defer stop();
    var waited: u32 = 0;
    while (sample_count.load(.acquire) < 2 and waited < 2000) : (waited += 5) sdl.SDL_Delay(5);
    try std.testing.expect(sample_count.load(.acquire) >= 2);
    stop();
    const after = sample_count.load(.acquire);
    sdl.SDL_Delay(60);
    try std.testing.expectEqual(after, sample_count.load(.acquire));
    try start(.{ .enabled = false });
    try std.testing.expect(thread == null);
}

test "power plotFrame records unknown and allocates nothing over 120 frames" {
    if (!host.profiler.enabled) return error.SkipZigTest;
    resetForTest();
    host.profiler.deinit();
    defer host.profiler.deinit();
    try host.profiler.init(.{});
    for (0..120) |_| {
        host.profiler.global.beginFrame();
        plotFrame();
        host.profiler.global.endFrame();
        const frame = host.profiler.global.recent(0).?;
        try std.testing.expectEqual(@as(u64, 0), frame.allocs);
        try std.testing.expect(!frame.alloc_violation);
    }
    try std.testing.expectEqual(@as(f64, -1), host.profiler.global.aggregate("plot:power.thermal", .last, 1).?);
    try std.testing.expectEqual(@as(f64, -1), host.profiler.global.aggregate("plot:power.headroom", .last, 1).?);
    try std.testing.expectEqual(@as(f64, -1), host.profiler.global.aggregate("plot:power.battery_pct", .last, 1).?);

    publish(Packed.pack(.moderate, .on_battery, 83, 0.71), nowMs(), 0, 0);
    host.profiler.global.beginFrame();
    plotFrame();
    host.profiler.global.endFrame();
    try std.testing.expectEqual(@as(f64, 2), host.profiler.global.aggregate("plot:power.thermal", .last, 1).?);
    try std.testing.expectEqual(@as(f64, 83), host.profiler.global.aggregate("plot:power.battery_pct", .last, 1).?);
    resetForTest();
}

test "power plotFrame compiles to nothing without the profiler" {
    plotFrame();
    if (host.profiler.enabled) return error.SkipZigTest;
}

test "power setFrameCap sets the callback rate hint and 0 clears it" {
    const saved = cap_hz;
    defer setFrameCap(saved);
    setFrameCap(30);
    try std.testing.expectEqualStrings("30", std.mem.span(sdl.SDL_GetHint(sdl.SDL_HINT_MAIN_CALLBACK_RATE)));
    try std.testing.expectEqual(@as(u16, 30), frameCap());
    setFrameCap(0);
    try std.testing.expect(sdl.SDL_GetHint(sdl.SDL_HINT_MAIN_CALLBACK_RATE) == null);
}

test "power setUncapped clears the callback rate hint and brings it back" {
    const saved = cap_hz;
    defer {
        setUncapped(false);
        setFrameCap(saved);
    }
    setFrameCap(30);
    setUncapped(true);
    try std.testing.expect(sdl.SDL_GetHint(sdl.SDL_HINT_MAIN_CALLBACK_RATE) == null);
    setUncapped(false);
    try std.testing.expectEqualStrings("30", std.mem.span(sdl.SDL_GetHint(sdl.SDL_HINT_MAIN_CALLBACK_RATE)));
}

test "power default frame cap is 60 on mobile and the display rate on desktop" {
    try std.testing.expectEqual(@as(u16, 60), defaultFrameCap(true));
    try std.testing.expectEqual(@as(u16, 0), defaultFrameCap(false));
    try std.testing.expectEqual(defaultFrameCap(is_mobile), resolveFrameCap(null));
    try std.testing.expectEqual(@as(u16, 45), resolveFrameCap(45));
    try std.testing.expectEqual(@as(u16, 0), resolveFrameCap(0));
}

test "power callback rate hint only where the display is faster than the cap" {
    try std.testing.expectEqual(@as(?u16, null), callbackRateHint(120, 0));
    try std.testing.expectEqual(@as(?u16, null), callbackRateHint(60, 60));
    try std.testing.expectEqual(@as(?u16, null), callbackRateHint(59.94, 60));
    try std.testing.expectEqual(@as(?u16, null), callbackRateHint(60.5, 60));
    try std.testing.expectEqual(@as(?u16, null), callbackRateHint(30, 60));
    try std.testing.expectEqual(@as(?u16, 60), callbackRateHint(120, 60));
    try std.testing.expectEqual(@as(?u16, 60), callbackRateHint(90, 60));
    try std.testing.expectEqual(@as(?u16, 30), callbackRateHint(60, 30));
    // Unknown refresh rate: keep the hint.
    try std.testing.expectEqual(@as(?u16, 60), callbackRateHint(0, 60));
    try std.testing.expectEqual(@as(?u16, 60), callbackRateHint(std.math.nan(f32), 60));
    try std.testing.expectEqual(@as(?u16, null), callbackRateHint(0, 0));
}

test "power stop forgets the cap and the window" {
    cap_hz = 45;
    stop();
    try std.testing.expectEqual(@as(u16, 0), frameCap());
    try std.testing.expect(cap_window == null);
}
