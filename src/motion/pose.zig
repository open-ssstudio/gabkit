//! A pose for a world sprite: where it sits off its place, how big it is, how far it is turned and how much it flashes.
//! The pieces are pure functions of an age you keep yourself, so there is no state, no allocation and no clock here.
//! Every curve goes through `gk_numeric.dmath`, so the same age gives the same bits on every platform
//! (docs/motion.md "Sprite poses").

const std = @import("std");
const dmath = @import("gk_numeric").dmath;
const root = @import("root.zig");

/// One frame's look of a sprite, as changes to its rest pose. `.{}` is the rest pose.
pub const Pose = struct {
    /// Offset in the units of the sprite's space.
    move: [2]f32 = .{ 0, 0 },
    /// Scale around the sprite's pivot. 1 is full size.
    scale: [2]f32 = .{ 1, 1 },
    /// Radians, clockwise positive in y-down space like `Sprite.rotation`.
    turn: f32 = 0,
    /// How much of the flash colour is mixed in, from 0 to 1. Not clamped here.
    flash: f32 = 0,

    /// Puts two poses together: moves, turns and flashes add, scales multiply. The result of `a.with(b)` has the
    /// same bits as `b.with(a)`. Chains fold from the left, so `a.with(b).with(c)` is `(a with b) with c`.
    pub fn with(a: Pose, b: Pose) Pose {
        return .{
            .move = .{ a.move[0] + b.move[0], a.move[1] + b.move[1] },
            .scale = .{ a.scale[0] * b.scale[0], a.scale[1] * b.scale[1] },
            .turn = a.turn + b.turn,
            .flash = a.flash + b.flash,
        };
    }

    /// A step of `distance` along `toward`, which should be a unit direction. Pass `distance` as the strength of
    /// the lunge, for example `5 * (1 - eased(.out_cubic, age / 0.08))`.
    pub fn lunge(toward: [2]f32, distance: f32) Pose {
        return .{ .move = .{ toward[0] * distance, toward[1] * distance } };
    }

    /// Wider and shorter by `a` (taller and thinner when `a` is negative): scale `{1 + a, 1 - a}`.
    pub fn squash(a: f32) Pose {
        return .{ .scale = .{ 1 + a, 1 - a } };
    }
};

/// `ease` at `t` held between 0 and 1: 0 before the start, 1 after the end, and 0 for a NaN. Unlike `evaluate`, a
/// back or elastic ease cannot run past its end here, so a finished animation sits exactly at rest.
pub fn eased(ease: root.Ease, t: f32) f32 {
    return root.evaluate(ease, if (t > 0) @min(t, 1) else 0);
}

/// A kick that rings back to rest: `sin(tau * hz * t) * e^(-t / decay)`. `t` is the age in seconds since the kick,
/// `hz` the swings per second and `decay` the seconds for the swing to shrink to about a third (1/e).
///
/// It is 0 before the kick (`t < 0`) and for a NaN or infinite input. A `decay` of 0 or less means the swing dies at
/// once, so the result is 0. Multiply it by a strength and feed it to `Pose.squash` or a `turn`.
pub fn wobble(t: f32, hz: f32, decay: f32) f32 {
    if (!(t >= 0) or !std.math.isFinite(t) or !std.math.isFinite(hz) or !(decay > 0) or !std.math.isFinite(decay)) return 0;
    // The same `e^x` as `Motions` damping: the platform `exp` differs between targets.
    const fade: f32 = @floatCast(dmath.pow64(std.math.e, -@as(f64, t) / decay));
    if (fade == 0) return 0;
    return dmath.sin(std.math.tau * hz * t) * fade;
}

/// There and back: `sin(pi * t)`, 0 at both ends and 1 in the middle. `t` outside 0 to 1, or NaN, gives exactly 0.
pub fn bump(t: f32) f32 {
    if (!(t > 0 and t < 1)) return 0;
    return dmath.sin(std.math.pi * t);
}

const testing = std.testing;

fn bits(x: f32) u32 {
    return @bitCast(x);
}

const wobble_cases = [_][4]u32{
    // t as bits, then wobble(t, 5, 0.11) and wobble(t, 3.6, 0.13).
    .{ @bitCast(@as(f32, 0.03)), 0x3f1dabf2, 0x3eff2635, 0 },
    .{ @bitCast(@as(f32, 0.05)), 0x3f227e16, 0x3f1dad64, 0 },
    .{ @bitCast(@as(f32, 0.12)), 0xbe4a2ea5, 0x3e289493, 0 },
    .{ @bitCast(@as(f32, 0.3)), 0xb3894888, 0x3d445239, 0 },
    .{ @bitCast(@as(f32, 0.7)), 0xb11d27c2, 0xba16b1b8, 0 },
};

test "wobble goldens" {
    for (wobble_cases) |c| {
        const t: f32 = @bitCast(c[0]);
        try testing.expectEqual(c[1], bits(wobble(t, 5, 0.11)));
        try testing.expectEqual(c[2], bits(wobble(t, 3.6, 0.13)));
        // The goldens agree with the plain formula to float precision.
        const want = @sin(std.math.tau * @as(f64, 5) * t) * @exp(-@as(f64, t) / 0.11);
        try testing.expectApproxEqAbs(@as(f32, @floatCast(want)), wobble(t, 5, 0.11), 2e-6);
    }
}

test "bump goldens" {
    const cases = [_][2]u32{
        .{ @bitCast(@as(f32, 0.1)), 0x3e9e377a },
        .{ @bitCast(@as(f32, 0.25)), 0x3f3504f3 },
        .{ @bitCast(@as(f32, 0.5)), 0x3f800000 },
        .{ @bitCast(@as(f32, 0.9)), 0x3e9e377b },
    };
    for (cases) |c| {
        const t: f32 = @bitCast(c[0]);
        try testing.expectEqual(c[1], bits(bump(t)));
        try testing.expectApproxEqAbs(@as(f32, @floatCast(@sin(std.math.pi * @as(f64, t)))), bump(t), 1e-6);
    }
}

test "eased goldens" {
    // t as bits, then out_cubic, in_out_quad and out_back.
    const cases = [_][4]u32{
        .{ @bitCast(@as(f32, 0.1)), 0x3e8ac086, 0x3ca3d70b, 0x3ed151ea },
        .{ @bitCast(@as(f32, 0.25)), 0x3f140000, 0x3e000000, 0x3f5141c3 },
        .{ @bitCast(@as(f32, 0.5)), 0x3f600000, 0x3f000000, 0x3f8b39ac },
        .{ @bitCast(@as(f32, 0.9)), 0x3f7fbe77, 0x3f7ae148, 0x3f81d50c },
    };
    for (cases) |c| {
        const t: f32 = @bitCast(c[0]);
        try testing.expectEqual(c[1], bits(eased(.out_cubic, t)));
        try testing.expectEqual(c[2], bits(eased(.in_out_quad, t)));
        try testing.expectEqual(c[3], bits(eased(.out_back, t)));
    }
}

test "eased holds its ends" {
    // out_back overshoots inside the range but must sit exactly at 0 and 1 outside it.
    for ([_]root.Ease{ .linear, .out_cubic, .in_out_quad, .out_back, .out_elastic, .in_back }) |e| {
        try testing.expectEqual(@as(f32, 0), eased(e, -3));
        try testing.expectEqual(@as(f32, 0), eased(e, 0));
        try testing.expectEqual(@as(f32, 1), eased(e, 1));
        try testing.expectEqual(@as(f32, 1), eased(e, 9));
        try testing.expectEqual(@as(f32, 1), eased(e, std.math.inf(f32)));
        try testing.expectEqual(@as(f32, 0), eased(e, -std.math.inf(f32)));
        try testing.expectEqual(@as(f32, 0), eased(e, std.math.nan(f32)));
    }
}

test "wobble edges" {
    const nan = std.math.nan(f32);
    const inf = std.math.inf(f32);
    try testing.expectEqual(@as(f32, 0), wobble(0, 5, 0.11));
    try testing.expectEqual(@as(f32, 0), wobble(-0.001, 5, 0.11));
    try testing.expectEqual(@as(f32, 0), wobble(-inf, 5, 0.11));
    // Far past the end it has faded to nothing, however fast it swings.
    try testing.expectEqual(@as(f32, 0), wobble(100, 5, 0.11));
    try testing.expectEqual(@as(f32, 0), wobble(1e30, 1e6, 0.11));
    try testing.expectEqual(@as(f32, 0), wobble(inf, 5, 0.11));
    // A decay of 0 or less dies at once; nothing is NaN.
    try testing.expectEqual(@as(f32, 0), wobble(0, 5, 0));
    try testing.expectEqual(@as(f32, 0), wobble(0.05, 5, 0));
    try testing.expectEqual(@as(f32, 0), wobble(0.05, 5, -1));
    // hz 0 does not swing.
    try testing.expectEqual(@as(f32, 0), wobble(0.05, 0, 0.11));
    for ([_][3]f32{ .{ nan, 5, 0.11 }, .{ 0.05, nan, 0.11 }, .{ 0.05, 5, nan }, .{ 0.05, inf, 0.11 }, .{ 0.05, 5, inf } }) |c| {
        try testing.expectEqual(@as(f32, 0), wobble(c[0], c[1], c[2]));
    }
}

test "bump edges" {
    const nan = std.math.nan(f32);
    for ([_]f32{ -1, 0, 1, 2, nan, std.math.inf(f32), -std.math.inf(f32) }) |t| try testing.expectEqual(@as(f32, 0), bump(t));
    try testing.expect(bump(0.001) > 0 and bump(0.999) > 0);
}

test "with composes: move, turn and flash add, scale multiplies" {
    const a: Pose = .{ .move = .{ 1, 2 }, .scale = .{ 2, 3 }, .turn = 0.5, .flash = 0.25 };
    const b: Pose = .{ .move = .{ 10, 20 }, .scale = .{ 0.5, 4 }, .turn = -0.25, .flash = 0.5 };
    const c = a.with(b);
    try testing.expectEqual([2]f32{ 11, 22 }, c.move);
    try testing.expectEqual([2]f32{ 1, 12 }, c.scale);
    try testing.expectEqual(@as(f32, 0.25), c.turn);
    try testing.expectEqual(@as(f32, 0.75), c.flash);
    try testing.expectEqual(a, a.with(.{}));
    // Two poses commute bit for bit; chains fold from the left.
    const x: Pose = .{ .move = .{ 0.1, 0.2 }, .scale = .{ 1.1, 0.9 }, .turn = 0.3, .flash = 0.1 };
    const y: Pose = .{ .move = .{ 0.7, 0.01 }, .scale = .{ 0.93, 1.07 }, .turn = 0.2, .flash = 0.4 };
    const z: Pose = .{ .move = .{ 0.3, 0.6 }, .scale = .{ 1.3, 0.7 }, .turn = 0.1, .flash = 0.2 };
    try testing.expectEqual(x.with(y), y.with(x));
    const left = x.with(y).with(z);
    try testing.expect(std.meta.eql(left.scale, .{ (x.scale[0] * y.scale[0]) * z.scale[0], (x.scale[1] * y.scale[1]) * z.scale[1] }));
    try testing.expectEqual(@as(f32, (0.1 + 0.7) + 0.3), left.move[0]);
}

test "lunge and squash" {
    try testing.expectEqual([2]f32{ 5, 0 }, Pose.lunge(.{ 1, 0 }, 5).move);
    try testing.expectEqual([2]f32{ 0, -3 }, Pose.lunge(.{ 0, -1 }, 3).move);
    try testing.expectEqual(Pose{}, Pose.lunge(.{ 1, 0 }, 0).with(.squash(0)));
    const s = Pose.squash(0.25);
    try testing.expectEqual([2]f32{ 1.25, 0.75 }, s.scale);
    try testing.expectEqual([2]f32{ 0.75, 1.25 }, Pose.squash(-0.25).scale);
    try testing.expectEqual([2]f32{ 0, 0 }, s.move);
}

test "the design's example reads as written" {
    // A hero lunges for 0.08 s, then rings: at t = 0.04 it is halfway out and the wobble has begun.
    const t: f32 = 0.04;
    const pose = Pose.lunge(.{ 1, 0 }, 5 * (1 - eased(.out_cubic, t / 0.08)))
        .with(.squash(0.3 * wobble(t, 5, 0.11)));
    try testing.expectApproxEqAbs(@as(f32, 5 * 0.125), pose.move[0], 1e-6);
    try testing.expect(pose.scale[0] > 1 and pose.scale[1] < 1);
}
