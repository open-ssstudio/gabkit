//! The two scripted replays the gate runs: the Sunward Relay battle and the 480-enemy siege. One driver serves the
//! headless check and the GPU bench, so both measure the same frames; only the renderer behind them differs.
const std = @import("std");
const host = @import("gk_host");
const sdl = host.sdl;
const rules = @import("combat.zig");
const model = @import("siege.zig");
const graphics = @import("draw.zig");
const render = @import("render.zig");
const counting = @import("counting.zig");
const sdl_memory = @import("sdl_memory.zig");
const Scene = @import("scene.zig").Scene;
const Hud = @import("hud.zig").Hud;
const siege_view = @import("siege_view.zig");
const Allocator = std.mem.Allocator;

pub const relay_warmup = 30;
pub const siege_warmup = 90;
pub const max_frames = 1800;

pub const Kind = enum { relay, siege };

/// Everything one replay touches: the world recorder, its HUD screen and its renderer. A rig owns one text engine,
/// and a drawer keeps one glyph atlas, so the two games must not share a renderer: give each rig its own.
pub const Rig = struct {
    a: Allocator,
    renderer: *render.Renderer,
    draw: graphics.Draw,
    hud: *Hud = undefined,
    siege: *siege_view.View = undefined,
    kind: Kind,

    pub fn create(a: Allocator, io: std.Io, renderer: *render.Renderer, kind: Kind) !*Rig {
        const self = try a.create(Rig);
        errdefer a.destroy(self);
        self.a = a;
        self.renderer = renderer;
        self.kind = kind;
        self.draw = try .init(a);
        errdefer self.draw.deinit();
        for (graphics.art_paths, 0..) |path, i| self.draw.bind(@fromBackingInt(@intCast(i)), try renderer.load(path));
        self.draw.bindSolid(try renderer.load("assets/hud/solid.png"));
        switch (kind) {
            .relay => self.hud = try Hud.create(a, io, renderer.hudTextures()),
            .siege => self.siege = try siege_view.View.create(a, io, renderer.hudTextures()),
        }
        return self;
    }

    /// The siege draws its enemies with materials (flash, chill and charge) instead of colour tints.
    pub fn useMaterials(self: *Rig) !void {
        try self.renderer.enableMaterials();
        self.draw.materials = .init();
    }

    /// The siege draws its field through the post chain at the medium tier; the HUD goes over it, uncached and crisp.
    pub fn usePost(self: *Rig) !void {
        try self.renderer.enablePost(.medium);
        // A 16 x 16 x 16 strip LUT with a mild warm grade.
        var lut: [16 * 16 * 16 * 4]u8 = undefined;
        for (0..16) |g| for (0..256) |x| {
            const rgb = [3]f32{ @as(f32, @floatFromInt(x % 16)) / 15, @as(f32, @floatFromInt(g)) / 15, @as(f32, @floatFromInt(x / 16)) / 15 };
            const tinted = [3]f32{ rgb[0] * 1.04 + 0.01, rgb[1], rgb[2] * 0.94 };
            for (tinted, 0..) |v, k| lut[(g * 256 + x) * 4 + k] = @intFromFloat(@round(std.math.clamp(v, 0, 1) * 255));
            lut[(g * 256 + x) * 4 + 3] = 255;
        };
        self.draw.post = try self.renderer.loadRgba(&lut, 256, 16);
    }

    /// The siege at night: the field lit by the core's lantern, the shots and the struck enemies, at the medium tier (R4).
    pub fn useLights(self: *Rig) !void {
        try self.renderer.enableLighting(.medium);
        self.draw.lit = true;
    }

    pub fn destroy(self: *Rig) void {
        const a = self.a;
        switch (self.kind) {
            .relay => self.hud.destroy(),
            .siege => self.siege.destroy(),
        }
        self.draw.deinit();
        a.destroy(self);
    }
};

/// What a measured frame is checked for. Allocation is counted around each frame, never around the replay.
pub const Probe = struct {
    zig: *counting.Counting,
    /// Calls made inside measured frames: the Zig allocator, SDL's allocator (hooked by `sdl_memory`) and FreeType and
    /// HarfBuzz (counted around the whole measured loop, so they carry no frame number).
    zig_calls: usize = 0,
    sdl_calls: usize = 0,
    native_calls: usize = 0,
    first_frame: ?usize = null,
    mark_zig: usize = 0,
    mark_sdl: usize = 0,

    fn begin(self: *Probe) void {
        self.mark_zig = self.zig.calls;
        self.mark_sdl = sdl_memory.calls();
    }

    fn end(self: *Probe, frame: usize) void {
        const zig_delta = self.zig.calls - self.mark_zig;
        const sdl_delta = sdl_memory.calls() - self.mark_sdl;
        self.zig_calls += zig_delta;
        self.sdl_calls += sdl_delta;
        if ((zig_delta != 0 or sdl_delta != 0) and self.first_frame == null) self.first_frame = frame;
    }
};

pub const Options = struct {
    probe: ?*Probe = null,
    /// Fold the simulation and the host's batched frame (`Drawer.frameDigest`, draw and quad counts) into the replay
    /// hashes: the determinism gate, and the proof that the GPU path batches what the headless path does.
    hash: bool = false,
    /// Write the PNG screenshots here (GPU only; the files are written outside the timed region).
    shot_dir: ?[]const u8 = null,
};

pub const Report = struct {
    frames: usize = 0,
    /// Nanoseconds per measured frame, in replay order until `summary` sorts them.
    times: []u64,
    peak_vertices: usize = 0,
    peak_draws: usize = 0,
    /// Per-frame GPU-side counters from the drawer (zero on the headless path, which has no GPU): sprite and particle
    /// instances, bytes copied to the GPU, copies, and the texture memory the drawer holds at the end.
    peak_instances: usize = 0,
    peak_upload_bytes: u64 = 0,
    upload_bytes: u64 = 0,
    uploads: u64 = 0,
    resident_bytes: u64 = 0,
    atlas_pages: usize = 0,
    /// Command buffers, submits, textures created and frame-boundary violations over the whole replay.
    gpu: host.gpu.GpuCounters = .{},
    state_hash: u64 = 0,
    draw_hash: u64 = 0,
    outcome: Outcome = .{ .relay = .{} },

    pub const Outcome = union(enum) { relay: Relay, siege: Siege };
    pub const Relay = struct { victory: bool = false, hp: u16 = 0, wave: u8 = 0 };
    pub const Siege = struct {
        stats: model.Stats = .{},
        hp: u16 = 0,
        peak_shots: usize = 0,
        peak_effects: usize = 0,
        crossfire_tick: u32 = 0,
        reaction_tick: u32 = 0,
    };

    pub const Summary = struct { median: f64, p95: f64, p99: f64 };

    pub fn summary(self: *Report) Summary {
        const t = self.times[0..self.frames];
        std.mem.sort(u64, t, {}, std.sort.asc(u64));
        const n = t.len;
        const ms = std.time.ns_per_ms;
        return .{
            .median = (graphics.num(t[(n - 1) / 2]) + graphics.num(t[n / 2])) / (2 * ms),
            .p95 = graphics.num(t[(n * 95 + 99) / 100 - 1]) / ms,
            .p99 = graphics.num(t[(n * 99 + 99) / 100 - 1]) / ms,
        };
    }
};

fn now() u64 {
    return sdl.SDL_GetTicksNS();
}

const Hasher = struct {
    state: std.hash.Fnv1a_64 = .init(),

    fn add(self: *Hasher, value: anytype) void {
        const T = @TypeOf(value);
        const bits: u64 = switch (@typeInfo(T)) {
            .float => @as(u32, @bitCast(@as(f32, value))),
            .@"enum" => @backingInt(value),
            .bool => @intFromBool(value),
            else => value,
        };
        var bytes: [8]u8 = undefined;
        std.mem.writeInt(u64, &bytes, bits, .little);
        self.state.update(&bytes);
    }
};

const Run = struct {
    report: *Report,
    options: Options,
    state: Hasher = .{},
    drawn: Hasher = .{},
    gpu_start: host.gpu.GpuCounters = .{},

    /// Called after the frame's clock stopped: the digest walks the batch and is not part of the measured time.
    fn frame(self: *Run, rig: *const Rig, stats: render.Stats, elapsed: u64) void {
        const r = self.report;
        r.times[r.frames] = elapsed;
        r.frames += 1;
        r.peak_vertices = @max(r.peak_vertices, stats.vertices);
        r.peak_draws = @max(r.peak_draws, stats.draws);
        // Plain integer arithmetic on the numbers `render` returned: nothing here allocates or touches the GPU.
        r.peak_instances = @max(r.peak_instances, stats.instances);
        r.peak_upload_bytes = @max(r.peak_upload_bytes, stats.upload_bytes);
        r.upload_bytes += stats.upload_bytes;
        r.uploads += stats.uploads;
        r.resident_bytes = stats.texture_bytes_resident;
        r.atlas_pages = stats.atlas_pages;
        if (self.options.hash) {
            self.drawn.add(stats.quads);
            self.drawn.add(stats.draws);
            self.drawn.add(rig.renderer.frameDigest());
        }
    }

    fn finish(self: *Run) void {
        self.report.state_hash = self.state.state.final();
        self.report.draw_hash = self.drawn.state.final();
        const now_counters = host.gpu.gpu_counters.*;
        const g = &self.report.gpu;
        g.command_buffers = now_counters.command_buffers - self.gpu_start.command_buffers;
        g.submits = now_counters.submits - self.gpu_start.submits;
        g.textures_created = now_counters.textures_created - self.gpu_start.textures_created;
        g.texture_bytes_created = now_counters.texture_bytes_created - self.gpu_start.texture_bytes_created;
        g.violations = now_counters.violations - self.gpu_start.violations;
    }

    fn shot(self: *Run, rig: *Rig, name: []const u8) !void {
        const dir = self.options.shot_dir orelse return;
        var buffer: [512]u8 = undefined;
        const path = try std.fmt.bufPrintSentinel(&buffer, "{s}/{s}.png", .{ dir, name }, 0);
        try rig.renderer.shot(path);
    }
};

/// The build step runs with the host's compose window open, as `Game.frame` does, so a GPU create or submit in it is
/// counted as a violation (the gate in `bench.zig`) and a texture load defers to the frame boundary. `render` is the
/// boundary: the drawer closes the window itself on `present`, here it is closed explicitly.
fn drawRelay(rig: *Rig, scene: *const Scene) !render.Stats {
    host.gpu.Guard.compose_open = true;
    const frame = rig.hud.frame(scene, &rig.draw) catch |err| {
        host.gpu.Guard.compose_open = false;
        return err;
    };
    host.gpu.Guard.compose_open = false;
    return rig.renderer.render(frame);
}

fn drawSiege(rig: *Rig, session: *const siege_view.Session) !render.Stats {
    host.gpu.Guard.compose_open = true;
    const frame = rig.siege.frame(session, &rig.draw) catch |err| {
        host.gpu.Guard.compose_open = false;
        return err;
    };
    host.gpu.Guard.compose_open = false;
    return rig.renderer.render(frame);
}

/// The Sunward Relay: a warm-up on the loadout screen, then the battle from "Start relay" to the result.
pub fn relay(rig: *Rig, report: *Report, options: Options) !void {
    report.* = .{ .times = report.times, .outcome = .{ .relay = .{} } };
    var run: Run = .{ .report = report, .options = options, .gpu_start = host.gpu.gpu_counters.* };
    var scene: Scene = .{};
    for (0..relay_warmup) |_| _ = try drawRelay(rig, &scene);
    try run.shot(rig, "relay-01-loadout");
    if (!scene.battle.start()) return error.BattleCouldNotStart;

    var impact = false;
    var boss = false;
    var native_started = false;
    if (options.probe != null) {
        host.text.native_alloc.start();
        native_started = true;
    }
    defer if (native_started) {
        const counts = host.text.native_alloc.stop();
        options.probe.?.native_calls += counts.calls;
    };
    while (report.frames < report.times.len) {
        if (options.probe) |probe| probe.begin();
        const start = now();
        scene.advance();
        const stats = try drawRelay(rig, &scene);
        const elapsed = now() - start;
        if (options.probe) |probe| probe.end(report.frames);
        run.frame(rig, stats, elapsed);
        if (options.hash) hashRelay(&run.state, &scene.battle);

        if (!impact and scene.last_hit != null and scene.clock - scene.last_hit.? == 5) {
            try run.shot(rig, "relay-02-impact");
            impact = true;
        }
        if (!boss and scene.boss_hit != null and scene.clock - scene.boss_hit.? == 5) {
            try run.shot(rig, "relay-03-boss");
            boss = true;
        }
        if (scene.battle.phase == .victory or scene.battle.phase == .defeat) break;
    }
    run.finish();
    report.outcome = .{ .relay = .{ .victory = scene.battle.phase == .victory, .hp = scene.battle.hp, .wave = scene.battle.wave } };
    if (!impact or !boss) return error.IncompleteReplay;
    if (options.shot_dir != null) {
        for (0..36) |_| scene.advance();
        _ = try drawRelay(rig, &scene);
        try run.shot(rig, "relay-04-result");
    }
}

fn hashRelay(hasher: *Hasher, battle: *const rules.Battle) void {
    hasher.add(battle.tick);
    hasher.add(battle.hp);
    hasher.add(battle.shield);
    hasher.add(battle.wave);
    hasher.add(battle.phase);
    for (battle.enemies) |enemy| hasher.add(enemy.hp);
}

/// The 480-enemy siege: a warm-up on a running session, then the whole 1200 ticks from a fresh one.
pub fn siege(rig: *Rig, report: *Report, options: Options) !void {
    report.* = .{ .times = report.times, .outcome = .{ .siege = .{} } };
    var run: Run = .{ .report = report, .options = options, .gpu_start = host.gpu.gpu_counters.* };
    var session = siege_view.Session.init();
    _ = try drawSiege(rig, &session);
    try run.shot(rig, "siege-01-prepare");
    session.running = true;
    for (0..siege_warmup) |_| {
        session.advance();
        _ = try drawSiege(rig, &session);
    }
    session = siege_view.Session.init();
    session.running = true;

    var out: Report.Siege = .{};
    var reaction_score: usize = 0;
    var native_started = false;
    if (options.probe != null) {
        host.text.native_alloc.start();
        native_started = true;
    }
    defer if (native_started) {
        const counts = host.text.native_alloc.stop();
        options.probe.?.native_calls += counts.calls;
    };
    while (!session.complete() and report.frames < report.times.len) {
        if (options.probe) |probe| probe.begin();
        const start = now();
        session.advance();
        const stats = try drawSiege(rig, &session);
        const elapsed = now() - start;
        if (options.probe) |probe| probe.end(report.frames);
        run.frame(rig, stats, elapsed);

        const battle = &session.battle;
        const shot_count = battle.liveShots().len;
        const effect_count = battle.liveEffects().len;
        if (shot_count > out.peak_shots) {
            out.peak_shots = shot_count;
            out.crossfire_tick = battle.tick;
        }
        out.peak_effects = @max(out.peak_effects, effect_count);
        var reactions: std.EnumSet(model.EffectKind) = .empty;
        for (battle.liveEffects()) |effect| reactions.insert(effect.kind);
        reactions.remove(.blast);
        const score = reactions.count() * (model.max_effects + 1) + effect_count;
        if (score > reaction_score) {
            reaction_score = score;
            out.reaction_tick = battle.tick;
        }
        if (options.hash) hashSiege(&run.state, battle);
    }
    run.finish();
    out.stats = session.battle.stats;
    out.hp = session.battle.hp;
    report.outcome = .{ .siege = out };
    if (report.frames == 0 or out.crossfire_tick == 0 or out.reaction_tick == 0) return error.EmptySiegeReplay;

    if (options.shot_dir != null) {
        _ = try drawSiege(rig, &session);
        try run.shot(rig, "siege-04-result");
        const shots_first = out.crossfire_tick <= out.reaction_tick;
        session = siege_view.Session.init();
        session.running = true;
        try seek(rig, &run, &session, @min(out.crossfire_tick, out.reaction_tick), if (shots_first) "siege-02-crossfire" else "siege-03-reactions");
        try seek(rig, &run, &session, @max(out.crossfire_tick, out.reaction_tick), if (shots_first) "siege-03-reactions" else "siege-02-crossfire");
    }
}

fn seek(rig: *Rig, run: *Run, session: *siege_view.Session, target: u32, name: []const u8) !void {
    while (session.battle.tick < target and !session.complete()) session.advance();
    if (session.battle.tick != target) return error.SiegeReplayDiverged;
    _ = try drawSiege(rig, session);
    try run.shot(rig, name);
}

fn hashSiege(hasher: *Hasher, battle: *const model.Siege) void {
    hasher.add(battle.tick);
    hasher.add(battle.hp);
    hasher.add(battle.ward);
    for (battle.liveEnemies()) |enemy| {
        hasher.add(enemy.pos.x);
        hasher.add(enemy.pos.y);
        hasher.add(enemy.hp);
    }
    for (battle.liveShots()) |shot| {
        hasher.add(shot.pos.x);
        hasher.add(shot.pos.y);
    }
    const s = battle.stats;
    hasher.add(s.kills);
    hasher.add(s.launched);
    hasher.add(s.chains);
    hasher.add(s.shatters);
    hasher.add(s.reflects);
}
