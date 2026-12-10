//! Tests of what 0.3.0 added to `Motions`: flip loops and a delay on every loop, gaps and endless items in sequences,
//! pause, seek, speed and reverse, rotations, game vector types and 64-bit values, the ring, and callbacks.

const std = @import("std");
const m = @import("motions.zig");
const motion = @import("root.zig");
const Key = @import("curve.zig").Key;

const testing = std.testing;
const Motions = m.Motions;
const Spec = m.Spec;
const Handle = m.Handle;

fn bank(capacity: u32) !Motions {
    return Motions.init(testing.allocator, .{ .capacity = capacity, .general_capacity = capacity, .event_capacity = 16, .seed = 7 });
}

fn near(want: f32, got: ?f32) !void {
    try testing.expectApproxEqAbs(want, got.?, 1e-4);
}

fn step(b: *Motions, dt: f32) void {
    _ = b.step(dt, dt);
}

fn bitsOf(v: ?f32) u32 {
    return @bitCast(v.?);
}

test "flip: odd loops show 1 - ease(t), and an even count ends on the start" {
    var b = try bank(8);
    defer b.deinit(testing.allocator);
    const h = try b.start(Spec.tween(f32, 0, 10, .{ .duration = 1, .ease = .in_quad, .loops = .{ .count = 2 }, .loop_type = .flip }));
    const yoyo = try b.start(Spec.tween(f32, 0, 10, .{ .duration = 1, .ease = .in_quad, .loops = .{ .count = 2 }, .loop_type = .yoyo }));
    // Flip loops take the general path; the yoyo stays packed.
    try testing.expectEqual(@as(u32, 1), b.generalUsed());
    try testing.expectEqual(@as(f32, 0), b.endLanes(h).?[0]);
    step(&b, 0.5);
    try near(2.5, b.get(f32, h));
    step(&b, 1);
    // Loop 1 at t = 0.5: the flip shows 1 - in_quad(0.5), the yoyo in_quad(1 - 0.5).
    try near(7.5, b.get(f32, h));
    try near(2.5, b.get(f32, yoyo));
    step(&b, 0.5);
    try testing.expectEqual(@as(?f32, 0), b.get(f32, h));
    try testing.expect(!b.isActive(h));
    // Tweens only, and not on a whole sequence.
    try testing.expectError(error.InvalidArgument, b.start(Spec.punch(f32, 0, 1, .{ .loop_type = .flip })));
    try testing.expectError(error.InvalidArgument, b.sequence(.{ .loop_type = .flip }));
}

test "a delay on every loop waits before each loop and shows the start of the coming one" {
    var b = try bank(8);
    defer b.deinit(testing.allocator);
    const opt: m.Options = .{ .duration = 1, .delay = 0.5, .delay_every_loop = true, .loops = .{ .count = 2 } };
    const h = try b.start(Spec.tween(f32, 0, 10, opt));
    var yo = opt;
    yo.loop_type = .yoyo;
    const y = try b.start(Spec.tween(f32, 0, 10, yo));
    try testing.expectEqual(@as(?f64, 3), b.totalDuration(h));
    try testing.expectEqual(@as(?f64, 3), b.endTime(h));
    step(&b, 0.25);
    try testing.expectEqual(m.Phase.pending, b.read(h).?.phase);
    step(&b, 0.75); // 1.0: half of loop 0
    try near(5, b.get(f32, h));
    step(&b, 0.75); // 1.75: loop 1 waits
    try near(0, b.get(f32, h));
    try near(10, b.get(f32, y));
    try testing.expectEqual(@as(?u32, 1), b.completedLoops(h));
    try testing.expectEqual(m.Phase.running, b.read(h).?.phase);
    step(&b, 0.75); // 2.5: half of loop 1
    try near(5, b.get(f32, h));
    try near(5, b.get(f32, y));
    step(&b, 0.5);
    try testing.expect(!b.isActive(h));
    try testing.expectEqual(@as(?f32, 10), b.get(f32, h));
    try testing.expectEqual(@as(?u32, 2), b.completedLoops(h));
}

test "appendInterval leaves a gap that the next append waits for and that the sequence waits out" {
    var b = try bank(8);
    defer b.deinit(testing.allocator);
    const seq = try b.sequence(.{});
    _ = try b.append(seq, Spec.tween(f32, 0, 1, .{ .duration = 1 }));
    try b.appendInterval(seq, 0.5);
    const j = try b.join(seq, Spec.tween(f32, 0, 1, .{ .duration = 0.25 })); // at the start of the gap
    const c = try b.append(seq, Spec.tween(f32, 0, 1, .{ .duration = 1 })); // after the gap
    try testing.expectEqual(@as(?f64, 2.5), b.duration(seq));
    try testing.expectEqual(@as(?f64, 1), b.timelineStart(j));
    try testing.expectEqual(@as(?f64, 1.5), b.timelineStart(c));
    try testing.expectError(error.InvalidArgument, b.appendInterval(seq, -1));
    step(&b, 2);
    try near(0.5, b.get(f32, c));
    try testing.expectError(error.SequenceStarted, b.appendInterval(seq, 1));

    const tail = try b.sequence(.{});
    _ = try b.append(tail, Spec.tween(f32, 0, 1, .{ .duration = 1 }));
    try b.appendInterval(tail, 1);
    step(&b, 1.5);
    try testing.expect(b.isActive(tail));
    step(&b, 0.5);
    try testing.expect(!b.isActive(tail));
}

test "an endless item keeps its sequence running until it is cancelled" {
    var b = try bank(8);
    defer b.deinit(testing.allocator);
    const seq = try b.sequence(.{ .delay = 0.5 });
    const pulse = try b.append(seq, Spec.tween(f32, 0, 1, .{ .duration = 1, .loops = .infinite, .loop_type = .yoyo }));
    const other = try b.join(seq, Spec.tween(f32, 0, 10, .{ .duration = 2 }));
    try testing.expectError(error.InvalidArgument, b.append(seq, Spec.tween(f32, 0, 1, .{})));
    try testing.expect(std.math.isInf(b.totalDuration(seq).?));
    try testing.expect(!b.complete(seq));
    step(&b, 3); // 2.5 s into the timeline: the yoyo is half way through loop 2
    try near(0.5, b.get(f32, pulse));
    try near(10, b.get(f32, other));
    try testing.expectEqual(@as(f64, 0.5), b.read(pulse).?.start);
    step(&b, 100);
    try testing.expect(b.isActive(seq));
    try testing.expect(b.cancel(seq));
}

test "pause holds a plain tween, which moves to the general pool, and it goes on with the same bits" {
    var b = try bank(8);
    defer b.deinit(testing.allocator);
    var r = try bank(8);
    defer r.deinit(testing.allocator);
    const spec = Spec.tween([2]f32, .{ 0, 3 }, .{ 10, -3 }, .{ .duration = 2, .ease = .out_cubic });
    const h = try b.start(spec);
    const ref = try r.start(spec);
    step(&b, 0.5);
    step(&r, 0.5);
    try b.pause(h);
    try testing.expect(b.isPaused(h));
    try testing.expectEqual(@as(u32, 1), b.generalUsed());
    const held = b.get([2]f32, h).?;
    for (0..3) |_| step(&b, 0.25);
    try testing.expectEqual(held, b.get([2]f32, h).?);
    try testing.expect(b.isActive(h));
    try b.unpause(h);
    for (0..4) |_| {
        step(&b, 0.1);
        step(&r, 0.1);
        try testing.expectEqual(r.get([2]f32, ref).?, b.get([2]f32, h).?);
        try testing.expectEqual(r.time(ref), b.time(h));
    }
    // A full general pool refuses the move and leaves the tween as it was.
    var full = try Motions.init(testing.allocator, .{ .capacity = 4, .general_capacity = 1 });
    defer full.deinit(testing.allocator);
    _ = try full.start(Spec.punch(f32, 0, 1, .{}));
    const plain = try full.start(Spec.tween(f32, 0, 1, .{}));
    try testing.expectError(error.CapacityExceeded, full.pause(plain));
    try testing.expectError(error.CapacityExceeded, full.setSpeed(plain, 2));
    try testing.expect(!full.isPaused(plain));
    // Items are controlled through their sequence.
    const seq = try b.sequence(.{});
    const item = try b.append(seq, Spec.tween(f32, 0, 1, .{}));
    try testing.expectError(error.InvalidHandle, b.pause(item));
    try b.pause(seq);
    try testing.expect(b.isPaused(item));
}

// A general root takes the simple step only while it is neither paused nor sped: the two paths must agree.
test "a sequence paused and sped, then back to speed 1, goes on with the bits of one that never was" {
    var b = try bank(8);
    defer b.deinit(testing.allocator);
    var r = try bank(8);
    defer r.deinit(testing.allocator);
    var seqs: [2]Handle = undefined;
    var items: [2][2]Handle = undefined;
    for ([_]*Motions{ &b, &r }, &seqs, &items) |bk, *seq, *hs| {
        seq.* = try bk.sequence(.{ .loops = .{ .count = 3 }, .loop_type = .yoyo, .loop_events = true });
        hs[0] = try bk.append(seq.*, Spec.punch(f32, 0, 2, .{ .duration = 0.5, .frequency = 3 }));
        hs[1] = try bk.join(seq.*, Spec.tween(f32, 1, 4, .{ .duration = 0.75, .ease = .in_out_sine }));
    }
    step(&b, 0.25);
    try b.setSpeed(seqs[0], 2);
    step(&b, 0.125);
    try b.pause(seqs[0]);
    step(&b, 0.5);
    try b.unpause(seqs[0]);
    try b.setSpeed(seqs[0], 1);
    // `b` is now at 0.5 s, like `r` after the same total.
    step(&r, 0.5);
    for (0..12) |_| {
        step(&b, 0.1);
        step(&r, 0.1);
        for (items[0], items[1]) |x, y| try testing.expectEqual(bitsOf(r.get(f32, y)), bitsOf(b.get(f32, x)));
        try testing.expectEqual(r.pendingEvents(), b.pendingEvents());
    }
}

test "seek shows the values of a time at once, reports no loop events, and completes at the end" {
    var b = try bank(8);
    defer b.deinit(testing.allocator);
    var r = try bank(8);
    defer r.deinit(testing.allocator);
    const spec = Spec.tween(f32, 0, 10, .{ .duration = 1, .loops = .{ .count = 3 }, .loop_events = true, .ease = .in_out_sine });
    const h = try b.start(spec);
    const ref = try r.start(spec);
    step(&r, 0.5);
    step(&r, 0.25);
    try b.seek(h, 0.75);
    try testing.expectEqual(bitsOf(r.get(f32, ref)), bitsOf(b.get(f32, h)));
    // A seek leaves a plain tween packed.
    try testing.expectEqual(@as(u32, 0), b.generalUsed());
    try b.seek(h, 1.5);
    try testing.expectEqual(@as(?u32, 1), b.completedLoops(h));
    try testing.expectEqual(@as(?f64, 1.5), b.time(h));
    try testing.expectEqual(@as(u32, 0), b.pendingEvents());
    step(&b, 0.25);
    try testing.expectEqual(@as(u32, 0), b.pendingEvents());
    try b.seek(h, 0.25);
    try testing.expectEqual(@as(?u32, 0), b.completedLoops(h));
    step(&b, 1);
    try testing.expectEqual(m.EventKind.loop, b.pollEvent().?.kind);
    try testing.expectError(error.InvalidArgument, b.seek(h, -1));
    try testing.expectError(error.InvalidArgument, b.seek(h, std.math.nan(f64)));
    try b.seek(h, 99);
    try testing.expectEqual(m.EventKind.completed, b.pollEvent().?.kind);
    try testing.expectEqual(@as(?f32, 10), b.get(f32, h));
    try testing.expect(!b.isActive(h));
    try testing.expectError(error.InvalidHandle, b.seek(h, 0));
    try testing.expectEqual(@as(?f64, 1), b.duration(h));
    try testing.expectEqual(@as(?f64, 3), b.totalDuration(h));
}

test "seek on a sequence evaluates every item at that time" {
    var b = try bank(8);
    defer b.deinit(testing.allocator);
    const seq = try b.sequence(.{ .loops = .{ .count = 2 } });
    const a = try b.append(seq, Spec.tween(f32, 0, 1, .{ .duration = 1 }));
    const c = try b.append(seq, Spec.tween(f32, 0, 1, .{ .duration = 1 }));
    try b.seek(seq, 2.5);
    try near(0.5, b.get(f32, a));
    try near(0, b.get(f32, c));
    try testing.expectEqual(@as(?u32, 1), b.completedLoops(seq));
    try testing.expectError(error.SequenceStarted, b.append(seq, Spec.tween(f32, 0, 1, .{})));
}

test "speed scales the dt, and a negative speed plays backwards to the start, with no loop events" {
    var b = try bank(8);
    defer b.deinit(testing.allocator);
    var r = try bank(8);
    defer r.deinit(testing.allocator);
    const spec = Spec.tween(f32, 0, 8, .{ .duration = 1, .ease = .out_quad });
    const h = try b.start(spec);
    const ref = try r.start(spec);
    try b.setSpeed(h, 2);
    try testing.expectEqual(@as(?f32, 2), b.speed(h));
    step(&b, 0.125);
    step(&r, 0.25);
    try testing.expectEqual(bitsOf(r.get(f32, ref)), bitsOf(b.get(f32, h)));
    try b.setSpeed(h, -1);
    step(&b, 0.125);
    try testing.expectEqual(@as(?f64, 0.125), b.time(h));
    step(&b, 0.5);
    try testing.expect(!b.isActive(h));
    try testing.expectEqual(@as(?f32, 0), b.get(f32, h));
    try testing.expectEqual(m.EventKind.completed, b.pollEvent().?.kind);
    try testing.expectError(error.InvalidArgument, b.setSpeed(ref, std.math.inf(f32)));
    // Backwards at time zero, a step of no time leaves it running; the next real step ends it.
    const z = try b.start(Spec.tween(f32, 0, 1, .{ .duration = 1 }));
    try b.setSpeed(z, -1);
    step(&b, 0);
    try testing.expect(b.isActive(z));
    step(&b, 0.1);
    try testing.expect(!b.isActive(z));
    try testing.expectEqual(m.EventKind.completed, b.pollEvent().?.kind);
    // Speed 1 on a plain tween changes nothing.
    try r.setSpeed(ref, 1);
    try testing.expectEqual(@as(u32, 0), r.generalUsed());

    const l = try b.start(Spec.tween(f32, 0, 1, .{ .duration = 1, .loops = .{ .count = 3 }, .loop_events = true }));
    try b.seek(l, 2.5);
    try b.setSpeed(l, -1);
    step(&b, 1);
    step(&b, 1);
    try testing.expectEqual(@as(?u32, 0), b.completedLoops(l));
    try testing.expectEqual(@as(u32, 0), b.pendingEvents());
    try b.setSpeed(l, 1);
    step(&b, 1);
    try testing.expectEqual(m.EventKind.loop, b.pollEvent().?.kind);
    _ = b.cancel(l);
    while (b.pollEvent()) |_| {}

    // A sequence played backwards ends with every item on its start.
    const seq = try b.sequence(.{});
    const a = try b.append(seq, Spec.tween(f32, 3, 4, .{ .duration = 1 }));
    const c = try b.append(seq, Spec.tween(f32, 5, 6, .{ .duration = 1 }));
    try b.seek(seq, 1.5);
    try b.setSpeed(seq, -2);
    step(&b, 1);
    try testing.expect(!b.isActive(seq));
    try testing.expectEqual(@as(?f32, 3), b.get(f32, a));
    try testing.expectEqual(@as(?f32, 5), b.get(f32, c));
    while (b.pollEvent()) |_| {}

    // A looping sequence played backwards goes back through its loops, with no loop events, and ends on its start.
    const looped = try b.sequence(.{ .loops = .{ .count = 3 }, .loop_events = true });
    const x = try b.append(looped, Spec.tween(f32, 0, 1, .{ .duration = 1 }));
    const y = try b.append(looped, Spec.tween(f32, 10, 20, .{ .duration = 1 }));
    try b.seek(looped, 5.5); // loop 2, half way through y
    try near(15, b.get(f32, y));
    try b.setSpeed(looped, -1);
    step(&b, 1); // 4.5: loop 2, half way through x
    try near(0.5, b.get(f32, x));
    try testing.expectEqual(@as(?u32, 2), b.completedLoops(looped));
    step(&b, 2); // 2.5: loop 1
    try near(0.5, b.get(f32, x));
    try testing.expectEqual(@as(?u32, 1), b.completedLoops(looped));
    try testing.expectEqual(@as(u32, 0), b.pendingEvents());
    step(&b, 3);
    try testing.expect(!b.isActive(looped));
    try testing.expectEqual(@as(?f32, 0), b.get(f32, x));
    try testing.expectEqual(@as(?f32, 10), b.get(f32, y));
    try testing.expectEqual(m.EventKind.completed, b.pollEvent().?.kind);
    try testing.expectEqual(@as(?m.Event, null), b.pollEvent());
}

test "a rotation runs the shorter way round and reads normalised" {
    var b = try bank(8);
    defer b.deinit(testing.allocator);
    const s = @sqrt(0.5);
    // The same quarter turn about z, written on the far side: the tween still turns 90 degrees, not 270.
    const h = try b.start(Spec.tween(m.Quat, .{}, .{ .z = -s, .w = -s }, .{ .duration = 1 }));
    try testing.expectEqual(m.Kind.quat, b.read(h).?.kind);
    step(&b, 0.5);
    const q = b.get(m.Quat, h).?;
    try testing.expectApproxEqAbs(@as(f32, 0.38268343), q.z, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.92387953), q.w, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 1), q.x * q.x + q.y * q.y + q.z * q.z + q.w * q.w, 1e-6);
    step(&b, 0.5);
    const end = b.get(m.Quat, h).?;
    try testing.expectApproxEqAbs(s, end.z, 1e-6);
    try testing.expectError(error.InvalidArgument, b.start(Spec.punch(m.Quat, .{}, .{ .z = 1 }, .{})));
    try testing.expectError(error.InvalidArgument, b.start(Spec.tween(m.Quat, .{ .w = 0 }, .{}, .{})));
}

test "an extern struct of f32 tweens like the array of the same length" {
    const V2 = extern struct { x: f32, y: f32 };
    const V1 = extern struct { v: f32 };
    var b = try bank(8);
    defer b.deinit(testing.allocator);
    const h = try b.start(Spec.tween(V2, .{ .x = 0, .y = 2 }, .{ .x = 4, .y = 0 }, .{ .duration = 1 }));
    const one = try b.start(Spec.tween(V1, .{ .v = 1 }, .{ .v = 3 }, .{ .duration = 1 }));
    step(&b, 0.5);
    try testing.expectEqual(V2{ .x = 2, .y = 1 }, b.get(V2, h).?);
    try testing.expectEqual([2]f32{ 2, 1 }, b.get([2]f32, h).?);
    try testing.expectEqual(V1{ .v = 2 }, b.get(V1, one).?);
    try testing.expectEqual(@as(?f32, 2), b.get(f32, one));
}

test "f64 and i64 run in double precision" {
    var b = try bank(8);
    defer b.deinit(testing.allocator);
    const big: f64 = 1e12;
    const h = try b.start(Spec.tween(f64, big, big + 1, .{ .duration = 1 }));
    const n: i64 = 1 << 40;
    const i = try b.start(Spec.tween(i64, n, n + 100, .{ .duration = 1 }));
    const p = try b.start(Spec.punch(f64, big, 2, .{ .duration = 1 }));
    try testing.expectEqual(@as(u32, 3), b.generalUsed());
    step(&b, 0.5);
    try testing.expectEqual(@as(?f64, big + 0.5), b.get(f64, h));
    try testing.expectEqual(@as(?i64, n + 50), b.get(i64, i));
    const r = b.read(h).?;
    try testing.expectEqual(@as(f32, @floatCast(big + 0.5)), r.lanes[0]);
    try testing.expectEqual([3]f32{ 0, 0, 0 }, r.lanes[1..4].*);
    try testing.expectEqual(@as(?f32, null), b.get(f32, h));
    try testing.expectEqual(@as(?f64, null), b.get(f64, i));
    try testing.expectEqual(@as(f32, @floatCast(big + 1)), b.endLanes(h).?[0]);
    step(&b, 0.5);
    try testing.expectEqual(@as(?f64, big + 1), b.get(f64, h));
    try testing.expectEqual(@as(?i64, n + 100), b.get(i64, i));
    try testing.expectEqual(@as(?f64, big), b.get(f64, p));
    try testing.expectError(error.InvalidArgument, b.start(Spec.tween(f64, 0, std.math.inf(f64), .{})));
    try testing.expectError(error.InvalidArgument, b.start(Spec.tween(f64, -std.math.floatMax(f64), std.math.floatMax(f64), .{})));
}

test "a ring is the motion standard's formula, bit for bit, and lands on its origin" {
    var b = try bank(8);
    defer b.deinit(testing.allocator);
    const h = try b.start(Spec.ring(f32, 1, 0.3, .{ .duration = 1, .frequency = 3, .decay = 0.12 }));
    var t: f64 = 0;
    for (0..63) |_| {
        step(&b, 1.0 / 64.0);
        t += 1.0 / 64.0;
        const want: f32 = 1 + 0.3 * motion.wobble(@floatCast(t), 3, 0.12);
        try testing.expectEqual(@as(u32, @bitCast(want)), bitsOf(b.get(f32, h)));
    }
    step(&b, 1.0 / 64.0);
    try testing.expect(!b.isActive(h));
    try testing.expectEqual(@as(?f32, 1), b.get(f32, h));
    try testing.expectEqual(@as(f32, 1), b.endLanes(h).?[0]);
    try testing.expectError(error.InvalidArgument, b.start(Spec.ring(f32, 0, 1, .{ .decay = 0 })));
    // A frequency that does not fit a whole number of swings in the duration still ends at rest, in f32 and in f64.
    const odd = try b.start(Spec.ring(f32, 2, 0.5, .{ .duration = 0.55, .frequency = 2.3, .decay = 0.4 }));
    const wide = try b.start(Spec.ring(f64, 1e12, 3, .{ .duration = 0.55, .frequency = 2.3, .decay = 0.4, .loops = .{ .count = 2 } }));
    step(&b, 0.5);
    try testing.expect(b.get(f32, odd).? != 2);
    step(&b, 0.5);
    try testing.expectEqual(@as(?f32, 2), b.get(f32, odd));
    step(&b, 0.25);
    try testing.expectEqual(@as(?f64, 1e12), b.get(f64, wide));
}

const Log = struct {
    kinds: [16]m.EventKind = undefined,
    users: [16]u64 = undefined,
    n: usize = 0,
    /// Read at each call: the value of `watch` in `bank`.
    bank: ?*Motions = null,
    watch: Handle = Handle.invalid,
    seen: [16]?f32 = undefined,
    /// Cancelled from the first callback.
    victim: Handle = Handle.invalid,

    fn record(ctx: ?*anyopaque, e: m.Event) void {
        const log: *Log = @ptrCast(@alignCast(ctx.?));
        log.kinds[log.n] = e.kind;
        log.users[log.n] = e.user;
        log.seen[log.n] = if (log.bank) |bk| bk.get(f32, log.watch) else null;
        log.n += 1;
        if (log.bank) |bk| if (bk.isActive(log.victim)) {
            _ = bk.cancel(log.victim);
        };
    }

    fn callback(log: *Log) m.Callback {
        return .{ .function = record, .context = log };
    }
};

test "callbacks run at the end of step, in event order, after every motion advanced" {
    var b = try Motions.init(testing.allocator, .{ .capacity = 8, .general_capacity = 8, .event_capacity = 16, .callback_capacity = 4 });
    defer b.deinit(testing.allocator);
    var log: Log = .{};
    const cb = log.callback();
    _ = try b.start(Spec.tween(f32, 0, 1, .{ .duration = 0.5, .user = 1, .on_complete = cb }));
    _ = try b.start(Spec.tween(f32, 0, 1, .{ .duration = 0.25, .loops = .{ .count = 3 }, .user = 2, .on_loop = cb, .on_complete = cb }));
    const c = try b.start(Spec.tween(f32, 0, 1, .{ .duration = 1, .user = 3, .on_cancel = cb }));
    // Stepped after the motions above (a later slot): its value in a callback is already this step's.
    const watch = try b.start(Spec.tween(f32, 0, 1, .{ .duration = 2 }));
    log.bank = &b;
    log.watch = watch;
    try testing.expect(b.cancel(c));
    try testing.expectEqual(@as(usize, 0), log.n);
    step(&b, 0.3);
    try testing.expectEqual(@as(usize, 2), log.n);
    try testing.expectEqualSlices(m.EventKind, &.{ .cancelled, .loop }, log.kinds[0..2]);
    try testing.expectEqualSlices(u64, &.{ 3, 2 }, log.users[0..2]);
    try testing.expectEqual(b.get(f32, watch), log.seen[1]);
    // `on_loop` queues the polled loop events too.
    try testing.expectEqual(@as(u32, 2), b.pendingEvents());
    step(&b, 0.3);
    try testing.expectEqualSlices(m.EventKind, &.{ .completed, .loop }, log.kinds[2..4]);
    try testing.expectEqualSlices(u64, &.{ 1, 2 }, log.users[2..4]);
    step(&b, 0.3);
    try testing.expectEqual(@as(usize, 5), log.n);
    try testing.expectEqual(m.EventKind.completed, log.kinds[4]);
    try testing.expectEqual(@as(u32, 0), b.callbacks_used);
}

test "a callback may cancel another motion; its own callback runs in the same dispatch" {
    var b = try Motions.init(testing.allocator, .{ .capacity = 8, .general_capacity = 8, .callback_capacity = 2 });
    defer b.deinit(testing.allocator);
    var log: Log = .{};
    const cb = log.callback();
    _ = try b.start(Spec.tween(f32, 0, 1, .{ .duration = 0.1, .user = 1, .on_complete = cb }));
    log.victim = try b.start(Spec.tween(f32, 0, 1, .{ .duration = 5, .user = 2, .on_cancel = cb }));
    log.bank = &b;
    // Every entry is taken: one more motion with a callback is refused, one without starts.
    try testing.expectError(error.CapacityExceeded, b.start(Spec.tween(f32, 0, 1, .{ .on_complete = cb })));
    _ = try b.start(Spec.tween(f32, 0, 1, .{}));
    step(&b, 0.2);
    try testing.expectEqual(@as(usize, 2), log.n);
    try testing.expectEqualSlices(u64, &.{ 1, 2 }, log.users[0..2]);
    try testing.expectEqual(@as(u32, 0), b.callbacks_used);
    _ = try b.start(Spec.tween(f32, 0, 1, .{ .on_complete = cb }));
    // Items take their events from the sequence.
    const seq = try b.sequence(.{ .on_complete = cb });
    try testing.expectError(error.InvalidArgument, b.append(seq, Spec.tween(f32, 0, 1, .{ .on_complete = cb })));
}

/// Reads the value of the event's own motion, and starts one more motion with callbacks from the first call.
const Reader = struct {
    bank: *Motions,
    values: [8]?f32 = @splat(null),
    n: usize = 0,
    spawn: bool = false,
    spawned: Handle = Handle.invalid,
    spawn_error: ?m.Error = null,

    fn read(ctx: ?*anyopaque, e: m.Event) void {
        const r: *Reader = @ptrCast(@alignCast(ctx.?));
        r.values[r.n] = r.bank.get(f32, e.handle);
        r.n += 1;
        if (r.spawn) {
            r.spawn = false;
            r.spawned = r.bank.start(Spec.tween(f32, 0, 1, .{ .duration = 0.1, .on_complete = .{ .function = read, .context = r } })) catch |err| blk: {
                r.spawn_error = err;
                break :blk Handle.invalid;
            };
        }
    }

    fn callback(r: *Reader) m.Callback {
        return .{ .function = read, .context = r };
    }
};

test "on_complete after a complete between steps reads the end value" {
    var b = try bank(8);
    defer b.deinit(testing.allocator);
    var r: Reader = .{ .bank = &b };
    const h = try b.start(Spec.tween(f32, 0, 7, .{ .duration = 5, .on_complete = r.callback() }));
    step(&b, 1);
    try testing.expect(b.complete(h));
    step(&b, 1);
    try testing.expectEqual(@as(usize, 1), r.n);
    try testing.expectEqual(@as(?f32, 7), r.values[0]);
    try testing.expectEqual(@as(?f32, null), b.get(f32, h));
}

test "a callback may start a motion with callbacks in a full bank; a slot whose callback waits is not freed" {
    // Two motions end in one step in a full bank. The first callback starts a third motion: its own slot and entry are
    // free by then, the second motion's are not, so the second callback still reads its motion's end value.
    var b = try Motions.init(testing.allocator, .{ .capacity = 2, .general_capacity = 2, .callback_capacity = 2 });
    defer b.deinit(testing.allocator);
    var r: Reader = .{ .bank = &b, .spawn = true };
    _ = try b.start(Spec.tween(f32, 0, 3, .{ .duration = 0.5, .on_complete = r.callback() }));
    _ = try b.start(Spec.tween(f32, 0, 4, .{ .duration = 0.5, .on_complete = r.callback() }));
    step(&b, 1);
    try testing.expectEqual(@as(?m.Error, null), r.spawn_error);
    try testing.expectEqualSlices(?f32, &.{ 3, 4 }, r.values[0..2]);
    try testing.expect(b.isActive(r.spawned));
    step(&b, 0.2);
    try testing.expectEqual(@as(usize, 3), r.n);
    try testing.expectEqual(@as(?f32, 1), r.values[2]);
    try testing.expectEqual(@as(u32, 0), b.callbacks_used);
}

test "on_complete can chain the next motion with one callback entry and one slot" {
    var b = try Motions.init(testing.allocator, .{ .capacity = 1, .general_capacity = 1, .callback_capacity = 1 });
    defer b.deinit(testing.allocator);
    var r: Reader = .{ .bank = &b, .spawn = true };
    _ = try b.start(Spec.tween(f32, 0, 3, .{ .duration = 0.5, .on_complete = r.callback() }));
    step(&b, 1);
    try testing.expectEqual(@as(?m.Error, null), r.spawn_error);
    try testing.expect(b.isActive(r.spawned));
    step(&b, 0.2);
    try testing.expectEqualSlices(?f32, &.{ 3, 1 }, r.values[0..2]);
    try testing.expectEqual(@as(u32, 0), b.callbacks_used);
}

test "callback_capacity counts as at most 255" {
    var b = try Motions.init(testing.allocator, .{ .capacity = 4, .callback_capacity = 300 });
    defer b.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 255), b.callbacks.len);
    try testing.expectEqual(@as(usize, 510), b.due.len);
}

test "pause, seek, speed, callbacks and the new kinds allocate nothing per step" {
    var counter = testing.FailingAllocator.init(testing.allocator, .{});
    var b = try Motions.init(counter.allocator(), .{ .capacity = 64, .general_capacity = 64, .event_capacity = 8, .callback_capacity = 8 });
    defer b.deinit(counter.allocator());
    var log: Log = .{};
    const allocs = counter.alloc_index;
    for (0..4) |_| {
        log.n = 0;
        const p = try b.start(Spec.tween(f32, 0, 1, .{ .duration = 0.4, .loops = .{ .count = 3 }, .on_loop = log.callback() }));
        const q = try b.start(Spec.tween(m.Quat, .{}, .{ .x = 1, .w = 0 }, .{ .duration = 0.5, .loop_type = .flip, .loops = .{ .count = 2 } }));
        const w = try b.start(Spec.tween(f64, 1e15, 2e15, .{ .duration = 0.3, .delay = 0.1, .delay_every_loop = true, .loops = .{ .count = 2 } }));
        const r = try b.start(Spec.ring([2]f32, .{ 0, 0 }, .{ 1, 2 }, .{ .duration = 0.6, .frequency = 4 }));
        const seq = try b.sequence(.{ .on_complete = log.callback() });
        _ = try b.append(seq, Spec.tween(i64, 0, 1 << 50, .{ .duration = 0.2 }));
        try b.appendInterval(seq, 0.1);
        _ = try b.append(seq, Spec.tween(f32, 0, 1, .{ .duration = 0.2, .loops = .infinite }));
        try b.pause(p);
        try b.setSpeed(q, -0.5);
        try b.seek(w, 0.2);
        for (0..40) |k| {
            if (k == 10) try b.unpause(p);
            if (k == 12) try b.setSpeed(r, 3);
            _ = b.step(1.0 / 60.0, 1.0 / 30.0);
            while (b.pollEvent()) |_| {}
        }
        for ([_]Handle{ seq, p, q, w, r }) |h| _ = b.cancel(h);
        _ = b.step(0, 0);
    }
    try testing.expectEqual(allocs, counter.alloc_index);
}

test "debug names: kept and cut on a character boundary with debug_names, absent without; inspect lists every slot" {
    var b = try Motions.init(testing.allocator, .{ .capacity = 8, .general_capacity = 8, .debug_names = true });
    defer b.deinit(testing.allocator);
    try testing.expect(b.keepsNames());
    var buf: [16]u8 = undefined;
    const slide = try b.start(Spec.tween([2]f32, .{ 0, 0 }, .{ 10, 4 }, .{ .duration = 1, .loops = .{ .count = 3 }, .debug_name = try std.fmt.bufPrint(&buf, "slide {d}", .{7}) }));
    @memset(&buf, 'x'); // copied: the caller's buffer may change
    // 30 ASCII bytes then a two-byte character: the cut drops the whole character.
    const long = "abcdefghijklmnopqrstuvwxyz0123\u{e9}tail";
    const pulse = try b.start(Spec.punch(f32, 0, 2, .{ .duration = 0.5, .debug_name = long }));
    const seq = try b.sequence(.{ .loops = .infinite, .debug_name = "intro" });
    const a = try b.append(seq, Spec.tween(f32, 0, 1, .{ .duration = 0.25, .debug_name = "fade" }));
    const c = try b.append(seq, Spec.tween(f32, 5, 6, .{ .duration = 0.25 }));
    try b.setSpeed(seq, 2);
    step(&b, 0.375);

    const s = b.inspect(slide).?;
    try testing.expectEqualStrings("slide 7", s.name);
    try testing.expectEqual(m.Shape.tween, s.shape.?);
    try testing.expectEqual(m.Kind.vec2, s.kind);
    try testing.expectEqual(m.Phase.running, s.phase);
    try testing.expectEqual(@as(f64, 0.375), s.time);
    try testing.expectEqual(@as(u32, 3), s.loops);
    try testing.expectEqual(@as(f64, 3), s.total);
    try testing.expectEqual(b.read(slide).?.lanes, s.lanes);
    try testing.expectEqual(Handle.invalid, s.parent);
    try testing.expectEqualStrings(long[0..30], b.inspect(pulse).?.name);

    const q = b.inspect(seq).?;
    try testing.expectEqualStrings("intro", q.name);
    try testing.expectEqual(@as(?m.Shape, null), q.shape);
    try testing.expectEqual(@as(f32, 2), q.speed);
    try testing.expect(std.math.isInf(q.total));
    try testing.expectEqual(@as(u32, 1), q.completed_loops);
    const fa = b.inspect(a).?;
    try testing.expectEqualStrings("fade", fa.name);
    try testing.expectEqual(seq, fa.parent);
    try testing.expectEqual(@as(f32, 2), fa.speed);
    try testing.expectEqualStrings("", b.inspect(c).?.name);

    var it = b.items(seq);
    try testing.expectEqual(a, it.next().?);
    try testing.expectEqual(c, it.next().?);
    try testing.expectEqual(@as(?Handle, null), it.next());
    var none = b.items(slide);
    try testing.expectEqual(@as(?Handle, null), none.next());

    var live = b.live();
    var n: usize = 0;
    while (live.next()) |h| : (n += 1) try testing.expect(b.inspect(h) != null);
    try testing.expectEqual(@as(usize, 5), n);
    try testing.expect(b.cancel(pulse));
    try testing.expectEqual(@as(?m.Motions.Info, null), b.inspect(pulse));

    // A bank without names keeps nothing and reads an empty name.
    var plain = try Motions.init(testing.allocator, .{ .capacity = 2, .debug_names = false });
    defer plain.deinit(testing.allocator);
    try testing.expect(!plain.keepsNames());
    try testing.expectEqual(@as(usize, 0), plain.names.len);
    const h = try plain.start(Spec.tween(f32, 0, 1, .{ .debug_name = "lost" }));
    try testing.expectEqualStrings("", plain.inspect(h).?.name);
}
