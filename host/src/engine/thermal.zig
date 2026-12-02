//! Opt-in thermal throttle: `try app.add(engine.thermal)`. Caps the frame rate to 30 Hz once the device reports
//! `.severe` or worse, and restores the cap the game had at `.light` or better; in between it holds, so a device
//! hovering at `.moderate` does not flap. Not in `engine.defaults`. Reads `host.power.status()` in `frame` only,
//! never in `tick`, and writes nothing to the World, so replay and rewind stay deterministic.
const std = @import("std");
const host = @import("../../root.zig");
const power = host.power;
const Ctx = @import("app.zig").Ctx;

pub const name = "thermal";

/// The cap while throttled.
pub const throttled_hz: u16 = 30;

/// The hysteresis on its own, so a test can drive it with a fake status source.
pub const Throttle = struct {
    /// The cap to put back; follows the game's own `setFrameCap` while not throttled.
    restore: u16 = 0,
    throttled: bool = false,

    /// The cap to apply now, or null to leave it. `cap` is the cap in force (0 = display rate).
    pub fn step(t: *Throttle, thermal: power.Thermal, cap: u16) ?u16 {
        if (thermal == .unknown) return null;
        // A cap other than ours while throttled is the game's newer choice: adopt it and decide afresh.
        if (t.throttled and cap != throttled_hz) t.throttled = false;
        if (!t.throttled) {
            t.restore = cap;
            // Already at or under the throttled rate: nothing to cut.
            if (@intFromEnum(thermal) < @intFromEnum(power.Thermal.severe) or (cap != 0 and cap <= throttled_hz)) return null;
            t.throttled = true;
            return throttled_hz;
        }
        if (@intFromEnum(thermal) > @intFromEnum(power.Thermal.light)) return null;
        t.throttled = false;
        return t.restore;
    }
};

pub const State = struct {
    throttle: Throttle = .{},
};

pub fn frame(s: *State, _: *Ctx) !void {
    if (s.throttle.step(power.status().thermal, power.frameCap())) |hz| power.setFrameCap(hz);
}

test "thermal throttle caps at severe, holds through moderate, restores at light" {
    var t: Throttle = .{};
    try std.testing.expectEqual(@as(?u16, null), t.step(.none, 60));
    try std.testing.expectEqual(@as(?u16, null), t.step(.moderate, 60));
    try std.testing.expectEqual(@as(?u16, 30), t.step(.severe, 60));
    try std.testing.expect(t.throttled);
    // Worse, and back to moderate: hold, no flapping.
    try std.testing.expectEqual(@as(?u16, null), t.step(.critical, 30));
    try std.testing.expectEqual(@as(?u16, null), t.step(.moderate, 30));
    try std.testing.expectEqual(@as(?u16, null), t.step(.severe, 30));
    // An unreadable sample changes nothing.
    try std.testing.expectEqual(@as(?u16, null), t.step(.unknown, 30));
    try std.testing.expect(t.throttled);
    try std.testing.expectEqual(@as(?u16, 60), t.step(.light, 30));
    try std.testing.expect(!t.throttled);
    try std.testing.expectEqual(@as(?u16, null), t.step(.none, 60));
}

test "thermal throttle restores the display rate and follows a changed cap" {
    var t: Throttle = .{};
    try std.testing.expectEqual(@as(?u16, 30), t.step(.emergency, 0));
    try std.testing.expectEqual(@as(?u16, 0), t.step(.none, 30));
    // The game changes its cap while healthy: that is what comes back.
    try std.testing.expectEqual(@as(?u16, null), t.step(.light, 45));
    try std.testing.expectEqual(@as(?u16, 30), t.step(.severe, 45));
    try std.testing.expectEqual(@as(?u16, 45), t.step(.light, 30));
}

test "thermal throttle never raises a cap already at or under 30" {
    var t: Throttle = .{};
    try std.testing.expectEqual(@as(?u16, null), t.step(.critical, 30));
    try std.testing.expect(!t.throttled);
    try std.testing.expectEqual(@as(?u16, null), t.step(.severe, 24));
}

test "thermal throttle keeps a cap the game sets while throttled" {
    var t: Throttle = .{};
    try std.testing.expectEqual(@as(?u16, 30), t.step(.severe, 60));
    // The game picks 45 while the device is still hot: throttle again from it, and restore it, not 60.
    try std.testing.expectEqual(@as(?u16, 30), t.step(.severe, 45));
    try std.testing.expectEqual(@as(?u16, null), t.step(.critical, 30));
    try std.testing.expectEqual(@as(?u16, 45), t.step(.light, 30));
    // The game picks 24 while throttled: nothing to cut, and nothing to restore later.
    try std.testing.expectEqual(@as(?u16, 30), t.step(.severe, 45));
    try std.testing.expectEqual(@as(?u16, null), t.step(.severe, 24));
    try std.testing.expect(!t.throttled);
    try std.testing.expectEqual(@as(?u16, null), t.step(.none, 24));
    // The game moves to a cap while throttled and the device has cooled: no stale restore.
    try std.testing.expectEqual(@as(?u16, 30), t.step(.severe, 60));
    try std.testing.expectEqual(@as(?u16, null), t.step(.none, 50));
}
