//! Pause/lock owner that resolves to one effective time scale. The host applies `effective()` to its clock;
//! nothing here reads time. Port of GabCore's GTime state machine.
//!
//! Priority is the bit value: a higher bit replaces a lower pause, and a pause is refused while a lock sits
//! above it. A lock also ends a pause of equal or lower priority and blocks lower pauses until it is released.
//! One listener slot exists per bit; it is called (after the state changed) when its pause ends, whether by
//! `unpause`, by a higher pause replacing it, or by a lock.

const std = @import("std");

const TimeScale = @This();

pub const Bit = struct {
    pub const quick_tooltip: u8 = 1 << 0;
    pub const popup_tooltip: u8 = 1 << 1;
    pub const game_pause: u8 = 1 << 4;
    pub const application_pause: u8 = 1 << 7;
};

pub const Listener = struct {
    ctx: ?*anyopaque = null,
    on_unpause: *const fn (ctx: ?*anyopaque) void,

    fn call(l: Listener) void {
        l.on_unpause(l.ctx);
    }
};

target: f32 = 1,
paused_bit: u8 = 0,
lock_mask: u8 = 0,
listeners: [8]?Listener = @splat(null),

pub const init: TimeScale = .{};

fn slot(bit: u8) u3 {
    std.debug.assert(@popCount(bit) == 1);
    return @intCast(@ctz(bit));
}

fn release(self: *TimeScale, bit: u8) ?Listener {
    const l = self.listeners[slot(bit)];
    self.listeners[slot(bit)] = null;
    return l;
}

/// Scale the host should apply: zero while any pause is active, otherwise the target.
pub fn effective(self: TimeScale) f32 {
    return if (self.paused_bit != 0) 0 else self.target;
}

pub fn isPaused(self: TimeScale) bool {
    return self.paused_bit != 0;
}

pub fn isLocked(self: TimeScale, bit: u8) bool {
    return self.lock_mask & bit != 0;
}

/// Set the scale used while unpaused.
pub fn setTarget(self: *TimeScale, target: f32) void {
    self.target = target;
}

/// Pause with a single-bit `bit`. False when a pause of equal or higher priority is active or a lock sits above
/// `bit`. A lower pause being replaced has its listener called.
pub fn pause(self: *TimeScale, bit: u8, listener: ?Listener) bool {
    _ = slot(bit);
    if (self.paused_bit >= bit) return false;
    if (self.lock_mask > bit) return false;
    const old = self.paused_bit;
    self.paused_bit = bit;
    self.listeners[slot(bit)] = listener;
    if (old != 0) if (self.release(old)) |l| l.call();
    return true;
}

/// End the pause held by `bit`. False when that bit is not the active pause.
pub fn unpause(self: *TimeScale, bit: u8) bool {
    if (self.paused_bit & bit == 0) return false;
    const l = self.release(self.paused_bit);
    self.paused_bit = 0;
    if (l) |listener| listener.call();
    return true;
}

pub fn lock(self: *TimeScale, bit: u8) void {
    _ = slot(bit);
    if (self.lock_mask & bit != 0) return;
    self.lock_mask |= bit;
    if (self.paused_bit != 0 and self.paused_bit <= bit) {
        const l = self.release(self.paused_bit);
        self.paused_bit = 0;
        if (l) |listener| listener.call();
    }
}

pub fn unlock(self: *TimeScale, bit: u8) void {
    self.lock_mask &= ~bit;
}

/// Back to scale 1 with no pause or lock. Listeners are dropped without being called.
pub fn reset(self: *TimeScale) void {
    self.* = .init;
}

const testing = std.testing;

const Probe = struct {
    calls: u32 = 0,
    observed: f32 = -1,
    ts: *TimeScale,

    fn listener(self: *Probe) Listener {
        return .{ .ctx = self, .on_unpause = onUnpause };
    }

    fn onUnpause(ctx: ?*anyopaque) void {
        const self: *Probe = @ptrCast(@alignCast(ctx.?));
        self.calls += 1;
        self.observed = self.ts.effective();
    }
};

test "higher priority pause replaces the lower one and notifies it" {
    var ts: TimeScale = .init;
    var tooltip: Probe = .{ .ts = &ts };
    var game: Probe = .{ .ts = &ts };
    try testing.expect(ts.pause(Bit.quick_tooltip, tooltip.listener()));
    try testing.expect(ts.pause(Bit.game_pause, game.listener()));
    try testing.expectEqual(@as(u32, 1), tooltip.calls);
    try testing.expectEqual(@as(f32, 0), ts.effective());

    try testing.expect(ts.unpause(Bit.game_pause));
    try testing.expectEqual(@as(u32, 1), game.calls);
    try testing.expectEqual(@as(u32, 1), tooltip.calls);
    try testing.expectEqual(@as(f32, 1), ts.effective());
}

test "priority and matching unpause own the scale" {
    var ts: TimeScale = .init;
    var l: Probe = .{ .ts = &ts };
    ts.setTarget(1.25);
    try testing.expect(ts.pause(Bit.game_pause, l.listener()));
    try testing.expectEqual(@as(f32, 0), ts.effective());
    try testing.expect(!ts.pause(Bit.popup_tooltip, null));
    try testing.expect(!ts.pause(Bit.game_pause, null)); // equal priority
    try testing.expect(!ts.unpause(Bit.popup_tooltip));
    ts.setTarget(0.75);
    try testing.expectEqual(@as(f32, 0), ts.effective());
    try testing.expect(ts.unpause(Bit.game_pause));
    try testing.expectEqual(@as(u32, 1), l.calls);
    try testing.expectEqual(@as(f32, 0.75), l.observed);
    try testing.expectEqual(@as(f32, 0.75), ts.effective());
    try testing.expect(!ts.unpause(Bit.game_pause));
}

test "lock ends lower pauses and blocks them until unlocked" {
    var ts: TimeScale = .init;
    var l: Probe = .{ .ts = &ts };
    ts.setTarget(0.5);
    try testing.expect(ts.pause(Bit.popup_tooltip, l.listener()));
    ts.lock(Bit.game_pause);
    try testing.expectEqual(@as(u32, 1), l.calls);
    try testing.expectEqual(@as(f32, 0.5), ts.effective());
    try testing.expect(ts.isLocked(Bit.game_pause));
    try testing.expect(!ts.pause(Bit.popup_tooltip, null));
    try testing.expect(ts.pause(Bit.game_pause, null)); // the lock does not block its own priority
    try testing.expect(ts.unpause(Bit.game_pause));
    ts.unlock(Bit.game_pause);
    try testing.expect(ts.pause(Bit.popup_tooltip, null));
    try testing.expect(ts.isPaused());
    ts.reset();
    try testing.expect(!ts.isPaused());
    try testing.expectEqual(@as(f32, 1), ts.effective());
}
