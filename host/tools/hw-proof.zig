//! Proof that the profiler's hardware counters are real: the same movement loop over an array of 248-byte structs and
//! over struct-of-arrays columns, each in its own profiler scope, then the counters' own cost per frame.
const std = @import("std");
const builtin = @import("builtin");
const profiler = @import("gk_host").profiler;
const hw = profiler.hardware;

const n = 100_000;
const passes = 5;
const Unit = extern struct { pos: [2]f32, vel: [2]f32, rest: [58]f32 };
comptime {
    std.debug.assert(@sizeOf(Unit) == 248);
}

fn print(comptime fmt: []const u8, args: anytype) void {
    std.debug.print(fmt, args);
}

/// One event per item, or NaN when the scope did not count it completely.
fn cell(h: profiler.Hw, items: u64, e: hw.Event) f64 {
    const count = h.count(e) orelse return std.math.nan(f64);
    return @as(f64, @floatFromInt(count)) / @as(f64, @floatFromInt(items));
}

pub fn main() !void {
    if (!profiler.enabled) return error.ProfilerDisabled;
    // HW_PROOF_CPU=12 pins the run to one CPU, to compare the P-core and E-core PMUs of a hybrid CPU.
    if (std.c.getenv("HW_PROOF_CPU")) |text| {
        const cpu = try std.fmt.parseUnsigned(usize, std.mem.span(text), 10);
        var set: std.os.linux.cpu_set_t = @splat(0);
        set[cpu / @bitSizeOf(usize)] |= @as(usize, 1) << @intCast(cpu % @bitSizeOf(usize));
        try std.os.linux.sched_setaffinity(0, &set);
    }
    try profiler.init(.{});
    defer profiler.deinit();
    const a = std.heap.page_allocator;
    const aos = try a.alloc(Unit, n);
    defer a.free(aos);
    const px = try a.alloc(f32, 2 * n);
    defer a.free(px);
    const vx = try a.alloc(f32, 2 * n);
    defer a.free(vx);
    for (aos) |*u| u.* = .{ .pos = .{ 1, 2 }, .vel = .{ 0.5, 0.25 }, .rest = @splat(0) };
    @memset(px, 1);
    @memset(vx, 0.5);

    profiler.memoryRegion("aos units", n * @sizeOf(Unit));
    profiler.memoryRegion("soa pos+vel", 2 * 2 * n * 4);

    profiler.global.beginFrame();
    profiler.global.endFrame();
    const info = hw.info();
    print("hardware counters: {s} ({d} PMU, rdpmc {}, multiplexed {})\n", .{ @tagName(info.state), info.pmu_count, info.rdpmc, info.multiplexed });
    if (info.state != .open) {
        print("reason: {s}\n", .{hw.reason()});
        return;
    }
    for (0..info.pmu_count) |i| {
        const d = hw.pmuDesc(i).?;
        print("  pmu {s} type {d} cpus {d}\n", .{ d.nameSlice(), d.type_id, d.cpus.count });
    }
    const topo = profiler.caches.get();
    for (topo.levels[0..topo.len]) |l| print("  L{d} {s} {d} KB, {d} B lines\n", .{ l.level, @tagName(l.kind), l.size / 1024, l.line });

    print("\n{d} entities, {d} passes per frame; per entity per pass, median of 30 frames\n", .{ n, passes });
    print("{s:<22}{s:>10}{s:>10}{s:>10}{s:>10}{s:>10}{s:>10}{s:>10}\n", .{ "scope", "cycles", "instr", "IPC", "L1d miss", "LLC ref", "LLC miss", "dTLB miss" });
    var samples: [2][7][30]f64 = undefined;
    for (0..30) |frame| {
        profiler.global.beginFrame();
        var s = profiler.scope("aos_move");
        s.items(n * passes);
        for (0..passes) |_| for (aos) |*u| {
            u.pos[0] += u.vel[0] * 0.016;
            u.pos[1] += u.vel[1] * 0.016;
        };
        s.end();
        var t = profiler.scope("soa_move");
        t.items(n * passes);
        for (0..passes) |_| for (px, vx) |*p, v| {
            p.* += v * 0.016;
        };
        t.end();
        profiler.global.endFrame();
        const f = profiler.global.recent(0).?;
        for (f.scopes[0..2], 0..) |sc, k| {
            const h: profiler.Hw = .{ .valid = sc.hw_calls != 0, .mask = sc.hw_mask, .counts = sc.hw };
            const per = [7]f64{
                cell(h, sc.items, .cycles),   cell(h, sc.items, .instructions),
                h.ipc() orelse std.math.nan(f64), cell(h, sc.items, .l1d_miss),
                cell(h, sc.items, .llc_ref),  cell(h, sc.items, .llc_miss),
                cell(h, sc.items, .dtlb_miss),
            };
            for (per, 0..) |v, c| samples[k][c][frame] = v;
        }
    }
    const names = [2][]const u8{ "aos_move (248 B)", "soa_move (cols)" };
    for (0..2) |k| {
        print("{s:<22}", .{names[k]});
        for (0..7) |c| {
            // Median of the frames that counted the event; N/A when none did (the PMU lacks it).
            var kept: usize = 0;
            for (samples[k][c]) |v| {
                if (std.math.isNan(v)) continue;
                samples[k][c][kept] = v;
                kept += 1;
            }
            if (kept == 0) {
                print("{s:>10}", .{"N/A"});
                continue;
            }
            std.mem.sort(f64, samples[k][c][0..kept], {}, std.sort.asc(f64));
            print("{d:>10.3}", .{samples[k][c][kept / 2]});
        }
        print("\n", .{});
    }
    var buf: [8192]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try profiler.writeQuery(&w, .top, 30, 16.6);
    const top = w.buffered();
    const from = std.mem.indexOf(u8, top, "\"scopes\"") orelse 0;
    print("\ngk-ctl profile top, scopes (excerpt):\n{s}\n", .{top[from..@min(top.len, from + 900)]});
    print("multiplexed: {}, partial events mask 0x{x}\n", .{ hw.info().multiplexed, hw.info().partial });

    try overhead();
}

fn frameCost(scopes: usize) f64 {
    const frames = 2000;
    var best: f64 = std.math.inf(f64);
    for (0..5) |_| {
        const start = profiler.nowNs();
        for (0..frames) |_| {
            profiler.global.beginFrame();
            inline for (0..profiler.max_scopes) |i| {
                if (i < scopes) {
                    const s = profiler.scope(std.fmt.comptimePrint("overhead-{d}", .{i}));
                    s.end();
                }
            }
            profiler.global.endFrame();
        }
        best = @min(best, @as(f64, @floatFromInt(profiler.nowNs() - start)) / frames);
    }
    return best;
}

fn overhead() !void {
    print("\ncounter overhead per frame (best of 5 x 2000 frames, {s})\n", .{@tagName(builtin.mode)});
    const with0 = frameCost(0);
    const with24 = frameCost(24);
    hw.disable();
    const without0 = frameCost(0);
    const without24 = frameCost(24);
    print("  frame with 0 scopes:  {d:.2} us with counters, {d:.2} us without -> {d:.2} us\n", .{ with0 / 1000, without0 / 1000, (with0 - without0) / 1000 });
    print("  frame with 24 scopes: {d:.2} us with counters, {d:.2} us without -> {d:.2} us\n", .{ with24 / 1000, without24 / 1000, (with24 - without24) / 1000 });
}
