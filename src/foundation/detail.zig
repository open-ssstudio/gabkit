//! Per-context error detail: a fixed buffer holding the message for the last failure, so a status code can carry
//! a human-readable reason without allocating. The host reads it through `gk_last_error`.

const std = @import("std");

pub const ErrorDetail = struct {
    buf: [256]u8 = undefined,
    len: u16 = 0,

    /// Formats into the buffer; output past capacity is truncated, never an error.
    pub fn set(self: *ErrorDetail, comptime fmt: []const u8, args: anytype) void {
        var w: std.Io.Writer = .fixed(&self.buf);
        w.print(fmt, args) catch {};
        self.len = @intCast(w.end);
    }

    pub fn clear(self: *ErrorDetail) void {
        self.len = 0;
    }

    pub fn message(self: *const ErrorDetail) []const u8 {
        return self.buf[0..self.len];
    }

    /// Copies as much as fits into `dst` and returns the full message length (the C `snprintf` convention).
    pub fn copyTo(self: *const ErrorDetail, dst: []u8) usize {
        const n = @min(dst.len, self.len);
        @memcpy(dst[0..n], self.buf[0..n]);
        return self.len;
    }
};

test ErrorDetail {
    var d: ErrorDetail = .{};
    d.set("row {d}: bad key '{s}'", .{ 7, "M01" });
    try std.testing.expectEqualStrings("row 7: bad key 'M01'", d.message());
    var small: [4]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 20), d.copyTo(&small));
    try std.testing.expectEqualStrings("row ", &small);

    var long: ErrorDetail = .{};
    const xs: [400]u8 = @splat('x');
    long.set("{s}", .{&xs});
    try std.testing.expectEqual(@as(usize, 256), long.message().len);
}
