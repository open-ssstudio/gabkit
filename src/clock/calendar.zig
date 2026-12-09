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

pub const Options = struct {
    /// How far the wall clock may differ from the monotonic clock before it counts as set: network time corrections and
    /// rounding stay below it.
    tolerance_s: i64 = 120,
};

/// What a sample showed about the device clock.
pub const Verdict = enum(u8) {
    /// The first sample this calendar saw.
    first,
    /// The wall clock agrees with the monotonic clock, or moved forward across a reboot (nothing can be checked then).
    ok,
    /// The wall clock is behind where it must be. Trusted time did not go back.
    set_back,
    /// The wall clock is ahead of where it must be (same boot only). Trusted time advanced by the monotonic clock instead.
    set_forward,
};

pub const Observation = struct {
    verdict: Verdict,
    /// Trusted seconds since the previous sample: what an offline reward counts. Never negative; 0 for the first.
    elapsed_s: i64,
    /// For `set_back` and `set_forward`: how far the wall clock is off, in seconds, negative when it went back. 0 otherwise.
    skew_s: i64,
    /// The trusted local day moved forward.
    new_day: bool,
};

/// The calendar. Plain data with a default for every field: it can sit in a World and be saved as it is.
pub const Calendar = struct {
    seen: bool = false,
    /// Trusted unix seconds at the last sample. It only moves forward, except to meet a server time.
    now: i64 = 0,
    /// The wall clock at the last sample, unix seconds.
    wall: i64 = 0,
    utc_offset_s: i32 = 0,
    boot_s: i64 = 0,
    boot_id: u64 = 0,

    /// The trusted local day number (days since 1970-01-01). Use it for daily resets: it does not go back when the player
    /// sets the clock back, and it does not jump when they set it forward within a boot.
    pub fn day(c: *const Calendar) i64 {
        return date.dayOf(c.now, c.utc_offset_s);
    }

    /// The day the device's own clock shows. A forgiving game resets a stored day that is ahead of this one; a strict game
    /// uses `day`.
    pub fn wallDay(c: *const Calendar) i64 {
        return date.dayOf(c.wall, c.utc_offset_s);
    }

    /// Seconds until the next trusted local midnight, 1 to 86400.
    pub fn secondsUntilNextDay(c: *const Calendar) i64 {
        return date.secondsUntilNextDay(c.now, c.utc_offset_s);
    }

    /// Takes the host's latest sample.
    pub fn observe(c: *Calendar, s: Sample, o: Options) Observation {
        const before = c.day();
        var obs: Observation = .{ .verdict = .first, .elapsed_s = 0, .skew_s = 0, .new_day = false };
        if (!c.seen) {
            c.now = s.unix_s;
        } else {
            obs = c.compare(s, o);
            c.now +|= obs.elapsed_s;
        }
        if (s.server_s) |server| {
            obs.elapsed_s += @max(server -| c.now, 0);
            c.now = server;
        }
        c.seen = true;
        c.wall = s.unix_s;
        c.utc_offset_s = s.utc_offset_s;
        c.boot_s = s.boot_s orelse 0;
        c.boot_id = if (s.boot_s == null) 0 else s.boot_id;
        obs.new_day = obs.verdict != .first and c.day() > before;
        return obs;
    }

    fn compare(c: *const Calendar, s: Sample, o: Options) Observation {
        const wall_delta = s.unix_s -| c.wall;
        const boot = s.boot_s orelse return c.unchecked(wall_delta, o);
        if (s.boot_id == 0 or s.boot_id != c.boot_id or boot < c.boot_s) return c.unchecked(wall_delta, o);
        const real = boot - c.boot_s;
        const skew = wall_delta - real;
        if (@abs(skew) <= o.tolerance_s) return .{ .verdict = .ok, .elapsed_s = @max(wall_delta, 0), .skew_s = 0, .new_day = false };
        return .{ .verdict = if (skew < 0) .set_back else .set_forward, .elapsed_s = real, .skew_s = skew, .new_day = false };
    }

    /// No monotonic clock to compare with (a reboot, or a platform without one): a wall clock that went back is seen, a
    /// jump forward cannot be told from time passing.
    fn unchecked(_: *const Calendar, wall_delta: i64, o: Options) Observation {
        if (wall_delta >= -o.tolerance_s) return .{ .verdict = .ok, .elapsed_s = @max(wall_delta, 0), .skew_s = 0, .new_day = false };
        return .{ .verdict = .set_back, .elapsed_s = 0, .skew_s = wall_delta, .new_day = false };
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

test "steady time is ok and a small correction is absorbed" {
    var c: Calendar = .{};
    _ = c.observe(sample(t0, 1000), .{});
    var o = c.observe(sample(t0 + 60, 1060), .{});
    try std.testing.expectEqual(Verdict.ok, o.verdict);
    try std.testing.expectEqual(@as(i64, 60), o.elapsed_s);
    // The network corrects the wall clock by 30 s: inside the tolerance, and the trusted time follows it.
    o = c.observe(sample(t0 + 60 + 60 + 30, 1120), .{});
    try std.testing.expectEqual(Verdict.ok, o.verdict);
    try std.testing.expectEqual(@as(i64, 90), o.elapsed_s);
    try std.testing.expectEqual(t0 + 150, c.now);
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

test "without a boot clock only a wall clock set back is seen" {
    var c: Calendar = .{};
    _ = c.observe(.{ .unix_s = t0 }, .{});
    var o = c.observe(.{ .unix_s = t0 + 5 * 86_400 }, .{});
    try std.testing.expectEqual(Verdict.ok, o.verdict);
    o = c.observe(.{ .unix_s = t0 }, .{});
    try std.testing.expectEqual(Verdict.set_back, o.verdict);
    try std.testing.expectEqual(t0 + 5 * 86_400, c.now);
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
