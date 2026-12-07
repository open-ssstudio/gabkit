//! How the app's main process ended since the last launch (docs/analytics.md "Vendor kills and ANRs"). On Android 11 and newer the system keeps an
//! `ApplicationExitInfo` for each process that ended, and the app can read it on the next launch. `start` reads the newest main-process exit
//! the system recorded after the one it reported last time (kept in a small file), logs it and keeps it for `last` and `gk-ctl get exit`. It needs no Firebase, no glue and no permission. A build with the
//! Firebase glue also forwards the exits to Crashlytics (`GkExit`, docs/host.md "Firebase"); this is the same fact without it.
//!
//! Only the reason, status, importance, time and the system's one-line description are kept. The trace of an ANR is never read.
const std = @import("std");
const sdl = @import("sdl");
const hostlog = @import("log.zig");
const android = @import("exit_info_android.zig");

/// `ApplicationExitInfo.REASON_*`.
pub const Reason = enum(i32) {
    unknown,
    exit_self,
    signaled,
    low_memory,
    crash,
    crash_native,
    anr,
    initialization_failure,
    permission_change,
    excessive_resource_usage,
    user_requested,
    user_stopped,
    dependency_died,
    other,
    freezer,
    package_state_change,
    package_updated,
    _,
};

/// One process exit, as the system recorded it. `description` is cut and cleaned, read it with `descriptionText`.
pub const Exit = struct {
    /// `ApplicationExitInfo.getReason()`; `reasonName` names it.
    reason: i32,
    /// `ApplicationExitInfo.getStatus()`: the exit code for `exit_self`, the signal number for `signaled`.
    status: i32,
    /// `RunningAppProcessInfo.IMPORTANCE_*` when the process ended: 100 was in the foreground, 400 in the background.
    importance: i32,
    /// Wall clock, milliseconds since 1970.
    timestamp_ms: i64,
    description: [description_max]u8 = undefined,
    description_len: u8 = 0,

    /// The longest description kept, in bytes.
    pub const description_max = 160;

    /// The system's description, cut to `description_max` and cleaned to printable ASCII (anything else becomes `?`), so it is safe in a log line and in JSON.
    pub fn setDescription(e: *Exit, text: []const u8) void {
        const n = @min(text.len, description_max);
        for (text[0..n], e.description[0..n]) |c, *d| d.* = if (c >= 0x20 and c < 0x7f) c else '?';
        e.description_len = @intCast(n);
    }

    /// The description the system gave, as printable ASCII.
    pub fn descriptionText(e: *const Exit) []const u8 {
        return e.description[0..e.description_len];
    }
};

/// The reason as a lowercase name (`anr`, `signaled`, `user_requested`), or `reason_N` for a code this list lacks.
pub fn reasonName(reason: i32, buf: *[24]u8) []const u8 {
    const named = std.enums.fromInt(Reason, reason) orelse return std.fmt.bufPrint(buf, "reason_{d}", .{reason}) catch "reason";
    return switch (named) {
        _ => std.fmt.bufPrint(buf, "reason_{d}", .{reason}) catch "reason",
        else => |r| @tagName(r),
    };
}

var newest: ?Exit = null;
var started = false;

/// The log line of an exit, in `buf` (cut when it does not fit).
fn describe(e: *const Exit, buf: []u8) []const u8 {
    var name: [24]u8 = undefined;
    return std.fmt.bufPrint(buf, "GabKit last exit: {s} status={d} importance={d} at={d} description={s}", .{ reasonName(e.reason, &name), e.status, e.importance, e.timestamp_ms, e.descriptionText() }) catch buf;
}

/// Reads the newest exit since the last launch once and logs it, and logs how long the read took. Main thread, after SDL is up (it needs the
/// activity). `Config.exit_info` false never calls it. Does nothing where there is nothing to read.
pub fn start() void {
    if (started) return;
    started = true;
    const t0 = sdl.SDL_GetPerformanceCounter();
    newest = android.newest();
    if (!android.supported) return;
    const us = (sdl.SDL_GetPerformanceCounter() - t0) * std.time.us_per_s / sdl.SDL_GetPerformanceFrequency();
    if (newest) |*e| {
        var buf: [320]u8 = undefined;
        const line = describe(e, &buf);
        hostlog.line(.info, "%.*s", .{ @as(c_int, @intCast(line.len)), line.ptr });
    }
    hostlog.line(.info, "GabKit exit info read: %llu us", .{us});
}

/// The exit `start` found: how the main process ended since the last launch. Null when there is none (a first run, a clean relaunch), on desktop,
/// before Android 11, or before `start`.
pub fn last() ?Exit {
    return newest;
}

/// Writes `last()` for `gk-ctl get exit`.
pub fn query(_: ?*anyopaque, w: *std.Io.Writer) !void {
    try writeJson(w, newest, android.supported);
}

fn writeJson(w: *std.Io.Writer, exit: ?Exit, supported: bool) !void {
    try w.print("{{\"supported\":{}", .{supported});
    if (exit) |*e| {
        var buf: [24]u8 = undefined;
        try w.print(",\"reason\":\"{s}\",\"reason_code\":{d},\"status\":{d},\"importance\":{d},\"timestamp_ms\":{d},\"description\":", .{ reasonName(e.reason, &buf), e.reason, e.status, e.importance, e.timestamp_ms });
        try std.json.Stringify.encodeJsonString(e.descriptionText(), .{}, w);
    } else try w.writeAll(",\"reason\":null");
    try w.writeByte('}');
}

test "exit.test: reasons have names, descriptions are cleaned and cut" {
    var buf: [24]u8 = undefined;
    try std.testing.expectEqualStrings("anr", reasonName(6, &buf));
    try std.testing.expectEqualStrings("user_requested", reasonName(10, &buf));
    try std.testing.expectEqualStrings("reason_99", reasonName(99, &buf));
    var e: Exit = .{ .reason = 6, .status = 0, .importance = 100, .timestamp_ms = 1 };
    e.setDescription("a\x01b \xc3\xa9");
    try std.testing.expectEqualStrings("a?b ??", e.descriptionText());
    e.setDescription(&@as([400]u8, @splat('x')));
    try std.testing.expectEqual(@as(usize, Exit.description_max), e.descriptionText().len);
}

test "exit.test: the log line names a code the enum lacks and keeps the description whole" {
    var e: Exit = .{ .reason = 99, .status = 3, .importance = 400, .timestamp_ms = 7 };
    e.setDescription("stop it");
    var buf: [320]u8 = undefined;
    try std.testing.expectEqualStrings("GabKit last exit: reason_99 status=3 importance=400 at=7 description=stop it", describe(&e, &buf));
    e.reason = -5;
    try std.testing.expect(std.mem.startsWith(u8, describe(&e, &buf), "GabKit last exit: reason_-5 status=3"));
}

test "exit.test: the query writes valid JSON with and without an exit" {
    var out: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&out);
    try writeJson(&w, null, false);
    try std.testing.expectEqualStrings("{\"supported\":false,\"reason\":null}", w.buffered());
    var e: Exit = .{ .reason = 6, .status = 0, .importance = 100, .timestamp_ms = 1234 };
    e.setDescription("user \"quote\"");
    w = .fixed(&out);
    try writeJson(&w, e, true);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, w.buffered(), .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("anr", parsed.value.object.get("reason").?.string);
    try std.testing.expectEqualStrings("user \"quote\"", parsed.value.object.get("description").?.string);
}
