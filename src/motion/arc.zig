//! Arc paths between two points: a quadratic or cubic Bezier that bulges to one side of the straight line. Pure
//! arithmetic (`@sqrt` and plain float maths), so the same input gives the same bits on every platform. Used by
//! `RewardFlight` (docs/motion.md "Rewards flying to a counter"), and usable for any lob, throw or pickup path.

const std = @import("std");

/// The shape of the curve. Both reach the same height at the middle for the same `bend`.
pub const Kind = enum {
    /// One control point above the middle of the line: a round arch.
    quadratic,
    /// Two control points at a third and two thirds of the line: a flatter top and steeper ends.
    cubic,
};

/// The point at `t` (0 is `from`, 1 is `to`) on the arc. `t` is not clamped, so an ease that overshoots carries the
/// point past the ends along the same curve.
///
/// `bend` sets how far the arc bulges: its middle sits `bend / 2` of the distance between the two points off the straight
/// line, so a `bend` of 0.5 puts the middle a quarter of the distance off the line. A positive `bend` bulges to the left of the
/// direction of travel as seen on screen with y down (up when flying right). A negative `bend` bulges to the right.
/// Two equal points, or a `bend` of 0, give a straight line.
pub fn point(kind: Kind, from: [2]f32, to: [2]f32, bend: f32, t: f32) [2]f32 {
    const dx = to[0] - from[0];
    const dy = to[1] - from[1];
    const len = @sqrt(dx * dx + dy * dy);
    const lift = if (len > 1e-6 and std.math.isFinite(bend)) bend * len else 0;
    // The unit normal (dy, -dx) / len, scaled by the lift: left of travel in y-down space.
    const nx = if (lift != 0) dy / len * lift else 0;
    const ny = if (lift != 0) -dx / len * lift else 0;
    const u = 1 - t;
    switch (kind) {
        .quadratic => {
            // The middle of a quadratic reaches half its control offset.
            const cx = from[0] + dx / 2 + nx;
            const cy = from[1] + dy / 2 + ny;
            return .{
                u * u * from[0] + 2 * u * t * cx + t * t * to[0],
                u * u * from[1] + 2 * u * t * cy + t * t * to[1],
            };
        },
        .cubic => {
            // The middle of a cubic with two equal offsets reaches three quarters of them.
            const k: f32 = 2.0 / 3.0;
            const c1x = from[0] + dx / 3 + nx * k;
            const c1y = from[1] + dy / 3 + ny * k;
            const c2x = from[0] + dx * 2 / 3 + nx * k;
            const c2y = from[1] + dy * 2 / 3 + ny * k;
            const a = u * u * u;
            const b = 3 * u * u * t;
            const c = 3 * u * t * t;
            const d = t * t * t;
            return .{
                a * from[0] + b * c1x + c * c2x + d * to[0],
                a * from[1] + b * c1y + c * c2y + d * to[1],
            };
        },
    }
}

const testing = std.testing;

test "the arc starts and ends on its points" {
    inline for (.{ Kind.quadratic, Kind.cubic }) |kind| {
        const p0 = point(kind, .{ 10, 20 }, .{ 110, 220 }, 0.3, 0);
        const p1 = point(kind, .{ 10, 20 }, .{ 110, 220 }, 0.3, 1);
        try testing.expectEqual([2]f32{ 10, 20 }, p0);
        try testing.expectApproxEqAbs(@as(f32, 110), p1[0], 1e-4);
        try testing.expectApproxEqAbs(@as(f32, 220), p1[1], 1e-4);
    }
}

test "positive bend bulges up when flying right, and both kinds peak alike" {
    inline for (.{ Kind.quadratic, Kind.cubic }) |kind| {
        const mid = point(kind, .{ 0, 0 }, .{ 100, 0 }, 0.5, 0.5);
        try testing.expectApproxEqAbs(@as(f32, 50), mid[0], 1e-4);
        try testing.expectApproxEqAbs(@as(f32, -25), mid[1], 1e-4);
        const down = point(kind, .{ 0, 0 }, .{ 100, 0 }, -0.5, 0.5);
        try testing.expectApproxEqAbs(@as(f32, 25), down[1], 1e-4);
    }
}

test "no bend, or no distance, is a straight line" {
    const q = point(.quadratic, .{ 0, 0 }, .{ 100, 40 }, 0, 0.25);
    try testing.expectApproxEqAbs(@as(f32, 25), q[0], 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 10), q[1], 1e-4);
    try testing.expectEqual([2]f32{ 5, 5 }, point(.cubic, .{ 5, 5 }, .{ 5, 5 }, 1, 0.5));
    try testing.expectEqual([2]f32{ 0, 0 }, point(.quadratic, .{ 0, 0 }, .{ 0, 0 }, std.math.nan(f32), 0.3));
}
