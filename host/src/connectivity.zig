//! Online and metered state of the device's default network, as a hint for games that need a server (docs/host.md
//! "Connectivity"). Android reports changes from a `ConnectivityManager.NetworkCallback` in the GabKit glue
//! (`Glue.connectivity`, host/android/glue/connectivity); the callback thread only queues a record, and the frame thread
//! drains it with `poll`, so a `Tracker` is single threaded and needs no lock. Where the platform says nothing
//! (desktop, iOS, an Android build without the glue) `state()` stays at its constant: online, not metered, not known.
//!
//! This is device state, not game state: read it in `frame` or `draw`, never in `tick`, and never write it into the
//! World, or a replay and a rewind diverge (docs/architecture.md determinism).
//!
//! `online` is what the system believes (a validated internet connection). It is a hint: a request can still fail, and the
//! game must handle that failure itself.

const std = @import("std");
const builtin = @import("builtin");
const wire = @import("glue_wire.zig");
const hostlog = @import("log.zig");

const is_android = builtin.abi.isAndroid();

const log = hostlog.scoped(.gk_connectivity);

/// What the device knows about its default network.
pub const State = struct {
    /// The system's own verdict: a validated internet connection. A request can still fail.
    online: bool = true,
    /// The network bills by volume or is shared with a data limit (mobile data, a metered hotspot). Avoid large downloads.
    metered: bool = false,
    /// The platform has reported a state. False is the desktop constant above, not a measurement.
    known: bool = false,
};

/// A scripted platform for tests and desktop demos: `set` queues one change for the next `poll`.
pub const Fake = struct {
    owed: ?State = null,

    /// Queues a change that the next `poll` returns.
    pub fn set(f: *Fake, online: bool, metered: bool) void {
        f.owed = .{ .online = online, .metered = metered, .known = true };
    }
};

/// Where the state comes from: nothing, a `Fake` for desktop and tests, or the Android glue.
pub const Backend = union(enum) {
    none,
    fake: *Fake,
    android: if (is_android) struct {} else void,
};

/// The backend for this platform: the Android glue on a phone, the given `Fake` on desktop, and none elsewhere.
pub fn nativeBackend(fake: *Fake) Backend {
    if (is_android) return .{ .android = .{} };
    // The fake is for desktop builds only; any other target gets no backend, never a scripted one.
    return switch (builtin.os.tag) {
        .linux, .macos, .windows => .{ .fake = fake },
        else => .none,
    };
}

/// Tracks the network state. Call `start` once, then `poll` each frame for changes.
pub const Tracker = struct {
    backend: Backend,
    current: State = .{},
    record: [64]u8 = undefined,
    dropped_records: u32 = 0,

    /// Makes a tracker. It reports nothing until `start`.
    pub fn init(backend: Backend) Tracker {
        return .{ .backend = backend };
    }

    /// Android: registers the callback. The current state, offline included, is the first non-null `poll` result. Call it once, from the frame
    /// thread. A build without `Glue.connectivity` logs once and keeps the constant state.
    pub fn start(self: *Tracker) void {
        switch (self.backend) {
            .android => if (comptime is_android) {
                const jni = @import("jni.zig");
                jni.callVoid(@import("glue_methods.zig").connectivity.start, .{}) catch |e| self.unavailable(e);
            },
            .none, .fake => {},
        }
    }

    /// Android: unregisters the callback; `state()` keeps its last value.
    pub fn stop(self: *Tracker) void {
        switch (self.backend) {
            .android => if (comptime is_android) {
                const jni = @import("jni.zig");
                jni.callVoid(@import("glue_methods.zig").connectivity.stop, .{}) catch |e| self.unavailable(e);
            },
            .none, .fake => {},
        }
    }

    /// The last state `poll` returned (the constant before the first).
    pub fn state(self: *const Tracker) State {
        return self.current;
    }

    /// The next change, or null. Call it each frame until it returns null.
    pub fn poll(self: *Tracker) ?State {
        switch (self.backend) {
            .none => return null,
            .fake => |f| {
                const next = f.owed orelse return null;
                f.owed = null;
                return self.apply(next);
            },
            .android => if (comptime is_android) {
                const jni = @import("jni.zig");
                const rec = jni.callBytes(@import("glue_methods.zig").connectivity.poll, .{}, &self.record) catch |e| {
                    self.unavailable(e);
                    return null;
                } orelse return null;
                const event = wire.parseConnectivity(rec) orelse {
                    self.dropped_records += 1;
                    log.warn("connectivity record dropped: unreadable", .{});
                    return null;
                };
                return self.apply(.{ .online = event.online, .metered = event.metered, .known = true });
            },
        }
        return null;
    }

    fn apply(self: *Tracker, next: State) State {
        self.current = next;
        return next;
    }

    /// A missing glue class stays missing, so the backend is dropped rather than asked again every frame.
    fn unavailable(self: *Tracker, e: anyerror) void {
        switch (e) {
            error.ClassNotFound, error.MethodNotFound => {
                log.warn("connectivity glue not in the app (set Glue.connectivity): {s}", .{hostlog.errorText(e)});
                self.backend = .none;
            },
            else => {
                self.dropped_records += 1;
                log.warn("connectivity call failed: {s}", .{hostlog.errorText(e)});
            },
        }
    }
};

/// Deprecated: use `Tracker`; removed in 0.3.0.
pub const Connectivity = Tracker;

test "desktop constant until the platform reports" {
    var fake: Fake = .{};
    var c = Tracker.init(nativeBackend(&fake));
    c.start();
    try std.testing.expectEqual(State{ .online = true, .metered = false, .known = false }, c.state());
    try std.testing.expect(c.poll() == null);
}

test "the deprecated Connectivity name is the same type" {
    try std.testing.expect(Connectivity == Tracker);
}

test "a change is delivered once and then read as the state" {
    var fake: Fake = .{};
    var c = Tracker.init(.{ .fake = &fake });
    fake.set(false, false);
    const lost = c.poll().?;
    try std.testing.expect(!lost.online and lost.known);
    try std.testing.expect(c.poll() == null);
    try std.testing.expect(!c.state().online);
    fake.set(true, true);
    _ = c.poll();
    try std.testing.expect(c.state().online and c.state().metered);
}
