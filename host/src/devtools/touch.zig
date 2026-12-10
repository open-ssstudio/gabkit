//! The touch gesture that shows and hides the dev tools: a few fingers held still on the screen together (docs/devtools.md,
//! "Dev tools by touch"). `Tracker` is plain arithmetic on contacts and times. The host feeds it every touch contact before
//! the game sees it, and polls it once a frame, because a hold produces no event.
//!
//! The rules that keep a game's own touches from opening the tools by accident:
//!   * exactly `fingers` contacts are down, no more, and they all stay within `slop` of where they landed;
//!   * they stay like that for `hold` seconds, counted from the moment the last one landed;
//!   * anything else (a finger lifting, drifting, or one more landing) spoils the attempt until every finger is up.
//! Once it fires, every contact is swallowed until all fingers lift, so the game never sees the tail of the gesture.

const std = @import("std");

/// The most fingers a gesture may ask for.
pub const max_fingers = 5;
/// Contacts tracked at once; one more spoils the attempt.
const max_contacts = 8;

/// How the gesture is set up (`Options.touch_open`).
pub const Gesture = struct {
    /// Fingers that must be down together, 2 to `max_fingers`. A game whose own play holds this many still fingers picks
    /// another count, or turns the gesture off.
    fingers: u8 = 3,
    /// Seconds the fingers stay down and still.
    hold: f32 = 0.6,
    /// How far a finger may drift from where it landed, in millimetres.
    slop_mm: f32 = 4,

    pub fn valid(g: Gesture) bool {
        return g.fingers >= 2 and g.fingers <= max_fingers and g.hold > 0 and std.math.isFinite(g.hold) and g.slop_mm > 0;
    }
};

pub const Phase = enum { down, move, up, cancel };

const Contact = struct { key: u64, x: f32, y: f32, scripted: bool };

pub const Tracker = struct {
    contacts: [max_contacts]Contact = undefined,
    count: u8 = 0,
    /// A contact beyond `max_contacts` is down.
    overflow: u8 = 0,
    /// The attempt is spoiled until every finger is up.
    spoiled: bool = false,
    /// A gesture fired: every contact is swallowed until every finger is up.
    swallowing: bool = false,
    /// When the last of the fingers landed, seconds.
    since: f32 = 0,

    fn find(t: *const Tracker, key: u64) ?usize {
        for (t.contacts[0..t.count], 0..) |c, i| if (c.key == key) return i;
        return null;
    }

    fn down(t: *const Tracker) usize {
        return t.count + t.overflow;
    }

    /// One contact changed. `slop` is in the same unit as `x` and `y` (device pixels), `now` in seconds. `scripted` marks a
    /// finger the agent holds (`forgetScripted`). True when the contact belongs to a gesture that fired: drop it.
    pub fn feed(t: *Tracker, g: Gesture, slop: f32, key: u64, scripted: bool, phase: Phase, x: f32, y: f32, now: f32) bool {
        const known = t.find(key);
        switch (phase) {
            .down => if (known == null) {
                if (t.count == max_contacts) {
                    t.overflow +|= 1;
                    t.spoiled = true;
                } else {
                    t.contacts[t.count] = .{ .key = key, .x = x, .y = y, .scripted = scripted };
                    t.count += 1;
                    if (t.down() > g.fingers) t.spoiled = true;
                    if (t.down() == g.fingers) t.since = now;
                }
            },
            .move => if (known) |i| {
                const c = t.contacts[i];
                if (@abs(x - c.x) > slop or @abs(y - c.y) > slop) t.spoiled = true;
            },
            .up, .cancel => if (known) |i| {
                t.contacts[i] = t.contacts[t.count - 1];
                t.count -= 1;
                // Lifting early ends the attempt; a cancel is the system taking the touch.
                t.spoiled = true;
            } else if (t.overflow > 0) {
                t.overflow -= 1;
            },
        }
        const swallow = t.swallowing;
        t.settle();
        return swallow;
    }

    /// Nothing is down: the next attempt starts clean.
    fn settle(t: *Tracker) void {
        if (t.down() != 0) return;
        t.spoiled = false;
        t.swallowing = false;
    }

    /// The agent let go of its fingers (the host cancelled them with the gesture), and a script has no way to lift them
    /// afterwards: forget them, so the contacts the gesture swallowed do not wait for lifts that never come.
    pub fn forgetScripted(t: *Tracker) void {
        var i: usize = 0;
        while (i < t.count) {
            if (t.contacts[i].scripted) {
                t.contacts[i] = t.contacts[t.count - 1];
                t.count -= 1;
            } else i += 1;
        }
        t.settle();
    }

    /// Call every frame. True once, when the hold completes: the caller shows or hides the tools and cancels what the game
    /// has seen of these fingers.
    pub fn poll(t: *Tracker, g: Gesture, now: f32) bool {
        if (t.spoiled or t.swallowing or t.down() != g.fingers) return false;
        if (now - t.since < g.hold) return false;
        t.swallowing = true;
        return true;
    }

    /// Forget every contact: the window lost focus or the app went to the background, and SDL cancels the fingers.
    pub fn reset(t: *Tracker) void {
        t.* = .{};
    }
};

fn contact(t: *Tracker, g: Gesture, key: u64, phase: Phase, x: f32, y: f32, now: f32) bool {
    return t.feed(g, 20, key, false, phase, x, y, now);
}

test "devtools touch gesture fires after the hold with exactly the asked number of still fingers" {
    const g: Gesture = .{};
    var t: Tracker = .{};
    _ = contact(&t, g, 1, .down, 100, 100, 0);
    _ = contact(&t, g, 2, .down, 200, 100, 0.01);
    try std.testing.expect(!t.poll(g, 5));
    _ = contact(&t, g, 3, .down, 300, 100, 0.02);
    try std.testing.expect(!t.poll(g, 0.5));
    // A little drift inside the slop is a hold still.
    _ = contact(&t, g, 2, .move, 210, 105, 0.3);
    try std.testing.expect(t.poll(g, 0.65));
    // It fires once, then swallows until every finger is up.
    try std.testing.expect(!t.poll(g, 1));
    try std.testing.expect(contact(&t, g, 2, .up, 210, 105, 1.2));
    try std.testing.expect(contact(&t, g, 4, .down, 50, 50, 1.3));
    try std.testing.expect(contact(&t, g, 4, .up, 50, 50, 1.4));
    try std.testing.expect(contact(&t, g, 1, .up, 100, 100, 1.5));
    try std.testing.expect(contact(&t, g, 3, .up, 300, 100, 1.6));
    // All up: the game gets its touches again, and a new gesture can fire.
    try std.testing.expect(!contact(&t, g, 5, .down, 1, 1, 2));
    try std.testing.expect(!contact(&t, g, 5, .up, 1, 1, 2.1));
}

test "devtools touch gesture ignores one finger, two fingers, a drift, a lift and a fourth finger" {
    const g: Gesture = .{};
    var t: Tracker = .{};
    // One finger held for ever is a long press, not the gesture.
    _ = contact(&t, g, 1, .down, 0, 0, 0);
    try std.testing.expect(!t.poll(g, 10));
    _ = contact(&t, g, 2, .down, 40, 0, 0);
    try std.testing.expect(!t.poll(g, 10));
    // The third finger drifts past the slop: spoiled until all lift.
    _ = contact(&t, g, 3, .down, 80, 0, 10);
    _ = contact(&t, g, 3, .move, 80, 60, 10.2);
    try std.testing.expect(!t.poll(g, 20));
    _ = contact(&t, g, 3, .move, 80, 0, 20);
    try std.testing.expect(!t.poll(g, 30));
    for ([_]u64{ 1, 2, 3 }) |k| _ = contact(&t, g, k, .up, 0, 0, 31);
    // A lifted finger spoils the attempt even when it lands again.
    _ = contact(&t, g, 1, .down, 0, 0, 40);
    _ = contact(&t, g, 2, .down, 40, 0, 40);
    _ = contact(&t, g, 3, .down, 80, 0, 40);
    _ = contact(&t, g, 3, .up, 80, 0, 40.2);
    _ = contact(&t, g, 3, .down, 80, 0, 40.3);
    try std.testing.expect(!t.poll(g, 50));
    for ([_]u64{ 1, 2, 3 }) |k| _ = contact(&t, g, k, .up, 0, 0, 51);
    // A fourth finger spoils a three-finger gesture.
    for ([_]u64{ 1, 2, 3, 4 }) |k| _ = contact(&t, g, k, .down, @floatFromInt(k * 40), 0, 60);
    try std.testing.expect(!t.poll(g, 70));
    for ([_]u64{ 1, 2, 3, 4 }) |k| _ = contact(&t, g, k, .cancel, 0, 0, 71);
    try std.testing.expectEqual(@as(usize, 0), t.down());
    // The count is configurable: a two-finger gesture fires with two.
    const two: Gesture = .{ .fingers = 2, .hold = 0.3 };
    _ = contact(&t, two, 1, .down, 0, 0, 80);
    _ = contact(&t, two, 2, .down, 40, 0, 80);
    try std.testing.expect(t.poll(two, 80.4));
}

test "devtools touch gesture holds are counted from the last landing, and a crowd of contacts does not overflow" {
    const g: Gesture = .{ .hold = 1 };
    var t: Tracker = .{};
    _ = contact(&t, g, 1, .down, 0, 0, 0);
    _ = contact(&t, g, 2, .down, 40, 0, 0.5);
    _ = contact(&t, g, 3, .down, 80, 0, 0.9);
    try std.testing.expect(!t.poll(g, 1.5));
    try std.testing.expect(t.poll(g, 1.95));
    t.reset();
    for (0..12) |k| _ = contact(&t, g, k, .down, @floatFromInt(k), 0, 0);
    try std.testing.expect(!t.poll(g, 5));
    for (0..12) |k| _ = contact(&t, g, k, .up, 0, 0, 6);
    try std.testing.expectEqual(@as(usize, 0), t.down());
}

test "devtools touch gesture options reject counts and holds that cannot work" {
    try std.testing.expect((Gesture{}).valid());
    try std.testing.expect(!(Gesture{ .fingers = 1 }).valid());
    try std.testing.expect(!(Gesture{ .fingers = 6 }).valid());
    try std.testing.expect(!(Gesture{ .hold = 0 }).valid());
}

test "devtools touch gesture forgets scripted fingers the host cancelled, so the swallowed ones do not wait for lifts" {
    const g: Gesture = .{ .hold = 0.3 };
    var t: Tracker = .{};
    for (0..3) |k| _ = t.feed(g, 20, k, true, .down, @floatFromInt(k * 40), 0, 0);
    try std.testing.expect(t.poll(g, 0.4));
    try std.testing.expect(t.feed(g, 20, 9, false, .down, 5, 5, 0.5));
    t.forgetScripted();
    // The one real finger is still down and still swallowed.
    try std.testing.expect(t.feed(g, 20, 9, false, .move, 5, 5, 0.6));
    try std.testing.expect(t.feed(g, 20, 9, false, .up, 5, 5, 0.7));
    try std.testing.expect(!t.feed(g, 20, 10, false, .down, 5, 5, 0.8));
}
