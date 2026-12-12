//! Day arithmetic on unix seconds. A day number counts whole local days since 1970-01-01, where "local" is the UTC offset
//! the caller passes in seconds (0 for UTC). Integer math only.

const std = @import("std");

/// The length of a day. Day numbers ignore leap seconds, as unix time does.
pub const seconds_per_day: i64 = 86_400;

/// A day of the week, Monday first (ISO 8601 order).
pub const Weekday = enum(u3) { monday, tuesday, wednesday, thursday, friday, saturday, sunday };

/// A calendar date: `month` from 1 to 12 and `day` from 1 to 31.
pub const Civil = struct { year: i32, month: u8, day: u8 };

/// The local day number of `unix_s` at `utc_offset_s` seconds east of UTC. Day 0 is 1970-01-01.
pub fn dayOf(unix_s: i64, utc_offset_s: i32) i64 {
    return @divFloor(unix_s +| utc_offset_s, seconds_per_day);
}

/// Seconds from `unix_s` to the next local midnight, from 1 to 86400.
pub fn secondsUntilNextDay(unix_s: i64, utc_offset_s: i32) i64 {
    return seconds_per_day - @mod(unix_s +| utc_offset_s, seconds_per_day);
}

/// The weekday of a day number. Day 0, 1970-01-01, was a Thursday.
pub fn weekday(day: i64) Weekday {
    return @fromBackingInt(@intCast(@mod(day +| 3, 7)));
}

/// The week a day belongs to, counting weeks that start on `first`. Equal for every day of one week, and one greater
/// for the next.
pub fn weekOf(day: i64, first: Weekday) i64 {
    return @divFloor(day +| 3 -| @backingInt(first), 7);
}

/// The calendar date of a day number (proleptic Gregorian). Day numbers beyond about 1.5 billion years from 1970 are clamped.
pub fn civil(day: i64) Civil {
    // About 1.5 billion years each way keeps the year in an i32.
    const z = std.math.clamp(day, -(1 << 39), 1 << 39) + 719_468;
    const era = @divFloor(z, 146_097);
    const doe: i64 = z - era * 146_097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36_524) - @divFloor(doe, 146_096), 365);
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const d = doy - @divFloor(153 * mp + 2, 5) + 1;
    const m = if (mp < 10) mp + 3 else mp - 9;
    const y = yoe + era * 400 + @as(i64, if (m <= 2) 1 else 0);
    return .{ .year = @intCast(y), .month = @intCast(m), .day = @intCast(d) };
}

test "day numbers floor toward the past and follow the offset" {
    try std.testing.expectEqual(@as(i64, 0), dayOf(0, 0));
    try std.testing.expectEqual(@as(i64, -1), dayOf(-1, 0));
    try std.testing.expectEqual(@as(i64, 0), dayOf(86_399, 0));
    try std.testing.expectEqual(@as(i64, 1), dayOf(86_400, 0));
    // 23:00 UTC is already the next day in UTC+2, and still the same day in UTC-5.
    try std.testing.expectEqual(@as(i64, 1), dayOf(23 * 3600, 2 * 3600));
    try std.testing.expectEqual(@as(i64, 0), dayOf(23 * 3600, -5 * 3600));
    try std.testing.expectEqual(@as(i64, 3600), secondsUntilNextDay(23 * 3600, 0));
    try std.testing.expectEqual(@as(i64, 86_400), secondsUntilNextDay(0, 0));
}

test "weekdays and weeks" {
    try std.testing.expectEqual(Weekday.thursday, weekday(0));
    try std.testing.expectEqual(Weekday.monday, weekday(4));
    try std.testing.expectEqual(Weekday.wednesday, weekday(-1));
    // 2025-01-06 is a Monday (day 20094); a Monday-first week holds it with the six days after.
    const monday: i64 = 20_094;
    try std.testing.expectEqual(Weekday.monday, weekday(monday));
    try std.testing.expectEqual(weekOf(monday, .monday), weekOf(monday + 6, .monday));
    try std.testing.expectEqual(weekOf(monday, .monday) + 1, weekOf(monday + 7, .monday));
    try std.testing.expectEqual(weekOf(monday - 1, .monday) + 1, weekOf(monday, .monday));
    // A Sunday-first week starts the day before.
    try std.testing.expectEqual(weekOf(monday - 1, .sunday), weekOf(monday + 5, .sunday));
    try std.testing.expectEqual(weekOf(monday - 2, .sunday) + 1, weekOf(monday - 1, .sunday));
}

test "civil dates" {
    try std.testing.expectEqual(Civil{ .year = 1970, .month = 1, .day = 1 }, civil(0));
    try std.testing.expectEqual(Civil{ .year = 1969, .month = 12, .day = 31 }, civil(-1));
    try std.testing.expectEqual(Civil{ .year = 2025, .month = 1, .day = 6 }, civil(20_094));
    try std.testing.expectEqual(Civil{ .year = 2024, .month = 2, .day = 29 }, civil(19_782));
    try std.testing.expectEqual(Civil{ .year = 2000, .month = 3, .day = 1 }, civil(11_017));
}

test "extreme values saturate" {
    _ = dayOf(std.math.maxInt(i64), std.math.maxInt(i32));
    _ = secondsUntilNextDay(std.math.maxInt(i64), std.math.maxInt(i32));
    _ = weekday(std.math.maxInt(i64));
    _ = weekOf(std.math.minInt(i64), .sunday);
    _ = civil(std.math.maxInt(i64));
    _ = civil(std.math.minInt(i64));
}
