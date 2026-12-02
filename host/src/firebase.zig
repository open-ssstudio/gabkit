//! Firebase Analytics and Crashlytics on Android (docs/host.md "Firebase"). Present when the app is built with the
//! firebase glue (`Glue.firebase`, which sets `host_options.firebase`); everywhere else every call is a no-op and
//! nothing here is compiled. Game thread only, except the crash forward.
//!
//! Analytics records reach Java through `host.analytics` (one `send` per frame). Crashlytics keys, logs and the
//! panic forward go through Crashlytics' native API (`external_api_*` in libcrashlytics.so), so they cost no JNI call.
const std = @import("std");
const builtin = @import("builtin");
const host_options = @import("host_options");
const gk = @import("gk_analytics");
const analytics = @import("analytics.zig");
const crash = @import("crash.zig");
const android = if (enabled) @import("firebase_android.zig") else struct {};

pub const enabled = builtin.abi.isAndroid() and host_options.firebase;

pub const Channel = enum { dev, beta, release };
/// The build's channel (`Glue.firebase.channel`), sent as the `gk_channel` user property; null without the glue.
pub const channel: ?Channel = if (host_options.firebase) std.meta.stringToEnum(Channel, host_options.firebase_channel).? else null;

pub const Consent = gk.Consent;

/// Whether a game offers the share sheet for `host.crash` reports (owner decision: dev and beta builds only). False on
/// the release channel; without the glue there is no channel and the game decides. The report is written either way.
pub const offer_crash_share: bool = channel != .release;

/// Called once by the host after `crash.init` (app.zig): the automatic keys and the panic forward.
pub fn start(app_version: []const u8) void {
    if (!enabled) return;
    android.start(app_version);
    crash.forward = android.forwardCrash;
}

/// Hands one analytics batch to the Java glue (the `firebase` sink of `host.analytics`).
pub fn send(batch: []const u8) void {
    if (!enabled) return;
    android.send(batch);
}

/// Consent mode: null leaves a type unchanged, as Firebase's `setConsent` does. Queued analytics records are flushed
/// first, so they keep their order around the change.
pub fn setConsent(c: Consent) void {
    if (!enabled) return;
    var q: gk.Queue(64) = .{};
    q.consent(c);
    control(q.bytes());
}

/// Turns Analytics and Crashlytics collection on or off. Both persist across launches.
pub fn setCollectionEnabled(analytics_on: bool, crashlytics_on: bool) void {
    if (!enabled) return;
    var q: gk.Queue(64) = .{};
    q.collection(analytics_on, crashlytics_on);
    control(q.bytes());
}

fn control(record: []const u8) void {
    analytics.pumpActive();
    android.send(record);
}

/// A Crashlytics custom key (64 keys of up to 1 KB; GabKit uses 7, all named `gk_*`).
pub fn setKey(comptime key: []const u8, value: []const u8) void {
    comptime std.debug.assert(key.len != 0 and key.len < 128);
    if (!enabled) return;
    android.setKey(key, value);
}

/// The `gk_scene` key: a short name of where the player is.
pub fn setScene(name: []const u8) void {
    setKey("gk_scene", name);
}

/// The Crashlytics user id: the opaque account id, never an email or a name.
pub fn setUserId(id: []const u8) void {
    if (!enabled) return;
    android.setUserId(id);
}

/// A non-fatal error (`GkError: name: message`) with the current log ring. At most one per name a minute: Crashlytics
/// keeps only the 8 most recent non-fatals of a session.
pub fn recordError(comptime name: []const u8, message: []const u8) void {
    if (!enabled) return;
    const Slot = struct {
        var last_ms: ?u64 = null;
    };
    const now = android.nowMs();
    if (Slot.last_ms) |last| if (now -% last < std.time.ms_per_min) return;
    Slot.last_ms = now;
    android.recordError(name, message);
}

/// The `gk_tick` key, at most once every 5 s; `force` (the `background` event) ignores the interval.
pub fn updateKeys(ticks: u64, now_ms: u64, force: bool) void {
    if (!enabled) return;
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

test "without the glue there is no channel, every call is a no-op and the crash share sheet is the game's call" {
    if (host_options.firebase) return error.SkipZigTest;
    try std.testing.expectEqual(@as(?Channel, null), channel);
    try std.testing.expect(offer_crash_share);
    setConsent(.{ .analytics_storage = true });
    setCollectionEnabled(true, true);
    setScene("test");
    recordError("test_error", "message");
    updateKeys(1, 0, true);
}
