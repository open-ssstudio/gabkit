//! Reads the device's clocks into a `gk_clock.Sample`. The host calls it and raises the result as `Event.clock`
//! (`Config.clock`); game logic never calls it, so a replay sees the samples it recorded (docs/clock.md).

const std = @import("std");
const builtin = @import("builtin");
const sdl = @import("sdl");
const gk_clock = @import("gk_clock");
const cache_topology = @import("cache_topology.zig");

/// One reading of the clocks: Unix seconds, seconds since boot, a boot id and the UTC offset (`gk_clock.Sample`).
pub const Sample = gk_clock.Sample;

/// The device's clocks now, or null when the wall clock cannot be read. Main thread.
pub fn read() ?Sample {
    var ns: sdl.SDL_Time = 0;
    if (!sdl.SDL_GetCurrentTime(&ns)) return null;
    var local: sdl.SDL_DateTime = undefined;
    const offset: i32 = if (sdl.SDL_TimeToDateTime(ns, &local, true)) @intCast(local.utc_offset) else 0;
    const boot = bootSeconds();
    return .{
        .unix_s = @divFloor(ns, std.time.ns_per_s),
        .boot_s = boot,
        .boot_id = if (boot != null) bootId() else 0,
        .utc_offset_s = offset,
    };
}

/// Seconds since boot including time asleep: `CLOCK_BOOTTIME` where the kernel has it (Linux and Android, the same call
/// as Java's `SystemClock.elapsedRealtime`). Apple platforms have no boot id here yet, so they report none.
fn bootSeconds() ?i64 {
    if (comptime builtin.os.tag != .linux) return null;
    var time: std.c.timespec = undefined;
    if (std.c.clock_gettime(.BOOTTIME, &time) != 0) return null;
    return time.sec;
}

var cached_boot_id: ?u64 = null;

/// A hash of the kernel's boot id, read once. 0 when it cannot be read: the calendar then compares no boot clocks.
fn bootId() u64 {
    if (cached_boot_id) |id| return id;
    var buf: [64]u8 = undefined;
    const text = cache_topology.readFile("/proc/sys/kernel/random/boot_id", &buf) orelse "";
    const id: u64 = if (text.len == 0) 0 else @max(std.hash.Wyhash.hash(0, text), 1);
    cached_boot_id = id;
    return id;
}

test "engine headless: the device clock reads a plausible time" {
    const s = read() orelse return error.SkipZigTest;
    try std.testing.expect(s.unix_s > 1_700_000_000);
    if (builtin.os.tag == .linux) {
        try std.testing.expect(s.boot_s.? > 0);
        try std.testing.expect(s.boot_id != 0);
        // Two reads in a row: the boot clock does not go back and the boot id is the same.
        const later = read().?;
        try std.testing.expect(later.boot_s.? >= s.boot_s.?);
        try std.testing.expectEqual(s.boot_id, later.boot_id);
    }
}
