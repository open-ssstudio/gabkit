const std = @import("std");
const Shake = @import("gk_ui_policy").shake.Shake;
const Rng = @import("gk_rng").Rng;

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
