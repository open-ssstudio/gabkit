//! How the previous run of this app ended (docs/analytics.md "Vendor kills and ANRs"). On Android 11 and newer the system keeps an
//! `ApplicationExitInfo` for each process that ended, and the app can read it on the next launch. `start` reads the newest one,
//! logs it and keeps it for `last` and `gk-ctl get exit`. It needs no Firebase, no glue and no permission. A build with the
//! Firebase glue also forwards the exits to Crashlytics (`GkExit`, docs/host.md "Firebase"); this is the same fact without it.
//!
//! Only the reason, status, importance, time and the system's one-line description are kept. The trace of an ANR is never read.
const std = @import("std");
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

pub const Exit = struct {
    /// `ApplicationExitInfo.getReason()`; `reasonName` names it.
    reason: i32,
    status: i32,
    /// `RunningAppProcessInfo.IMPORTANCE_*` when the process ended: 100 was in the foreground, 400 in the background.
    importance: i32,
    /// Wall clock, milliseconds since 1970.
    timestamp_ms: i64,
    description: [description_max]u8 = undefined,
    description_len: u8 = 0,

    pub const description_max = 160;

    /// The system's description, cut to `description_max` and cleaned to printable ASCII (anything else becomes `?`), so it is safe in a log line and in JSON.
    pub fn setDescription(e: *Exit, text: []const u8) void {
        const n = @min(text.len, description_max);
        for (text[0..n], e.description[0..n]) |c, *d| d.* = if (c >= 0x20 and c < 0x7f) c else '?';
        e.description_len = @intCast(n);
    }

    pub fn descriptionText(e: *const Exit) []const u8 {
        return e.description[0..e.description_len];
    }
};

/// The reason as a lowercase name (`anr`, `signaled`, `user_requested`), or `reason_N` for a code this list lacks.
pub fn reasonName(reason: i32, buf: *[16]u8) []const u8 {
    const named = std.enums.fromInt(Reason, reason) orelse return std.fmt.bufPrint(buf, "reason_{d}", .{reason}) catch "reason";
    return switch (named) {
        _ => std.fmt.bufPrint(buf, "reason_{d}", .{reason}) catch "reason",
        else => |r| @tagName(r),
    };
}

var newest: ?Exit = null;
var started = false;

/// Reads the newest exit once and logs it. Main thread, after SDL is up (it needs the activity). Does nothing where there is nothing to read.
pub fn start() void {
    if (started) return;
    started = true;
    newest = android.newest();
    if (newest) |*e| {
        var buf: [16]u8 = undefined;
        const text = e.descriptionText();
        hostlog.line(.info, "GabKit last exit: %s status=%d importance=%d at=%lld description=%.*s", .{ reasonName(e.reason, &buf).ptr, e.status, e.importance, e.timestamp_ms, @as(c_int, @intCast(text.len)), text.ptr });
    }
}

/// The exit `start` found: how the run before this one ended. Null on a first run, on desktop, before Android 11, or before `start`.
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
        var buf: [16]u8 = undefined;
        try w.print(",\"reason\":\"{s}\",\"reason_code\":{d},\"status\":{d},\"importance\":{d},\"timestamp_ms\":{d},\"description\":", .{ reasonName(e.reason, &buf), e.reason, e.status, e.importance, e.timestamp_ms });
        try std.json.Stringify.encodeJsonString(e.descriptionText(), .{}, w);
    } else try w.writeAll(",\"reason\":null");
    try w.writeByte('}');
}

test "exit.test: reasons have names, descriptions are cleaned and cut" {
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("anr", reasonName(6, &buf));
    try std.testing.expectEqualStrings("user_requested", reasonName(10, &buf));
    try std.testing.expectEqualStrings("reason_99", reasonName(99, &buf));
    var e: Exit = .{ .reason = 6, .status = 0, .importance = 100, .timestamp_ms = 1 };
    e.setDescription("a\x01b \xc3\xa9");
    try std.testing.expectEqualStrings("a?b ??", e.descriptionText());
    e.setDescription(&@as([400]u8, @splat('x')));
    try std.testing.expectEqual(@as(usize, Exit.description_max), e.descriptionText().len);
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
