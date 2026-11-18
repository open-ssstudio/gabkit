//! Audio math (AudioVolumeMath): linear volume to decibels with a -80 dB floor.

const std = @import("std");

pub const min_db: f32 = -80;

/// Maps `volume` (clamped to `range_min..range_max`) to dB: `20 * log10(progress)`, or -80 when progress <= 0.
/// NaN volume yields NaN; +inf clamps to the range maximum (0 dB).
pub fn volumeToDb(volume: f32, range_min: f32, range_max: f32) f32 {
    var v = volume;
    if (v < range_min) v = range_min else if (v > range_max) v = range_max;
    const progress = (v - range_min) / (range_max - range_min);
    return if (progress <= 0) min_db else @as(f32, @floatCast(std.math.log10(@as(f64, progress)))) * 20;
}

pub fn volumeToDb01(volume: f32) f32 {
    return volumeToDb(volume, 0, 1);
}

/// Inverse of `volumeToDb01`: 0 at or below -80 dB.
pub fn dbToVolume01(db: f32) f32 {
    if (!(db > min_db)) return 0;
    return @floatCast(std.math.pow(f64, 10, @as(f64, db) / 20));
}

fn bits(f: f32) i32 {
    return if (std.math.isNan(f)) 0x7FC00000 else @bitCast(f);
}

// Golden: native-golden.json `volume-0..8` for inputs -1, 0, .0001, .25, .5, 1, 2, NaN, +inf.
test "volume golden" {
    const nan = std.math.nan(f32);
    const inf = std.math.inf(f32);
    const ins = [_]f32{ -1, 0, 0.0001, 0.25, 0.5, 1, 2, nan, inf };
    const expected = [_]i32{ -1029701632, -1029701632, -1029701632, -1052727102, -1061115710, 0, 0, 2143289344, 0 };
    for (ins, expected) |v, e| try std.testing.expectEqual(e, bits(volumeToDb01(v)));
}

test "db round trip" {
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), dbToVolume01(volumeToDb01(0.5)), 1e-6);
    try std.testing.expectEqual(@as(f32, 0), dbToVolume01(-80));
    try std.testing.expectApproxEqAbs(@as(f32, 1), dbToVolume01(0), 1e-6);
}
