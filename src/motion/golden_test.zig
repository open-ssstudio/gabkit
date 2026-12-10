//! A mixed scenario over many steps, hashed: every `read`, `endLanes`, `endTime`, `isActive`, the running count, the
//! events and the counters. The hash was recorded on the first implementation of `Motions.step`; a faster `step` must
//! reproduce it bit for bit (same values, same events in the same order).

const std = @import("std");
const m = @import("motions.zig");
const Key = @import("curve.zig").Key;
const Rng = @import("gk_rng").Rng;

const Motions = m.Motions;
const Spec = m.Spec;
const Handle = m.Handle;
const Options = m.Options;

const expected_hash: u64 = 0x7bcbbcbd18549e49;
/// The same scenario with the unused lanes of f32 and i32 specs left at zero, as `Spec.tween` builds them.
const expected_hash_clean: u64 = 0x10838d2ff22ead92;

const Hasher = struct {
    h: std.hash.Wyhash = std.hash.Wyhash.init(0x6b6d),

    fn put(s: *Hasher, v: anytype) void {
        const T = @TypeOf(v);
        switch (@typeInfo(T)) {
            .float => s.put(@as(if (T == f32) u32 else u64, @bitCast(v))),
            .bool => s.put(@as(u8, @intFromBool(v))),
            .@"enum" => s.put(@backingInt(v)),
            .optional => if (v) |x| {
                s.put(@as(u8, 1));
                s.put(x);
            } else s.put(@as(u8, 0)),
            .array => for (v) |x| s.put(x),
            .@"struct" => if (T == m.Reading) {
                s.put(v.kind);
                s.put(v.phase);
                s.put(v.reached);
                s.put(v.start);
                s.put(v.lanes);
            } else if (T == m.Event) {
                s.put(v.kind);
                s.put(v.handle.index);
                s.put(v.handle.generation);
                s.put(v.user);
            } else if (T == m.Quat) {
                s.put([4]f32{ v.x, v.y, v.z, v.w });
            } else @compileError("hash: " ++ @typeName(T)),
            else => s.h.update(std.mem.asBytes(&v)),
        }
    }
};

const keys_a = [_]Key{ Key.linear(0, 0), Key.linear(0.4, 1.5), Key.smooth(0.7, 0.2), Key.hold(0.9, 0.8), Key.linear(1, 1) };
const keys_b = [_]Key{ .{ .time = 0, .value = 0, .out_tangent = 3 }, .{ .time = 1, .value = 1, .in_tangent = -1 } };

fn pick(rng: *Rng, comptime T: type) T {
    // The members of 0.2.2, when the hashes were recorded: a later member must not change what the scenarios draw.
    const all: []const T = switch (T) {
        m.LoopType => &.{ .restart, .yoyo, .incremental },
        m.Shape => &.{ .tween, .punch, .shake },
        m.Kind => &.{ .f32, .vec2, .vec3, .vec4, .color, .int },
        else => std.enums.values(T),
    };
    return all[rng.below(@intCast(all.len))];
}

fn lane(rng: *Rng) f32 {
    return @floatFromInt(rng.range(-40, 40));
}

fn randomSpec(rng: *Rng, in_seq: bool, clean: bool, extra: bool) Spec {
    var o: Options = .{};
    o.duration = if (rng.chance(0.08)) 0 else @as(f32, @floatFromInt(rng.range(1, 30))) * 0.05;
    o.delay = if (rng.chance(0.4)) @as(f32, @floatFromInt(rng.range(0, 12))) * 0.05 else 0;
    o.ease = pick(rng, m.Ease);
    if (rng.chance(0.15)) o.curve = .{ .keys = if (rng.chance(0.5)) &keys_a else &keys_b };
    o.loops = if (rng.chance(0.55)) .once else if (!in_seq and rng.chance(0.1)) .infinite else .{ .count = rng.below(4) + 1 };
    if (o.loops == .infinite and !(o.duration > 0)) o.duration = 0.25;
    o.loop_type = pick(rng, m.LoopType);
    if (!in_seq) {
        o.clock = pick(rng, m.Clock);
        o.user = if (rng.chance(0.6)) rng.next() else 0;
        o.loop_events = rng.chance(0.4);
    }
    o.frequency = @as(f32, @floatFromInt(rng.range(1, 24)));
    o.damping = if (rng.chance(0.4)) @as(f32, @floatFromInt(rng.range(1, 8))) * 0.5 else 0;
    o.seed = if (rng.chance(0.5)) rng.next() else 0;
    var shape = pick(rng, m.Shape);
    if (shape != .tween and o.loop_type == .incremental) o.loop_type = .yoyo;
    var kind = pick(rng, m.Kind);
    if (extra) {
        // What 0.3.0 added, drawn only in the 0.3.0 scenario so the older ones draw what they always drew.
        o.loop_type = pickAny(rng, m.LoopType);
        shape = pickAny(rng, m.Shape);
        kind = pickAny(rng, m.Kind);
        o.delay_every_loop = rng.chance(0.3);
        o.decay = @as(f32, @floatFromInt(rng.range(1, 6))) * 0.05;
        if (in_seq and rng.chance(0.08) and o.duration > 0) o.loops = .infinite;
        if (kind == .quat) shape = .tween;
        if (shape != .tween and (o.loop_type == .incremental or o.loop_type == .flip)) o.loop_type = .yoyo;
        if (kind == .quat and o.loop_type == .incremental) o.loop_type = .restart;
    }
    var sp: Spec = .{ .kind = kind, .shape = shape, .opt = o };
    for (&sp.from, &sp.to) |*a, *b| {
        a.* = lane(rng);
        b.* = lane(rng);
    }
    if (clean and (kind == .f32 or kind == .int)) {
        for (sp.from[1..]) |*a| a.* = 0;
        for (sp.to[1..]) |*a| a.* = 0;
    }
    if (extra) {
        if (kind == .quat) {
            sp.from[3] = 41;
            sp.to[3] = -41;
        }
        sp.from64 = @as(f64, lane(rng)) * 1e11 + 0.25;
        sp.to64 = @as(f64, lane(rng)) * 1e11 - 0.5;
    }
    return sp;
}

fn pickAny(rng: *Rng, comptime T: type) T {
    const all = std.enums.values(T);
    return all[rng.below(@intCast(all.len))];
}

test "mixed scenario hash" {
    try std.testing.expectEqual(expected_hash, try scenarioHash(false, false));
}

test "mixed scenario hash, scalar specs with zero extra lanes" {
    try std.testing.expectEqual(expected_hash_clean, try scenarioHash(true, false));
}

/// The mixed scenario with what 0.3.0 added: flip loops, a delay on every loop, rings, rotations, f64 and i64, endless
/// items, gaps, pause, seek, speed and reverse. Recorded on their first implementation.
const expected_hash_030: u64 = 0xe344a0d38c93543;

test "mixed scenario hash with pause, seek, speed, reverse and the 0.3.0 kinds and loops" {
    try std.testing.expectEqual(expected_hash_030, try scenarioHash(true, true));
}

fn scenarioHash(clean: bool, extra: bool) !u64 {
    const gpa = std.testing.allocator;
    var b = try Motions.init(gpa, .{ .capacity = 160, .general_capacity = 160, .event_capacity = 12, .seed = 99 });
    defer b.deinit(gpa);
    var rng = Rng.init(0xfeed);
    var hs: Hasher = .{};
    var log: [320]Handle = @splat(Handle.invalid);
    var log_n: usize = 0;
    var held: [64]Handle = undefined;
    var held_n: usize = 0;
    const dts = [_]f32{ 0, 1.0 / 60.0, 1.0 / 30.0, 0.0071, 0.1, 0.5, 2.0, std.math.nan(f32), -1 };

    for (0..900) |step_n| {
        var ops = rng.below(4);
        if (step_n < 40) ops += 4;
        while (ops > 0) : (ops -= 1) {
            switch (rng.below(10)) {
                0, 1, 2, 3 => {
                    const r = b.start(randomSpec(&rng, false, clean, extra));
                    hs.put(@as(u8, if (r) |_| 1 else |_| 0));
                    if (r) |h| {
                        log[log_n % log.len] = h;
                        log_n += 1;
                    } else |_| {}
                },
                4, 5 => {
                    var so: Options = .{ .delay = if (rng.chance(0.3)) 0.1 else 0, .loops = if (rng.chance(0.3)) .{ .count = rng.below(3) + 1 } else .once, .loop_events = rng.chance(0.5), .user = rng.below(5), .clock = pick(&rng, m.Clock) };
                    so.loop_type = if (rng.chance(0.5)) .yoyo else .restart;
                    const seq = b.sequence(so) catch continue;
                    log[log_n % log.len] = seq;
                    log_n += 1;
                    var items = rng.below(5) + 1;
                    while (items > 0) : (items -= 1) {
                        const sp = randomSpec(&rng, true, clean, extra);
                        const r = switch (rng.below(3)) {
                            0 => b.append(seq, sp),
                            1 => b.join(seq, sp),
                            else => b.insert(seq, @as(f32, @floatFromInt(rng.below(8))) * 0.1, sp),
                        };
                        if (r) |h| {
                            log[log_n % log.len] = h;
                            log_n += 1;
                        } else |_| {}
                    }
                    if (rng.chance(0.3)) {
                        const inner = b.sequence(.{ .loops = .{ .count = rng.below(2) + 1 } }) catch continue;
                        if (b.append(inner, randomSpec(&rng, true, clean, extra))) |h| {
                            log[log_n % log.len] = h;
                            log_n += 1;
                        } else |_| {}
                        b.addSequence(seq, .append, inner) catch {};
                    }
                    if (extra and rng.chance(0.3)) hs.put(@as(u8, if (b.appendInterval(seq, @as(f32, @floatFromInt(rng.below(4))) * 0.1)) |_| 1 else |_| 0));
                    if (rng.chance(0.3) and held_n < held.len and b.hold(seq)) {
                        held[held_n] = seq;
                        held_n += 1;
                    }
                },
                6 => if (log_n > 0) {
                    const h = log[rng.below(@intCast(@min(log_n, log.len)))];
                    switch (rng.below(5)) {
                        0 => hs.put(b.cancel(h)),
                        1 => hs.put(b.complete(h)),
                        2 => hs.put(b.cancelRoot(h)),
                        3 => hs.put(b.completeRoot(h)),
                        else => if (held_n < held.len and b.hold(h)) {
                            held[held_n] = h;
                            held_n += 1;
                        },
                    }
                },
                7 => if (held_n > 0 and rng.chance(0.6)) {
                    held_n -= 1;
                    const h = held[held_n];
                    // A held handle can be stale after a cancel; `unhold` is safe then, `releaseHold` too.
                    if (rng.chance(0.5)) b.unhold(h) else hs.put(b.releaseHold(h));
                },
                8, 9 => if (extra and log_n > 0) {
                    const h = log[rng.below(@intCast(@min(log_n, log.len)))];
                    const speeds = [_]f32{ 2, 0.5, -1, -0.25, 0, 1 };
                    const r = switch (rng.below(5)) {
                        0 => b.pause(h),
                        1 => b.unpause(h),
                        2 => b.seek(h, @as(f64, @floatFromInt(rng.below(40))) * 0.07),
                        else => b.setSpeed(h, speeds[rng.below(speeds.len)]),
                    };
                    hs.put(@as(u8, if (r) |_| 0 else |err| switch (err) {
                        error.CapacityExceeded => 1,
                        error.InvalidArgument => 2,
                        error.InvalidHandle => 3,
                        error.SequenceStarted => 4,
                    }));
                },
                else => {},
            }
        }
        const running = b.step(dts[rng.below(dts.len)], dts[rng.below(dts.len)]);
        hs.put(running);
        hs.put(b.used());
        hs.put(b.events_dropped);
        hs.put(b.pendingEvents());
        var polled: [4]m.Event = undefined;
        const n = b.pollEvents(&polled);
        hs.put(n);
        for (polled[0..n]) |e| hs.put(e);
        for (log[0..@min(log_n, log.len)]) |h| {
            hs.put(b.isActive(h));
            hs.put(b.read(h));
            // `get` is a shortcut for `read`: same answer.
            const via_read: ?f32 = if (b.read(h)) |r| (if (r.kind == .f32) r.lanes[0] else null) else null;
            try std.testing.expectEqual(via_read, b.get(f32, h));
            const via_read_rgba: ?m.Rgba = if (b.read(h)) |r| (if (r.kind == .color) m.fromLanes(m.Rgba, r.lanes) else null) else null;
            try std.testing.expectEqual(via_read_rgba, b.get(m.Rgba, h));
            hs.put(b.endLanes(h));
            hs.put(b.endTime(h));
            hs.put(b.timelineOffset(h));
            hs.put(b.timelineStart(h));
            if (extra) {
                hs.put(b.get(f64, h));
                hs.put(b.get(i64, h));
                hs.put(b.get(m.Quat, h));
                hs.put(b.isPaused(h));
                hs.put(b.speed(h));
                hs.put(b.time(h));
                hs.put(b.duration(h));
                hs.put(b.totalDuration(h));
                hs.put(b.completedLoops(h));
            }
        }
        const live = @min(log_n, log.len);
        for (0..live) |j| {
            // Neighbours in the log are mostly items of one sequence; the stride pairs mostly are not.
            hs.put(b.sameSequence(log[j], log[(j + 1) % live]));
            hs.put(b.sameSequence(log[j], log[(j + 5) % live]));
        }
    }
    const got = hs.h.final();
    const want = if (extra) expected_hash_030 else if (clean) expected_hash_clean else expected_hash;
    if (got != want) std.debug.print("golden hash (clean={}, extra={}): 0x{x}\n", .{ clean, extra, got });
    return got;
}

/// A second scenario, packed with plain tweens (no curve): every ease in runs of several tweens of the same one, all six
/// value kinds, endless yoyo and incremental loops, a step of 1e30 seconds, zero-length tweens with a delay, and churn. It
/// pins what a bank of plain tweens does, so the vector step must give what a slot by slot step gave.
const expected_dense_hash: u64 = 0x3fa8bc45304a67eb;

fn denseValue(comptime T: type, rng: *Rng) T {
    return switch (T) {
        f32 => lane(rng) * 0.37,
        i32 => rng.range(-60, 60),
        [2]f32, [3]f32, [4]f32 => blk: {
            var v: T = undefined;
            for (&v) |*x| x.* = lane(rng) * 0.37;
            break :blk v;
        },
        m.Rgba => .{ .r = @intCast(rng.below(256)), .g = @intCast(rng.below(256)), .b = @intCast(rng.below(256)), .a = @intCast(rng.below(256)) },
        else => unreachable,
    };
}

fn denseSpec(rng: *Rng, k: usize) Spec {
    const eases = std.enums.values(m.Ease);
    var o: Options = .{};
    // Five tweens in a row share an ease: a vector of four or eight tweens has three or more of one.
    o.ease = eases[(k / 5) % eases.len];
    const zero_length = rng.chance(0.07);
    o.duration = if (zero_length) 0 else @as(f32, @floatFromInt(rng.range(2, 60))) * 0.05;
    o.delay = if (zero_length) @as(f32, @floatFromInt(rng.range(1, 8))) * 0.05 else if (rng.chance(0.3)) @as(f32, @floatFromInt(rng.range(1, 10))) * 0.05 else 0;
    o.loop_type = pick(rng, m.LoopType);
    o.loops = if (rng.chance(0.4)) .once else if (!zero_length and rng.chance(0.3)) .infinite else .{ .count = rng.below(4) + 1 };
    o.clock = if (rng.chance(0.25)) .real else .game;
    o.loop_events = rng.chance(0.4);
    o.user = if (rng.chance(0.5)) rng.next() else 0;
    return switch (k % 6) {
        0 => Spec.tween(f32, denseValue(f32, rng), denseValue(f32, rng), o),
        1 => Spec.tween([2]f32, denseValue([2]f32, rng), denseValue([2]f32, rng), o),
        2 => Spec.tween([3]f32, denseValue([3]f32, rng), denseValue([3]f32, rng), o),
        3 => Spec.tween([4]f32, denseValue([4]f32, rng), denseValue([4]f32, rng), o),
        4 => Spec.tween(m.Rgba, denseValue(m.Rgba, rng), denseValue(m.Rgba, rng), o),
        else => Spec.tween(i32, denseValue(i32, rng), denseValue(i32, rng), o),
    };
}

fn putAll(hs: *Hasher, b: *const Motions, h: Handle) !void {
    hs.put(b.isActive(h));
    const r = b.read(h);
    hs.put(r);
    // `get` is a shortcut for `read`: the same answer for every kind, whether the tween is running or finished.
    inline for (.{ f32, [2]f32, [3]f32, [4]f32, m.Rgba, i32 }) |T| {
        const via_read: ?T = if (r) |x| (if (x.kind == m.kindOf(T)) m.fromLanes(T, x.lanes) else null) else null;
        const got: ?T = b.get(T, h);
        try std.testing.expectEqual(via_read, got);
        hs.put(@as(u8, if (got) |_| 1 else 0));
        if (got) |v| hs.put(m.lanesOf(T, v));
    }
}

fn denseHash() !u64 {
    const gpa = std.testing.allocator;
    var b = try Motions.init(gpa, .{ .capacity = 520, .general_capacity = 520, .event_capacity = 24, .seed = 7 });
    defer b.deinit(gpa);
    var rng = Rng.init(0xd3a5e);
    var hs: Hasher = .{};
    var log: [520]Handle = @splat(Handle.invalid);
    var log_n: usize = 0;
    var started: usize = 0;
    const dts = [_]f32{ 0, 1.0 / 60.0, 1.0 / 60.0, 1.0 / 60.0, 0.0071, 0.1, 0.5, 2.0, 1e30, std.math.nan(f32), -1 };
    for (0..420) |step_n| {
        var ops: u32 = if (step_n < 150) 5 else rng.below(3);
        while (ops > 0) : (ops -= 1) {
            switch (rng.below(10)) {
                0, 1, 2, 3, 4, 5 => {
                    const r = b.start(denseSpec(&rng, started));
                    started += 1;
                    hs.put(@as(u8, if (r) |_| 1 else |_| 0));
                    if (r) |h| {
                        log[log_n % log.len] = h;
                        log_n += 1;
                    } else |_| {}
                },
                6, 7 => if (log_n > 0) {
                    const h = log[rng.below(@intCast(@min(log_n, log.len)))];
                    switch (rng.below(4)) {
                        0 => hs.put(b.cancel(h)),
                        1 => hs.put(b.complete(h)),
                        2 => hs.put(b.cancelRoot(h)),
                        else => hs.put(b.completeRoot(h)),
                    }
                },
                else => {},
            }
        }
        // Three steps of 1e30 seconds, and ordinary frames otherwise.
        const dt_game = if (step_n == 60 or step_n == 200 or step_n == 330) 1e30 else dts[rng.below(dts.len)];
        const running = b.step(dt_game, dts[rng.below(dts.len)]);
        hs.put(running);
        hs.put(b.used());
        hs.put(b.events_dropped);
        hs.put(b.pendingEvents());
        var polled: [8]m.Event = undefined;
        const n = b.pollEvents(&polled);
        hs.put(n);
        for (polled[0..n]) |e| hs.put(e);
        for (log[0..@min(log_n, log.len)]) |h| try putAll(&hs, &b, h);
    }
    const got = hs.h.final();
    if (got != expected_dense_hash) std.debug.print("dense golden hash: 0x{x}\n", .{got});
    return got;
}

test "dense scenario hash" {
    try std.testing.expectEqual(expected_dense_hash, try denseHash());
}

test "a delay of -0.0 reads as +0.0 at start, as every other slot does" {
    var b = try Motions.init(std.testing.allocator, .{ .capacity = 4, .general_capacity = 4 });
    defer b.deinit(std.testing.allocator);
    const h = try b.start(Spec.tween(f32, 0, 1, .{ .duration = 1, .delay = -0.0 }));
    const r = b.read(h).?;
    try std.testing.expectEqual(@as(u64, 0), @as(u64, @bitCast(r.start)));
    const seq = try b.sequence(.{});
    const item = try b.append(seq, Spec.tween(f32, 0, 1, .{ .duration = 1, .delay = -0.0 }));
    _ = b.step(0.5, 0.5);
    try std.testing.expectEqual(@as(u64, 0), @as(u64, @bitCast(b.read(item).?.start)));
    try std.testing.expectEqual(@as(u64, 0), @as(u64, @bitCast(b.read(h).?.start)));
}

test "the high-water mark follows the used slots: freed top slots are trimmed and reused" {
    const gpa = std.testing.allocator;
    var b = try Motions.init(gpa, .{ .capacity = 8, .general_capacity = 8 });
    defer b.deinit(gpa);
    var a: [8]Handle = undefined;
    for (&a) |*h| h.* = try b.start(Spec.tween(f32, 0, 10, .{ .duration = 10 }));
    _ = b.step(1, 1);
    for (a) |h| try std.testing.expectEqual(@as(?f32, 1), b.get(f32, h));
    for (a[4..]) |h| try std.testing.expect(b.cancel(h));
    try std.testing.expectEqual(@as(u32, 3), b.step(1, 1) - 1);
    for (a[0..4]) |h| try std.testing.expectEqual(@as(?f32, 2), b.get(f32, h));
    for (a[4..]) |h| try std.testing.expectEqual(@as(?f32, null), b.get(f32, h));
    // New motions land in the freed slots (above the trimmed mark) and advance with the old ones.
    var n: [4]Handle = undefined;
    for (&n) |*h| {
        h.* = try b.start(Spec.tween(f32, 0, 100, .{ .duration = 10 }));
        try std.testing.expect(h.index >= 4);
    }
    try std.testing.expectError(error.CapacityExceeded, b.start(Spec.tween(f32, 0, 1, .{})));
    try std.testing.expectEqual(@as(u32, 8), b.step(1, 1));
    for (a[0..4]) |h| try std.testing.expectEqual(@as(?f32, 3), b.get(f32, h));
    for (n) |h| try std.testing.expectEqual(@as(?f32, 10), b.get(f32, h));
    // Everything ends; the mark falls to 0 and a later start still runs.
    for (a[0..4]) |h| try std.testing.expect(b.complete(h));
    for (n) |h| try std.testing.expect(b.complete(h));
    _ = b.step(1, 1);
    _ = b.step(1, 1);
    try std.testing.expectEqual(@as(u32, 0), b.used());
    const late = try b.start(Spec.tween(f32, 0, 10, .{ .duration = 10 }));
    _ = b.step(2, 2);
    try std.testing.expectEqual(@as(?f32, 2), b.get(f32, late));
}
