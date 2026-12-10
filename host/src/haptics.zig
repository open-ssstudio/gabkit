//! Haptics: `host.haptics.play(id)` and `oneShot(ms, amplitude)` (docs/host.md "Haptics"). The frame thread only checks
//! the enable switch, the rate limit and the id table, then stores one packed request in an atomic mailbox (latest wins)
//! and signals a semaphore; a `gk-haptics` worker makes the platform call (JNI on Android), so no binder call and no
//! allocation ever runs on the frame thread.
//!
//! With `Config.gamepad`, the worker sends each play to the device the player used last: the pad through
//! `SDL_RumbleGamepad`, or the phone's vibrator. The frame thread only records which device that was (one atomic store
//! per input event).
//!
//! Haptics are device output, not game state: play from `event` and `frame`, and a replay or rewind plays nothing.
//! Android (`haptics_android.zig`) and iOS (`haptics_ios.zig`) have a backend; desktop has none: every call is a counted no-op.
const std = @import("std");
const builtin = @import("builtin");
const host = @import("../root.zig");
const sdl = host.sdl;
const android = @import("haptics_android.zig");
const ios = @import("haptics_ios.zig");
const hostlog = @import("log.zig");
const gamepad = @import("pad.zig");

/// The ids `play` knows without `define`: the platform's predefined effects (`VibrationEffect.EFFECT_*`).
pub const Effect = enum(u8) {
    tick = 1,
    click = 2,
    heavy_click = 3,
    double_click = 4,
};

/// The first and last id a game can `define`; 5..15 stay reserved for more standard effects.
pub const first_game_id: u32 = 16;
pub const last_game_id: u32 = 255;
pub const max_defined = 32;

pub const Pattern = union(enum) {
    effect: Effect,
    /// `amplitude` null is the device default; 1..255 is honoured only where the vibrator has amplitude control.
    one_shot: struct { ms: u16, amplitude: ?u8 = null },
};

pub const Config = struct {
    /// A play within this many ms of the last accepted one is dropped (a button mashed, a cue per frame).
    min_interval_ms: u32 = 40,
    /// The longest `oneShot` or defined pattern: longer asks are cut to it. Must be above 0.
    max_ms: u32 = 1000,
    /// Play on the gamepad the player used last instead of the phone. Needs `SDL_INIT_GAMEPAD` in `Config.init_flags`.
    /// The phone's vibrator is used until a pad button or stick is touched, and again after a touch, key or click.
    gamepad: bool = false,
};

/// What the worker is asked to do; one 32-bit word in the mailbox.
pub const Request = union(enum) {
    effect: Effect,
    /// `amplitude` 0 is the device default.
    one_shot: struct { ms: u16, amplitude: u8 },
    cancel,

    const Word = packed struct(u32) {
        kind: u8,
        amplitude: u8,
        arg: u16,
    };
    const kind_effect = 1;
    const kind_one_shot = 2;
    const kind_cancel = 3;

    /// Never zero: zero is the empty mailbox.
    fn pack(r: Request) u32 {
        const word: Word = switch (r) {
            .effect => |e| .{ .kind = kind_effect, .amplitude = 0, .arg = @backingInt(e) },
            .one_shot => |o| .{ .kind = kind_one_shot, .amplitude = o.amplitude, .arg = o.ms },
            .cancel => .{ .kind = kind_cancel, .amplitude = 0, .arg = 0 },
        };
        return @bitCast(word);
    }

    fn unpack(raw: u32) ?Request {
        const word: Word = @bitCast(raw);
        return switch (word.kind) {
            kind_effect => .{ .effect = std.enums.fromInt(Effect, word.arg) orelse return null },
            kind_one_shot => .{ .one_shot = .{ .ms = word.arg, .amplitude = word.amplitude } },
            kind_cancel => .cancel,
            else => null,
        };
    }
};

/// What the platform call reported.
pub const Result = enum(u8) {
    ok,
    /// The device has no vibrator; permanent.
    no_vibrator,
    /// `VIBRATE` is not granted (`Identity.vibrate` is false); permanent.
    denied,
    /// Any other failure of one call; later calls may succeed.
    failed,
};

/// The platform side, run on the worker thread only.
pub const Backend = struct {
    context: ?*anyopaque = null,
    perform: *const fn (context: ?*anyopaque, request: Request) Result,
};

/// One gamepad rumble: both motors at the same `strength` (0 to 65535) for `ms`. Zero strength and zero ms stop it.
pub const Rumble = struct { strength: u16, ms: u32 };

/// The pad strength of a `oneShot` with no amplitude.
const default_pad_strength: u16 = 0xA000;

/// How a request sounds on a pad. A pad cannot play the phone's predefined effects, so each effect is a fixed short
/// pulse. A one shot keeps its duration, and its amplitude (1 to 255) scales to the full motor range.
pub fn rumbleFor(request: Request) Rumble {
    return switch (request) {
        .effect => |e| switch (e) {
            .tick => .{ .strength = 0x4000, .ms = 15 },
            .click => .{ .strength = 0x8000, .ms = 25 },
            .heavy_click => .{ .strength = 0xFFFF, .ms = 45 },
            .double_click => .{ .strength = 0xC000, .ms = 70 },
        },
        .one_shot => |o| .{ .strength = if (o.amplitude == 0) default_pad_strength else @as(u16, o.amplitude) * 257, .ms = o.ms },
        .cancel => .{ .strength = 0, .ms = 0 },
    };
}

/// A stick moved less than this (of 32767) is drift, not the player using the pad.
const pad_axis_threshold = 12000;

/// Picks the device a play goes to. `last_pad` is written by the frame thread (`noteInput`) and read by the worker; the
/// other fields belong to the worker. A test builds one with fake backends.
pub const Router = struct {
    /// The `SDL_JoystickID` of the pad the player used last. 0 is the phone (SDL ids start at 1).
    last_pad: std.atomic.Value(u32) = .init(0),
    phone: Backend,
    pad: *const fn (id: u32, rumble: Rumble) Result,
    /// The pad that may still be rumbling, and whether the phone may still be vibrating: a cancel stops both.
    rumbling: u32 = 0,
    phone_running: bool = false,

    /// The backend to hand to the haptics worker. It sends each play to the device the player used last.
    pub fn backend(r: *Router) Backend {
        return .{ .context = r, .perform = perform };
    }

    fn perform(context: ?*anyopaque, request: Request) Result {
        const r: *Router = @ptrCast(@alignCast(context.?));
        if (request == .cancel) {
            if (r.rumbling != 0) _ = r.pad(r.rumbling, rumbleFor(request));
            r.rumbling = 0;
            if (!r.phone_running) return .ok;
            r.phone_running = false;
            return r.phone.perform(r.phone.context, request);
        }
        const id = r.last_pad.load(.monotonic);
        if (id == 0) {
            r.phone_running = true;
            return r.phone.perform(r.phone.context, request);
        }
        r.rumbling = id;
        return r.pad(id, rumbleFor(request));
    }

    /// The frame thread: remembers which device `e` came from. A pad button or a stick past the drift threshold means the
    /// pad, a touch, key or mouse button the phone, and a pad that is unplugged hands the plays back to the phone.
    pub fn noteInput(r: *Router, e: *const sdl.SDL_Event) void {
        const now: u32 = switch (e.type) {
            // The agent's pad is not a device: a script must not send rumble to an id nothing can open.
            sdl.SDL_EVENT_GAMEPAD_BUTTON_DOWN => if (e.gbutton.which == gamepad.agent_id) return else e.gbutton.which,
            sdl.SDL_EVENT_GAMEPAD_AXIS_MOTION => if (e.gaxis.which != gamepad.agent_id and @abs(@as(i32, e.gaxis.value)) > pad_axis_threshold) e.gaxis.which else return,
            // The system Back key is what some pads send for their B button, and Android's own keys have no keyboard (`which` 0): neither
            // is the phone being used.
            sdl.SDL_EVENT_KEY_DOWN => if (e.key.which == 0 or e.key.key == sdl.SDLK_AC_BACK) return else 0,
            sdl.SDL_EVENT_FINGER_DOWN, sdl.SDL_EVENT_MOUSE_BUTTON_DOWN => 0,
            sdl.SDL_EVENT_GAMEPAD_REMOVED => if (r.last_pad.load(.monotonic) == e.gdevice.which) 0 else return,
            else => return,
        };
        if (r.last_pad.load(.monotonic) != now) r.last_pad.store(now, .monotonic);
    }
};

pub const Device = enum(u8) {
    /// Not asked yet.
    unknown,
    ready,
    no_vibrator,
    permission_denied,
    /// No backend on this platform.
    unsupported,
};

pub const Outcome = enum {
    queued,
    /// Id 0: no haptic.
    none,
    disabled,
    /// The app is in the background, or a replay is running.
    muted,
    rate_limited,
    unknown_id,
    /// `unknown_id` the first time this id is seen: the caller logs it.
    unknown_id_first,
    /// A zero duration or a zero amplitude.
    invalid,
    unsupported,
};

pub const Stats = struct {
    enabled: bool,
    device: Device,
    /// Every call to `play` or `oneShot`.
    requested: u32,
    /// Effects and one shots the worker carried out successfully (cancels are not counted).
    performed: u32,
    dropped_disabled: u32,
    dropped_muted: u32,
    dropped_rate: u32,
    dropped_unknown: u32,
    dropped_invalid: u32,
    dropped_unsupported: u32,
    /// Effects and one shots the worker could not play (`Result.failed`, `denied`, `no_vibrator`); cancels are not counted.
    failed: u32,
};

pub const DefineError = error{ InvalidId, InvalidPattern, TableFull };

/// The device-independent part: nothing here touches SDL, the clock or a thread, so a test drives it with a fake clock
/// (`now_ms`) and a fake `Backend`. `play`, `oneShot`, `define`, `setEnabled`, `suspend` and `resume` belong to the frame
/// thread; `drain` and `noteResult` to the worker; `stats` is safe from any thread.
pub const Core = struct {
    config: Config = .{},
    enabled: std.atomic.Value(bool) = .init(true),
    away: std.atomic.Value(bool) = .init(false),
    replaying: std.atomic.Value(bool) = .init(false),
    /// Ids of `defined` in use, in definition order.
    defined_count: u8 = 0,
    defined_ids: [max_defined]u8 = undefined,
    defined: [max_defined]Pattern = undefined,
    /// One bit per id that was reported unknown, so each is logged once.
    reported: std.StaticBitSet(last_game_id + 2) = .empty,
    /// Set by a `play` or `oneShot` that filled an empty mailbox: the caller signals the worker (`takeSignal`).
    pending_signal: bool = false,
    last_ms: ?u64 = null,
    /// A play was queued since the last cancel was posted: a cancel is only worth a binder call after one.
    played_since_cancel: bool = false,
    mailbox: std.atomic.Value(u32) = .init(0),
    device: std.atomic.Value(u8) = .init(@backingInt(Device.unknown)),
    reported_results: std.atomic.Value(u8) = .init(0),
    counters: [std.enums.values(Counter).len]std.atomic.Value(u32) = @splat(.init(0)),

    const Counter = enum { requested, performed, disabled, muted, rate, unknown, invalid, unsupported, failed };

    fn bump(c: *Core, which: Counter) void {
        _ = c.counters[@backingInt(which)].fetchAdd(1, .release);
    }

    fn count(c: *const Core, which: Counter) u32 {
        return c.counters[@backingInt(which)].load(.acquire);
    }

    pub fn init(config: Config) Core {
        std.debug.assert(config.max_ms > 0);
        return .{ .config = config };
    }

    /// Stores `r` for the worker; true when the mailbox was empty, so the caller must signal.
    fn post(c: *Core, r: Request) bool {
        return c.mailbox.swap(r.pack(), .acq_rel) == 0;
    }

    /// Posts a cancel if something was played since the last one; true when the worker must be signalled.
    fn postCancel(c: *Core) bool {
        if (!c.played_since_cancel) return false;
        c.played_since_cancel = false;
        return c.post(.cancel);
    }

    /// The gates every play passes. Null: go on.
    fn gate(c: *Core, now_ms: u64) ?Outcome {
        if (!c.enabled.load(.monotonic)) {
            c.bump(.disabled);
            return .disabled;
        }
        if (c.away.load(.monotonic) or c.replaying.load(.monotonic)) {
            c.bump(.muted);
            return .muted;
        }
        if (c.last_ms) |last| if (now_ms -| last < c.config.min_interval_ms) {
            c.bump(.rate);
            return .rate_limited;
        };
        return null;
    }

    fn clampMs(c: *const Core, ms: u32) u16 {
        return @intCast(@min(ms, c.config.max_ms, std.math.maxInt(u16)));
    }

    fn queue(c: *Core, req: Request, now_ms: u64) Outcome {
        c.last_ms = now_ms;
        c.played_since_cancel = true;
        c.pending_signal = c.post(req);
        return .queued;
    }

    fn lookup(c: *const Core, id: u32) ?Pattern {
        if (id >= 1 and id <= 4) return .{ .effect = @fromBackingInt(@intCast(id)) };
        if (id < first_game_id or id > last_game_id) return null;
        for (c.defined_ids[0..c.defined_count], c.defined[0..c.defined_count]) |known, pattern| {
            if (known == id) return pattern;
        }
        return null;
    }

    fn request(c: *Core, pattern: Pattern) ?Request {
        return switch (pattern) {
            .effect => |e| .{ .effect = e },
            .one_shot => |o| blk: {
                const ms = c.clampMs(o.ms);
                break :blk if (ms == 0 or o.amplitude == 0) null else .{ .one_shot = .{ .ms = ms, .amplitude = o.amplitude orelse 0 } };
            },
        };
    }

    /// Plays the standard effect or the game pattern `id`; `.queued` means the request is in the mailbox.
    pub fn play(c: *Core, id: u32, now_ms: u64) Outcome {
        if (id == 0) return .none;
        c.bump(.requested);
        if (c.gate(now_ms)) |dropped| return dropped;
        const pattern = c.lookup(id) orelse {
            c.bump(.unknown);
            // Every id past the table shares the last bit.
            const bit = @min(id, last_game_id + 1);
            defer c.reported.set(bit);
            return if (c.reported.isSet(bit)) .unknown_id else .unknown_id_first;
        };
        const req = c.request(pattern) orelse {
            c.bump(.invalid);
            return .invalid;
        };
        return c.queue(req, now_ms);
    }

    pub fn oneShot(c: *Core, ms: u32, amplitude: ?u8, now_ms: u64) Outcome {
        c.bump(.requested);
        if (c.gate(now_ms)) |dropped| return dropped;
        const req = c.request(.{ .one_shot = .{ .ms = @intCast(@min(ms, std.math.maxInt(u16))), .amplitude = amplitude } }) orelse {
            c.bump(.invalid);
            return .invalid;
        };
        return c.queue(req, now_ms);
    }

    pub fn takeSignal(c: *Core) bool {
        defer c.pending_signal = false;
        return c.pending_signal;
    }

    /// Gives a game id (16..255) a pattern; redefining an id replaces it. At most 32 ids.
    pub fn define(c: *Core, id: u32, pattern: Pattern) DefineError!void {
        if (id < first_game_id or id > last_game_id) return error.InvalidId;
        switch (pattern) {
            .one_shot => |o| if (o.ms == 0 or o.amplitude == 0) return error.InvalidPattern,
            .effect => {},
        }
        for (c.defined_ids[0..c.defined_count], 0..) |known, i| {
            if (known == id) {
                c.defined[i] = pattern;
                return;
            }
        }
        if (c.defined_count == max_defined) return error.TableFull;
        c.defined_ids[c.defined_count] = @intCast(id);
        c.defined[c.defined_count] = pattern;
        c.defined_count += 1;
    }

    /// Off: plays are dropped and a running vibration stops. Returns true when the worker must be signalled.
    pub fn setEnabled(c: *Core, on: bool) bool {
        c.enabled.store(on, .monotonic);
        return if (on) false else c.postCancel();
    }

    /// The app went to the background: stop vibrating and drop plays until `resume`. Returns true to signal.
    pub fn suspendPlays(c: *Core) bool {
        c.away.store(true, .monotonic);
        return c.postCancel();
    }

    pub fn resumePlays(c: *Core) void {
        c.away.store(false, .monotonic);
    }

    pub fn setReplay(c: *Core, on: bool) bool {
        c.replaying.store(on, .monotonic);
        return if (on) c.postCancel() else false;
    }

    /// The worker: performs the latest request, if any. Null when the mailbox was empty. The result is the platform's;
    /// the second field is true the first time a failing kind of result is seen (the caller logs it once).
    pub fn drain(c: *Core, backend: Backend) ?struct { result: Result, first: bool } {
        const raw = c.mailbox.swap(0, .acq_rel);
        if (raw == 0) return null;
        const req = Request.unpack(raw) orelse return null;
        const result = backend.perform(backend.context, req);
        // A cancel is housekeeping: it is not a performed vibration and its failure is not the game's.
        if (req == .cancel) return .{ .result = result, .first = false };
        return .{ .result = result, .first = c.noteResult(result) };
    }

    fn noteResult(c: *Core, result: Result) bool {
        switch (result) {
            .ok => {
                c.device.store(@backingInt(Device.ready), .monotonic);
                c.bump(.performed);
                return false;
            },
            .no_vibrator => c.device.store(@backingInt(Device.no_vibrator), .monotonic),
            .denied => c.device.store(@backingInt(Device.permission_denied), .monotonic),
            .failed => {},
        }
        c.bump(.failed);
        const bit: u8 = @as(u8, 1) << @intCast(@backingInt(result));
        return c.reported_results.fetchOr(bit, .monotonic) & bit == 0;
    }

    pub fn stats(c: *const Core) Stats {
        return .{
            .enabled = c.enabled.load(.monotonic),
            .device = @fromBackingInt(@intCast(c.device.load(.monotonic))),
            .requested = c.count(.requested),
            .performed = c.count(.performed),
            .dropped_disabled = c.count(.disabled),
            .dropped_muted = c.count(.muted),
            .dropped_rate = c.count(.rate),
            .dropped_unknown = c.count(.unknown),
            .dropped_invalid = c.count(.invalid),
            .dropped_unsupported = c.count(.unsupported),
            .failed = c.count(.failed),
        };
    }
};

pub const supported = android.supported or ios.supported;

/// The platform's vibration backend: iOS feedback generators or Android's vibrator.
const platform_backend = if (ios.supported) ios.perform else android.perform;

var core: Core = .{};
var router: Router = .{ .phone = .{ .perform = platform_backend }, .pad = sdlRumble };
/// Set once by `start` before any input is dispatched; off, `noteInput` costs one load.
var routing = false;
/// The pad the worker has open, worker thread only. SDL counts opens, so this one never disturbs the game's own.
var open_pad: ?*sdl.SDL_Gamepad = null;
var open_pad_id: u32 = 0;
var thread: ?std.Thread = null;
var wake: ?*sdl.SDL_Semaphore = null;
var stopping: std.atomic.Value(bool) = .init(false);
var worker_backend: Backend = undefined;

/// The worker: rumbles pad `id`, opening it first when it is not the one open already.
fn sdlRumble(id: u32, rumble: Rumble) Result {
    if (open_pad == null or open_pad_id != id) {
        closePad();
        open_pad = sdl.SDL_OpenGamepad(id);
        open_pad_id = id;
    }
    const pad = open_pad orelse return .failed;
    return if (sdl.SDL_RumbleGamepad(pad, rumble.strength, rumble.strength, rumble.ms)) .ok else .failed;
}

fn closePad() void {
    if (open_pad) |pad| sdl.SDL_CloseGamepad(pad);
    open_pad = null;
}

/// The frame thread: tell haptics which device the player just used (`Config.gamepad`). No platform call, no allocation.
pub fn noteInput(e: *const sdl.SDL_Event) void {
    if (routing) router.noteInput(e);
}

fn nowMs() u64 {
    return sdl.SDL_GetTicks();
}

fn signal() void {
    if (wake) |w| sdl.SDL_SignalSemaphore(w);
}

fn run() void {
    while (true) {
        _ = sdl.SDL_WaitSemaphore(wake);
        if (stopping.load(.acquire)) return;
        if (core.drain(worker_backend)) |done| if (done.first) logResult(done.result);
    }
}

fn logResult(result: Result) void {
    switch (result) {
        .ok => {},
        .no_vibrator => hostlog.line(.warn, "GabKit haptics: this device has no vibrator", .{}),
        .denied => hostlog.line(.warn, "GabKit haptics: VIBRATE is not granted, so haptics do nothing (set Identity.vibrate = true in the APK options)", .{}),
        .failed => hostlog.line(.warn, "GabKit haptics: a vibration call failed", .{}),
    }
}

/// Starts the worker. Call once after SDL is initialised; a second call is ignored. Desktop has no backend: it
/// logs one line and every later call is a counted no-op. A thread that cannot start leaves haptics off: they are
/// advisory, so the host logs it and goes on.
pub fn start(config: Config) !void {
    if (thread != null) return;
    if (!supported) {
        core = .init(config);
        core.device.store(@backingInt(Device.unsupported), .monotonic);
        hostlog.line(.info, "GabKit haptics: no vibration on this platform", .{});
        return;
    }
    router = .{ .phone = .{ .perform = platform_backend }, .pad = sdlRumble };
    try startWith(config, if (config.gamepad) router.backend() else .{ .perform = platform_backend });
    routing = config.gamepad;
}

fn startWith(config: Config, backend: Backend) !void {
    if (thread != null) return;
    core = .init(config);
    worker_backend = backend;
    stopping.store(false, .release);
    wake = sdl.SDL_CreateSemaphore(0) orelse return error.SemaphoreInit;
    errdefer {
        sdl.SDL_DestroySemaphore(wake);
        wake = null;
    }
    thread = try std.Thread.spawn(.{}, run, .{});
    thread.?.setName(std.Io.Threaded.global_single_threaded.io(), "gk-haptics") catch {};
}

/// Cancels, stops and joins the worker. Safe without `start`.
pub fn stop() void {
    const t = thread orelse return;
    _ = core.suspendPlays();
    // The worker performs the cancel before it sees the stop flag.
    signal();
    while (core.mailbox.load(.acquire) != 0) sdl.SDL_Delay(1);
    stopping.store(true, .release);
    signal();
    t.join();
    thread = null;
    routing = false;
    sdl.SDL_DestroySemaphore(wake);
    wake = null;
    closePad();
    android.release();
}

/// Plays standard effect 1..4 or a game id from `define` (16..255); 0 is no haptic. The frame thread; allocation-free.
pub fn play(id: u32) void {
    const outcome = if (supported or thread != null) core.play(id, nowMs()) else unsupportedCall(id != 0);
    if (outcome == .queued and core.takeSignal()) signal();
    if (outcome == .unknown_id_first) hostlog.line(.warn, "GabKit haptics: unknown haptic id %u dropped (1..4 standard, 16..255 from define)", .{id});
}

/// A vibration of `ms` milliseconds (cut to `Config.max_ms`); `amplitude` 1..255 where the device can, null for its default.
pub fn oneShot(ms: u32, amplitude: ?u8) void {
    const outcome = if (supported or thread != null) core.oneShot(ms, amplitude, nowMs()) else unsupportedCall(true);
    if (outcome == .queued and core.takeSignal()) signal();
}

fn unsupportedCall(counted: bool) Outcome {
    if (!counted) return .none;
    core.bump(.requested);
    core.bump(.unsupported);
    return .unsupported;
}

/// Gives a game id (16..255) a pattern; at most 32 ids. Call it at start, before the first `play` of that id.
pub fn define(id: u32, pattern: Pattern) DefineError!void {
    return core.define(id, pattern);
}

/// Off: plays are dropped and a running vibration stops (a settings toggle).
pub fn setEnabled(on: bool) void {
    if (core.setEnabled(on) and thread != null) signal();
}

pub fn isEnabled() bool {
    return core.enabled.load(.monotonic);
}

/// The app went to the background: cancels and drops plays until `resumed`.
pub fn suspended() void {
    if (core.suspendPlays() and thread != null) signal();
}

pub fn resumed() void {
    core.resumePlays();
}

/// A replay or rewind runs the game's ticks again: its plays are dropped (and a running vibration cancelled).
pub fn setReplay(on: bool) void {
    if (core.setReplay(on) and thread != null) signal();
}

pub fn stats() Stats {
    return core.stats();
}

/// Writes `stats()` for `gk-ctl get haptics`.
pub fn query(_: ?*anyopaque, w: *std.Io.Writer) !void {
    const s = stats();
    try w.print("{{\"supported\":{},\"enabled\":{},\"device\":\"{s}\",\"requested\":{d},\"performed\":{d}," ++
        "\"dropped_disabled\":{d},\"dropped_muted\":{d},\"dropped_rate\":{d},\"dropped_unknown\":{d}," ++
        "\"dropped_invalid\":{d},\"dropped_unsupported\":{d},\"failed\":{d}}}", .{
        supported,             s.enabled,       @tagName(s.device), s.requested,       s.performed,
        s.dropped_disabled,    s.dropped_muted, s.dropped_rate,     s.dropped_unknown, s.dropped_invalid,
        s.dropped_unsupported, s.failed,
    });
}

const Fake = struct {
    seen: [8]Request = undefined,
    /// Published with release once `seen[n - 1]` is written, so the test thread can wait on it.
    n: usize = 0,
    result: Result = .ok,

    fn perform(context: ?*anyopaque, request: Request) Result {
        const f: *Fake = @ptrCast(@alignCast(context.?));
        const at = @atomicLoad(usize, &f.n, .monotonic);
        if (at < f.seen.len) f.seen[at] = request;
        @atomicStore(usize, &f.n, at + 1, .release);
        return f.result;
    }

    fn backend(f: *Fake) Backend {
        return .{ .context = f, .perform = perform };
    }
};

test "haptics standard ids map to their effects and id 0 is no haptic" {
    var c: Core = .init(.{});
    var fake: Fake = .{};
    const expected = [_]Effect{ .tick, .click, .heavy_click, .double_click };
    for (expected, 1..) |effect, id| {
        try std.testing.expectEqual(Outcome.queued, c.play(@intCast(id), id * 1000));
        try std.testing.expect(c.takeSignal());
        _ = c.drain(fake.backend()).?;
        try std.testing.expectEqual(effect, fake.seen[fake.n - 1].effect);
    }
    try std.testing.expectEqual(Outcome.none, c.play(0, 9000));
    try std.testing.expectEqual(@as(u32, 4), c.stats().requested);
    try std.testing.expectEqual(@as(u32, 4), c.stats().performed);
}

test "haptics an unknown id is dropped, reported once and counted" {
    var c: Core = .init(.{});
    try std.testing.expectEqual(Outcome.unknown_id_first, c.play(7, 0));
    try std.testing.expectEqual(Outcome.unknown_id, c.play(7, 1000));
    try std.testing.expectEqual(Outcome.unknown_id_first, c.play(300, 2000));
    try std.testing.expectEqual(Outcome.unknown_id, c.play(300, 3000));
    try std.testing.expectEqual(Outcome.unknown_id_first, c.play(16, 4000));
    try std.testing.expectEqual(@as(u32, 5), c.stats().dropped_unknown);
    try std.testing.expectEqual(@as(u32, 0), c.mailbox.load(.monotonic));
}

test "haptics the rate limit drops plays inside the interval and counts them" {
    var c: Core = .init(.{ .min_interval_ms = 40 });
    try std.testing.expectEqual(Outcome.queued, c.play(2, 1000));
    try std.testing.expectEqual(Outcome.rate_limited, c.play(2, 1010));
    try std.testing.expectEqual(Outcome.rate_limited, c.play(2, 1039));
    // A dropped play does not restart the window.
    try std.testing.expectEqual(Outcome.queued, c.play(2, 1040));
    try std.testing.expectEqual(Outcome.rate_limited, c.play(2, 1050));
    try std.testing.expectEqual(@as(u32, 3), c.stats().dropped_rate);
    // A clock that went backwards never underflows.
    try std.testing.expectEqual(Outcome.rate_limited, c.play(2, 5));
    var open: Core = .init(.{ .min_interval_ms = 0 });
    try std.testing.expectEqual(Outcome.queued, open.play(2, 7));
    try std.testing.expectEqual(Outcome.queued, open.play(2, 7));
}

test "haptics the mailbox keeps the latest request and signals only from empty" {
    var c: Core = .init(.{ .min_interval_ms = 0 });
    var fake: Fake = .{};
    try std.testing.expect(c.drain(fake.backend()) == null);
    _ = c.play(1, 0);
    try std.testing.expect(c.takeSignal());
    _ = c.play(3, 1);
    try std.testing.expect(!c.takeSignal());
    _ = c.oneShot(30, 200, 2);
    const done = c.drain(fake.backend()).?;
    try std.testing.expectEqual(Result.ok, done.result);
    try std.testing.expectEqual(@as(usize, 1), fake.n);
    try std.testing.expectEqual(@as(u16, 30), fake.seen[0].one_shot.ms);
    try std.testing.expectEqual(@as(u8, 200), fake.seen[0].one_shot.amplitude);
    try std.testing.expect(c.drain(fake.backend()) == null);
}

test "haptics the enable switch drops and counts plays, and cancels only a running vibration" {
    var c: Core = .init(.{ .min_interval_ms = 0 });
    var fake: Fake = .{};
    // Off from the start: nothing played, so nothing to cancel.
    try std.testing.expect(!c.setEnabled(false));
    try std.testing.expectEqual(Outcome.disabled, c.play(1, 0));
    try std.testing.expectEqual(Outcome.disabled, c.oneShot(10, null, 0));
    try std.testing.expect(c.drain(fake.backend()) == null);
    try std.testing.expect(!c.setEnabled(true));
    try std.testing.expectEqual(Outcome.queued, c.play(1, 1));
    _ = c.drain(fake.backend());
    try std.testing.expect(c.setEnabled(false));
    _ = c.drain(fake.backend());
    try std.testing.expect(fake.seen[fake.n - 1] == .cancel);
    try std.testing.expectEqual(@as(u32, 2), c.stats().dropped_disabled);
    try std.testing.expect(!c.stats().enabled);
}

test "haptics a cancel is posted only after a play since the last cancel" {
    var c: Core = .init(.{ .min_interval_ms = 0 });
    var fake: Fake = .{};
    // A game that never plays: background, switch and replay post nothing.
    try std.testing.expect(!c.suspendPlays());
    try std.testing.expect(!c.setEnabled(false));
    try std.testing.expect(!c.setReplay(true));
    try std.testing.expect(c.drain(fake.backend()) == null);
    c.resumePlays();
    _ = c.setEnabled(true);
    _ = c.setReplay(false);
    // History stepping: one replay per step, still nothing.
    for (0..5) |_| {
        _ = c.setReplay(true);
        _ = c.setReplay(false);
    }
    try std.testing.expectEqual(@as(u32, 0), c.mailbox.load(.monotonic));
    // After a play, the first cancel goes out and the next ones do not.
    _ = c.play(2, 0);
    _ = c.drain(fake.backend());
    try std.testing.expect(c.suspendPlays());
    try std.testing.expect(!c.suspendPlays());
    try std.testing.expect(!c.setReplay(true));
    _ = c.drain(fake.backend());
    try std.testing.expectEqual(@as(usize, 2), fake.n);
    try std.testing.expect(fake.seen[1] == .cancel);
    // A new play re-arms it.
    c.resumePlays();
    _ = c.setReplay(false);
    _ = c.play(2, 100);
    _ = c.drain(fake.backend());
    try std.testing.expect(c.setReplay(true));
}

test "haptics cancels are not counted as performed or failed" {
    var c: Core = .init(.{ .min_interval_ms = 0 });
    var fake: Fake = .{ .result = .denied };
    _ = c.play(1, 0);
    _ = c.drain(fake.backend());
    try std.testing.expectEqual(@as(u32, 1), c.stats().failed);
    _ = c.suspendPlays();
    const done = c.drain(fake.backend()).?;
    try std.testing.expect(!done.first);
    try std.testing.expectEqual(@as(u32, 1), c.stats().failed);
    try std.testing.expectEqual(@as(u32, 0), c.stats().performed);
    fake.result = .ok;
    c.resumePlays();
    _ = c.play(1, 10);
    _ = c.drain(fake.backend());
    _ = c.suspendPlays();
    _ = c.drain(fake.backend());
    try std.testing.expectEqual(@as(u32, 1), c.stats().performed);
}

test "haptics background cancels and drops plays until resume, and a replay is muted" {
    var c: Core = .init(.{ .min_interval_ms = 0 });
    var fake: Fake = .{};
    _ = c.play(2, 0);
    try std.testing.expect(!c.suspendPlays());
    // The cancel replaced the pending play: latest wins.
    _ = c.drain(fake.backend());
    try std.testing.expect(fake.seen[0] == .cancel);
    try std.testing.expectEqual(Outcome.muted, c.play(2, 100));
    try std.testing.expectEqual(Outcome.muted, c.oneShot(20, null, 100));
    try std.testing.expect(c.drain(fake.backend()) == null);
    c.resumePlays();
    try std.testing.expectEqual(Outcome.queued, c.play(2, 200));
    _ = c.drain(fake.backend());
    try std.testing.expect(c.setReplay(true));
    _ = c.drain(fake.backend());
    try std.testing.expect(fake.seen[fake.n - 1] == .cancel);
    try std.testing.expectEqual(Outcome.muted, c.play(2, 300));
    try std.testing.expect(!c.setReplay(false));
    try std.testing.expectEqual(Outcome.queued, c.play(2, 400));
    try std.testing.expectEqual(@as(u32, 3), c.stats().dropped_muted);
}

test "haptics define validates ids and patterns, replaces, and fills the table of 32" {
    var c: Core = .init(.{ .min_interval_ms = 0 });
    var fake: Fake = .{};
    try std.testing.expectError(error.InvalidId, c.define(0, .{ .effect = .tick }));
    try std.testing.expectError(error.InvalidId, c.define(4, .{ .effect = .tick }));
    try std.testing.expectError(error.InvalidId, c.define(15, .{ .effect = .tick }));
    try std.testing.expectError(error.InvalidId, c.define(256, .{ .effect = .tick }));
    try std.testing.expectError(error.InvalidPattern, c.define(16, .{ .one_shot = .{ .ms = 0 } }));
    try std.testing.expectError(error.InvalidPattern, c.define(16, .{ .one_shot = .{ .ms = 5, .amplitude = 0 } }));
    try c.define(16, .{ .effect = .heavy_click });
    _ = c.play(16, 0);
    _ = c.drain(fake.backend());
    try std.testing.expectEqual(Effect.heavy_click, fake.seen[0].effect);
    try c.define(16, .{ .one_shot = .{ .ms = 5000, .amplitude = 90 } });
    _ = c.play(16, 0);
    _ = c.drain(fake.backend());
    // Cut to max_ms.
    try std.testing.expectEqual(@as(u16, 1000), fake.seen[1].one_shot.ms);
    for (17..16 + max_defined) |id| try c.define(@intCast(id), .{ .effect = .tick });
    try std.testing.expectError(error.TableFull, c.define(255, .{ .effect = .tick }));
    // An existing id still replaces when the table is full.
    try c.define(20, .{ .effect = .click });
}

test "haptics oneShot cuts to max_ms, defaults the amplitude and refuses zeros" {
    var c: Core = .init(.{ .min_interval_ms = 0, .max_ms = 250 });
    var fake: Fake = .{};
    try std.testing.expectEqual(Outcome.queued, c.oneShot(100_000, null, 0));
    _ = c.drain(fake.backend());
    try std.testing.expectEqual(@as(u16, 250), fake.seen[0].one_shot.ms);
    try std.testing.expectEqual(@as(u8, 0), fake.seen[0].one_shot.amplitude);
    try std.testing.expectEqual(Outcome.invalid, c.oneShot(0, null, 1));
    try std.testing.expectEqual(Outcome.invalid, c.oneShot(10, 0, 1));
    try std.testing.expectEqual(@as(u32, 2), c.stats().dropped_invalid);
    try std.testing.expect(c.drain(fake.backend()) == null);
}

test "haptics requests pack into a non-zero word and round trip" {
    const cases = [_]Request{
        .{ .effect = .tick },
        .{ .effect = .double_click },
        .{ .one_shot = .{ .ms = 1, .amplitude = 0 } },
        .{ .one_shot = .{ .ms = 65535, .amplitude = 255 } },
        .cancel,
    };
    for (cases) |r| {
        const word = r.pack();
        try std.testing.expect(word != 0);
        try std.testing.expectEqualDeep(r, Request.unpack(word).?);
    }
    try std.testing.expect(Request.unpack(0) == null);
    try std.testing.expect(Request.unpack(0x00_00_00_09) == null);
    try std.testing.expect(Request.unpack(0x00_09_00_01) == null);
}

test "haptics a failing result is reported once per kind and sets the device state" {
    var c: Core = .init(.{ .min_interval_ms = 0 });
    var fake: Fake = .{ .result = .denied };
    _ = c.play(1, 0);
    var done = c.drain(fake.backend()).?;
    try std.testing.expect(done.first);
    _ = c.play(1, 1);
    done = c.drain(fake.backend()).?;
    try std.testing.expect(!done.first);
    try std.testing.expectEqual(Device.permission_denied, c.stats().device);
    try std.testing.expectEqual(@as(u32, 2), c.stats().failed);
    try std.testing.expectEqual(@as(u32, 0), c.stats().performed);
    fake.result = .no_vibrator;
    _ = c.play(1, 2);
    done = c.drain(fake.backend()).?;
    try std.testing.expect(done.first);
    try std.testing.expectEqual(Device.no_vibrator, c.stats().device);
    fake.result = .ok;
    _ = c.play(1, 3);
    _ = c.drain(fake.backend());
    try std.testing.expectEqual(Device.ready, c.stats().device);
}

test "haptics the worker thread carries out a play and cancels on stop" {
    var fake: Fake = .{};
    try startWith(.{ .min_interval_ms = 0 }, fake.backend());
    defer stop();
    play(3);
    var waited: u32 = 0;
    while (stats().performed < 1 and waited < 2000) : (waited += 5) sdl.SDL_Delay(5);
    try std.testing.expectEqual(@as(u32, 1), stats().performed);
    try std.testing.expectEqual(Effect.heavy_click, fake.seen[0].effect);
    suspended();
    waited = 0;
    while (@atomicLoad(usize, &fake.n, .acquire) < 2 and waited < 2000) : (waited += 5) sdl.SDL_Delay(5);
    try std.testing.expect(fake.seen[1] == .cancel);
    play(3);
    try std.testing.expectEqual(@as(u32, 1), stats().dropped_muted);
    stop();
    try std.testing.expect(thread == null);
}

const FakePad = struct {
    var calls: [8]struct { id: u32, rumble: Rumble } = undefined;
    var n: usize = 0;

    fn rumble(id: u32, r: Rumble) Result {
        calls[n] = .{ .id = id, .rumble = r };
        n += 1;
        return .ok;
    }
};

test "haptics pad rumble maps effects to fixed pulses and amplitudes to motor strength" {
    try std.testing.expectEqual(Rumble{ .strength = 0x4000, .ms = 15 }, rumbleFor(.{ .effect = .tick }));
    try std.testing.expectEqual(Rumble{ .strength = 0xFFFF, .ms = 45 }, rumbleFor(.{ .effect = .heavy_click }));
    try std.testing.expectEqual(Rumble{ .strength = 0xFFFF, .ms = 200 }, rumbleFor(.{ .one_shot = .{ .ms = 200, .amplitude = 255 } }));
    try std.testing.expectEqual(Rumble{ .strength = 257, .ms = 30 }, rumbleFor(.{ .one_shot = .{ .ms = 30, .amplitude = 1 } }));
    try std.testing.expectEqual(Rumble{ .strength = default_pad_strength, .ms = 30 }, rumbleFor(.{ .one_shot = .{ .ms = 30, .amplitude = 0 } }));
    try std.testing.expectEqual(Rumble{ .strength = 0, .ms = 0 }, rumbleFor(.cancel));
}

test "haptics plays follow the device the player used last" {
    FakePad.n = 0;
    var phone: Fake = .{};
    var r: Router = .{ .phone = phone.backend(), .pad = FakePad.rumble };
    const backend = r.backend();
    var e: sdl.SDL_Event = .{ .key = .{ .type = sdl.SDL_EVENT_KEY_DOWN, .which = 1, .key = sdl.SDLK_A } };
    const play_click: Request = .{ .effect = .click };

    // Nothing used yet: the phone.
    try std.testing.expectEqual(Result.ok, backend.perform(backend.context, play_click));
    try std.testing.expectEqual(@as(usize, 1), phone.n);
    try std.testing.expectEqual(@as(usize, 0), FakePad.n);

    // A button on pad 7: the pad. A stick inside the drift zone changes nothing; one past it does.
    e = .{ .gbutton = .{ .type = sdl.SDL_EVENT_GAMEPAD_BUTTON_DOWN, .which = 7 } };
    r.noteInput(&e);
    try std.testing.expectEqual(@as(u32, 7), r.last_pad.load(.monotonic));
    e = .{ .gaxis = .{ .type = sdl.SDL_EVENT_GAMEPAD_AXIS_MOTION, .which = 9, .value = 3000 } };
    r.noteInput(&e);
    try std.testing.expectEqual(@as(u32, 7), r.last_pad.load(.monotonic));
    _ = backend.perform(backend.context, .{ .one_shot = .{ .ms = 100, .amplitude = 255 } });
    try std.testing.expectEqual(@as(usize, 1), phone.n);
    try std.testing.expectEqual(@as(u32, 7), FakePad.calls[0].id);
    try std.testing.expectEqual(Rumble{ .strength = 0xFFFF, .ms = 100 }, FakePad.calls[0].rumble);
    e = .{ .gaxis = .{ .type = sdl.SDL_EVENT_GAMEPAD_AXIS_MOTION, .which = 9, .value = -20000 } };
    r.noteInput(&e);
    try std.testing.expectEqual(@as(u32, 9), r.last_pad.load(.monotonic));

    // A cancel stops the pad that rumbled, and the phone is not asked: it was not used since its cancel.
    _ = backend.perform(backend.context, .{ .effect = .tick });
    _ = backend.perform(backend.context, .cancel);
    try std.testing.expectEqual(Rumble{ .strength = 0, .ms = 0 }, FakePad.calls[FakePad.n - 1].rumble);
    try std.testing.expectEqual(@as(u32, 9), FakePad.calls[FakePad.n - 1].id);

    // The agent's pad is not a device.
    e = .{ .gbutton = .{ .type = sdl.SDL_EVENT_GAMEPAD_BUTTON_DOWN, .which = gamepad.agent_id } };
    r.noteInput(&e);
    e = .{ .gaxis = .{ .type = sdl.SDL_EVENT_GAMEPAD_AXIS_MOTION, .which = gamepad.agent_id, .value = 30000 } };
    r.noteInput(&e);
    try std.testing.expectEqual(@as(u32, 9), r.last_pad.load(.monotonic));

    // The Back key a pad's B button sends, and a key with no keyboard, are not the phone.
    e = .{ .key = .{ .type = sdl.SDL_EVENT_KEY_DOWN, .which = 1, .key = sdl.SDLK_AC_BACK } };
    r.noteInput(&e);
    e = .{ .key = .{ .type = sdl.SDL_EVENT_KEY_DOWN, .which = 0, .key = sdl.SDLK_A } };
    r.noteInput(&e);
    try std.testing.expectEqual(@as(u32, 9), r.last_pad.load(.monotonic));
    // A touch hands plays back to the phone, and unplugging the pad in use does too.
    e = .{ .tfinger = .{ .type = sdl.SDL_EVENT_FINGER_DOWN } };
    r.noteInput(&e);
    try std.testing.expectEqual(@as(u32, 0), r.last_pad.load(.monotonic));
    e = .{ .gbutton = .{ .type = sdl.SDL_EVENT_GAMEPAD_BUTTON_DOWN, .which = 9 } };
    r.noteInput(&e);
    e = .{ .gdevice = .{ .type = sdl.SDL_EVENT_GAMEPAD_REMOVED, .which = 4 } };
    r.noteInput(&e);
    try std.testing.expectEqual(@as(u32, 9), r.last_pad.load(.monotonic));
    e = .{ .gdevice = .{ .type = sdl.SDL_EVENT_GAMEPAD_REMOVED, .which = 9 } };
    r.noteInput(&e);
    try std.testing.expectEqual(@as(u32, 0), r.last_pad.load(.monotonic));
    const before = phone.n;
    _ = backend.perform(backend.context, play_click);
    try std.testing.expectEqual(before + 1, phone.n);
}

test "haptics without a backend every call is a counted no-op" {
    if (supported) return error.SkipZigTest;
    stop();
    core = .init(.{});
    try start(.{});
    play(1);
    oneShot(20, null);
    play(0);
    const s = stats();
    try std.testing.expectEqual(Device.unsupported, s.device);
    try std.testing.expectEqual(@as(u32, 2), s.dropped_unsupported);
    setEnabled(false);
    suspended();
    resumed();
    stop();
}

test "haptics query is valid JSON" {
    core = .init(.{});
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try query(null, &w);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, w.buffered(), .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try std.testing.expect(obj.get("enabled").?.bool);
    try std.testing.expectEqualStrings("unknown", obj.get("device").?.string);
    try std.testing.expectEqual(@as(i64, 0), obj.get("requested").?.integer);
}
