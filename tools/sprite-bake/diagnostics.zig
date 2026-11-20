const std = @import("std");
const builtin = @import("builtin");

pub var expected_test_error = false;

pub fn err(comptime format: []const u8, args: anytype) void {
    // Zig's test runner counts error logs even when testing.log_level hides them.
    if (builtin.is_test and expected_test_error) {
        std.log.debug(format, args);
    } else {
        std.log.err(format, args);
    }
}
