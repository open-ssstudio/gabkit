//! Isolate the recorder from rendering and agent I/O.
const std = @import("std");
const builtin = @import("builtin");
const host = @import("gk_host");
const profiler = host.profiler;

pub fn main() !void {
    if (!profiler.enabled) return error.ProfilerDisabled;
    const zones = 512;
    var samples: [101]f64 = undefined;
    for (&samples) |*sample| {
        profiler.global.beginFrame();
        const start = profiler.nowNs();
        for (0..zones) |_| profiler.zone("bench").end();
        const elapsed = profiler.nowNs() - start;
        profiler.global.endFrame();
        if (profiler.global.recent(0).?.zones_dropped != 0) return error.ProfilerOverflow;
        sample.* = @as(f64, @floatFromInt(elapsed)) / zones;
    }
    std.mem.sort(f64, &samples, {}, std.sort.asc(f64));
    std.debug.print("profiler bench ({s}): {d:.1} ns/zone median, {d:.1} ns/zone p95 ({d} x {d} zones)\n", .{
        @tagName(builtin.mode), samples[samples.len / 2], samples[95], samples.len, zones,
    });
}
