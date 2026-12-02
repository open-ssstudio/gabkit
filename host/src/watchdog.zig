//! The freeze watchdog (docs/host.md "Freeze watchdog"): a thread that notices when the game thread stops reaching
//! `iterate` for `Config.threshold_ms`, writes a report with the game thread's stack (Linux and Android) and hands it to
//! `forward` (Crashlytics through `host.firebase`). The game thread's cost is one atomic store a frame (`beat`).
const std = @import("std");
const builtin = @import("builtin");
const sdl = @import("sdl");
const crash = @import("crash.zig");
const linux = std.os.linux;

const elf_signals = builtin.os.tag == .linux;
const ns_per_ms = std.time.ns_per_ms;

/// `host.app.Config.watchdog`.
pub const Config = struct {
    /// Off also for `--gk-script` and `--gk-headless` runs, whatever this says.
    enabled: bool = true,
    /// How long the game thread may go without a frame before it counts as frozen (owner decision: 5 s).
    threshold_ms: u32 = 5000,
    /// Reports per session; later freezes are not reported.
    max_reports: u8 = 3,
};

pub const poll_interval_ms = 250;
/// Frames the game must run after start and after each resume before a stall counts.
pub const warmup_beats = 3;
/// How long the watchdog waits for the game thread's signal handler to take its stack.
pub const capture_wait_ms = 100;
pub const report_bytes = 4096;
pub const scene_bytes = 64;

pub const Stall = struct {
    /// How long the game thread has gone (on `.recovered`: went) without a frame.
    stalled_ms: u64,
    /// The beat count the game thread stopped at (frames since start).
    frame: u64,
};

/// One freeze, for `forward`. Every slice lives until the hook returns.
pub const Freeze = struct {
    stall: Stall,
    /// One line: `game thread stalled N ms at frame F (scene S, thread R, wchan W)`.
    message: []const u8,
    /// The game thread's stack, innermost first; empty when it could not be taken.
    stack: []const usize,
    /// `stack` as `module+0xOFFSET BUILD` frames separated by U+001F (`host.crash.appendFrames`).
    frames: []const u8,
    /// The full text report (also logged, to logcat or stderr).
    report: []const u8,
};

pub const Event = union(enum) {
    freeze: Freeze,
    /// The game thread ran a frame again after a reported freeze.
    recovered: Stall,
};

/// Called on the watchdog thread for each reported freeze and its recovery. Set before `start` (`host.firebase.start`
/// sets it in Firebase builds).
pub const Forward = *const fn (event: Event) void;
pub var forward: ?Forward = null;

/// What the detector reads each poll.
pub const Sample = struct {
    beat: u64,
    /// The app is in the background: SDL may stop calling `iterate`.
    suspended: bool = false,
    /// Bumped on each resume; a change re-arms the warm-up.
    epoch: u32 = 0,
    /// `allowStall` grace that applies to the current beat.
    grace_ms: u32 = 0,
};

/// Decides, from polls of the beat on a monotonic clock, when the game thread is frozen. Pure: no clock, no threads.
pub const Detector = struct {
    threshold_ns: u64,
    max_reports: u32,
    interval_ns: u64 = poll_interval_ms * ns_per_ms,
    beat: u64,
    epoch: u32 = 0,
    /// When the beat was last seen to change, or the baseline was last reset.
    changed_ns: u64,
    polled_ns: u64,
    /// Beats since start or the last resume, up to `warmup_beats`.
    warm: u32 = 0,
    /// This stall has fired (reported or over the cap); nothing more until the beat changes.
    stalled: bool = false,
    reported: bool = false,
    stall_start_ns: u64 = 0,
    reports: u32 = 0,

    pub const Outcome = union(enum) { none, fire: Stall, recovered: Stall };

    /// `first` is the state at start: its beat and epoch are the baseline.
    pub fn init(c: Config, first: Sample, now_ns: u64) Detector {
        return .{
            .threshold_ns = @as(u64, c.threshold_ms) * ns_per_ms,
            .max_reports = c.max_reports,
            .beat = first.beat,
            .epoch = first.epoch,
            .changed_ns = now_ns,
            .polled_ns = now_ns,
        };
    }

    pub fn observe(d: *Detector, now_ns: u64, s: Sample) Outcome {
        // A late poll means this process did not run (device suspend, cached-app freezer, SIGSTOP, a debugger).
        const gap = now_ns -| d.polled_ns > 2 * d.interval_ns;
        d.polled_ns = now_ns;
        if (s.beat != d.beat) {
            const recovered: Stall = .{ .stalled_ms = (now_ns -| d.stall_start_ns) / ns_per_ms, .frame = d.beat };
            d.warm +|= @intCast(@min(s.beat -% d.beat, warmup_beats));
            d.beat = s.beat;
            d.changed_ns = now_ns;
            const was_reported = d.reported;
            d.stalled = false;
            d.reported = false;
            if (was_reported) return .{ .recovered = recovered };
        }
        if (s.epoch != d.epoch) {
            d.epoch = s.epoch;
            d.warm = 0;
            d.changed_ns = now_ns;
        }
        if (s.suspended) {
            d.warm = 0;
            d.changed_ns = now_ns;
            return .none;
        }
        if (gap) {
            d.changed_ns = now_ns;
            return .none;
        }
        if (d.stalled or d.warm < warmup_beats) return .none;
        const stalled_ns = now_ns -| d.changed_ns;
        if (stalled_ns < d.threshold_ns + @as(u64, s.grace_ms) * ns_per_ms) return .none;
        d.stalled = true;
        d.stall_start_ns = d.changed_ns;
        if (d.reports >= d.max_reports) return .none;
        d.reports += 1;
        d.reported = true;
        return .{ .fire = .{ .stalled_ms = stalled_ns / ns_per_ms, .frame = d.beat } };
    }

    /// The fired stall was not reported (a debugger is attached): it does not count against the cap or recover.
    pub fn withdraw(d: *Detector) void {
        std.debug.assert(d.reported and d.reports > 0);
        d.reports -= 1;
        d.reported = false;
    }
};

// Game thread state. `beats` is written only by the game thread; the watchdog reads `beat_count`.
var beats: u64 = 0;
var beat_count: std.atomic.Value(u64) = .init(0);
var suspended: std.atomic.Value(bool) = .init(false);
var epoch: std.atomic.Value(u32) = .init(0);
/// `allowStall`: the beat it was called in (low 32 bits) above the grace in ms.
var grace: std.atomic.Value(u64) = .init(0);

var running = false;
var thread: ?std.Thread = null;
var stopping: std.atomic.Value(bool) = .init(false);
var mutex: ?*sdl.SDL_Mutex = null;
var condition: ?*sdl.SDL_Condition = null;
var game_tid: i32 = 0;

/// The game thread reached `iterate`. One atomic store; game thread only.
pub inline fn beat() void {
    beats +%= 1;
    beat_count.store(beats, .release);
}

/// The app is going to the background. Any thread. SDL delivers it on the game thread, so a freeze that runs on into the
/// background is still reported.
pub fn background() void {
    suspended.store(true, .release);
}

/// The app is back in the foreground: watch again after the warm-up. Game thread.
pub fn foreground() void {
    _ = epoch.fetchAdd(1, .release);
    suspended.store(false, .release);
}

/// A one-shot grace of `ms` on top of the threshold for the rest of this frame, before a known long synchronous load.
/// Several calls in one frame keep the largest grace. Game thread.
pub fn allowStall(ms: u32) void {
    const tag: u64 = @as(u32, @truncate(beats));
    const held = grace.load(.monotonic);
    const kept: u32 = if (held >> 32 == tag) @truncate(held) else 0;
    grace.store(tag << 32 | @max(ms, kept), .release);
}

const Scene = struct {
    var seq: std.atomic.Value(u32) = .init(0);
    var len: std.atomic.Value(u8) = .init(0);
    var bytes: [scene_bytes]std.atomic.Value(u8) = @splat(.init(0));

    fn read(out: *[scene_bytes]u8) []const u8 {
        for (0..4) |_| {
            const before = seq.load(.acquire);
            if (before & 1 != 0) continue;
            const n = len.load(.acquire);
            for (out[0..n], bytes[0..n]) |*o, *b| o.* = b.load(.acquire);
            if (seq.load(.acquire) == before) return out[0..n];
        }
        return "";
    }
};

/// Where the player is, for the report (`host.firebase.setScene` also calls it). Cut to 64 bytes on a UTF-8 boundary.
/// Game thread.
pub fn setScene(name: []const u8) void {
    var n = @min(name.len, scene_bytes);
    if (n < name.len) {
        while (n > 0 and name[n] & 0xc0 == 0x80) n -= 1;
    }
    const seq = Scene.seq.load(.monotonic);
    Scene.seq.store(seq +% 1, .release);
    for (Scene.bytes[0..n], name[0..n]) |*b, c| b.store(c, .release);
    Scene.len.store(@intCast(n), .release);
    Scene.seq.store(seq +% 2, .release);
}

/// Starts the watchdog thread with the calling thread as the game thread. Once per run, after the game's init.
pub fn start(c: Config) !void {
    if (running) return error.WatchdogAlreadyStarted;
    if (!c.enabled) return;
    stopping.store(false, .release);
    // A run starts in the foreground; lifecycle state left by an earlier start does not carry over.
    suspended.store(false, .release);
    epoch.store(0, .release);
    if (elf_signals) {
        game_tid = linux.gettid();
        Capture.install();
    }
    errdefer if (elf_signals) Capture.restore();
    mutex = sdl.SDL_CreateMutex() orelse return error.WatchdogInit;
    errdefer {
        sdl.SDL_DestroyMutex(mutex);
        mutex = null;
    }
    condition = sdl.SDL_CreateCondition() orelse return error.WatchdogInit;
    errdefer {
        sdl.SDL_DestroyCondition(condition);
        condition = null;
    }
    const detector: Detector = .init(c, sample(), sdl.SDL_GetTicksNS());
    thread = try std.Thread.spawn(.{}, run, .{detector});
    running = true;
}

/// Stops and joins the thread. Before `host.crash.deinit`; a no-op when the watchdog never started.
pub fn stop() void {
    if (!running) return;
    stopping.store(true, .release);
    sdl.SDL_LockMutex(mutex);
    sdl.SDL_SignalCondition(condition);
    sdl.SDL_UnlockMutex(mutex);
    thread.?.join();
    thread = null;
    if (elf_signals) Capture.restore();
    sdl.SDL_DestroyCondition(condition);
    sdl.SDL_DestroyMutex(mutex);
    condition = null;
    mutex = null;
    running = false;
}

/// Busy-spins the calling thread for `ms` without a frame: what a frozen game thread looks like (`gk.freeze`,
/// `host.firebase.testFreeze`). Never in shipped game code.
pub noinline fn freezeFor(ms: u32) void {
    const end = sdl.SDL_GetTicksNS() + @as(u64, ms) * ns_per_ms;
    // Most samples land in this function rather than in the clock read.
    while (sdl.SDL_GetTicksNS() < end) {
        var i: u32 = 0;
        while (i < 200_000) : (i += 1) std.mem.doNotOptimizeAway(i);
    }
}

/// The longest `gk.freeze`: gk-ctl waits 30 s for a reply by default.
pub const max_freeze_seconds = 25;

/// The seconds of `gk.freeze`: `seconds=N`, `N` or `{"seconds":N}`, 1 to `max_freeze_seconds`.
pub fn parseFreezeSeconds(args: []const u8) error{BadFreezeSeconds}!u32 {
    var text = std.mem.trim(u8, args, " \t\r\n{}");
    for ([_][]const u8{ "\"seconds\"", "seconds" }) |key| {
        if (std.mem.startsWith(u8, text, key)) text = std.mem.trimStart(u8, text[key.len..], " \t=:");
    }
    const seconds = std.fmt.parseInt(u32, std.mem.trimEnd(u8, text, " \t"), 10) catch return error.BadFreezeSeconds;
    if (seconds < 1 or seconds > max_freeze_seconds) return error.BadFreezeSeconds;
    return seconds;
}

fn sample() Sample {
    const b = beat_count.load(.acquire);
    const g = grace.load(.acquire);
    return .{
        .beat = b,
        .suspended = suspended.load(.acquire),
        .epoch = epoch.load(.acquire),
        .grace_ms = if (g >> 32 == @as(u32, @truncate(b))) @truncate(g) else 0,
    };
}

fn run(initial: Detector) void {
    var d = initial;
    sdl.SDL_LockMutex(mutex);
    defer sdl.SDL_UnlockMutex(mutex);
    while (!stopping.load(.acquire)) {
        _ = sdl.SDL_WaitConditionTimeout(condition, mutex, poll_interval_ms);
        if (stopping.load(.acquire)) break;
        switch (d.observe(sdl.SDL_GetTicksNS(), sample())) {
            .none => {},
            // A fatal report owns the process's last moments.
            .fire => |stall| if (tracerAttached() or crash.writing()) d.withdraw() else report(stall),
            .recovered => |stall| {
                if (forward) |hook| hook(.{ .recovered = stall });
                var line: crash.Report = .{ .buf = &message_buf };
                line.append("GabKit freeze ended: frame ");
                line.decimal(stall.frame);
                line.append(" after ");
                line.decimal(stall.stalled_ms);
                line.append(" ms");
                crash.log(line.text());
                warn(line.text());
            },
        }
    }
}

// Watchdog thread only.
var report_buf: [report_bytes]u8 = undefined;
var message_buf: [256]u8 = undefined;
var frames_buf: [crash.trace_count * 48]u8 = undefined;

fn report(stall: Stall) void {
    var stack_buf: [crash.trace_count]usize = undefined;
    const stack = if (elf_signals) Capture.take(&stack_buf) else &.{};
    var state_buf: [1]u8 = .{'?'};
    var wchan_buf: [64]u8 = undefined;
    const thread_state: []const u8 = if (elf_signals) threadState(&state_buf) else "?";
    const wchan: []const u8 = if (elf_signals) threadWchan(&wchan_buf) else "";
    var scene_buf: [scene_bytes]u8 = undefined;
    const scene = Scene.read(&scene_buf);

    var message: crash.Report = .{ .buf = &message_buf };
    message.append("game thread stalled ");
    message.decimal(stall.stalled_ms);
    message.append(" ms at frame ");
    message.decimal(stall.frame);
    message.append(" (scene ");
    message.escaped(if (scene.len == 0) "?" else scene, 128);
    message.append(", thread ");
    message.append(thread_state);
    message.append(", wchan ");
    message.escaped(if (wchan.len == 0) "?" else wchan, 64);
    message.append(")");

    var text: crash.Report = .{ .buf = &report_buf };
    text.append("GabKit freeze report v1\n");
    crash.appendHeader(&text);
    text.append("kind: freeze\nstalled-ms: ");
    text.decimal(stall.stalled_ms);
    text.append("\nframe: ");
    text.decimal(stall.frame);
    text.append("\nscene: ");
    text.escaped(scene, 128);
    text.append("\nthread-state: ");
    text.append(thread_state);
    text.append("\nwchan: ");
    text.escaped(wchan, 64);
    // The stack comes before the module rows, so a cut log entry keeps it.
    crash.appendTrace(&text, stack, .stack_first);

    var frames: crash.Report = .{ .buf = &frames_buf };
    crash.appendFrames(&frames, stack, 0x1f);

    var summary_buf: [message_buf.len + 16]u8 = undefined;
    var summary: crash.Report = .{ .buf = &summary_buf };
    summary.append("GabKit freeze: ");
    summary.append(message.text());
    // Into the log ring before the forward, which sends the ring with the non-fatal.
    crash.log(summary.text());
    if (forward) |hook| hook(.{ .freeze = .{
        .stall = stall,
        .message = message.text(),
        .stack = stack,
        .frames = frames.text(),
        .report = text.text(),
    } });
    // One entry per part: logcat cuts an entry at about 4 KB.
    const body = text.text();
    const stack_at = std.mem.indexOf(u8, body, "\nstack:\n") orelse body.len;
    const modules_at = std.mem.indexOfPos(u8, body, stack_at, "\nmodules:\n") orelse body.len;
    warn(summary.text());
    warn(body[0..stack_at]);
    if (stack_at < body.len) warn(body[stack_at + 1 .. modules_at]);
    if (modules_at < body.len) warn(body[modules_at + 1 ..]);
}

var log_buf: [report_bytes + 1]u8 = undefined;
extern "c" fn __android_log_write(priority: c_int, tag: [*:0]const u8, text: [*:0]const u8) c_int;

/// A warning that does not go through SDL's log functions: the frozen game thread may hold their lock. Watchdog thread.
fn warn(text: []const u8) void {
    if (builtin.abi.isAndroid()) {
        const n = @min(text.len, log_buf.len - 1);
        @memcpy(log_buf[0..n], text[0..n]);
        log_buf[n] = 0;
        const android_log_warn = 5;
        _ = __android_log_write(android_log_warn, "GabKit", @ptrCast(&log_buf));
    } else if (builtin.os.tag == .windows) {
        std.debug.print("{s}\n", .{text});
    } else {
        writeAll(2, text);
        writeAll(2, "\n");
    }
}

fn writeAll(fd: c_int, bytes: []const u8) void {
    var done: usize = 0;
    while (done < bytes.len) {
        const n = std.c.write(fd, bytes[done..].ptr, bytes.len - done);
        if (n < 0 and std.c.errno(n) == .INTR) continue;
        if (n <= 0) return;
        done += @intCast(n);
    }
}

/// A debugger stops every thread at a breakpoint: that is not a freeze.
fn tracerAttached() bool {
    if (!elf_signals) return false;
    var buf: [2048]u8 = undefined;
    const status = readProc("/proc/self/status", &buf);
    const key = "TracerPid:";
    const at = std.mem.indexOf(u8, status, key) orelse return false;
    const rest = std.mem.trimStart(u8, status[at + key.len ..], " \t");
    const end = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
    const pid = std.fmt.parseInt(u32, rest[0..end], 10) catch return false;
    return pid != 0;
}

fn threadState(out: *[1]u8) []const u8 {
    var path: [64]u8 = undefined;
    const p = std.mem.printSentinel(&path, "/proc/self/task/{d}/stat", .{game_tid}, 0) catch return "?";
    var buf: [512]u8 = undefined;
    const stat = readProc(p, &buf);
    const close = std.mem.lastIndexOfScalar(u8, stat, ')') orelse return "?";
    if (close + 2 >= stat.len) return "?";
    out[0] = stat[close + 2];
    return out;
}

fn threadWchan(out: *[64]u8) []const u8 {
    var path: [64]u8 = undefined;
    const p = std.mem.printSentinel(&path, "/proc/self/task/{d}/wchan", .{game_tid}, 0) catch return "";
    return std.mem.trim(u8, readProc(p, out), " \n");
}

/// The start of a /proc file; empty when it cannot be read.
fn readProc(path: [:0]const u8, buf: []u8) []const u8 {
    const fd = std.c.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, @as(c_uint, 0));
    if (fd < 0) return "";
    defer _ = std.c.close(fd);
    var n: usize = 0;
    while (n < buf.len) {
        const got = std.c.read(fd, buf[n..].ptr, buf.len - n);
        if (got < 0 and std.c.errno(got) == .INTR) continue;
        if (got <= 0) break;
        n += @intCast(got);
    }
    return buf[0..n];
}

/// The game thread's stack, taken by a real-time signal sent to it: the handler walks its own frames
/// (`host.crash.signalTrace`) into `frames` and publishes them.
const Capture = struct {
    const idle: u8 = 0;
    const requested: u8 = 1;
    const writing: u8 = 2;
    const done: u8 = 3;

    var state: std.atomic.Value(u8) = .init(idle);
    var frames: [crash.trace_count]usize = undefined;
    var count: usize = 0;
    var signal: ?std.c.SIG = null;
    var previous: std.c.Sigaction = undefined;
    var bounds: crash.StackBounds = .{};

    /// Takes the first real-time signal nobody handles; with none free, reports carry no stack.
    fn install() void {
        bounds = .current();
        state.store(idle, .release);
        var mask: std.c.sigset_t = undefined;
        _ = std.c.sigemptyset(&mask);
        const action: std.c.Sigaction = .{
            .handler = .{ .sigaction = handle },
            .mask = mask,
            .flags = linux.SA.SIGINFO | linux.SA.ONSTACK | linux.SA.RESTART,
        };
        var n: u32 = std.c.sigrtmin();
        while (n <= std.c.sigrtmax()) : (n += 1) {
            const sig: std.c.SIG = @enumFromInt(n);
            var old: std.c.Sigaction = undefined;
            if (std.c.sigaction(sig, null, &old) != 0) continue;
            // SIG_DFL is a null handler.
            if (old.flags & linux.SA.SIGINFO != 0 or old.handler.handler != null) continue;
            if (std.c.sigaction(sig, &action, &previous) != 0) continue;
            signal = sig;
            return;
        }
        warn("GabKit watchdog: no free real-time signal, freeze reports carry no stack");
    }

    fn restore() void {
        const sig = signal orelse return;
        // A capture that timed out can leave the signal pending, and its default action ends the process: ignoring it
        // first discards it.
        var ignore: std.c.Sigaction = .{ .handler = .{ .handler = std.c.SIG.IGN }, .mask = undefined, .flags = 0 };
        _ = std.c.sigemptyset(&ignore.mask);
        _ = std.c.sigaction(sig, &ignore, null);
        _ = std.c.sigaction(sig, &previous, null);
        signal = null;
    }

    fn handle(_: std.c.SIG, _: *const std.c.siginfo_t, ctx: ?*anyopaque) callconv(.c) void {
        // A signal that arrives after the watchdog gave up finds the request withdrawn.
        if (state.cmpxchgStrong(requested, writing, .acquire, .monotonic) != null) return;
        count = crash.signalTrace(ctx, bounds, &frames);
        state.store(done, .release);
    }

    fn take(out: *[crash.trace_count]usize) []const usize {
        const sig = signal orelse return &.{};
        state.store(requested, .release);
        if (linux.errno(linux.tgkill(linux.getpid(), game_tid, sig)) != .SUCCESS) {
            state.store(idle, .release);
            return &.{};
        }
        var waited: u32 = 0;
        while (state.load(.acquire) != done) : (waited += 1) {
            if (waited == capture_wait_ms) {
                // The handler has not started (signal blocked, thread in an uninterruptible wait): withdraw.
                if (state.cmpxchgStrong(requested, idle, .acq_rel, .acquire) == null) return &.{};
            }
            // Started: the handler only walks frames, so it finishes promptly.
            sdl.SDL_Delay(1);
        }
        const n = count;
        @memcpy(out[0..n], frames[0..n]);
        state.store(idle, .release);
        return out[0..n];
    }
};

const testing = std.testing;

fn testDetector(threshold_ms: u32) Detector {
    return .init(.{ .threshold_ms = threshold_ms, .max_reports = 3 }, .{ .beat = 0 }, 0);
}

/// Polls every 250 ms from `from` to `to` (inclusive) with the same sample; returns the first outcome that is not none.
fn pollUntil(d: *Detector, from_ms: u64, to_ms: u64, s: Sample) struct { Detector.Outcome, u64 } {
    var t = from_ms;
    while (t <= to_ms) : (t += poll_interval_ms) {
        const outcome = d.observe(t * ns_per_ms, s);
        if (outcome != .none) return .{ outcome, t };
    }
    return .{ .none, to_ms };
}

test "watchdog detector fires once past the threshold and re-arms only after the beat changes" {
    var d = testDetector(5000);
    try testing.expectEqual(Detector.Outcome.none, d.observe(250 * ns_per_ms, .{ .beat = 10 }));
    const fired, const at = pollUntil(&d, 500, 20_000, .{ .beat = 10 });
    try testing.expectEqual(@as(u64, 5250), at);
    try testing.expectEqual(@as(u64, 5000), fired.fire.stalled_ms);
    try testing.expectEqual(@as(u64, 10), fired.fire.frame);
    // Still stuck: no second report for the same stall.
    try testing.expectEqual(Detector.Outcome.none, pollUntil(&d, at + 250, 60_000, .{ .beat = 10 })[0]);
    const back = d.observe(60_250 * ns_per_ms, .{ .beat = 11 });
    try testing.expectEqual(@as(u64, 10), back.recovered.frame);
    try testing.expectEqual(@as(u64, 60_000), back.recovered.stalled_ms);
    // Re-armed: a new stall fires again.
    try testing.expect(pollUntil(&d, 60_500, 80_000, .{ .beat = 11 })[0] == .fire);
}

test "watchdog detector needs warm-up beats after start and after a resume" {
    var d = testDetector(1000);
    // Only two frames since start: a stuck first frame is not reported.
    try testing.expectEqual(Detector.Outcome.none, pollUntil(&d, 250, 10_000, .{ .beat = 2 })[0]);
    const fired, const at = pollUntil(&d, 10_250, 20_000, .{ .beat = 3 });
    try testing.expect(fired == .fire);
    try testing.expectEqual(@as(u64, 11_250), at);
    _ = d.observe(20_250 * ns_per_ms, .{ .beat = 4 });
    // A resume (new epoch) needs the warm-up again.
    try testing.expectEqual(Detector.Outcome.none, pollUntil(&d, 20_500, 30_000, .{ .beat = 4, .epoch = 1 })[0]);
    try testing.expect(pollUntil(&d, 30_250, 40_000, .{ .beat = 8, .epoch = 1 })[0] == .fire);
}

test "watchdog detector reports nothing while suspended and resets the baseline on a poll gap" {
    var d = testDetector(1000);
    _ = d.observe(250 * ns_per_ms, .{ .beat = 5 });
    try testing.expectEqual(Detector.Outcome.none, pollUntil(&d, 500, 30_000, .{ .beat = 5, .suspended = true })[0]);
    // Back in the foreground (the game thread bumped the epoch) and running.
    _ = d.observe(30_250 * ns_per_ms, .{ .beat = 9, .epoch = 1 });
    _ = d.observe(30_500 * ns_per_ms, .{ .beat = 12, .epoch = 1 });
    // The process did not run for 10 s (device suspend): no report for the time it was stopped.
    try testing.expectEqual(Detector.Outcome.none, d.observe(40_500 * ns_per_ms, .{ .beat = 12, .epoch = 1 }));
    const fired, const at = pollUntil(&d, 40_750, 50_000, .{ .beat = 12, .epoch = 1 });
    try testing.expectEqual(@as(u64, 41_500), at);
    try testing.expectEqual(@as(u64, 1000), fired.fire.stalled_ms);
}

test "watchdog detector allowStall extends the threshold for that beat only" {
    var d = testDetector(1000);
    _ = d.observe(250 * ns_per_ms, .{ .beat = 5 });
    const fired, const at = pollUntil(&d, 500, 20_000, .{ .beat = 5, .grace_ms = 4000 });
    try testing.expectEqual(@as(u64, 5250), at);
    try testing.expectEqual(@as(u64, 5000), fired.fire.stalled_ms);
    _ = d.observe(5500 * ns_per_ms, .{ .beat = 6 });
    // The next beat has no grace.
    try testing.expectEqual(@as(u64, 6500), pollUntil(&d, 5750, 20_000, .{ .beat = 6 })[1]);
}

test "watchdog allowStall keeps the largest grace asked in a frame" {
    allowStall(4000);
    allowStall(1000);
    try testing.expectEqual(@as(u32, 4000), @as(u32, @truncate(grace.load(.acquire))));
    allowStall(9000);
    try testing.expectEqual(@as(u32, 9000), @as(u32, @truncate(grace.load(.acquire))));
}

test "watchdog detector stops reporting after the session cap and a withdrawn report does not count" {
    var d = testDetector(1000);
    var beat_now: u64 = 3;
    var t: u64 = 250;
    var fired: u32 = 0;
    for (0..6) |i| {
        _ = d.observe(t * ns_per_ms, .{ .beat = beat_now });
        const outcome, const at = pollUntil(&d, t + 250, t + 5000, .{ .beat = beat_now });
        if (outcome == .fire) {
            fired += 1;
            if (i == 0) d.withdraw();
        }
        beat_now += 3;
        t = at + 250;
    }
    try testing.expectEqual(@as(u32, 4), fired);
    try testing.expectEqual(@as(u32, 3), d.reports);
}

test "watchdog gk.freeze takes seconds as key=value, a bare number or JSON" {
    try testing.expectEqual(@as(u32, 8), try parseFreezeSeconds("seconds=8"));
    try testing.expectEqual(@as(u32, 25), try parseFreezeSeconds(" 25 "));
    try testing.expectEqual(@as(u32, 5), try parseFreezeSeconds("{\"seconds\": 5}"));
    try testing.expectError(error.BadFreezeSeconds, parseFreezeSeconds(""));
    try testing.expectError(error.BadFreezeSeconds, parseFreezeSeconds("seconds=0"));
    try testing.expectError(error.BadFreezeSeconds, parseFreezeSeconds("seconds=26"));
    try testing.expectError(error.BadFreezeSeconds, parseFreezeSeconds("minutes=1"));
}

test "watchdog setScene keeps 64 bytes on a UTF-8 boundary" {
    var out: [scene_bytes]u8 = undefined;
    setScene("hall");
    try testing.expectEqualStrings("hall", Scene.read(&out));
    const a63: [63]u8 = @splat('a');
    setScene(&a63 ++ "é");
    try testing.expectEqualStrings(&a63, Scene.read(&out));
    setScene("");
}

test "watchdog thread reports a frozen game thread once, with a stack inside the spinning function" {
    if (!elf_signals or builtin.abi.isAndroid()) return error.SkipZigTest;
    const Spin = struct {
        var release: std.atomic.Value(bool) = .init(false);
        var start_failed: std.atomic.Value(bool) = .init(false);
        var reports: std.atomic.Value(u32) = .init(0);
        var recoveries: std.atomic.Value(u32) = .init(0);
        var hit: std.atomic.Value(bool) = .init(false);
        var frames_ok: std.atomic.Value(bool) = .init(false);

        noinline fn spin() void {
            const flag: *volatile bool = &release.raw;
            while (!flag.*) {}
        }

        fn hook(event: Event) void {
            switch (event) {
                .freeze => |f| {
                    _ = reports.fetchAdd(1, .acq_rel);
                    const begin = @intFromPtr(&spin);
                    for (f.stack) |addr| if (addr >= begin and addr < begin + 256) hit.store(true, .release);
                    frames_ok.store(f.frames.len != 0 and std.mem.indexOf(u8, f.report, "kind: freeze") != null, .release);
                    release.store(true, .release);
                },
                .recovered => _ = recoveries.fetchAdd(1, .acq_rel),
            }
        }

        fn game() void {
            start(.{ .threshold_ms = 50 }) catch {
                start_failed.store(true, .release);
                return;
            };
            for (0..warmup_beats + 1) |_| beat();
            spin();
            // Let the watchdog see the recovery before stopping it.
            for (0..80) |_| {
                beat();
                if (recoveries.load(.acquire) != 0) break;
                sdl.SDL_Delay(poll_interval_ms / 2);
            }
            stop();
        }
    };
    forward = Spin.hook;
    defer forward = null;
    // Earlier tests' lifecycle events may have left the app marked as in the background.
    foreground();
    const game = try std.Thread.spawn(.{}, Spin.game, .{});
    // Without a report the spin would never end.
    var waited: u32 = 0;
    while (!Spin.release.load(.acquire) and !Spin.start_failed.load(.acquire) and waited < 10_000) : (waited += 10) sdl.SDL_Delay(10);
    Spin.release.store(true, .release);
    game.join();
    try testing.expect(!Spin.start_failed.load(.acquire));
    try testing.expect(Spin.reports.load(.acquire) >= 1);
    try testing.expect(Spin.hit.load(.acquire));
    try testing.expect(Spin.frames_ok.load(.acquire));
    try testing.expectEqual(@as(u32, 1), Spin.recoveries.load(.acquire));
}
