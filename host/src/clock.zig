const std = @import("std");

pub const Clock = struct {
    const second = std.time.ns_per_s;
    hz: u16,
    max_catch_up: u8,
    previous: ?u64 = null,
    remainder: u64 = 0,

    pub fn reset(clock: *Clock) void {
        clock.previous = null;
        clock.remainder = 0;
    }

    pub fn advance(clock: *Clock, now: u64) struct { ticks: u8, alpha: f32 } {
        const previous = clock.previous orelse now;
        clock.previous = now;
        const elapsed: u64 = @min(now -| previous, second);
        const scaled = clock.remainder + elapsed * @as(u64, clock.hz);
        clock.remainder = scaled % second;
        return .{
            .ticks = @intCast(@min(scaled / second, clock.max_catch_up)),
            .alpha = @min(0x1.fffffep-1, @as(f32, @floatFromInt(clock.remainder)) / @as(f32, @floatFromInt(second))),
        };
    }
};

test "fixed ticks preserve the fraction and bound catch-up" {
    var clock: Clock = .{ .hz = 60, .max_catch_up = 4 };
    try std.testing.expectEqual(0, clock.advance(0).ticks);
    const half = clock.advance(25_000_000);
    try std.testing.expectEqual(1, half.ticks);
    try std.testing.expectEqual(@as(f32, 0.5), half.alpha);
    try std.testing.expectEqual(4, clock.advance(525_000_000).ticks);
    try std.testing.expectEqual(1, clock.advance(535_000_000).ticks);
    clock.reset();
    const resumed = clock.advance(99_000_000_000);
    try std.testing.expectEqual(0, resumed.ticks);
    try std.testing.expectEqual(@as(f32, 0), resumed.alpha);
}

pub const Lifecycle = struct {
    // SDL dispatches application events on the event producer's thread. Keep the latest
    // visibility plus sticky transitions, even if suspension and resumption happen between frames.
    const visible: u8 = 1;
    const suspended: u8 = 2;
    const pressure: u8 = 4;
    const resumed: u8 = 8;
    const terminating: u8 = 16;
    bits: std.atomic.Value(u8) = .init(visible),

    pub fn pauseApp(life: *Lifecycle) void {
        var before = life.bits.load(.monotonic);
        while (before & visible != 0) {
            before = life.bits.cmpxchgWeak(before, (before & ~(visible | resumed)) | suspended, .monotonic, .monotonic) orelse return;
        }
    }

    pub fn resumeApp(life: *Lifecycle) void {
        var before = life.bits.load(.monotonic);
        while (before & visible == 0) {
            before = life.bits.cmpxchgWeak(before, before | visible | resumed, .monotonic, .monotonic) orelse return;
        }
    }

    pub fn lowMemory(life: *Lifecycle) void {
        _ = life.bits.fetchOr(pressure, .monotonic);
    }

    pub fn terminate(life: *Lifecycle) void {
        _ = life.bits.fetchOr(terminating, .monotonic);
    }

    pub fn poll(life: *Lifecycle) struct { active: bool, suspended: bool, low_memory: bool, resumed: bool, terminating: bool } {
        const flags = life.bits.fetchAnd(visible, .monotonic);
        return .{
            .active = flags & visible != 0,
            .suspended = flags & suspended != 0,
            .low_memory = flags & pressure != 0,
            .resumed = flags & resumed != 0,
            .terminating = flags & terminating != 0,
        };
    }
};

test "a full lifecycle transition between frames still clears the clock" {
    var life: Lifecycle = .{};
    try std.testing.expect(life.poll().active);
    life.pauseApp();
    life.lowMemory();
    life.resumeApp();
    const next = life.poll();
    try std.testing.expect(next.active and next.suspended and next.low_memory and next.resumed);
    try std.testing.expect(!life.poll().suspended);
    life.pauseApp();
    try std.testing.expect(!life.poll().active);
    life.pauseApp();
    try std.testing.expect(!life.poll().suspended);
    life.lowMemory();
    try std.testing.expect(life.poll().low_memory);
}
