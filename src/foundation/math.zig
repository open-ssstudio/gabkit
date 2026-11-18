//! Integer helpers. Saturating arithmetic is the language's `+|`, `-|`, `*|`, `<<|`; these cover what it lacks.

const std = @import("std");

/// Rounds `x` to the nearest multiple of `m` (`m > 0`), half away from zero.
pub fn roundToMultiple(comptime T: type, x: T, m: T) T {
    std.debug.assert(m > 0);
    const r = @rem(x, m);
    const base = x - r;
    if (r == 0) return x;
    if (x >= 0) return if (r * 2 >= m) base +| m else base;
    return if (-r * 2 >= m) base -| m else base;
}

/// Clamps then converts, never trapping on out-of-range input.
pub fn clampCast(comptime T: type, x: anytype) T {
    return @intCast(std.math.clamp(x, std.math.minInt(T), std.math.maxInt(T)));
}

test roundToMultiple {
    try std.testing.expectEqual(@as(i32, 10), roundToMultiple(i32, 8, 5));
    try std.testing.expectEqual(@as(i32, 5), roundToMultiple(i32, 6, 5));
    try std.testing.expectEqual(@as(i32, -10), roundToMultiple(i32, -8, 5));
    try std.testing.expectEqual(@as(i32, 15), roundToMultiple(i32, 15, 5));
}

test clampCast {
    try std.testing.expectEqual(@as(u8, 255), clampCast(u8, @as(i32, 1000)));
    try std.testing.expectEqual(@as(i8, -128), clampCast(i8, @as(i64, -1000)));
}
