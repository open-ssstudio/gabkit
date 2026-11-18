//! AdvanceButtonTiming: scalar timing rules for hold-to-confirm and repeat-on-held buttons. The host owns the
//! interaction modes, sounds and callbacks.

const std = @import("std");

pub const min_repeat_interval: f32 = 0.05;

/// Adds `dt` to `holding_time` and returns the progress (`holding_time / required_time`, NaN when both are 0).
pub fn advanceHold(holding_time: *f32, dt: f32, required_time: f32) f32 {
    holding_time.* += dt;
    return holding_time.* / required_time;
}

/// Returns false on the tick that crosses the threshold (and on earlier ticks), true once held.
pub fn advanceRepeatFrame(holding_time: *f32, is_held: *bool, dt: f32, holding_threshold: f32) bool {
    holding_time.* += dt;
    if (!is_held.*) {
        if (holding_time.* >= holding_threshold) is_held.* = true;
        return false;
    }
    return true;
}

/// `currentInterval * factor`, floored at 0.05 s. A NaN product stays NaN (the floor compares `0.05 > next`).
pub fn decreaseRepeatInterval(current: f32, factor: f32) f32 {
    const next = current * factor;
    return if (min_repeat_interval > next) min_repeat_interval else next;
}

pub const Mode = enum(u8) { single_press, hold_or_press, repeat_on_held };

/// Host-facing state machine over the three scalar rules; the host performs whatever `Event` asks for.
pub const Event = enum(u8) {
    none,
    /// `holding` progress changed; read `progress`.
    holding,
    /// Hold completed: stop the hold visual, run the click sound.
    held,
    /// Repeat fired: play motion click and the click event.
    repeat_click,
};

pub const Button = struct {
    mode: Mode,
    holding_interval: f32,
    decrease_factor: f32,
    required_time: f32,
    repeat_threshold: f32 = 0.5,

    is_pressing: bool = false,
    is_held: bool = false,
    holding_time: f32 = 0,
    current_interval: f32 = 0,
    progress: f32 = 0,

    pub fn pointerDown(self: *Button) void {
        self.is_pressing = true;
        self.is_held = false;
        self.current_interval = self.holding_interval;
        self.holding_time = 0;
    }

    pub fn pointerUp(self: *Button) void {
        self.is_pressing = false;
    }

    pub fn update(self: *Button, dt: f32) Event {
        if (!self.is_pressing) return .none;
        switch (self.mode) {
            .single_press => return .none,
            .hold_or_press => {
                self.progress = advanceHold(&self.holding_time, dt, self.required_time);
                if (self.progress < 1) return .holding;
                self.is_pressing = false;
                return .held;
            },
            .repeat_on_held => {
                if (!advanceRepeatFrame(&self.holding_time, &self.is_held, dt, self.repeat_threshold)) return .none;
                if (self.holding_time >= self.current_interval) {
                    self.current_interval = decreaseRepeatInterval(self.current_interval, self.decrease_factor);
                    self.holding_time = 0;
                    return .repeat_click;
                }
                return .none;
            },
        }
    }
};

fn bits(f: f32) u32 {
    return if (std.math.isNan(f)) 0x7FC00000 else @bitCast(f);
}

// Golden: presentation-pure-golden.json `advanceButton` (initial holdingTime .2f is overwritten by PointerDown).
test "hold scenario matches golden" {
    var b: Button = .{ .mode = .hold_or_press, .holding_interval = 0.1, .decrease_factor = 0.5, .required_time = 0.3 };
    b.pointerDown();
    // holding frames: 3EAAAAAA (1/3), 3F2AAAAA (2/3), then the third frame completes with 3F800000.
    try std.testing.expectEqual(Event.holding, b.update(0.1));
    try std.testing.expectEqual(@as(u32, 0x3EAAAAAA), bits(b.progress));
    try std.testing.expectEqual(Event.holding, b.update(0.1));
    try std.testing.expectEqual(@as(u32, 0x3F2AAAAA), bits(b.progress));
    try std.testing.expectEqual(Event.held, b.update(0.1));
    try std.testing.expectEqual(@as(u32, 0x3F800000), bits(b.progress));
    try std.testing.expect(!b.is_pressing);
    try std.testing.expect(!b.is_held);
    try std.testing.expectEqual(@as(u32, 1050253722), bits(b.holding_time));
    try std.testing.expectEqual(@as(u32, 1036831949), bits(b.current_interval));
}

test "repeat scenario matches golden" {
    var b: Button = .{ .mode = .repeat_on_held, .holding_interval = 0.1, .decrease_factor = 0.5, .required_time = 0.3 };
    b.pointerDown();
    var clicks: u32 = 0;
    for ([_]f32{ 0.49, 0.01, 0.099, 0.001, 0.05 }) |dt| {
        if (b.update(dt) == .repeat_click) clicks += 1;
    }
    try std.testing.expectEqual(@as(u32, 2), clicks);
    try std.testing.expect(b.is_pressing);
    try std.testing.expect(b.is_held);
    try std.testing.expectEqual(@as(u32, 0), bits(b.holding_time));
    try std.testing.expectEqual(@as(u32, 1028443341), bits(b.current_interval));
}

test "repeat interval is floored and NaN-ordered" {
    try std.testing.expectEqual(@as(f32, 0.05), decreaseRepeatInterval(0.06, 0.5));
    try std.testing.expect(std.math.isNan(decreaseRepeatInterval(0.1, std.math.nan(f32))));
}

test "zero required time gives NaN progress and completes the hold" {
    var b: Button = .{ .mode = .hold_or_press, .holding_interval = 0.1, .decrease_factor = 0.5, .required_time = 0 };
    b.pointerDown();
    // 0/0 = NaN; `NaN < 1` is false, so the hold completes (golden: holding:7FC00000, then held).
    try std.testing.expectEqual(Event.held, b.update(0));
    try std.testing.expectEqual(@as(u32, 0x7FC00000), bits(b.progress));
    try std.testing.expect(!b.is_pressing);
}
