//! `zig build check`: the headless gate. Both replays run through simulation, HUD update, layout, draw-list emission and
//! the host drawer's CPU-side batching, with no GPU and no window. It fails on a moved outcome or hash, on any
//! allocation inside a measured frame, and on a peak vertex or draw count above its committed cap. It prints CPU time
//! per frame but never gates on it.
const std = @import("std");
const replay = @import("replay.zig");
const golden = @import("golden.zig");
const render = @import("render.zig");
const counting = @import("counting.zig");
const sdl_memory = @import("sdl_memory.zig");
const host = @import("gk_host");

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
    expect(probe.sdl_calls == 0, "{s}: {d} SDL allocator calls inside measured frames (first in frame {?d})", .{ name, probe.sdl_calls, probe.first_frame });
    expect(probe.native_calls == 0, "{s}: {d} FreeType or HarfBuzz allocator calls inside measured frames", .{ name, probe.native_calls });
}

/// What the warm-up pass allocated: the Zig allocator, and FreeType and HarfBuzz.
const Warm = struct { calls: usize, bytes: usize, native: usize };

/// The warm-up pass is the same replay as the gate pass, so growth that never stops would hide there. Its allocation is
/// capped by the committed ceilings instead.
fn warmUp(counter: *const counting.Counting, driver: anytype, rig: *replay.Rig, report: *replay.Report) !Warm {
    const calls = counter.calls;
    const bytes = counter.bytes;
    host.text.native_alloc.start();
    errdefer _ = host.text.native_alloc.stop();
    try driver(rig, report, .{ .hash = true });
    const native = host.text.native_alloc.stop();
    return .{ .calls = counter.calls - calls, .bytes = counter.bytes - bytes, .native = native.calls };
}

/// Where a failed warm-up ceiling is changed.
const ceilings_file = "tools/combat-bench/src/warm_ceilings.zon";

fn warmCaps(name: []const u8, warm: Warm, max_calls: usize, max_bytes: usize, max_native: usize) void {
    expect(warm.calls <= max_calls, "{s}: warm-up made {d} allocator calls, ceiling {d} (change it in " ++ ceilings_file ++ ")", .{ name, warm.calls, max_calls });
    expect(warm.bytes <= max_bytes, "{s}: warm-up allocated {d} bytes, ceiling {d} (change it in " ++ ceilings_file ++ ")", .{ name, warm.bytes, max_bytes });
    expect(warm.native <= max_native, "{s}: warm-up made {d} FreeType or HarfBuzz allocator calls, ceiling {d} (change it in " ++ ceilings_file ++ ")", .{ name, warm.native, max_native });
}

pub fn main(init: std.process.Init) !void {
    try sdl_memory.install();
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
    const material_renderer = try render.Renderer.headless(a, init.io);
    defer material_renderer.deinit();
    const material_rig = try replay.Rig.create(a, init.io, material_renderer, .siege);
    defer material_rig.destroy();
    try material_rig.useMaterials();
    const post_renderer = try render.Renderer.headless(a, init.io);
    defer post_renderer.deinit();
    const post_rig = try replay.Rig.create(a, init.io, post_renderer, .siege);
    defer post_rig.destroy();
    try post_rig.usePost();
    const lit_renderer = try render.Renderer.headless(a, init.io);
    defer lit_renderer.deinit();
    const lit_rig = try replay.Rig.create(a, init.io, lit_renderer, .siege);
    defer lit_rig.destroy();
    try lit_rig.useLights();
    const times = try init.gpa.alloc(u64, replay.max_frames);
    defer init.gpa.free(times);
    var report: replay.Report = .{ .times = times };

    // Each replay runs twice. The first pass is the warm-up: it rasterizes every glyph the HUD will show, fills the
    // word cache and grows every scratch list to its working size. The second pass is the gate: the same frames in
    // steady state, with allocation counted around each one, and the same hashes as the first.
    const relay_warm = try warmUp(&counter, replay.relay, relay_rig, &report);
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
    warmCaps("relay", relay_warm, g.max_warm_calls, g.max_warm_bytes, g.max_warm_native);
    const relay_time = report.summary();
    std.debug.print("relay: {d} frames, victory, {d} HP left; CPU median {d:.3} ms, p95 {d:.3} ms; peak {d} vertices / {d} draws / {d} instances; state 0x{x:0>16}, draws 0x{x:0>16}; allocator calls {d}, SDL {d}, FreeType/HarfBuzz {d}; warm-up {d} calls / {d} bytes / {d} FreeType\n", .{
        report.frames,     relay_outcome.hp,  relay_time.median, relay_time.p95,   report.peak_vertices,
        report.peak_draws, report.peak_instances, report.state_hash, report.draw_hash,  probe.zig_calls,  probe.sdl_calls,
        probe.native_calls, relay_warm.calls, relay_warm.bytes,  relay_warm.native,
    });

    const siege_warm = try warmUp(&counter, replay.siege, siege_rig, &report);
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
    warmCaps("siege", siege_warm, w.max_warm_calls, w.max_warm_bytes, w.max_warm_native);
    const siege_time = report.summary();
    std.debug.print("siege: {d} frames, CPU median {d:.3} ms, p95 {d:.3} ms, p99 {d:.3} ms; peak {d} enemies / {d} projectiles / {d} effects / {d} vertices / {d} draws / {d} instances; crossfire tick {d}, reaction tick {d}\n", .{
        report.frames,  siege_time.median,    siege_time.p95,    siege_time.p99,   s.stats.peak_enemies, s.peak_shots,
        s.peak_effects, report.peak_vertices, report.peak_draws, report.peak_instances, s.crossfire_tick, s.reaction_tick,
    });
    std.debug.print("siege: {d} launched, {d} kills, {d} chains, {d} shatters, {d} reflections, {d} dropped, {d} shard hits, {d} core hits; core {d} HP; state 0x{x:0>16}, draws 0x{x:0>16}; allocator calls {d}, SDL {d}, FreeType/HarfBuzz {d}; warm-up {d} calls / {d} bytes / {d} FreeType\n", .{
        s.stats.launched,  s.stats.kills,      s.stats.chains,    s.stats.shatters, s.stats.reflects, s.stats.dropped,   s.stats.shard_hits,
        s.stats.core_hits, s.hp,               report.state_hash, report.draw_hash, probe.zig_calls,  probe.sdl_calls,   probe.native_calls,
        siege_warm.calls,  siege_warm.bytes,   siege_warm.native,
    });

    // The same siege drawn with materials: the simulation must not move, the batched frame is its own golden.
    const material_warm = try warmUp(&counter, replay.siege, material_rig, &report);
    probe = .{ .zig = &counter };
    try replay.siege(material_rig, &report, .{ .probe = &probe, .hash = true });
    const m = golden.siege_materials;
    sameHash("siege (materials) state hash", report.state_hash, m.state_hash);
    sameHash("siege (materials) draw hash", report.draw_hash, m.draw_hash);
    caps("siege (materials)", &report, m.max_vertices, m.max_draws);
    allocations("siege (materials)", &probe);
    warmCaps("siege (materials)", material_warm, golden.siege.max_warm_calls, golden.siege.max_warm_bytes, golden.siege.max_warm_native);
    std.debug.print("siege (materials): peak {d} vertices / {d} draws / {d} instances; draws 0x{x:0>16}; allocator calls {d}, SDL {d}\n", .{
        report.peak_vertices, report.peak_draws, report.peak_instances, report.draw_hash, probe.zig_calls, probe.sdl_calls,
    });

    // The same siege through the post chain: the simulation must not move, the frame is its own golden.
    const post_warm = try warmUp(&counter, replay.siege, post_rig, &report);
    probe = .{ .zig = &counter };
    try replay.siege(post_rig, &report, .{ .probe = &probe, .hash = true });
    const p = golden.siege_post;
    sameHash("siege (post) state hash", report.state_hash, p.state_hash);
    sameHash("siege (post) draw hash", report.draw_hash, p.draw_hash);
    caps("siege (post)", &report, p.max_vertices, p.max_draws);
    allocations("siege (post)", &probe);
    warmCaps("siege (post)", post_warm, golden.siege.max_warm_calls, golden.siege.max_warm_bytes, golden.siege.max_warm_native);
    std.debug.print("siege (post): peak {d} vertices / {d} draws / {d} instances; draws 0x{x:0>16}; allocator calls {d}, SDL {d}\n", .{
        report.peak_vertices, report.peak_draws, report.peak_instances, report.draw_hash, probe.zig_calls, probe.sdl_calls,
    });

    // The siege at night: the simulation must not move, the lit frame is its own golden.
    const lit_warm = try warmUp(&counter, replay.siege, lit_rig, &report);
    probe = .{ .zig = &counter };
    try replay.siege(lit_rig, &report, .{ .probe = &probe, .hash = true });
    const l = golden.siege_lit;
    sameHash("siege (lit) state hash", report.state_hash, l.state_hash);
    sameHash("siege (lit) draw hash", report.draw_hash, l.draw_hash);
    caps("siege (lit)", &report, l.max_vertices, l.max_draws);
    allocations("siege (lit)", &probe);
    warmCaps("siege (lit)", lit_warm, golden.siege.max_warm_calls, golden.siege.max_warm_bytes, golden.siege.max_warm_native);
    std.debug.print("siege (lit): peak {d} vertices / {d} draws / {d} instances; draws 0x{x:0>16}; allocator calls {d}, SDL {d}\n", .{
        report.peak_vertices, report.peak_draws, report.peak_instances, report.draw_hash, probe.zig_calls, probe.sdl_calls,
    });

    if (failures != 0) {
        std.debug.print("combat-bench check: {d} failure(s)\n", .{failures});
        std.process.exit(1);
    }
    std.debug.print("combat-bench check: ok\n", .{});
}
