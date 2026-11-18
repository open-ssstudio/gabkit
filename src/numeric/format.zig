//! Small formatters: semver `GameVersion` and duration text. Both write into caller buffers.

const std = @import("std");

/// `major.minor.patch`. Unlike GabCore, invalid input is an error, never a silent "max version".
pub const GameVersion = extern struct {
    major: u32,
    minor: u32,
    patch: u32,

    pub const zero: GameVersion = .{ .major = 0, .minor = 0, .patch = 0 };

    /// Exactly three dot-separated unsigned decimal numbers that fit in `u32`. No sign, whitespace, prefix or
    /// pre-release suffix.
    pub fn parse(s: []const u8) error{InvalidArgument}!GameVersion {
        var it = std.mem.splitScalar(u8, s, '.');
        var parts: [3]u32 = undefined;
        for (&parts) |*p| {
            const part = it.next() orelse return error.InvalidArgument;
            p.* = parsePart(part) orelse return error.InvalidArgument;
        }
        if (it.next() != null) return error.InvalidArgument;
        return .{ .major = parts[0], .minor = parts[1], .patch = parts[2] };
    }

    fn parsePart(part: []const u8) ?u32 {
        if (part.len == 0) return null;
        for (part) |c| if (c < '0' or c > '9') return null;
        return std.fmt.parseInt(u32, part, 10) catch null;
    }

    pub fn order(a: GameVersion, b: GameVersion) std.math.Order {
        const o = std.math.order(a.major, b.major);
        if (o != .eq) return o;
        const m = std.math.order(a.minor, b.minor);
        if (m != .eq) return m;
        return std.math.order(a.patch, b.patch);
    }

    pub fn eql(a: GameVersion, b: GameVersion) bool {
        return a.order(b) == .eq;
    }

    pub fn lessThan(a: GameVersion, b: GameVersion) bool {
        return a.order(b) == .lt;
    }

    /// `a >= b`.
    pub fn atLeast(a: GameVersion, b: GameVersion) bool {
        return a.order(b) != .lt;
    }

    /// Longest text: three `u32` and two dots.
    pub const max_len = 32;

    pub fn write(v: GameVersion, buf: []u8) error{CapacityExceeded}![]u8 {
        return std.fmt.bufPrint(buf, "{d}.{d}.{d}", .{ v.major, v.minor, v.patch }) catch error.CapacityExceeded;
    }
};

/// Longest `formatDuration` output (`u64` seconds is about 2.1e14 days).
pub const max_duration_len = 24;

/// Two most significant units, truncating: `3d 4h`, `1h 05m`, `5m 03s`, `45s`, `0s`. Minutes and seconds are
/// zero-padded to two digits when they are the second unit. A zero second unit is kept (`1h 00m`) so a countdown
/// does not change width.
pub fn formatDuration(buf: []u8, total_seconds: u64) error{CapacityExceeded}![]u8 {
    const d = total_seconds / 86_400;
    const h = total_seconds / 3_600 % 24;
    const m = total_seconds / 60 % 60;
    const s = total_seconds % 60;
    const r = if (d > 0)
        std.fmt.bufPrint(buf, "{d}d {d}h", .{ d, h })
    else if (h > 0)
        std.fmt.bufPrint(buf, "{d}h {d:0>2}m", .{ h, m })
    else if (m > 0)
        std.fmt.bufPrint(buf, "{d}m {d:0>2}s", .{ m, s })
    else
        std.fmt.bufPrint(buf, "{d}s", .{s});
    return r catch error.CapacityExceeded;
}

test "GameVersion parse and order" {
    const v = try GameVersion.parse("1.20.3");
    try std.testing.expectEqual(@as(u32, 20), v.minor);
    try std.testing.expect(v.eql(.{ .major = 1, .minor = 20, .patch = 3 }));
}

test "GameVersion errors" {
    for ([_][]const u8{ "", "1", "1.2", "1.2.3.4", "1..3", "a.b.c", "1.2.-3", "+1.2.3", " 1.2.3", "1.2.3 ", "4294967296.0.0", "1.2.3-beta" }) |bad| {
        try std.testing.expectError(error.InvalidArgument, GameVersion.parse(bad));
    }
    _ = try GameVersion.parse("4294967295.0.0");
}

test "GameVersion compare and write" {
    const a = try GameVersion.parse("1.2.3");
    const b = try GameVersion.parse("1.10.0");
    try std.testing.expect(a.lessThan(b));
    try std.testing.expect(!b.lessThan(a));
    try std.testing.expect(b.atLeast(a) and a.atLeast(a) and !a.atLeast(b));
    try std.testing.expectEqual(std.math.Order.gt, (try GameVersion.parse("2.0.0")).order(b));
    var buf: [GameVersion.max_len]u8 = undefined;
    try std.testing.expectEqualStrings("1.10.0", try b.write(&buf));
    try std.testing.expectError(error.CapacityExceeded, b.write(buf[0..3]));
    try std.testing.expectEqual(@as(usize, 12), @sizeOf(GameVersion));
}

test formatDuration {
    var buf: [max_duration_len]u8 = undefined;
    const cases = [_]struct { u64, []const u8 }{
        .{ 0, "0s" },
        .{ 45, "45s" },
        .{ 60, "1m 00s" },
        .{ 303, "5m 03s" },
        .{ 3_599, "59m 59s" },
        .{ 3_900, "1h 05m" },
        .{ 3_600, "1h 00m" },
        .{ 86_399, "23h 59m" },
        .{ 86_400, "1d 0h" },
        .{ 3 * 86_400 + 4 * 3_600 + 59, "3d 4h" },
    };
    for (cases) |c| try std.testing.expectEqualStrings(c[1], try formatDuration(&buf, c[0]));
    try std.testing.expectError(error.CapacityExceeded, formatDuration(buf[0..2], 3_900));
    _ = try formatDuration(&buf, std.math.maxInt(u64));
}
