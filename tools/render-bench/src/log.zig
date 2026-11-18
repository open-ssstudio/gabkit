//! One log sink: Android logcat (tag `rbench`) on device, stderr on desktop.
const std = @import("std");
const builtin = @import("builtin");

const is_android = builtin.abi.isAndroid();

extern "log" fn __android_log_print(prio: c_int, tag: [*:0]const u8, fmt: [*:0]const u8, ...) c_int;

const ANDROID_LOG_INFO = 4;

pub fn print(comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    const msg = std.fmt.bufPrint(buf[0 .. buf.len - 1], fmt, args) catch buf[0 .. buf.len - 1];
    buf[msg.len] = 0;
    if (is_android) {
        _ = __android_log_print(ANDROID_LOG_INFO, "rbench", "%s", @as([*:0]const u8, @ptrCast(&buf)));
    } else {
        std.debug.print("rbench: {s}\n", .{msg});
    }
}
