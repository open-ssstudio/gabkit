//! Particles of a UI effect node (docs/ui-stack.md "UI particles", docs/host.md "UI particles"): the pose math the
//! drawer applies on the CPU before it stages a node's instances, because a vertex-less particle draw has no paint-slot
//! table to read in the vertex shader the way a quad has.
const std = @import("std");
const host = @import("../../root.zig");
const draw = host.ui.draw;

/// Row-major 2 x 3: `x' = m[0] x + m[1] y + m[2]`, `y' = m[3] x + m[4] y + m[5]`.
pub const Pose = [6]f32;

/// `S(A(p))`: the command's emit affine, then the paint slot's current pose (null for none).
pub fn compose(a: draw.Affine, slot: ?draw.PaintEntry) Pose {
    const m: Pose = .{ a.xx, a.xy, a.dx, a.yx, a.yy, a.dy };
    const s = slot orelse return m;
    return .{
        s.x[0] * a.xx + s.x[1] * a.yx, s.x[0] * a.xy + s.x[1] * a.yy, s.x[0] * a.dx + s.x[1] * a.dy + s.x[2],
        s.y[0] * a.xx + s.y[1] * a.yx, s.y[0] * a.xy + s.y[1] * a.yy, s.y[0] * a.dx + s.y[1] * a.dy + s.y[2],
    };
}

/// The uniform scale and the angle a `Pose` gives a sprite: sqrt|det| and atan2(yx, xx). A vertex-less sprite is a
/// scaled, rotated quad, so shear and mirroring are not drawn; the position still follows the full pose.
pub fn sizeAndAngle(m: Pose) struct { scale: f32, angle: f32 } {
    const det = m[0] * m[4] - m[1] * m[3];
    return .{ .scale = @sqrt(@abs(det)), .angle = std.math.atan2(m[3], m[0]) };
}

/// Writes `in` placed by `m` into `out` (same length) and returns false when the pose collapses every sprite.
pub fn place(out: []host.gpu.ParticleInstance, in: []const host.gpu.ParticleInstance, m: Pose) bool {
    std.debug.assert(out.len == in.len);
    const sa = sizeAndAngle(m);
    if (!(sa.scale > 1e-9) or !std.math.isFinite(sa.scale)) return false;
    for (in, out) |p, *o| {
        o.* = p;
        o.x = m[0] * p.x + m[1] * p.y + m[2];
        o.y = m[3] * p.x + m[4] * p.y + m[5];
        o.scale = p.scale * sa.scale;
        o.scale_y = p.scale_y * sa.scale;
        o.rotation = p.rotation + sa.angle;
    }
    return true;
}

test "compose with no slot is the affine; a slot translates after it" {
    const a: draw.Affine = .{ .xx = 2, .xy = 0, .yx = 0, .yy = 2, .dx = 10, .dy = 20 };
    try std.testing.expectEqual(Pose{ 2, 0, 10, 0, 2, 20 }, compose(a, null));
    var s: draw.PaintEntry = .{};
    s.x[2] = 5;
    s.y[2] = -4;
    try std.testing.expectEqual(Pose{ 2, 0, 15, 0, 2, 16 }, compose(a, s));
}

test "place scales, rotates the angle and moves the anchor" {
    const in = [_]host.gpu.ParticleInstance{.{ .x = 1, .y = 0, .scale = 0.5, .rotation = 0.25, .region = 0, .scale_y = -0.5 }};
    var out: [1]host.gpu.ParticleInstance = undefined;
    // A quarter turn, doubled: (x, y) -> (-2y, 2x).
    try std.testing.expect(place(&out, &in, .{ 0, -2, 0, 2, 0, 0 }));
    try std.testing.expectApproxEqAbs(@as(f32, 0), out[0].x, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 2), out[0].y, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 1), out[0].scale, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, -1), out[0].scale_y, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.25 + std.math.pi / 2.0), out[0].rotation, 1e-5);
    try std.testing.expect(!place(&out, &in, .{ 0, 0, 3, 0, 0, 4 }));
}
