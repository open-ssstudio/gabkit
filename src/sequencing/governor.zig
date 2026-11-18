//! Auto speed-up ramp for long sequences. Port of GabCore `SpeedUpGovernor` (with its ease-in fix): the host's time
//! scale is passed in and the target scale comes back, so there is no controller interface and no clock.
//!
//! Ramp: below `start_speed_up` seconds the target is the host's mod scale. From 30 s to 45 s a cubic ease adds up
//! to +1. Past 45 s the bonus steps 1 + 0.5 per 30 s, capped at 9. The bonus never decreases until `resetRamp`.

const std = @import("std");

pub const SpeedUpGovernor = struct {
    always_speed_up: bool = false,
    speeding_up: bool = false,
    last_bonus: f32 = 0,

    pub const base_bonus: f32 = 1;
    pub const max_bonus: f32 = 9;
    pub const start_speed_up: f32 = 30;
    pub const time_reach_base: f32 = 45;
    const time_to_reach_max_base: f32 = time_reach_base - start_speed_up;

    pub fn isActive(g: SpeedUpGovernor) bool {
        return g.speeding_up or g.always_speed_up;
    }

    /// Restart the ramp baseline when the elapsed clock restarts.
    pub fn resetRamp(g: *SpeedUpGovernor) void {
        g.last_bonus = 0;
    }

    /// Toggles the speeding-up state and resets the ramp. Returns the scale to apply (`base_scale` when it turns
    /// the governor off, `mod_scale` when on), or null when nothing changed.
    pub fn setSpeedingUp(g: *SpeedUpGovernor, on: bool, base_scale: f32, mod_scale: f32) ?f32 {
        if (on == g.speeding_up) return null;
        g.speeding_up = on;
        g.last_bonus = 0;
        return if (!g.isActive()) base_scale else mod_scale;
    }

    /// Target time scale for `elapsed_seconds` since the last reset; null while the governor is inactive.
    pub fn tick(g: *SpeedUpGovernor, elapsed_seconds: f32, mod_scale: f32) ?f32 {
        if (!g.isActive()) return null;
        if (elapsed_seconds < start_speed_up) return mod_scale;

        if (elapsed_seconds > time_reach_base) {
            const steps: i32 = @intFromFloat(@floor(@as(f64, (elapsed_seconds - time_reach_base) / 30.0)));
            const raw = base_bonus + 0.5 * @as(f32, @floatFromInt(steps));
            const bonus = if (raw < max_bonus) raw else max_bonus;
            if (bonus - g.last_bonus >= 0.5) g.last_bonus = bonus;
        } else {
            var t = (elapsed_seconds - start_speed_up) / time_to_reach_max_base;
            if (t < 0) {
                t = 0;
            } else if (t > 1) {
                t = 1;
            }
            const cubed: f32 = @floatCast(std.math.pow(f64, @as(f64, t), 3.0));
            const bonus = cubed * base_bonus;
            if (bonus - g.last_bonus > 0.01) g.last_bonus = bonus;
        }
        return g.last_bonus + mod_scale;
    }
};

fn bits(f: f32) u32 {
    return @bitCast(f);
}

// Scenarios and expected IEEE bits from GabCore `governor-golden.json`. NaN input falls through to the ramp branch
// and leaves the bonus unchanged, exactly as in C#.
test "governor golden: boundary ramp matches GabCore float bits" {
    const times = [_]f32{ -1, 0, 29.999, 30, 30.001, 35, 40, 44.999, 45, 45.001, 74.999, 75, 75.001, 525, 10000, std.math.nan(f32) };
    const expected = [_]u32{
        1065353216, 1065353216, 1065353216, 1065353216, 1065353216, 1065663905, 1067838730, 1073740147,
        1073740147, 1073740147, 1073740147, 1075838976, 1075838976, 1092616192, 1092616192, 1092616192,
    };
    var g: SpeedUpGovernor = .{};
    var last: f32 = std.math.nan(f32);
    last = g.setSpeedingUp(true, 1, 1).?;
    for (times, expected) |t, want| {
        if (g.tick(t, 1)) |target| last = target;
        try std.testing.expectEqual(want, bits(last));
    }

    // "disabled": turning it off pushes the base scale.
    last = g.setSpeedingUp(false, 1, 1).?;
    try std.testing.expectEqual(@as(u32, 1065353216), bits(last));
    try std.testing.expect(g.tick(100, 1) == null);

    // "reset": ramp to 35 s, reset, then 30 s gives back the plain scale.
    last = g.setSpeedingUp(true, 1, 1).?;
    last = g.tick(35, 1).?;
    try std.testing.expect(last > 1);
    g.resetRamp();
    last = g.tick(30, 1).?;
    try std.testing.expectEqual(@as(u32, 1065353216), bits(last));
}

test "mod scale and always_speed_up" {
    var g: SpeedUpGovernor = .{ .always_speed_up = true };
    try std.testing.expectEqual(@as(?f32, 2), g.tick(0, 2));
    try std.testing.expect(g.setSpeedingUp(true, 1, 2) != null);
    try std.testing.expectEqual(@as(?f32, 2), g.setSpeedingUp(false, 1, 2)); // still active via always_speed_up
    try std.testing.expectEqual(@as(?f32, 11), g.tick(10000, 2)); // 9 + mod
    try std.testing.expect(g.setSpeedingUp(false, 1, 2) == null);
}
