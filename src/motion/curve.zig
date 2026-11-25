//! Piecewise keyframe curves for custom easing, like Unity's AnimationCurve: a list of `Key`s sorted by time. Each key
//! describes the segment that starts at it (Hermite with tangents, straight line, or a hold). Outside the key range the
//! curve holds its first or last value. Used by `Motions` as the eased progress: `value = from + (to - from) * curve(t)`
//! with `t` in 0..1, so a curve normally runs from key time 0 to key time 1.
//!
//! The caller owns the key storage and keeps it alive while a motion uses it (a comptime array is ideal).

const std = @import("std");

pub const Interp = enum(u8) {
    /// Cubic Hermite between this key and the next, using this key's `out_tangent` and the next key's `in_tangent`.
    hermite,
    /// Straight line to the next key; tangents are ignored.
    linear,
    /// Holds this key's value until the next key.
    constant,
};

pub const Key = struct {
    time: f32,
    value: f32,
    /// Slope (value per unit time) arriving at this key and leaving it. Zero gives a flat, ease-in-out style key.
    in_tangent: f32 = 0,
    out_tangent: f32 = 0,
    /// How the segment that starts at this key is drawn.
    interp: Interp = .hermite,

    pub fn linear(time: f32, value: f32) Key {
        return .{ .time = time, .value = value, .interp = .linear };
    }

    /// Flat tangents: a smooth stop at this key.
    pub fn smooth(time: f32, value: f32) Key {
        return .{ .time = time, .value = value };
    }

    pub fn hold(time: f32, value: f32) Key {
        return .{ .time = time, .value = value, .interp = .constant };
    }
};

pub const Curve = struct {
    keys: []const Key,

    pub const Error = error{InvalidCurve};

    /// Needs at least one key; times and values finite, times strictly increasing.
    pub fn validate(c: Curve) Error!void {
        if (c.keys.len == 0) return error.InvalidCurve;
        for (c.keys, 0..) |k, i| {
            if (!std.math.isFinite(k.time) or !std.math.isFinite(k.value) or
                !std.math.isFinite(k.in_tangent) or !std.math.isFinite(k.out_tangent)) return error.InvalidCurve;
            if (i > 0 and !(k.time > c.keys[i - 1].time)) return error.InvalidCurve;
        }
    }

    /// Curve value at `t`. Allocation-free; the keys must be valid.
    pub fn evaluate(c: Curve, t: f32) f32 {
        const keys = c.keys;
        std.debug.assert(keys.len > 0);
        if (!(t > keys[0].time)) return keys[0].value;
        const last = keys[keys.len - 1];
        if (t >= last.time) return last.value;
        // First key strictly after `t`.
        var lo: usize = 0;
        var hi: usize = keys.len - 1;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if (keys[mid].time > t) hi = mid else lo = mid + 1;
        }
        const a = keys[lo - 1];
        const b = keys[lo];
        return switch (a.interp) {
            .constant => a.value,
            .linear => a.value + (b.value - a.value) * ((t - a.time) / (b.time - a.time)),
            .hermite => blk: {
                const dt = b.time - a.time;
                const s = (t - a.time) / dt;
                const s2 = s * s;
                const s3 = s2 * s;
                const h00 = 2 * s3 - 3 * s2 + 1;
                const h10 = s3 - 2 * s2 + s;
                const h01 = -2 * s3 + 3 * s2;
                const h11 = s3 - s2;
                break :blk h00 * a.value + h10 * dt * a.out_tangent + h01 * b.value + h11 * dt * b.in_tangent;
            },
        };
    }
};

test "curve holds outside its range and hits its keys" {
    const keys = [_]Key{ Key.linear(0, 0), Key.linear(0.5, 2), Key.linear(1, 1) };
    const c: Curve = .{ .keys = &keys };
    try c.validate();
    try std.testing.expectEqual(@as(f32, 0), c.evaluate(-1));
    try std.testing.expectEqual(@as(f32, 1), c.evaluate(2));
    try std.testing.expectApproxEqAbs(@as(f32, 1), c.evaluate(0.25), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 2), c.evaluate(0.5), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1.5), c.evaluate(0.75), 1e-6);
}

test "hermite keys with flat tangents are smoothstep, tangents shape overshoot, hold steps" {
    const smooth = [_]Key{ Key.smooth(0, 0), Key.smooth(1, 1) };
    const c: Curve = .{ .keys = &smooth };
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), c.evaluate(0.5), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.15625), c.evaluate(0.25), 1e-6);
    // Steep arrival slope overshoots past 1 before settling, like an AnimationCurve with a tangent.
    const steep = [_]Key{ .{ .time = 0, .value = 0, .out_tangent = 8 }, .{ .time = 1, .value = 1, .in_tangent = 0 } };
    try std.testing.expect((Curve{ .keys = &steep }).evaluate(0.5) > 1);
    const held = [_]Key{ Key.hold(0, 0), Key.hold(0.5, 1), Key.hold(1, 2) };
    const h: Curve = .{ .keys = &held };
    try std.testing.expectEqual(@as(f32, 0), h.evaluate(0.49));
    try std.testing.expectEqual(@as(f32, 1), h.evaluate(0.5));
    try std.testing.expectEqual(@as(f32, 1), h.evaluate(0.99));
    try std.testing.expectEqual(@as(f32, 2), h.evaluate(1));
}

test "curve validation" {
    try std.testing.expectError(error.InvalidCurve, (Curve{ .keys = &.{} }).validate());
    const unsorted = [_]Key{ Key.linear(0.5, 0), Key.linear(0.5, 1) };
    try std.testing.expectError(error.InvalidCurve, (Curve{ .keys = &unsorted }).validate());
    const nan = [_]Key{Key.linear(0, std.math.nan(f32))};
    try std.testing.expectError(error.InvalidCurve, (Curve{ .keys = &nan }).validate());
    const one = [_]Key{Key.linear(0, 3)};
    try (Curve{ .keys = &one }).validate();
    try std.testing.expectEqual(@as(f32, 3), (Curve{ .keys = &one }).evaluate(7));
}
