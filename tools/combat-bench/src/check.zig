//! `zig build check`: the headless gate. Both replays run through simulation, HUD update, layout, draw-list emission and
//! the host drawer's CPU-side batching, with no GPU and no window. It fails on a moved outcome or hash, on any
//! allocation inside a measured frame, and on a peak vertex or draw count above its committed cap. It prints CPU time
//! per frame but never gates on it.
const std = @import("std");
const replay = @import("replay.zig");
const golden = @import("golden.zig");
const render = @import("render.zig");
const counting = @import("counting.zig");

var failures: usize = 0;

fn expect(ok: bool, comptime fmt: []const u8, args: anytype) void {
    if (ok) return;
    failures += 1;
    std.debug.print("FAIL " ++ fmt ++ "\n", args);
}

fn same(name: []const u8, got: anytype, want: @TypeOf(got)) void {
    expect(got == want, "{s}: got {d}, committed {d}", .{ name, got, want });
}

fn sameHash(name: []const u8, got: u64, want: u64) void {
    expect(got == want, "{s}: got 0x{x:0>16}, committed 0x{x:0>16}", .{ name, got, want });
}

fn caps(name: []const u8, report: *const replay.Report, max_vertices: usize, max_draws: usize) void {
    expect(report.peak_vertices <= max_vertices, "{s}: peak {d} vertices over the cap {d}", .{ name, report.peak_vertices, max_vertices });
    expect(report.peak_draws <= max_draws, "{s}: peak {d} draw calls over the cap {d}", .{ name, report.peak_draws, max_draws });
}

fn allocations(name: []const u8, probe: *const replay.Probe) void {
    expect(probe.zig_calls == 0, "{s}: {d} allocator calls inside measured frames (first in frame {?d})", .{ name, probe.zig_calls, probe.first_frame });
    expect(probe.native_calls == 0, "{s}: {d} FreeType allocator calls inside measured frames", .{ name, probe.native_calls });
}

pub fn main(init: std.process.Init) !void {
    var counter: counting.Counting = .{ .child = init.gpa };
    const a = counter.allocator();
    const relay_renderer = try render.Renderer.headless(a, init.io);
    defer relay_renderer.deinit();
    const siege_renderer = try render.Renderer.headless(a, init.io);
    defer siege_renderer.deinit();
    const relay_rig = try replay.Rig.create(a, init.io, relay_renderer, .relay);
    defer relay_rig.destroy();
    const siege_rig = try replay.Rig.create(a, init.io, siege_renderer, .siege);
    defer siege_rig.destroy();
    const times = try init.gpa.alloc(u64, replay.max_frames);
    defer init.gpa.free(times);
    var report: replay.Report = .{ .times = times };

    // Each replay runs twice. The first pass is the warm-up: it rasterizes every glyph the HUD will show, fills the
    // word cache and grows every scratch list to its working size. The second pass is the gate: the same frames in
    // steady state, with allocation counted around each one, and the same hashes as the first.
    try replay.relay(relay_rig, &report, .{ .hash = true });
    const warm_relay = report;
    var probe: replay.Probe = .{ .zig = &counter };
    try replay.relay(relay_rig, &report, .{ .probe = &probe, .hash = true });
    sameHash("relay state hash, warm-up pass", warm_relay.state_hash, report.state_hash);
    sameHash("relay draw hash, warm-up pass", warm_relay.draw_hash, report.draw_hash);
    const relay_outcome = report.outcome.relay;
    const g = golden.relay;
    same("relay frames", report.frames, g.frames);
    expect(relay_outcome.victory, "relay: not a victory", .{});
    same("relay hp", relay_outcome.hp, g.hp);
    same("relay wave", relay_outcome.wave, g.wave);
    sameHash("relay state hash", report.state_hash, g.state_hash);
    sameHash("relay draw hash", report.draw_hash, g.draw_hash);
    caps("relay", &report, g.max_vertices, g.max_draws);
    allocations("relay", &probe);
    const relay_time = report.summary();
    std.debug.print("relay: {d} frames, victory, {d} HP left; CPU median {d:.3} ms, p95 {d:.3} ms; peak {d} vertices / {d} draws; state 0x{x:0>16}, draws 0x{x:0>16}; allocator calls {d}, FreeType {d}\n", .{
        report.frames,     relay_outcome.hp,  relay_time.median, relay_time.p95,  report.peak_vertices,
        report.peak_draws, report.state_hash, report.draw_hash,  probe.zig_calls, probe.native_calls,
    });

    try replay.siege(siege_rig, &report, .{ .hash = true });
    const warm_siege = report;
    probe = .{ .zig = &counter };
    try replay.siege(siege_rig, &report, .{ .probe = &probe, .hash = true });
    sameHash("siege state hash, warm-up pass", warm_siege.state_hash, report.state_hash);
    sameHash("siege draw hash, warm-up pass", warm_siege.draw_hash, report.draw_hash);
    const s = report.outcome.siege;
    const w = golden.siege;
    same("siege frames", report.frames, w.frames);
    same("siege launched", s.stats.launched, w.launched);
    same("siege kills", s.stats.kills, w.kills);
    same("siege chains", s.stats.chains, w.chains);
    same("siege shatters", s.stats.shatters, w.shatters);
    same("siege reflections", s.stats.reflects, w.reflects);
    same("siege dropped", s.stats.dropped, w.dropped);
    same("siege shard hits", s.stats.shard_hits, w.shard_hits);
    same("siege core hits", s.stats.core_hits, w.core_hits);
    same("siege core hp", s.hp, w.hp);
    same("siege peak enemies", s.stats.peak_enemies, w.peak_enemies);
    same("siege peak projectiles", s.peak_shots, w.peak_shots);
    same("siege peak effects", s.peak_effects, w.peak_effects);
    same("siege crossfire tick", s.crossfire_tick, w.crossfire_tick);
    same("siege reaction tick", s.reaction_tick, w.reaction_tick);
    sameHash("siege state hash", report.state_hash, w.state_hash);
    sameHash("siege draw hash", report.draw_hash, w.draw_hash);
    caps("siege", &report, w.max_vertices, w.max_draws);
    allocations("siege", &probe);
    const siege_time = report.summary();
    std.debug.print("siege: {d} frames, CPU median {d:.3} ms, p95 {d:.3} ms, p99 {d:.3} ms; peak {d} enemies / {d} projectiles / {d} effects / {d} vertices / {d} draws; crossfire tick {d}, reaction tick {d}\n", .{
        report.frames,  siege_time.median,    siege_time.p95,    siege_time.p99,   s.stats.peak_enemies, s.peak_shots,
        s.peak_effects, report.peak_vertices, report.peak_draws, s.crossfire_tick, s.reaction_tick,
    });
    std.debug.print("siege: {d} launched, {d} kills, {d} chains, {d} shatters, {d} reflections, {d} dropped, {d} shard hits, {d} core hits; core {d} HP; state 0x{x:0>16}, draws 0x{x:0>16}; allocator calls {d}, FreeType {d}\n", .{
        s.stats.launched,  s.stats.kills, s.stats.chains,    s.stats.shatters, s.stats.reflects, s.stats.dropped,    s.stats.shard_hits,
        s.stats.core_hits, s.hp,          report.state_hash, report.draw_hash, probe.zig_calls,  probe.native_calls,
    });

    if (failures != 0) {
        std.debug.print("combat-bench check: {d} failure(s)\n", .{failures});
        std.process.exit(1);
    }
    std.debug.print("combat-bench check: ok\n", .{});
}
