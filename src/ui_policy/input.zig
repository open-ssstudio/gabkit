//! Pointer classification (GInputManager + HostPolicies InputClassification). The host samples the device and feeds
//! down/move/up with a position and a time in seconds; nothing here reads a clock.

const std = @import("std");

pub const Vec2 = extern struct { x: f32, y: f32 };

/// The most contacts the host tracks at once; `Finger.id` is a slot below this.
pub const max_fingers = 10;

pub const FingerPhase = enum(u8) { down, move, up, cancel };

/// What produced a contact: a mouse button, or a finger or pen on a touch surface.
pub const Device = enum(u8) { mouse, touch };

/// What a gamepad or a keyboard asks of the UI: the four directions, the confirm button (A, Enter, Space) and the cancel
/// button (B, Escape). `host.pad.Navigator` produces them and `gk_ui_controls.Controls.nav` takes them.
pub const Nav = enum { up, down, left, right, activate, back };

/// One contact of a multi-finger stream (`host.app.Event.finger`, `Config.fingers`). `id` is a slot, the lowest free one
/// at `down`, stable until `up` or `cancel`; a freed slot is reused. `pos` is in drawable pixels, like pointer events.
/// `captured` is true when UI or dev tools claimed the contact at `down`; it stays true for the contact's life.
pub const Finger = struct {
    id: u8,
    phase: FingerPhase,
    pos: Vec2,
    pressure: f32 = 1,
    device: Device,
    captured: bool,
};

pub const InputType = enum(u8) {
    none = 0,
    tap = 1,
    swipe = 2,
    drag = 3,
    /// Only produced by `Tracker`: released after a long press that never moved.
    long_press = 4,
};

pub const Config = extern struct {
    max_tap_distance: f32,
    max_tap_time: f32,
    min_swipe_distance: f32,
    max_swipe_time: f32,
    /// Compared against the squared displacement, as GInputManager does.
    move_threshold: f32,
    /// Hold time after which `Tracker.pollLongPress` fires. Not in GabCore; <= 0 disables it.
    long_press_time: f32 = 0,
};

/// NaN inputs fall through to `.drag`, matching the C# comparison order.
pub fn classify(distance: f32, delta_time: f32, cfg: Config) InputType {
    if (distance < cfg.max_tap_distance and delta_time <= cfg.max_tap_time) return .tap;
    if (distance >= cfg.min_swipe_distance and delta_time <= cfg.max_swipe_time) return .swipe;
    return .drag;
}

pub const Snapshot = extern struct {
    type: InputType = .none,
    time_since_pressed: f32 = 0,
    direction: Vec2 = .{ .x = 0, .y = 0 },
    position: Vec2 = .{ .x = 0, .y = 0 },
};

/// Press-snapshot state machine. One pointer at a time.
pub const Tracker = struct {
    cfg: Config,
    pressed: bool = false,
    moved: bool = false,
    /// True when the host reported the press began over UI that already consumed it.
    handled: bool = false,
    long_press_fired: bool = false,
    start: Vec2 = .{ .x = 0, .y = 0 },
    last: Vec2 = .{ .x = 0, .y = 0 },
    start_time: f32 = 0,

    pub fn init(cfg: Config) Tracker {
        return .{ .cfg = cfg };
    }

    pub fn down(self: *Tracker, pos: Vec2, time: f32, handled: bool) void {
        self.* = .{ .cfg = self.cfg, .pressed = true, .handled = handled, .start = pos, .last = pos, .start_time = time };
    }

    pub fn move(self: *Tracker, pos: Vec2, time: f32) void {
        _ = time;
        if (!self.pressed) return;
        self.last = pos;
        if (!self.moved and sqrDistance(self.start, pos) > self.cfg.move_threshold) self.moved = true;
    }

    /// Classification of the press so far, without ending it (GInputManager `GetSnapshot(force)`).
    pub fn peek(self: *Tracker, pos: Vec2, time: f32) Snapshot {
        if (!self.pressed) return .{};
        self.move(pos, time);
        const dir: Vec2 = .{ .x = pos.x - self.start.x, .y = pos.y - self.start.y };
        const dt = time - self.start_time;
        const d = @sqrt(dir.x * dir.x + dir.y * dir.y);
        return .{ .type = classify(d, dt, self.cfg), .time_since_pressed = dt, .direction = dir, .position = pos };
    }

    pub fn up(self: *Tracker, pos: Vec2, time: f32) Snapshot {
        var snap = self.peek(pos, time);
        if (self.pressed and self.long_press_fired and !self.moved) snap.type = .long_press;
        self.pressed = false;
        return snap;
    }

    pub fn cancel(self: *Tracker) void {
        self.pressed = false;
    }

    pub fn isMoved(self: Tracker) bool {
        return self.moved;
    }

    /// True once per press, when the pointer has been held still for `long_press_time`.
    pub fn pollLongPress(self: *Tracker, time: f32) bool {
        if (!self.pressed or self.long_press_fired or self.moved) return false;
        if (self.cfg.long_press_time <= 0) return false;
        if (time - self.start_time < self.cfg.long_press_time) return false;
        self.long_press_fired = true;
        return true;
    }

    /// GInputManager.IsHolding: a drag-length press that has not moved.
    pub fn isHolding(self: *Tracker, pos: Vec2, time: f32) bool {
        return self.peek(pos, time).type == .drag and !self.moved;
    }

    fn sqrDistance(a: Vec2, b: Vec2) f32 {
        const x = b.x - a.x;
        const y = b.y - a.y;
        return x * x + y * y;
    }
};

const test_cfg: Config = .{ .max_tap_distance = 5, .max_tap_time = 0.3, .min_swipe_distance = 10, .max_swipe_time = 0.5, .move_threshold = 4, .long_press_time = 0.6 };

// Golden: HostPolicies runtime-golden.json `input.0..55` (RuntimeTrace: 8 distances x 7 times).
test "classify matches the runtime golden" {
    const nan = std.math.nan(f32);
    const inf = std.math.inf(f32);
    const ds = [_]f32{ -1, 0, 4.999, 5, 9.999, 10, nan, inf };
    const ts = [_]f32{ -0.1, 0, 0.3, 0.3001, 0.5, 0.5001, nan };
    const expected = [_]u8{
        1, 1, 1, 3, 3, 3, 3, 1, 1, 1, 3, 3, 3, 3,
        1, 1, 1, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3,
        3, 3, 3, 3, 3, 3, 3, 2, 2, 2, 2, 2, 3, 3,
        3, 3, 3, 3, 3, 3, 3, 2, 2, 2, 2, 2, 3, 3,
    };
    var i: usize = 0;
    for (ds) |d| for (ts) |t| {
        try std.testing.expectEqual(expected[i], @backingInt(classify(d, t, test_cfg)));
        i += 1;
    };
}

test "tracker tap, swipe, drag" {
    var t = Tracker.init(test_cfg);
    t.down(.{ .x = 0, .y = 0 }, 1.0, false);
    try std.testing.expectEqual(InputType.tap, t.up(.{ .x = 1, .y = 0 }, 1.1).type);

    t.down(.{ .x = 0, .y = 0 }, 2.0, false);
    t.move(.{ .x = 20, .y = 0 }, 2.2);
    const s = t.up(.{ .x = 30, .y = 0 }, 2.3);
    try std.testing.expectEqual(InputType.swipe, s.type);
    try std.testing.expectEqual(@as(f32, 30), s.direction.x);
    try std.testing.expect(t.isMoved());

    t.down(.{ .x = 0, .y = 0 }, 3.0, true);
    try std.testing.expect(t.handled);
    try std.testing.expectEqual(InputType.drag, t.up(.{ .x = 20, .y = 0 }, 4.0).type);
    // Not pressed: nothing to report.
    try std.testing.expectEqual(InputType.none, t.up(.{ .x = 0, .y = 0 }, 5.0).type);
}

test "tracker long press fires once and survives to release" {
    var t = Tracker.init(test_cfg);
    t.down(.{ .x = 10, .y = 10 }, 0, false);
    try std.testing.expect(!t.pollLongPress(0.5));
    try std.testing.expect(t.isHolding(.{ .x = 10, .y = 10 }, 0.7));
    try std.testing.expect(t.pollLongPress(0.7));
    try std.testing.expect(!t.pollLongPress(0.8));
    try std.testing.expectEqual(InputType.long_press, t.up(.{ .x = 10, .y = 10 }, 0.9).type);

    // Moving cancels the long press.
    t.down(.{ .x = 0, .y = 0 }, 0, false);
    t.move(.{ .x = 9, .y = 0 }, 0.2);
    try std.testing.expect(!t.pollLongPress(1.0));
}
