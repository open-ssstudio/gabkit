const std = @import("std");
const m = @import("motions.zig");
const Key = @import("curve.zig").Key;

const testing = std.testing;
const Motions = m.Motions;
const Spec = m.Spec;
const Handle = m.Handle;
const Rgba = m.Rgba;

fn bank(capacity: u32) !Motions {
    return Motions.init(testing.allocator, .{ .capacity = capacity, .general_capacity = capacity, .event_capacity = 16, .seed = 7 });
}

fn near(want: f32, got: ?f32) !void {
    try testing.expectApproxEqAbs(want, got.?, 1e-4);
}

fn step(b: *Motions, dt: f32) void {
    _ = b.step(dt, dt);
}

test "every value type tweens, and ints and colours round" {
    var b = try bank(8);
    defer b.deinit(testing.allocator);
    const f = try b.start(Spec.tween(f32, 10, 20, .{ .duration = 1 }));
    const v2 = try b.start(Spec.tween([2]f32, .{ 0, 100 }, .{ 10, 0 }, .{ .duration = 1 }));
    const v3 = try b.start(Spec.tween([3]f32, .{ 0, 0, 0 }, .{ 1, 2, 3 }, .{ .duration = 1 }));
    const v4 = try b.start(Spec.tween([4]f32, .{ 1, 1, 1, 1 }, .{ 0, 0, 0, 0 }, .{ .duration = 1 }));
    const c = try b.start(Spec.tween(Rgba, .{ .r = 0, .g = 100, .b = 255, .a = 0 }, .{ .r = 255, .g = 100, .b = 0, .a = 255 }, .{ .duration = 1 }));
    const n = try b.start(Spec.tween(i32, 0, 10, .{ .duration = 1 }));
    step(&b, 0.25);
    try near(12.5, b.get(f32, f));
    const p2 = b.get([2]f32, v2).?;
    try testing.expectApproxEqAbs(@as(f32, 2.5), p2[0], 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 75), p2[1], 1e-4);
    const p3 = b.get([3]f32, v3).?;
    try testing.expectApproxEqAbs(@as(f32, 0.75), p3[2], 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 0.75), b.get([4]f32, v4).?[3], 1e-4);
    // 255 * 0.25 = 63.75 rounds to 64; green stays 100.
    try testing.expectEqual(Rgba{ .r = 64, .g = 100, .b = 191, .a = 64 }, b.get(Rgba, c).?);
    try testing.expectEqual(@as(i32, 3), b.get(i32, n).?); // 2.5 rounds away from zero
    // A different kind reads as null.
    try testing.expectEqual(@as(?f32, null), b.get(f32, v2));
    step(&b, 1);
    try testing.expectEqual(@as(f32, 20), b.get(f32, f).?);
    try testing.expectEqual(Rgba{ .r = 255, .g = 100, .b = 0, .a = 255 }, b.get(Rgba, c).?);
    try testing.expectEqual(@as(i32, 10), b.get(i32, n).?);
}

test "every ease runs from the start to the end, and a custom curve replaces it" {
    var b = try bank(4);
    defer b.deinit(testing.allocator);
    const all = [_]m.Ease{
        .linear,      .in_sine,      .out_sine,      .in_out_sine,    .in_quad,     .out_quad,     .in_out_quad,
        .in_cubic,    .out_cubic,    .in_out_cubic,  .in_quart,       .out_quart,   .in_out_quart, .in_quint,
        .out_quint,   .in_out_quint, .in_expo,       .out_expo,       .in_out_expo, .in_circ,      .out_circ,
        .in_out_circ, .in_elastic,   .out_elastic,   .in_out_elastic, .in_back,     .out_back,     .in_out_back,
        .in_bounce,   .out_bounce,   .in_out_bounce,
    };
    for (all) |e| {
        const h = try b.start(Spec.tween(f32, 5, 9, .{ .duration = 1, .ease = e }));
        try testing.expectEqual(@as(f32, 5), b.get(f32, h).?);
        step(&b, 0.5);
        try testing.expectApproxEqAbs(5 + 4 * @import("root.zig").evaluate(e, 0.5), b.get(f32, h).?, 1e-4);
        step(&b, 0.5);
        try testing.expectEqual(@as(f32, 9), b.get(f32, h).?);
        step(&b, 0); // reaps
    }
    // A curve: up to 2 at the middle (an overshoot), back to 1 at the end.
    const keys = [_]Key{ Key.linear(0, 0), Key.linear(0.5, 2), Key.linear(1, 1) };
    const h = try b.start(Spec.tween(f32, 0, 10, .{ .duration = 1, .curve = .{ .keys = &keys }, .ease = .in_back }));
    step(&b, 0.5);
    try near(20, b.get(f32, h));
    step(&b, 0.5);
    try near(10, b.get(f32, h));
    // An invalid curve is refused.
    const bad = [_]Key{ Key.linear(1, 0), Key.linear(0, 1) };
    try testing.expectError(error.InvalidArgument, b.start(Spec.tween(f32, 0, 1, .{ .curve = .{ .keys = &bad } })));
}

test "delay shows from and reports pending; the value starts after it" {
    var b = try bank(4);
    defer b.deinit(testing.allocator);
    const h = try b.start(Spec.tween(f32, 1, 3, .{ .duration = 1, .delay = 0.5 }));
    try testing.expectEqual(m.Phase.pending, b.read(h).?.phase);
    step(&b, 0.4);
    try testing.expectEqual(m.Phase.pending, b.read(h).?.phase);
    try near(1, b.get(f32, h));
    step(&b, 0.2); // 0.1 s past the delay
    try testing.expectEqual(m.Phase.running, b.read(h).?.phase);
    try near(1.2, b.get(f32, h));
    step(&b, 1);
    try near(3, b.get(f32, h));
    try testing.expectEqual(m.Phase.settled, b.read(h).?.phase);
}

test "loops: counted restart, yoyo and incremental, and infinite" {
    var b = try bank(8);
    defer b.deinit(testing.allocator);
    const restart = try b.start(Spec.tween(f32, 0, 10, .{ .duration = 1, .loops = .{ .count = 3 } }));
    const yoyo = try b.start(Spec.tween(f32, 0, 10, .{ .duration = 1, .loops = .{ .count = 2 }, .loop_type = .yoyo }));
    const incr = try b.start(Spec.tween(f32, 0, 10, .{ .duration = 1, .loops = .{ .count = 3 }, .loop_type = .incremental }));
    const inf = try b.start(Spec.tween(f32, 0, 1, .{ .duration = 1, .loops = .infinite, .loop_type = .yoyo }));
    step(&b, 0.5);
    try near(5, b.get(f32, restart));
    try near(5, b.get(f32, yoyo));
    try near(5, b.get(f32, incr));
    step(&b, 1); // 1.5
    try near(5, b.get(f32, restart));
    try near(5, b.get(f32, yoyo)); // coming back
    try near(15, b.get(f32, incr));
    step(&b, 0.25); // 1.75
    try near(2.5, b.get(f32, yoyo));
    try near(7.5, b.get(f32, restart));
    try near(0.25, b.get(f32, inf));
    step(&b, 0.5); // 2.25: yoyo done, back at 0; restart in its third loop
    try testing.expect(!b.isActive(yoyo));
    try near(0, b.get(f32, yoyo));
    try near(2.5, b.get(f32, restart));
    try near(22.5, b.get(f32, incr));
    try near(0.25, b.get(f32, inf)); // 2.25 is the third loop (index 2), going forward
    step(&b, 5);
    try testing.expect(!b.isActive(restart));
    try testing.expectEqual(@as(f32, 10), b.get(f32, restart).?);
    try testing.expectEqual(@as(f32, 30), b.get(f32, incr).?);
    try testing.expect(b.isActive(inf));
    // Infinite loops cannot be completed.
    try testing.expect(!b.complete(inf));
    try testing.expect(b.cancel(inf));
}

test "yoyo with an even loop count ends on the start; loop events fire once per loop end" {
    var b = try bank(4);
    defer b.deinit(testing.allocator);
    const h = try b.start(Spec.tween(f32, 2, 8, .{ .duration = 1, .loops = .{ .count = 3 }, .loop_type = .restart, .loop_events = true, .user = 42 }));
    step(&b, 1.5);
    var e = b.pollEvent().?;
    try testing.expectEqual(m.EventKind.loop, e.kind);
    try testing.expectEqual(@as(u64, 42), e.user);
    try testing.expectEqual(h, e.handle);
    try testing.expectEqual(@as(?m.Event, null), b.pollEvent());
    step(&b, 0.6); // second loop ended at 2.0; third running
    try testing.expectEqual(m.EventKind.loop, b.pollEvent().?.kind);
    step(&b, 2);
    e = b.pollEvent().?;
    try testing.expectEqual(m.EventKind.completed, e.kind);
    try testing.expectEqual(@as(?m.Event, null), b.pollEvent());
    const y = try b.start(Spec.tween(f32, 0, 4, .{ .duration = 1, .loops = .{ .count = 2 }, .loop_type = .yoyo }));
    step(&b, 3);
    try near(0, b.get(f32, y));
}

test "game and real clocks advance separately" {
    var b = try bank(4);
    defer b.deinit(testing.allocator);
    const game = try b.start(Spec.tween(f32, 0, 10, .{ .duration = 1, .clock = .game }));
    const real = try b.start(Spec.tween(f32, 0, 10, .{ .duration = 1, .clock = .real }));
    // Game time paused, real time running.
    _ = b.step(0, 0.5);
    try near(0, b.get(f32, game));
    try near(5, b.get(f32, real));
    // Slow motion: game at a quarter of real time.
    _ = b.step(0.125, 0.25);
    try near(1.25, b.get(f32, game));
    try near(7.5, b.get(f32, real));
    // Bad dts do nothing.
    _ = b.step(-1, std.math.nan(f32));
    _ = b.step(std.math.inf(f32), std.math.inf(f32));
    try near(1.25, b.get(f32, game));
    try near(7.5, b.get(f32, real));
}

test "punch rings around the origin and lands on it" {
    var b = try bank(4);
    defer b.deinit(testing.allocator);
    const h = try b.start(Spec.punch([2]f32, .{ 1, 1 }, .{ 0.5, -0.5 }, .{ .duration = 1, .frequency = 2 }));
    step(&b, 0.125); // sin(pi/2) * (1 - 0.125) = 0.875
    const v = b.get([2]f32, h).?;
    try testing.expectApproxEqAbs(@as(f32, 1 + 0.5 * 0.875), v[0], 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 1 - 0.5 * 0.875), v[1], 1e-4);
    step(&b, 0.375); // half way: sin(2 pi) = 0
    try testing.expectApproxEqAbs(@as(f32, 1), b.get([2]f32, h).?[0], 1e-4);
    step(&b, 0.5);
    try testing.expectEqual([2]f32{ 1, 1 }, b.get([2]f32, h).?);
    // Incremental has no meaning for a punch.
    try testing.expectError(error.InvalidArgument, b.start(Spec.punch(f32, 0, 1, .{ .loop_type = .incremental })));
}

fn shakeTrace(seed: u64, dt: f32, out: []f32) !void {
    var b = try bank(2);
    defer b.deinit(testing.allocator);
    const h = try b.start(Spec.shake(f32, 0, 1, .{ .duration = 1, .frequency = 8, .seed = seed }));
    for (out) |*o| {
        step(&b, dt);
        o.* = b.get(f32, h) orelse 0;
    }
}

test "shake is deterministic, seed-driven, dt-independent and fades out" {
    var a: [8]f32 = undefined;
    var c: [8]f32 = undefined;
    var d: [8]f32 = undefined;
    try shakeTrace(5, 0.125, &a);
    try shakeTrace(5, 0.125, &c);
    try shakeTrace(6, 0.125, &d);
    try testing.expectEqualSlices(f32, &a, &c);
    try testing.expect(!std.mem.eql(f32, &a, &d));
    // The same time reached with finer steps gives the same value (noise is a function of the sample index).
    var fine: [16]f32 = undefined;
    try shakeTrace(5, 0.0625, &fine);
    try testing.expectApproxEqAbs(a[3], fine[7], 1e-6);
    // Strength fades linearly: the first sample is within [-1, 1] * (1 - t), the last is exactly the origin.
    for (a[0..7], 1..) |v, i| try testing.expect(@abs(v) <= 1 - @as(f32, @floatFromInt(i)) / 8 + 1e-5);
    try testing.expectEqual(@as(f32, 0), a[7]);
    // A zero seed draws from the bank's Rng: two banks with the same seed agree, different seeds differ.
    var b1 = try Motions.init(testing.allocator, .{ .capacity = 2, .general_capacity = 2, .seed = 1 });
    defer b1.deinit(testing.allocator);
    var b2 = try Motions.init(testing.allocator, .{ .capacity = 2, .general_capacity = 2, .seed = 1 });
    defer b2.deinit(testing.allocator);
    var b3 = try Motions.init(testing.allocator, .{ .capacity = 2, .general_capacity = 2, .seed = 2 });
    defer b3.deinit(testing.allocator);
    const spec = Spec.shake([3]f32, .{ 0, 0, 0 }, .{ 1, 1, 1 }, .{ .duration = 1, .frequency = 4 });
    const h1 = try b1.start(spec);
    const h2 = try b2.start(spec);
    const h3 = try b3.start(spec);
    step(&b1, 0.1);
    step(&b2, 0.1);
    step(&b3, 0.1);
    try testing.expectEqual(b1.get([3]f32, h1).?, b2.get([3]f32, h2).?);
    try testing.expect(!std.meta.eql(b1.get([3]f32, h1).?, b3.get([3]f32, h3).?));
}

test "handles: stale after finish, cancel and reuse; cancel and complete" {
    var b = try bank(2);
    defer b.deinit(testing.allocator);
    const a = try b.start(Spec.tween(f32, 0, 1, .{ .duration = 1, .user = 1 }));
    // complete: jumps to the end, event queued, handle readable until the next step.
    try testing.expect(b.isActive(a));
    try testing.expect(b.complete(a));
    try testing.expect(!b.isActive(a));
    try testing.expectEqual(@as(f32, 1), b.get(f32, a).?);
    try testing.expect(!b.complete(a));
    try testing.expect(!b.cancel(a));
    var e = b.pollEvent().?;
    try testing.expectEqual(m.EventKind.completed, e.kind);
    try testing.expectEqual(@as(u64, 1), e.user);
    step(&b, 0);
    try testing.expectEqual(@as(?f32, null), b.get(f32, a));
    // The slot is reused with a new generation; the old handle stays stale.
    const c = try b.start(Spec.tween(f32, 0, 1, .{ .duration = 1, .user = 2 }));
    try testing.expectEqual(a.index, c.index);
    try testing.expect(a.generation != c.generation);
    try testing.expect(!b.isActive(a));
    try testing.expect(!b.cancel(a));
    // cancel: stale at once, `cancelled` event, no completion.
    try testing.expect(b.cancel(c));
    try testing.expectEqual(@as(?f32, null), b.get(f32, c));
    e = b.pollEvent().?;
    try testing.expectEqual(m.EventKind.cancelled, e.kind);
    try testing.expectEqual(@as(u64, 2), e.user);
    try testing.expectEqual(@as(?m.Event, null), b.pollEvent());
    // Invalid and out-of-range handles are safe.
    try testing.expect(!b.isActive(Handle.invalid));
    try testing.expect(!b.cancel(.{ .index = 99, .generation = 1 }));
    try testing.expectEqual(@as(?m.Reading, null), b.read(Handle.invalid));
}

test "capacity is an explicit error; finished motions are reaped to make room" {
    var b = try bank(2);
    defer b.deinit(testing.allocator);
    _ = try b.start(Spec.tween(f32, 0, 1, .{ .duration = 1 }));
    const second = try b.start(Spec.tween(f32, 0, 1, .{ .duration = 0.5 }));
    try testing.expectError(error.CapacityExceeded, b.start(Spec.tween(f32, 0, 1, .{})));
    try testing.expectError(error.CapacityExceeded, b.sequence(.{}));
    step(&b, 0.5); // second finishes but lingers
    try testing.expectEqual(@as(f32, 1), b.get(f32, second).?);
    _ = try b.start(Spec.tween(f32, 0, 1, .{ .duration = 1 })); // reaps it
    try testing.expectEqual(@as(?f32, null), b.get(f32, second));
    try testing.expectError(error.CapacityExceeded, b.start(Spec.tween(f32, 0, 1, .{})));
    try testing.expectEqual(@as(u32, 2), b.used());
}

test "invalid specs are refused" {
    var b = try bank(2);
    defer b.deinit(testing.allocator);
    const nan = std.math.nan(f32);
    try testing.expectError(error.InvalidArgument, b.start(Spec.tween(f32, nan, 1, .{})));
    try testing.expectError(error.InvalidArgument, b.start(Spec.tween(f32, 0, 1, .{ .duration = -1 })));
    try testing.expectError(error.InvalidArgument, b.start(Spec.tween(f32, 0, 1, .{ .delay = nan })));
    try testing.expectError(error.InvalidArgument, b.start(Spec.tween(f32, 0, 1, .{ .loops = .{ .count = 0 } })));
    try testing.expectError(error.InvalidArgument, b.start(Spec.shake(f32, 0, 1, .{ .frequency = 0 })));
    // Zero duration completes on the first step.
    const h = try b.start(Spec.tween(f32, 0, 4, .{ .duration = 0 }));
    step(&b, 0);
    try near(4, b.get(f32, h));
    try testing.expect(!b.isActive(h));
}

test "events come out in order and a full buffer drops and counts" {
    var b = try Motions.init(testing.allocator, .{ .capacity = 8, .general_capacity = 8, .event_capacity = 2 });
    defer b.deinit(testing.allocator);
    for (0..3) |i| _ = try b.start(Spec.tween(f32, 0, 1, .{ .duration = 0.1, .user = i }));
    step(&b, 1);
    try testing.expectEqual(@as(u32, 2), b.pendingEvents());
    try testing.expectEqual(@as(u64, 1), b.events_dropped);
    var out: [4]m.Event = undefined;
    try testing.expectEqual(@as(usize, 2), b.pollEvents(&out));
    try testing.expectEqual(@as(u64, 0), out[0].user);
    try testing.expectEqual(@as(u64, 1), out[1].user);
}

test "sequence: append runs items one after another, one handle controls all" {
    var b = try bank(8);
    defer b.deinit(testing.allocator);
    const seq = try b.sequence(.{ .user = 9 });
    const a = try b.append(seq, Spec.tween(f32, 0, 10, .{ .duration = 1 }));
    const c = try b.append(seq, Spec.tween(f32, 100, 200, .{ .duration = 2, .delay = 0.5 }));
    step(&b, 0.5);
    try near(5, b.get(f32, a));
    try testing.expectEqual(m.Phase.pending, b.read(c).?.phase);
    step(&b, 0.9); // 1.4: the second item is 0.4 s into its delay
    try near(10, b.get(f32, a));
    try testing.expectEqual(m.Phase.pending, b.read(c).?.phase);
    step(&b, 1.1); // 2.5: 1.5 s into the second item, 1.0 s past its delay
    try near(150, b.get(f32, c));
    try testing.expect(b.isActive(seq) and b.isActive(a) and b.isActive(c));
    // Items cannot be controlled one by one.
    try testing.expect(!b.cancel(a));
    try testing.expect(!b.complete(c));
    step(&b, 5);
    try testing.expect(!b.isActive(seq) and !b.isActive(c));
    try near(200, b.get(f32, c));
    try testing.expectEqual(m.Phase.settled, b.read(c).?.phase);
    const e = b.pollEvent().?;
    try testing.expectEqual(m.EventKind.completed, e.kind);
    try testing.expectEqual(@as(u64, 9), e.user);
    try testing.expectEqual(@as(?m.Event, null), b.pollEvent());
    // Sequence read is null; the items go stale with the sequence.
    try testing.expectEqual(@as(?m.Reading, null), b.read(seq));
    step(&b, 0);
    try testing.expectEqual(@as(?f32, null), b.get(f32, a));
    try testing.expectEqual(@as(u32, 0), b.used());
}

test "sequence: join runs in parallel and insert places by time" {
    var b = try bank(8);
    defer b.deinit(testing.allocator);
    const seq = try b.sequence(.{});
    const a = try b.append(seq, Spec.tween(f32, 0, 1, .{ .duration = 1 }));
    const j = try b.join(seq, Spec.tween(f32, 0, 1, .{ .duration = 2 }));
    const i = try b.insert(seq, 0.5, Spec.tween(f32, 0, 1, .{ .duration = 1 }));
    const after = try b.append(seq, Spec.tween(f32, 0, 1, .{ .duration = 1 })); // after everything: starts at 2
    step(&b, 1);
    try near(1, b.get(f32, a));
    try near(0.5, b.get(f32, j));
    try near(0.5, b.get(f32, i));
    try testing.expectEqual(m.Phase.pending, b.read(after).?.phase);
    step(&b, 1.5); // 2.5
    try near(0.5, b.get(f32, after));
    try near(1, b.get(f32, j));
    step(&b, 0.5);
    try testing.expect(!b.isActive(seq));
    try near(1, b.get(f32, after));
    // Bad placements.
    const s2 = try b.sequence(.{});
    try testing.expectError(error.InvalidArgument, b.insert(s2, -1, Spec.tween(f32, 0, 1, .{})));
    // An endless item is allowed, but nothing can be appended after it.
    _ = try b.append(s2, Spec.tween(f32, 0, 1, .{ .loops = .infinite }));
    try testing.expectError(error.InvalidArgument, b.append(s2, Spec.tween(f32, 0, 1, .{})));
}

test "sequence: nested sequences, loops and yoyo of the whole timeline, complete and cancel" {
    var b = try bank(16);
    defer b.deinit(testing.allocator);
    const inner = try b.sequence(.{});
    const x = try b.append(inner, Spec.tween(f32, 0, 1, .{ .duration = 1 }));
    const y = try b.append(inner, Spec.tween(f32, 0, 1, .{ .duration = 1 }));
    const outer = try b.sequence(.{ .loops = .{ .count = 2 }, .loop_type = .yoyo });
    const first = try b.append(outer, Spec.tween(f32, 0, 10, .{ .duration = 1 }));
    try b.addSequence(outer, .append, inner);
    // Before the timeline reaches it, a nested item is pending and shows its start.
    try testing.expectEqual(m.Phase.pending, b.read(x).?.phase);
    try testing.expectEqual(m.Phase.pending, b.read(first).?.phase);
    // The nested sequence cannot be added twice or controlled alone.
    try testing.expectError(error.InvalidHandle, b.addSequence(outer, .append, inner));
    try testing.expect(!b.cancel(inner));
    try testing.expectError(error.InvalidHandle, b.addSequence(outer, .append, outer));
    step(&b, 1.5); // pass 1: first done, x half way
    try near(10, b.get(f32, first));
    try near(0.5, b.get(f32, x));
    try testing.expectEqual(m.Phase.pending, b.read(y).?.phase);
    step(&b, 1); // 2.5: y half way
    try near(1, b.get(f32, x));
    try near(0.5, b.get(f32, y));
    step(&b, 1); // 3.5 of a 3 s pass: the second pass runs backwards, 0.5 s in = timeline at 2.5
    try near(0.5, b.get(f32, y));
    step(&b, 2); // 5.5: backwards at 0.5, x half way back
    try near(5, b.get(f32, first)); // the timeline is at 0.5 s, running backwards; the nested items are before their start
    try near(0, b.get(f32, y));
    try testing.expect(b.isActive(outer));
    step(&b, 5);
    try testing.expect(!b.isActive(outer));
    // Two loops of a yoyo end back at the start of the timeline.
    try near(0, b.get(f32, first));
    try near(0, b.get(f32, y));
    // Nesting rejects a started sequence and a cycle.
    const s = try b.sequence(.{});
    _ = try b.append(s, Spec.tween(f32, 0, 1, .{ .duration = 1 }));
    step(&b, 0.1);
    try testing.expectError(error.SequenceStarted, b.append(s, Spec.tween(f32, 0, 1, .{})));
    try testing.expect(b.cancel(s));
    // complete jumps a sequence and its items to the end.
    const t = try b.sequence(.{});
    const t1 = try b.append(t, Spec.tween(f32, 0, 1, .{ .duration = 4 }));
    const t2 = try b.append(t, Spec.tween(f32, 0, 2, .{ .duration = 4 }));
    try testing.expect(b.complete(t));
    try testing.expectEqual(@as(f32, 1), b.get(f32, t1).?);
    try testing.expectEqual(@as(f32, 2), b.get(f32, t2).?);
}

test "sequence cycles are refused and cancel frees the whole timeline" {
    var b = try bank(8);
    defer b.deinit(testing.allocator);
    const a = try b.sequence(.{});
    const c = try b.sequence(.{});
    try b.addSequence(a, .append, c);
    // `c` is inside `a`: `a` cannot go into `c`, and `c` cannot be opened by its handle for a nested add either.
    try testing.expectError(error.InvalidHandle, b.addSequence(c, .append, a));
    _ = try b.append(a, Spec.tween(f32, 0, 1, .{ .duration = 1 }));
    try testing.expectEqual(@as(u32, 3), b.used());
    try testing.expect(b.cancel(a));
    try testing.expectEqual(@as(u32, 0), b.used());
    try testing.expectEqual(m.EventKind.cancelled, b.pollEvent().?.kind);
}

test "step allocates nothing" {
    var counter = testing.FailingAllocator.init(testing.allocator, .{});
    var b = try Motions.init(counter.allocator(), .{ .capacity = 32, .general_capacity = 32, .event_capacity = 8 });
    defer b.deinit(counter.allocator());
    const keys = [_]Key{ Key.linear(0, 0), Key.linear(1, 1) };
    const allocs = counter.alloc_index;
    const resizes = counter.resize_index;
    for (0..4) |_| {
        const seq = try b.sequence(.{ .loops = .{ .count = 2 }, .loop_type = .yoyo });
        _ = try b.append(seq, Spec.tween([4]f32, @splat(0), @splat(1), .{ .duration = 0.2, .curve = .{ .keys = &keys } }));
        _ = try b.join(seq, Spec.shake(f32, 0, 1, .{ .duration = 0.3 }));
        _ = try b.start(Spec.punch([2]f32, .{ 0, 0 }, .{ 1, 1 }, .{ .duration = 0.4, .loop_events = true, .loops = .{ .count = 3 } }));
        const loose = try b.start(Spec.tween(Rgba, .{ .r = 0, .g = 0, .b = 0 }, .{ .r = 255, .g = 255, .b = 255 }, .{ .loops = .infinite, .clock = .real }));
        for (0..40) |_| {
            _ = b.step(1.0 / 60.0, 1.0 / 30.0);
            while (b.pollEvent()) |_| {}
        }
        try testing.expect(b.cancel(loose));
    }
    try testing.expectEqual(allocs, counter.alloc_index);
    try testing.expectEqual(resizes, counter.resize_index);
}

fn readOf(b: *const Motions, h: Handle) m.Reading {
    return b.read(h).?;
}

test "item phases and values do not depend on the step size" {
    const small = [_]f32{0.1} ++ [_]f32{0.1} ++ [_]f32{0.1} ++ [_]f32{0.1} ++ [_]f32{0.1};
    const dts = [_][]const f32{ &(small ++ small ++ small ++ small ++ small), &.{2.5}, &.{ 0.7, 0.05, 1.75 }, &.{ 1.25, 1.25 } };
    var reads: [dts.len][3]m.Reading = undefined;
    for (dts, 0..) |steps, k| {
        var b = try bank(8);
        defer b.deinit(testing.allocator);
        const seq = try b.sequence(.{});
        const a = try b.append(seq, Spec.tween(f32, 0, 10, .{ .duration = 1 }));
        const wait = try b.append(seq, Spec.tween(f32, 0, 1, .{ .duration = 1, .delay = 0.4 }));
        const c = try b.append(seq, Spec.tween(f32, 5, 6, .{ .duration = 1 }));
        for (steps) |dt| step(&b, dt);
        reads[k] = .{ readOf(&b, a), readOf(&b, wait), readOf(&b, c) };
    }
    // At 2.5 s: `a` ended, `wait` ended (1 + 0.4 delay + 1 = 2.4), `c` started at 2.4 and runs.
    for (reads[1..]) |r| for (r, reads[0]) |got, want| {
        try testing.expectEqual(want.phase, got.phase);
        try testing.expectApproxEqAbs(want.lanes[0], got.lanes[0], 1e-4);
    };
    try testing.expectEqual(m.Phase.running, reads[0][2].phase);
    try testing.expectApproxEqAbs(@as(f32, 5.1), reads[0][2].lanes[0], 1e-4);
}

test "a step past a whole item reads like the small steps: reached, not pending" {
    var b = try bank(8);
    defer b.deinit(testing.allocator);
    const seq = try b.sequence(.{});
    const first = try b.append(seq, Spec.tween(f32, 0, 1, .{ .duration = 1 }));
    const second = try b.append(seq, Spec.tween(f32, 0, 1, .{ .duration = 1 }));
    const third = try b.append(seq, Spec.tween(f32, 0, 1, .{ .duration = 1 }));
    step(&b, 5); // finishes everything in one step
    for ([_]Handle{ first, second, third }) |h| {
        try testing.expectEqual(m.Phase.settled, readOf(&b, h).phase);
        try near(1, b.get(f32, h));
    }
}

test "complete on a looped sequence writes the final value of every item" {
    var b = try bank(8);
    defer b.deinit(testing.allocator);
    const seq = try b.sequence(.{ .loops = .{ .count = 3 } });
    const first = try b.append(seq, Spec.tween(f32, 0, 1, .{ .duration = 1 }));
    const late = try b.insert(seq, 5, Spec.tween(f32, 10, 20, .{ .duration = 1 }));
    try testing.expectEqual(m.Phase.pending, readOf(&b, late).phase);
    try testing.expect(b.complete(seq));
    try testing.expectEqual(m.Phase.settled, readOf(&b, first).phase);
    try testing.expectEqual(m.Phase.settled, readOf(&b, late).phase);
    try near(20, b.get(f32, late));
    // A later loop of a running sequence shows every item as reached.
    var c = try bank(8);
    defer c.deinit(testing.allocator);
    const looped = try c.sequence(.{ .loops = .{ .count = 2 } });
    _ = try c.append(looped, Spec.tween(f32, 0, 1, .{ .duration = 1 }));
    const tail = try c.append(looped, Spec.tween(f32, 0, 1, .{ .duration = 1 }));
    step(&c, 0.5);
    try testing.expectEqual(m.Phase.pending, readOf(&c, tail).phase);
    step(&c, 1.75); // 2.25: second loop, first item running; the tail item was reached in loop one
    try testing.expectEqual(m.Phase.running, readOf(&c, tail).phase);
}

test "hold keeps a finished timeline readable across steps and while the bank is full" {
    var b = try bank(2);
    defer b.deinit(testing.allocator);
    const a = try b.start(Spec.tween(f32, 0, 1, .{ .duration = 1 }));
    const other = try b.start(Spec.tween(f32, 0, 1, .{ .duration = 1 }));
    try testing.expect(b.hold(a));
    step(&b, 1.5);
    step(&b, 0.1);
    step(&b, 0.1); // `other` is gone; `a` is held
    try testing.expect(b.get(f32, other) == null);
    try testing.expectEqual(m.Phase.settled, readOf(&b, a).phase);
    try near(1, b.get(f32, a));
    // Starting motions when full cannot take the held slot.
    _ = try b.start(Spec.tween(f32, 0, 1, .{}));
    try testing.expectError(error.CapacityExceeded, b.start(Spec.tween(f32, 0, 1, .{})));
    try testing.expect(b.isActive(a) == false);
    b.unhold(a);
    step(&b, 0.01);
    try testing.expect(b.read(a) == null);
    // A cancelled motion loses its holds with the slot; unhold on a stale handle is harmless.
    var c = try bank(2);
    defer c.deinit(testing.allocator);
    const x = try c.start(Spec.tween(f32, 0, 1, .{}));
    try testing.expect(c.hold(x) and c.hold(x));
    try testing.expect(c.cancel(x));
    c.unhold(x);
    try testing.expectEqual(@as(u32, 0), c.used());
}

test "items of a sequence take their timing from it" {
    var b = try bank(8);
    defer b.deinit(testing.allocator);
    const seq = try b.sequence(.{});
    try testing.expectError(error.InvalidArgument, b.append(seq, Spec.tween(f32, 0, 1, .{ .clock = .real })));
    try testing.expectError(error.InvalidArgument, b.append(seq, Spec.tween(f32, 0, 1, .{ .user = 3 })));
    try testing.expectError(error.InvalidArgument, b.append(seq, Spec.tween(f32, 0, 1, .{ .loop_events = true })));
    const child = try b.sequence(.{ .clock = .real });
    try testing.expectError(error.InvalidArgument, b.addSequence(seq, .append, child));
    const child2 = try b.sequence(.{ .user = 4 });
    try testing.expectError(error.InvalidArgument, b.addSequence(seq, .append, child2));
    // The sequence itself may have them, and items keep delay, ease and loops.
    const ok = try b.sequence(.{ .clock = .real, .user = 2, .loop_events = true });
    _ = try b.append(ok, Spec.tween(f32, 0, 1, .{ .delay = 0.1, .ease = .out_quad, .loops = .{ .count = 2 } }));
    try testing.expectError(error.InvalidArgument, b.sequence(.{ .loop_type = .incremental }));
}

test "a loop that never ends needs a length" {
    var b = try bank(8);
    defer b.deinit(testing.allocator);
    try testing.expectError(error.InvalidArgument, b.start(Spec.tween(f32, 0, 1, .{ .duration = 0, .loops = .infinite })));
    try testing.expectError(error.InvalidArgument, b.start(Spec.punch(f32, 0, 1, .{ .duration = 0, .loops = .infinite })));
    // A zero-length endless sequence is cancelled at its first step, with an event, rather than completing at once.
    const seq = try b.sequence(.{ .loops = .infinite, .user = 8 });
    step(&b, 0.1);
    try testing.expect(b.read(seq) == null and !b.isActive(seq));
    try testing.expectEqual(m.EventKind.cancelled, b.pollEvent().?.kind);
    try testing.expectEqual(@as(u32, 0), b.used());
    // One with an item runs for ever.
    const real = try b.sequence(.{ .loops = .infinite });
    _ = try b.append(real, Spec.tween(f32, 0, 1, .{ .duration = 0.5 }));
    step(&b, 100);
    try testing.expect(b.isActive(real));
}

test "root controls and timeline queries reach through items" {
    var b = try bank(8);
    defer b.deinit(testing.allocator);
    const seq = try b.sequence(.{});
    const a = try b.append(seq, Spec.tween(f32, 0, 1, .{ .duration = 1 }));
    const c = try b.append(seq, Spec.tween(f32, 0, 1, .{ .duration = 1 }));
    const solo = try b.start(Spec.tween(f32, 0, 1, .{ .duration = 1 }));
    try testing.expect(b.sameSequence(a, c) and !b.sameSequence(a, solo));
    try testing.expectEqual(@as(f64, 0), b.timelineOffset(a).?);
    try testing.expectEqual(@as(f64, 1), b.timelineOffset(c).?);
    try testing.expect(!b.cancel(a));
    try testing.expect(b.cancelRoot(a));
    try testing.expect(!b.isActive(c) and !b.isActive(seq));
    try testing.expect(b.completeRoot(solo));
    try testing.expect(!b.completeRoot(solo));
}

test "punch damping is deterministic through dmath" {
    var b = try bank(4);
    defer b.deinit(testing.allocator);
    const h = try b.start(Spec.punch(f32, 1, 0.5, .{ .duration = 1, .frequency = 2, .damping = 2 }));
    step(&b, 0.125);
    // sin(pi/2) * (1 - 0.125) * exp(-0.25) * 0.5 + 1
    try testing.expectApproxEqAbs(@as(f32, 1 + 0.5 * 0.875 * @exp(@as(f32, -0.25))), b.get(f32, h).?, 1e-4);
}

test "reached follows the position in the current pass; phase stays running through later loops" {
    var b = try Motions.init(testing.allocator, .{ .capacity = 8, .general_capacity = 8 });
    defer b.deinit(testing.allocator);
    const seq = try b.sequence(.{ .loops = .{ .count = 2 } });
    const first = try b.append(seq, Spec.tween(f32, 0, 1, .{ .duration = 1 }));
    const second = try b.insert(seq, 2, Spec.tween(f32, 0, 1, .{ .duration = 1, .delay = 0.5 }));
    try testing.expectEqual(@as(?f64, 2.5), b.timelineStart(second));
    try testing.expectEqual(@as(?f64, 2), b.timelineOffset(second));
    _ = b.step(0.5, 0.5);
    try testing.expect(b.read(first).?.reached);
    try testing.expect(!b.read(second).?.reached);
    _ = b.step(2.2, 2.2); // 2.7: past the delayed start
    try testing.expect(b.read(second).?.reached);
    _ = b.step(1, 1); // 3.7: pass 1, time 0.7
    try testing.expect(b.read(first).?.reached);
    try testing.expect(!b.read(second).?.reached);
    try testing.expectEqual(m.Phase.running, b.read(second).?.phase);
}

test "holds follow a child sequence into the sequence it is nested in; the last release cancels a running timeline" {
    var b = try Motions.init(testing.allocator, .{ .capacity = 8, .general_capacity = 8, .event_capacity = 8 });
    defer b.deinit(testing.allocator);
    const outer = try b.sequence(.{});
    const child = try b.sequence(.{});
    const item = try b.append(child, Spec.tween(f32, 0, 1, .{ .duration = 1 }));
    try testing.expect(b.hold(item));
    try b.addSequence(outer, .append, child);
    _ = b.step(2, 2);
    _ = b.step(0.1, 0.1); // the held, finished outer timeline stays
    try testing.expectEqual(m.Phase.settled, b.read(item).?.phase);
    b.unhold(item);
    _ = b.step(0.1, 0.1);
    try testing.expectEqual(@as(?m.Reading, null), b.read(item));
    // releaseHold: two holders; only the last one cancels.
    const h = try b.start(Spec.tween(f32, 0, 1, .{ .duration = 5 }));
    try testing.expect(b.hold(h));
    try testing.expect(b.hold(h));
    try testing.expect(!b.releaseHold(h));
    try testing.expect(b.isActive(h));
    try testing.expect(b.releaseHold(h));
    try testing.expect(!b.isActive(h));
}

test "sine, expo and elastic eases follow the platform-independent maths" {
    const dmath = @import("gk_numeric").dmath;
    const pi: f32 = std.math.pi;
    try testing.expectEqual(dmath.sin(0.3 * pi / 2), @import("root.zig").evaluate(.out_sine, 0.3));
    try testing.expectEqual(1 - dmath.cos(0.3 * pi / 2), @import("root.zig").evaluate(.in_sine, 0.3));
    try testing.expectEqual(1 - dmath.exp2(-10 * @as(f32, 0.3)), @import("root.zig").evaluate(.out_expo, 0.3));
}

test "endLanes: where a motion settles, readable while it runs" {
    var b = try bank(8);
    defer b.deinit(testing.allocator);
    const tween = try b.start(Spec.tween(f32, 0.3, 1, .{ .duration = 1 }));
    const punch = try b.start(Spec.punch(f32, 2, 5, .{ .duration = 1 }));
    const seq = try b.sequence(.{});
    step(&b, 0.25);
    try testing.expectEqual(@as(f32, 1), b.endLanes(tween).?[0]);
    try testing.expectEqual(@as(f32, 2), b.endLanes(punch).?[0]);
    try testing.expectEqual(@as(?[4]f32, null), b.endLanes(seq));
    _ = b.cancel(tween);
    step(&b, 0.1);
    try testing.expectEqual(@as(?[4]f32, null), b.endLanes(tween));
}

/// Runs `spec` to its end and checks `endLanes` against the value the motion really finishes on.
fn expectEnd(spec: Spec, want: f32) !void {
    var b = try bank(8);
    defer b.deinit(testing.allocator);
    const h = try b.start(spec);
    try testing.expect(b.hold(h));
    try near(want, b.endLanes(h).?[0]);
    for (0..400) |_| step(&b, 0.05);
    try near(want, b.get(f32, h));
}

test "endLanes: counted loops end on their real final value" {
    const keys = [_]Key{ .{ .time = 0, .value = 0.2 }, .{ .time = 1, .value = 0.5 } };
    // restart, and a single pass
    try expectEnd(Spec.tween(f32, 1, 1.2, .{ .duration = 0.3, .loops = .{ .count = 3 } }), 1.2);
    // yoyo: an even count ends on `from`, an odd one on `to`
    try expectEnd(Spec.tween(f32, 1, 1.2, .{ .duration = 0.3, .loops = .{ .count = 2 }, .loop_type = .yoyo }), 1);
    try expectEnd(Spec.tween(f32, 1, 1.2, .{ .duration = 0.3, .loops = .{ .count = 3 }, .loop_type = .yoyo }), 1.2);
    // incremental: `to` plus the steps
    try expectEnd(Spec.tween(f32, 0.5, 1, .{ .duration = 0.3, .loops = .{ .count = 2 }, .loop_type = .incremental }), 1.5);
    // a curve whose value for 1 is not 1 (and for 0 is not 0, which a yoyo ends on)
    try expectEnd(Spec.tween(f32, 0, 10, .{ .duration = 1, .curve = .{ .keys = &keys } }), 5);
    try expectEnd(Spec.tween(f32, 0, 10, .{ .duration = 1, .loops = .{ .count = 2 }, .loop_type = .yoyo, .curve = .{ .keys = &keys } }), 2);
    // an overshooting ease still ends on `to`
    try expectEnd(Spec.tween(f32, 0, 1, .{ .duration = 0.3, .ease = .out_back }), 1);
    // a zero duration is one instantaneous pass
    try expectEnd(Spec.tween(f32, 0, 1, .{ .duration = 0, .loops = .{ .count = 2 }, .loop_type = .incremental }), 2);
}

test "endLanes: an endless motion, or an item of a looping sequence, has no end value" {
    var b = try bank(8);
    defer b.deinit(testing.allocator);
    const pulse = try b.start(Spec.tween(f32, 1, 1.1, .{ .duration = 0.3, .loops = .infinite, .loop_type = .yoyo }));
    try testing.expectEqual(@as(?[4]f32, null), b.endLanes(pulse));
    try testing.expectEqual(@as(?f64, null), b.endTime(pulse));
    const once = try b.sequence(.{});
    const a = try b.append(once, Spec.tween(f32, 0, 1, .{ .duration = 0.5 }));
    try testing.expectEqual(@as(f32, 1), b.endLanes(a).?[0]);
    try near(0.5, @floatCast(b.endTime(a).?));
    const looping = try b.sequence(.{ .loops = .{ .count = 2 }, .loop_type = .yoyo });
    const c = try b.append(looping, Spec.tween(f32, 0, 1, .{ .duration = 0.5 }));
    try testing.expectEqual(@as(?[4]f32, null), b.endLanes(c));
    const forever = try b.sequence(.{ .loops = .infinite });
    const d = try b.append(forever, Spec.tween(f32, 0, 1, .{ .duration = 0.5 }));
    try testing.expectEqual(@as(?[4]f32, null), b.endLanes(d));
}

test "the general pool is a quarter of the capacity, rounded up, unless set, and never above the capacity" {
    const cases = [_]struct { capacity: u32, general: ?u32, want: u32 }{
        .{ .capacity = 0, .general = null, .want = 0 },
        .{ .capacity = 1, .general = null, .want = 1 },
        .{ .capacity = 4, .general = null, .want = 1 },
        .{ .capacity = 5, .general = null, .want = 2 },
        .{ .capacity = 256, .general = null, .want = 64 },
        .{ .capacity = 255, .general = null, .want = 64 },
        .{ .capacity = 10, .general = 3, .want = 3 },
        .{ .capacity = 10, .general = 10, .want = 10 },
        .{ .capacity = 10, .general = 99, .want = 10 },
        .{ .capacity = 10, .general = 0, .want = 0 },
    };
    for (cases) |cs| {
        var b = try Motions.init(testing.allocator, .{ .capacity = cs.capacity, .general_capacity = cs.general });
        defer b.deinit(testing.allocator);
        try testing.expectEqual(cs.capacity, b.capacity());
        try testing.expectEqual(cs.want, b.generalCapacity());
        try testing.expectEqual(@as(u32, 0), b.generalUsed());
    }
}

/// What a failed start must leave alone.
const PoolState = struct {
    used: u32,
    general_used: u32,
    free_len: u32,
    gfree_len: u32,
    free: [8]u32,
    gfree: [8]u32,
    bits: [4]u64,

    fn of(b: *const Motions) PoolState {
        var s: PoolState = .{ .used = b.used(), .general_used = b.generalUsed(), .free_len = b.free_len, .gfree_len = b.gfree_len, .free = @splat(0), .gfree = @splat(0), .bits = @splat(0) };
        @memcpy(s.free[0..b.free_len], b.free[0..b.free_len]);
        @memcpy(s.gfree[0..b.gfree_len], b.col.g.free[0..b.gfree_len]);
        @memcpy(&s.bits, b.bits[0..4]);
        return s;
    }
};

test "a full general pool refuses sequences and general motions and changes nothing" {
    var b = try Motions.init(testing.allocator, .{ .capacity = 8, .general_capacity = 2 });
    defer b.deinit(testing.allocator);
    const seq = try b.sequence(.{});
    const item = try b.append(seq, Spec.tween(f32, 0, 1, .{ .duration = 1 }));
    try testing.expectEqual(@as(u32, 2), b.generalUsed());
    const before = PoolState.of(&b);
    const curve = [_]Key{ Key.linear(0, 0), Key.linear(1, 1) };
    try testing.expectError(error.CapacityExceeded, b.sequence(.{}));
    try testing.expectError(error.CapacityExceeded, b.start(Spec.punch(f32, 0, 1, .{})));
    try testing.expectError(error.CapacityExceeded, b.start(Spec.shake(f32, 0, 1, .{})));
    try testing.expectError(error.CapacityExceeded, b.start(Spec.tween(f32, 0, 1, .{ .curve = .{ .keys = &curve } })));
    try testing.expectError(error.CapacityExceeded, b.start(Spec.tween(f32, 0, 1, .{ .duration = 0 })));
    try testing.expectError(error.CapacityExceeded, b.append(seq, Spec.tween(f32, 0, 1, .{})));
    try testing.expectError(error.CapacityExceeded, b.join(seq, Spec.tween(f32, 0, 1, .{})));
    try testing.expectError(error.CapacityExceeded, b.insert(seq, 1, Spec.tween(f32, 0, 1, .{})));
    try testing.expectEqualDeep(before, PoolState.of(&b));
    // The sequence still runs as it was built.
    try testing.expectEqual(@as(?f64, 1), b.endTime(item));
}

test "a refused general start leaves a finished plain tween readable" {
    var b = try Motions.init(testing.allocator, .{ .capacity = 8, .general_capacity = 1 });
    defer b.deinit(testing.allocator);
    _ = try b.start(Spec.punch(f32, 0, 1, .{ .duration = 5 }));
    const plain = try b.start(Spec.tween(f32, 0, 10, .{ .duration = 0.1 }));
    _ = b.step(1, 1);
    // Finished, and it lingers until the next step.
    try testing.expectEqual(@as(?f32, 10), b.get(f32, plain));
    const before = PoolState.of(&b);
    const curve = [_]Key{ Key.linear(0, 0), Key.linear(1, 1) };
    try testing.expectError(error.CapacityExceeded, b.start(Spec.punch(f32, 0, 1, .{})));
    try testing.expectError(error.CapacityExceeded, b.start(Spec.tween(f32, 0, 1, .{ .curve = .{ .keys = &curve } })));
    try testing.expectError(error.CapacityExceeded, b.sequence(.{}));
    try testing.expectEqualDeep(before, PoolState.of(&b));
    try testing.expectEqual(@as(?f32, 10), b.get(f32, plain));
}

test "a refused general start with the main pool full too changes nothing" {
    var b = try Motions.init(testing.allocator, .{ .capacity = 3, .general_capacity = 1 });
    defer b.deinit(testing.allocator);
    _ = try b.start(Spec.punch(f32, 0, 1, .{ .duration = 5 }));
    const done = try b.start(Spec.tween(f32, 0, 10, .{ .duration = 0.1 }));
    _ = try b.start(Spec.tween(f32, 0, 10, .{ .duration = 5 }));
    _ = b.step(1, 1);
    try testing.expectEqual(@as(u32, 3), b.used());
    const before = PoolState.of(&b);
    try testing.expectError(error.CapacityExceeded, b.start(Spec.shake(f32, 0, 1, .{})));
    try testing.expectEqualDeep(before, PoolState.of(&b));
    try testing.expectEqual(@as(?f32, 10), b.get(f32, done));
    // A plain tween still gets the room a finished one lingers in.
    _ = try b.start(Spec.tween(f32, 0, 1, .{ .duration = 1 }));
    try testing.expectEqual(@as(?f32, null), b.get(f32, done));
}

test "plain tweens start while the general pool is full" {
    var b = try Motions.init(testing.allocator, .{ .capacity = 8, .general_capacity = 1 });
    defer b.deinit(testing.allocator);
    _ = try b.start(Spec.punch(f32, 0, 1, .{}));
    try testing.expectError(error.CapacityExceeded, b.start(Spec.shake(f32, 0, 1, .{})));
    for (0..7) |_| _ = try b.start(Spec.tween(f32, 0, 1, .{ .duration = 1 }));
    try testing.expectEqual(@as(u32, 8), b.used());
    try testing.expectEqual(@as(u32, 1), b.generalUsed());
    try testing.expectError(error.CapacityExceeded, b.start(Spec.tween(f32, 0, 1, .{ .duration = 1 })));
}

test "general slots are reused after a motion finishes and after one is cancelled" {
    var b = try Motions.init(testing.allocator, .{ .capacity = 4, .general_capacity = 1 });
    defer b.deinit(testing.allocator);
    const first = try b.start(Spec.punch(f32, 0, 1, .{ .duration = 0.5 }));
    try testing.expectError(error.CapacityExceeded, b.sequence(.{}));
    // Finished: the slot lingers until the next step, then both of its slots are free.
    _ = b.step(1, 1);
    try testing.expectEqual(@as(u32, 1), b.generalUsed());
    _ = b.step(0.1, 0.1);
    try testing.expectEqual(@as(u32, 0), b.generalUsed());
    try testing.expectEqual(@as(u32, 0), b.used());
    const seq = try b.sequence(.{});
    try testing.expect(b.get(f32, first) == null);
    try testing.expectError(error.CapacityExceeded, b.start(Spec.shake(f32, 0, 1, .{})));
    // Cancelled: the general slot is free at once.
    try testing.expect(b.cancel(seq));
    try testing.expectEqual(@as(u32, 0), b.generalUsed());
    _ = try b.start(Spec.shake(f32, 0, 1, .{}));
    try testing.expectEqual(@as(u32, 1), b.generalUsed());
    // A finished motion that nobody has stepped past yet is reaped to make room.
    _ = b.step(10, 10);
    try testing.expectEqual(@as(u32, 1), b.generalUsed());
    _ = try b.sequence(.{});
    try testing.expectEqual(@as(u32, 1), b.generalUsed());
}

test "a sequence frees the general slots of its items with its own" {
    var b = try Motions.init(testing.allocator, .{ .capacity = 8, .general_capacity = 4 });
    defer b.deinit(testing.allocator);
    const seq = try b.sequence(.{});
    for (0..3) |_| _ = try b.append(seq, Spec.tween(f32, 0, 1, .{ .duration = 0.25 }));
    try testing.expectEqual(@as(u32, 4), b.generalUsed());
    try testing.expectEqual(@as(u32, 4), b.used());
    try testing.expect(b.cancel(seq));
    try testing.expectEqual(@as(u32, 0), b.generalUsed());
    try testing.expectEqual(@as(u32, 0), b.used());
}

test "capacity 1: one motion, and the general pool is that slot" {
    var b = try Motions.init(testing.allocator, .{ .capacity = 1 });
    defer b.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 1), b.generalCapacity());
    const plain = try b.start(Spec.tween(f32, 0, 1, .{ .duration = 1 }));
    try testing.expectEqual(@as(u32, 0), b.generalUsed());
    try testing.expectError(error.CapacityExceeded, b.sequence(.{}));
    try testing.expect(b.cancel(plain));
    const seq = try b.sequence(.{});
    try testing.expectEqual(@as(u32, 1), b.generalUsed());
    try testing.expectError(error.CapacityExceeded, b.append(seq, Spec.tween(f32, 0, 1, .{})));
    try testing.expectError(error.CapacityExceeded, b.start(Spec.tween(f32, 0, 1, .{})));
    try testing.expect(b.cancel(seq));
    _ = try b.start(Spec.tween(f32, 0, 1, .{}));
}
