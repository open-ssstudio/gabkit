//! Value kinds of an effect definition: a number or a colour that is constant, random between two ends, a curve over
//! normalized time, or (colours) a gradient. One `sample(t, u)` serves both uses:
//! - `t` is the normalized time the curve is read at: the emitter's cycle time for a start value, the particle's life
//!   for an over-lifetime value.
//! - `u` in [0, 1) is the random draw a `range` interpolates with; a colour `gradient` uses `t` for the same read.

const std = @import("std");
const motion = @import("gk_motion");
const Rng = @import("gk_rng").Rng;

/// One curve key: `.{ time, value }` with time in 0..1.
pub const Key = [2]f32;
/// RGBA, straight alpha, each channel nominally 0..1.
pub const Color = [4]f32;
/// One gradient key: `.{ time, r, g, b, a }`.
pub const GradientKey = [5]f32;

/// Piecewise-linear keys whose every segment is shaped by `ease` (a `gk_motion` easing).
pub const Eased = struct {
    ease: motion.Ease = .linear,
    keys: []const Key,
};

pub const Scalar = union(enum) {
    constant: f32,
    /// Uniform between the two ends, drawn once per particle.
    range: [2]f32,
    curve: []const Key,
    eased: Eased,

    pub fn sample(s: Scalar, t: f32, u: f32) f32 {
        return switch (s) {
            .constant => |v| v,
            .range => |r| r[0] + (r[1] - r[0]) * u,
            .curve => |keys| curveAt(keys, .linear, t),
            .eased => |e| curveAt(e.keys, e.ease, t),
        };
    }
};

pub const ColorValue = union(enum) {
    constant: Color,
    /// Per-channel lerp between the two colours by `u`.
    range: [2]Color,
    /// A start colour picks a random point along it; an over-lifetime colour reads it at the particle's life.
    gradient: []const GradientKey,

    pub fn sample(c: ColorValue, t: f32, u: f32) Color {
        return switch (c) {
            .constant => |v| v,
            .range => |r| .{
                r[0][0] + (r[1][0] - r[0][0]) * u,
                r[0][1] + (r[1][1] - r[0][1]) * u,
                r[0][2] + (r[1][2] - r[0][2]) * u,
                r[0][3] + (r[1][3] - r[0][3]) * u,
            },
            .gradient => |keys| gradientAt(keys, t),
        };
    }
};

/// Keys must ascend in time (`validate` checks). Before the first key and after the last the curve holds.
pub fn curveAt(keys: []const Key, ease: motion.Ease, t: f32) f32 {
    if (keys.len == 0) return 0;
    if (t <= keys[0][0]) return keys[0][1];
    for (keys[1..], 0..) |hi, i| {
        const lo = keys[i];
        if (t < hi[0]) {
            const f = motion.evaluate(ease, (t - lo[0]) / (hi[0] - lo[0]));
            return lo[1] + (hi[1] - lo[1]) * f;
        }
    }
    return keys[keys.len - 1][1];
}

pub fn gradientAt(keys: []const GradientKey, t: f32) Color {
    if (keys.len == 0) return .{ 1, 1, 1, 1 };
    if (t <= keys[0][0]) return keys[0][1..5].*;
    for (keys[1..], 0..) |hi, i| {
        const lo = keys[i];
        if (t < hi[0]) {
            const f = (t - lo[0]) / (hi[0] - lo[0]);
            var out: Color = undefined;
            for (&out, 0..) |*c, k| c.* = lo[k + 1] + (hi[k + 1] - lo[k + 1]) * f;
            return out;
        }
    }
    return keys[keys.len - 1][1..5].*;
}

/// A stable pseudo-random value in [0, 1) from a per-particle seed and a per-property salt, so over-lifetime ranges
/// need no stored draws.
pub fn hash01(seed: u32, salt: u32) f32 {
    var s: u64 = (@as(u64, seed) << 32) | salt;
    return @as(f32, @floatFromInt(Rng.splitMix64(&s) >> 40)) * 0x1.0p-24;
}
