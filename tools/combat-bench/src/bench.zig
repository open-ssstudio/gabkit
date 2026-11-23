//! `zig build bench`: both replays on a real adapter, offscreen through the GabKit host drawer, 600 x 960. Each frame
//! is timed from the simulation step to the GPU fence (CPU and GPU), warm-up passes are excluded and screenshot I/O
//! happens after the timed passes. The result is compared with `baselines/<adapter>.zon`.
const std = @import("std");
const replay = @import("replay.zig");
const golden = @import("golden.zig");
const render = @import("render.zig");
const Allocator = std.mem.Allocator;

/// A pass may be this much over the baseline (10 percent) plus a fixed slack. The slack keeps a sub-0.2 ms frame from
/// failing on timer and scheduler noise that a ratio alone would call a regression.
pub const tolerance = 1.10;
pub const slack_ms = 0.02;
/// One unmeasured pass primes the glyph atlas, the driver's pipelines and the clocks; the gate takes the best of these.
const timed_passes = 3;

pub const Timing = struct { median_ms: f64, p95_ms: f64 };
pub const Baseline = struct {
    adapter: []const u8,
    relay: Timing,
    siege: Timing,
};

const Options = struct {
    record: bool = false,
    shot_dir: ?[]const u8 = null,
};

fn parse(args: []const [:0]const u8) !Options {
    var options: Options = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--record")) {
            options.record = true;
        } else if (std.mem.eql(u8, args[i], "--shot-dir") and i + 1 < args.len) {
            i += 1;
            options.shot_dir = args[i];
        } else {
            std.debug.print("usage: zig build bench -- [--record] [--shot-dir DIR]\n", .{});
            return error.InvalidArguments;
        }
    }
    return options;
}

/// "NVIDIA GeForce RTX 3060" becomes "nvidia-geforce-rtx-3060".
pub fn slug(buffer: []u8, name: []const u8) []const u8 {
    var length: usize = 0;
    var dash = false;
    for (name) |c| {
        if (length == buffer.len) break;
        if (std.ascii.isAlphanumeric(c)) {
            if (dash and length != 0 and length < buffer.len) {
                buffer[length] = '-';
                length += 1;
            }
            dash = false;
            if (length < buffer.len) {
                buffer[length] = std.ascii.toLower(c);
                length += 1;
            }
        } else dash = true;
    }
    return buffer[0..length];
}

fn exceeds(measured: f64, baseline: f64) bool {
    return measured > baseline * tolerance + slack_ms;
}

pub fn main(init: std.process.Init, args: []const [:0]const u8) !void {
    const options = try parse(args);
    const a = init.gpa;
    const renderer = try render.Renderer.offscreen(a, init.io);
    defer renderer.deinit();
    const adapter = renderer.adapter().?;
    const siege_renderer = try render.Renderer.onDevice(a, init.io, renderer.live.?.device);
    defer siege_renderer.deinit();
    const relay_rig = try replay.Rig.create(a, init.io, renderer, .relay);
    defer relay_rig.destroy();
    const siege_rig = try replay.Rig.create(a, init.io, siege_renderer, .siege);
    defer siege_rig.destroy();
    const times = try a.alloc(u64, 2 * replay.max_frames);
    defer a.free(times);

    var failures: usize = 0;
    std.debug.print("adapter: {s}{s}\n", .{ adapter.name, if (adapter.software) " (software)" else "" });
    std.debug.print("samples: 1 (the host drawer has no MSAA), 600x960, CPU and GPU timed through the fence\n", .{});

    var relay_report: replay.Report = .{ .times = times[0..replay.max_frames] };
    const relay_best = try measure(relay_rig, &relay_report, replay.relay);
    var siege_report: replay.Report = .{ .times = times[replay.max_frames..] };
    const siege_best = try measure(siege_rig, &siege_report, replay.siege);

    failures += checkRelay(&relay_report);
    failures += checkSiege(&siege_report);
    printResult("relay", relay_report.frames, relay_best, &relay_report);
    printResult("siege", siege_report.frames, siege_best, &siege_report);
    printOutcome(&relay_report, &siege_report);

    if (options.shot_dir) |dir| {
        try std.Io.Dir.cwd().createDirPath(init.io, dir);
        try replay.relay(relay_rig, &relay_report, .{ .shot_dir = dir });
        try replay.siege(siege_rig, &siege_report, .{ .shot_dir = dir });
        std.debug.print("screenshots: {s}/\n", .{dir});
    }

    var slug_buffer: [96]u8 = undefined;
    var path_buffer: [160]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "baselines/{s}.zon", .{slug(&slug_buffer, adapter.name)});
    const found: Baseline = .{ .adapter = adapter.name, .relay = relay_best, .siege = siege_best };
    if (adapter.software) {
        std.debug.print("no timing gate: {s} is a software adapter; correctness only\n", .{adapter.name});
    } else if (options.record) {
        try writeBaseline(init.io, path, found);
        std.debug.print("recorded {s}\n", .{path});
    } else {
        failures += try compare(a, init.io, path, found);
    }
    if (failures != 0) {
        std.debug.print("combat-bench bench: {d} failure(s)\n", .{failures});
        std.process.exit(1);
    }
    std.debug.print("combat-bench bench: ok\n", .{});
}

const Driver = *const fn (*replay.Rig, *replay.Report, replay.Options) anyerror!void;

/// Prime pass, then the best of the timed passes by median. The report keeps that pass's frames and outcome.
fn measure(rig: *replay.Rig, report: *replay.Report, driver: Driver) !Timing {
    try driver(rig, report, .{});
    var best: ?Timing = null;
    var medians: [timed_passes]f64 = undefined;
    for (&medians) |*median| {
        try driver(rig, report, .{});
        const summary = report.summary();
        median.* = summary.median;
        if (best == null or summary.median < best.?.median_ms) best = .{ .median_ms = summary.median, .p95_ms = summary.p95 };
    }
    std.debug.print("  pass medians (ms): {d:.3} {d:.3} {d:.3}\n", .{ medians[0], medians[1], medians[2] });
    return best.?;
}

fn printResult(name: []const u8, frames: usize, best: Timing, report: *replay.Report) void {
    // The last pass is in `report`; its p99 is printed next to the gated best-pass median and p95.
    const last = report.summary();
    std.debug.print("{s}: {d} frames, median {d:.3} ms, p95 {d:.3} ms, p99 {d:.3} ms (last pass); gated best pass {d:.3} / {d:.3} ms; peak {d} vertices / {d} draws\n", .{
        name, frames, last.median, last.p95, last.p99, best.median_ms, best.p95_ms, report.peak_vertices, report.peak_draws,
    });
}

fn printOutcome(relay: *const replay.Report, siege: *const replay.Report) void {
    const r = relay.outcome.relay;
    const s = siege.outcome.siege;
    std.debug.print("relay: {s}, three waves, {d} HP left\n", .{ if (r.victory) "victory" else "defeat", r.hp });
    std.debug.print("siege: {d} projectiles launched, {d} kills, {d} chains, {d} shatters, {d} reflections, {d} dropped; core {d} HP; peak {d} enemies / {d} projectiles / {d} effects\n", .{
        s.stats.launched, s.stats.kills, s.stats.chains, s.stats.shatters, s.stats.reflects, s.stats.dropped, s.hp, s.stats.peak_enemies, s.peak_shots, s.peak_effects,
    });
}

fn require(ok: bool, comptime fmt: []const u8, args: anytype) usize {
    if (ok) return 0;
    std.debug.print("FAIL " ++ fmt ++ "\n", args);
    return 1;
}

fn checkRelay(report: *const replay.Report) usize {
    const g = golden.relay;
    const r = report.outcome.relay;
    var n: usize = 0;
    n += require(report.frames == g.frames, "relay frames {d}, committed {d}", .{ report.frames, g.frames });
    n += require(r.victory and r.hp == g.hp and r.wave == g.wave, "relay ended differently (hp {d}, wave {d})", .{ r.hp, r.wave });
    n += require(report.peak_vertices <= g.max_vertices and report.peak_draws <= g.max_draws, "relay peak {d} vertices / {d} draws over the caps", .{ report.peak_vertices, report.peak_draws });
    return n;
}

fn checkSiege(report: *const replay.Report) usize {
    const g = golden.siege;
    const s = report.outcome.siege;
    var n: usize = 0;
    n += require(report.frames == g.frames, "siege frames {d}, committed {d}", .{ report.frames, g.frames });
    n += require(s.stats.launched == g.launched and s.stats.kills == g.kills and s.stats.chains == g.chains and
        s.stats.shatters == g.shatters and s.stats.reflects == g.reflects and s.stats.dropped == g.dropped and
        s.stats.shard_hits == g.shard_hits and s.stats.core_hits == g.core_hits and s.hp == g.hp, "siege totals differ from the committed outcome", .{});
    n += require(report.peak_vertices <= g.max_vertices and report.peak_draws <= g.max_draws, "siege peak {d} vertices / {d} draws over the caps", .{ report.peak_vertices, report.peak_draws });
    return n;
}

fn writeBaseline(io: std.Io, path: []const u8, baseline: Baseline) !void {
    var buffer: [768]u8 = undefined;
    const text = try std.fmt.bufPrint(&buffer,
        \\// Written by `zig build bench -- --record` for this adapter. Median and p95 are milliseconds per frame, CPU
        \\// and GPU through the fence, best of {d} passes. `zig build bench` fails 10% (plus 0.02 ms) above them.
        \\.{{
        \\    .adapter = "{s}",
        \\    .relay = .{{ .median_ms = {d:.4}, .p95_ms = {d:.4} }},
        \\    .siege = .{{ .median_ms = {d:.4}, .p95_ms = {d:.4} }},
        \\}}
        \\
    , .{ timed_passes, baseline.adapter, baseline.relay.median_ms, baseline.relay.p95_ms, baseline.siege.median_ms, baseline.siege.p95_ms });
    try std.Io.Dir.cwd().createDirPath(io, "baselines");
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = text });
}

fn compare(a: Allocator, io: std.Io, path: []const u8, found: Baseline) !usize {
    const source = std.Io.Dir.cwd().readFileAllocOptions(io, path, a, .limited(64 * 1024), .of(u8), 0) catch |failure| switch (failure) {
        error.FileNotFound => {
            std.debug.print("no timing gate: no baseline for this adapter ({s}); run `zig build bench -- --record` to create it\n", .{path});
            return 0;
        },
        else => return failure,
    };
    defer a.free(source);
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const baseline = std.zon.parse.fromSlice(Baseline, .{
        .gpa = a,
        .arena = arena.allocator(),
        .source = source,
        .diagnostics = &diagnostics,
    }) catch |failure| {
        if (failure == error.ParseZon) diagnostics.log(path) else return failure;
        return failure;
    };
    var failures: usize = 0;
    const rows = [_]struct { []const u8, Timing, Timing }{
        .{ "relay", baseline.relay, found.relay },
        .{ "siege", baseline.siege, found.siege },
    };
    for (rows) |row| {
        const name, const base, const now = row;
        for ([_]struct { []const u8, f64, f64 }{ .{ "median", base.median_ms, now.median_ms }, .{ "p95", base.p95_ms, now.p95_ms } }) |metric| {
            const label, const was, const measured = metric;
            const limit = was * tolerance + slack_ms;
            const bad = exceeds(measured, was);
            std.debug.print("  {s} {s}: {d:.3} ms vs baseline {d:.3} ms (limit {d:.3} ms): {s}\n", .{ name, label, measured, was, limit, if (bad) "SLOWER" else "ok" });
            failures += @intFromBool(bad);
        }
    }
    if (failures != 0) std.debug.print("slower than the baseline in {s}; if the slowdown is deliberate, rerun with --record and commit it with the reason\n", .{path});
    return failures;
}

test "adapter names become file names" {
    var buffer: [64]u8 = undefined;
    try std.testing.expectEqualStrings("nvidia-geforce-rtx-3060", slug(&buffer, "NVIDIA GeForce RTX 3060"));
    try std.testing.expectEqualStrings("llvmpipe-llvm-19-1-7-256-bits", slug(&buffer, "llvmpipe (LLVM 19.1.7, 256 bits)"));
}

test "a pass is slower only past ten percent plus the slack" {
    try std.testing.expect(!exceeds(0.2, 0.2));
    try std.testing.expect(!exceeds(0.2399, 0.2));
    try std.testing.expect(exceeds(0.2501, 0.2));
}
