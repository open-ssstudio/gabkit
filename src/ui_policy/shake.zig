//! Directional screen shake with a linearly decaying envelope and a noise rate in Hz.
const std = @import("std");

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

    /// Pass a pointer to GabKit's Rng. Skips missed noise intervals during a long frame.
    pub fn step(self: *Shake, dt: f32, rng: anytype) void {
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
