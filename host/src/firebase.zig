//! Firebase Analytics and Crashlytics on Android (docs/host.md "Firebase"). Present when the app is built with the
//! firebase glue (`Glue.firebase`, which sets `host_options.firebase`); everywhere else every call is a no-op and
//! nothing here is compiled. Game thread only, except the crash and freeze forwards.
//!
//! Analytics records reach Java through `host.analytics` (one `send` per frame). Crashlytics keys, logs and the
//! panic forward go through Crashlytics' native API (`external_api_*` in libcrashlytics.so). That API attaches the
//! calling thread to the JVM and calls into Java itself, so each call costs about one JNI round trip.
const std = @import("std");
const builtin = @import("builtin");
const host_options = @import("host_options");
const gk = @import("gk_analytics");
const analytics = @import("analytics.zig");
const crash = @import("crash.zig");
const watchdog = @import("watchdog.zig");
const android = if (enabled) @import("firebase_android.zig") else struct {};

pub const enabled = builtin.abi.isAndroid() and host_options.firebase;
/// `Glue.firebase.analytics`: the `firebase` sink of `host.analytics`.
pub const analytics_enabled = enabled and host_options.firebase_analytics;
/// `Glue.firebase.crashlytics`: keys, logs, non-fatals and the crash forward.
pub const crashlytics_enabled = enabled and host_options.firebase_crashlytics;

pub const Channel = enum { dev, beta, release };
/// The build's channel (`Glue.firebase.channel`), sent as the `gk_channel` user property; null without the glue.
pub const channel: ?Channel = if (host_options.firebase) std.meta.stringToEnum(Channel, host_options.firebase_channel).? else null;

/// Whether the game offers the share sheet for `host.crash` reports (owner decision: dev and beta builds only): false
/// on the release channel. Null without the firebase glue: there is no channel, so the game decides. The report is
/// written in every build either way.
pub const offer_crash_share: ?bool = if (channel) |c| c != .release else null;

pub const Consent = gk.Consent;

/// Called once by the host after `crash.init` (app.zig): the automatic keys and the crash forward.
pub fn start(app_version: []const u8) void {
    if (!enabled) return;
    android.start(app_version);
    if (crashlytics_enabled) {
        crash.forward = android.forwardCrash;
        watchdog.forward = android.forwardFreeze;
    }
}

/// Hands one analytics batch to the Java glue (the `firebase` sink of `host.analytics`).
pub fn send(batch: []const u8) void {
    if (!analytics_enabled) return;
    android.send(batch);
}

/// The player's answer to the analytics consent prompt, in the right order: on a yes, analytics storage is granted
/// and collection turns on; on a no, collection stays off, so Firebase sends nothing at all (not even the cookieless
/// pings that a denied `analytics_storage` with collection on would send). Crashlytics is left as it is.
pub fn grantConsent(granted: bool) void {
    if (!enabled) return;
    var q: gk.Queue(64) = .{};
    // Storage first, so the first record collected after the switch already carries the answer.
    q.consent(.{ .analytics_storage = granted });
    q.collection(granted, null);
    control(q.bytes());
}

/// Consent mode: null leaves a type unchanged, as Firebase's `setConsent` does. Queued analytics records are flushed
/// first, so they keep their order around the change. Consent alone does not turn collection on: use `grantConsent`
/// for the player's answer, or `setCollectionEnabled`.
pub fn setConsent(c: Consent) void {
    if (!enabled) return;
    var q: gk.Queue(64) = .{};
    q.consent(c);
    control(q.bytes());
}

/// Turns Analytics and Crashlytics collection on or off; null leaves one unchanged. Both persist across launches.
pub fn setCollectionEnabled(analytics_on: ?bool, crashlytics_on: ?bool) void {
    if (!enabled) return;
    var q: gk.Queue(64) = .{};
    q.collection(analytics_on, crashlytics_on);
    control(q.bytes());
}

fn control(record: []const u8) void {
    analytics.pumpActive();
    android.send(record);
}

/// A Crashlytics custom key (64 keys of up to 1 KB; GabKit uses 7, all named `gk_*`). Through the native API once it is
/// ready, through the Java SDK before, so no key is lost.
pub fn setKey(comptime key: []const u8, value: []const u8) void {
    comptime std.debug.assert(key.len != 0 and key.len < 128);
    if (!crashlytics_enabled) return;
    android.setKey(key, value);
}

/// The `gk_scene` key: a short name of where the player is. Also the scene of a freeze report (`host.watchdog.setScene`),
/// with or without the glue.
pub fn setScene(name: []const u8) void {
    watchdog.setScene(name);
    setKey("gk_scene", name);
}

/// The Crashlytics user id: the opaque account id, never an email or a name. Before the native API is ready it goes
/// through the Java SDK, like `setKey`.
pub fn setUserId(id: []const u8) void {
    if (!crashlytics_enabled) return;
    android.setUserId(id);
}

/// A non-fatal error (`GkError: name: message`) with the current log ring as Crashlytics logs. At most one per name a
/// minute: Crashlytics keeps only the 8 most recent non-fatals of a session.
pub fn recordError(comptime name: []const u8, message: []const u8) void {
    if (!crashlytics_enabled) return;
    const Slot = struct {
        var last_ms: ?u64 = null;
    };
    const now = android.nowMs();
    if (Slot.last_ms) |last| if (now -% last < std.time.ms_per_min) return;
    Slot.last_ms = now;
    var ring: crash.Ring = .{};
    recordErrorWith(android.api, name, message, ring.take());
}

/// The `gk_tick` key, at most once every 5 s; `force` (the `background` event) ignores the interval. Also retries
/// Crashlytics' native API while it is not ready yet.
pub fn updateKeys(ticks: u64, now_ms: u64, force: bool) void {
    if (!crashlytics_enabled) return;
    android.updateKeys(ticks, now_ms, force);
}

pub const TestCrash = enum { java, native, panic, anr };

/// Crashes on purpose to check the reports (docs/host.md "Firebase", the device check). Dev and beta channels only: a
/// release channel build that calls it does not compile.
pub fn testCrash(kind: TestCrash) void {
    if (comptime channel == .release) @compileError("host.firebase.testCrash is for dev and beta builds");
    switch (kind) {
        .panic => @panic("gk test panic (host.firebase.testCrash)"),
        .native => {
            const bad: *allowzero volatile u32 = @ptrFromInt(0);
            bad.* = 0x6b67;
        },
        .java, .anr => if (enabled) android.testCrash(kind),
    }
}

/// Freezes the game thread for `seconds` (a busy spin, no frames) to check the freeze watchdog: a `GkFreeze` non-fatal
/// past the threshold, and from about 10 s on Android often a kill by the system (`GkExit` on the next launch). Dev and
/// beta channels only, like `testCrash`; also works without the glue (the desktop log).
pub fn testFreeze(seconds: u32) void {
    if (comptime channel == .release) @compileError("host.firebase.testFreeze is for dev and beta builds");
    watchdog.freezeFor(seconds * std.time.ms_per_s);
}

// The logic below takes the Crashlytics calls as `api` (firebase_android.zig's `api` on a device, a recorder in the
// tests), so it runs headless. `api` has `ready() bool`, `setKey`, `log`, `recordError(name, message)` and `wait(ms)`.

/// How long the crash forward waits for Crashlytics' own writer before the process ends: a fixed wait, because the
/// native API gives no completion signal.
pub const forward_wait_ms = 200;

/// The `crash.forward` hook's work. A panic: the message as `gk_panic` and the ring as logs. A callback failure (the app
/// then exits with `SDL_APP_FAILURE`, which Crashlytics does not see as a crash): the ring as logs and a non-fatal
/// `GkError: callback: message`. Then a fixed wait for Crashlytics to write them.
pub fn forwardWith(api: anytype, kind: []const u8, message: []const u8, lines: []const []const u8) void {
    const callback = std.mem.eql(u8, kind, "callback");
    const ready = api.ready();
    if (ready) {
        if (!callback) api.setKey("gk_panic", message);
        for (lines) |line| api.log(line);
    }
    if (callback) api.recordError("callback", message);
    // Nothing handed to Crashlytics: nothing to wait for.
    if (ready or callback) api.wait(forward_wait_ms);
}

/// The `host.watchdog.forward` hook's work, on the watchdog thread. A freeze: the log ring (which ends with the
/// watchdog's own warning) as Crashlytics logs, then the `GkFreeze` non-fatal with the game thread's frames (`api.recordFreeze`). A recovery:
/// `api.freezeEnded` (the Java side logs it and sets `gk_last_freeze_ms`). The watchdog caps reports per session.
pub fn recordFreezeWith(api: anytype, event: watchdog.Event, lines: []const []const u8) void {
    switch (event) {
        .freeze => |f| {
            if (api.ready()) for (lines) |line| api.log(line);
            api.recordFreeze(f.message, f.frames);
        },
        .recovered => |stall| api.freezeEnded(stall.stalled_ms),
    }
}

/// A non-fatal with the log ring: the lines go to Crashlytics' log first, so the non-fatal carries them.
pub fn recordErrorWith(api: anytype, name: []const u8, message: []const u8, lines: []const []const u8) void {
    if (api.ready()) for (lines) |line| api.log(line);
    api.recordError(name, message);
}

/// Crashlytics' native context is null until the library's JNI_OnLoad has run, which can be after GabKit's start. The
/// lookup is retried from `updateKeys` (every 5 s) until it works or `max_tries` attempts have failed. `poll` runs on
/// the game thread; `ready` may be read from the crash forward's thread, so readiness is published with release order
/// after `lib` has stored the context and the function pointers.
pub const NativeInit = struct {
    pub const max_tries = 24;

    state: enum { untried, missing, waiting, ready, gave_up } = .untried,
    tries: u8 = 0,
    published: std.atomic.Value(bool) = .init(false),

    pub fn ready(self: *const NativeInit) bool {
        return self.published.load(.acquire);
    }

    /// One attempt. `lib` has `open() bool` (finds the library and its symbols, called once) and `initialize() bool`
    /// (true when the context is there). Returns true on the attempt that makes it ready.
    pub fn poll(self: *NativeInit, lib: anytype) bool {
        switch (self.state) {
            .ready, .missing, .gave_up => return false,
            .untried => {
                if (!lib.open()) {
                    self.state = .missing;
                    return false;
                }
                self.state = .waiting;
            },
            .waiting => {},
        }
        self.tries += 1;
        if (lib.initialize()) {
            self.state = .ready;
            self.published.store(true, .release);
            return true;
        }
        if (self.tries >= max_tries) self.state = .gave_up;
        return false;
    }
};

const testing = std.testing;

test "without the glue there is no channel, every call is a no-op and the crash share sheet is the game's call" {
    if (host_options.firebase) return error.SkipZigTest;
    try testing.expectEqual(@as(?Channel, null), channel);
    try testing.expectEqual(@as(?bool, null), offer_crash_share);
    grantConsent(true);
    setConsent(.{ .analytics_storage = true });
    setCollectionEnabled(true, null);
    setScene("test");
    recordError("test_error", "message");
    updateKeys(1, 0, true);
}

const ApiRecorder = struct {
    is_ready: bool = true,
    calls: [256]u8 = undefined,
    len: usize = 0,

    fn add(self: *ApiRecorder, parts: []const []const u8) void {
        for (parts) |p| {
            @memcpy(self.calls[self.len..][0..p.len], p);
            self.len += p.len;
        }
        self.calls[self.len] = ';';
        self.len += 1;
    }
    fn text(self: *const ApiRecorder) []const u8 {
        return self.calls[0..self.len];
    }
    pub fn ready(self: *ApiRecorder) bool {
        return self.is_ready;
    }
    pub fn setKey(self: *ApiRecorder, key: []const u8, value: []const u8) void {
        self.add(&.{ "key ", key, "=", value });
    }
    pub fn log(self: *ApiRecorder, line: []const u8) void {
        self.add(&.{ "log ", line });
    }
    pub fn recordError(self: *ApiRecorder, name: []const u8, message: []const u8) void {
        self.add(&.{ "error ", name, ": ", message });
    }
    pub fn wait(self: *ApiRecorder, ms: u32) void {
        self.add(&.{if (ms == forward_wait_ms) "wait" else "wait?"});
    }
    pub fn recordFreeze(self: *ApiRecorder, message: []const u8, frames: []const u8) void {
        self.add(&.{ "freeze ", message, " | ", frames });
    }
    pub fn freezeEnded(self: *ApiRecorder, stalled_ms: u64) void {
        var buf: [20]u8 = undefined;
        self.add(&.{ "ended ", std.fmt.bufPrint(&buf, "{d}", .{stalled_ms}) catch unreachable });
    }
};

test "a freeze sends the log ring before the non-fatal; a recovery ends it" {
    const freeze: watchdog.Event = .{ .freeze = .{
        .stall = .{ .stalled_ms = 5000, .frame = 9 },
        .message = "stalled",
        .stack = &.{},
        .frames = "libmain.so+0x10 ab",
        .report = "",
    } };
    var a: ApiRecorder = .{};
    recordFreezeWith(&a, freeze, &.{ "l1", "l2" });
    recordFreezeWith(&a, .{ .recovered = .{ .stalled_ms = 7250, .frame = 9 } }, &.{});
    try testing.expectEqualStrings("log l1;log l2;freeze stalled | libmain.so+0x10 ab;ended 7250;", a.text());
    // Before the native API is ready only the non-fatal goes, through Java.
    var b: ApiRecorder = .{ .is_ready = false };
    recordFreezeWith(&b, freeze, &.{"l1"});
    try testing.expectEqualStrings("freeze stalled | libmain.so+0x10 ab;", b.text());
}

test "a panic forward sets gk_panic and the logs; a callback failure also records a non-fatal" {
    var a: ApiRecorder = .{};
    forwardWith(&a, "panic", "boom", &.{ "one", "two" });
    try testing.expectEqualStrings("key gk_panic=boom;log one;log two;wait;", a.text());
    var b: ApiRecorder = .{};
    forwardWith(&b, "callback", "InvalidAppConfig", &.{"one"});
    try testing.expectEqualStrings("log one;error callback: InvalidAppConfig;wait;", b.text());
    // Before the native API is ready the non-fatal still goes through Java.
    var c: ApiRecorder = .{ .is_ready = false };
    forwardWith(&c, "callback", "x", &.{"one"});
    try testing.expectEqualStrings("error callback: x;wait;", c.text());
    // A panic before the native API is ready hands nothing over, so there is no wait.
    var d: ApiRecorder = .{ .is_ready = false };
    forwardWith(&d, "panic", "boom", &.{"one"});
    try testing.expectEqualStrings("", d.text());
}

test "recordError sends the log ring before the non-fatal" {
    var a: ApiRecorder = .{};
    recordErrorWith(&a, "save_failed", "disk full", &.{ "l1", "l2" });
    try testing.expectEqualStrings("log l1;log l2;error save_failed: disk full;", a.text());
}

test "the native init is retried while the context is null, then given up" {
    const Lib = struct {
        found: bool = true,
        null_for: u8 = 0,
        opens: u8 = 0,
        inits: u8 = 0,
        pub fn open(self: *@This()) bool {
            self.opens += 1;
            return self.found;
        }
        pub fn initialize(self: *@This()) bool {
            self.inits += 1;
            return self.inits > self.null_for;
        }
    };
    var late: Lib = .{ .null_for = 3 };
    var init: NativeInit = .{};
    for (0..3) |_| try testing.expect(!init.poll(&late));
    try testing.expect(init.poll(&late));
    try testing.expect(init.ready());
    try testing.expect(!init.poll(&late));
    try testing.expectEqual(1, late.opens);
    try testing.expectEqual(4, late.inits);

    var never: Lib = .{ .null_for = 255 };
    var bounded: NativeInit = .{};
    for (0..100) |_| _ = bounded.poll(&never);
    try testing.expect(!bounded.ready());
    try testing.expectEqual(NativeInit.max_tries, never.inits);

    var missing: Lib = .{ .found = false };
    var none: NativeInit = .{};
    for (0..5) |_| _ = none.poll(&missing);
    try testing.expectEqual(1, missing.opens);
    try testing.expectEqual(0, missing.inits);
}
