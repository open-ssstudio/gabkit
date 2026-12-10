//! `zig build bench`: both replays on a real adapter, offscreen through the GabKit host drawer, 600 x 960. Each frame
//! is timed from the simulation step to the GPU fence (CPU and GPU), warm-up passes are excluded and screenshot I/O
//! happens after the timed passes. The result is compared with `baselines/<adapter>.zon`.
//!
//! The prime passes hash every frame the host batched and must reproduce the headless goldens (so the real path is
//! proven to batch what `zig build check` gates). The timed passes run under the allocation probes: any Zig, SDL,
//! FreeType or HarfBuzz allocation inside a measured frame fails the run.
const std = @import("std");
const replay = @import("replay.zig");
const counting = @import("counting.zig");
const sdl_memory = @import("sdl_memory.zig");
const golden = @import("golden.zig");
const render = @import("render.zig");
const Allocator = std.mem.Allocator;

/// A pass may be this much over the baseline (10 percent) plus a fixed slack. The slack keeps a sub-0.2 ms frame from
/// failing on timer and scheduler noise that a ratio alone would call a regression.
pub const tolerance = 1.10;
pub const slack_ms = 0.02;
/// Timed passes per game, after the two unmeasured prime passes; the gate takes the best of them, per metric.
const timed_passes = 3;

pub const Timing = struct { median_ms: f64, p95_ms: f64 };
pub const Baseline = struct {
    adapter: []const u8,
    relay: Timing,
    siege: Timing,
    /// The siege drawn with sprite materials (an additive charge tint and an outline beside the default path's tint and flash); a baseline recorded before R2 has none and gates only the two above.
    siege_materials: ?Timing = null,
    /// The siege drawn through the post chain at the medium tier (R3); a baseline recorded before R3 has none and gates only the rows it has.
    siege_post: ?Timing = null,
    /// The siege at night through the light target at the medium tier (R4); a baseline recorded before R4 has none and gates only the rows it has.
    siege_lit: ?Timing = null,
};

const Options = struct {
    record: bool = false,
    /// Run and print, but gate on no timing: for a quick look on an adapter with no baseline.
    no_gate: bool = false,
    shot_dir: ?[]const u8 = null,
};

fn parse(args: []const [:0]const u8) !Options {
    var options: Options = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--record")) {
            options.record = true;
        } else if (std.mem.eql(u8, args[i], "--no-gate")) {
            options.no_gate = true;
        } else if (std.mem.eql(u8, args[i], "--shot-dir") and i + 1 < args.len) {
            i += 1;
            options.shot_dir = args[i];
        } else {
            std.debug.print(usage, .{});
            return error.InvalidArguments;
        }
    }
    if (options.record and options.no_gate) {
        std.debug.print("--record and --no-gate contradict each other\n{s}", .{usage});
        return error.InvalidArguments;
    }
    return options;
}

const usage = "usage: zig build bench -- [--record | --no-gate] [--shot-dir DIR]\n";

/// "NVIDIA GeForce RTX 3060" becomes "nvidia-geforce-rtx-3060". A name whose slug does not fit the buffer is cut and
/// ends in a hash of the whole name, so two long names never share a file. The buffer must hold at least 16 bytes.
pub fn slug(buffer: []u8, name: []const u8) []const u8 {
    std.debug.assert(buffer.len >= 16);
    const suffix = 9; // "-" and eight hex digits
    var length: usize = 0;
    var dash = false;
    var truncated = false;
    for (name) |c| {
        if (!std.ascii.isAlphanumeric(c)) {
            dash = true;
            continue;
        }
        const needed: usize = @as(usize, @intFromBool(dash and length != 0)) + 1;
        if (length + needed > buffer.len - suffix) {
            truncated = true;
            break;
        }
        if (dash and length != 0) {
            buffer[length] = '-';
            length += 1;
        }
        dash = false;
        buffer[length] = std.ascii.toLower(c);
        length += 1;
    }
    if (truncated) {
        const hash: u32 = @truncate(std.hash.Wyhash.hash(0, name));
        _ = std.fmt.bufPrint(buffer[length..], "-{x:0>8}", .{hash}) catch unreachable;
        length += suffix;
    }
    return buffer[0..length];
}

fn exceeds(measured: f64, baseline: f64) bool {
    return measured > baseline * tolerance + slack_ms;
}

/// On a hybrid CPU (performance and efficiency cores), keeps the bench and every thread it starts later (SDL's, the
/// driver's) on the cores with the highest top clock. A pass the scheduler moves to an efficiency core runs about 1.5
/// times slower, so an unpinned run mixes both speeds into its tail. Linux only; on a CPU whose cores are all alike, or
/// where the clocks cannot be read, nothing changes.
fn pinToFastCores(io: std.Io) void {
    if (@import("builtin").os.tag != .linux) return;
    const linux = std.os.linux;
    var allowed = std.posix.sched_getaffinity(0) catch return;
    const word_bits = @bitSizeOf(usize);
    var top: [linux.CPU_SETSIZE * 8]u32 = @splat(0);
    var fastest: u32 = 0;
    var slowest: u32 = std.math.maxInt(u32);
    for (&top, 0..) |*khz, cpu| {
        if (allowed[cpu / word_bits] & (@as(usize, 1) << @intCast(cpu % word_bits)) == 0) continue;
        var path: [64]u8 = undefined;
        var text: [32]u8 = undefined;
        const name = std.fmt.bufPrint(&path, "/sys/devices/system/cpu/cpu{d}/cpufreq/cpuinfo_max_freq", .{cpu}) catch return;
        const read = std.Io.Dir.cwd().readFile(io, name, &text) catch return;
        khz.* = std.fmt.parseUnsigned(u32, std.mem.trim(u8, read, " \n"), 10) catch return;
        fastest = @max(fastest, khz.*);
        slowest = @min(slowest, khz.*);
    }
    if (fastest == slowest) return;
    var count: usize = 0;
    for (top, 0..) |khz, cpu| {
        if (khz == fastest) count += 1 else allowed[cpu / word_bits] &= ~(@as(usize, 1) << @intCast(cpu % word_bits));
    }
    linux.sched_setaffinity(0, &allowed) catch return;
    std.debug.print("pinned to the {d} logical CPUs with the top clock, {d} MHz (hybrid CPU)\n", .{ count, fastest / 1000 });
}

pub fn main(init: std.process.Init, args: []const [:0]const u8) !void {
    const options = try parse(args);
    // Before SDL and the driver start their threads, so they inherit the mask.
    pinToFastCores(init.io);
    try sdl_memory.install();
    var counter: counting.Counting = .{ .child = init.gpa };
    const a = counter.allocator();
    const renderer = try render.Renderer.offscreen(a, init.io);
    defer renderer.deinit();
    const adapter = renderer.adapter().?;
    const siege_renderer = try render.Renderer.onDevice(a, init.io, renderer.live.?.device);
    defer siege_renderer.deinit();
    const relay_rig = try replay.Rig.create(a, init.io, renderer, .relay);
    defer relay_rig.destroy();
    const siege_rig = try replay.Rig.create(a, init.io, siege_renderer, .siege);
    defer siege_rig.destroy();
    const material_renderer = try render.Renderer.onDevice(a, init.io, renderer.live.?.device);
    defer material_renderer.deinit();
    const material_rig = try replay.Rig.create(a, init.io, material_renderer, .siege);
    defer material_rig.destroy();
    try material_rig.useMaterials();
    const post_renderer = try render.Renderer.onDevice(a, init.io, renderer.live.?.device);
    defer post_renderer.deinit();
    const post_rig = try replay.Rig.create(a, init.io, post_renderer, .siege);
    defer post_rig.destroy();
    try post_rig.usePost();
    const lit_renderer = try render.Renderer.onDevice(a, init.io, renderer.live.?.device);
    defer lit_renderer.deinit();
    const lit_rig = try replay.Rig.create(a, init.io, lit_renderer, .siege);
    defer lit_rig.destroy();
    try lit_rig.useLights();
    const times = try init.gpa.alloc(u64, 5 * replay.max_frames);
    defer init.gpa.free(times);

    var failures: usize = 0;
    std.debug.print("adapter: {s}{s}\n", .{ adapter.name, if (adapter.software) " (software)" else "" });
    std.debug.print("samples: 1 (the host drawer has no MSAA), 600x960, CPU and GPU timed through the fence\n", .{});

    var relay_report: replay.Report = .{ .times = times[0..replay.max_frames] };
    var relay_probe: replay.Probe = .{ .zig = &counter };
    const relay_best = try measure(relay_rig, &relay_report, &relay_probe, .{
        .name = "relay",
        .driver = replay.relay,
        .state_hash = golden.relay.state_hash,
        .draw_hash = golden.relay.draw_hash,
    }, &failures);
    var siege_report: replay.Report = .{ .times = times[replay.max_frames..] };
    var siege_probe: replay.Probe = .{ .zig = &counter };
    const siege_best = try measure(siege_rig, &siege_report, &siege_probe, .{
        .name = "siege",
        .driver = replay.siege,
        .state_hash = golden.siege.state_hash,
        .draw_hash = golden.siege.draw_hash,
    }, &failures);

    var material_report: replay.Report = .{ .times = times[2 * replay.max_frames ..] };
    var material_probe: replay.Probe = .{ .zig = &counter };
    const material_best = try measure(material_rig, &material_report, &material_probe, .{
        .name = "siege (materials)",
        .driver = replay.siege,
        .state_hash = golden.siege_materials.state_hash,
        .draw_hash = golden.siege_materials.draw_hash,
    }, &failures);

    var post_report: replay.Report = .{ .times = times[3 * replay.max_frames ..] };
    var post_probe: replay.Probe = .{ .zig = &counter };
    const post_best = try measure(post_rig, &post_report, &post_probe, .{
        .name = "siege (post)",
        .driver = replay.siege,
        .state_hash = golden.siege_post.state_hash,
        .draw_hash = golden.siege_post.draw_hash,
    }, &failures);

    var lit_report: replay.Report = .{ .times = times[4 * replay.max_frames ..] };
    var lit_probe: replay.Probe = .{ .zig = &counter };
    const lit_best = try measure(lit_rig, &lit_report, &lit_probe, .{
        .name = "siege (lit)",
        .driver = replay.siege,
        .state_hash = golden.siege_lit.state_hash,
        .draw_hash = golden.siege_lit.draw_hash,
    }, &failures);

    failures += checkRelay(&relay_report);
    failures += require(lit_report.peak_vertices <= golden.siege_lit.max_vertices and lit_report.peak_draws <= golden.siege_lit.max_draws, "siege (lit) peak {d} vertices / {d} draws over the caps", .{ lit_report.peak_vertices, lit_report.peak_draws });
    failures += require(post_report.peak_vertices <= golden.siege_post.max_vertices and post_report.peak_draws <= golden.siege_post.max_draws, "siege (post) peak {d} vertices / {d} draws over the caps", .{ post_report.peak_vertices, post_report.peak_draws });
    failures += require(material_report.peak_vertices <= golden.siege_materials.max_vertices and material_report.peak_draws <= golden.siege_materials.max_draws, "siege (materials) peak {d} vertices / {d} draws over the caps", .{ material_report.peak_vertices, material_report.peak_draws });
    failures += checkSiege(&siege_report);
    printResult("relay", relay_report.frames, relay_best, &relay_report);
    printResult("siege", siege_report.frames, siege_best, &siege_report);
    printResult("siege (materials)", material_report.frames, material_best, &material_report);
    printResult("siege (post)", post_report.frames, post_best, &post_report);
    printResult("siege (lit)", lit_report.frames, lit_best, &lit_report);
    failures += printCounters("relay", &relay_report);
    failures += printCounters("siege", &siege_report);
    failures += printCounters("siege (materials)", &material_report);
    failures += printCounters("siege (post)", &post_report);
    failures += printCounters("siege (lit)", &lit_report);
    printOutcome(&relay_report, &siege_report);

    if (options.shot_dir) |dir| {
        try std.Io.Dir.cwd().createDirPath(init.io, dir);
        try replay.relay(relay_rig, &relay_report, .{ .shot_dir = dir });
        try replay.siege(siege_rig, &siege_report, .{ .shot_dir = dir });
        std.debug.print("screenshots: {s}/\n", .{dir});
    }

    var slug_buffer: [64]u8 = undefined;
    var path_buffer: [160]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "baselines/{s}.zon", .{slug(&slug_buffer, adapter.name)});
    const found: Baseline = .{ .adapter = adapter.name, .relay = relay_best, .siege = siege_best, .siege_materials = material_best, .siege_post = post_best, .siege_lit = lit_best };
    if (adapter.software) {
        std.debug.print("no timing gate: {s} is a software adapter; correctness only\n", .{adapter.name});
    } else if (options.record) {
        if (failures == 0) {
            try writeBaseline(init.io, path, found);
            std.debug.print("recorded {s}\n", .{path});
        } else {
            std.debug.print("not recording {s}: the run failed\n", .{path});
        }
    } else if (options.no_gate) {
        std.debug.print("no timing gate: --no-gate\n", .{});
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

const Game = struct {
    name: []const u8,
    driver: Driver,
    /// The headless goldens: the prime pass of the real path must reproduce them.
    state_hash: u64,
    draw_hash: u64,
};

/// Two prime passes (unmeasured; they hash every batched frame and must match the headless goldens), then the best of the
/// timed passes (each metric from its own best pass) under the allocation probe. `report` ends up holding the last
/// timed pass: its frames, outcome and peaks, not the best pass's.
fn measure(rig: *replay.Rig, report: *replay.Report, probe: *replay.Probe, game: Game, failures: *usize) !Timing {
    try game.driver(rig, report, .{ .hash = true });
    // SDL's Vulkan backend pools command buffers and grows each one's resource-tracking arrays (SDL_realloc) the first
    // time it records the busiest frame; which pooled buffer a frame gets is not fixed, so a second pass finds the rest.
    try game.driver(rig, report, .{ .hash = true });
    failures.* += require(report.state_hash == game.state_hash, "{s}: simulation hash 0x{x:0>16}, committed 0x{x:0>16}", .{ game.name, report.state_hash, game.state_hash });
    failures.* += require(report.draw_hash == game.draw_hash, "{s}: the real path batched differently from the headless one (frame hash 0x{x:0>16}, committed 0x{x:0>16})", .{ game.name, report.draw_hash, game.draw_hash });
    var best: ?Timing = null;
    var medians: [timed_passes]f64 = undefined;
    for (&medians) |*median| {
        try game.driver(rig, report, .{ .probe = probe });
        const summary = report.summary();
        median.* = summary.median;
        // Each metric takes its own best pass: a burst of load on the machine spoils the passes it touches, a real
        // regression spoils every pass.
        if (best) |*b| {
            b.median_ms = @min(b.median_ms, summary.median);
            b.p95_ms = @min(b.p95_ms, summary.p95);
        } else best = .{ .median_ms = summary.median, .p95_ms = summary.p95 };
    }
    std.debug.print("  {s}: pass medians (ms): {d:.3} {d:.3} {d:.3}; allocations in {d} measured frames: Zig {d}, SDL {d}, FreeType/HarfBuzz {d}\n", .{
        game.name, medians[0], medians[1], medians[2], timed_passes * report.frames, probe.zig_calls, probe.sdl_calls, probe.native_calls,
    });
    failures.* += require(probe.zig_calls == 0, "{s}: {d} Zig allocator calls inside measured frames (first in frame {?d})", .{ game.name, probe.zig_calls, probe.first_frame });
    failures.* += require(probe.sdl_calls == 0, "{s}: {d} SDL allocator calls inside measured frames (first in frame {?d})", .{ game.name, probe.sdl_calls, probe.first_frame });
    failures.* += require(probe.native_calls == 0, "{s}: {d} FreeType or HarfBuzz allocator calls inside measured frames", .{ game.name, probe.native_calls });
    return best.?;
}

fn printResult(name: []const u8, frames: usize, best: Timing, report: *replay.Report) void {
    // `report` holds the last timed pass; its p99 is printed next to the gated best-of-passes median and p95.
    const last = report.summary();
    std.debug.print("{s}: {d} frames, median {d:.3} ms, p95 {d:.3} ms, p99 {d:.3} ms (last pass); gated best of passes {d:.3} / {d:.3} ms; peak {d} vertices / {d} draws\n", .{
        name, frames, last.median, last.p95, last.p99, best.median_ms, best.p95_ms, report.peak_vertices, report.peak_draws,
    });
}

/// The drawer's counters of the last timed pass, from numbers the frames already returned: nothing in the timed
/// region reads or prints them. A GPU create or submit outside the frame boundary (docs/host.md "No GPU work
/// mid-frame") fails the run.
fn printCounters(name: []const u8, report: *const replay.Report) usize {
    const gpu = report.gpu;
    std.debug.print("{s} counters (last pass): peak {d} instances; {d} copies, {d} bytes to the GPU ({d} peak per frame); {d} texture bytes, {d} atlas pages; whole replay: {d} command buffers, {d} submits, {d} textures created ({d} bytes)\n", .{
        name, report.peak_instances, report.uploads, report.upload_bytes, report.peak_upload_bytes, report.resident_bytes, report.atlas_pages, gpu.command_buffers, gpu.submits, gpu.textures_created, gpu.texture_bytes_created,
    });
    return require(gpu.violations == 0, "{s}: {d} GPU creates or submits outside the frame boundary", .{ name, gpu.violations });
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
    var buffer: [1024]u8 = undefined;
    const text = try std.fmt.bufPrint(&buffer,
        \\// Written by `zig build bench -- --record` for this adapter. Median and p95 are milliseconds per frame, CPU
        \\// and GPU through the fence, best of {d} passes per metric. `zig build bench` fails 10% (plus 0.02 ms) above them.
        \\.{{
        \\    .adapter = "{f}",
        \\    .relay = .{{ .median_ms = {d:.4}, .p95_ms = {d:.4} }},
        \\    .siege = .{{ .median_ms = {d:.4}, .p95_ms = {d:.4} }},
        \\    .siege_materials = .{{ .median_ms = {d:.4}, .p95_ms = {d:.4} }},
        \\    .siege_post = .{{ .median_ms = {d:.4}, .p95_ms = {d:.4} }},
        \\    .siege_lit = .{{ .median_ms = {d:.4}, .p95_ms = {d:.4} }},
        \\}}
        \\
    , .{ timed_passes, std.zig.fmtString(baseline.adapter), baseline.relay.median_ms, baseline.relay.p95_ms, baseline.siege.median_ms, baseline.siege.p95_ms, baseline.siege_materials.?.median_ms, baseline.siege_materials.?.p95_ms, baseline.siege_post.?.median_ms, baseline.siege_post.?.p95_ms, baseline.siege_lit.?.median_ms, baseline.siege_lit.?.p95_ms });
    try std.Io.Dir.cwd().createDirPath(io, "baselines");
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = text });
}

fn compare(a: Allocator, io: std.Io, path: []const u8, found: Baseline) !usize {
    const source = std.Io.Dir.cwd().readFileAllocOptions(io, path, a, .limited(64 * 1024), .of(u8), 0) catch |failure| switch (failure) {
        error.FileNotFound => {
            std.debug.print("FAIL no baseline for this adapter ({s}); run `zig build bench -- --record` to create one, or pass --no-gate for a run with no timing gate\n", .{path});
            return 1;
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
    if (!std.mem.eql(u8, baseline.adapter, found.adapter)) {
        std.debug.print("FAIL {s} was recorded on \"{s}\", not on this adapter (\"{s}\"); record this adapter's own baseline with --record\n", .{ path, baseline.adapter, found.adapter });
        return 1;
    }
    var failures: usize = 0;
    var rows: [5]struct { []const u8, Timing, Timing } = .{
        .{ "relay", baseline.relay, found.relay },
        .{ "siege", baseline.siege, found.siege },
        undefined,
        undefined,
        undefined,
    };
    var row_count: usize = 2;
    if (baseline.siege_materials) |base| {
        rows[row_count] = .{ "siege (materials)", base, found.siege_materials.? };
        row_count += 1;
    }
    if (baseline.siege_post) |base| {
        rows[row_count] = .{ "siege (post)", base, found.siege_post.? };
        row_count += 1;
    }
    if (baseline.siege_lit) |base| {
        rows[row_count] = .{ "siege (lit)", base, found.siege_lit.? };
        row_count += 1;
    }
    for (rows[0..row_count]) |row| {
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

test "long adapter names are cut and keep a hash of the whole name" {
    var buffer: [24]u8 = undefined;
    const a = slug(&buffer, "NVIDIA GeForce RTX 3060 Laptop GPU with extra marketing");
    try std.testing.expect(a.len <= buffer.len);
    try std.testing.expectEqualStrings("nvidia-geforce", a[0..14]);
    var other: [24]u8 = undefined;
    const b = slug(&other, "NVIDIA GeForce RTX 3060 Laptop GPU with extra marketing 2");
    try std.testing.expect(!std.mem.eql(u8, a, b));
    var roomy: [64]u8 = undefined;
    try std.testing.expectEqualStrings("nvidia-geforce-rtx-3060", slug(&roomy, "NVIDIA GeForce RTX 3060"));
}

test "a pass is slower only past ten percent plus the slack" {
    try std.testing.expect(!exceeds(0.2, 0.2));
    try std.testing.expect(!exceeds(0.2399, 0.2));
    try std.testing.expect(exceeds(0.2501, 0.2));
}
