//! Isolate the recorder from rendering and agent I/O.
const std = @import("std");
const builtin = @import("builtin");
const profiler = @import("gk_host").profiler;

pub fn main() !void {
    if (!profiler.enabled) return error.ProfilerDisabled;
    try profiler.init(.{});
    defer profiler.deinit();
    try measure(false);
    try measure(true);
}

fn measure(comptime legacy: bool) !void {
    const repeats = 10;
    const names = profiler.max_scopes;
    const operations = repeats * names;
    var samples: [101]f64 = undefined;
    for (&samples) |*sample| {
        profiler.global.beginFrame();
        const start = profiler.nowNs();
        for (0..repeats) |_| {
            inline for (0..names) |i| {
                const name = std.fmt.comptimePrint("bench-{d}", .{i});
                if (legacy) profiler.scope(name).end() else profiler.zone(name).end();
            }
        }
        const elapsed = profiler.nowNs() - start;
        profiler.global.endFrame();
        const frame = profiler.global.recent(0).?;
        if (frame.zones_dropped != 0 or (legacy and frame.scope_count != names)) return error.ProfilerOverflow;
        sample.* = @as(f64, @floatFromInt(elapsed)) / operations;
    }
    std.mem.sort(f64, &samples, {}, std.sort.asc(f64));
    std.debug.print("profiler bench ({s}): {d:.1} ns/{s} median, {d:.1} ns p95 ({d} x {d})\n", .{
        @tagName(builtin.mode), samples[samples.len / 2], if (legacy) "scope" else "zone", samples[95], samples.len, operations,
    });
}
