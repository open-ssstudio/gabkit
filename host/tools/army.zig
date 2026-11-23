//! Army: tents spawn soldiers, free soldiers join grid squads, full squads march and strike in waves.
//! One instanced sprite layer draws the whole crowd, Y-sorted and culled on the CPU.
const std = @import("std");
const builtin = @import("builtin");
const host = @import("gk_host");
const gpu = host.gpu;
const sdl = host.sdl;
const anim = @import("gk_anim");
const Rng = @import("gk_rng").Rng;
const army_set = @import("army_set");
const common = @import("demo-common.zig");
const Hud = common.Hud;
const cpuTime = common.cpuTime;

const blob_file = @embedFile("army_blob");
const blob: [blob_file.len:0]u8 align(4) = blob_file.*;
const page_count = @import("army_options").page_count;
const page_pngs: [page_count][]const u8 = pages: {
    var pages: [page_count][]const u8 = undefined;
    for (&pages, 0..) |*png, i| png.* = @embedFile(std.fmt.comptimePrint("army_page_{d}", .{i}));
    break :pages pages;
};

const view_w: u32 = 1920;
const view_h: u32 = 1080;
const fps = 60;
const dt: f32 = 1.0 / 60.0;
const max_count: usize = 200_000;
const default_count: usize = 20_000;
const tent_count = 16;
const team_count = 3;
const squad_cols = 10;
const squad_size = squad_cols * squad_cols;
const slot_gap: f32 = 36;
/// Soldiers only join an open squad this close to the tent that made them; otherwise a squad forms at the tent.
const join_radius: f32 = 1200;
const march_speed: f32 = 55;
const turn_rate: f32 = 0.9;
const catch_speed: f32 = 140;
const attack_s: f32 = 0.36;
const halt_s: f32 = 2.4;
const wave_period: f32 = 1.2;
const row_delay: f32 = 0.07;
/// Spawn period is stretched so a whole run has its population by the end of this many seconds.
const arrive_s: f32 = 7;
const decor_max = 6000;
const script_s: f32 = 20;
const shadow_region: u16 = 0;
const decor_region: u16 = 1;
const decor_kinds = 4;
const none: u32 = std.math.maxInt(u32);
/// A dusk tint on the static decor: a multiply material, one extra run in the decor layer's own draw.
const decor_tint: gpu.Material = .tint(.{ .r = 226, .g = 236, .b = 214, .a = 255 }, .multiply);
const bg: host.ui.draw.Color = .{ .r = 7, .g = 12, .b = 8, .a = 255 };
const grass_a: host.ui.draw.Color = .{ .r = 46, .g = 104, .b = 52, .a = 255 };
const grass_b: host.ui.draw.Color = .{ .r = 51, .g = 112, .b = 56, .a = 255 };
const tiles_x = 16;
const world_cap = tiles_x * 14 + 4;

const Base = enum { idle, walk, attack };
const soldier_clips: [team_count][3]army_set.Clip = .{
    .{ .red_idle, .red_walk, .red_attack },
    .{ .blue_idle, .blue_walk, .blue_attack },
    .{ .gold_idle, .gold_walk, .gold_attack },
};
const tent_clips: [team_count]army_set.Clip = .{ .red_tent, .blue_tent, .gold_tent };

const Soldier = struct {
    x: f32,
    y: f32,
    squad: u32 = none,
    left: f32 = 0,
    slot: u8 = 0,
    team: u8,
    state: Base = .idle,
    flip: bool = false,
    wave: u16 = 0,
    player: anim.Player = .{},
};

const Phase = enum { forming, march, halt };

const Squad = struct {
    team: u8,
    phase: Phase = .forming,
    count: u16 = 0,
    wave: u16 = 0,
    x: f32,
    y: f32,
    heading: f32,
    cs: f32 = 1,
    sn: f32 = 0,
    tx: f32 = 0,
    ty: f32 = 0,
    timer: f32 = 0,
    wave_t: f32 = 0,
    slots: [squad_size]u32 = @splat(none),
};

const Tent = struct { x: f32, y: f32, team: u8, timer: f32, player: anim.Player = .{} };

const Cam = struct { cx: f32, cy: f32, scale: f32 };

const View = struct {
    w: f32,
    h: f32,
    scale: f32,
    ox: f32,
    oy: f32,

    fn of(cam: Cam, w: f32, h: f32) View {
        return .{ .w = w, .h = h, .scale = cam.scale, .ox = w * 0.5 - cam.cx * cam.scale, .oy = h * 0.5 - cam.cy * cam.scale };
    }
};

const Scene = struct {
    world: []const gpu.World,
    crowd: []const gpu.SpriteInstance,
    view: View,
};

const Options = struct {
    action: union(enum) { window, check, video: []const u8, shot: []const u8 } = .window,
    count: usize = default_count,
    prefill: bool = false,
    seconds: f32 = script_s,
    seconds_explicit: bool = false,

    fn parse(args: []const [:0]const u8) !Options {
        var o: Options = .{};
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (std.mem.eql(u8, arg, "--check")) {
                o.action = .check;
            } else if (std.mem.eql(u8, arg, "--window")) {
                o.action = .window;
            } else if (std.mem.eql(u8, arg, "--prefill")) {
                o.prefill = true;
            } else if (std.mem.eql(u8, arg, "--count")) {
                i += 1;
                if (i >= args.len) return error.InvalidArguments;
                o.count = try std.fmt.parseInt(usize, args[i], 10);
            } else if (std.mem.eql(u8, arg, "--seconds")) {
                i += 1;
                if (i >= args.len) return error.InvalidArguments;
                o.seconds = try std.fmt.parseFloat(f32, args[i]);
                o.seconds_explicit = true;
            } else if (std.mem.eql(u8, arg, "--video")) {
                i += 1;
                if (i >= args.len) return error.InvalidArguments;
                o.action = .{ .video = args[i] };
            } else if (std.mem.eql(u8, arg, "--shot")) {
                i += 1;
                if (i >= args.len) return error.InvalidArguments;
                o.action = .{ .shot = args[i] };
            } else return error.InvalidArguments;
        }
        if (o.count == 0) return error.InvalidArguments;
        o.count = @min(o.count, max_count);
        if (!std.math.isFinite(o.seconds) or o.seconds <= 0) return error.InvalidArguments;
        if (o.seconds_explicit and std.meta.activeTag(o.action) != .video) return error.InvalidArguments;
        return o;
    }
};

fn wrapPi(a: f32) f32 {
    return a - std.math.tau * @floor((a + std.math.pi) / std.math.tau);
}

fn smooth(s: f32) f32 {
    const t = std.math.clamp(s, 0, 1);
    return t * t * (3 - 2 * t);
}

const Demo = struct {
    a: std.mem.Allocator,
    drawer: gpu.Drawer,
    set: anim.SpriteSet,
    sheet: gpu.SpriteSheet,
    profile: gpu.Profile = .{ .clock = cpuTime },
    rng: Rng,
    count: usize,
    field_w: f32,
    field_h: f32,
    soldiers: []Soldier,
    soldier_n: usize = 0,
    squads: []Squad,
    squad_n: usize = 0,
    /// Squads with a free slot, so a joining soldier scans a handful of entries.
    open: []u32,
    open_n: usize = 0,
    tents: [tent_count]Tent = undefined,
    spawn_period: f32 = std.math.inf(f32),
    /// Tent ids first, then `tent_count + soldier` ids. Persists across frames; `ys` is indexed by these ids.
    order: []u32,
    order_n: usize = 0,
    ys: []f32,
    scratch: []u32,
    /// Shadows then bodies; bodies are staged at the back and moved up behind the shadows.
    instances: []gpu.SpriteInstance,
    decor: []gpu.SpriteInstance,
    world: [world_cap]gpu.World = undefined,
    events: [4]anim.Event = undefined,
    anim_ns: u64 = 0,
    visible: usize = 0,
    strikes: u64 = 0,
    sort_ns: u64 = 0,
    cull_ns: u64 = 0,
    update_ns: u64 = 0,
    hud: ?Hud = null,
    hud_buf: [192]u8 = undefined,
    hud_timer: u32 = 0,
    frame_times: [60]u64 = @splat(0),
    frame_time_count: usize = 0,
    frame_time_head: usize = 0,
    stats: ?gpu.Stats = null,

    fn init(a: std.mem.Allocator, io: std.Io, device: gpu.Device, count: usize, prefill: bool, with_hud: bool) !Demo {
        // usize: @min would narrow to the smallest type holding max_count, and ids * 2 overflows it.
        const n: usize = @min(@max(count, 1), max_count);
        const squad_cap = n / squad_size + tent_count + 2;
        // Room for every soldier's footprint at one third density, never below 6000 x 4000.
        const area = @max(6000.0 * 4000.0, @as(f32, @floatFromInt(n)) * 3900);
        var d: Demo = .{
            .a = a,
            .drawer = undefined,
            .set = undefined,
            .sheet = undefined,
            .rng = Rng.init(0x41524d59),
            .count = n,
            .field_w = @sqrt(area * 1.5),
            .field_h = @sqrt(area / 1.5),
            .soldiers = &.{},
            .squads = &.{},
            .open = &.{},
            .order = &.{},
            .ys = &.{},
            .scratch = &.{},
            .instances = &.{},
            .decor = &.{},
        };
        d.set = try anim.SpriteSet.load(&blob);
        if (d.set.regions.len <= decor_region + decor_kinds or d.set.regions[shadow_region].source_w != 64)
            return error.UnexpectedSpriteSet;
        d.drawer = try gpu.Drawer.init(a, device, .{ .linear = true });
        // The static decor layer draws through a tint material (below); its pipelines are built here, never mid-frame.
        try d.drawer.enableMaterials();
        errdefer d.drawer.deinit();
        d.sheet = try d.drawer.loadSpriteSheet(d.set, &page_pngs, .{});
        errdefer d.drawer.releaseSpriteSheet(d.sheet);
        const ids = n + tent_count;
        d.soldiers = try a.alloc(Soldier, n);
        errdefer a.free(d.soldiers);
        d.squads = try a.alloc(Squad, squad_cap);
        errdefer a.free(d.squads);
        d.open = try a.alloc(u32, squad_cap);
        errdefer a.free(d.open);
        d.order = try a.alloc(u32, ids);
        errdefer a.free(d.order);
        d.ys = try a.alloc(f32, ids);
        errdefer a.free(d.ys);
        d.scratch = try a.alloc(u32, ids);
        errdefer a.free(d.scratch);
        d.instances = try a.alloc(gpu.SpriteInstance, ids * 2);
        errdefer a.free(d.instances);
        d.decor = try a.alloc(gpu.SpriteInstance, @min(decor_max, @as(usize, @intFromFloat(area / 12000))));
        errdefer a.free(d.decor);
        d.hud = if (with_hud) try Hud.init(a, io, .{ view_w, view_h }, "army", null) else null;
        errdefer if (d.hud) |*h| h.deinit();
        try d.populate(prefill);
        return d;
    }

    fn deinit(d: *Demo) void {
        if (d.hud) |*h| h.deinit();
        d.drawer.releaseSpriteSheet(d.sheet);
        d.drawer.deinit();
        d.a.free(d.decor);
        d.a.free(d.instances);
        d.a.free(d.scratch);
        d.a.free(d.ys);
        d.a.free(d.order);
        d.a.free(d.open);
        d.a.free(d.squads);
        d.a.free(d.soldiers);
    }

    fn playSoldier(s: *Soldier, base: Base) !void {
        s.state = base;
        try army_set.play(&s.player, soldier_clips[s.team][@backingInt(base)], .{ .restart = true });
    }

    /// Spend `ms` of the clip so soldiers do not animate in lockstep.
    fn scramble(d: *Demo, player: *anim.Player) void {
        var sink: anim.EventSink = .{ .buffer = &d.events };
        anim.Player.step(player, d.set, d.rng.below(900), &sink);
    }

    fn randomPoint(d: *Demo, margin: f32) [2]f32 {
        return .{ margin + d.rng.float01() * (d.field_w - 2 * margin), margin + d.rng.float01() * (d.field_h - 2 * margin) };
    }

    fn populate(d: *Demo, prefill: bool) !void {
        // Tents on a jittered 4 x 4 grid, a team per tent.
        for (&d.tents, 0..) |*t, i| {
            const cw = d.field_w / 4;
            const ch = d.field_h / 4;
            t.* = .{
                .x = (@as(f32, @floatFromInt(i % 4)) + 0.5 + (d.rng.float01() - 0.5) * 0.5) * cw,
                .y = (@as(f32, @floatFromInt(i / 4)) + 0.5 + (d.rng.float01() - 0.5) * 0.5) * ch,
                .team = @intCast(i % team_count),
                .timer = 0,
            };
            try army_set.play(&t.player, tent_clips[t.team], .{});
            d.scramble(&t.player);
            d.ys[i] = t.y;
            d.order[i] = @intCast(i);
        }
        d.order_n = tent_count;

        // About 90% start seated (all of them when prefilled); tents deliver the rest.
        const seated: usize = if (prefill) d.count else d.count / 10 * 9;
        var left = seated;
        while (left > 0) {
            const take = @min(left, squad_size);
            const p = d.randomPoint(500);
            const qi = d.newSquad(@intCast(d.rng.below(team_count)), p[0], p[1], take < squad_size);
            const q = &d.squads[qi];
            for (0..take) |k| try d.seat(qi, @intCast(k));
            if (take == squad_size) {
                // Start staggered: most squads marching, the rest part-way through a halt.
                if (d.rng.chance(0.3)) {
                    q.phase = .halt;
                    q.timer = d.rng.float01() * halt_s;
                    q.wave_t = d.rng.float01() * wave_period;
                } else q.phase = .march;
            }
            left -= take;
        }
        const pending = d.count - d.soldier_n;
        if (pending > 0) d.spawn_period = @min(0.3, arrive_s * tent_count / @as(f32, @floatFromInt(pending)));
        for (&d.tents) |*t| t.timer = d.rng.float01() * @min(d.spawn_period, 1);
        anim.sortByY(d.order[0..d.order_n], d.ys, d.scratch[0..d.order_n]);

        // Static decor, sorted once so overlapping props draw in order.
        const tmp = try d.a.alloc(u32, d.decor.len * 2);
        defer d.a.free(tmp);
        const keys = try d.a.alloc(f32, d.decor.len);
        defer d.a.free(keys);
        const unsorted = try d.a.alloc(gpu.SpriteInstance, d.decor.len);
        defer d.a.free(unsorted);
        for (unsorted, keys, tmp[0..d.decor.len], 0..) |*inst, *key, *idx, i| {
            const p = d.randomPoint(60);
            inst.* = .{
                .x = p[0],
                .y = p[1],
                .scale = 0.7 + d.rng.float01() * 0.6,
                .region = decor_region + @as(u16, @intCast(d.rng.below(decor_kinds))),
                .flags = if (d.rng.chance(0.5)) gpu.SpriteInstance.flip_x else 0,
            };
            key.* = p[1];
            idx.* = @intCast(i);
        }
        anim.sortByY(tmp[0..d.decor.len], keys, tmp[d.decor.len..]);
        for (d.decor, tmp[0..d.decor.len]) |*out, idx| out.* = unsorted[idx];
    }

    fn newSquad(d: *Demo, team: u8, x: f32, y: f32, open: bool) u32 {
        std.debug.assert(d.squad_n < d.squads.len);
        const qi: u32 = @intCast(d.squad_n);
        d.squad_n += 1;
        const heading = (d.rng.float01() - 0.5) * std.math.tau;
        const q = &d.squads[qi];
        q.* = .{ .team = team, .x = x, .y = y, .heading = heading, .cs = @cos(heading), .sn = @sin(heading) };
        const wp = d.randomPoint(500);
        q.tx = wp[0];
        q.ty = wp[1];
        q.timer = 2 + d.rng.float01() * 8;
        if (open) {
            d.open[d.open_n] = qi;
            d.open_n += 1;
        }
        return qi;
    }

    fn slotPos(q: *const Squad, slot: u8) [2]f32 {
        const along = (@as(f32, @floatFromInt(slot / squad_cols)) - 4.5) * slot_gap;
        const across = (@as(f32, @floatFromInt(slot % squad_cols)) - 4.5) * slot_gap;
        return .{ q.x + q.cs * along - q.sn * across, q.y + q.sn * along + q.cs * across };
    }

    /// Appends a soldier already standing in `slot` of squad `qi` (initial state).
    fn seat(d: *Demo, qi: u32, slot: u8) !void {
        const id = d.soldier_n;
        d.soldier_n += 1;
        const q = &d.squads[qi];
        const p = slotPos(q, slot);
        const s = &d.soldiers[id];
        s.* = .{ .x = p[0], .y = p[1], .team = q.team, .squad = qi, .slot = slot, .wave = q.wave, .flip = q.cs < 0 };
        q.slots[slot] = @intCast(id);
        q.count += 1;
        try playSoldier(s, .idle);
        d.scramble(&s.player);
        d.ys[tent_count + id] = s.y;
        d.order[d.order_n] = @intCast(tent_count + id);
        d.order_n += 1;
    }

    /// A free soldier takes a slot in the nearest open squad of its team within reach, or founds a squad
    /// beside its tent when there is none.
    fn join(d: *Demo, id: usize, from_x: f32, from_y: f32) !void {
        const s = &d.soldiers[id];
        var best: u32 = none;
        var best_d2: f32 = join_radius * join_radius;
        for (d.open[0..d.open_n]) |qi| {
            const q = &d.squads[qi];
            if (q.team != s.team) continue;
            const dx = q.x - from_x;
            const dy = q.y - from_y;
            if (dx * dx + dy * dy < best_d2) {
                best = qi;
                best_d2 = dx * dx + dy * dy;
            }
        }
        if (best == none) {
            const a = d.rng.float01() * std.math.tau;
            const r = 360 + d.rng.float01() * 120;
            best = d.newSquad(s.team, std.math.clamp(from_x + @cos(a) * r, 300, d.field_w - 300), std.math.clamp(from_y + @sin(a) * r, 300, d.field_h - 300), true);
        }
        const q = &d.squads[best];
        const slot: u8 = @intCast(std.mem.indexOfScalar(u32, &q.slots, none).?);
        q.slots[slot] = @intCast(id);
        q.count += 1;
        s.squad = best;
        s.slot = slot;
        s.wave = q.wave;
        if (q.count == squad_size) {
            q.phase = .march;
            q.timer = 6 + d.rng.float01() * 8;
            const at = std.mem.indexOfScalar(u32, d.open[0..d.open_n], best).?;
            d.open_n -= 1;
            d.open[at] = d.open[d.open_n];
        }
    }

    fn spawn(d: *Demo, t: *const Tent) !void {
        const id = d.soldier_n;
        d.soldier_n += 1;
        const s = &d.soldiers[id];
        s.* = .{ .x = t.x + (d.rng.float01() - 0.5) * 24, .y = t.y + 6 + d.rng.float01() * 6, .team = t.team };
        try d.join(id, t.x, t.y);
        try playSoldier(s, .walk);
        d.ys[tent_count + id] = s.y;
        d.order[d.order_n] = @intCast(tent_count + id);
        d.order_n += 1;
    }

    fn updateSquad(d: *Demo, q: *Squad) void {
        switch (q.phase) {
            .forming => return,
            .march => {
                var dx = q.tx - q.x;
                var dy = q.ty - q.y;
                if (dx * dx + dy * dy < 150 * 150) {
                    const wp = d.randomPoint(500);
                    q.tx = wp[0];
                    q.ty = wp[1];
                    dx = q.tx - q.x;
                    dy = q.ty - q.y;
                }
                const diff = wrapPi(std.math.atan2(dy, dx) - q.heading);
                q.heading = wrapPi(q.heading + std.math.clamp(diff, -turn_rate * dt, turn_rate * dt));
                q.cs = @cos(q.heading);
                q.sn = @sin(q.heading);
                const speed = if (@abs(diff) < 0.6) march_speed else march_speed * 0.25;
                q.x += q.cs * speed * dt;
                q.y += q.sn * speed * dt;
                q.timer -= dt;
                if (q.timer <= 0) {
                    q.phase = .halt;
                    q.timer = halt_s;
                    q.wave +%= 1;
                    q.wave_t = 0;
                }
            },
            .halt => {
                q.wave_t += dt;
                if (q.wave_t >= wave_period) {
                    q.wave +%= 1;
                    q.wave_t = 0;
                }
                q.timer -= dt;
                if (q.timer <= 0) {
                    q.phase = .march;
                    q.timer = 6 + d.rng.float01() * 8;
                }
            },
        }
    }

    fn updateSoldier(d: *Demo, id: usize, step_ms: u32) !void {
        const s = &d.soldiers[id];
        const q = &d.squads[s.squad];
        const p = slotPos(q, s.slot);
        const dx = p[0] - s.x;
        const dy = p[1] - s.y;
        const dist = @sqrt(dx * dx + dy * dy);
        switch (s.state) {
            .walk => {
                const step = catch_speed * dt;
                if (dist <= step) {
                    s.x = p[0];
                    s.y = p[1];
                    s.flip = q.cs < 0;
                    if (q.phase != .march) try playSoldier(s, .idle);
                } else {
                    s.x += dx / dist * step;
                    s.y += dy / dist * step;
                    s.flip = if (dist > 2) dx < 0 else q.cs < 0;
                }
            },
            .idle => {
                if (q.phase == .march or dist > 3) {
                    try playSoldier(s, .walk);
                } else {
                    s.x = p[0];
                    s.y = p[1];
                    const row: f32 = @floatFromInt(s.slot / squad_cols);
                    if (q.phase == .halt and s.wave != q.wave and q.wave_t >= (squad_cols - 1 - row) * row_delay) {
                        s.wave = q.wave;
                        s.left = attack_s;
                        s.flip = q.cs < 0;
                        try playSoldier(s, .attack);
                    }
                }
            },
            .attack => {
                s.left -= dt;
                if (s.left <= 0) try playSoldier(s, .idle);
            },
        }
        var sink: anim.EventSink = .{ .buffer = &d.events };
        anim.Player.step(&s.player, d.set, step_ms, &sink);
        for (sink.items()) |ev| {
            if (ev.id == @backingInt(army_set.Event.strike)) d.strikes += 1;
        }
        d.ys[tent_count + id] = s.y;
    }

    fn update(d: *Demo) !void {
        // Carry the fractional millisecond so 60 Hz steps 16/17/17 ms.
        d.anim_ns += @intFromFloat(dt * @as(f32, std.time.ns_per_s));
        const step_ms: u32 = @intCast(d.anim_ns / std.time.ns_per_ms);
        d.anim_ns %= std.time.ns_per_ms;
        for (&d.tents) |*t| {
            var sink: anim.EventSink = .{ .buffer = &d.events };
            anim.Player.step(&t.player, d.set, step_ms, &sink);
            t.timer -= dt;
            while (t.timer <= 0 and d.soldier_n < d.count) : (t.timer += d.spawn_period) try d.spawn(t);
        }
        for (d.squads[0..d.squad_n]) |*q| d.updateSquad(q);
        for (0..d.soldier_n) |id| try d.updateSoldier(id, step_ms);
    }

    /// Back-to-front y order, resorted from last frame's order.
    fn sortBodies(d: *Demo) void {
        const t = cpuTime();
        anim.resortByY(d.order[0..d.order_n], d.ys, d.scratch[0..d.order_n]);
        d.sort_ns = cpuTime() - t;
    }

    fn firstAtLeast(d: *const Demo, y: f32) usize {
        var lo: usize = 0;
        var hi: usize = d.order_n;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (d.ys[d.order[mid]] < y) lo = mid + 1 else hi = mid;
        }
        return lo;
    }

    fn scripted(d: *const Demo, s: f32, w: f32, h: f32) Cam {
        const e = smooth(s);
        const fit = 0.95 * @min(w / d.field_w, h / d.field_h);
        const start = d.tents[0];
        const scale = std.math.exp(std.math.lerp(@log(@as(f32, 1.4)), @log(fit), e));
        return .{
            .cx = std.math.lerp(start.x, d.field_w * 0.5, e),
            .cy = std.math.lerp(start.y - 60, d.field_h * 0.5, e),
            .scale = scale,
        };
    }

    fn background(d: *Demo, v: View) usize {
        var n: usize = 0;
        const tile = d.field_w / tiles_x;
        const tiles_y: usize = @intFromFloat(@ceil(d.field_h / tile));
        for (0..tiles_y) |ty| {
            for (0..tiles_x) |tx| {
                const x0 = v.ox + @as(f32, @floatFromInt(tx)) * tile * v.scale;
                const y0 = v.oy + @as(f32, @floatFromInt(ty)) * tile * v.scale;
                const x1 = @min(v.ox + @min(@as(f32, @floatFromInt(tx + 1)) * tile, d.field_w) * v.scale, v.w);
                const y1 = @min(v.oy + @min(@as(f32, @floatFromInt(ty + 1)) * tile, d.field_h) * v.scale, v.h);
                const cx0 = @max(x0, 0);
                const cy0 = @max(y0, 0);
                if (x1 <= cx0 or y1 <= cy0) continue;
                d.world[n] = .{ .solid = .{
                    .dst = .{ .x = cx0, .y = cy0, .w = x1 - cx0, .h = y1 - cy0 },
                    .tint = if ((tx + ty) % 2 == 0) grass_a else grass_b,
                    .blend = .premultiplied_alpha,
                } };
                n += 1;
            }
        }
        return n;
    }

    /// Sort, then walk the sorted order over the y range in view and write instances for what is in view.
    fn build(d: *Demo, v: View) Scene {
        const world_n = d.background(v);
        d.sortBodies();
        const t = cpuTime();
        const x0 = -v.ox / v.scale - 50;
        const x1 = (v.w - v.ox) / v.scale + 50;
        // Sprites reach up to 80 units above their anchor; shadows reach 13 below it.
        const y0 = -v.oy / v.scale - 14;
        const y1 = (v.h - v.oy) / v.scale + 90;
        const lo = d.firstAtLeast(y0);
        const hi = d.firstAtLeast(y1);
        const bodies = d.instances[hi - lo ..];
        var ns: usize = 0;
        var nb: usize = 0;
        for (d.order[lo..hi]) |id| {
            if (id < tent_count) {
                const tent = &d.tents[id];
                if (tent.x < x0 or tent.x > x1) continue;
                bodies[nb] = .{ .x = tent.x, .y = tent.y, .scale = 1, .region = anim.Player.frame(tent.player, d.set) orelse continue };
                nb += 1;
                continue;
            }
            const s = &d.soldiers[id - tent_count];
            if (s.x < x0 or s.x > x1) continue;
            const region = anim.Player.frame(s.player, d.set) orelse continue;
            d.instances[ns] = .{ .x = s.x, .y = s.y + 1, .scale = 1, .region = shadow_region };
            ns += 1;
            bodies[nb] = .{ .x = s.x, .y = s.y, .scale = 1, .region = region, .flags = if (s.flip) gpu.SpriteInstance.flip_x else 0 };
            nb += 1;
        }
        @memmove(d.instances[ns..][0..nb], d.instances[hi - lo ..][0..nb]);
        d.visible = nb;
        d.cull_ns = cpuTime() - t;
        return .{ .world = d.world[0..world_n], .crowd = d.instances[0 .. ns + nb], .view = v };
    }

    fn recordTime(d: *Demo, ns: u64) void {
        d.frame_times[d.frame_time_head] = ns;
        d.frame_time_head = (d.frame_time_head + 1) % d.frame_times.len;
        d.frame_time_count = @min(d.frame_time_count + 1, d.frame_times.len);
    }

    fn medianMs(d: *const Demo) f64 {
        if (d.frame_time_count == 0) return 0;
        var tmp: [60]u64 = undefined;
        @memcpy(tmp[0..d.frame_time_count], d.frame_times[0..d.frame_time_count]);
        return median(tmp[0..d.frame_time_count]);
    }

    fn refreshHud(d: *Demo) void {
        const h = &(d.hud orelse return);
        const s = d.stats orelse gpu.Stats{ .quads = 0, .draws = 0 };
        const line = std.fmt.bufPrint(&d.hud_buf, "{d} soldiers  |  {d} squads  |  {d} visible  |  {d} draws  |  {d:.1} ms", .{
            d.soldier_n, d.squad_n, d.visible, s.draws, d.medianMs(),
        }) catch return;
        h.setLine(line);
    }

    fn hudTick(d: *Demo) void {
        if (d.hud == null) return;
        d.hud_timer += 1;
        if (d.hud_timer >= 10) {
            d.hud_timer = 0;
            d.refreshHud();
        }
    }

    /// Background, static decor, the crowd. Returns how many of `out` are filled.
    fn fillLayers(d: *const Demo, scene: Scene, out: *[4]gpu.Layer) usize {
        const origin: [2]f32 = .{ scene.view.ox, scene.view.oy };
        out[0] = .{ .world = scene.world };
        out[1] = .{ .sprites = .{ .sheet = d.sheet, .instances = d.decor, .origin = origin, .scale = scene.view.scale, .revision = 1, .material = decor_tint } };
        out[2] = .{ .sprites = .{ .sheet = d.sheet, .instances = scene.crowd, .origin = origin, .scale = scene.view.scale } };
        return 3;
    }

    fn renderOffscreen(d: *Demo, target: gpu.Offscreen, scene: Scene, with_hud: bool) !gpu.Stats {
        var layers: [4]gpu.Layer = undefined;
        var count = d.fillLayers(scene, &layers);
        var text: ?gpu.Text = null;
        if (with_hud) if (d.hud) |*h| {
            layers[count] = try h.layer();
            count += 1;
            text = gpu.Text.capture(h.engine.apiEngine());
        };
        const stats = try d.drawer.render(target, .{ .layers = layers[0..count], .text = text, .clear = bg, .profile = &d.profile });
        try d.drawer.wait();
        return stats;
    }

    fn renderWindow(d: *Demo, ctx: *host.app.Context, cam: Cam) !gpu.Stats {
        const pixels = ctx.metrics.pixels;
        var layers: [4]gpu.Layer = undefined;
        var count = d.fillLayers(d.build(View.of(cam, pixels[0], pixels[1])), &layers);
        var text: ?gpu.Text = null;
        if (d.hud) |*h| {
            h.screen.view = ctx.metrics.applyWithScaler(&h.screen.runtime, .letterbox);
            layers[count] = try h.layer();
            count += 1;
            text = gpu.Text.capture(h.engine.apiEngine());
        }
        return d.drawer.present(ctx.window, .{ .layers = layers[0..count], .text = text, .clear = bg });
    }
};

fn median(values: []u64) f64 {
    std.mem.sort(u64, values, {}, std.sort.asc(u64));
    return @as(f64, @floatFromInt(values[(values.len - 1) / 2])) / 1e6;
}

/// The check script: every offscreen path follows the same camera over `frames` frames.
fn offscreenView(d: *const Demo, frame: usize, frames: usize) View {
    const s = @as(f32, @floatFromInt(frame)) / @as(f32, @floatFromInt(frames));
    return View.of(d.scripted(s, view_w, view_h), view_w, view_h);
}

fn runCheck(init: std.process.Init, opts: Options) !void {
    _ = sdl.SDL_SetHint(sdl.SDL_HINT_VIDEO_DRIVER, "offscreen");
    if (!sdl.SDL_Init(sdl.SDL_INIT_VIDEO)) return error.SdlInit;
    defer sdl.SDL_Quit();
    var device = gpu.Device.init() catch {
        std.debug.print("army check skipped: {s}\n", .{sdl.SDL_GetError()});
        return;
    };
    defer device.deinit();
    var counter = std.testing.FailingAllocator.init(init.gpa, .{});
    const a = counter.allocator();
    var target = try gpu.Offscreen.init(device, view_w, view_h);
    defer target.deinit();
    var demo = try Demo.init(a, init.io, device, opts.count, opts.prefill, true);
    defer demo.deinit();

    const frames = 600;
    const warm = 150;
    const measured = frames - warm;
    var baseline: usize = 0;
    var samples: [measured]u64 = undefined;
    var stage: [6][measured]u64 = undefined;
    var uploads: [3]usize = @splat(0);
    var visible_first: usize = 0;
    var visible_max: usize = 0;
    var max_draws: usize = 0;
    // Frames that staged more than the crowd layer, which would mean the decor restaged.
    var decor_restaged: usize = 0;
    var last_scene: Scene = undefined;
    // A zoomed-out frame on each of the three slots gives the HUD its longest label, and drawing the
    // whole instance array sizes each slot's buffers for the largest crowd before tents finish spawning.
    @memset(demo.instances, .{ .x = 0, .y = 0, .scale = 0, .region = shadow_region });
    for (0..3) |_| {
        var scene = demo.build(offscreenView(&demo, frames, frames));
        demo.refreshHud();
        scene.crowd = demo.instances;
        _ = try demo.renderOffscreen(target, scene, true);
    }
    for (0..frames) |f| {
        if (f == warm) baseline = counter.allocated_bytes;
        const t = cpuTime();
        try demo.update();
        const updated = cpuTime();
        const scene = demo.build(offscreenView(&demo, f, frames));
        // Distinct labels on every warm frame grow the text layout cache before measuring.
        if (f < warm) {
            demo.recordTime((f + 1) * 100_000);
            demo.refreshHud();
        } else demo.hudTick();
        const stats = try demo.renderOffscreen(target, scene, true);
        const total = cpuTime() - t;
        if (f >= warm) {
            const i = f - warm;
            samples[i] = total;
            const times = demo.profile.times;
            for (&stage, [_]u64{ updated - t, demo.sort_ns, demo.cull_ns, times.prepare, times.staging, times.encode }) |*column, value| column[i] = value;
            for (&uploads, [_]usize{ stats.vertex_upload_bytes, stats.paint_upload_bytes, stats.instance_upload_bytes }) |*sum, bytes| sum.* += bytes;
            demo.recordTime(total);
            max_draws = @max(max_draws, stats.draws);
            if (stats.instance_upload_bytes != scene.crowd.len * @sizeOf(gpu.SpriteInstance)) decor_restaged += 1;
        }
        if (f == 0) visible_first = demo.visible;
        visible_max = @max(visible_max, demo.visible);
        demo.stats = stats;
        last_scene = scene;
    }
    const allocated = counter.allocated_bytes - baseline;
    var medians: [6]f64 = undefined;
    for (&stage, &medians) |*column, *out| out.* = median(column);
    const median_total = median(&samples);

    // Draw counts by layer prefix: background, then decor, then the crowd.
    var layers: [4]gpu.Layer = undefined;
    _ = demo.fillLayers(last_scene, &layers);
    var draws: [3]usize = undefined;
    for (&draws, 1..) |*out, n| out.* = (try demo.drawer.render(target, .{ .layers = layers[0..n], .clear = bg })).draws;

    var free: usize = 0;
    var seated_in_slot: usize = 0;
    for (demo.soldiers[0..demo.soldier_n], 0..) |s, id| {
        if (s.squad == none) free += 1 else if (demo.squads[s.squad].slots[s.slot] == id) seated_in_slot += 1;
    }
    var marching: usize = 0;
    var full: usize = 0;
    for (demo.squads[0..demo.squad_n]) |q| {
        if (q.phase != .forming) marching += 1;
        if (q.count == squad_size) full += 1;
    }
    var sorted = true;
    for (demo.order[1..demo.order_n], demo.order[0 .. demo.order_n - 1]) |next, prev| {
        if (demo.ys[next] < demo.ys[prev]) sorted = false;
    }

    std.debug.print(
        "army check: {d} frames, {d} soldiers, {d} squads ({d} full, {d} marching or halted), {d} tents, {d} draws with HUD, {d}/{d}/{d} draws world/+decor/+crowd, {d:.2} ms median CPU, {d} allocation bytes, {d} strikes\n",
        .{ frames, demo.soldier_n, demo.squad_n, full, marching, tent_count, max_draws, draws[0], draws[1], draws[2], median_total, allocated, demo.strikes },
    );
    std.debug.print(
        "army timing ({s}), median ms: update {d:.3}, sort {d:.3}, cull+write {d:.3}, prepare {d:.3}, staging {d:.3}, encode {d:.3}; upload bytes/frame: vertex {d}, paint {d}, instance {d}; visible: first {d}, max {d} of {d}\n",
        .{
            @tagName(builtin.mode), medians[0],            medians[1],            medians[2],    medians[3],  medians[4],                  medians[5],
            uploads[0] / measured,  uploads[1] / measured, uploads[2] / measured, visible_first, visible_max, demo.soldier_n + tent_count,
        },
    );
    std.debug.print(
        "army decor: {d} instances stay resident; {d} measured frames staged more than the crowd layer\n",
        .{ demo.decor.len, decor_restaged },
    );
    if (allocated != 0) return error.FrameAllocated;
    if (draws[0] != 1 or draws[1] != 2 or draws[2] != 3) return error.CrowdDraws;
    if (max_draws > 4) return error.TooManyDraws;
    if (decor_restaged != 0) return error.DecorRestaged;
    if (demo.soldier_n != demo.count) return error.PopulationShort;
    if (free != 0 or seated_in_slot != demo.soldier_n) return error.StuckSoldier;
    if (!sorted) return error.NotSorted;
    if (demo.strikes == 0) return error.NoStrike;
    if (demo.count >= 2000 and visible_first >= demo.soldier_n / 2) return error.NoCulling;
}

fn runShot(init: std.process.Init, opts: Options, path: []const u8) !void {
    _ = sdl.SDL_SetHint(sdl.SDL_HINT_VIDEO_DRIVER, "offscreen");
    if (!sdl.SDL_Init(sdl.SDL_INIT_VIDEO)) return error.SdlInit;
    defer sdl.SDL_Quit();
    var device = try gpu.Device.init();
    defer device.deinit();
    std.debug.print("GPU: {s}\n", .{device.name()});
    var target = try gpu.Offscreen.init(device, view_w, view_h);
    defer target.deinit();
    var demo = try Demo.init(init.gpa, init.io, device, opts.count, opts.prefill, true);
    defer demo.deinit();
    const frames = 300;
    for (0..frames) |f| {
        const t = cpuTime();
        try demo.update();
        demo.stats = try demo.renderOffscreen(target, demo.build(offscreenView(&demo, f, 600)), true);
        demo.recordTime(cpuTime() - t);
    }
    demo.refreshHud();
    demo.stats = try demo.renderOffscreen(target, demo.build(offscreenView(&demo, frames, 600)), true);
    try common.ensureParent(init.io, path);
    const path_z = try init.arena.allocator().allocSentinel(u8, path.len, 0);
    @memcpy(path_z, path);
    try target.writePng(init.gpa, path_z);
    std.debug.print("Wrote {s}\n", .{path});
}

fn runVideo(init: std.process.Init, opts: Options, path: []const u8) !void {
    _ = sdl.SDL_SetHint(sdl.SDL_HINT_VIDEO_DRIVER, "offscreen");
    if (!sdl.SDL_Init(sdl.SDL_INIT_VIDEO)) return error.SdlInit;
    defer sdl.SDL_Quit();
    var device = try gpu.Device.init();
    defer device.deinit();
    std.debug.print("GPU: {s}\n", .{device.name()});
    var target = try gpu.Offscreen.init(device, view_w, view_h);
    defer target.deinit();
    var demo = try Demo.init(init.gpa, init.io, device, opts.count, opts.prefill, true);
    defer demo.deinit();
    const a = init.arena.allocator();
    const full = try common.fullPath(a, path);
    try common.ensureParent(init.io, path);
    const frames: usize = @intFromFloat(opts.seconds * fps);
    var encoder = try common.spawnEncoder(init.io, a, path, full, "1920x1080", "960:540");
    defer encoder.kill(init.io);
    const rgba = try init.gpa.alloc(u8, @as(usize, target.width) * target.height * 4);
    defer init.gpa.free(rgba);
    demo.refreshHud();
    for (0..frames) |f| {
        const t = cpuTime();
        try demo.update();
        demo.hudTick();
        demo.stats = try demo.renderOffscreen(target, demo.build(offscreenView(&demo, f, frames)), true);
        demo.recordTime(cpuTime() - t);
        try target.readRgba(rgba);
        try encoder.stdin.?.writeStreamingAll(init.io, rgba);
    }
    try common.finishEncoder(init.io, &encoder);
    const small = (try std.Io.Dir.cwd().statFile(init.io, path, .{})).size;
    const large = (try std.Io.Dir.cwd().statFile(init.io, full, .{})).size;
    std.debug.print("Wrote {s} ({d} bytes) and {s} ({d} bytes), {d} frames\n", .{ path, small, full, large, frames });
    if (small >= 10_000_000) return error.DiscordCopyTooLarge;
}

var window_init: std.process.Init = undefined;
var window_opts: Options = .{};

const Window = struct {
    pub const config: host.app.Config = .{ .title = "GabKit army", .width = 1280, .height = 720 };
    demo: Demo = undefined,
    frame_n: usize = 0,
    acc: f32 = 0,
    /// Set by the first drag or wheel turn; the scripted camera stops there.
    manual: ?Cam = null,
    drag: ?host.input.Vec2 = null,

    pub fn init(w: *Window, ctx: *host.app.Context, _: [][*c]u8) !void {
        w.demo = try Demo.init(window_init.gpa, window_init.io, ctx.device, window_opts.count, window_opts.prefill, true);
    }

    fn camera(w: *Window, ctx: *host.app.Context) Cam {
        const pixels = ctx.metrics.pixels;
        const s = @as(f32, @floatFromInt(w.frame_n)) / (script_s * fps);
        return w.manual orelse w.demo.scripted(s, pixels[0], pixels[1]);
    }

    pub fn event(w: *Window, ctx: *host.app.Context, e: host.app.Event) !void {
        switch (e) {
            .back => ctx.stop = true,
            .pointer_down => |p| w.drag = p,
            .pointer_up, .pointer_cancel => w.drag = null,
            .pointer_move => |snap| if (w.drag) |last| {
                var cam = w.camera(ctx);
                cam.cx -= (snap.position.x - last.x) / cam.scale;
                cam.cy -= (snap.position.y - last.y) / cam.scale;
                w.manual = cam;
                w.drag = snap.position;
            },
            .sdl => |ev| {
                if (ev.type == sdl.SDL_EVENT_MOUSE_WHEEL) {
                    var cam = w.camera(ctx);
                    cam.scale = std.math.clamp(cam.scale * std.math.exp(ev.wheel.y * 0.15), 0.02, 4);
                    w.manual = cam;
                }
                if (ev.type == sdl.SDL_EVENT_KEY_DOWN and !ev.key.repeat and ev.key.key == sdl.SDLK_ESCAPE) ctx.stop = true;
            },
            else => {},
        }
    }

    pub fn tick(w: *Window, _: *host.app.Context, dt_s: f32) !void {
        const t = cpuTime();
        // Fixed 60 Hz steps, at most four per frame.
        w.acc = @min(w.acc + dt_s, dt * 4);
        while (w.acc >= dt) : (w.acc -= dt) {
            try w.demo.update();
            w.frame_n += 1;
        }
        w.demo.update_ns = cpuTime() - t;
    }

    pub fn frame(w: *Window, ctx: *host.app.Context, _: f32) !void {
        w.demo.hudTick();
        const t = cpuTime();
        w.demo.stats = w.demo.renderWindow(ctx, w.camera(ctx)) catch |err| {
            if (err == error.SwapchainUnavailable) return;
            return err;
        };
        w.demo.recordTime(cpuTime() - t + w.demo.update_ns);
    }

    pub fn quit(w: *Window, _: *host.app.Context) void {
        w.demo.deinit();
    }
};

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    const usage = "usage: zig build army -- [--count N] [--prefill] [--check] [--shot FILE.png] [--video FILE.mp4 --seconds S]\n";
    if (args.len == 2 and std.mem.eql(u8, args[1], "--help")) {
        std.debug.print("{s}", .{usage});
        return;
    }
    const opts = Options.parse(args[1..]) catch |err| {
        std.debug.print("{s}", .{usage});
        return err;
    };
    switch (opts.action) {
        .check => runCheck(init, opts) catch |err| {
            std.debug.print("army check: {s}\n", .{@errorName(err)});
            return err;
        },
        .shot => |path| try runShot(init, opts, path),
        .video => |path| try runVideo(init, opts, path),
        .window => {
            window_init = init;
            window_opts = opts;
            const argv = try a.allocSentinel([*c]u8, args.len, null);
            for (args, argv) |arg, *ptr| ptr.* = @constCast(arg.ptr);
            const rc = host.app.Callbacks(Window).run(@intCast(argv.len), argv.ptr);
            if (rc != 0) return error.WindowFailed;
        },
    }
}
