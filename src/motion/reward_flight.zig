//! Rewards that leave one after another, hop, and fly along an arc to a counter. The counter steps up as each one
//! arrives and the target rings. Like `Pose`, it is a pure function of an age you keep: no state, no handles, no clock
//! and no allocation, so the same age gives the same result every time and a replay or a rewind needs nothing saved
//! (docs/motion.md "Rewards flying to a counter"). It knows nothing about currencies or art: it gives positions,
//! scales and numbers, and the game puts them on its own sprites and text.
//!
//! The beats follow `docs/ui-motion-standard.md`: an icon is fully opaque from its first visible frame and enters
//! by scale and position, the flight uses the standard's 0.34 s `in_quad` and the ring lasts about 0.12 s per swing.

const std = @import("std");
const root = @import("root.zig");
const arc = @import("arc.zig");
const count_up = @import("count.zig");
const pose = @import("pose.zig");

/// What `reduced_motion` does to the icons. Either way the counter ends on its final value.
pub const Reduced = enum {
    /// No icon is shown and the counter is at its final value at once.
    skip,
    /// Icons fly straight and quickly with no hop, no arc and no ring, and the counter steps as each arrives.
    straight,
};

/// The timings and shape of one flight. All times are seconds. A negative or non-finite time counts as 0.
pub const Config = struct {
    /// Time between one icon leaving and the next.
    stagger: f32 = 0.07,
    /// Wait before the first icon leaves.
    delay: f32 = 0,
    /// How high an icon hops before it flies, in the units of the positions you pass. 0 means no hop.
    hop_height: f32 = 48,
    /// The direction of the hop. The default is up on a y-down screen.
    hop_up: [2]f32 = .{ 0, -1 },
    /// How long the hop lasts. The icon pops in from `start_scale` over this time.
    hop_time: f32 = 0.22,
    /// How long the icon rests at its origin between the hop and the flight.
    hold: f32 = 0,
    /// How long the flight lasts.
    flight_time: f32 = 0.34,
    /// The ease of the flight. An accelerating ease reads as being pulled into the counter.
    flight_ease: root.Ease = .in_quad,
    /// The curve of the flight path.
    arc: arc.Kind = .quadratic,
    /// How far the path bulges off the straight line, as a fraction of its length: the middle of the path sits `bend / 2`
    /// of the distance off the line, so 0.25 puts it an eighth of the distance off (`arc.point`).
    bend: f32 = 0.25,
    /// How much each icon's bend differs from `bend`, as a fraction of it. Icons fan out, and the same icon always
    /// gets the same bend. 0 gives every icon the same path.
    bend_spread: f32 = 0.4,
    /// The scale an icon pops in from at the start of its hop. It is full size, 1, by the end.
    start_scale: f32 = 0.4,
    /// The scale an icon has when it reaches the counter.
    end_scale: f32 = 0.55,
    /// How long the counter takes to count up to the share one arrival adds.
    count_time: f32 = 0.18,
    /// The ease of that count. It never shows a number past the share.
    count_ease: root.Ease = .out_cubic,
    /// How far the target scales on an arrival: 0.3 means up to 30 percent bigger.
    ring_strength: f32 = 0.3,
    /// Swings per second of the ring.
    ring_hz: f32 = 3,
    /// Seconds for the swing to shrink to about a third (`wobble`).
    ring_decay: f32 = 0.12,
    /// Set from the player's setting. See `reduced`.
    reduced_motion: bool = false,
    /// What `reduced_motion` does.
    reduced: Reduced = .skip,
};

/// Where an icon is in its flight.
pub const Phase = enum {
    /// Not started: it is not shown yet.
    waiting,
    /// Hopping, or resting before the flight.
    hop,
    /// Flying along the arc.
    flight,
    /// Arrived: it is gone, and the counter has stepped for it.
    landed,
};

/// One icon at one moment.
pub const Icon = struct {
    /// Where the icon is: hopping, flying or landed.
    phase: Phase,
    /// The centre of the icon in the units of the positions you passed.
    pos: [2]f32,
    /// Scale around its centre.
    scale: f32,
    /// True while the icon should be drawn (`hop` and `flight`). It is fully opaque then: no fade.
    visible: bool,
};

fn time(x: f32) f32 {
    return if (x > 0 and std.math.isFinite(x)) x else 0;
}

/// `count` icons flying to `to`. Hold it in your game state or build it each frame: it is a small value.
pub const Flight = struct {
    /// How many icons fly.
    count: u16,
    /// Where they fly to: the centre of the counter, in the same units as the `from` you pass to `icon`.
    to: [2]f32,
    /// How the flight looks and how long it takes.
    config: Config = .{},

    /// The config with `reduced_motion` applied.
    fn eff(f: Flight) Config {
        var c = f.config;
        if (c.reduced_motion and c.reduced == .straight) {
            c.hop_height = 0;
            c.hop_time = 0;
            c.hold = 0;
            c.bend = 0;
            c.stagger = @min(time(c.stagger), 0.03);
            c.flight_time = @min(time(c.flight_time), 0.2);
            c.start_scale = 1;
            c.count_time = 0;
            c.ring_strength = 0;
        }
        return c;
    }

    fn skipped(f: Flight) bool {
        return f.config.reduced_motion and f.config.reduced == .skip;
    }

    fn arriveAt(c: Config, i: usize) f32 {
        return time(c.delay) + time(c.hop_time) + time(c.hold) + time(c.flight_time) + time(c.stagger) * @as(f32, @floatFromInt(i));
    }

    /// When icon `i` starts to hop.
    pub fn leavesAt(f: Flight, i: usize) f32 {
        const c = f.eff();
        return time(c.delay) + time(c.stagger) * @as(f32, @floatFromInt(i));
    }

    /// When icon `i` reaches the counter.
    pub fn arrivesAt(f: Flight, i: usize) f32 {
        return arriveAt(f.eff(), i);
    }

    /// When the last icon has arrived: 0 when nothing flies or the motion is skipped.
    pub fn duration(f: Flight) f32 {
        return if (f.count == 0 or f.skipped()) 0 else f.arrivesAt(f.count - 1);
    }

    /// When everything has settled: the last arrival, the counter's count and the ring. After this age the
    /// counter shows its final value and the ring is exactly 1.
    pub fn settledAt(f: Flight) f32 {
        if (f.count == 0 or f.skipped()) return 0;
        const c = f.eff();
        return f.duration() + time(c.count_time) + if (time(c.ring_strength) > 0) 5 * time(c.ring_decay) else 0;
    }

    /// How many icons have arrived at `age`.
    pub fn arrivals(f: Flight, age: f32) u16 {
        if (f.skipped()) return f.count;
        if (f.count == 0 or !(age >= 0)) return 0;
        const c = f.eff();
        const first = arriveAt(c, 0);
        if (age < first) return 0;
        const n: u32 = f.count;
        const gap = time(c.stagger);
        if (gap <= 0) return f.count;
        var k: u32 = @intFromFloat(@min(@floor((age - first) / gap) + 1, @as(f32, @floatFromInt(n))));
        // The division can be off by one at the edges: settle on the exact count for `arriveAt`.
        while (k > 0 and arriveAt(c, k - 1) > age) k -= 1;
        while (k < n and arriveAt(c, k) <= age) k += 1;
        return @intCast(k);
    }

    fn bendOf(c: Config, i: usize) f32 {
        const x = @as(f32, @floatFromInt(i + 1)) * 0.618034;
        const spread = if (std.math.isFinite(c.bend_spread)) c.bend_spread else 0;
        return c.bend * (1 + spread * (2 * (x - @floor(x)) - 1));
    }

    /// Icon `i` at `age` seconds after the flight started, leaving from `from` (its resting centre). Each icon may
    /// have its own `from`. An index past `count` is `landed`.
    pub fn icon(f: Flight, i: usize, age: f32, from: [2]f32) Icon {
        const c = f.eff();
        const gone: Icon = .{ .phase = .landed, .pos = f.to, .scale = c.end_scale, .visible = false };
        if (i >= f.count or f.skipped()) return gone;
        const a = age - f.leavesAt(i);
        if (!(a >= 0)) return .{ .phase = .waiting, .pos = from, .scale = c.start_scale, .visible = false };
        // The same test `arrivals` uses, so the icon is gone on the frame the counter steps.
        if (age >= arriveAt(c, i)) return gone;
        const hop_time = time(c.hop_time);
        if (a < hop_time) {
            const u = a / hop_time;
            const lift = c.hop_height * pose.bump(u);
            return .{
                .phase = .hop,
                .pos = .{ from[0] + c.hop_up[0] * lift, from[1] + c.hop_up[1] * lift },
                .scale = c.start_scale + (1 - c.start_scale) * pose.eased(.out_back, u),
                .visible = true,
            };
        }
        const b = a - hop_time - time(c.hold);
        if (b < 0) return .{ .phase = .hop, .pos = from, .scale = 1, .visible = true };
        const flight = time(c.flight_time);
        const p = pose.eased(c.flight_ease, @min(b / flight, 1));
        return .{
            .phase = .flight,
            .pos = arc.point(c.arc, from, f.to, bendOf(c, i), p),
            .scale = 1 + (c.end_scale - 1) * p,
            .visible = true,
        };
    }

    /// The share of the total the counter holds after `k` arrivals: whole numbers that add up to exactly the total.
    fn share(from: i64, to: i64, n: u16, k: u32) i64 {
        const delta = @as(i128, to) - from;
        return @intCast(from + @divTrunc(delta * k, n));
    }

    /// How many recent arrivals can be counting at once. Older ones are shown as finished.
    const counting = 32;

    /// How many recent arrivals can still ring at once. Older kicks are below 1 percent.
    const ringing = 16;

    /// The number to show for the counter at `age`, going from `from_value` to `to_value`. Each arrival adds an equal
    /// share (whole numbers that sum to the total, no float rounding), counted up over `count_time`, and it is exactly
    /// `to_value` once `age >= settledAt()`. It never goes backward when `to_value >= from_value`, unless `count_ease` is
    /// an elastic or bounce ease (those swing). With nothing flying, or a skipped motion, it is `to_value`. A negative or
    /// NaN age gives `from_value`.
    pub fn counter(f: Flight, age: f32, from_value: i64, to_value: i64) i64 {
        if (f.count == 0 or f.skipped()) return to_value;
        if (age >= f.settledAt()) return to_value;
        const c = f.eff();
        const k: u32 = f.arrivals(age);
        if (k == 0) return from_value;
        const window = time(c.count_time);
        if (window <= 0) return share(from_value, to_value, f.count, k);
        // An arrival has finished counting when its `t` reaches 1: the same test `fraction` makes, so the sum cannot
        // fall short of a share by a rounding step.
        var done: u32 = @min(f.arrivals(age - window), k);
        while (done < k and (age - arriveAt(c, done)) / window >= 1) done += 1;
        while (done > 0 and (age - arriveAt(c, done - 1)) / window < 1) done -= 1;
        if (k - done > counting) done = k - counting;
        var value: i128 = share(from_value, to_value, f.count, done);
        for (done..k) |i| {
            const step = @as(i128, share(from_value, to_value, f.count, @intCast(i + 1))) - share(from_value, to_value, f.count, @intCast(i));
            value += count_up.fraction(step, (age - arriveAt(c, i)) / window, c.count_ease);
        }
        return @intCast(value);
    }

    /// The scale of the target at `age`: 1 at rest, kicked by each arrival and ringing back. The kicks of the latest
    /// arrivals add up, so the scale never jumps when the next icon lands, and the sum is held to 1.5 kicks. Exactly 1
    /// before the first arrival, once settled, and under `reduced_motion`.
    pub fn ring(f: Flight, age: f32) f32 {
        const c = f.eff();
        const strength = time(c.ring_strength);
        if (strength == 0 or f.skipped()) return 1;
        const k = f.arrivals(age);
        if (k == 0 or age >= f.settledAt()) return 1;
        const reach = 5 * time(c.ring_decay);
        var sum: f32 = 0;
        var i: usize = k;
        while (i > 0 and k - i < ringing) {
            i -= 1;
            const since = age - arriveAt(c, i);
            if (since > reach) break;
            sum += pose.wobble(since, c.ring_hz, c.ring_decay);
        }
        return 1 + strength * std.math.clamp(sum, -1.5, 1.5);
    }
};

const testing = std.testing;

fn bits(x: f32) u32 {
    return @bitCast(x);
}

const cfg: Config = .{};

test "icons leave one after another and arrive in order" {
    const f: Flight = .{ .count = 4, .to = .{ 300, 20 } };
    const from: [2]f32 = .{ 100, 400 };
    try testing.expectEqual(Phase.waiting, f.icon(1, 0.0, from).phase);
    try testing.expect(!f.icon(1, 0.0, from).visible);
    try testing.expectEqual(Phase.hop, f.icon(0, 0.05, from).phase);
    try testing.expectEqual(Phase.waiting, f.icon(1, 0.05, from).phase);
    try testing.expectEqual(Phase.hop, f.icon(1, 0.08, from).phase);
    var i: usize = 1;
    while (i < 4) : (i += 1) try testing.expect(f.arrivesAt(i) > f.arrivesAt(i - 1));
    try testing.expectApproxEqAbs(cfg.hop_time + cfg.flight_time, f.arrivesAt(0), 1e-6);
    try testing.expectEqual(Phase.landed, f.icon(0, f.arrivesAt(0), from).phase);
    try testing.expectEqual(Phase.flight, f.icon(0, f.arrivesAt(0) - 0.01, from).phase);
    try testing.expectEqual(f.to, f.icon(3, f.duration(), from).pos);
    try testing.expectEqual(Phase.landed, f.icon(9, 0.1, from).phase);
}

test "an icon hops up and comes back, opaque and popping in from a smaller scale" {
    const f: Flight = .{ .count = 1, .to = .{ 300, 20 } };
    const from: [2]f32 = .{ 100, 400 };
    const start = f.icon(0, 0, from);
    try testing.expectEqual(from, start.pos);
    try testing.expectApproxEqAbs(cfg.start_scale, start.scale, 1e-6);
    try testing.expect(start.visible);
    const top = f.icon(0, cfg.hop_time / 2, from);
    try testing.expectApproxEqAbs(@as(f32, 400 - cfg.hop_height), top.pos[1], 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 100), top.pos[0], 1e-3);
    // The flight starts where the hop ended.
    const fly = f.icon(0, cfg.hop_time, from);
    try testing.expectEqual(Phase.flight, fly.phase);
    try testing.expectApproxEqAbs(@as(f32, 400), fly.pos[1], 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 1), fly.scale, 1e-6);
}

test "the flight bends off the straight line and ends on the target" {
    var f: Flight = .{ .count = 1, .to = .{ 300, 400 }, .config = .{ .bend_spread = 0, .flight_ease = .linear } };
    const from: [2]f32 = .{ 100, 400 };
    const mid = f.icon(0, cfg.hop_time + cfg.flight_time / 2, from);
    try testing.expectApproxEqAbs(@as(f32, 200), mid.pos[0], 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 400 - 0.25 * 200 / 2), mid.pos[1], 1e-3);
    f.config.bend = 0;
    try testing.expectApproxEqAbs(@as(f32, 400), f.icon(0, cfg.hop_time + cfg.flight_time / 2, from).pos[1], 1e-3);
    // The last frame of the flight is close to the target.
    const near = f.icon(0, cfg.hop_time + cfg.flight_time - 1e-3, from);
    try testing.expect(@abs(near.pos[0] - 300) < 2);
}

test "arrivals count exactly, however the age is sliced" {
    const f: Flight = .{ .count = 7, .to = .{ 0, 0 }, .config = .{ .delay = 0.1 } };
    try testing.expectEqual(@as(u16, 0), f.arrivals(-1));
    try testing.expectEqual(@as(u16, 0), f.arrivals(std.math.nan(f32)));
    try testing.expectEqual(@as(u16, 0), f.arrivals(f.arrivesAt(0) - 1e-4));
    var i: usize = 0;
    while (i < 7) : (i += 1) {
        try testing.expectEqual(@as(u16, @intCast(i + 1)), f.arrivals(f.arrivesAt(i)));
        if (i + 1 < 7) try testing.expectEqual(@as(u16, @intCast(i + 1)), f.arrivals(f.arrivesAt(i + 1) - 1e-4));
    }
    try testing.expectEqual(@as(u16, 7), f.arrivals(1e9));
    // Frame by frame at 60 and 144 Hz the count only goes up and reaches 7.
    inline for (.{ 60.0, 144.0 }) |hz| {
        var last: u16 = 0;
        var n: u32 = 0;
        while (n < 3 * hz) : (n += 1) {
            const k = f.arrivals(@as(f32, @floatFromInt(n)) / hz);
            try testing.expect(k >= last);
            last = k;
        }
        try testing.expectEqual(@as(u16, 7), last);
    }
}

test "the counter adds exact shares and ends on the final value" {
    const f: Flight = .{ .count = 7, .to = .{ 0, 0 } };
    const from: i64 = 16_777_216 * 3;
    const to: i64 = from + 1_000_003;
    try testing.expectEqual(from, f.counter(0, from, to));
    var last = from;
    var n: u32 = 0;
    while (n < 400) : (n += 1) {
        const v = f.counter(@as(f32, @floatFromInt(n)) / 120, from, to);
        try testing.expect(v >= last and v <= to);
        last = v;
    }
    try testing.expectEqual(to, last);
    try testing.expectEqual(to, f.counter(f.settledAt(), from, to));
    try testing.expectEqual(to, f.counter(1e6, from, to));
    // Just after the last arrival it is still counting: not yet on the final value, and between the last two shares.
    const mid = f.counter(f.duration() + 0.02, from, to);
    try testing.expect(mid > Flight.share(from, to, 7, 6) and mid < to);
    // With no count time it steps: right after the third arrival it holds exactly the third share.
    const stepped: Flight = .{ .count = 7, .to = .{ 0, 0 }, .config = .{ .count_time = 0 } };
    try testing.expectEqual(Flight.share(from, to, 7, 3), stepped.counter(stepped.arrivesAt(2) + 1e-4, from, to));
}

test "shares add up for counting down too" {
    const f: Flight = .{ .count = 3, .to = .{ 0, 0 }, .config = .{ .count_time = 0 } };
    try testing.expectEqual(@as(i64, 100), f.counter(0, 100, 0));
    try testing.expectEqual(@as(i64, 67), f.counter(f.arrivesAt(0), 100, 0));
    try testing.expectEqual(@as(i64, 0), f.counter(f.arrivesAt(2), 100, 0));
}

test "the target rings after an arrival and rests after the end" {
    const f: Flight = .{ .count = 3, .to = .{ 0, 0 } };
    try testing.expectEqual(@as(f32, 1), f.ring(0));
    try testing.expectEqual(@as(f32, 1), f.ring(f.arrivesAt(0) - 1e-3));
    var moved = false;
    var t = f.arrivesAt(0);
    while (t < f.settledAt()) : (t += 1.0 / 120.0) {
        if (f.ring(t) != 1) moved = true;
    }
    try testing.expect(moved);
    try testing.expectEqual(@as(f32, 1), f.ring(f.settledAt()));
    try testing.expectEqual(@as(f32, 1), f.ring(1e6));
}

test "reduced motion skips the icons and jumps the counter" {
    const f: Flight = .{ .count = 5, .to = .{ 10, 10 }, .config = .{ .reduced_motion = true } };
    try testing.expectEqual(@as(f32, 0), f.duration());
    try testing.expectEqual(@as(f32, 0), f.settledAt());
    try testing.expectEqual(@as(u16, 5), f.arrivals(0));
    try testing.expectEqual(@as(i64, 900), f.counter(0, 100, 900));
    try testing.expectEqual(@as(f32, 1), f.ring(0.2));
    for (0..5) |i| try testing.expect(!f.icon(i, 0.1, .{ 0, 0 }).visible);
}

test "reduced motion straight flies a line with no hop, no ring and a fast count" {
    var f: Flight = .{ .count = 5, .to = .{ 300, 0 }, .config = .{ .reduced_motion = true, .reduced = .straight, .flight_ease = .linear } };
    const from: [2]f32 = .{ 100, 0 };
    // No hop: the first icon is already flying at its first frame, and on the line.
    const first = f.icon(0, 0.1, from);
    try testing.expectEqual(Phase.flight, first.phase);
    try testing.expectApproxEqAbs(@as(f32, 0), first.pos[1], 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 200), f.icon(0, 0.1, from).pos[0], 1e-3);
    try testing.expect(f.duration() <= 0.2 + 4 * 0.03 + 1e-5);
    try testing.expectEqual(@as(f32, 1), f.ring(f.duration()));
    try testing.expectEqual(@as(i64, 100), f.counter(f.arrivesAt(4), 0, 100));
    try testing.expectEqual(@as(i64, 20), f.counter(f.arrivesAt(0), 0, 100));
    f.config.reduced_motion = false;
    try testing.expect(f.duration() > 0.5);
}

test "bad inputs do not poison the result" {
    const f: Flight = .{ .count = 2, .to = .{ 5, 5 }, .config = .{ .stagger = std.math.nan(f32), .hop_time = -1, .flight_time = std.math.inf(f32), .bend_spread = std.math.nan(f32) } };
    const s = f.icon(0, 0.5, .{ 0, 0 });
    try testing.expect(std.math.isFinite(s.pos[0]) and std.math.isFinite(s.pos[1]) and std.math.isFinite(s.scale));
    try testing.expectEqual(@as(u16, 2), f.arrivals(0));
    try testing.expectEqual(@as(i64, 10), f.counter(1, 0, 10));
    const none: Flight = .{ .count = 0, .to = .{ 0, 0 } };
    try testing.expectEqual(@as(i64, 7), none.counter(1, 3, 7));
    try testing.expectEqual(@as(f32, 0), none.duration());
}

test "the same age gives the same bits" {
    const f: Flight = .{ .count = 5, .to = .{ 321.5, 17.25 } };
    const from: [2]f32 = .{ 80, 600 };
    const a = f.icon(3, 0.61, from);
    const b = f.icon(3, 0.61, from);
    try testing.expectEqual(bits(a.pos[0]), bits(b.pos[0]));
    try testing.expectEqual(bits(a.pos[1]), bits(b.pos[1]));
    try testing.expectEqual(bits(f.ring(0.7)), bits(f.ring(0.7)));
}

test "the counter is exactly the total at settledAt, even where f32 rounds the window" {
    const f: Flight = .{ .count = 5, .to = .{ 0, 0 }, .config = .{ .count_time = 0.18, .ring_strength = 0, .count_ease = .linear } };
    try testing.expectEqual(@as(i64, 10_000_000), f.counter(f.settledAt(), 0, 10_000_000));
    // Every age from just before the end of the last count: never short, and never past the total.
    var age = f.settledAt() - 0.01;
    var n: u32 = 0;
    while (n < 2000) : (n += 1) {
        const v = f.counter(age, 0, 10_000_000);
        try testing.expect(v <= 10_000_000);
        if (age >= f.duration() + 0.18 + 1e-3) try testing.expectEqual(@as(i64, 10_000_000), v);
        age = std.math.nextAfter(f32, age, 1e9);
        age += 1e-5;
    }
    // Other counts and windows end on the total at their settle age.
    inline for (.{ 3, 7, 11, 33 }) |count| inline for (.{ 0.05, 0.18, 0.33 }) |window| {
        const g: Flight = .{ .count = count, .to = .{ 0, 0 }, .config = .{ .count_time = window, .ring_strength = 0, .count_ease = .linear } };
        try testing.expectEqual(@as(i64, 123_456_789), g.counter(g.settledAt(), 0, 123_456_789));
    };
}

test "more icons than can count at once, and icons that all land together" {
    inline for (.{ .{ 40, 0.01 }, .{ 100, 0.0 }, .{ 300, 0.002 } }) |case| {
        const f: Flight = .{ .count = case[0], .to = .{ 0, 0 }, .config = .{ .stagger = case[1] } };
        var last: i64 = 5;
        var n: u32 = 0;
        while (n < 600) : (n += 1) {
            const v = f.counter(@as(f32, @floatFromInt(n)) / 300, 5, 1_000_005);
            try testing.expect(v >= last and v <= 1_000_005);
            last = v;
        }
        try testing.expectEqual(@as(i64, 1_000_005), last);
        try testing.expectEqual(@as(i64, 1_000_005), f.counter(f.settledAt(), 5, 1_000_005));
    }
}

test "the extremes of i64 go through the counter" {
    const lo = std.math.minInt(i64);
    const hi = std.math.maxInt(i64);
    inline for (.{ 1, 2, 3 }) |count| {
        const f: Flight = .{ .count = count, .to = .{ 0, 0 } };
        try testing.expectEqual(@as(i64, lo), f.counter(0, lo, hi));
        try testing.expectEqual(@as(i64, hi), f.counter(f.settledAt(), lo, hi));
        var last: i64 = lo;
        var t: f32 = 0;
        while (t < f.settledAt()) : (t += 0.01) {
            const v = f.counter(t, lo, hi);
            try testing.expect(v >= last);
            last = v;
        }
        try testing.expectEqual(@as(i64, lo), f.counter(1e9 - 1e9 - 1, lo, hi));
    }
}

test "a total smaller than the number of icons still adds up" {
    const f: Flight = .{ .count = 5, .to = .{ 0, 0 } };
    var last: i64 = 10;
    var t: f32 = 0;
    while (t < 2) : (t += 0.005) {
        const v = f.counter(t, 10, 13);
        try testing.expect(v >= last and v <= 13);
        last = v;
    }
    try testing.expectEqual(@as(i64, 13), last);
    try testing.expectEqual(@as(i64, 10), f.counter(f.arrivesAt(0) + 0.001, 10, 10));
}

test "counting down with a count time moves only down and ends on the final value" {
    const f: Flight = .{ .count = 6, .to = .{ 0, 0 }, .config = .{ .ring_strength = 0 } };
    var last: i64 = 1000;
    var t: f32 = 0;
    while (t < 2) : (t += 0.004) {
        const v = f.counter(t, 1000, 100);
        try testing.expect(v <= last and v >= 100);
        last = v;
    }
    try testing.expectEqual(@as(i64, 100), last);
    try testing.expectEqual(@as(i64, 100), f.counter(f.settledAt(), 1000, 100));
}

test "a negative or NaN age is the start for the counter, the icons and the ring" {
    const f: Flight = .{ .count = 4, .to = .{ 90, 9 } };
    const from: [2]f32 = .{ 10, 50 };
    inline for (.{ -1.0, -1e-9, -1e30, std.math.nan(f32) }) |age| {
        try testing.expectEqual(@as(i64, 7), f.counter(age, 7, 700));
        try testing.expectEqual(@as(f32, 1), f.ring(age));
        for (0..4) |i| {
            const s = f.icon(i, age, from);
            try testing.expectEqual(Phase.waiting, s.phase);
            try testing.expect(!s.visible);
            try testing.expectEqual(from, s.pos);
        }
    }
}

test "the ring follows the arrivals without snapping, and stays bounded" {
    const f: Flight = .{ .count = 12, .to = .{ 0, 0 } };
    var last = f.ring(0);
    var peak: f32 = 0;
    var t: f32 = 0;
    while (t < f.settledAt() + 0.1) : (t += 1.0 / 2000.0) {
        const r = f.ring(t);
        try testing.expect(@abs(r - last) < 0.01);
        peak = @max(peak, @abs(r - 1));
        last = r;
    }
    try testing.expect(peak > 0.05 and peak <= 0.3 * 1.5 + 1e-5);
    try testing.expectEqual(@as(f32, 1), last);
}
