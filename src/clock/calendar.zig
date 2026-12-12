//! The calendar clock: feed it the host's `Sample`s and read a trusted "now", the local day, and what the last sample
//! showed about the device clock. All integer math; the value is plain data, so a game keeps it in its World and it saves
//! and replays with it.

const std = @import("std");
const date = @import("date.zig");

/// One reading of the device's clocks, taken by the host. The core never reads a clock itself, so the same samples give
/// the same results in a replay.
pub const Sample = struct {
    /// The wall clock in unix seconds (UTC). The player can change it.
    unix_s: i64,
    /// Seconds since the device booted, counting time asleep (Android `elapsedRealtime`, Linux `CLOCK_BOOTTIME`). The
    /// player cannot change it. Null when the platform has none.
    boot_s: ?i64 = null,
    /// A number that is different after every reboot, so the `boot_s` of two boots are never compared. 0 when the
    /// platform has none; `boot_s` is then not used.
    boot_id: u64 = 0,
    /// Seconds east of UTC of the device's time zone now.
    utc_offset_s: i32 = 0,
    /// Unix seconds from a time server, or from the OS's network time, when the host or the game knows one now. It is
    /// believed over the device clock.
    server_s: ?i64 = null,
};

/// Settings for `Calendar.observe`.
pub const Options = struct {
    /// How far the wall clock may differ from the monotonic clock before it counts as set: network time corrections and
    /// rounding stay below it.
    tolerance_s: i64 = 120,
};

/// What a sample showed about the device clock.
pub const Verdict = enum(u8) {
    /// The first sample this calendar saw.
    first,
    /// The wall clock agrees with the boot clock, or is at or past the trusted time across a reboot (nothing can be checked then).
    ok,
    /// The wall clock is behind where it must be: behind the boot clock within one boot, or behind the highest wall clock seen
    /// otherwise. Without a boot clock it stays `set_back`, with no time paid, until the wall clock catches up.
    set_back,
    /// The wall clock is ahead of the boot clock (same boot only). Trusted time advanced by the boot clock instead.
    set_forward,
};

/// What `Calendar.observe` learned from one sample.
pub const Observation = struct {
    /// Whether the device clock looked right, set back or set forward.
    verdict: Verdict,
    /// Trusted seconds since the previous sample: what an offline reward counts. Never negative; 0 for the first.
    elapsed_s: i64,
    /// For `set_back` and `set_forward`: how far the wall clock is off, in seconds, negative when it is behind. 0 otherwise.
    skew_s: i64,
    /// The trusted local day moved forward.
    new_day: bool,
};

/// The calendar. Plain data with a default for every field: it can sit in a World and be saved as it is.
pub const Calendar = struct {
    /// True once the calendar has taken a sample. The readings mean nothing before that.
    seen: bool = false,
    /// Trusted unix seconds at the last sample. It only moves forward, except to meet a server time. It is not the wall time: it
    /// is the first sample's time plus every second paid since, so it can lag or lead the wall clock until a server sample sets
    /// it (that sample then pays the gap once, if it is ahead).
    now: i64 = 0,
    /// The highest trusted local day number so far: `day` reads it, so a day is never counted twice. A server sample sets it to
    /// the server's day.
    day_high: i64 = 0,
    /// The wall clock at the last sample, unix seconds.
    wall: i64 = 0,
    /// The highest wall clock any sample showed. Server time never changes it. Without a boot clock to check against, only the
    /// wall clock rising above it pays.
    wall_high: i64 = 0,
    /// The device's time zone at the last sample, in seconds east of UTC.
    utc_offset_s: i32 = 0,
    /// The boot clock at the last sample (`Sample.boot_s`), 0 when there was none.
    boot_s: i64 = 0,
    /// The boot the last sample came from (`Sample.boot_id`).
    boot_id: u64 = 0,

    /// The trusted local day number (days since 1970-01-01). Use it for daily resets: `cal.day() > stored_day` means a new day.
    /// It does not go back when the player sets the clock back or changes time zone westward, and it does not jump when the
    /// wall clock is set forward within a boot. Only a server sample sets it, to the server's day, so a day that a wrong wall
    /// clock pushed ahead comes back: test `>`, not `!=`, so a stored day that is ahead waits. Read it only after `seen`.
    pub fn day(c: *const Calendar) i64 {
        return c.day_high;
    }

    /// The day the device's own clock shows. A forgiving game resets a stored day that is ahead of this one; a strict game
    /// uses `day`.
    pub fn wallDay(c: *const Calendar) i64 {
        return date.dayOf(c.wall, c.utc_offset_s);
    }

    /// Seconds until the trusted day after `day()` begins, at least 1 (up to 86400, more after a time zone change westward).
    pub fn secondsUntilNextDay(c: *const Calendar) i64 {
        return @max((c.day_high +| 1) *| date.seconds_per_day -| (c.now +| c.utc_offset_s), 1);
    }

    /// Takes the host's latest sample, moves the trusted time and day forward by what it can trust, and says what it saw.
    /// Call it with every `Event.clock`, in the order they arrive.
    pub fn observe(c: *Calendar, s: Sample, o: Options) Observation {
        const was_seen = c.seen;
        var obs: Observation = .{ .verdict = .first, .elapsed_s = 0, .skew_s = 0, .new_day = false };
        if (!was_seen) {
            c.now = s.unix_s;
        } else {
            obs = c.compare(s, o);
            c.now +|= obs.elapsed_s;
        }
        if (s.server_s) |server| {
            if (was_seen) obs.elapsed_s +|= @max(server -| c.now, 0);
            c.now = server;
        }
        c.seen = true;
        c.wall_high = if (was_seen) @max(c.wall_high, s.unix_s) else s.unix_s;
        c.wall = s.unix_s;
        c.utc_offset_s = s.utc_offset_s;
        c.boot_s = s.boot_s orelse 0;
        c.boot_id = if (s.boot_s == null) 0 else s.boot_id;
        const today = date.dayOf(c.now, c.utc_offset_s);
        obs.new_day = was_seen and today > c.day_high;
        c.day_high = if (was_seen and s.server_s == null) @max(c.day_high, today) else today;
        return obs;
    }

    fn compare(c: *const Calendar, s: Sample, o: Options) Observation {
        const boot = s.boot_s orelse return c.unchecked(s, o);
        if (s.boot_id == 0 or s.boot_id != c.boot_id or boot < c.boot_s) return c.unchecked(s, o);
        const real = boot -| c.boot_s;
        const skew = (s.unix_s -| c.wall) -| real;
        if (@abs(skew) <= o.tolerance_s) return .{ .verdict = .ok, .elapsed_s = real, .skew_s = 0, .new_day = false };
        return .{ .verdict = if (skew < 0) .set_back else .set_forward, .elapsed_s = real, .skew_s = skew, .new_day = false };
    }

    /// No boot clock to compare with (a reboot, or a platform without one). Only the wall clock rising above the highest value it
    /// ever showed pays, so setting it forward, back and forward again pays once, with or without server samples in between.
    /// A jump forward the first time cannot be told from time passing. A wall clock more than the tolerance below that value is
    /// `set_back`, and pays nothing until it catches up. A device clock that is slow but steady is not behind its own past.
    fn unchecked(c: *const Calendar, s: Sample, o: Options) Observation {
        const rise = s.unix_s -| c.wall_high;
        if (rise < -o.tolerance_s) return .{ .verdict = .set_back, .elapsed_s = 0, .skew_s = rise, .new_day = false };
        return .{ .verdict = .ok, .elapsed_s = @max(rise, 0), .skew_s = 0, .new_day = false };
    }
};

const t0: i64 = 1_735_689_600; // 2025-01-01 00:00:00 UTC

fn sample(unix_s: i64, boot_s: i64) Sample {
    return .{ .unix_s = unix_s, .boot_s = boot_s, .boot_id = 7 };
}

test "the first sample sets the time and nothing else" {
    var c: Calendar = .{};
    const o = c.observe(sample(t0 + 100, 50), .{});
    try std.testing.expectEqual(Verdict.first, o.verdict);
    try std.testing.expectEqual(@as(i64, 0), o.elapsed_s);
    try std.testing.expect(!o.new_day);
    try std.testing.expectEqual(t0 + 100, c.now);
    try std.testing.expectEqual(@as(i64, 20_089), c.day());
}

test "steady time is ok and a small correction pays boot time, not the correction" {
    var c: Calendar = .{};
    _ = c.observe(sample(t0, 1000), .{});
    var o = c.observe(sample(t0 + 60, 1060), .{});
    try std.testing.expectEqual(Verdict.ok, o.verdict);
    try std.testing.expectEqual(@as(i64, 60), o.elapsed_s);
    // The network corrects the wall clock by 30 s: inside the tolerance, and only the 60 real seconds are paid.
    o = c.observe(sample(t0 + 60 + 60 + 30, 1120), .{});
    try std.testing.expectEqual(Verdict.ok, o.verdict);
    try std.testing.expectEqual(@as(i64, 60), o.elapsed_s);
    try std.testing.expectEqual(t0 + 120, c.now);
    // Moving the clock back and forth by just under the tolerance gains nothing.
    var before = c.now;
    for (0..4) |i| {
        const k: i64 = @intCast(i);
        _ = c.observe(sample(t0 + 150 - 100 + 20 * k, 1120 + 10 * (k + 1)), .{});
    }
    try std.testing.expect(c.now - before <= 40);
    before = c.now;
}

test "a clock set back inside a boot holds the trusted time and counts the monotonic seconds" {
    var c: Calendar = .{};
    _ = c.observe(sample(t0, 1000), .{});
    // One hour of real time passes, but the wall clock shows three days earlier.
    const o = c.observe(sample(t0 - 3 * 86_400 + 3600, 4600), .{});
    try std.testing.expectEqual(Verdict.set_back, o.verdict);
    try std.testing.expectEqual(@as(i64, 3600), o.elapsed_s);
    try std.testing.expectEqual(@as(i64, -3 * 86_400), o.skew_s);
    try std.testing.expectEqual(t0 + 3600, c.now);
    try std.testing.expect(c.wallDay() < c.day());
    try std.testing.expectEqual(@as(i64, 20_089), c.day()); // t0 + 1 h is still the first day
    // The next samples are consistent again, so the offset stays.
    const next = c.observe(sample(t0 - 3 * 86_400 + 3660, 4660), .{});
    try std.testing.expectEqual(Verdict.ok, next.verdict);
    try std.testing.expectEqual(t0 + 3660, c.now);
}

test "a clock set forward inside a boot does not pay out the jump" {
    var c: Calendar = .{};
    _ = c.observe(sample(t0, 1000), .{});
    const o = c.observe(sample(t0 + 5 * 86_400, 1100), .{});
    try std.testing.expectEqual(Verdict.set_forward, o.verdict);
    try std.testing.expectEqual(@as(i64, 100), o.elapsed_s);
    try std.testing.expectEqual(@as(i64, 5 * 86_400 - 100), o.skew_s);
    try std.testing.expectEqual(t0 + 100, c.now);
    // Setting it back to the real time is a set-back by the same amount, and the trusted time keeps going.
    const back = c.observe(sample(t0 + 200, 1200), .{});
    try std.testing.expectEqual(Verdict.set_back, back.verdict);
    try std.testing.expectEqual(t0 + 200, c.now);
}

test "a reboot cannot be checked: forward is believed, back is held" {
    var c: Calendar = .{};
    _ = c.observe(sample(t0, 100_000), .{});
    // A new boot id and a larger boot clock than before: the boot clocks are not compared.
    var o = c.observe(.{ .unix_s = t0 + 36_000, .boot_s = 200_000, .boot_id = 8 }, .{});
    try std.testing.expectEqual(Verdict.ok, o.verdict);
    try std.testing.expectEqual(@as(i64, 36_000), o.elapsed_s);
    o = c.observe(.{ .unix_s = t0 - 86_400, .boot_s = 10, .boot_id = 9 }, .{});
    try std.testing.expectEqual(Verdict.set_back, o.verdict);
    try std.testing.expectEqual(@as(i64, 0), o.elapsed_s);
    try std.testing.expectEqual(t0 + 36_000, c.now);
}

test "without a boot clock the trusted time is a high-water mark" {
    var c: Calendar = .{};
    _ = c.observe(.{ .unix_s = t0 }, .{});
    var o = c.observe(.{ .unix_s = t0 + 5 * 86_400 }, .{});
    try std.testing.expectEqual(Verdict.ok, o.verdict);
    try std.testing.expectEqual(@as(i64, 5 * 86_400), o.elapsed_s);
    o = c.observe(.{ .unix_s = t0 }, .{});
    try std.testing.expectEqual(Verdict.set_back, o.verdict);
    try std.testing.expectEqual(@as(i64, 0), o.elapsed_s);
    try std.testing.expectEqual(t0 + 5 * 86_400, c.now);
    // Forward again by the same amount: it was paid already.
    o = c.observe(.{ .unix_s = t0 + 5 * 86_400 }, .{});
    try std.testing.expectEqual(@as(i64, 0), o.elapsed_s);
    // Real time then passes normally.
    o = c.observe(.{ .unix_s = t0 + 5 * 86_400 + 90 }, .{});
    try std.testing.expectEqual(@as(i64, 90), o.elapsed_s);
    // While the wall clock is still behind, nothing is paid, however it creeps.
    _ = c.observe(.{ .unix_s = t0 }, .{});
    o = c.observe(.{ .unix_s = t0 + 3600 }, .{});
    try std.testing.expectEqual(Verdict.set_back, o.verdict);
    try std.testing.expectEqual(@as(i64, 0), o.elapsed_s);
}

test "a set-forward inside a boot, then a reboot, pays only the real time" {
    var c: Calendar = .{};
    _ = c.observe(sample(t0, 1000), .{});
    _ = c.observe(sample(t0 + 5 * 86_400, 1100), .{});
    const o = c.observe(.{ .unix_s = t0 + 5 * 86_400 + 600, .boot_s = 50, .boot_id = 9 }, .{});
    try std.testing.expectEqual(Verdict.ok, o.verdict);
    try std.testing.expectEqual(@as(i64, 600), o.elapsed_s);
    try std.testing.expectEqual(t0 + 700, c.now);
}

test "new day follows the trusted local day and the zone" {
    var c: Calendar = .{};
    _ = c.observe(.{ .unix_s = t0 + 23 * 3600 }, .{});
    try std.testing.expectEqual(@as(i64, 3600), c.secondsUntilNextDay());
    var o = c.observe(.{ .unix_s = t0 + 23 * 3600 + 1800 }, .{});
    try std.testing.expect(!o.new_day);
    o = c.observe(.{ .unix_s = t0 + 24 * 3600 + 60 }, .{});
    try std.testing.expect(o.new_day);
    // Travelling west puts the same instant on the earlier day: the day does not count as new.
    o = c.observe(.{ .unix_s = t0 + 24 * 3600 + 120, .utc_offset_s = -8 * 3600 }, .{});
    try std.testing.expect(!o.new_day);
    try std.testing.expectEqual(@as(i64, 20_090), c.day());
    try std.testing.expect(c.secondsUntilNextDay() > 86_400);
    // Back east, the same trusted day is not new either.
    o = c.observe(.{ .unix_s = t0 + 24 * 3600 + 180 }, .{});
    try std.testing.expect(!o.new_day);
}

test "the day does not go back with the wall clock or the zone, but meets a server time" {
    var c: Calendar = .{};
    _ = c.observe(.{ .unix_s = t0 + 2 * 86_400 + 3600 }, .{});
    try std.testing.expectEqual(@as(i64, 20_091), c.day());
    // The wall clock is set back: the day holds.
    var o = c.observe(.{ .unix_s = t0 }, .{});
    try std.testing.expectEqual(@as(i64, 20_091), c.day());
    try std.testing.expect(!o.new_day);
    // A server sample says it is still the first day: the day follows it, and a stored day that was ahead waits.
    o = c.observe(.{ .unix_s = t0 + 60, .server_s = t0 + 60 }, .{});
    try std.testing.expectEqual(t0 + 60, c.now);
    try std.testing.expectEqual(@as(i64, 20_089), c.day());
    try std.testing.expect(!o.new_day);
    try std.testing.expect(c.secondsUntilNextDay() >= 1);
    // The day after is new again.
    o = c.observe(.{ .unix_s = t0 + 86_400 + 60, .server_s = t0 + 86_400 + 60 }, .{});
    try std.testing.expect(o.new_day);
    try std.testing.expectEqual(@as(i64, 20_090), c.day());
}

test "a wrong wall clock cannot be farmed by going online in between" {
    const x: i64 = 86_400;
    var c: Calendar = .{};
    _ = c.observe(.{ .unix_s = t0 }, .{});
    // Offline, the clock jumps forward: the first jump cannot be told from time passing.
    var o = c.observe(.{ .unix_s = t0 + x + 1 }, .{});
    try std.testing.expectEqual(x + 1, o.elapsed_s);
    // Online for a moment: the server knows the real time.
    o = c.observe(.{ .unix_s = t0 + x + 2, .server_s = t0 + 2 }, .{});
    try std.testing.expectEqual(t0 + 2, c.now);
    // Offline again, the clock is set back and then forward by the same jump: nothing is paid twice.
    o = c.observe(.{ .unix_s = t0 + 3 }, .{});
    try std.testing.expectEqual(Verdict.set_back, o.verdict);
    try std.testing.expectEqual(@as(i64, 0), o.elapsed_s);
    o = c.observe(.{ .unix_s = t0 + x + 4 }, .{});
    try std.testing.expectEqual(@as(i64, 2), o.elapsed_s);
}

test "a slow device clock with a server time is not set back" {
    var c: Calendar = .{};
    _ = c.observe(.{ .unix_s = t0 - 300, .server_s = t0 }, .{});
    const o = c.observe(.{ .unix_s = t0 - 150 }, .{});
    try std.testing.expectEqual(Verdict.ok, o.verdict);
    try std.testing.expectEqual(@as(i64, 150), o.elapsed_s);
    try std.testing.expectEqual(t0 + 150, c.now);
}

test "a server sample brings back a day a wrong wall clock pushed ahead" {
    var c: Calendar = .{};
    _ = c.observe(.{ .unix_s = t0 }, .{});
    _ = c.observe(.{ .unix_s = t0 + 2 * 86_400 }, .{});
    try std.testing.expectEqual(@as(i64, 20_091), c.day());
    _ = c.observe(.{ .unix_s = t0 + 2 * 86_400 + 10, .server_s = t0 + 10 }, .{});
    try std.testing.expectEqual(@as(i64, 20_089), c.day());
    try std.testing.expectEqual(t0 + 10, c.now);
}

test "a server time on the first sample sets the time and pays nothing" {
    var c: Calendar = .{};
    const o = c.observe(.{ .unix_s = t0, .server_s = t0 + 7200 }, .{});
    try std.testing.expectEqual(Verdict.first, o.verdict);
    try std.testing.expectEqual(@as(i64, 0), o.elapsed_s);
    try std.testing.expectEqual(t0 + 7200, c.now);
}

test "crafted samples do not trap" {
    var c: Calendar = .{};
    const big = std.math.maxInt(i64);
    const small = std.math.minInt(i64);
    _ = c.observe(.{ .unix_s = big, .boot_s = small, .boot_id = 1, .utc_offset_s = std.math.maxInt(i32) }, .{});
    _ = c.observe(.{ .unix_s = small, .boot_s = big, .boot_id = 1, .utc_offset_s = std.math.minInt(i32) }, .{});
    _ = c.observe(.{ .unix_s = 0, .boot_s = small, .boot_id = 1, .server_s = big }, .{});
    _ = c.observe(.{ .unix_s = big, .server_s = small }, .{});
    _ = c.day();
    _ = c.wallDay();
    _ = c.secondsUntilNextDay();
}

test "a server time wins over the device clock" {
    var c: Calendar = .{};
    _ = c.observe(sample(t0, 1000), .{});
    const o = c.observe(.{ .unix_s = t0 + 5 * 86_400, .boot_s = 1100, .boot_id = 7, .server_s = t0 + 100 }, .{});
    try std.testing.expectEqual(Verdict.set_forward, o.verdict);
    try std.testing.expectEqual(@as(i64, 100), o.elapsed_s);
    try std.testing.expectEqual(t0 + 100, c.now);
    // A server time ahead of the trusted time advances it, and elapsed counts the gap.
    const o2 = c.observe(.{ .unix_s = t0 + 5 * 86_400 + 10, .boot_s = 1110, .boot_id = 7, .server_s = t0 + 7200 }, .{});
    try std.testing.expectEqual(@as(i64, 7100), o2.elapsed_s);
    try std.testing.expectEqual(t0 + 7200, c.now);
}

test "the calendar is plain data that survives a copy" {
    var c: Calendar = .{};
    _ = c.observe(sample(t0, 1000), .{});
    var d = c;
    try std.testing.expectEqual(c.observe(sample(t0 + 10, 1010), .{}), d.observe(sample(t0 + 10, 1010), .{}));
}
