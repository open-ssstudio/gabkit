//! Minimal value-tween core: scalar tweens advanced by caller-supplied `dt`, with completion events. The host binds
//! the sampled value to a property; no clock is read here. New design (GabCore leans on LitMotion for this). Kept for the
//! C ABI and existing callers; new Zig code uses `gk_motion.Motions` (docs/motion.md), which also binds to UI nodes.

const std = @import("std");
const motion = @import("gk_motion");

pub const Id = extern struct {
    index: u32,
    generation: u32,

    pub const invalid: Id = .{ .index = std.math.maxInt(u32), .generation = 0 };
};

pub const Params = extern struct {
    from: f32,
    to: f32,
    /// Seconds. <= 0 completes on the first tick after the delay.
    duration: f32,
    delay: f32 = 0,
    ease: motion.Ease = .linear,
    /// Opaque host token returned in the completion event (e.g. which property/object this drives).
    user: u64 = 0,
};

pub const Event = extern struct {
    id: Id,
    user: u64,
    /// Final value (`to`).
    value: f32,
};

pub fn Tweens(comptime capacity: u32) type {
    return struct {
        const Self = @This();

        const Slot = struct {
            params: Params = undefined,
            elapsed: f32 = 0,
            value: f32 = 0,
            generation: u32 = 1,
            active: bool = false,
            done: bool = false,
        };

        slots: [capacity]Slot = @splat(.{}),
        active_count: u32 = 0,

        pub fn init() Self {
            return .{};
        }

        pub fn add(self: *Self, p: Params) error{CapacityExceeded}!Id {
            for (&self.slots, 0..) |*s, i| {
                if (s.active) continue;
                s.params = p;
                s.elapsed = 0;
                s.value = p.from;
                s.active = true;
                s.done = false;
                self.active_count += 1;
                return .{ .index = @intCast(i), .generation = s.generation };
            }
            return error.CapacityExceeded;
        }

        fn slot(self: *Self, id: Id) ?*Slot {
            if (id.index >= capacity) return null;
            const s = &self.slots[id.index];
            if (!s.active or s.generation != id.generation) return null;
            return s;
        }

        fn release(self: *Self, s: *Slot) void {
            s.active = false;
            s.generation +%= 1;
            if (s.generation == 0) s.generation = 1;
            self.active_count -= 1;
        }

        /// Current sampled value; null for a stale or finished id.
        pub fn value(self: *Self, id: Id) ?f32 {
            return if (self.slot(id)) |s| s.value else null;
        }

        /// Stops without an event. Returns false for a stale id.
        pub fn cancel(self: *Self, id: Id) bool {
            const s = self.slot(id) orelse return false;
            self.release(s);
            return true;
        }

        /// Snaps to `to` and reports the completion on the next `tick`.
        pub fn complete(self: *Self, id: Id) bool {
            const s = self.slot(id) orelse return false;
            s.value = s.params.to;
            s.done = true;
            return true;
        }

        /// Advances every active tween by `dt` seconds and writes completion events into `events`. Returns the number
        /// written; a completion that does not fit stays pending and is reported on the next call.
        pub fn tick(self: *Self, dt: f32, events: []Event) usize {
            var n: usize = 0;
            for (&self.slots, 0..) |*s, i| {
                if (!s.active) continue;
                if (!s.done) {
                    s.elapsed += dt;
                    const local = s.elapsed - s.params.delay;
                    if (local >= 0) {
                        const d = s.params.duration;
                        const t: f32 = if (d <= 0 or local >= d) 1 else local / d;
                        if (t >= 1) {
                            s.value = s.params.to;
                            s.done = true;
                        } else {
                            s.value = s.params.from + (s.params.to - s.params.from) * motion.evaluate(s.params.ease, t);
                        }
                    }
                }
                if (s.done and n < events.len) {
                    events[n] = .{ .id = .{ .index = @intCast(i), .generation = s.generation }, .user = s.params.user, .value = s.value };
                    n += 1;
                    self.release(s);
                }
            }
            return n;
        }
    };
}

test "tween interpolates, completes once, and frees the slot" {
    var set = Tweens(2).init();
    const id = try set.add(.{ .from = 10, .to = 20, .duration = 1, .user = 7 });
    var ev: [4]Event = undefined;
    try std.testing.expectEqual(@as(usize, 0), set.tick(0.25, &ev));
    try std.testing.expectApproxEqAbs(@as(f32, 12.5), set.value(id).?, 1e-5);
    try std.testing.expectEqual(@as(usize, 1), set.tick(1, &ev));
    try std.testing.expectEqual(@as(u64, 7), ev[0].user);
    try std.testing.expectEqual(@as(f32, 20), ev[0].value);
    try std.testing.expectEqual(@as(?f32, null), set.value(id));
    try std.testing.expectEqual(@as(u32, 0), set.active_count);
}

test "delay, ease, stale ids and capacity" {
    var set = Tweens(1).init();
    const id = try set.add(.{ .from = 0, .to = 1, .duration = 1, .delay = 0.5, .ease = .in_quad });
    try std.testing.expectError(error.CapacityExceeded, set.add(.{ .from = 0, .to = 1, .duration = 1 }));
    var ev: [1]Event = undefined;
    _ = set.tick(0.5, &ev);
    try std.testing.expectEqual(@as(f32, 0), set.value(id).?);
    _ = set.tick(0.5, &ev);
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), set.value(id).?, 1e-6);
    try std.testing.expect(set.cancel(id));
    try std.testing.expect(!set.cancel(id));
    const id2 = try set.add(.{ .from = 0, .to = 1, .duration = 0 });
    try std.testing.expect(id2.generation != id.generation);
    try std.testing.expectEqual(@as(usize, 1), set.tick(0, &ev));
}

test "complete snaps and reports; a full event buffer defers" {
    var set = Tweens(2).init();
    const a = try set.add(.{ .from = 0, .to = 5, .duration = 10 });
    _ = try set.add(.{ .from = 0, .to = 9, .duration = 0 });
    try std.testing.expect(set.complete(a));
    var one: [1]Event = undefined;
    try std.testing.expectEqual(@as(usize, 1), set.tick(0, &one));
    try std.testing.expectEqual(@as(f32, 5), one[0].value);
    try std.testing.expectEqual(@as(usize, 1), set.tick(0, &one));
    try std.testing.expectEqual(@as(f32, 9), one[0].value);
}
