//! Directional screen shake with a linearly decaying envelope and a noise rate in Hz.
const std = @import("std");
const Rng = @import("gk_rng").Rng;

pub const Shake = struct {
    offset: [2]f32 = .{ 0, 0 },
    amplitude: f32 = 0,
    duration: f32 = 0,
    frequency: f32 = 0,
    elapsed: f64 = 0,
    sample: f64 = -1,
    direction: [2]f32 = .{ 0, 0 },

    fn strength(self: Shake) f32 {
        if (self.elapsed >= self.duration) return 0;
        return self.amplitude * @as(f32, @floatCast(1 - self.elapsed / self.duration));
    }

    /// Starts or replaces a shake if its amplitude matches or exceeds the current strength.
    pub fn add(self: *Shake, amplitude: f32, seconds: f32, frequency: f32) void {
        if (!std.math.isFinite(seconds) or seconds <= 0 or !std.math.isFinite(frequency) or frequency <= 0 or
            !std.math.isFinite(amplitude) or amplitude <= 0 or amplitude < self.strength()) return;
        self.* = .{ .amplitude = amplitude, .duration = seconds, .frequency = frequency };
    }

    /// Skips missed noise intervals during a long frame.
    pub fn step(self: *Shake, dt: f32, rng: *Rng) void {
        if (!std.math.isFinite(dt) or dt < 0) return;
        self.elapsed = @min(self.duration, self.elapsed + @as(f64, dt));
        if (self.elapsed >= self.duration) {
            self.offset = .{ 0, 0 };
            return;
        }

        const sample = @floor(self.elapsed * self.frequency);
        if (sample != self.sample) {
            const angle = rng.float01() * (2 * std.math.pi);
            self.direction = .{ @cos(angle), @sin(angle) };
            self.sample = sample;
        }
        const magnitude = self.strength();
        self.offset = .{ self.direction[0] * magnitude, self.direction[1] * magnitude };
    }
};

test "seeded shake holds its direction between noise intervals and decays to zero" {
    var first_rng = Rng.init(42);
    var second_rng = Rng.init(42);
    var first: Shake = .{};
    var second: Shake = .{};
    first.add(8, 1, 4);
    second.add(8, 1, 4);
    var previous: [2]f32 = undefined;
    for ([_]f32{ 0, 0.125, 0.125, 0.625, 0.125 }, [_]f32{ 8, 7, 6, 1, 0 }, 0..) |dt, amplitude, i| {
        first.step(dt, &first_rng);
        second.step(dt, &second_rng);
        try std.testing.expectEqual(first.offset, second.offset);
        const x, const y = first.offset;
        try std.testing.expectApproxEqAbs(amplitude, @sqrt(x * x + y * y), 0.00001);
        if (i == 1) {
            try std.testing.expectApproxEqAbs(previous[0] * 0.875, x, 0.00001);
            try std.testing.expectApproxEqAbs(previous[1] * 0.875, y, 0.00001);
            first.add(6, 1, 4); // Below the active strength.
        }
        if (i == 2) try std.testing.expect(!std.meta.eql(previous, .{ x * (7.0 / 6.0), y * (7.0 / 6.0) }));
        previous = first.offset;
    }

    var expected_rng = Rng.init(42);
    for (0..3) |_| _ = expected_rng.float01();
    try std.testing.expectEqual(expected_rng, first_rng);
}
