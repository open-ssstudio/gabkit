//! The touch gesture that shows and hides the dev tools: a few fingers held still on the screen together (docs/devtools.md,
//! "Dev tools by touch"). `Tracker` is plain arithmetic on contacts and times. The host feeds it every touch contact before
//! the game sees it, and polls it once a frame, because a hold produces no event.
//!
//! The rules that keep a game's own touches from opening the tools by accident:
//!   * exactly `fingers` contacts are down, no more, and they all stay within `slop` of where they landed;
//!   * they stay like that for `hold` seconds, counted from the moment the last one landed (in whole frames under a fixed step);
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

    /// True when the settings make a gesture that can fire: 2 to `max_fingers` fingers, and a positive, finite hold and slop.
    pub fn valid(g: Gesture) bool {
        return g.fingers >= 2 and g.fingers <= max_fingers and g.hold > 0 and std.math.isFinite(g.hold) and g.slop_mm > 0;
    }
};

/// What happened to a contact: it landed, moved, lifted, or the system took it away.
pub const Phase = enum { down, move, up, cancel };

/// Time as whole ticks: nanoseconds, or frames under a fixed step, where f32 seconds stop being exact once a run is long.
pub const Clock = struct {
    /// The current time, in ticks.
    now: u64,
    /// Ticks in one second: 1e9 for nanoseconds, or the fixed step's frames per second.
    per_second: u64,

    fn ticks(c: Clock, seconds: f32) u64 {
        // The 1e-3 forgives `hold * per_second` landing just above a whole number, as the pointer's long press does.
        return @intFromFloat(@min(@ceil(seconds * @as(f32, @floatFromInt(c.per_second)) - 1e-3), 1e15));
    }
};

/// A finger as SDL names it: the touch device and the finger on it.
pub const Id = struct { device: u64, finger: u64 };

const Contact = struct { id: Id, x: f32, y: f32, scripted: bool };

/// Follows the contacts and says when the gesture fires. Feed it every contact with `feed` and poll it once a frame.
pub const Tracker = struct {
    /// The contacts that are down, up to `max_contacts`.
    contacts: [max_contacts]Contact = undefined,
    /// How many of `contacts` are in use.
    count: u8 = 0,
    /// A contact beyond `max_contacts` is down.
    overflow: u8 = 0,
    /// The attempt is spoiled until every finger is up.
    spoiled: bool = false,
    /// A gesture fired: every contact is swallowed until every finger is up.
    swallowing: bool = false,
    /// When the last of the fingers landed, in `Clock` ticks.
    since: u64 = 0,

    fn find(t: *const Tracker, id: Id) ?usize {
        for (t.contacts[0..t.count], 0..) |c, i| if (c.id.device == id.device and c.id.finger == id.finger) return i;
        return null;
    }

    fn down(t: *const Tracker) usize {
        return t.count + t.overflow;
    }

    /// One contact changed. `slop` is in the same unit as `x` and `y` (device pixels). `scripted` marks a finger the agent
    /// holds (`forgetScripted`). True when the contact belongs to a gesture that fired: drop it.
    pub fn feed(t: *Tracker, g: Gesture, slop: f32, id: Id, scripted: bool, phase: Phase, x: f32, y: f32, clock: Clock) bool {
        const known = t.find(id);
        switch (phase) {
            .down => if (known == null) {
                if (t.count == max_contacts) {
                    t.overflow +|= 1;
                    t.spoiled = true;
                } else {
                    t.contacts[t.count] = .{ .id = id, .x = x, .y = y, .scripted = scripted };
                    t.count += 1;
                    if (t.down() > g.fingers) t.spoiled = true;
                    if (t.down() == g.fingers) t.since = clock.now;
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
                // Only a crowd that overflowed has contacts that were not kept; any other stray lift changes nothing.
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

    /// Drops the real contacts whose lift never arrived: `devices` are the touch devices SDL knows (a contact of another
    /// device is left alone) and `live` the fingers it has down now. Without this a lost lift leaves the tracker swallowing
    /// every touch, or never firing. The contacts the agent holds are not SDL's and stay.
    pub fn prune(t: *Tracker, devices: []const u64, live: []const Id) void {
        var i: usize = 0;
        var real: usize = 0;
        while (i < t.count) {
            const c = t.contacts[i];
            const gone = !c.scripted and std.mem.indexOfScalar(u64, devices, c.id.device) != null and for (live) |l| {
                if (l.device == c.id.device and l.finger == c.id.finger) break false;
            } else true;
            if (gone) {
                t.contacts[i] = t.contacts[t.count - 1];
                t.count -= 1;
                t.spoiled = true;
            } else {
                real += @intFromBool(!c.scripted);
                i += 1;
            }
        }
        t.overflow = @intCast(@min(t.overflow, live.len -| real));
        t.settle();
    }

    /// Call every frame. True once, when the hold completes: the caller shows or hides the tools and cancels what the game
    /// has seen of these fingers.
    pub fn poll(t: *Tracker, g: Gesture, clock: Clock) bool {
        if (t.spoiled or t.swallowing or t.down() != g.fingers) return false;
        if (clock.now -| t.since < clock.ticks(g.hold)) return false;
        t.swallowing = true;
        return true;
    }

    /// Forget every contact: the window lost focus or the app went to the background, and SDL cancels the fingers.
    pub fn reset(t: *Tracker) void {
        t.* = .{};
    }
};

fn at(seconds: f32) Clock {
    return .{ .now = @intFromFloat(seconds * 1e9), .per_second = 1_000_000_000 };
}

fn finger(n: u64) Id {
    return .{ .device = 1, .finger = n };
}

fn contact(t: *Tracker, g: Gesture, key: u64, phase: Phase, x: f32, y: f32, now: f32) bool {
    return t.feed(g, 20, finger(key), false, phase, x, y, at(now));
}

test "devtools touch gesture fires after the hold with exactly the asked number of still fingers" {
    const g: Gesture = .{};
    var t: Tracker = .{};
    _ = contact(&t, g, 1, .down, 100, 100, 0);
    _ = contact(&t, g, 2, .down, 200, 100, 0.01);
    try std.testing.expect(!t.poll(g, at(5)));
    _ = contact(&t, g, 3, .down, 300, 100, 0.02);
    try std.testing.expect(!t.poll(g, at(0.5)));
    // A little drift inside the slop is a hold still.
    _ = contact(&t, g, 2, .move, 210, 105, 0.3);
    try std.testing.expect(t.poll(g, at(0.65)));
    // It fires once, then swallows until every finger is up.
    try std.testing.expect(!t.poll(g, at(1)));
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
    try std.testing.expect(!t.poll(g, at(10)));
    _ = contact(&t, g, 2, .down, 40, 0, 0);
    try std.testing.expect(!t.poll(g, at(10)));
    // The third finger drifts past the slop: spoiled until all lift.
    _ = contact(&t, g, 3, .down, 80, 0, 10);
    _ = contact(&t, g, 3, .move, 80, 60, 10.2);
    try std.testing.expect(!t.poll(g, at(20)));
    _ = contact(&t, g, 3, .move, 80, 0, 20);
    try std.testing.expect(!t.poll(g, at(30)));
    for ([_]u64{ 1, 2, 3 }) |k| _ = contact(&t, g, k, .up, 0, 0, 31);
    // A lifted finger spoils the attempt even when it lands again.
    _ = contact(&t, g, 1, .down, 0, 0, 40);
    _ = contact(&t, g, 2, .down, 40, 0, 40);
    _ = contact(&t, g, 3, .down, 80, 0, 40);
    _ = contact(&t, g, 3, .up, 80, 0, 40.2);
    _ = contact(&t, g, 3, .down, 80, 0, 40.3);
    try std.testing.expect(!t.poll(g, at(50)));
    for ([_]u64{ 1, 2, 3 }) |k| _ = contact(&t, g, k, .up, 0, 0, 51);
    // A fourth finger spoils a three-finger gesture.
    for ([_]u64{ 1, 2, 3, 4 }) |k| _ = contact(&t, g, k, .down, @floatFromInt(k * 40), 0, 60);
    try std.testing.expect(!t.poll(g, at(70)));
    for ([_]u64{ 1, 2, 3, 4 }) |k| _ = contact(&t, g, k, .cancel, 0, 0, 71);
    try std.testing.expectEqual(@as(usize, 0), t.down());
    // The count is configurable: a two-finger gesture fires with two.
    const two: Gesture = .{ .fingers = 2, .hold = 0.3 };
    _ = contact(&t, two, 1, .down, 0, 0, 80);
    _ = contact(&t, two, 2, .down, 40, 0, 80);
    try std.testing.expect(t.poll(two, at(80.4)));
}

test "devtools touch gesture holds are counted from the last landing, and a crowd of contacts does not overflow" {
    const g: Gesture = .{ .hold = 1 };
    var t: Tracker = .{};
    _ = contact(&t, g, 1, .down, 0, 0, 0);
    _ = contact(&t, g, 2, .down, 40, 0, 0.5);
    _ = contact(&t, g, 3, .down, 80, 0, 0.9);
    try std.testing.expect(!t.poll(g, at(1.5)));
    try std.testing.expect(t.poll(g, at(1.95)));
    t.reset();
    for (0..12) |k| _ = contact(&t, g, k, .down, @floatFromInt(k), 0, 0);
    try std.testing.expect(!t.poll(g, at(5)));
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
    for (0..3) |k| _ = t.feed(g, 20, finger(k), true, .down, @floatFromInt(k * 40), 0, at(0));
    try std.testing.expect(t.poll(g, at(0.4)));
    try std.testing.expect(t.feed(g, 20, finger(9), false, .down, 5, 5, at(0.5)));
    t.forgetScripted();
    // The one real finger is still down and still swallowed.
    try std.testing.expect(t.feed(g, 20, finger(9), false, .move, 5, 5, at(0.6)));
    try std.testing.expect(t.feed(g, 20, finger(9), false, .up, 5, 5, at(0.7)));
    try std.testing.expect(!t.feed(g, 20, finger(10), false, .down, 5, 5, at(0.8)));
}

test "devtools touch gesture holds count whole frames under a fixed step, however long the run" {
    const g: Gesture = .{ .hold = 0.6 };
    var t: Tracker = .{};
    // 60 Hz, a run of a million frames: f32 seconds could not tell one frame from the next here.
    const start: u64 = 1_000_000;
    for (0..3) |k| _ = t.feed(g, 20, finger(k), false, .down, @floatFromInt(k * 40), 0, .{ .now = start, .per_second = 60 });
    try std.testing.expect(!t.poll(g, .{ .now = start + 35, .per_second = 60 }));
    try std.testing.expect(t.poll(g, .{ .now = start + 36, .per_second = 60 }));
}

test "devtools touch gesture drops contacts whose lift was lost, and a stray lift changes nothing" {
    const g: Gesture = .{ .hold = 0.3 };
    var t: Tracker = .{};
    for (0..3) |k| _ = contact(&t, g, k, .down, @floatFromInt(k * 40), 0, 0);
    try std.testing.expect(t.poll(g, at(0.4)));
    // Two lifts are lost: the tracker still swallows, and would swallow for ever.
    _ = contact(&t, g, 0, .up, 0, 0, 1);
    try std.testing.expect(contact(&t, g, 3, .down, 5, 5, 1.1));
    // SDL lists only finger 3 as down: the gone ones are dropped, and the swallowing ends with the last contact.
    t.prune(&.{1}, &.{finger(3)});
    try std.testing.expectEqual(@as(usize, 1), t.down());
    try std.testing.expect(t.swallowing);
    t.prune(&.{1}, &.{});
    try std.testing.expectEqual(@as(usize, 0), t.down());
    try std.testing.expect(!t.swallowing and !t.spoiled);
    // A fresh gesture fires again.
    for (10..13) |k| _ = contact(&t, g, k, .down, @floatFromInt(k * 40), 0, 2);
    try std.testing.expect(t.poll(g, at(2.4)));
    // A lift for a finger the tracker never saw changes nothing while nothing overflowed.
    try std.testing.expect(contact(&t, g, 77, .up, 0, 0, 3));
    try std.testing.expectEqual(@as(usize, 3), t.down());
    // The agent's fingers are not SDL's: pruning keeps them.
    t.reset();
    _ = t.feed(g, 20, finger(1), true, .down, 0, 0, at(0));
    _ = t.feed(g, 20, finger(2), false, .down, 40, 0, at(0));
    t.prune(&.{1}, &.{});
    try std.testing.expectEqual(@as(usize, 1), t.down());
    // A contact of a device SDL does not list is not SDL's to judge.
    t.reset();
    _ = t.feed(g, 20, .{ .device = 9, .finger = 1 }, false, .down, 0, 0, at(0));
    t.prune(&.{1}, &.{});
    try std.testing.expectEqual(@as(usize, 1), t.down());
}
