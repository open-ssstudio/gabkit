//! Global tooltip dismissal rules (GlobalTooltipController): who is current, what a press does to it, and the
//! one-press suppression that stops the press that opened a tooltip from closing it. The host owns the tooltip
//! views and the hit tests; it passes the results in and hides whatever ids come back.

const std = @import("std");

pub const TurnOffType = enum(u8) {
    /// Any press hides the tooltip.
    normal = 0,
    /// A press inside the tooltip's own rect keeps it; outside hides it.
    required_click_outside_object = 1,
    /// A press for which the pointer processor reports "inside" keeps it (needs `setPointerProcessor(true)`).
    self_and_other_object = 2,
};

pub const Id = u32;

pub const Tracker = struct {
    current: ?Id = null,
    current_turn_off: TurnOffType = .normal,
    last: ?Id = null,
    has_pointer_processor: bool = false,
    /// True from a hide / replacement until the next press or `flush`; swallows exactly one press.
    suppress_next_press: bool = false,

    pub const Error = error{AlreadySet};

    pub fn init() Tracker {
        return .{};
    }

    /// Mirrors Initialize: forgets the suppression flag.
    pub fn reset(self: *Tracker) void {
        self.suppress_next_press = false;
    }

    /// Makes `id` current. Returns the previous processor, which the host must hide; replacing one also arms the
    /// one-press suppression (the press that opened `id` is still on its way). `error.AlreadySet` for the same id.
    pub fn setProcessor(self: *Tracker, id: Id, turn_off: TurnOffType) Error!?Id {
        if (self.current) |c| if (c == id) return error.AlreadySet;
        const previous = self.current;
        if (previous != null) self.suppress_next_press = true;
        self.current = id;
        self.current_turn_off = turn_off;
        return previous;
    }

    /// Whether a pointer processor (the host's "inside" test for `.self_and_other_object`) is registered. Cleared
    /// whenever the current processor is.
    pub fn setPointerProcessor(self: *Tracker, present: bool) void {
        self.has_pointer_processor = present;
    }

    /// A pointer press. `inside_rect` is the press-in-tooltip test, `inside_pointer_obj` the pointer processor's
    /// answer; the host may pass false for whichever the current turn-off type does not use. Returns the id to hide,
    /// or null when the tooltip stays (or there is none).
    pub fn pressed(self: *Tracker, inside_rect: bool, inside_pointer_obj: bool) ?Id {
        if (self.current == null) return null;
        if (self.suppress_next_press) {
            self.suppress_next_press = false;
            return null;
        }
        switch (self.current_turn_off) {
            .required_click_outside_object => if (inside_rect) return null,
            .self_and_other_object => if (self.has_pointer_processor and inside_pointer_obj) return null,
            .normal => {},
        }
        return self.hide();
    }

    /// HideTooltip: arms the suppression even when nothing is current. Returns the id the host must hide.
    pub fn hide(self: *Tracker) ?Id {
        self.suppress_next_press = true;
        const c = self.current;
        self.clear();
        return c;
    }

    /// ClearProcessor: remembers the processor for `wasBlockedBy` without hiding it.
    pub fn clear(self: *Tracker) void {
        if (self.current) |c| self.last = c;
        self.current = null;
        self.has_pointer_processor = false;
    }

    pub fn wasBlockedBy(self: Tracker, id: Id) bool {
        return self.last != null and self.last.? == id;
    }

    /// End-of-frame: forgets the blocker and the suppression.
    pub fn flush(self: *Tracker) void {
        self.last = null;
        self.suppress_next_press = false;
    }
};

test "normal tooltip hides on press, blocker lasts until flush" {
    var t = Tracker.init();
    try std.testing.expectEqual(@as(?Id, null), try t.setProcessor(1, .normal));
    try std.testing.expectError(error.AlreadySet, t.setProcessor(1, .normal));
    try std.testing.expectEqual(@as(?Id, 1), t.pressed(false, false));
    try std.testing.expect(t.wasBlockedBy(1));
    try std.testing.expect(!t.wasBlockedBy(2));
    t.flush();
    try std.testing.expect(!t.wasBlockedBy(1));
    try std.testing.expectEqual(@as(?Id, null), t.pressed(false, false));
}

test "replacing a processor hides it and swallows the opening press" {
    var t = Tracker.init();
    _ = try t.setProcessor(1, .normal);
    try std.testing.expectEqual(@as(?Id, 1), try t.setProcessor(2, .normal));
    try std.testing.expectEqual(@as(?Id, null), t.pressed(false, false)); // suppressed
    try std.testing.expectEqual(@as(?Id, 2), t.pressed(false, false));
}

test "hide arms suppression even with no tooltip; flush clears it" {
    var t = Tracker.init();
    try std.testing.expectEqual(@as(?Id, null), t.hide());
    _ = try t.setProcessor(3, .normal);
    try std.testing.expectEqual(@as(?Id, null), t.pressed(false, false));
    _ = t.hide();
    t.flush();
    _ = try t.setProcessor(4, .normal);
    try std.testing.expectEqual(@as(?Id, 4), t.pressed(false, false));
}

test "turn-off types" {
    var t = Tracker.init();
    _ = try t.setProcessor(1, .required_click_outside_object);
    try std.testing.expectEqual(@as(?Id, null), t.pressed(true, false));
    try std.testing.expectEqual(@as(?Id, 1), t.pressed(false, true));

    _ = try t.setProcessor(2, .self_and_other_object);
    t.flush();
    // No pointer processor registered: behaves like normal.
    try std.testing.expectEqual(@as(?Id, 2), t.pressed(true, true));
    t.flush();
    _ = try t.setProcessor(3, .self_and_other_object);
    t.setPointerProcessor(true);
    try std.testing.expectEqual(@as(?Id, null), t.pressed(false, true));
    try std.testing.expectEqual(@as(?Id, 3), t.pressed(true, false));
    try std.testing.expect(!t.has_pointer_processor);
}
