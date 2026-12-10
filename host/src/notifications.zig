//! Local notifications: the game asks the player's permission when it chooses, schedules a notification for a later time, and
//! learns which notification opened the app (docs/host.md "Local notifications"). There is no server push.
//!
//! Android schedules with an inexact `AlarmManager` alarm (`Glue.notifications`, host/android/glue/notifications), so the
//! notification arrives within minutes of its time, also in Doze, and needs no permission beyond `POST_NOTIFICATIONS`. iOS
//! uses `UNUserNotificationCenter` (`ios_bridge.m`). A scheduled notification survives the app being closed. Where the platform
//! has no backend (desktop, an Android build without the glue) the calls do nothing, and `Fake` records them for tests.
//!
//! Everything here is state of the device and the player, not of the game: read it in `frame` or `draw`, never in `tick`, and
//! never write it into the World, or a replay and a rewind diverge (docs/architecture.md determinism).

const std = @import("std");
const builtin = @import("builtin");
const wire = @import("glue_wire.zig");
const hostlog = @import("log.zig");

const is_android = builtin.abi.isAndroid();
const is_ios = builtin.os.tag == .ios;

const log = hostlog.scoped(.gk_notifications);

/// Longest title, body and channel id in bytes. A longer one is `error.InvalidRequest`. So is text that is not UTF-8 or holds a
/// control character other than a newline (U+001F separates the fields of the glue's records).
pub const max_title = 128;
/// The longest body, in bytes.
pub const max_body = 1024;
/// The longest channel id, in bytes.
pub const max_channel = 64;

/// Whether the player lets the game show notifications.
pub const Permission = enum {
    /// The game has not asked yet, or the platform has not answered yet.
    unknown,
    granted,
    /// The player said no, or turned notifications off in the system settings. iOS shows its dialog once and Android 13 or later
    /// at most twice; after that the game can only point the player to the settings.
    denied,
};

/// How loudly an Android channel interrupts the player. iOS has no channels and ignores it.
pub const Importance = enum(u8) { low, default, high };

/// When a notification is shown.
pub const When = union(enum) {
    /// Seconds since 1970 (UTC). A time in the past shows at once.
    at_unix: i64,
    /// Seconds from now.
    after_seconds: u32,
};

/// One notification to schedule.
pub const Request = struct {
    /// The game's own number. Scheduling an id that is pending replaces it; `cancel` takes the same id.
    id: u32,
    /// The headline. It cannot be empty.
    title: []const u8,
    /// The text under the headline. It can be empty.
    body: []const u8,
    /// When to show it.
    when: When,
    /// An Android channel id, as given to `defineChannel`. Empty is the channel "Notifications". iOS ignores it.
    channel: []const u8 = "",
};

/// A change the platform reported.
pub const Event = union(enum) {
    /// The player answered the permission question, or the platform reported the current answer.
    permission: Permission,
    /// The player tapped the notification with this id.
    tapped: u32,
};

/// What the calls can refuse.
pub const Error = error{
    /// The title is empty, or a string is too long, not UTF-8 or holds a control character other than a newline.
    InvalidRequest,
    /// No backend here, or the app was built without `Glue.notifications`.
    Unavailable,
};

/// A scripted platform for tests and desktop demos. It records each call and answers the permission request when told.
pub const Fake = struct {
    /// What `requestPermission` is answered with, at the next `poll`.
    answer: Permission = .granted,
    owed: ?Event = null,
    calls: [max_calls]Call = undefined,
    count: usize = 0,
    /// Calls past `max_calls` that were not recorded.
    dropped: usize = 0,

    /// The most calls a `Fake` records.
    pub const max_calls = 32;

    /// A string of a recorded call, cut at 128 bytes.
    pub const Text = struct {
        buf: [128]u8 = undefined,
        len: u8 = 0,

        fn of(s: []const u8) Text {
            var t: Text = .{};
            t.len = @intCast(@min(s.len, t.buf.len));
            @memcpy(t.buf[0..t.len], s[0..t.len]);
            return t;
        }

        /// The recorded text.
        pub fn slice(t: *const Text) []const u8 {
            return t.buf[0..t.len];
        }
    };

    /// One call a `Fake` recorded, with its arguments.
    pub const Call = union(enum) {
        request_permission,
        define_channel: struct { id: Text, name: Text, importance: Importance },
        schedule: struct { id: u32, title: Text, body: Text, channel: Text, when: When },
        cancel: u32,
        cancel_all,
    };

    /// Queues a tap for the next `poll`, as if the player opened the app from notification `id`.
    pub fn tap(f: *Fake, id: u32) void {
        f.owed = .{ .tapped = id };
    }

    /// The calls recorded so far, oldest first.
    pub fn recorded(f: *const Fake) []const Call {
        return f.calls[0..f.count];
    }

    fn record(f: *Fake, call: Call) void {
        if (f.count == max_calls) {
            f.dropped += 1;
            return;
        }
        f.calls[f.count] = call;
        f.count += 1;
    }
};

/// Where notifications go: nothing, a `Fake` for desktop and tests, the Android glue or the iOS bridge.
pub const Backend = union(enum) {
    none,
    /// A `Fake` that records the calls (desktop and tests).
    fake: *Fake,
    /// The Android glue (`Glue.notifications`).
    android: if (is_android) struct {} else void,
    /// The iOS bridge. It has not been checked on a device yet.
    ios: if (is_ios) struct {} else void,
};

/// The backend for this platform: the Android glue on a phone, the iOS bridge on an iPhone, the given `Fake` on desktop, and none
/// elsewhere.
pub fn nativeBackend(fake: *Fake) Backend {
    if (is_android) return .{ .android = .{} };
    if (is_ios) return .{ .ios = .{} };
    // The fake is for desktop builds only; any other target gets no backend, never a scripted one.
    return switch (builtin.os.tag) {
        .linux, .macos, .windows => .{ .fake = fake },
        else => .none,
    };
}

// An Android permission dialog answers on the Java UI thread. The callback only leaves a mark; the frame thread reads it in `poll`.
var android_answered: std.atomic.Value(bool) = .init(false);

/// The game's side of the notifications. Call `start` once, `poll` each frame, and the rest when the game decides.
pub const Notifications = struct {
    backend: Backend,
    current: Permission = .unknown,
    launched: ?u32 = null,
    record: [32]u8 = undefined,
    dropped_records: u32 = 0,

    /// Makes the notifications. They report nothing until `start`.
    pub fn init(backend: Backend) Notifications {
        return .{ .backend = backend };
    }

    /// Call it once, before `poll`. Android: resets the glue's state (a cached process can start the game again, and without this the
    /// permission would read `unknown`) and sets every stored notification again, which also covers a force stop. iOS: reads the
    /// permission and watches for the app coming back from the settings; the notification delegate itself is set at launch.
    pub fn start(self: *Notifications) void {
        switch (self.backend) {
            .android => if (comptime is_android) {
                const jni = @import("jni.zig");
                jni.callVoid(@import("glue_methods.zig").notifications.reset, .{}) catch |e| self.unavailable(e);
            },
            .ios => if (comptime is_ios) gk_ios_notif_start(),
            .none, .fake => {},
        }
    }

    /// The last permission `poll` reported (`unknown` before the first).
    pub fn permission(self: *const Notifications) Permission {
        return self.current;
    }

    /// The id of the notification the player last tapped to open or return to the app, or null. A cold start from a notification is
    /// reported here once `poll` has run; the game reads it after the first frames. Later taps also come through `poll`.
    pub fn launchedFrom(self: *const Notifications) ?u32 {
        return self.launched;
    }

    /// Shows the system permission dialog when the platform can (Android 13 or later, iOS), and reports the answer as a
    /// `permission` event. Ask when the player has a reason to say yes, never at launch. Where the permission is already decided
    /// nothing is shown. Several calls while the dialog is up count as one.
    pub fn requestPermission(self: *Notifications) void {
        switch (self.backend) {
            .none => {},
            .fake => |f| {
                f.record(.request_permission);
                f.owed = .{ .permission = f.answer };
            },
            .android => if (comptime is_android) {
                const jni = @import("jni.zig");
                const methods = @import("glue_methods.zig").notifications;
                const needed = jni.callBool(methods.request_needed, .{}) catch |e| return self.unavailable(e);
                if (needed) {
                    const sdl = @import("sdl");
                    if (!sdl.SDL_RequestAndroidPermission("android.permission.POST_NOTIFICATIONS", androidAnswer, null)) log.warn("permission request refused by SDL", .{});
                }
            },
            .ios => if (comptime is_ios) gk_ios_notif_request(),
        }
    }

    /// Declares an Android channel: the name the player sees in the system settings and how loudly it interrupts. Call it before
    /// `schedule` uses the channel; calling it again renames the channel (its importance can only go down, and not after the player changed it). iOS has no channels:
    /// the call does nothing.
    pub fn defineChannel(self: *Notifications, id: []const u8, name: []const u8, importance: Importance) Error!void {
        if (id.len == 0 or id.len > max_channel or name.len == 0 or name.len > max_title or !validText(id) or !validText(name)) return error.InvalidRequest;
        switch (self.backend) {
            .none => return error.Unavailable,
            .fake => |f| f.record(.{ .define_channel = .{ .id = .of(id), .name = .of(name), .importance = importance } }),
            .android => if (comptime is_android) {
                const jni = @import("jni.zig");
                jni.callVoid(@import("glue_methods.zig").notifications.define_channel, .{ id, name, @as(i32, @intFromEnum(importance)) }) catch |e| return self.failed(e);
            },
            .ios => {},
        }
    }

    /// Schedules a notification, replacing a pending one with the same id. It is delivered when the app is closed. It works before
    /// the player has answered the permission. On Android a notification that comes due while notifications are off is kept and
    /// shown when they are on and the game runs, unless it is then more than a day late; iOS drops it. Android delivers within
    /// minutes of the time, not on the second.
    pub fn schedule(self: *Notifications, request: Request) Error!void {
        if (request.title.len == 0 or request.title.len > max_title or request.body.len > max_body or request.channel.len > max_channel) return error.InvalidRequest;
        if (!validText(request.title) or !validText(request.body) or !validText(request.channel)) return error.InvalidRequest;
        switch (self.backend) {
            .none => return error.Unavailable,
            .fake => |f| f.record(.{ .schedule = .{
                .id = request.id,
                .title = .of(request.title),
                .body = .of(request.body),
                .channel = .of(request.channel),
                .when = request.when,
            } }),
            .android => if (comptime is_android) {
                const jni = @import("jni.zig");
                const ms = @as(i64, delaySeconds(request.when, unixNow())) * 1000;
                const queued = jni.callBool(@import("glue_methods.zig").notifications.schedule, .{ @as(i32, @bitCast(request.id)), ms, request.title, request.body, request.channel }) catch |e| return self.failed(e);
                if (!queued) return error.Unavailable;
            },
            .ios => if (comptime is_ios) {
                if (gk_ios_notif_schedule(request.id, @floatFromInt(delaySeconds(request.when, unixNow())), request.title.ptr, request.title.len, request.body.ptr, request.body.len) == 0) return error.Unavailable;
            },
        }
    }

    /// Cancels a pending notification and removes it from the notification shade when it was already shown.
    pub fn cancel(self: *Notifications, id: u32) void {
        switch (self.backend) {
            .none => {},
            .fake => |f| f.record(.{ .cancel = id }),
            .android => if (comptime is_android) {
                const jni = @import("jni.zig");
                jni.callVoid(@import("glue_methods.zig").notifications.cancel, .{@as(i32, @bitCast(id))}) catch |e| return self.unavailable(e);
            },
            .ios => if (comptime is_ios) gk_ios_notif_cancel(id),
        }
    }

    /// Cancels every pending notification of the app and clears its notifications from the shade.
    pub fn cancelAll(self: *Notifications) void {
        switch (self.backend) {
            .none => {},
            .fake => |f| f.record(.cancel_all),
            .android => if (comptime is_android) {
                const jni = @import("jni.zig");
                jni.callVoid(@import("glue_methods.zig").notifications.cancel_all, .{}) catch |e| return self.unavailable(e);
            },
            .ios => if (comptime is_ios) gk_ios_notif_cancel_all(),
        }
    }

    /// The next change, or null. Call it each frame until it returns null. It allocates nothing.
    pub fn poll(self: *Notifications) ?Event {
        switch (self.backend) {
            .none => return null,
            .fake => |f| {
                const next = f.owed orelse return null;
                f.owed = null;
                return self.apply(next);
            },
            .android => if (comptime is_android) {
                const jni = @import("jni.zig");
                const methods = @import("glue_methods.zig").notifications;
                // The dialog was answered: Java now knows the player was asked, so a refusal reads as denied.
                if (android_answered.swap(false, .acquire)) jni.callVoid(methods.asked, .{}) catch |e| self.unavailable(e);
                while (true) {
                    const rec = jni.callBytes(methods.poll, .{}, &self.record) catch |e| {
                        self.unavailable(e);
                        return null;
                    } orelse return null;
                    const event = wire.parseNotification(rec) orelse {
                        self.dropped_records += 1;
                        log.warn("notification record dropped: unreadable", .{});
                        continue;
                    };
                    if (self.apply(switch (event) {
                        .permission => |p| .{ .permission = fromCode(p) },
                        .tapped => |id| .{ .tapped = id },
                    })) |changed| return changed;
                }
            },
            .ios => if (comptime is_ios) {
                var id: u32 = undefined;
                if (gk_ios_notif_take_tap(&id) != 0) return self.apply(.{ .tapped = id });
                return self.apply(.{ .permission = fromCode(gk_ios_notif_permission()) });
            },
        }
        return null;
    }

    /// Records the event and returns it, or null for a permission that did not change.
    fn apply(self: *Notifications, event: Event) ?Event {
        switch (event) {
            .permission => |p| {
                if (p == self.current) return null;
                self.current = p;
            },
            .tapped => |id| self.launched = id,
        }
        return event;
    }

    /// A call that failed: a missing glue class stays missing, so the backend is dropped rather than asked again every frame.
    fn failed(self: *Notifications, e: anyerror) Error {
        self.unavailable(e);
        return error.Unavailable;
    }

    fn unavailable(self: *Notifications, e: anyerror) void {
        switch (e) {
            error.ClassNotFound, error.MethodNotFound => {
                log.warn("notifications glue not in the app (set Glue.notifications): {s}", .{hostlog.errorText(e)});
                self.backend = .none;
            },
            else => {
                self.dropped_records += 1;
                log.warn("notifications call failed: {s}", .{hostlog.errorText(e)});
            },
        }
    }
};

fn validText(s: []const u8) bool {
    for (s) |c| if (c < 0x20 and c != '\n') return false;
    return std.unicode.utf8ValidateSlice(s);
}

fn fromCode(code: anytype) Permission {
    return switch (code) {
        1 => .granted,
        2 => .denied,
        else => .unknown,
    };
}

/// Seconds from `now_unix` until `when`; never negative.
fn delaySeconds(when: When, now_unix: i64) u32 {
    return switch (when) {
        .after_seconds => |s| s,
        .at_unix => |at| @intCast(std.math.clamp(at -| now_unix, 0, std.math.maxInt(u32))),
    };
}

/// The device clock in Unix seconds, for turning `at_unix` into a delay. Never used by a game's own logic.
fn unixNow() i64 {
    const sdl = @import("sdl");
    var ns: sdl.SDL_Time = 0;
    if (!sdl.SDL_GetCurrentTime(&ns)) return 0;
    return @divFloor(ns, std.time.ns_per_s);
}

fn androidAnswer(_: ?*anyopaque, _: [*c]const u8, _: bool) callconv(.c) void {
    android_answered.store(true, .release);
}

// The game opts in to the iOS notification delegate by using this file: the bridge reads this symbol at launch, before any Zig runs,
// and takes over the notification center's delegate only when it is 1 (host/src/ios_bridge.m). A game that never touches
// `host.notifications` does not analyze the file, so the bridge's weak default of 0 stays and its delegate (or an SDK's) is left alone.
comptime {
    if (is_ios) @export(&opt_in, .{ .name = "gk_ios_notifications_enabled" });
}
const opt_in: c_int = 1;

extern fn gk_ios_notif_start() void;
extern fn gk_ios_notif_request() void;
extern fn gk_ios_notif_permission() c_int;
extern fn gk_ios_notif_schedule(id: u32, delay_seconds: f64, title: [*]const u8, title_len: usize, body: [*]const u8, body_len: usize) c_int;
extern fn gk_ios_notif_cancel(id: u32) void;
extern fn gk_ios_notif_cancel_all() void;
extern fn gk_ios_notif_take_tap(id: *u32) c_int;

test "no backend refuses to schedule and reports nothing" {
    var n = Notifications.init(.none);
    try std.testing.expectError(error.Unavailable, n.schedule(.{ .id = 1, .title = "T", .body = "B", .when = .{ .after_seconds = 5 } }));
    try std.testing.expect(n.poll() == null);
    try std.testing.expectEqual(Permission.unknown, n.permission());
    try std.testing.expect(n.launchedFrom() == null);
}

test "the fake records calls and answers the permission request at the next poll" {
    var fake: Fake = .{};
    var n = Notifications.init(.{ .fake = &fake });
    n.start();
    try std.testing.expect(n.poll() == null);
    n.requestPermission();
    // The answer is asynchronous: the state changes at the poll, once.
    try std.testing.expectEqual(Permission.unknown, n.permission());
    try std.testing.expectEqual(Permission.granted, n.poll().?.permission);
    try std.testing.expect(n.poll() == null);
    try std.testing.expectEqual(Permission.granted, n.permission());

    try n.defineChannel("daily", "Daily reward", .high);
    try n.schedule(.{ .id = 7, .title = "Chest ready", .body = "Open it", .when = .{ .after_seconds = 30 }, .channel = "daily" });
    try n.schedule(.{ .id = 8, .title = "Come back", .body = "", .when = .{ .at_unix = 1_800_000_000 } });
    n.cancel(7);
    n.cancelAll();
    const calls = fake.recorded();
    try std.testing.expectEqual(@as(usize, 6), calls.len);
    try std.testing.expectEqual(Importance.high, calls[1].define_channel.importance);
    try std.testing.expectEqualStrings("Chest ready", calls[2].schedule.title.slice());
    try std.testing.expectEqualStrings("daily", calls[2].schedule.channel.slice());
    try std.testing.expectEqual(@as(u32, 30), calls[2].schedule.when.after_seconds);
    try std.testing.expectEqual(@as(i64, 1_800_000_000), calls[3].schedule.when.at_unix);
    try std.testing.expectEqual(@as(u32, 7), calls[4].cancel);
    try std.testing.expect(calls[5] == .cancel_all);
}

test "a denied answer is reported once and a tap is the launch id" {
    var fake: Fake = .{ .answer = .denied };
    var n = Notifications.init(.{ .fake = &fake });
    n.requestPermission();
    try std.testing.expectEqual(Permission.denied, n.poll().?.permission);
    n.requestPermission();
    try std.testing.expect(n.poll() == null);
    try std.testing.expect(n.launchedFrom() == null);
    fake.tap(42);
    try std.testing.expectEqual(@as(u32, 42), n.poll().?.tapped);
    try std.testing.expectEqual(@as(?u32, 42), n.launchedFrom());
}

test "a bad request is refused before any backend sees it" {
    var fake: Fake = .{};
    var n = Notifications.init(.{ .fake = &fake });
    const when: When = .{ .after_seconds = 1 };
    try std.testing.expectError(error.InvalidRequest, n.schedule(.{ .id = 1, .title = "", .body = "b", .when = when }));
    try std.testing.expectError(error.InvalidRequest, n.schedule(.{ .id = 1, .title = "t", .body = "\xff", .when = when }));
    try std.testing.expectError(error.InvalidRequest, n.schedule(.{ .id = 1, .title = "t", .body = &@as([max_body + 1]u8, @splat('b')), .when = when }));
    try std.testing.expectError(error.InvalidRequest, n.defineChannel("", "Name", .low));
    // U+001F separates the fields of the glue's records, so no field may hold it; a newline is fine.
    try std.testing.expectError(error.InvalidRequest, n.schedule(.{ .id = 1, .title = "a\x1fb", .body = "b", .when = when }));
    try std.testing.expectError(error.InvalidRequest, n.schedule(.{ .id = 1, .title = "t", .body = "b\x1f", .when = when }));
    try std.testing.expectError(error.InvalidRequest, n.schedule(.{ .id = 1, .title = "t", .body = "b", .when = when, .channel = "c\x00" }));
    try n.schedule(.{ .id = 1, .title = "t", .body = "two\nlines", .when = when });
    try std.testing.expectEqual(@as(usize, 1), fake.count);
}

test "the fake keeps the first calls and counts the rest" {
    var fake: Fake = .{};
    var n = Notifications.init(.{ .fake = &fake });
    for (0..Fake.max_calls + 3) |i| n.cancel(@intCast(i));
    try std.testing.expectEqual(@as(usize, Fake.max_calls), fake.recorded().len);
    try std.testing.expectEqual(@as(usize, 3), fake.dropped);
}

test "a time in the past shows at once and a delay is kept" {
    try std.testing.expectEqual(@as(u32, 0), delaySeconds(.{ .at_unix = 100 }, 200));
    try std.testing.expectEqual(@as(u32, 50), delaySeconds(.{ .at_unix = 250 }, 200));
    try std.testing.expectEqual(@as(u32, 9), delaySeconds(.{ .after_seconds = 9 }, 200));
    try std.testing.expectEqual(@as(u32, std.math.maxInt(u32)), delaySeconds(.{ .at_unix = std.math.maxInt(i64) }, 0));
}

test "permission codes" {
    try std.testing.expectEqual(Permission.unknown, fromCode(@as(u8, 0)));
    try std.testing.expectEqual(Permission.granted, fromCode(@as(c_int, 1)));
    try std.testing.expectEqual(Permission.denied, fromCode(@as(u8, 2)));
}
