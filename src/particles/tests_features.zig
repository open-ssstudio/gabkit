//! Tests of the 0.2.1 particle features: stretch, separate axes, built-in shapes, the system time scale and the stateless mode.
const std = @import("std");
const p = @import("root.zig");

const testing = std.testing;
const Effect = p.Effect;
const System = p.System;
const Instance = p.Instance;

fn near(expected: f32, actual: f32, tol: f32) !void {
    try testing.expectApproxEqAbs(expected, actual, tol);
}

fn one(fx: *const Effect, seconds: f32) !Instance {
    var s = try System.init(testing.allocator, .{ .max_particles = 16, .max_emitters = 4 });
    defer s.deinit();
    _ = s.play(fx, .{ 0, 0 }, .{ .seed = 1 });
    var steps: usize = 0;
    while (@as(f32, @floatFromInt(steps)) / 64 < seconds) : (steps += 1) s.step(1.0 / 64.0);
    var out: [16]Instance = undefined;
    try testing.expectEqual(@as(usize, 1), s.emit(&out));
    return out[0];
}

const burst_one: p.Emission = .{ .bursts = &.{.{ .count = 1 }} };

test "a plain effect keeps a square, sprite-less look: scale_y 1, no built-in" {
    const fx: Effect = .{ .emission = burst_one, .lifetime = .{ .constant = 2 } };
    const i = try one(&fx, 0.5);
    try testing.expectEqual(@as(f32, 1), i.scale_y);
    try testing.expectEqual(p.Builtin.none, i.builtin);
    try testing.expectEqual(Instance.no_region, i.region);
    try near(16, i.size, 1e-5);
}

test "start height and the separate size curves set the width and the height" {
    const fx: Effect = .{
        .emission = burst_one,
        .lifetime = .{ .constant = 2 },
        .size = .{ .constant = 20 },
        .size_y = .{ .constant = 10 },
        .over_lifetime = .{ .size_x = .{ .constant = 2 }, .size_y = .{ .curve = &.{ .{ 0, 1 }, .{ 1, 3 } } } },
    };
    const i = try one(&fx, 1);
    // Half way through its life: the width is 20 * 2, the height 10 * 2.
    try near(40, i.size, 1e-3);
    try near(20.0 / 40.0, i.scale_y, 1e-3);
}

test "size over lifetime still scales both axes" {
    const fx: Effect = .{
        .emission = burst_one,
        .lifetime = .{ .constant = 2 },
        .size = .{ .constant = 20 },
        .size_y = .{ .constant = 10 },
        .over_lifetime = .{ .size = .{ .constant = 0.5 }, .size_x = .{ .constant = 2 } },
    };
    const i = try one(&fx, 0.5);
    try near(20, i.size, 1e-4);
    try near(0.25, i.scale_y, 1e-4);
}

test "stretch turns the particle to its velocity and lengthens it by speed" {
    const base: Effect = .{
        .emission = burst_one,
        .lifetime = .{ .constant = 2 },
        .speed = .{ .constant = 100 },
        .size = .{ .constant = 8 },
        .renderer = .{ .stretch = .{ .length = 2, .speed = 0.1 } },
    };
    var right = base;
    right.shape = .{ .angle = 0 };
    const a = try one(&right, 0.25);
    try near(0, a.rotation, 1e-4);
    try near(8 * 2 + 100 * 0.1, a.size, 1e-3);
    try near(8.0 / 26.0, a.scale_y, 1e-4);

    var down = base;
    down.shape = .{ .angle = 90 };
    const b = try one(&down, 0.25);
    try near(std.math.pi / 2.0, b.rotation, 1e-4);

    // Gravity bends the path, and the streak follows it.
    var arc = base;
    arc.shape = .{ .angle = 0 };
    arc.gravity = .{ 0, 400 };
    const c = try one(&arc, 1);
    try testing.expect(c.rotation > 0.5);
    try testing.expect(c.size > a.size);
}

test "a particle at rest under stretch keeps its own rotation and length" {
    const fx: Effect = .{
        .emission = burst_one,
        .lifetime = .{ .constant = 2 },
        .rotation = .{ .constant = 90 },
        .size = .{ .constant = 8 },
        .renderer = .{ .stretch = .{ .length = 3, .speed = 1 } },
    };
    const i = try one(&fx, 0.5);
    try near(std.math.pi / 2.0, i.rotation, 1e-5);
    try near(24, i.size, 1e-4);
}

test "a built-in shape has no region and carries its kind and stroke" {
    const fx: Effect = .{ .emission = burst_one, .lifetime = .{ .constant = 2 }, .texture = .{ .builtin = .ring, .stroke = 0.3 } };
    const i = try one(&fx, 0.25);
    try testing.expectEqual(p.Builtin.ring, i.builtin);
    try testing.expectEqual(Instance.no_region, i.region);
    try near(0.3, i.stroke, 1e-6);
}

test "the system time scale slows, pauses and never reverses the simulation" {
    const fx: Effect = .{ .emission = burst_one, .lifetime = .{ .constant = 4 }, .speed = .{ .constant = 64 }, .shape = .{ .angle = 0 } };
    var s = try System.init(testing.allocator, .{ .max_particles = 8, .max_emitters = 2 });
    defer s.deinit();
    _ = s.play(&fx, .{ 0, 0 }, .{ .seed = 3 });
    var out: [8]Instance = undefined;
    for (0..64) |_| s.step(1.0 / 64.0);
    _ = s.emit(&out);
    try near(64, out[0].x, 1e-3);

    s.time_scale = 0.5;
    for (0..64) |_| s.step(1.0 / 64.0);
    _ = s.emit(&out);
    try near(96, out[0].x, 1e-3);

    for ([_]f32{ 0, -1, std.math.nan(f32) }) |k| {
        s.time_scale = k;
        for (0..64) |_| s.step(1.0 / 64.0);
        _ = s.emit(&out);
        try near(96, out[0].x, 1e-3);
    }
    s.time_scale = 1;
    for (0..64) |_| s.step(1.0 / 64.0);
    _ = s.emit(&out);
    try near(160, out[0].x, 1e-3);
}

test "validate takes the new fields and names the bad one" {
    var d: p.Diagnostic = .{};
    const frames = [_]u16{1};
    var fx: Effect = .{ .texture = .{ .builtin = .glow, .frames = &frames } };
    try testing.expectError(error.InvalidEffect, p.validate(&fx, .{ .diag = &d }));
    try testing.expectEqualStrings("texture: a built-in shape takes no frames or clip", d.message());
    fx = .{ .texture = .{ .builtin = .ring, .stroke = 1.5 } };
    try testing.expectError(error.InvalidEffect, p.validate(&fx, .{ .diag = &d }));
    fx = .{ .renderer = .{ .stretch = .{ .length = -1 } } };
    try testing.expectError(error.InvalidEffect, p.validate(&fx, .{ .diag = &d }));
    try testing.expectEqualStrings("renderer.stretch.length: is below its minimum", d.message());
    fx = .{ .size_y = .{ .constant = -2 } };
    try testing.expectError(error.InvalidEffect, p.validate(&fx, .{ .diag = &d }));
    fx = .{ .size_y = .{ .range = .{ 2, 4 } }, .over_lifetime = .{ .size_x = .{ .constant = 1 } }, .renderer = .{ .stretch = .{} }, .texture = .{ .builtin = .comet } };
    try p.validate(&fx, .{});
}

// Stateless mode -------------------------------------------------------------------------------------------

const stream: Effect = .{
    .looping = true,
    .duration = 1,
    .lifetime = .{ .range = .{ 0.6, 1 } },
    .speed = .{ .range = .{ 40, 120 } },
    .size = .{ .range = .{ 4, 10 } },
    .gravity = .{ 0, 200 },
    .drag = 0.5,
    .emission = .{ .rate = 20, .bursts = &.{.{ .time = 0.25, .count = 3, .count_max = 6, .cycles = 3, .interval = 0.2 }} },
    .shape = .{ .kind = .circle, .radius = 6, .spread = 40 },
    .over_lifetime = .{ .size = .{ .curve = &.{ .{ 0, 1 }, .{ 1, 0.2 } } }, .alpha = .{ .curve = &.{ .{ 0, 1 }, .{ 1, 0 } } } },
};

test "a still at one time is identical however the time was reached" {
    var a: [256]Instance = undefined;
    var b: [256]Instance = undefined;
    var scratch: [256]Instance = undefined;
    const o: p.stateless.Options = .{ .seed = 77, .at = .{ 100, 50 } };
    const n = p.stateless.emit(&stream, o, 3.37, &a);
    try testing.expect(n > 10);
    // Ask for other moments in between, forward and backward.
    for ([_]f64{ 0.1, 9.5, 3.36, 0, 3.4 }) |t| _ = p.stateless.emit(&stream, o, t, &scratch);
    const m = p.stateless.emit(&stream, o, 3.37, &b);
    try testing.expectEqual(n, m);
    try testing.expectEqualDeep(a[0..n], b[0..m]);
}

test "another seed gives another picture, and a copy of the effect gives the same one" {
    var a: [256]Instance = undefined;
    var b: [256]Instance = undefined;
    const n = p.stateless.emit(&stream, .{ .seed = 1 }, 2.2, &a);
    const m = p.stateless.emit(&stream, .{ .seed = 2 }, 2.2, &b);
    try testing.expect(n > 0 and m > 0);
    var differ = n != m;
    for (a[0..@min(n, m)], b[0..@min(n, m)]) |x, y| differ = differ or x.x != y.x or x.y != y.y;
    try testing.expect(differ);
    const copy = stream;
    var c: [256]Instance = undefined;
    const k = p.stateless.emit(&copy, .{ .seed = 1 }, 2.2, &c);
    try testing.expectEqualDeep(a[0..n], c[0..k]);
}

test "stateless emission counts: rate particles alive in a window, bursts at their time" {
    const rate: Effect = .{ .looping = true, .duration = 1, .lifetime = .{ .constant = 1 }, .emission = .{ .rate = 10 } };
    var out: [64]Instance = undefined;
    // Emitted at k / 10: those born in (3.55 - 1, 3.55] are alive, ten of them.
    try testing.expectEqual(@as(usize, 10), p.stateless.emit(&rate, .{}, 3.55, &out));
    try testing.expectEqual(@as(usize, 0), p.stateless.emit(&rate, .{}, -0.5, &out));
    try testing.expectEqual(@as(usize, 1), p.stateless.emit(&rate, .{}, 0.05, &out));

    const burst: Effect = .{ .duration = 1, .lifetime = .{ .constant = 1 }, .emission = .{ .bursts = &.{.{ .time = 0.5, .count = 5 }} } };
    try testing.expectEqual(@as(usize, 0), p.stateless.emit(&burst, .{}, 0.4, &out));
    try testing.expectEqual(@as(usize, 5), p.stateless.emit(&burst, .{}, 0.75, &out));
    try testing.expectEqual(@as(usize, 5), p.stateless.emit(&burst, .{}, 1.49, &out));
    try testing.expectEqual(@as(usize, 0), p.stateless.emit(&burst, .{}, 1.6, &out));
    // A non-looping effect does not start another cycle.
    try testing.expectEqual(@as(usize, 0), p.stateless.emit(&burst, .{}, 2.75, &out));

    const delayed: Effect = .{ .start_delay = 2, .duration = 1, .lifetime = .{ .constant = 1 }, .emission = .{ .bursts = &.{.{ .count = 2 }} } };
    try testing.expectEqual(@as(usize, 0), p.stateless.emit(&delayed, .{}, 1.9, &out));
    try testing.expectEqual(@as(usize, 2), p.stateless.emit(&delayed, .{}, 2.5, &out));
}

test "a stateless particle follows the documented integration" {
    // No randomness: speed 100 to the right, gravity 200 down, lifetime 2. After one second at 60 steps per second:
    // x = 100, y = g * dt^2 * n (n + 1) / 2.
    const fx: Effect = .{ .duration = 1, .lifetime = .{ .constant = 2 }, .speed = .{ .constant = 100 }, .gravity = .{ 0, 200 }, .shape = .{ .angle = 0 }, .emission = .{ .bursts = &.{.{ .count = 1 }} } };
    var out: [2]Instance = undefined;
    try testing.expectEqual(@as(usize, 1), p.stateless.emit(&fx, .{ .at = .{ 10, 20 } }, 1, &out));
    try near(110, out[0].x, 1e-2);
    try near(20 + 200.0 / 3600.0 * 60.0 * 61.0 / 2.0, out[0].y, 1e-2);
    // A time that is not a whole number of steps still lands where the path says.
    _ = p.stateless.emit(&fx, .{ .at = .{ 10, 20 } }, 0.5, &out);
    try near(60, out[0].x, 1e-2);
}

test "stateless honours tint and youngest_first, and a full buffer keeps the youngest" {
    var fx = stream;
    fx.renderer.sort = .youngest_first;
    var a: [256]Instance = undefined;
    var b: [256]Instance = undefined;
    const n = p.stateless.emit(&stream, .{ .seed = 5 }, 1.9, &a);
    const m = p.stateless.emit(&fx, .{ .seed = 5 }, 1.9, &b);
    try testing.expectEqual(n, m);
    for (a[0..n], 0..) |inst, i| try testing.expectEqualDeep(inst, b[n - 1 - i]);

    const tinted = p.stateless.emit(&stream, .{ .seed = 5, .tint = .{ 0.5, 1, 1, 1 } }, 1.9, &b);
    try testing.expectEqual(n, tinted);
    try near(a[0].color[0] * 0.5, b[0].color[0], 1e-6);

    // Three slots: the three youngest, oldest first (and newest first for youngest_first).
    var few: [3]Instance = undefined;
    try testing.expectEqual(@as(usize, 3), p.stateless.emit(&stream, .{ .seed = 5 }, 1.9, &few));
    try testing.expectEqualDeep(a[n - 3 .. n], few[0..3]);
    var few_young: [3]Instance = undefined;
    try testing.expectEqual(@as(usize, 3), p.stateless.emit(&fx, .{ .seed = 5 }, 1.9, &few_young));
    for (few_young, 0..) |inst, i| try testing.expectEqualDeep(a[n - 1 - i], inst);
}

test "a full buffer drops the oldest particles of a rate stream" {
    // Speed 100 to the right, ten a second, a second of life: at 3.55 the youngest three were born at 3.5, 3.4 and 3.3.
    const fx: Effect = .{ .looping = true, .duration = 1, .lifetime = .{ .constant = 1 }, .speed = .{ .constant = 100 }, .shape = .{ .angle = 0 }, .emission = .{ .rate = 10 } };
    var out: [3]Instance = undefined;
    try testing.expectEqual(@as(usize, 3), p.stateless.emit(&fx, .{}, 3.55, &out));
    try near(25, out[0].x, 0.05);
    try near(15, out[1].x, 0.05);
    try near(5, out[2].x, 0.05);
    var young = fx;
    young.renderer.sort = .youngest_first;
    try testing.expectEqual(@as(usize, 3), p.stateless.emit(&young, .{}, 3.55, &out));
    try near(5, out[0].x, 0.05);
    try near(25, out[2].x, 0.05);
}

test "a time that is not finite gives nothing, and a huge one neither panics nor loops" {
    var out: [8]Instance = undefined;
    const looping: Effect = .{ .looping = true, .duration = 0.5, .lifetime = .{ .constant = 1 }, .emission = .{ .rate = 4, .bursts = &.{.{ .time = 0.1, .count = 2, .cycles = 0, .interval = 0.05 }} } };
    for ([_]f64{ std.math.nan(f64), std.math.inf(f64), -std.math.inf(f64), -1 }) |t| try testing.expectEqual(@as(usize, 0), p.stateless.emit(&looping, .{}, t, &out));
    for ([_]f64{ 1e15, 1e300, std.math.floatMax(f64), 9.007199254740993e15 }) |t| _ = p.stateless.emit(&looping, .{}, t, &out);
    // A tiny cycle and interval with a huge time still end.
    const tiny: Effect = .{ .looping = true, .duration = 1e-9, .lifetime = .{ .constant = 1 }, .emission = .{ .rate = 1e5, .bursts = &.{.{ .count = 1, .cycles = 0, .interval = 1e-12 }} } };
    _ = p.stateless.emit(&tiny, .{}, 1e300, &out);
    _ = p.stateless.emit(&tiny, .{}, 5, &out);
}

test "a heavy call is bounded and still a pure function of its inputs" {
    const heavy: Effect = .{ .looping = true, .duration = 1, .lifetime = .{ .constant = 100 }, .speed = .{ .constant = 50 }, .gravity = .{ 0, 10 }, .emission = .{ .rate = 100_000 } };
    const out = try testing.allocator.alloc(Instance, 70_000);
    defer testing.allocator.free(out);
    const again = try testing.allocator.alloc(Instance, 70_000);
    defer testing.allocator.free(again);
    const n = p.stateless.emit(&heavy, .{ .seed = 9 }, 50, out);
    try testing.expect(n > 0 and n <= p.stateless.max_candidates);
    try testing.expectEqual(n, p.stateless.emit(&heavy, .{ .seed = 9 }, 50, again));
    try testing.expectEqualDeep(out[0..n], again[0..n]);
    // A looping effect whose particles outlive thousands of cycles walks a bounded number of them.
    const cycles: Effect = .{ .looping = true, .duration = 0.01, .lifetime = .{ .constant = 100 }, .emission = .{ .rate = 100 } };
    _ = p.stateless.emit(&cycles, .{}, 50, out);
}

test "a start height draws once from the stream, whatever the sampled size" {
    const base: Effect = .{ .emission = burst_one, .lifetime = .{ .constant = 2 }, .rotation = .{ .range = .{ 0, 360 } }, .size_y = .{ .constant = 5 } };
    var zero = base;
    zero.size = .{ .constant = 0 };
    var ten = base;
    ten.size = .{ .constant = 10 };
    const a = try one(&zero, 0.25);
    const b = try one(&ten, 0.25);
    try near(a.rotation, b.rotation, 1e-6);
    try near(0.5, b.scale_y, 1e-5);
}

test "an infinite time scale or step pauses the system" {
    const fx: Effect = .{ .emission = burst_one, .lifetime = .{ .constant = 4 }, .speed = .{ .constant = 64 }, .shape = .{ .angle = 0 } };
    var s = try System.init(testing.allocator, .{ .max_particles = 8, .max_emitters = 2 });
    defer s.deinit();
    _ = s.play(&fx, .{ 0, 0 }, .{ .seed = 3 });
    var out: [8]Instance = undefined;
    s.step(1.0 / 64.0);
    s.time_scale = std.math.inf(f32);
    s.step(1);
    s.time_scale = 1;
    s.step(std.math.inf(f32));
    _ = s.emit(&out);
    try near(1, out[0].x, 1e-3);
}

test "burst and rate counters above 2^53 end, including the zero-count burst that hung" {
    var out: [8]Instance = undefined;
    // 2e4 s into a 3e4 s cycle with a burst every 1e-12 s: the fire index is about 2e16, past what a float counter can step.
    const burst: Effect = .{ .duration = 3e4, .lifetime = .{ .constant = 1 }, .emission = .{ .bursts = &.{.{ .count = 0, .cycles = 0, .interval = 1e-12 }} } };
    try testing.expectEqual(@as(usize, 0), p.stateless.emit(&burst, .{}, 2e4, &out));
    // The same with particles: it ends and is repeatable.
    var live = burst;
    live.emission = .{ .bursts = &.{.{ .count = 2, .cycles = 0, .interval = 1e-12 }} };
    const n = p.stateless.emit(&live, .{}, 2e4, &out);
    try testing.expectEqual(n, p.stateless.emit(&live, .{}, 2e4, &out));
    // A rate stream whose emission index passes 2^53.
    const rate: Effect = .{ .duration = 1e12, .lifetime = .{ .constant = 1 }, .emission = .{ .rate = 1e5 } };
    _ = p.stateless.emit(&rate, .{}, 9.9e11, &out);
    // A tiny duration with a time past 2^53 cycles.
    const tiny: Effect = .{ .looping = true, .duration = 1e-6, .lifetime = .{ .constant = 1 }, .emission = .{ .rate = 10, .bursts = &.{.{ .count = 1 }} } };
    _ = p.stateless.emit(&tiny, .{}, 1e12, &out);
    _ = p.stateless.emit(&tiny, .{}, 1e12, &out);
}
