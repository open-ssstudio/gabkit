//! `zig build world-siege` (ReleaseFast) and `zig build world-siege-debug` (Debug): the siege's simulation alone, with
//! no GPU and no rendering, on plain arrays and on GabKit World containers (`world_siege.zig`), from the same seed.
//! Each scale runs every variant for the same ticks in several interleaved passes and prints the best pass's median and
//! p95 tick time, nanoseconds per live entity (enemies plus shots), allocator calls per tick (counted, must be 0), the
//! battle's totals and whether its state digest equals the arrays'. `--phases` adds a pass that times each phase of
//! `step`. Options: `--scales 480,2048,8192,16384`, `--passes N`, `--ticks N` (at most 1200), `--phases`.
const std = @import("std");
const builtin = @import("builtin");
const rules = @import("siege.zig");
const ws = @import("world_siege.zig");
const counting = @import("counting.zig");

const seed = 0x5eed6745;
const all_scales = [_]usize{ 480, 2048, 8192, 16384 };

fn now() u64 {
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

fn capsFor(comptime enemies: usize) rules.Caps {
    return if (enemies == rules.max_enemies) rules.stock else rules.stress(enemies);
}

fn Variants(comptime caps: rules.Caps) type {
    return struct {
        const names = [_][]const u8{ "arrays", "List columns", "List rows", "Table columns", "Table rows", "Table dense col", "Table dense rows" };
        const types = .{
            rules.SiegeOf(caps),
            ws.WorldSiegeOf(caps, .{ .layout = .columns, .enemies = .list }),
            ws.WorldSiegeOf(caps, .{ .layout = .rows, .enemies = .list }),
            ws.WorldSiegeOf(caps, .{ .layout = .columns, .enemies = .table }),
            ws.WorldSiegeOf(caps, .{ .layout = .rows, .enemies = .table }),
            ws.WorldSiegeOf(caps, .{ .layout = .columns, .enemies = .table, .sweep = .dense }),
            ws.WorldSiegeOf(caps, .{ .layout = .rows, .enemies = .table, .sweep = .dense }),
        };
    };
}

const Options = struct {
    scales: [all_scales.len]bool = @splat(true),
    passes: usize = 5,
    ticks: u32 = rules.duration,
    phases: bool = false,
};

fn parse(args: []const [:0]const u8) !Options {
    var o: Options = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--phases")) {
            o.phases = true;
        } else if (i + 1 < args.len and std.mem.eql(u8, arg, "--passes")) {
            i += 1;
            o.passes = try std.fmt.parseInt(usize, args[i], 10);
        } else if (i + 1 < args.len and std.mem.eql(u8, arg, "--ticks")) {
            i += 1;
            o.ticks = @min(rules.duration, try std.fmt.parseInt(u32, args[i], 10));
        } else if (i + 1 < args.len and std.mem.eql(u8, arg, "--scales")) {
            i += 1;
            o.scales = @splat(false);
            var it = std.mem.splitScalar(u8, args[i], ',');
            while (it.next()) |text| {
                const n = try std.fmt.parseInt(usize, text, 10);
                const k = std.mem.indexOfScalar(usize, &all_scales, n) orelse return error.UnknownScale;
                o.scales[k] = true;
            }
        } else return error.UnknownArgument;
    }
    if (o.passes == 0 or o.ticks == 0) return error.BadArgument;
    return o;
}

const PhaseTimer = struct {
    last: u64 = 0,
    ns: [@typeInfo(rules.Phase).@"enum".field_names.len]u64 = @splat(0),

    pub inline fn lap(self: *PhaseTimer, comptime phase: rules.Phase) void {
        const t = now();
        self.ns[@intFromEnum(phase)] += t - self.last;
        self.last = t;
    }
};

/// What one variant measured: the best pass per metric, and the battle it fought.
const Result = struct {
    median: u64 = std.math.maxInt(u64),
    p95: u64 = std.math.maxInt(u64),
    /// Mean tick time over mean live entities, best pass.
    per_entity: f64 = std.math.inf(f64),
    alloc_calls: usize = 0,
    ticks: usize = 0,
    digest: u64 = 0,
    stats: rules.Stats = .{},
    hp: u16 = 0,
    mean_shots: f64 = 0,
    phases: [7]u64 = @splat(0),
};

fn enemyCount(sim: anytype) usize {
    return if (@hasDecl(@TypeOf(sim.*), "liveEnemies")) sim.enemy_count else sim.enemyCount();
}

fn shotCount(sim: anytype) usize {
    return if (@hasDecl(@TypeOf(sim.*), "liveEnemies")) sim.shot_count else sim.shotCount();
}

/// One unmeasured run: the battle's digest and totals.
fn fight(sim: anytype, ticks: u32, result: *Result) void {
    sim.reset(seed, @TypeOf(sim.*).capacities.enemies, .cascade);
    var digest: ws.Digest = .{};
    var shots: usize = 0;
    for (0..ticks) |_| {
        sim.step();
        digest.fold(sim);
        shots += shotCount(sim);
    }
    result.digest = digest.final();
    result.stats = sim.stats;
    result.hp = sim.hp;
    result.mean_shots = @as(f64, @floatFromInt(shots)) / @as(f64, @floatFromInt(ticks));
}

/// One timed pass: every tick on its own clock, allocator calls counted around the whole pass.
fn pass(sim: anytype, ticks: u32, times: []u64, counter: *const counting.Counting, result: *Result) void {
    sim.reset(seed, @TypeOf(sim.*).capacities.enemies, .cascade);
    var entities: usize = 0;
    var total: u64 = 0;
    const calls = counter.calls;
    for (times[0..ticks]) |*t| {
        const start = now();
        sim.step();
        t.* = now() - start;
        total += t.*;
        entities += enemyCount(sim) + shotCount(sim);
    }
    result.alloc_calls += counter.calls - calls;
    result.ticks += ticks;
    const sorted = times[0..ticks];
    std.mem.sort(u64, sorted, {}, std.sort.asc(u64));
    result.median = @min(result.median, sorted[ticks / 2]);
    result.p95 = @min(result.p95, sorted[@min(ticks - 1, ticks * 95 / 100)]);
    result.per_entity = @min(result.per_entity, @as(f64, @floatFromInt(total)) / @as(f64, @floatFromInt(entities)));
}

fn phasePass(sim: anytype, ticks: u32, result: *Result) void {
    sim.reset(seed, @TypeOf(sim.*).capacities.enemies, .cascade);
    var timer: PhaseTimer = .{};
    for (0..ticks) |_| {
        timer.last = now();
        sim.stepTimed(&timer);
    }
    result.phases = timer.ns;
}

fn runScale(comptime enemies: usize, gpa: std.mem.Allocator, counter: *const counting.Counting, options: Options, times: []u64) !void {
    const caps = comptime capsFor(enemies);
    const V = Variants(caps);
    const n = V.names.len;
    var sims: @Tuple(&blk: {
        var ptrs: [n]type = undefined;
        for (&ptrs, 0..) |*p, i| p.* = *V.types[i];
        break :blk ptrs;
    }) = undefined;
    inline for (0..n) |i| sims[i] = try gpa.create(V.types[i]);
    defer inline for (0..n) |i| gpa.destroy(sims[i]);

    var results: [n]Result = @splat(.{});
    inline for (0..n) |i| fight(sims[i], options.ticks, &results[i]);
    for (0..options.passes) |p| {
        // Rotate the order every pass so drift on a shared machine spreads over all variants.
        for (0..n) |k| {
            const which = (k + p) % n;
            inline for (0..n) |i| if (i == which) pass(sims[i], options.ticks, times, counter, &results[i]);
        }
    }
    if (options.phases) inline for (0..n) |i| phasePass(sims[i], options.ticks, &results[i]);

    std.debug.print("\n{d} enemies (shots {d}, effects {d}, core x{d}), {d} ticks, {d} passes, {s}\n", .{
        caps.enemies, caps.shots, caps.effects, caps.scale, options.ticks, options.passes, @tagName(builtin.mode),
    });
    std.debug.print("  {s:<16} {s:>12} {s:>12} {s:>9} {s:>8} {s:>9}  {s}\n", .{ "variant", "median us", "p95 us", "ns/ent", "vs arr", "allocs/t", "battle" });
    const base: f64 = @floatFromInt(results[0].median);
    for (V.names, results) |name, r| {
        const same = r.digest == results[0].digest;
        std.debug.print("  {s:<16} {d:>12.1} {d:>12.1} {d:>9.2} {d:>7.2}x {d:>9.3}  {s} kills {d}, launched {d}, reflects {d}, dropped {d}, core {d}, peak shots {d}, mean shots {d:.0}\n", .{
            name,
            @as(f64, @floatFromInt(r.median)) / 1000,
            @as(f64, @floatFromInt(r.p95)) / 1000,
            r.per_entity,
            @as(f64, @floatFromInt(r.median)) / base,
            @as(f64, @floatFromInt(r.alloc_calls)) / @as(f64, @floatFromInt(r.ticks)),
            if (same) "same as arrays;" else "own battle;   ",
            r.stats.kills,
            r.stats.launched,
            r.stats.reflects,
            r.stats.dropped,
            r.hp,
            r.stats.peak_shots,
            r.mean_shots,
        });
    }
    if (options.phases) {
        std.debug.print("  phases, ms over the run:", .{});
        for (@typeInfo(rules.Phase).@"enum".field_names) |name| std.debug.print(" {s:>8}", .{name});
        std.debug.print("\n", .{});
        for (V.names, results) |name, r| {
            std.debug.print("  {s:<24}", .{name});
            for (r.phases) |ns| std.debug.print(" {d:>8.2}", .{@as(f64, @floatFromInt(ns)) / 1e6});
            std.debug.print("\n", .{});
        }
    }
    // The List forms must replay the arrays exactly; a mismatch is a defect, not noise.
    if (results[1].digest != results[0].digest or results[2].digest != results[0].digest) return error.ListDiverged;
    // Every Table form walks the live enemies in slot order, so all four fight the same battle.
    for (results[4..7]) |r| if (r.digest != results[3].digest) return error.TableFormsDiverged;
    for (results) |r| if (r.alloc_calls != 0) return error.Allocated;
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const options = try parse(args[1..]);
    var counter: counting.Counting = .{ .child = init.gpa };
    const gpa = counter.allocator();
    const times = try init.gpa.alloc(u64, rules.duration);
    defer init.gpa.free(times);
    inline for (all_scales, 0..) |enemies, k| {
        if (options.scales[k]) try runScale(enemies, gpa, &counter, options, times);
    }
}
