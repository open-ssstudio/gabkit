//! Button timing, two layers:
//! * The frozen C ABI of the old AdvanceButton port (`advanceHold`, `advanceRepeatFrame`, `decreaseRepeatInterval`,
//!   `Mode`, `Event`, `Button`): scalar rules whose bits match the C# goldens (`gk_button_*`). They must not change.
//! * The U9 timing core of GabKit UI buttons: `Behavior` (`tap`, `hold_confirm`, `repeat`) and `Press`, the state of one
//!   press. `Press.step(behavior, dt)` returns what happened in that step; it never allocates, reads no clock and gives
//!   the same counts for any partition of the same elapsed time. `gk_ui_controls` drives it from `Controls.step`. It is a
//!   separate core, not an adapter of the legacy `Button`: the legacy repeat schedule restarts its clock after each
//!   repeat and its hold progress is unclamped (NaN at zero time), which the U9 core deliberately does not do.
//! The host owns the interaction modes, sounds and callbacks.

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

// ── the U9 timing core ───────────────────────────────────────────────────────────────────────

/// The interval after one repeat: `current * accel`, never below `min`. A NaN product stays NaN.
pub fn nextInterval(current: f32, accel: f32, min: f32) f32 {
    const next = current * accel;
    return if (min > next) min else next;
}

/// What holding a button does. `tap` is the plain click; the others are decided at bind time or later.
pub const Behavior = union(enum) {
    /// A click when the pointer is released over the button.
    tap,
    /// Holding for `duration` confirms: progress 0..1 every step, one `held` at 1. Releasing early cancels. A quick tap
    /// does nothing (no click on release).
    hold_confirm: HoldConfirm,
    /// A press clicks at once. After `delay` it repeats every `interval`, the interval times `accel` after each repeat
    /// and never below `min`. Releasing stops it.
    repeat: Repeat,

    /// Finite, sensible numbers: a duration or delay not negative, an interval and acceleration above zero.
    pub fn valid(b: Behavior) bool {
        return switch (b) {
            .tap => true,
            .hold_confirm => |h| std.math.isFinite(h.duration) and h.duration >= 0,
            .repeat => |r| std.math.isFinite(r.delay) and r.delay >= 0 and
                std.math.isFinite(r.interval) and r.interval > 0 and
                std.math.isFinite(r.accel) and r.accel > 0 and
                std.math.isFinite(r.min) and r.min >= 0,
        };
    }
};

pub const HoldConfirm = struct {
    /// Seconds of holding that confirm. Zero confirms on the first step.
    duration: f32 = 0.6,
};

pub const Repeat = struct {
    /// Seconds from the press to the first repeat.
    delay: f32 = 0.4,
    /// Seconds between the first and the second repeat; later ones are `nextInterval`.
    interval: f32 = 0.2,
    /// Interval multiplier after each repeat (below 1 speeds up).
    accel: f32 = 0.85,
    /// Floor of the interval, seconds. Never below `interval_floor`.
    min: f32 = 0.05,
};

/// No repeat comes faster than this, whatever `Repeat.interval` and `min` say: it bounds the work of one step.
pub const interval_floor: f32 = 0.001;
/// Repeats one `step` reports at most. A stall longer than that many intervals drops the surplus and reschedules.
pub const max_repeats_per_step: u32 = 64;

/// The timing state of one press of a button with a `Behavior`.
pub const Press = struct {
    /// Seconds since `begin`, summed in f64.
    elapsed: f64 = 0,
    /// Repeat: when the next repeat fires, the interval that follows it and how many fired so far.
    next_at: f64 = 0,
    interval: f32 = 0,
    fired: u32 = 0,
    /// Hold: the confirm happened.
    held: bool = false,

    pub const Tick = struct {
        /// Hold: progress 0..1 after this step.
        progress: f32 = 0,
        /// Hold: this step confirmed.
        held: bool = false,
        /// Repeat: repeats that fired in this step; the first of them is number `fired - repeats + 1`.
        repeats: u32 = 0,
    };

    pub fn begin(p: *Press, b: Behavior) void {
        p.* = .{};
        switch (b) {
            .repeat => |r| {
                p.next_at = r.delay;
                p.interval = @max(r.interval, interval_floor);
            },
            else => {},
        }
    }

    /// Advances by `dt` seconds (a negative or non-finite `dt` counts as zero).
    pub fn step(p: *Press, b: Behavior, dt: f32) Tick {
        p.elapsed += if (std.math.isFinite(dt) and dt > 0) dt else 0;
        switch (b) {
            .tap => return .{},
            .hold_confirm => |h| {
                if (p.held) return .{ .progress = 1 };
                const progress: f32 = if (h.duration > 0) @floatCast(@min(1, p.elapsed / h.duration)) else 1;
                if (progress < 1) return .{ .progress = progress };
                p.held = true;
                return .{ .progress = 1, .held = true };
            },
            .repeat => |r| {
                const floor = @max(r.min, interval_floor);
                var n: u32 = 0;
                while (p.elapsed >= p.next_at) {
                    if (n == max_repeats_per_step) {
                        p.next_at = p.elapsed + p.interval;
                        break;
                    }
                    n += 1;
                    p.fired +%= 1;
                    p.next_at += p.interval;
                    p.interval = @max(nextInterval(p.interval, r.accel, floor), interval_floor);
                }
                return .{ .repeats = n };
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

/// Total repeats and the index of the last one after `total` seconds in steps of `dt`.
fn repeatsAfter(b: Behavior, total: f64, dt: f32) u32 {
    var p: Press = .{};
    p.begin(b);
    var done: f64 = 0;
    var sum: u32 = 0;
    while (done + dt <= total + 1e-9) : (done += dt) sum += p.step(b, dt).repeats;
    return sum;
}

test "tap has no timing" {
    var p: Press = .{};
    p.begin(.tap);
    try std.testing.expectEqual(Press.Tick{}, p.step(.tap, 5));
}

test "hold_confirm: progress, one held, an early end leaves progress short" {
    const b: Behavior = .{ .hold_confirm = .{ .duration = 0.5 } };
    var p: Press = .{};
    p.begin(b);
    try std.testing.expectApproxEqAbs(@as(f32, 0.2), p.step(b, 0.1).progress, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.6), p.step(b, 0.2).progress, 1e-6);
    const last = p.step(b, 0.3);
    try std.testing.expect(last.held);
    try std.testing.expectEqual(@as(f32, 1), last.progress);
    // Once held it stays held and never reports it again.
    const after = p.step(b, 0.3);
    try std.testing.expect(!after.held);
    try std.testing.expectEqual(@as(f32, 1), after.progress);
}

test "hold_confirm with duration 0 confirms on the first step" {
    const b: Behavior = .{ .hold_confirm = .{ .duration = 0 } };
    var p: Press = .{};
    p.begin(b);
    try std.testing.expect(p.step(b, 0).held);
}

test "repeat: first at the delay, then the interval shrinks by accel down to min" {
    const b: Behavior = .{ .repeat = .{ .delay = 0.4, .interval = 0.2, .accel = 0.5, .min = 0.06 } };
    var p: Press = .{};
    p.begin(b);
    try std.testing.expectEqual(@as(u32, 0), p.step(b, 0.39).repeats);
    try std.testing.expectEqual(@as(u32, 1), p.step(b, 0.02).repeats); // 0.4
    // Next: 0.4 + 0.2 = 0.6, then 0.7 (0.1), then 0.76 (0.06 floor), then 0.82.
    try std.testing.expectEqual(@as(u32, 0), p.step(b, 0.18).repeats); // 0.59
    try std.testing.expectEqual(@as(u32, 1), p.step(b, 0.02).repeats); // 0.61
    try std.testing.expectEqual(@as(u32, 1), p.step(b, 0.1).repeats); // 0.71
    try std.testing.expectEqual(@as(u32, 1), p.step(b, 0.06).repeats); // 0.77
    try std.testing.expectEqual(@as(u32, 1), p.step(b, 0.06).repeats); // 0.83
    try std.testing.expectEqual(@as(u32, 5), p.fired);
}

test "repeat counts do not depend on the step size" {
    const b: Behavior = .{ .repeat = .{ .delay = 0.5, .interval = 0.3, .accel = 0.8, .min = 0.07 } };
    // Check away from the exact repeat times (0.5, 0.8, 1.04, 1.232, ...), so f32 dt rounding cannot matter.
    for ([_]f64{ 0.45, 0.9, 1.1, 2.0, 3.37 }) |total| {
        const want = repeatsAfter(b, total, 1.0 / 240.0);
        try std.testing.expectEqual(want, repeatsAfter(b, total, 1.0 / 60.0));
        try std.testing.expectEqual(want, repeatsAfter(b, total, 1.0 / 30.0));
        try std.testing.expectEqual(want, repeatsAfter(b, total, 0.01));
    }
    // One huge step gives the same count as many small ones.
    var p: Press = .{};
    p.begin(b);
    try std.testing.expectEqual(repeatsAfter(b, 1.1, 1.0 / 240.0), p.step(b, 1.1).repeats);
}

test "repeat: a stall is capped and rescheduled, not a flood" {
    const b: Behavior = .{ .repeat = .{ .delay = 0, .interval = 0.01, .accel = 1, .min = 0.01 } };
    var p: Press = .{};
    p.begin(b);
    try std.testing.expectEqual(max_repeats_per_step, p.step(b, 1000).repeats);
    try std.testing.expectEqual(@as(u32, 0), p.step(b, 0.001).repeats);
}

test "behaviors are validated" {
    try std.testing.expect((Behavior{ .hold_confirm = .{ .duration = 0.3 } }).valid());
    try std.testing.expect(!(Behavior{ .hold_confirm = .{ .duration = -1 } }).valid());
    try std.testing.expect((Behavior{ .repeat = .{} }).valid());
    try std.testing.expect(!(Behavior{ .repeat = .{ .interval = 0 } }).valid());
    try std.testing.expect(!(Behavior{ .repeat = .{ .accel = std.math.nan(f32) } }).valid());
}
