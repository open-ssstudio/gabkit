//! A number that counts up (or down) to a final value. It works on integers and finishes exactly: the shown value
//! never passes the end, never drifts, and is `to` at `t >= 1`. `Motions` `.int` tweens interpolate in f32, which loses
//! whole numbers above 16 777 216; this does not (docs/motion.md "Counting a number").

const std = @import("std");
const root = @import("root.zig");

/// The shown integer at `t`, where `t` is 0 at the start and 1 at the end of the count. `t` at or below 0 (or a NaN)
/// gives `from`, and `t` at or above 1 gives exactly `to`.
///
/// The ease shapes the count and is held between `from` and `to`, so `out_back` still never shows a number past `to`.
/// Counting down works the same way. The number only moves toward `to` for an ease that does not turn back between 0 and 1
/// (every ease except the elastic and bounce families, which swing and so make the number swing too). The ease is
/// evaluated in f32, so in the middle of a count the steps are about `|to - from| * 2^-24`: above 16 777 216 not every whole
/// number is shown on the way, but the ends are exact.
pub fn countUp(from: i64, to: i64, t: f32, ease: root.Ease) i64 {
    return @intCast(from + fraction(@as(i128, to) - from, t, ease));
}

/// The part of `delta` reached at `t`: 0 at `t <= 0` (or a NaN), exactly `delta` at `t >= 1`, and always between the two.
/// `countUp` is `from + fraction(to - from, ...)`. It takes an i128 so a difference of two i64 values never overflows.
pub fn fraction(delta: i128, t: f32, ease: root.Ease) i128 {
    if (!(t > 0)) return 0;
    if (t >= 1) return delta;
    const p: f64 = std.math.clamp(root.evaluate(ease, t), 0, 1);
    const raw: i128 = @intFromFloat(@round(@as(f64, @floatFromInt(delta)) * p));
    return @min(@max(raw, @min(0, delta)), @max(0, delta));
}

const testing = std.testing;

test "the count starts on from and ends exactly on to" {
    try testing.expectEqual(@as(i64, 5), countUp(5, 100, 0, .linear));
    try testing.expectEqual(@as(i64, 5), countUp(5, 100, -1, .linear));
    try testing.expectEqual(@as(i64, 5), countUp(5, 100, std.math.nan(f32), .linear));
    try testing.expectEqual(@as(i64, 100), countUp(5, 100, 1, .out_back));
    try testing.expectEqual(@as(i64, 100), countUp(5, 100, 7, .linear));
}

test "a big number has no float drift" {
    const from: i64 = 123_456_789_012;
    const to: i64 = 123_456_789_013 + 987_654_321;
    try testing.expectEqual(to, countUp(from, to, 1, .out_cubic));
    var last = from;
    var t: f32 = 0;
    while (t < 1) : (t += 0.001) {
        const v = countUp(from, to, t, .out_cubic);
        try testing.expect(v >= last and v <= to);
        last = v;
    }
}

test "an overshooting ease never passes the end, and counting down works" {
    var t: f32 = 0;
    while (t < 1) : (t += 0.01) {
        const v = countUp(0, 1000, t, .out_back);
        try testing.expect(v >= 0 and v <= 1000);
        const d = countUp(1000, 0, t, .out_back);
        try testing.expect(d >= 0 and d <= 1000);
    }
    try testing.expectEqual(@as(i64, 250), countUp(0, 1000, 0.25, .linear));
    try testing.expectEqual(@as(i64, 750), countUp(1000, 0, 0.25, .linear));
}

test "the extremes of i64 do not overflow" {
    try testing.expectEqual(std.math.maxInt(i64), countUp(std.math.minInt(i64), std.math.maxInt(i64), 1, .linear));
    const mid = countUp(std.math.minInt(i64), std.math.maxInt(i64), 0.5, .linear);
    try testing.expect(@abs(mid) < 1 << 12);
}
