//! iOS haptic feedback for `haptics.zig`: `UIImpactFeedbackGenerator` and `UISelectionFeedbackGenerator` through `ios_bridge.m`, which
//! runs them on the main queue, so `perform` on the `gk-haptics` worker only enqueues. UIKit has no durations and no cancel: a
//! `oneShot` maps to an impact style by its length and to an intensity by its amplitude, and `cancel` does nothing. Elsewhere
//! `perform` is never called.
const builtin = @import("builtin");
const haptics = @import("haptics.zig");

pub const supported = builtin.os.tag == .ios;

extern fn gk_ios_haptic(kind: c_int, intensity: f32) void;

// The kinds `ios_bridge.m` knows.
const selection = 0;
const light = 1;
const medium = 2;
const heavy = 3;
const double = 4;

/// One request, on the worker thread. The bridge reports nothing back: a device without a Taptic Engine ignores the generators.
pub fn perform(_: ?*anyopaque, request: haptics.Request) haptics.Result {
    if (!supported) return .failed;
    switch (request) {
        .effect => |effect| gk_ios_haptic(switch (effect) {
            .tick => selection,
            .click => medium,
            .heavy_click => heavy,
            .double_click => double,
        }, 0),
        .one_shot => |shot| gk_ios_haptic(styleFor(shot.ms), intensityFor(shot.amplitude)),
        .cancel => {},
    }
    return .ok;
}

/// Short pulses are light, a typical tap is medium, anything long is heavy.
fn styleFor(ms: u16) c_int {
    return if (ms <= 25) light else if (ms <= 80) medium else heavy;
}

/// 0 is the style's own strength (the device default); 1..255 scales it to 0.0..1.0.
fn intensityFor(amplitude: u8) f32 {
    return @as(f32, @floatFromInt(amplitude)) / 255;
}

test "one-shot styles and intensities" {
    const std = @import("std");
    try std.testing.expectEqual(@as(c_int, light), styleFor(10));
    try std.testing.expectEqual(@as(c_int, medium), styleFor(50));
    try std.testing.expectEqual(@as(c_int, heavy), styleFor(400));
    try std.testing.expectEqual(@as(f32, 0), intensityFor(0));
    try std.testing.expectEqual(@as(f32, 1), intensityFor(255));
}
