const std = @import("std");
const anim = @import("gk_anim");
const p = @import("root.zig");
const value = @import("value.zig");

const testing = std.testing;
const Effect = p.Effect;
const System = p.System;
const Instance = p.Instance;

const dt64: f32 = 1.0 / 64.0;

fn newSystem(max_particles: u32, max_emitters: u32) !System {
    return System.init(testing.allocator, .{ .max_particles = max_particles, .max_emitters = max_emitters });
}

fn run(s: *System, steps: usize, dt: f32) void {
    for (0..steps) |_| s.step(dt);
}

fn near(expected: f32, actual: f32, tol: f32) !void {
    try testing.expect(@abs(expected - actual) <= tol);
}

fn fakeSet() anim.SpriteSet {
    const S = struct {
        const regions: [8]anim.Region = @splat(.{ .page = 0, .x = 0, .y = 0, .w = 8, .h = 8, .trim_x = 0, .trim_y = 0, .source_w = 8, .source_h = 8, .pivot_x = 4, .pivot_y = 4 });
        const clips = [_]anim.Clip{.{ .first_frame = 0, .total_ms = 200, .loop_mode = 0, .cycle_events = 0, .id = 0, .frame_count = 2 }};
        const frames = [_]anim.Frame{
            .{ .duration_ms = 100, .first_event = 0, .event_count = 0, .region = 4 },
            .{ .duration_ms = 100, .first_event = 0, .event_count = 0, .region = 5 },
        };
        const names = [_]anim.Name{.{ .offset = 0, .len = 5 }};
    };
    return .{
        .pages = &.{},
        .regions = &S.regions,
        .clips = &S.clips,
        .frames = &S.frames,
        .events = &.{},
        .clip_names = &S.names,
        .event_names = &.{},
        .strings = "pulse",
    };
}

// Values ------------------------------------------------------------------------------------------------------

test "scalar kinds evaluate at known times" {
    const keys = [_]p.Key{ .{ 0, 1 }, .{ 0.5, 3 }, .{ 1, 0 } };
    const c: p.Scalar = .{ .curve = &keys };
    try near(1, c.sample(0, 0), 1e-6);
    try near(2, c.sample(0.25, 0), 1e-6);
    try near(3, c.sample(0.5, 0), 1e-6);
    try near(1.5, c.sample(0.75, 0), 1e-6);
    try near(0, c.sample(1, 0), 1e-6);
    try near(0, c.sample(2, 0), 1e-6);
    const eased: p.Scalar = .{ .eased = .{ .ease = .in_quad, .keys = &.{ .{ 0, 0 }, .{ 1, 10 } } } };
    try near(2.5, eased.sample(0.5, 0), 1e-5);
    const r: p.Scalar = .{ .range = .{ 80, 140 } };
    try near(80, r.sample(0, 0), 1e-6);
    try near(110, r.sample(0, 0.5), 1e-5);
    try near(7, (p.Scalar{ .constant = 7 }).sample(0.3, 0.9), 1e-6);
}

test "gradient and colour ranges" {
    const g: p.ColorValue = .{ .gradient = &.{ .{ 0, 1, 0, 0, 1 }, .{ 1, 0, 0, 1, 0 } } };
    const mid = g.sample(0.5, 0);
    try near(0.5, mid[0], 1e-6);
    try near(0.5, mid[2], 1e-6);
    try near(0.5, mid[3], 1e-6);
    try near(1, g.sample(-1, 0)[0], 1e-6);
    try near(1, g.sample(2, 0)[2], 1e-6);
    const r: p.ColorValue = .{ .range = .{ .{ 0, 0, 0, 1 }, .{ 1, 1, 1, 1 } } };
    try near(0.25, r.sample(0, 0.25)[1], 1e-6);
}

test "per-particle hash is stable and in range" {
    try testing.expectEqual(value.hash01(5, 1), value.hash01(5, 1));
    try testing.expect(value.hash01(5, 1) != value.hash01(5, 2));
    for (0..1000) |i| {
        const h = value.hash01(@intCast(i), 3);
        try testing.expect(h >= 0 and h < 1);
    }
}

// Validation --------------------------------------------------------------------------------------------------

fn expectInvalid(fx: Effect, opts: p.ValidateOptions, prefix: []const u8) !void {
    var d: p.Diagnostic = .{};
    var o = opts;
    o.diag = &d;
    try testing.expectError(error.InvalidEffect, p.validate(&fx, o));
    if (!std.mem.startsWith(u8, d.message(), prefix)) {
        std.debug.print("expected '{s}...', got '{s}'\n", .{ prefix, d.message() });
        return error.WrongField;
    }
}

test "validate accepts defaults and names the failing field" {
    const ok: Effect = .{};
    try p.validate(&ok, .{});
    comptime p.validate(&ok, .{}) catch unreachable;

    try expectInvalid(.{ .duration = 0 }, .{}, "duration:");
    try expectInvalid(.{ .lifetime = .{ .range = .{ 2, 1 } } }, .{}, "lifetime:");
    try expectInvalid(.{ .lifetime = .{ .constant = 0 } }, .{}, "lifetime:");
    try expectInvalid(.{ .max_particles = 0 }, .{}, "max_particles:");
    try expectInvalid(.{ .drag = -1 }, .{}, "drag:");
    try expectInvalid(.{ .gravity = .{ std.math.inf(f32), 0 } }, .{}, "gravity:");
    try expectInvalid(.{ .over_lifetime = .{ .size = .{ .curve = &.{ .{ 0, 1 }, .{ 0, 2 } } } } }, .{}, "over_lifetime.size: curve keys must ascend");
    try expectInvalid(.{ .over_lifetime = .{ .color = .{ .gradient = &.{} } } }, .{}, "over_lifetime.color:");
    try expectInvalid(.{ .emission = .{ .bursts = &.{ .{}, .{ .count = 5, .count_max = 2 } } } }, .{}, "emission.bursts[1]:");
    try expectInvalid(.{ .emission = .{ .bursts = &.{.{ .cycles = 3, .interval = 0 }} } }, .{}, "emission.bursts[0]:");
    try expectInvalid(.{ .shape = .{ .kind = .circle, .arc = 0 } }, .{}, "shape.arc:");
    try expectInvalid(.{ .shape = .{ .radius = -3 } }, .{}, "shape.radius:");
    try expectInvalid(.{ .texture = .{ .frames = &.{1}, .clip = "pulse" } }, .{}, "texture:");
    try expectInvalid(.{ .texture = .{ .play = .fps, .fps = 0 } }, .{}, "texture.fps:");

    const bad_child: Effect = .{ .duration = -1 };
    try expectInvalid(.{ .sub_emitters = .{ .on_death = &.{.{ .effect = bad_child }} } }, .{}, "sub_emitters.on_death[0].effect.duration:");

    const l3: Effect = .{};
    const l2: Effect = .{ .sub_emitters = .{ .on_birth = &.{.{ .effect = l3 }} } };
    const l1: Effect = .{ .sub_emitters = .{ .on_birth = &.{.{ .effect = l2 }} } };
    const l0: Effect = .{ .sub_emitters = .{ .on_death = &.{.{ .effect = l1 }} } };
    try p.validate(&l0, .{});
    const too_deep: Effect = .{ .sub_emitters = .{ .on_death = &.{.{ .effect = l0 }} } };
    try expectInvalid(too_deep, .{}, "sub_emitters.on_death[0].effect.sub_emitters.on_death[0].effect.sub_emitters.on_birth[0].effect.sub_emitters");
}

test "validate checks sprite ids and clip names against a set" {
    const set = fakeSet();
    const o: p.ValidateOptions = .{ .sprites = set };
    try p.validate(&.{ .texture = .{ .frames = &.{ 0, 7 } } }, o);
    try p.validate(&.{ .texture = .{ .clip = "pulse" } }, o);
    try expectInvalid(.{ .texture = .{ .frames = &.{8} } }, o, "texture.frames:");
    try expectInvalid(.{ .texture = .{ .clip = "missing" } }, o, "texture.clip:");
}

// Loading -----------------------------------------------------------------------------------------------------

test "load parses ZON and reports line, column and field names" {
    var report: std.Io.Writer.Allocating = .init(testing.allocator);
    defer report.deinit();
    const good = try p.load(testing.allocator, "good.zon", ".{ .duration = 2, .speed = .{ .range = .{ 80, 140 } } }", &report.writer, .{});
    defer good.deinit(testing.allocator);
    try testing.expectEqual(@as(f32, 2), good.effect.duration);
    try testing.expectEqual(@as(f32, 140), good.effect.speed.range[1]);
    try testing.expectEqual(@as(usize, 0), report.written().len);

    // A misspelt field: line 3, column 5.
    try testing.expectError(error.ParseZon, p.load(testing.allocator, "typo.zon", ".{\n    .duration = 1,\n    .durration = 2,\n}", &report.writer, .{}));
    try testing.expect(std.mem.indexOf(u8, report.written(), "typo.zon:3:") != null);
    report.writer.end = 0;

    // A value of the wrong type, and a syntax error.
    try testing.expectError(error.ParseZon, p.load(testing.allocator, "type.zon", ".{ .looping = 3 }", &report.writer, .{}));
    try testing.expect(std.mem.startsWith(u8, report.written(), "type.zon:1:"));
    report.writer.end = 0;
    try testing.expectError(error.ParseZon, p.load(testing.allocator, "syntax.zon", ".{ .duration = ", &report.writer, .{}));
    try testing.expect(std.mem.startsWith(u8, report.written(), "syntax.zon:1:"));
    report.writer.end = 0;

    // Valid ZON, invalid effect: the field is named.
    try testing.expectError(error.InvalidEffect, p.load(testing.allocator, "bad.zon", ".{ .over_lifetime = .{ .size = .{ .curve = .{ .{ 0.5, 1 }, .{ 0.2, 0 } } } } }", &report.writer, .{}));
    try testing.expect(std.mem.indexOf(u8, report.written(), "bad.zon: error: over_lifetime.size: curve keys must ascend") != null);
}

// Emission ----------------------------------------------------------------------------------------------------

test "rate emission is exact over fixed steps" {
    // 32 per second at 1/64 s: exactly one particle every second step.
    const fx: Effect = .{ .duration = 1, .emission = .{ .rate = 32 }, .lifetime = .{ .constant = 10 } };
    var s = try newSystem(256, 4);
    defer s.deinit();
    _ = s.play(&fx, .{ 0, 0 }, .{});
    for (1..65) |i| {
        s.step(dt64);
        try testing.expectEqual(i / 2, s.count());
    }
    run(&s, 64, dt64);
    try testing.expectEqual(@as(usize, 32), s.count());

    // 60 per second at 1/60 s (an inexact step): exactly 60 over the one-second cycle.
    var t = try newSystem(256, 4);
    defer t.deinit();
    const fx60: Effect = .{ .duration = 1, .emission = .{ .rate = 60 }, .lifetime = .{ .constant = 10 } };
    _ = t.play(&fx60, .{ 0, 0 }, .{});
    run(&t, 90, 1.0 / 60.0);
    try testing.expectEqual(@as(usize, 60), t.count());
}

test "bursts fire at their time, with cycles and intervals" {
    const fx: Effect = .{ .lifetime = .{ .constant = 10 }, .emission = .{ .bursts = &.{
        .{ .time = 0.25, .count = 5 },
        .{ .time = 0.5, .count = 2, .cycles = 3, .interval = 0.125 },
    } } };
    var s = try newSystem(256, 4);
    defer s.deinit();
    _ = s.play(&fx, .{ 0, 0 }, .{});
    // t = 0.25 is the start of step 16 (the 17th call), 0.5 of step 32, 0.625 of 40, 0.75 of 48.
    const expected = [_]struct { calls: usize, count: usize }{ .{ .calls = 16, .count = 0 }, .{ .calls = 17, .count = 5 }, .{ .calls = 32, .count = 5 }, .{ .calls = 33, .count = 7 }, .{ .calls = 41, .count = 9 }, .{ .calls = 49, .count = 11 }, .{ .calls = 80, .count = 11 } };
    var calls: usize = 0;
    for (expected) |e| {
        while (calls < e.calls) : (calls += 1) s.step(dt64);
        try testing.expectEqual(e.count, s.count());
    }

    // cycles = 0 repeats until the cycle ends: 0.5, 0.625, 0.75, 0.875.
    const endless: Effect = .{ .lifetime = .{ .constant = 10 }, .emission = .{ .bursts = &.{.{ .time = 0.5, .cycles = 0, .interval = 0.125 }} } };
    var t = try newSystem(256, 4);
    defer t.deinit();
    _ = t.play(&endless, .{ 0, 0 }, .{});
    run(&t, 128, dt64);
    try testing.expectEqual(@as(usize, 4), t.count());

    // A random count stays inside its range.
    const ranged: Effect = .{ .lifetime = .{ .constant = 10 }, .emission = .{ .bursts = &.{.{ .count = 3, .count_max = 6 }} } };
    for (0..20) |seed| {
        var u = try newSystem(64, 2);
        defer u.deinit();
        _ = u.play(&ranged, .{ 0, 0 }, .{ .seed = seed });
        u.step(dt64);
        try testing.expect(u.count() >= 3 and u.count() <= 6);
    }
}

test "a looping effect repeats its bursts; a one-shot ends and frees its emitter" {
    const looping: Effect = .{ .duration = 0.5, .looping = true, .lifetime = .{ .constant = 0.1 }, .emission = .{ .bursts = &.{.{ .count = 1 }} } };
    var s = try newSystem(64, 4);
    defer s.deinit();
    const h = s.play(&looping, .{ 0, 0 }, .{});
    run(&s, 128, dt64);
    try testing.expectEqual(@as(u64, 4), s.stats.spawned);
    try testing.expect(s.alive(h));
    s.stop(h, .{});
    run(&s, 16, dt64);
    try testing.expectEqual(@as(usize, 0), s.count());
    try testing.expect(!s.alive(h));

    const once: Effect = .{ .duration = 0.5, .lifetime = .{ .constant = 0.25 }, .emission = .{ .rate = 64 } };
    const g = s.play(&once, .{ 0, 0 }, .{});
    run(&s, 32, dt64);
    try testing.expect(s.alive(g));
    run(&s, 16, dt64);
    try testing.expectEqual(@as(usize, 0), s.count());
    try testing.expect(!s.alive(g));
    try testing.expectEqual(@as(u32, 0), s.emitterCount());
    try testing.expectEqual(@as(u64, 32), s.stats.spawned - 4);
}

test "start delay holds emission back" {
    const fx: Effect = .{ .start_delay = 0.5, .lifetime = .{ .constant = 10 }, .emission = .{ .bursts = &.{.{ .count = 3 }} } };
    var s = try newSystem(16, 2);
    defer s.deinit();
    _ = s.play(&fx, .{ 0, 0 }, .{});
    run(&s, 32, dt64);
    try testing.expectEqual(@as(usize, 0), s.count());
    run(&s, 2, dt64);
    try testing.expectEqual(@as(usize, 3), s.count());
}

// Shapes ------------------------------------------------------------------------------------------------------

fn burstOf(shape: p.Shape, speed: f32) Effect {
    return .{
        .lifetime = .{ .constant = 10 },
        .speed = .{ .constant = speed },
        .shape = shape,
        .emission = .{ .bursts = &.{.{ .count = 1500 }} },
        .max_particles = 2000,
    };
}

test "circle spawns inside its radius and arc; edge spawns on the rim" {
    const fx = burstOf(.{ .kind = .circle, .radius = 50, .arc = 90, .angle = -90 }, 0);
    var s = try newSystem(2000, 2);
    defer s.deinit();
    _ = s.play(&fx, .{ 100, 200 }, .{});
    s.step(dt64);
    const out = try testing.allocator.alloc(Instance, 2000);
    defer testing.allocator.free(out);
    try testing.expectEqual(@as(usize, 1500), s.emit(out));
    var max_r: f32 = 0;
    for (out[0..1500]) |i| {
        const dx = i.x - 100;
        const dy = i.y - 200;
        const r = @sqrt(dx * dx + dy * dy);
        max_r = @max(max_r, r);
        try testing.expect(r <= 50.001);
        const deg = std.math.atan2(dy, dx) * 180 / std.math.pi;
        try testing.expect(deg >= -135.01 and deg <= -44.99);
    }
    try testing.expect(max_r > 45);

    const rim = burstOf(.{ .kind = .circle, .radius = 50, .edge = true }, 0);
    var t = try newSystem(2000, 2);
    defer t.deinit();
    _ = t.play(&rim, .{ 0, 0 }, .{});
    t.step(dt64);
    const n = t.emit(out);
    for (out[0..n]) |i| try near(50, @sqrt(i.x * i.x + i.y * i.y), 0.01);
}

test "rectangle edge spawns on the outline" {
    const outline = burstOf(.{ .kind = .rectangle, .size = .{ 80, 20 }, .edge = true }, 0);
    const out = try testing.allocator.alloc(Instance, 2000);
    defer testing.allocator.free(out);
    var s = try newSystem(2000, 2);
    defer s.deinit();
    _ = s.play(&outline, .{ 0, 0 }, .{});
    s.step(dt64);
    const n = s.emit(out);
    try testing.expect(n > 100);
    var sides: [4]u32 = @splat(0);
    for (out[0..n]) |i| {
        const on_x = @abs(@abs(i.x) - 40) < 0.001 and @abs(i.y) <= 10.001;
        const on_y = @abs(@abs(i.y) - 10) < 0.001 and @abs(i.x) <= 40.001;
        try testing.expect(on_x or on_y);
        if (on_y) sides[if (i.y < 0) 0 else 2] += 1 else sides[if (i.x > 0) 1 else 3] += 1;
    }
    // The long sides carry about four times the points of the short ones.
    try testing.expect(sides[0] > sides[1] * 2 and sides[2] > sides[3] * 2 and sides[1] > 0 and sides[3] > 0);
}

test "rectangle and line spawn inside their extent" {
    const rect = burstOf(.{ .kind = .rectangle, .size = .{ 80, 20 } }, 0);
    const line = burstOf(.{ .kind = .line, .length = 60 }, 0);
    const out = try testing.allocator.alloc(Instance, 2000);
    defer testing.allocator.free(out);
    for ([_]*const Effect{ &rect, &line }, 0..) |fx, which| {
        var s = try newSystem(2000, 2);
        defer s.deinit();
        _ = s.play(fx, .{ 0, 0 }, .{});
        s.step(dt64);
        const n = s.emit(out);
        var max_x: f32 = 0;
        var max_y: f32 = 0;
        for (out[0..n]) |i| {
            max_x = @max(max_x, @abs(i.x));
            max_y = @max(max_y, @abs(i.y));
        }
        if (which == 0) {
            try testing.expect(max_x <= 40 and max_x > 35 and max_y <= 10 and max_y > 8);
        } else {
            try testing.expect(max_x <= 30 and max_x > 27);
            try testing.expectEqual(@as(f32, 0), max_y);
        }
    }
}

test "direction follows angle and spread; random direction covers every side" {
    // After one step a particle sits at direction * speed * dt.
    const cone = burstOf(.{ .angle = -90, .spread = 40 }, 640);
    const out = try testing.allocator.alloc(Instance, 2000);
    defer testing.allocator.free(out);
    var s = try newSystem(2000, 2);
    defer s.deinit();
    _ = s.play(&cone, .{ 0, 0 }, .{});
    s.step(dt64);
    var n = s.emit(out);
    var lo: f32 = 360;
    var hi: f32 = -360;
    for (out[0..n]) |i| {
        try near(10, @sqrt(i.x * i.x + i.y * i.y), 1e-3);
        const deg = std.math.atan2(i.y, i.x) * 180 / std.math.pi;
        lo = @min(lo, deg);
        hi = @max(hi, deg);
    }
    try testing.expect(lo >= -110.01 and hi <= -69.99 and lo < -105 and hi > -75);

    const omni = burstOf(.{ .random_direction = true }, 640);
    var t = try newSystem(2000, 2);
    defer t.deinit();
    _ = t.play(&omni, .{ 0, 0 }, .{});
    t.step(dt64);
    n = t.emit(out);
    var quadrants: [4]bool = @splat(false);
    for (out[0..n]) |i| quadrants[(@as(usize, @intFromBool(i.x < 0)) << 1) | @intFromBool(i.y < 0)] = true;
    try testing.expectEqualSlices(bool, &.{ true, true, true, true }, &quadrants);

    // A circle's particles fly outward.
    const ring = burstOf(.{ .kind = .circle, .radius = 40, .edge = true }, 640);
    var u = try newSystem(2000, 2);
    defer u.deinit();
    _ = u.play(&ring, .{ 0, 0 }, .{});
    u.step(dt64);
    n = u.emit(out);
    for (out[0..n]) |i| try near(50, @sqrt(i.x * i.x + i.y * i.y), 0.01);
}

// Over lifetime -----------------------------------------------------------------------------------------------

test "size, alpha and colour over lifetime read their curves at the particle's life" {
    const fx: Effect = .{
        .lifetime = .{ .constant = 1 },
        .size = .{ .constant = 10 },
        .emission = .{ .bursts = &.{.{}} },
        .over_lifetime = .{
            .size = .{ .curve = &.{ .{ 0, 1 }, .{ 1, 0 } } },
            .alpha = .{ .curve = &.{ .{ 0, 1 }, .{ 0.5, 1 }, .{ 1, 0 } } },
            .color = .{ .gradient = &.{ .{ 0, 1, 0, 0, 1 }, .{ 1, 0, 0, 1, 1 } } },
        },
    };
    var s = try newSystem(8, 2);
    defer s.deinit();
    _ = s.play(&fx, .{ 0, 0 }, .{});
    var out: [1]Instance = undefined;
    s.step(0.25); // age 0.25
    try testing.expectEqual(@as(usize, 1), s.emit(&out));
    try near(7.5, out[0].size, 1e-5);
    try near(1, out[0].color[3], 1e-6);
    try near(0.75, out[0].color[0], 1e-6);
    try near(0.25, out[0].color[2], 1e-6);
    s.step(0.5); // age 0.75
    _ = s.emit(&out);
    try near(2.5, out[0].size, 1e-5);
    try near(0.5, out[0].color[3], 1e-6);
}

test "velocity, radial and angular velocity over lifetime" {
    const fx: Effect = .{
        .lifetime = .{ .constant = 10 },
        .emission = .{ .bursts = &.{.{}} },
        .over_lifetime = .{ .velocity_x = .{ .constant = 64 }, .velocity_y = .{ .constant = -32 }, .angular_velocity = .{ .constant = 90 } },
    };
    var s = try newSystem(8, 2);
    defer s.deinit();
    _ = s.play(&fx, .{ 10, 10 }, .{});
    var out: [1]Instance = undefined;
    run(&s, 64, dt64);
    _ = s.emit(&out);
    try near(74, out[0].x, 1e-3);
    try near(-22, out[0].y, 1e-3);
    try near(std.math.pi / 2.0, out[0].rotation, 1e-4);

    const radial: Effect = .{
        .lifetime = .{ .constant = 10 },
        .emission = .{ .bursts = &.{.{ .count = 50 }} },
        .shape = .{ .kind = .circle, .radius = 20 },
        .over_lifetime = .{ .radial = .{ .constant = 64 } },
    };
    var t = try newSystem(64, 2);
    defer t.deinit();
    _ = t.play(&radial, .{ 0, 0 }, .{});
    var all: [50]Instance = undefined;
    t.step(dt64);
    const first = t.emit(&all);
    var before: [50]f32 = undefined;
    for (all[0..first], 0..) |i, k| before[k] = @sqrt(i.x * i.x + i.y * i.y);
    run(&t, 64, dt64);
    _ = t.emit(&all);
    // Each particle moved 64 px outward in the second; the emit order is stable between the two calls only
    // if no particle died, so compare the sorted radii.
    var after: [50]f32 = undefined;
    for (all[0..first], 0..) |i, k| after[k] = @sqrt(i.x * i.x + i.y * i.y);
    std.mem.sort(f32, &before, {}, std.sort.asc(f32));
    std.mem.sort(f32, &after, {}, std.sort.asc(f32));
    for (before, after) |b, a| try near(b + 64, a, 0.05);
}

test "gravity and drag follow the documented integration" {
    const fx: Effect = .{
        .lifetime = .{ .constant = 100 },
        .speed = .{ .constant = 100 },
        .shape = .{ .angle = 0 },
        .gravity = .{ 0, 200 },
        .drag = 0.5,
        .emission = .{ .bursts = &.{.{}} },
    };
    var s = try newSystem(8, 2);
    defer s.deinit();
    _ = s.play(&fx, .{ 0, 0 }, .{});
    var out: [1]Instance = undefined;
    var vx: f32 = 100;
    var vy: f32 = 0;
    var x: f32 = 0;
    var y: f32 = 0;
    for (0..200) |_| {
        s.step(dt64);
        vy += 200 * dt64;
        const k = @exp(-@as(f32, 0.5) * dt64);
        vx *= k;
        vy *= k;
        x += vx * dt64;
        y += vy * dt64;
    }
    _ = s.emit(&out);
    try near(x, out[0].x, 1e-3);
    try near(y, out[0].y, 1e-3);
}

test "scale multiplies sizes, speeds and shape dimensions; tint multiplies colour" {
    const fx: Effect = .{
        .lifetime = .{ .constant = 10 },
        .size = .{ .constant = 10 },
        .speed = .{ .constant = 64 },
        .shape = .{ .angle = 0 },
        .color = .{ .constant = .{ 1, 0.5, 1, 1 } },
        .emission = .{ .bursts = &.{.{}} },
    };
    var s = try newSystem(8, 2);
    defer s.deinit();
    _ = s.play(&fx, .{ 0, 0 }, .{ .scale = 2, .tint = .{ 0.5, 1, 1, 0.5 } });
    var out: [1]Instance = undefined;
    run(&s, 64, dt64);
    _ = s.emit(&out);
    try near(20, out[0].size, 1e-5);
    try near(128, out[0].x, 1e-3);
    try near(0.5, out[0].color[0], 1e-6);
    try near(0.5, out[0].color[1], 1e-6);
    try near(0.5, out[0].color[3], 1e-6);
}

test "local space follows the emitter, world space leaves particles behind" {
    var fx: Effect = .{ .lifetime = .{ .constant = 10 }, .emission = .{ .bursts = &.{.{}} }, .space = .local };
    var out: [1]Instance = undefined;
    var s = try newSystem(8, 4);
    defer s.deinit();
    const h = s.play(&fx, .{ 100, 100 }, .{});
    s.step(dt64);
    s.setPosition(h, .{ 150, 120 });
    _ = s.emit(&out);
    try near(150, out[0].x, 1e-4);
    try near(120, out[0].y, 1e-4);

    fx.space = .world;
    var t = try newSystem(8, 4);
    defer t.deinit();
    const g = t.play(&fx, .{ 100, 100 }, .{});
    t.step(dt64);
    t.setPosition(g, .{ 150, 120 });
    _ = t.emit(&out);
    try near(100, out[0].x, 1e-4);
}

// Lifetime and pools ------------------------------------------------------------------------------------------

test "particles end at their lifetime" {
    const fx: Effect = .{ .lifetime = .{ .constant = 0.5 }, .emission = .{ .bursts = &.{.{ .count = 10 }} } };
    var s = try newSystem(32, 2);
    defer s.deinit();
    _ = s.play(&fx, .{ 0, 0 }, .{});
    run(&s, 7, 1.0 / 16.0);
    try testing.expectEqual(@as(usize, 10), s.count());
    s.step(1.0 / 16.0);
    try testing.expectEqual(@as(usize, 0), s.count());
    try testing.expectEqual(@as(u64, 10), s.stats.died);
}

test "full pools drop new particles and emitters and count them" {
    const fx: Effect = .{ .lifetime = .{ .constant = 10 }, .emission = .{ .bursts = &.{.{ .count = 100 }} } };
    var s = try newSystem(8, 2);
    defer s.deinit();
    _ = s.play(&fx, .{ 0, 0 }, .{});
    s.step(dt64);
    try testing.expectEqual(@as(usize, 8), s.count());
    try testing.expectEqual(@as(u64, 92), s.stats.dropped);
    _ = s.play(&fx, .{ 0, 0 }, .{});
    try testing.expect(s.play(&fx, .{ 0, 0 }, .{}).isNone());
    try testing.expectEqual(@as(u64, 1), s.stats.emitters_dropped);

    // The effect's own cap, below the pool's.
    var capped = fx;
    capped.max_particles = 5;
    var t = try newSystem(64, 2);
    defer t.deinit();
    _ = t.play(&capped, .{ 0, 0 }, .{});
    t.step(dt64);
    try testing.expectEqual(@as(usize, 5), t.count());
}

test "handles carry a generation, so a reused slot does not answer to the old handle" {
    const fx: Effect = .{ .lifetime = .{ .constant = 10 }, .emission = .{ .rate = 10 }, .looping = true };
    var s = try newSystem(64, 1);
    defer s.deinit();
    const a = s.play(&fx, .{ 0, 0 }, .{});
    s.step(0.5);
    try testing.expect(s.count() > 0);
    s.stop(a, .{ .clear = true });
    try testing.expectEqual(@as(usize, 0), s.count());
    try testing.expect(!s.alive(a));
    const b = s.play(&fx, .{ 0, 0 }, .{});
    try testing.expectEqual(a.index, b.index);
    try testing.expect(a.generation != b.generation);
    try testing.expect(s.alive(b));
    s.stop(a, .{ .clear = true }); // stale: ignored
    try testing.expect(s.alive(b));
    s.setPosition(a, .{ 5, 5 });
}

test "stop without clear lets particles finish" {
    const fx: Effect = .{ .lifetime = .{ .constant = 0.5 }, .emission = .{ .rate = 64 }, .looping = true };
    var s = try newSystem(64, 2);
    defer s.deinit();
    const h = s.play(&fx, .{ 0, 0 }, .{});
    run(&s, 8, dt64);
    const live = s.count();
    s.stop(h, .{});
    s.step(dt64);
    try testing.expectEqual(live, s.count());
    run(&s, 40, dt64);
    try testing.expectEqual(@as(usize, 0), s.count());
    try testing.expect(!s.alive(h));
}

test "owner tags are inherited and reported while emitters live" {
    const child: Effect = .{ .lifetime = .{ .constant = 1 }, .emission = .{ .bursts = &.{.{}} } };
    const fx: Effect = .{ .lifetime = .{ .constant = 0.25 }, .emission = .{ .bursts = &.{.{}} }, .sub_emitters = .{ .on_death = &.{.{ .effect = child }} } };
    var s = try newSystem(16, 4);
    defer s.deinit();
    try testing.expect(!s.ownerAlive(7));
    _ = s.play(&fx, .{ 0, 0 }, .{ .owner = 7 });
    try testing.expect(s.ownerAlive(7));
    run(&s, 8, 1.0 / 16.0); // parent particle dies on the 4th step; the child plays and runs
    try testing.expect(s.ownerAlive(7));
    run(&s, 32, 1.0 / 16.0);
    try testing.expect(!s.ownerAlive(7));
}

// Sub-emitters ------------------------------------------------------------------------------------------------

test "on_death plays the child once per dying particle" {
    const child: Effect = .{ .lifetime = .{ .constant = 10 }, .emission = .{ .bursts = &.{.{ .count = 4 }} } };
    const fx: Effect = .{
        .lifetime = .{ .constant = 0.25 },
        .emission = .{ .bursts = &.{.{ .count = 3 }} },
        .sub_emitters = .{ .on_death = &.{.{ .effect = child }} },
    };
    var s = try newSystem(64, 8);
    defer s.deinit();
    _ = s.play(&fx, .{ 0, 0 }, .{});
    run(&s, 3, 1.0 / 16.0);
    try testing.expectEqual(@as(usize, 3), s.count());
    try testing.expectEqual(@as(u32, 1), s.emitterCount());
    s.step(1.0 / 16.0); // the parents die and three child emitters are played; they start next step
    try testing.expectEqual(@as(usize, 0), s.count());
    try testing.expectEqual(@as(u32, 4), s.emitterCount());
    s.step(1.0 / 16.0);
    try testing.expectEqual(@as(usize, 12), s.count());
}

test "on_birth plays the child once per born particle, at its position" {
    const child: Effect = .{ .lifetime = .{ .constant = 10 }, .emission = .{ .bursts = &.{.{}} } };
    const fx: Effect = .{
        .lifetime = .{ .constant = 10 },
        .shape = .{ .kind = .line, .length = 100 },
        .emission = .{ .bursts = &.{.{ .count = 5 }} },
        .sub_emitters = .{ .on_birth = &.{.{ .effect = child }} },
    };
    var s = try newSystem(64, 8);
    defer s.deinit();
    _ = s.play(&fx, .{ 200, 0 }, .{});
    s.step(dt64);
    try testing.expectEqual(@as(usize, 5), s.count());
    try testing.expectEqual(@as(u32, 6), s.emitterCount());
    s.step(dt64);
    try testing.expectEqual(@as(usize, 10), s.count());
    var out: [10]Instance = undefined;
    _ = s.emit(&out);
    for (out) |i| try testing.expect(i.x >= 150 and i.x <= 250);
}

test "sub-emitter recursion is bounded by depth and the pools" {
    // A child that plays itself on birth would never end; here it is a finite chain of four levels.
    const l3: Effect = .{ .lifetime = .{ .constant = 10 }, .emission = .{ .bursts = &.{.{}} } };
    const l2: Effect = .{ .lifetime = .{ .constant = 10 }, .emission = .{ .bursts = &.{.{}} }, .sub_emitters = .{ .on_birth = &.{.{ .effect = l3 }} } };
    const l1: Effect = .{ .lifetime = .{ .constant = 10 }, .emission = .{ .bursts = &.{.{}} }, .sub_emitters = .{ .on_birth = &.{.{ .effect = l2 }} } };
    const l0: Effect = .{ .lifetime = .{ .constant = 10 }, .emission = .{ .bursts = &.{.{}} }, .sub_emitters = .{ .on_birth = &.{.{ .effect = l1 }} } };
    var s = try newSystem(64, 8);
    defer s.deinit();
    _ = s.play(&l0, .{ 0, 0 }, .{});
    run(&s, 6, dt64);
    try testing.expectEqual(@as(usize, 4), s.count());
    try testing.expectEqual(@as(u32, 4), s.emitterCount());
}

// Drawing -----------------------------------------------------------------------------------------------------

test "sort orders by layer, then emitter, then the effect's sort" {
    var young_top: Effect = .{
        .looping = true,
        .lifetime = .{ .constant = 1 },
        .emission = .{ .rate = 8 },
        .over_lifetime = .{ .size = .{ .curve = &.{ .{ 0, 1 }, .{ 1, 0 } } } },
        .renderer = .{ .sort = .oldest_first },
    };
    var out: [16]Instance = undefined;
    var s = try newSystem(32, 4);
    defer s.deinit();
    _ = s.play(&young_top, .{ 0, 0 }, .{});
    run(&s, 40, 1.0 / 32.0);
    var n = s.emit(&out);
    try testing.expect(n >= 8);
    // Size shrinks with age, so oldest first means ascending size.
    for (out[1..n], out[0 .. n - 1]) |b, a| try testing.expect(b.size >= a.size);

    young_top.renderer.sort = .youngest_first;
    var t = try newSystem(32, 4);
    defer t.deinit();
    _ = t.play(&young_top, .{ 0, 0 }, .{});
    run(&t, 40, 1.0 / 32.0);
    n = t.emit(&out);
    for (out[1..n], out[0 .. n - 1]) |b, a| try testing.expect(b.size <= a.size);

    // Layers: a later play on a lower layer still draws first.
    const high: Effect = .{ .emission = .{ .bursts = &.{.{}} }, .renderer = .{ .layer = 2, .blend = .additive } };
    const low: Effect = .{ .emission = .{ .bursts = &.{.{}} }, .renderer = .{ .layer = -1 } };
    var u = try newSystem(8, 4);
    defer u.deinit();
    _ = u.play(&high, .{ 0, 0 }, .{});
    _ = u.play(&low, .{ 0, 0 }, .{});
    u.step(dt64);
    n = u.emit(&out);
    try testing.expectEqual(@as(usize, 2), n);
    try testing.expectEqual(@as(i8, -1), out[0].layer);
    try testing.expectEqual(p.Blend.alpha, out[0].blend);
    try testing.expectEqual(p.Blend.additive, out[1].blend);
}

test "emit truncates to the caller's buffer and counts what it left out" {
    const fx: Effect = .{ .lifetime = .{ .constant = 10 }, .emission = .{ .bursts = &.{.{ .count = 10 }} } };
    var s = try newSystem(32, 2);
    defer s.deinit();
    _ = s.play(&fx, .{ 0, 0 }, .{});
    s.step(dt64);
    var out: [4]Instance = undefined;
    try testing.expectEqual(@as(usize, 4), s.emit(&out));
    try testing.expectEqual(@as(u64, 6), s.stats.truncated);
}

test "texture frames: over lifetime, fps, still with a random start, and clips" {
    const set = fakeSet();
    var out: [1]Instance = undefined;
    const burst: p.Emission = .{ .bursts = &.{.{}} };

    const over: Effect = .{ .lifetime = .{ .constant = 1 }, .emission = burst, .texture = .{ .frames = &.{ 3, 7, 9 } } };
    var s = try newSystem(8, 2);
    defer s.deinit();
    _ = s.play(&over, .{ 0, 0 }, .{});
    s.step(0.2);
    _ = s.emit(&out);
    try testing.expectEqual(@as(u16, 3), out[0].region);
    s.step(0.3); // 0.5
    _ = s.emit(&out);
    try testing.expectEqual(@as(u16, 7), out[0].region);
    s.step(0.4); // 0.9
    _ = s.emit(&out);
    try testing.expectEqual(@as(u16, 9), out[0].region);

    const fps: Effect = .{ .lifetime = .{ .constant = 10 }, .emission = burst, .texture = .{ .frames = &.{ 1, 2, 3 }, .play = .fps, .fps = 4 } };
    var t = try newSystem(8, 2);
    defer t.deinit();
    _ = t.play(&fps, .{ 0, 0 }, .{});
    const want = [_]u16{ 2, 3, 1, 2 }; // ages 0.3, 0.55, 0.8, 1.05 s at 4 fps: indices 1, 2, 3 (wraps to 0), 4 (wraps to 1)
    for (want, [_]f32{ 0.3, 0.25, 0.25, 0.25 }) |w, d| {
        t.step(d);
        _ = t.emit(&out);
        try testing.expectEqual(w, out[0].region);
    }
    var hold = fps;
    hold.texture.loop = false;
    var u = try newSystem(8, 2);
    defer u.deinit();
    _ = u.play(&hold, .{ 0, 0 }, .{});
    u.step(5);
    _ = u.emit(&out);
    try testing.expectEqual(@as(u16, 3), out[0].region);

    const variants: Effect = .{ .lifetime = .{ .constant = 10 }, .emission = .{ .bursts = &.{.{ .count = 60 }} }, .texture = .{ .frames = &.{ 10, 20, 30 }, .play = .still, .random_start = true } };
    var v = try newSystem(64, 2);
    defer v.deinit();
    _ = v.play(&variants, .{ 0, 0 }, .{});
    v.step(dt64);
    var all: [60]Instance = undefined;
    _ = v.emit(&all);
    var seen: [3]bool = @splat(false);
    for (all) |i| seen[std.mem.indexOfScalar(u16, &.{ 10, 20, 30 }, i.region).?] = true;
    try testing.expectEqualSlices(bool, &.{ true, true, true }, &seen);

    const clip: Effect = .{ .lifetime = .{ .constant = 1 }, .emission = burst, .texture = .{ .clip = "pulse" } };
    var w = try System.init(testing.allocator, .{ .max_particles = 8, .max_emitters = 2, .sprites = set });
    defer w.deinit();
    _ = w.play(&clip, .{ 0, 0 }, .{});
    w.step(0.25);
    _ = w.emit(&out);
    try testing.expectEqual(@as(u16, 4), out[0].region);
    w.step(0.5);
    _ = w.emit(&out);
    try testing.expectEqual(@as(u16, 5), out[0].region);

    // No frames and no clip: a solid square.
    const plain: Effect = .{ .emission = burst };
    _ = w.play(&plain, .{ 0, 0 }, .{});
    w.step(dt64);
    var two: [2]Instance = undefined;
    try testing.expectEqual(@as(usize, 2), w.emit(&two));
    try testing.expect(two[0].region == Instance.no_region or two[1].region == Instance.no_region);
}

// Determinism and allocation ----------------------------------------------------------------------------------

const busy: Effect = .{
    .duration = 0.5,
    .looping = true,
    .lifetime = .{ .range = .{ 0.2, 0.6 } },
    .speed = .{ .range = .{ 40, 140 } },
    .size = .{ .range = .{ 6, 14 } },
    .rotation = .{ .range = .{ 0, 360 } },
    .color = .{ .gradient = &.{ .{ 0, 1, 0.9, 0.3, 1 }, .{ 1, 1, 0.2, 0.1, 1 } } },
    .gravity = .{ 0, 300 },
    .drag = 0.3,
    .emission = .{ .rate = 120, .bursts = &.{.{ .time = 0.1, .count = 5, .count_max = 9 }} },
    .shape = .{ .kind = .circle, .radius = 10, .spread = 30 },
    .over_lifetime = .{
        .size = .{ .curve = &.{ .{ 0, 1 }, .{ 1, 0.2 } } },
        .velocity_x = .{ .range = .{ -20, 20 } },
        .alpha = .{ .curve = &.{ .{ 0, 1 }, .{ 1, 0 } } },
        .angular_velocity = .{ .range = .{ -90, 90 } },
    },
    .texture = .{ .frames = &.{ 1, 2, 3, 4 }, .play = .fps, .fps = 8, .random_start = true },
    .renderer = .{ .sort = .oldest_first },
    .sub_emitters = .{ .on_death = &.{.{ .effect = .{ .lifetime = .{ .constant = 0.2 }, .emission = .{ .bursts = &.{.{ .count = 2 }} } } }} },
};

fn snapshot(seed: u64, out: []Instance) !usize {
    var s = try System.init(testing.allocator, .{ .max_particles = 512, .max_emitters = 128, .seed = seed });
    defer s.deinit();
    _ = s.play(&busy, .{ 10, 20 }, .{});
    _ = s.play(&busy, .{ 50, 60 }, .{ .seed = 99 });
    run(&s, 90, 1.0 / 60.0);
    return s.emit(out);
}

test "the same seed and steps give identical instances; another seed differs" {
    var a: [512]Instance = undefined;
    var b: [512]Instance = undefined;
    var c: [512]Instance = undefined;
    const na = try snapshot(7, &a);
    const nb = try snapshot(7, &b);
    const nc = try snapshot(8, &c);
    try testing.expect(na > 20);
    try testing.expectEqual(na, nb);
    try testing.expectEqualSlices(Instance, a[0..na], b[0..nb]);
    var differs = na != nc;
    if (!differs) for (a[0..na], c[0..nc]) |x, y| {
        if (!std.meta.eql(x, y)) differs = true;
    };
    try testing.expect(differs);
}

test "a warm system never touches the allocator" {
    var counting = testing.FailingAllocator.init(testing.allocator, .{});
    var s = try System.init(counting.allocator(), .{ .max_particles = 512, .max_emitters = 16, .seed = 3 });
    defer s.deinit();
    var out: [512]Instance = undefined;
    const before = .{ counting.allocations, counting.deallocations, counting.alloc_index, counting.resize_index };
    var handles: [4]p.Handle = @splat(p.Handle.none);
    for (0..100) |i| {
        // Churn: play, stop with and without clear, overflow the emitter pool, and draw.
        if (i % 7 == 0) handles[i / 7 % 4] = s.play(&busy, .{ @floatFromInt(i), 0 }, .{ .scale = 1.5 });
        if (i % 11 == 0) s.stop(handles[i / 11 % 4], .{ .clear = i % 2 == 0 });
        s.step(1.0 / 60.0);
        _ = s.emit(&out);
    }
    for (0..40) |_| _ = s.play(&busy, .{ 0, 0 }, .{});
    run(&s, 100, 1.0 / 60.0);
    _ = s.emit(&out);
    try testing.expect(s.stats.emitters_dropped > 0 and s.stats.spawned > 100);
    try testing.expectEqual(before, .{ counting.allocations, counting.deallocations, counting.alloc_index, counting.resize_index });
}

// Hot reload --------------------------------------------------------------------------------------------------

test "the watcher swaps definitions, keeps running emitters on the old one, and keeps the old on errors" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var path_buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/fx.zon", .{tmp.sub_path[0..]});
    try tmp.dir.writeFile(io, .{ .sub_path = "fx.zon", .data = ".{ .duration = 1, .looping = true, .lifetime = .{ .constant = 0.5 }, .emission = .{ .rate = 64 } }" });

    var report: std.Io.Writer.Allocating = .init(testing.allocator);
    defer report.deinit();
    var w = try p.Watcher.init(testing.allocator, io, path, &report.writer, .{});
    defer w.deinit();
    var s = try newSystem(256, 8);
    defer s.deinit();
    try testing.expectEqual(@as(f32, 1), w.effect().duration);
    const old = w.play(&s, .{ 0, 0 }, .{});

    // Within the poll interval nothing is read, even when the file changed.
    try tmp.dir.writeFile(io, .{ .sub_path = "fx.zon", .data = ".{ .duration = 3, .looping = true, .lifetime = .{ .constant = 0.5 }, .emission = .{ .rate = 8 } }" });
    try testing.expect(!w.update(0.5, &report.writer));
    try testing.expectEqual(@as(f32, 1), w.effect().duration);
    try testing.expect(w.update(0.6, &report.writer));
    try testing.expectEqual(@as(f32, 3), w.effect().duration);
    try testing.expectEqual(@as(usize, 1), w.retired.items.len);

    // The running emitter still uses the old definition (64 per second), so it is not freed yet.
    run(&s, 64, dt64);
    w.collect(&s);
    try testing.expectEqual(@as(usize, 1), w.retired.items.len);
    try testing.expect(s.alive(old));
    try testing.expect(s.count() > 20);
    const fresh = w.play(&s, .{ 0, 0 }, .{});

    // A broken file is reported once and the current definition stays.
    try tmp.dir.writeFile(io, .{ .sub_path = "fx.zon", .data = ".{ .duration = " });
    try testing.expect(!w.update(1, &report.writer));
    try testing.expect(std.mem.indexOf(u8, report.written(), "fx.zon:1:") != null);
    try testing.expectEqual(@as(f32, 3), w.effect().duration);
    const reported = report.written().len;
    try testing.expect(!w.update(1, &report.writer));
    try testing.expectEqual(reported, report.written().len);

    // Once the old emitter stops and its particles are gone, the old generation is freed.
    s.stop(old, .{});
    s.stop(fresh, .{});
    run(&s, 64, dt64);
    w.collect(&s);
    try testing.expectEqual(@as(usize, 0), w.retired.items.len);
}

// Review fixes ------------------------------------------------------------------------------------------------

test "validate rejects looping sub-emitters, runaway rates, huge bursts and bursts that never fire" {
    const looping_child: Effect = .{ .looping = true };
    try expectInvalid(.{ .sub_emitters = .{ .on_death = &.{.{ .effect = looping_child }} } }, .{}, "sub_emitters.on_death[0].effect.looping:");
    const mid: Effect = .{ .sub_emitters = .{ .on_birth = &.{.{ .effect = looping_child }} } };
    try expectInvalid(.{ .sub_emitters = .{ .on_birth = &.{.{ .effect = mid }} } }, .{}, "sub_emitters.on_birth[0].effect.sub_emitters.on_birth[0].effect.looping:");
    try p.validate(&.{ .looping = true }, .{}); // only a sub-emitter's effect is barred from looping

    try expectInvalid(.{ .duration = 0.001, .looping = true, .emission = .{ .rate = 1e9 } }, .{}, "emission.rate:");
    try expectInvalid(.{ .emission = .{ .bursts = &.{.{ .count = std.math.maxInt(u32) }} } }, .{}, "emission.bursts[0]:");
    try expectInvalid(.{ .emission = .{ .bursts = &.{.{ .count = 1, .count_max = std.math.maxInt(u32) }} } }, .{}, "emission.bursts[0]:");
    try expectInvalid(.{ .duration = 1, .emission = .{ .bursts = &.{.{ .time = 1 }} } }, .{}, "emission.bursts[0]: time must be below duration");
    try p.validate(&.{ .emission = .{ .rate = 100000, .bursts = &.{.{ .count = 65536, .count_max = 65536 }} } }, .{});
}

test "stopping a parent leaves no orphan emitters" {
    const grandchild: Effect = .{ .lifetime = .{ .constant = 0.2 }, .emission = .{ .bursts = &.{.{ .count = 2 }} } };
    const child: Effect = .{
        .lifetime = .{ .constant = 0.3 },
        .emission = .{ .bursts = &.{.{}} },
        .sub_emitters = .{ .on_birth = &.{.{ .effect = grandchild }}, .on_death = &.{.{ .effect = grandchild }} },
    };
    const parent: Effect = .{
        .looping = true,
        .lifetime = .{ .constant = 0.5 },
        .emission = .{ .rate = 20 },
        .sub_emitters = .{ .on_birth = &.{.{ .effect = child }}, .on_death = &.{.{ .effect = child }} },
    };
    try p.validate(&parent, .{});
    for ([_]bool{ true, false }) |clear| {
        var s = try newSystem(512, 1024);
        defer s.deinit();
        const h = s.play(&parent, .{ 0, 0 }, .{});
        run(&s, 90, 1.0 / 60.0);
        try testing.expect(s.emitterCount() > 3);
        s.stop(h, .{ .clear = clear });
        run(&s, 240, 1.0 / 60.0);
        try testing.expectEqual(@as(u32, 0), s.emitterCount());
        try testing.expectEqual(@as(usize, 0), s.count());
    }
}

test "a burst count range at the u32 limit does not overflow" {
    // Bypasses validate on purpose: the runtime must hold even for an unvalidated effect.
    const fx: Effect = .{ .max_particles = 10, .lifetime = .{ .constant = 10 }, .emission = .{ .bursts = &.{.{ .count = 1, .count_max = std.math.maxInt(u32) }} } };
    var s = try newSystem(16, 2);
    defer s.deinit();
    _ = s.play(&fx, .{ 0, 0 }, .{ .seed = 1 });
    s.step(dt64);
    try testing.expectEqual(@as(usize, 10), s.count());
    try testing.expectEqual(@as(u64, 10), s.stats.spawned);
}

test "a heavy valid effect at its caps does bounded work and accounts for every drop" {
    const heavy: Effect = .{
        .duration = 0.001,
        .looping = true,
        .lifetime = .{ .constant = 100 },
        .max_particles = 1000,
        .emission = .{ .rate = 100000, .bursts = &.{.{ .count = 65536, .count_max = 65536, .cycles = 0, .interval = 0.000001 }} },
    };
    try p.validate(&heavy, .{});
    var s = try newSystem(1000, 4);
    defer s.deinit();
    _ = s.play(&heavy, .{ 0, 0 }, .{});
    s.step(10); // spans far more cycles than a step walks
    try testing.expectEqual(@as(usize, 1000), s.count());
    try testing.expectEqual(@as(u64, 1000), s.stats.spawned);
    try testing.expect(s.stats.dropped > 255 * 65536);
}

test "emit with an empty buffer counts what it left out" {
    const fx: Effect = .{ .lifetime = .{ .constant = 10 }, .emission = .{ .bursts = &.{.{ .count = 7 }} } };
    var s = try newSystem(16, 2);
    defer s.deinit();
    _ = s.play(&fx, .{ 0, 0 }, .{});
    s.step(dt64);
    var none: [0]Instance = .{};
    try testing.expectEqual(@as(usize, 0), s.emit(&none));
    try testing.expectEqual(@as(u64, 7), s.stats.truncated);
}

test "emit groups particles by emitter even when the array interleaves them" {
    const a: Effect = .{ .looping = true, .lifetime = .{ .range = .{ 0.3, 0.9 } }, .size = .{ .constant = 10 }, .emission = .{ .rate = 64 } };
    var b = a;
    b.size = .{ .constant = 20 };
    var s = try newSystem(256, 4);
    defer s.deinit();
    _ = s.play(&a, .{ 0, 0 }, .{ .seed = 1 });
    _ = s.play(&b, .{ 0, 0 }, .{ .seed = 2 });
    run(&s, 120, dt64); // deaths swap-remove, so the two emitters' particles interleave in the arrays
    var out: [256]Instance = undefined;
    const n = s.emit(&out);
    try testing.expect(n > 40);
    var switches: usize = 0;
    for (out[1..n], out[0 .. n - 1]) |x, y| {
        if (x.size != y.size) switches += 1;
    }
    try testing.expectEqual(@as(usize, 1), switches);
    try testing.expectEqual(@as(f32, 10), out[0].size); // the older play draws first
}

test "inherit_color gives the child the particle's colour" {
    const child: Effect = .{ .lifetime = .{ .constant = 10 }, .emission = .{ .bursts = &.{.{}} } };
    const inherit: Effect = .{
        .lifetime = .{ .constant = 10 },
        .color = .{ .constant = .{ 1, 0.25, 0, 1 } },
        .emission = .{ .bursts = &.{.{}} },
        .sub_emitters = .{ .on_birth = &.{.{ .effect = child, .inherit_color = true }} },
    };
    var plain = inherit;
    plain.sub_emitters = .{ .on_birth = &.{.{ .effect = child }} };
    var out: [2]Instance = undefined;
    // The parent's particle is always green 0.25; the child's green is 0.25 when it inherits and 1 (white) otherwise.
    for ([_]*const Effect{ &inherit, &plain }, [_]f32{ 0.25, 1 }) |fx, want| {
        var s = try newSystem(8, 4);
        defer s.deinit();
        _ = s.play(fx, .{ 0, 0 }, .{});
        run(&s, 2, dt64);
        try testing.expectEqual(@as(usize, 2), s.emit(&out));
        try near(want, @max(out[0].color[1], out[1].color[1]), 1e-6);
    }
}

test "on_death spawns the child where a local-space particle died" {
    const child: Effect = .{ .lifetime = .{ .constant = 10 }, .emission = .{ .bursts = &.{.{}} } };
    const fx: Effect = .{
        .space = .local,
        .lifetime = .{ .constant = 0.25 },
        .emission = .{ .bursts = &.{.{}} },
        .over_lifetime = .{ .velocity_x = .{ .constant = 64 } },
        .sub_emitters = .{ .on_death = &.{.{ .effect = child }} },
    };
    var s = try newSystem(8, 4);
    defer s.deinit();
    const h = s.play(&fx, .{ 100, 50 }, .{});
    s.step(1.0 / 16.0);
    s.setPosition(h, .{ 200, 80 }); // the emitter moves while the particle is alive
    run(&s, 3, 1.0 / 16.0); // dies on the 4th step at local x = 64 * 4/16 = 16
    try testing.expectEqual(@as(usize, 0), s.count());
    s.step(1.0 / 16.0); // the child's burst
    var out: [1]Instance = undefined;
    try testing.expectEqual(@as(usize, 1), s.emit(&out));
    try near(216, out[0].x, 1e-3);
    try near(80, out[0].y, 1e-3);
}

test "circle spawns uniformly over its area" {
    const fx = burstOf(.{ .kind = .circle, .radius = 100 }, 0);
    var s = try newSystem(2000, 2);
    defer s.deinit();
    _ = s.play(&fx, .{ 0, 0 }, .{ .seed = 12345 });
    s.step(dt64);
    const out = try testing.allocator.alloc(Instance, 2000);
    defer testing.allocator.free(out);
    const n = s.emit(out);
    var inside: usize = 0;
    for (out[0..n]) |i| {
        if (@sqrt(i.x * i.x + i.y * i.y) < @as(f32, 100) / @sqrt(@as(f32, 2))) inside += 1;
    }
    // Half the area lies within r / sqrt(2): about 750 of 1500.
    try testing.expect(inside > 690 and inside < 810);
}

test "a burst range with cycles totals between the extremes and varies" {
    const fx: Effect = .{ .lifetime = .{ .constant = 10 }, .emission = .{ .bursts = &.{.{ .time = 0.5, .count = 2, .count_max = 4, .cycles = 3, .interval = 0.125 }} } };
    var seen: [13]bool = @splat(false);
    for (0..40) |seed| {
        var s = try newSystem(64, 2);
        defer s.deinit();
        _ = s.play(&fx, .{ 0, 0 }, .{ .seed = seed });
        run(&s, 64, dt64);
        try testing.expect(s.count() >= 6 and s.count() <= 12);
        seen[s.count()] = true;
    }
    var distinct: usize = 0;
    for (seen) |v| distinct += @intFromBool(v);
    try testing.expect(distinct >= 4);
}

// Hot reload: ownership, errors and nesting -------------------------------------------------------------------

test "two watchers on one system do not keep each other's generations alive" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const body = ".{ .duration = 1, .looping = true, .lifetime = .{ .constant = 0.25 }, .emission = .{ .rate = 32 } }";
    const body2 = ".{ .duration = 2, .looping = true, .lifetime = .{ .constant = 0.25 }, .emission = .{ .rate = 32 } }";
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zon", .data = body });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.zon", .data = body });
    var buf_a: [128]u8 = undefined;
    var buf_b: [128]u8 = undefined;
    const path_a = try std.fmt.bufPrint(&buf_a, ".zig-cache/tmp/{s}/a.zon", .{tmp.sub_path[0..]});
    const path_b = try std.fmt.bufPrint(&buf_b, ".zig-cache/tmp/{s}/b.zon", .{tmp.sub_path[0..]});
    var report: std.Io.Writer.Allocating = .init(testing.allocator);
    defer report.deinit();
    var wa = try p.Watcher.init(testing.allocator, io, path_a, &report.writer, .{});
    defer wa.deinit();
    var wb = try p.Watcher.init(testing.allocator, io, path_b, &report.writer, .{});
    defer wb.deinit();
    try testing.expect(wa.id != wb.id);
    var s = try newSystem(256, 8);
    defer s.deinit();
    const ha = wa.play(&s, .{ 0, 0 }, .{});
    _ = wb.play(&s, .{ 0, 0 }, .{});

    try tmp.dir.writeFile(io, .{ .sub_path = "a.zon", .data = body2 });
    try testing.expect(wa.update(1.1, &report.writer));
    wa.collect(&s);
    try testing.expectEqual(@as(usize, 1), wa.retired.items.len); // A's own emitter still runs on it
    s.stop(ha, .{});
    run(&s, 32, dt64);
    wa.collect(&s);
    // B's emitter is still alive and carries generation 1 like A's old one did, but another watcher id.
    try testing.expectEqual(@as(usize, 0), wa.retired.items.len);
}

test "an unreadable file is reported once and recovered from" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "fx.zon", .data = ".{ .duration = 1 }" });
    var buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/fx.zon", .{tmp.sub_path[0..]});
    var report: std.Io.Writer.Allocating = .init(testing.allocator);
    defer report.deinit();
    var w = try p.Watcher.init(testing.allocator, io, path, &report.writer, .{});
    defer w.deinit();
    try tmp.dir.deleteFile(io, "fx.zon");
    try testing.expect(!w.update(1.1, &report.writer));
    try testing.expect(std.mem.indexOf(u8, report.written(), "cannot read the file") != null);
    const reported = report.written().len;
    try testing.expect(!w.update(1.1, &report.writer));
    try testing.expectEqual(reported, report.written().len);
    try tmp.dir.writeFile(io, .{ .sub_path = "fx.zon", .data = ".{ .duration = 3 }" });
    try testing.expect(w.update(1.1, &report.writer));
    try testing.expectEqual(@as(f32, 3), w.effect().duration);

    report.writer.end = 0;
    try testing.expectError(error.FileNotFound, p.Watcher.init(testing.allocator, io, ".zig-cache/tmp/nope/none.zon", &report.writer, .{}));
    try testing.expect(std.mem.indexOf(u8, report.written(), "cannot read the file") != null);
}

fn deepSource(comptime depth: usize) *const [depth * 4:0]u8 {
    const out = comptime blk: {
        var b: [depth * 4:0]u8 = undefined;
        for (0..depth) |i| {
            @memcpy(b[i * 3 ..][0..3], ".{ ");
            b[depth * 3 + i] = '}';
        }
        b[depth * 4] = 0;
        break :blk b;
    };
    return &out;
}

fn repeat(comptime s: []const u8, comptime n: usize) *const [s.len * n]u8 {
    const out = comptime blk: {
        var b: [s.len * n]u8 = undefined;
        for (0..n) |i| @memcpy(b[i * s.len ..][0..s.len], s);
        break :blk b;
    };
    return &out;
}

test "load refuses nesting deeper than the parser can take, but ignores braces in comments and strings" {
    var report: std.Io.Writer.Allocating = .init(testing.allocator);
    defer report.deinit();
    const deep = deepSource(100);
    try testing.expectError(error.ParseZon, p.load(testing.allocator, "deep.zon", deep, &report.writer, .{}));
    try testing.expect(std.mem.indexOf(u8, report.written(), "deep.zon:1:") != null);
    try testing.expect(std.mem.indexOf(u8, report.written(), "deeper than 64") != null);

    const braces = repeat("{", 100);
    const quiet = "// " ++ braces ++ "\n.{ .duration = 2, .texture = .{ .clip = \"" ++ braces ++ "\" } }";
    const loaded = try p.load(testing.allocator, "quiet.zon", quiet, &report.writer, .{});
    defer loaded.deinit(testing.allocator);
    try testing.expectEqual(@as(f32, 2), loaded.effect.duration);
}

test "a large sorted group (radix path) orders by age even after deaths scramble the arrays" {
    // x = 100 * age, so age order is x order; lifetimes vary, so swap-removes scramble the particle arrays.
    var fx: Effect = .{
        .looping = true,
        .lifetime = .{ .range = .{ 0.5, 1.5 } },
        .emission = .{ .rate = 800 },
        .over_lifetime = .{ .velocity_x = .{ .constant = 100 } },
        .renderer = .{ .sort = .oldest_first },
        .max_particles = 2000,
    };
    const out = try testing.allocator.alloc(Instance, 2000);
    defer testing.allocator.free(out);
    for ([_]p.Sort{ .oldest_first, .youngest_first }) |mode| {
        fx.renderer.sort = mode;
        var s = try newSystem(2000, 2);
        defer s.deinit();
        _ = s.play(&fx, .{ 0, 0 }, .{ .seed = 5 });
        run(&s, 200, 1.0 / 120.0);
        const n = s.emit(out);
        try testing.expect(n > 500);
        for (out[1..n], out[0 .. n - 1]) |b, a| {
            if (mode == .oldest_first) try testing.expect(b.x <= a.x) else try testing.expect(b.x >= a.x);
        }
    }
}

fn repeatAlloc(a: std.mem.Allocator, part: []const u8, n: usize, tail: []const u8) ![:0]u8 {
    const out = try a.allocSentinel(u8, part.len * n + tail.len, 0);
    for (0..n) |i| @memcpy(out[i * part.len ..][0..part.len], part);
    @memcpy(out[part.len * n ..], tail);
    return out;
}

test "load refuses nesting that avoids braces, and character literals do not hide it" {
    var report: std.Io.Writer.Allocating = .init(testing.allocator);
    defer report.deinit();
    const cases = [_]struct { part: []const u8, n: usize, tail: []const u8, message: []const u8 }{
        .{ .part = "(", .n = 8000, .tail = "1", .message = "deeper than 64" },
        .{ .part = "[", .n = 8000, .tail = "1", .message = "deeper than 64" },
        // Each '}' is a character literal, not a closing brace: the braces still nest 100 deep.
        .{ .part = ".{ '}' ", .n = 100, .tail = "", .message = "deeper than 64" },
        .{ .part = "-", .n = 8000, .tail = "1", .message = "prefix operators" },
        .{ .part = "try ", .n = 8000, .tail = "1", .message = "prefix operators" },
    };
    for (cases) |c| {
        const source = try repeatAlloc(testing.allocator, c.part, c.n, c.tail);
        defer testing.allocator.free(source);
        report.writer.end = 0;
        try testing.expectError(error.ParseZon, p.load(testing.allocator, "deep.zon", source, &report.writer, .{}));
        try testing.expect(std.mem.indexOf(u8, report.written(), c.message) != null);
        try testing.expect(std.mem.startsWith(u8, report.written(), "deep.zon:1:"));
    }
    // A '{' character literal is not an opener, and ordinary negative numbers are fine.
    report.writer.end = 0;
    const loaded = try p.load(testing.allocator, "ok.zon", ".{ .duration = 2, .gravity = .{ -1, -2 }, .texture = .{ .frames = .{ 1, 2 } } }", &report.writer, .{});
    defer loaded.deinit(testing.allocator);
    try testing.expectEqual(@as(f32, 2), loaded.effect.duration);
}

test "the watcher reads the file only when its stamp changed" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "fx.zon", .data = ".{ .duration = 1 }" });
    var buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/fx.zon", .{tmp.sub_path[0..]});
    var report: std.Io.Writer.Allocating = .init(testing.allocator);
    defer report.deinit();
    var counting = testing.FailingAllocator.init(testing.allocator, .{});
    var w = try p.Watcher.init(counting.allocator(), io, path, &report.writer, .{});
    defer w.deinit();
    // An unchanged stamp costs a stat and no allocation at all (no read buffer, no parse).
    const allocations = counting.allocations;
    for (0..5) |_| try testing.expect(!w.update(1.1, &report.writer));
    try testing.expectEqual(allocations, counting.allocations);
    try tmp.dir.writeFile(io, .{ .sub_path = "fx.zon", .data = ".{ .duration = 2.5 }" });
    try testing.expect(w.update(1.1, &report.writer));
    try testing.expect(counting.allocations > allocations);
    try testing.expectEqual(@as(f32, 2.5), w.effect().duration);
}

// Hooks -------------------------------------------------------------------------------------------------------

const hooks = p.hooks;
const builtin = @import("builtin");

/// Hashes every field of every instance (never the padding), for a golden.
fn digest(list: []const Instance) u64 {
    var h = std.hash.Wyhash.init(0);
    for (list) |i| {
        h.update(std.mem.asBytes(&i.x));
        h.update(std.mem.asBytes(&i.y));
        h.update(std.mem.asBytes(&i.size));
        h.update(std.mem.asBytes(&i.rotation));
        h.update(std.mem.sliceAsBytes(&i.color));
        h.update(std.mem.asBytes(&i.region));
        h.update(&.{ @intFromEnum(i.blend), @bitCast(i.layer) });
    }
    return h.final();
}

test "an effect without hooks keeps its output: the golden recorded before the hooks existed" {
    var out: [512]Instance = undefined;
    const n = try snapshot(7, &out);
    try testing.expectEqual(@as(usize, 154), n);
    try testing.expectEqual(@as(u64, 15263493285006451169), digest(out[0..n]));
}

const custom_effect: Effect = .{
    .duration = 0.5,
    .looping = true,
    .lifetime = .{ .range = .{ 0.4, 0.8 } },
    .speed = .{ .range = .{ 20, 60 } },
    .size = .{ .constant = 8 },
    .emission = .{ .rate = 100, .bursts = &.{.{ .time = 0.05, .count = 6, .count_max = 9 }} },
    .shape = .{ .kind = .custom, .custom = "spiral", .radius = 30, .arc = 270, .angle = -40, .size = .{ 6, 0 } },
    .over_lifetime = .{ .custom = "swirl", .custom_params = .{ 90, 10, 0, 0 }, .size = .{ .curve = &.{ .{ 0, 1 }, .{ 1, 0.5 } } } },
};

const turbulent_effect: Effect = .{
    .duration = 0.5,
    .looping = true,
    .lifetime = .{ .constant = 0.6 },
    .speed = .{ .constant = 30 },
    .emission = .{ .rate = 80 },
    .shape = .{ .kind = .circle, .radius = 12 },
    .over_lifetime = .{ .custom = "shake", .custom_params = .{ 400, 0, 0, 0 } },
};

const Rigs = struct {
    spiral: p.examples.Spiral = .{},
    swirl: p.examples.Swirl = .{},
    turbulence: p.examples.Turbulence = .{},

    fn register(r: *Rigs, s: *System) !void {
        try s.registerShape("spiral", r.spiral.hook());
        try s.registerModifier("swirl", r.swirl.hook());
        try s.registerModifier("shake", r.turbulence.hook());
    }
};

fn hookSnapshot(seed: u64, out: []Instance, rigs: *Rigs) !usize {
    var s = try System.init(testing.allocator, .{ .max_particles = 512, .max_emitters = 32, .seed = seed });
    defer s.deinit();
    try rigs.register(&s);
    _ = s.play(&custom_effect, .{ 10, 20 }, .{});
    _ = s.play(&turbulent_effect, .{ 50, 60 }, .{ .seed = 5, .scale = 1.5 });
    run(&s, 90, 1.0 / 60.0);
    try testing.expectEqual(@as(u64, 0), s.stats.unknown_hooks);
    return s.emit(out);
}

test "a custom shape and modifier are deterministic across systems with one seed, and the seed matters" {
    var r1: Rigs = .{};
    var r2: Rigs = .{};
    var r3: Rigs = .{};
    var a: [512]Instance = undefined;
    var b: [512]Instance = undefined;
    var c: [512]Instance = undefined;
    const na = try hookSnapshot(7, &a, &r1);
    const nb = try hookSnapshot(7, &b, &r2);
    const nc = try hookSnapshot(8, &c, &r3);
    try testing.expect(na > 20);
    try testing.expectEqual(na, nb);
    try testing.expectEqualSlices(Instance, a[0..na], b[0..nb]);
    try testing.expect(r1.spiral.calls > 20 and r1.spiral.calls == r2.spiral.calls);
    try testing.expect(digest(a[0..na]) != digest(c[0..nc]));
}

test "the spiral shape places particles on its arm and the swirl modifier bends their path" {
    var s = try newSystem(256, 8);
    defer s.deinit();
    var rigs: Rigs = .{};
    try rigs.register(&s);
    // Spawn only: speed 0, the shape alone decides where particles are.
    const shape_only: Effect = .{
        .lifetime = .{ .constant = 5 },
        .speed = .{ .constant = 0 },
        .emission = .{ .bursts = &.{.{ .count = 60 }} },
        .shape = .{ .kind = .custom, .custom = "spiral", .radius = 50, .arc = 360, .angle = 0, .size = .{ 0, 0 } },
    };
    _ = s.play(&shape_only, .{ 100, 100 }, .{});
    s.step(1.0 / 64.0);
    var out: [256]Instance = undefined;
    const n = s.emit(&out);
    try testing.expectEqual(@as(usize, 60), n);
    for (out[0..n]) |i| {
        // On the arm: radius r = 50 * t at angle 360 * t, so angle (deg) = 360 * r / 50, with no scatter.
        const dx = i.x - 100;
        const dy = i.y - 100;
        const r = @sqrt(dx * dx + dy * dy);
        try testing.expect(r <= 50.01);
        if (r < 1) continue;
        const want = std.math.atan2(dy, dx);
        const t = r / 50;
        const arm = @mod(t * 2 * std.math.pi, 2 * std.math.pi);
        try near(@cos(arm), @cos(want), 1e-3);
        try near(@sin(arm), @sin(want), 1e-3);
    }

    // The modifier turns a straight flight: without it the particle moves in a line, with it the path curves.
    var plain = custom_effect;
    plain.over_lifetime = .{};
    plain.shape = .{ .kind = .point, .angle = 0 };
    plain.speed = .{ .constant = 100 };
    plain.looping = false;
    plain.duration = 1;
    plain.emission = .{ .bursts = &.{.{ .count = 1 }} };
    plain.lifetime = .{ .constant = 2 };
    var curved = plain;
    curved.over_lifetime = .{ .custom = "swirl", .custom_params = .{ 200, 0, 0, 0 } };
    s.clear();
    _ = s.play(&plain, .{ 0, 0 }, .{ .seed = 1 });
    _ = s.play(&curved, .{ 0, 0 }, .{ .seed = 1 });
    run(&s, 60, 1.0 / 64.0);
    const m = s.emit(&out);
    try testing.expectEqual(@as(usize, 2), m);
    // Same start, same seed: the plain one flies along +x at y == 0; the swirled one has been pushed off the axis.
    var straight_y: f32 = 1;
    var curved_y: f32 = 0;
    for (out[0..m]) |i| {
        if (@abs(i.y) < 1e-3) straight_y = i.y else curved_y = i.y;
    }
    try near(0, straight_y, 1e-3);
    try testing.expect(@abs(curved_y) > 5);
}

test "the registry refuses a duplicate, a full table and bad names" {
    var s = try newSystem(8, 2);
    defer s.deinit();
    var rig: p.examples.Spiral = .{};
    var swirl: p.examples.Swirl = .{};
    try s.registerShape("a", rig.hook());
    try testing.expectError(error.DuplicateName, s.registerShape("a", rig.hook()));
    try testing.expectError(error.InvalidName, s.registerShape("", rig.hook()));
    try testing.expectError(error.InvalidName, s.registerShape(repeat("x", p.max_hook_name + 1), rig.hook()));
    // Shapes and modifiers are separate tables: the same name is free in the other.
    try s.registerModifier("a", swirl.hook());
    var name: [8]u8 = undefined;
    for (1..p.hooks.max_shapes) |i| {
        const n = try std.fmt.bufPrint(&name, "s{d}", .{i});
        try s.registerShape(n, rig.hook());
    }
    try testing.expectError(error.RegistryFull, s.registerShape("one-too-many", rig.hook()));
    for (1..p.hooks.max_modifiers) |i| {
        const n = try std.fmt.bufPrint(&name, "m{d}", .{i});
        try s.registerModifier(n, swirl.hook());
    }
    try testing.expectError(error.RegistryFull, s.registerModifier("one-too-many", swirl.hook()));
    // The system kept its own copy of a name: a registered long name resolves from another buffer.
    try testing.expectEqual(@as(u8, 2), s.shapes.find("s1"));
}

test "an unknown hook name plays without the hook, counts, and validate still accepts the effect" {
    var s = try newSystem(64, 8);
    defer s.deinit();
    var fx_missing: Effect = .{
        .lifetime = .{ .constant = 2 },
        .speed = .{ .constant = 0 },
        .emission = .{ .bursts = &.{.{ .count = 5 }} },
        .shape = .{ .kind = .custom, .custom = "nope", .radius = 40, .angle = 0 },
        .over_lifetime = .{ .custom = "also-nope" },
    };
    try p.validate(&fx_missing, .{});
    const h = s.play(&fx_missing, .{ 10, 10 }, .{});
    try testing.expect(h.index != p.Handle.none.index or h.generation != p.Handle.none.generation);
    try testing.expectEqual(@as(u64, 2), s.stats.unknown_hooks);
    s.step(1.0 / 64.0);
    var out: [64]Instance = undefined;
    const n = s.emit(&out);
    // The custom shape fell back to a point: everything spawned at the emitter.
    try testing.expectEqual(@as(usize, 5), n);
    for (out[0..n]) |i| {
        try near(10, i.x, 1e-4);
        try near(10, i.y, 1e-4);
    }
    // The rng stream is pinned too: an unknown shape draws exactly what a point draws, so the instances are identical to the same
    // effect with `.kind = .point`, over a whole run (the modifier name is dropped so only the shape differs).
    var as_custom = fx_missing;
    as_custom.over_lifetime.custom = null;
    as_custom.speed = .{ .range = .{ 10, 50 } };
    as_custom.emission = .{ .rate = 40 };
    as_custom.lifetime = .{ .range = .{ 0.4, 0.9 } };
    as_custom.shape = .{ .kind = .custom, .custom = "nope", .radius = 40, .angle = -30, .spread = 50 };
    var as_point = as_custom;
    as_point.shape = .{ .kind = .point, .custom = "nope", .radius = 40, .angle = -30, .spread = 50 };
    var a: [256]Instance = undefined;
    var b: [256]Instance = undefined;
    var sa = try newSystem(256, 4);
    defer sa.deinit();
    var sb = try newSystem(256, 4);
    defer sb.deinit();
    _ = sa.play(&as_custom, .{ 3, 4 }, .{ .seed = 11 });
    _ = sb.play(&as_point, .{ 3, 4 }, .{ .seed = 11 });
    run(&sa, 40, 1.0 / 64.0);
    run(&sb, 40, 1.0 / 64.0);
    const na = sa.emit(&a);
    const nb = sb.emit(&b);
    try testing.expect(na > 10);
    try testing.expectEqualSlices(Instance, a[0..na], b[0..nb]);
    try testing.expectEqual(@as(u64, 1), sa.stats.unknown_hooks);
    try testing.expectEqual(@as(u64, 0), sb.stats.unknown_hooks);

    // validate does insist that a custom hook names something.
    fx_missing.shape.custom = null;
    try testing.expectError(error.InvalidEffect, p.validate(&fx_missing, .{}));
    fx_missing.shape.custom = "";
    try testing.expectError(error.InvalidEffect, p.validate(&fx_missing, .{}));
    fx_missing.shape.custom = repeat("x", p.max_hook_name + 1);
    try testing.expectError(error.InvalidEffect, p.validate(&fx_missing, .{}));
    fx_missing.shape.custom = "ok";
    fx_missing.over_lifetime.custom = repeat("y", p.max_hook_name + 1);
    try testing.expectError(error.InvalidEffect, p.validate(&fx_missing, .{}));
    // A registered name that is not used does not count; a late registration only helps later plays.
    var rig: p.examples.Spiral = .{};
    fx_missing.over_lifetime.custom = null;
    fx_missing.shape.custom = "late";
    const before = s.stats.unknown_hooks;
    _ = s.play(&fx_missing, .{ 0, 0 }, .{});
    try testing.expectEqual(before + 1, s.stats.unknown_hooks);
    try s.registerShape("late", rig.hook());
    _ = s.play(&fx_missing, .{ 0, 0 }, .{});
    try testing.expectEqual(before + 1, s.stats.unknown_hooks);
}

test "a sub-emitter child resolves its hooks through the same system" {
    var s = try newSystem(512, 64);
    defer s.deinit();
    var rigs: Rigs = .{};
    try rigs.register(&s);
    var probe: Probe = .{};
    try s.registerModifier("probe", .{ .owner = &probe, .vtable = &Probe.vtable });
    const child: Effect = .{
        .lifetime = .{ .constant = 1 },
        .speed = .{ .constant = 0 },
        .size = .{ .constant = 16 },
        .emission = .{ .bursts = &.{.{ .count = 3 }} },
        .shape = .{ .kind = .custom, .custom = "spiral", .radius = 10, .arc = 90 },
        .over_lifetime = .{ .custom = "probe" },
    };
    const parent: Effect = .{
        .lifetime = .{ .constant = 1 },
        .speed = .{ .constant = 0 },
        .emission = .{ .bursts = &.{.{ .count = 4 }} },
        .sub_emitters = .{ .on_birth = &.{.{ .effect = child }} },
    };
    _ = s.play(&parent, .{ 0, 0 }, .{ .seed = 2 });
    run(&s, 3, 1.0 / 64.0);
    // Four parents were born, each played the child once: 12 child particles went through the spiral hook.
    try testing.expectEqual(@as(u64, 12), rigs.spiral.calls);
    try testing.expectEqual(@as(u64, 0), s.stats.unknown_hooks);
    // The children's modifier ran: the 4 child emitters (3 particles each) spawn at step 2 and are offered at steps 2 and 3, one batch
    // per emitter per step, and each offer halved the base size 16.
    try testing.expectEqual(@as(u32, 8), probe.calls);
    try testing.expectEqual(@as(u64, 24), probe.seen);
    try testing.expectEqual(@as(usize, 16), s.count());
    var out_c: [64]Instance = undefined;
    const nc = s.emit(&out_c);
    var quartered: usize = 0;
    for (out_c[0..nc]) |i| {
        if (@abs(i.size - 4) < 1e-4) quartered += 1;
    }
    try testing.expectEqual(@as(usize, 12), quartered);
    // A child that names a hook the system lacks counts it and plays on.
    var other = try newSystem(512, 64);
    defer other.deinit();
    _ = other.play(&parent, .{ 0, 0 }, .{ .seed = 2 });
    run(&other, 3, 1.0 / 64.0);
    try testing.expectEqual(@as(u64, 8), other.stats.unknown_hooks);
    try testing.expectEqual(@as(usize, 16), other.count());
}

/// Counts what a modifier is given, to pin down the batch contract.
const Probe = struct {
    calls: u32 = 0,
    seen: u64 = 0,
    emitters_seen: u32 = 0,
    max_batch: usize = 0,
    bad_life: bool = false,

    const vtable: hooks.ModifierVTable = .{ .apply = apply };

    fn apply(owner: *anyopaque, b: *hooks.Batch) void {
        const self: *Probe = @ptrCast(@alignCast(owner));
        self.calls += 1;
        self.seen += b.len();
        self.max_batch = @max(self.max_batch, b.len());
        for (0..b.len()) |k| {
            const t = b.life(k);
            if (!(t >= 0 and t <= 1)) self.bad_life = true;
            // Writable: halve every base size.
            b.size[b.index[k]] *= 0.5;
        }
    }
};

test "a modifier runs once per emitter per step over that emitter's particles as one batch" {
    var s = try newSystem(256, 8);
    defer s.deinit();
    var probe: Probe = .{};
    try s.registerModifier("probe", .{ .owner = &probe, .vtable = &Probe.vtable });
    const watched: Effect = .{
        .lifetime = .{ .constant = 10 },
        .speed = .{ .constant = 0 },
        .size = .{ .constant = 16 },
        .emission = .{ .bursts = &.{.{ .count = 10 }} },
        .over_lifetime = .{ .custom = "probe" },
    };
    const plain: Effect = .{ .lifetime = .{ .constant = 10 }, .speed = .{ .constant = 0 }, .emission = .{ .bursts = &.{.{ .count = 7 }} } };
    // Interleaved: the hooked emitter's particles are not contiguous in the system's array.
    _ = s.play(&watched, .{ 0, 0 }, .{});
    _ = s.play(&plain, .{ 0, 0 }, .{});
    _ = s.play(&watched, .{ 5, 5 }, .{});
    s.step(1.0 / 64.0);
    // Two hooked emitters, one call each, 10 particles each; the plain one's 7 are never offered.
    try testing.expectEqual(@as(u32, 2), probe.calls);
    try testing.expectEqual(@as(u64, 20), probe.seen);
    try testing.expectEqual(@as(usize, 10), probe.max_batch);
    try testing.expect(!probe.bad_life);
    s.step(1.0 / 64.0);
    try testing.expectEqual(@as(u32, 4), probe.calls);
    // Edits land in the particles: the drawn size is the base size (halved twice per hooked particle after two steps).
    var out: [64]Instance = undefined;
    const n = s.emit(&out);
    var halved: usize = 0;
    for (out[0..n]) |i| {
        if (@abs(i.size - 4) < 1e-4) halved += 1;
    }
    try testing.expectEqual(@as(usize, 20), halved);
}

test "an emitter whose effect stops using modifiers lets the pass switch off" {
    var s = try newSystem(64, 4);
    defer s.deinit();
    var probe: Probe = .{};
    try s.registerModifier("probe", .{ .owner = &probe, .vtable = &Probe.vtable });
    const short: Effect = .{
        .lifetime = .{ .constant = 0.05 },
        .speed = .{ .constant = 0 },
        .emission = .{ .bursts = &.{.{ .count = 3 }} },
        .over_lifetime = .{ .custom = "probe" },
    };
    _ = s.play(&short, .{ 0, 0 }, .{});
    // The emitter emits for its 1 s duration (64 steps), its particles live 0.05 s, then it is released.
    run(&s, 80, 1.0 / 64.0);
    try testing.expectEqual(@as(usize, 0), s.count());
    try testing.expectEqual(@as(u32, 0), s.emitterCount());
    const calls = probe.calls;
    try testing.expect(calls > 0);
    try testing.expect(!s.modifiers_active);
    run(&s, 5, 1.0 / 64.0);
    try testing.expectEqual(calls, probe.calls);
}

test "a warm system with hooks never touches the allocator" {
    var counting = testing.FailingAllocator.init(testing.allocator, .{});
    var s = try System.init(counting.allocator(), .{ .max_particles = 512, .max_emitters = 16, .seed = 3 });
    defer s.deinit();
    var rigs: Rigs = .{};
    try rigs.register(&s);
    var out: [512]Instance = undefined;
    const before = .{ counting.allocations, counting.deallocations, counting.alloc_index, counting.resize_index };
    var handles: [4]p.Handle = @splat(p.Handle.none);
    for (0..100) |i| {
        if (i % 7 == 0) handles[i / 7 % 4] = s.play(if (i % 2 == 0) &custom_effect else &turbulent_effect, .{ @floatFromInt(i), 0 }, .{ .scale = 1.5 });
        if (i % 11 == 0) s.stop(handles[i / 11 % 4], .{ .clear = i % 2 == 0 });
        s.step(1.0 / 60.0);
        _ = s.emit(&out);
    }
    for (0..40) |_| _ = s.play(&custom_effect, .{ 0, 0 }, .{});
    run(&s, 100, 1.0 / 60.0);
    _ = s.emit(&out);
    try testing.expect(s.stats.emitters_dropped > 0 and s.stats.spawned > 100);
    try testing.expect(rigs.spiral.calls > 100);
    try testing.expectEqual(before, .{ counting.allocations, counting.deallocations, counting.alloc_index, counting.resize_index });
}

test "ZON effects name their hooks, and the example effect loads and validates" {
    const source: [:0]const u8 =
        \\.{
        \\    .duration = 1,
        \\    .shape = .{ .kind = .custom, .custom = "spiral", .radius = 30, .size = .{ 4, 0 } },
        \\    .over_lifetime = .{ .custom = "swirl", .custom_params = .{ 50, 0, 0, 0 } },
        \\}
    ;
    var buf: [512]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    const loaded = try p.load(testing.allocator, "hooks.zon", source, &w, .{});
    defer loaded.deinit(testing.allocator);
    try testing.expectEqual(p.ShapeKind.custom, loaded.effect.shape.kind);
    try testing.expectEqualStrings("spiral", loaded.effect.shape.custom.?);
    try testing.expectEqualStrings("swirl", loaded.effect.over_lifetime.custom.?);
    try testing.expectEqual(@as(f32, 50), loaded.effect.over_lifetime.custom_params[0]);
}

/// Records the age of the first particle it is offered at each call, to pin the step order.
const AgeProbe = struct {
    ages: [16]f32 = undefined,
    lifetime: f32 = 0,
    n: usize = 0,

    const vtable: hooks.ModifierVTable = .{ .apply = apply };

    fn apply(owner: *anyopaque, b: *hooks.Batch) void {
        const self: *AgeProbe = @ptrCast(@alignCast(owner));
        if (self.n < self.ages.len) self.ages[self.n] = b.age[b.index[0]];
        self.lifetime = b.lifetime[b.index[0]];
        self.n += 1;
    }
};

test "modifiers run after integration: the age includes this step, and a particle dying in a step is offered exactly once" {
    var s = try newSystem(8, 2);
    defer s.deinit();
    var probe: AgeProbe = .{};
    try s.registerModifier("age", .{ .owner = &probe, .vtable = &AgeProbe.vtable });
    const one: Effect = .{
        .duration = 1,
        .lifetime = .{ .constant = 0.1 },
        .speed = .{ .constant = 0 },
        .emission = .{ .bursts = &.{.{ .count = 1 }} },
        .over_lifetime = .{ .custom = "age" },
    };
    _ = s.play(&one, .{ 0, 0 }, .{});
    const dt: f32 = 1.0 / 32.0;
    run(&s, 12, dt);
    // Spawned in step 1 and aged by that step's dt before the modifier saw it; offered at ages dt, 2dt, 3dt and 4dt = 0.125 >= 0.1,
    // the step it dies in. It is removed right after: no fifth offer.
    try testing.expectEqual(@as(usize, 4), probe.n);
    for (0..4) |k| try near(dt * @as(f32, @floatFromInt(k + 1)), probe.ages[k], 1e-6);
    try testing.expect(probe.ages[3] >= probe.lifetime and probe.ages[2] < probe.lifetime);
    try testing.expectEqual(@as(usize, 0), s.count());
}

/// Writes garbage into everything it may.
const Nasty = struct {
    const vtable: hooks.ModifierVTable = .{ .apply = apply };

    fn apply(_: *anyopaque, b: *hooks.Batch) void {
        const nan = std.math.nan(f32);
        const inf = std.math.inf(f32);
        for (b.index, 0..) |i, k| {
            switch (k % 4) {
                0 => {
                    b.x[i] = nan;
                    b.vy[i] = inf;
                    b.size[i] = nan;
                },
                1 => {
                    b.y[i] = -inf;
                    b.vx[i] = nan;
                    b.size[i] = -5;
                    b.rot[i] = inf;
                },
                2 => {
                    b.size[i] = inf;
                    b.color[i] = .{ nan, inf, 0.5, nan };
                },
                else => b.x[i] = inf, // a bad position alone, with a fine size
            }
        }
    }
};

const nasty_effect: Effect = .{
    .duration = 1,
    .looping = true,
    .lifetime = .{ .constant = 5 },
    .speed = .{ .constant = 10 },
    .size = .{ .constant = 12 },
    .emission = .{ .bursts = &.{.{ .count = 16 }} },
    .over_lifetime = .{ .custom = "nasty" },
};

test "a modifier that writes NaN, infinity and negative sizes cannot put them in the output" {
    var s = try newSystem(64, 4);
    defer s.deinit();
    var owner: u8 = 0;
    try s.registerModifier("nasty", .{ .owner = &owner, .vtable = &Nasty.vtable });
    // A second, unhooked emitter is untouched by the cleaning.
    const clean: Effect = .{ .lifetime = .{ .constant = 5 }, .speed = .{ .constant = 0 }, .size = .{ .constant = 9 }, .emission = .{ .bursts = &.{.{ .count = 4 }} } };
    _ = s.play(&nasty_effect, .{ 1, 2 }, .{});
    _ = s.play(&clean, .{ 7, 7 }, .{});
    run(&s, 5, 1.0 / 64.0);
    var out: [64]Instance = undefined;
    const n = s.emit(&out);
    try testing.expectEqual(@as(usize, 20), n);
    var nine: usize = 0;
    var hidden: usize = 0;
    for (out[0..n]) |i| {
        for ([_]f32{ i.x, i.y, i.size, i.rotation, i.color[0], i.color[1], i.color[2], i.color[3] }) |v| try testing.expect(std.math.isFinite(v));
        try testing.expect(i.size >= 0);
        if (i.size == 9) nine += 1;
        if (i.size == 0) hidden += 1;
    }
    try testing.expectEqual(@as(usize, 4), nine);
    // Every particle of the nasty emitter lost its size: a bad position (x or y NaN, infinite) hides it rather than drawing it at the origin,
    // and the quarter whose only fault was a position still had a fine size before.
    try testing.expectEqual(@as(usize, 16), hidden);
}

/// Calls into the system from a modifier, to show the release behaviour and that the flag is set while a hook runs.
const Reenter = struct {
    sys: *System,
    saw_flag: bool = false,
    play_result: ?Handle = null,
    emit_result: ?usize = null,
    const Handle = p.Handle;

    const vtable: hooks.ModifierVTable = .{ .apply = apply };

    fn apply(owner: *anyopaque, b: *hooks.Batch) void {
        _ = b;
        const self: *Reenter = @ptrCast(@alignCast(owner));
        self.saw_flag = self.sys.in_hook;
        // A debug build panics on these calls unless the test asks for the release path.
        if (builtin.mode == .debug and !System.test_release_reentry) return;
        var buf: [4]Instance = undefined;
        self.play_result = self.sys.play(&nasty_effect, .{ 0, 0 }, .{});
        self.emit_result = self.sys.emit(&buf);
        self.sys.stop(.none, .{ .clear = true });
        self.sys.clear();
        self.sys.step(0.1);
    }
};

test "the system is marked while a hook runs, and a hook that calls back is ignored in release builds" {
    var s = try newSystem(64, 4);
    defer s.deinit();
    var re: Reenter = .{ .sys = &s };
    try s.registerModifier("re", .{ .owner = &re, .vtable = &Reenter.vtable });
    const fx_re: Effect = .{ .lifetime = .{ .constant = 5 }, .speed = .{ .constant = 0 }, .emission = .{ .bursts = &.{.{ .count = 3 }} }, .over_lifetime = .{ .custom = "re" } };
    // The debug suite takes the release path too, so CI covers it.
    System.test_release_reentry = true;
    defer System.test_release_reentry = false;
    _ = s.play(&fx_re, .{ 0, 0 }, .{});
    s.step(1.0 / 64.0);
    try testing.expect(re.saw_flag);
    try testing.expect(!s.in_hook);
    try testing.expectEqual(@as(usize, 3), s.count());
    try testing.expect(re.play_result.?.isNone());
    try testing.expectEqual(@as(usize, 0), re.emit_result.?);
    try testing.expectEqual(@as(u32, 1), s.emitterCount());
}

test "a custom shape may use an arc beyond 360 degrees, and validate only asks for finite fields" {
    var s = try newSystem(256, 4);
    defer s.deinit();
    var spiral: p.examples.Spiral = .{};
    try s.registerShape("spiral", spiral.hook());
    const wide: Effect = .{
        .lifetime = .{ .constant = 5 },
        .speed = .{ .constant = 0 },
        .emission = .{ .bursts = &.{.{ .count = 80 }} },
        .shape = .{ .kind = .custom, .custom = "spiral", .radius = 50, .arc = 540, .angle = 0, .size = .{ 0, -3 } },
    };
    try p.validate(&wide, .{});
    _ = s.play(&wide, .{ 0, 0 }, .{});
    s.step(1.0 / 64.0);
    var out: [256]Instance = undefined;
    const n = s.emit(&out);
    try testing.expectEqual(@as(usize, 80), n);
    var past_half_turn: usize = 0;
    for (out[0..n]) |i| {
        const r = @sqrt(i.x * i.x + i.y * i.y);
        try testing.expect(r <= 50.01);
        if (r < 1) continue;
        // Angle (degrees) = 540 * r / 50 along the arm: compare directions, so wrapping is harmless.
        const arm = (540.0 * r / 50.0) * std.math.pi / 180.0;
        try near(@cos(arm), i.x / r, 2e-3);
        try near(@sin(arm), i.y / r, 2e-3);
        if (r > 50.0 * 360.0 / 540.0) past_half_turn += 1;
    }
    // A third of the arm lies beyond one full turn: a clamped 360 arc would not reach there.
    try testing.expect(past_half_turn > 10);
    // Built-in shapes keep their ranges; a custom one still refuses non-finite fields.
    var bad = wide;
    bad.shape.kind = .circle;
    try testing.expectError(error.InvalidEffect, p.validate(&bad, .{}));
    bad = wide;
    bad.shape.arc = std.math.nan(f32);
    try testing.expectError(error.InvalidEffect, p.validate(&bad, .{}));
    bad = wide;
    bad.shape.radius = std.math.inf(f32);
    try testing.expectError(error.InvalidEffect, p.validate(&bad, .{}));
}
