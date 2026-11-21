//! Horde: hundreds of frame-animated enemies on one atlas, sorted and batched.
const std = @import("std");
const builtin = @import("builtin");
const host = @import("gk_host");
const gpu = host.gpu;
const sdl = host.sdl;
const ui = host.ui;
const anim = @import("gk_anim");
const Rng = @import("gk_rng").Rng;
const horde_set = @import("horde_set");

const blob_file = @embedFile("horde_blob");
const blob: [blob_file.len:0]u8 align(4) = blob_file.*;
const page_count = @import("horde_options").page_count;
const page_pngs: [page_count][]const u8 = pages: {
    var pages: [page_count][]const u8 = undefined;
    for (&pages, 0..) |*png, i| png.* = @embedFile(std.fmt.comptimePrint("horde_page_{d}", .{i}));
    break :pages pages;
};

const arena_w: f32 = 1080;
const arena_h: f32 = 2160;
const max_count: usize = 10_000;
const default_count: usize = 400;
const hero_x: f32 = 540;
const hero_y: f32 = 1080;
const shadow_region: u16 = 0;
const hero_region: u16 = 1;
const hero_sentinel: u32 = max_count;
const fps = 60;
const dt: f32 = 1.0 / 60.0;
// Gameplay owns its state durations; the clips only describe them.
const attack_s: f32 = 0.5;
const hit_s: f32 = 0.2;
const die_s: f32 = 0.45;
const bg: ui.draw.Color = .{ .r = 6, .g = 10, .b = 20, .a = 255 };
const white: ui.draw.Color = .{ .r = 255, .g = 255, .b = 255, .a = 255 };

const Base = enum { walk, attack, hit, die };

fn clipFor(kind: u2, base: Base) horde_set.Clip {
    return switch (kind) {
        0 => switch (base) {
            .walk => .blob_walk,
            .attack => .blob_attack,
            .hit => .blob_hit,
            .die => .blob_die,
        },
        1 => switch (base) {
            .walk => .beetle_walk,
            .attack => .beetle_attack,
            .hit => .beetle_hit,
            .die => .beetle_die,
        },
        else => switch (base) {
            .walk => .bat_walk,
            .attack => .bat_attack,
            .hit => .bat_hit,
            .die => .bat_die,
        },
    };
}

const Entity = struct {
    x: f32 = 0,
    y: f32 = 0,
    tx: f32 = 0,
    ty: f32 = 0,
    speed: f32 = 150,
    anim_speed: f32 = 1,
    scale: f32 = 0.55,
    kind: u2 = 0,
    state: Base = .walk,
    state_left: f32 = 0,
    pending_die: bool = false,
    cooldown: f32 = 0,
    flash: f32 = 0,
    flip: bool = false,
    player: anim.Player = .{},
};

fn toRect(r: anim.SpriteSet.Rect) ui.draw.Rect {
    return .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h };
}

const View = struct {
    scale: f32,
    ox: f32,
    oy: f32,
};
const offscreen_view: View = .{ .scale = 1, .ox = 0, .oy = 0 };

/// Rendering paths kept for A/B: `legacy` builds one `gpu.World` sprite per quad, `full_sort`
/// sorts from scratch every frame instead of resorting last frame's order.
const Mode = struct {
    legacy: bool = false,
    full_sort: bool = false,
};

const Scene = struct {
    world: []const gpu.World,
    instances: []const gpu.SpriteInstance,
    view: View,
};

const Options = struct {
    mode: Mode = .{},
    action: union(enum) {
        window,
        check,
        video: []const u8,
        shot: []const u8,
    } = .window,
    count: usize = default_count,
    count_explicit: bool = false,
    seconds: f32 = 10,
    seconds_explicit: bool = false,

    fn parse(args: []const [:0]const u8) !Options {
        var o: Options = .{};
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (std.mem.eql(u8, arg, "--check")) {
                o.action = .check;
            } else if (std.mem.eql(u8, arg, "--legacy")) {
                o.mode.legacy = true;
            } else if (std.mem.eql(u8, arg, "--full-sort")) {
                o.mode.full_sort = true;
            } else if (std.mem.eql(u8, arg, "--window")) {
                o.action = .window;
            } else if (std.mem.eql(u8, arg, "--count")) {
                i += 1;
                if (i >= args.len) return error.InvalidArguments;
                o.count = try std.fmt.parseInt(usize, args[i], 10);
                o.count_explicit = true;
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

const Hud = struct {
    a: std.mem.Allocator,
    // apiEngine() captures this address, so the engine must not move.
    engine: *host.text.Engine,
    screen: ui.Screen,
    revision: u64 = 1,

    fn init(a: std.mem.Allocator, io: std.Io, show_hint: bool) !Hud {
        const engine = try a.create(host.text.Engine);
        errdefer a.destroy(engine);
        engine.* = try host.text.Engine.init(a, io, .{
            .atlas = .{},
            .assets = host.text.bundled_assets,
            .fallback = .none,
        });
        errdefer engine.deinit();
        _ = try engine.addStyle(.{ .name = "hud", .fonts = host.text.bundled_fonts, .size = 34, .mode = .sdf });
        const line: ui.uib.Node = .{ .end = 2, .component = null, .local = .{
            .name = "Line",
            .offset = .{ 36, 30 },
            .size = .{ .w = .{ .px = 1000 }, .h = .{ .px = 46 } },
            .text = .{ .style = "hud", .str = .{ .literal = "horde" }, .tint = "#D8F2FF", .wrap = .none },
        } };
        const root: ui.uib.Node = .{ .end = 3, .component = null, .local = .{ .name = "Root" } };
        const hint: ui.uib.Node = .{ .end = 3, .component = null, .local = .{
            .name = "Hint",
            .offset = .{ 36, 84 },
            .size = .{ .w = .{ .px = 1000 }, .h = .{ .px = 40 } },
            .text = .{ .style = "hud", .str = .{ .literal = "up/down count  |  space pause" }, .tint = "#7E93B5", .wrap = .none },
        } };
        const hinted = [_]ui.uib.Node{ root, line, hint };
        const plain = [_]ui.uib.Node{ .{ .end = 2, .component = null, .local = .{ .name = "Root" } }, line };
        const nodes: []const ui.uib.Node = if (show_hint) &hinted else &plain;
        const document: ui.uib.Document = .{
            .name = "Horde",
            .kind = .screen,
            .canvas = .{ arena_w, arena_h },
            .base = null,
            .root = 0,
            .exposes = &.{},
            .states = &.{},
            .behaviors = &.{},
        };
        const project: ui.Project = .{
            .arena = .init(a),
            .model = .{ .documents = &.{document}, .nodes = nodes, .textures = &.{} },
            .content_hash = 0,
        };
        const screen = try project.create(a, document.name, .{ .pixels = .{ arena_w, arena_h }, .engine = engine.apiEngine() });
        return .{ .a = a, .engine = engine, .screen = screen };
    }

    fn deinit(h: *Hud) void {
        h.screen.deinit();
        h.engine.deinit();
        h.a.destroy(h.engine);
    }

    fn setLine(h: *Hud, line: []const u8) void {
        h.screen.node(h.screen.runtime.publicId(1)).set(.text, .{ .literal = line }) catch {};
    }
};

const Demo = struct {
    a: std.mem.Allocator,
    io: std.Io,
    drawer: gpu.Drawer,
    set: anim.SpriteSet,
    sheet: gpu.SpriteSheet,
    mode: Mode,
    profile: gpu.Profile = .{ .clock = cpuTime },
    ents: []Entity,
    count: usize,
    rng: Rng,
    hero_flash: f32 = 0,
    paused: bool = false,
    world: []gpu.World,
    instances: []gpu.SpriteInstance,
    /// Kept across frames: the population is unchanged while `order_count == count`.
    order: []u32,
    order_count: usize = 0,
    sort_ns: u64 = 0,
    ys: []f32,
    scratch: []u32,
    /// One frame of sprite events for every entity, reused every step.
    events: []anim.Event,
    hud: ?Hud = null,
    hud_buf: [192]u8 = undefined,
    hud_timer: u32 = 0,
    frame_times: [60]u64 = @splat(0),
    frame_time_count: usize = 0,
    frame_time_head: usize = 0,
    played_mask: u32 = 0,
    impacts: u32 = 0,
    max_draws: usize = 0,
    max_quads: usize = 0,
    stats: ?gpu.Stats = null,
    /// Fractional animation milliseconds carried between steps.
    anim_ns: u64 = 0,
    /// Update time of the current tick, added to the render time in `frame`.
    update_ns: u64 = 0,

    fn init(a: std.mem.Allocator, io: std.Io, device: gpu.Device, count: usize, mode: Mode, with_hud: bool, show_hint: bool) !Demo {
        var d: Demo = .{
            .a = a,
            .io = io,
            .drawer = undefined,
            .set = undefined,
            .sheet = undefined,
            .mode = mode,
            .ents = &.{},
            .count = 0,
            .rng = Rng.init(0x484f524445),
            .world = &.{},
            .instances = &.{},
            .order = &.{},
            .ys = &.{},
            .scratch = &.{},
            .events = &.{},
        };
        d.set = try anim.SpriteSet.load(&blob);
        d.drawer = try gpu.Drawer.init(a, device, .{ .linear = true });
        errdefer d.drawer.deinit();
        d.sheet = try d.drawer.loadSpriteSheet(d.set, &page_pngs, .{});
        errdefer d.drawer.releaseSpriteSheet(d.sheet);
        d.ents = try a.alloc(Entity, max_count);
        errdefer a.free(d.ents);
        d.world = try a.alloc(gpu.World, max_count * 2 + 64);
        errdefer a.free(d.world);
        d.instances = try a.alloc(gpu.SpriteInstance, max_count * 2 + 2);
        errdefer a.free(d.instances);
        d.order = try a.alloc(u32, max_count + 1);
        errdefer a.free(d.order);
        d.ys = try a.alloc(f32, max_count + 1);
        errdefer a.free(d.ys);
        d.scratch = try a.alloc(u32, max_count + 1);
        errdefer a.free(d.scratch);
        d.events = try a.alloc(anim.Event, max_count + 8);
        errdefer a.free(d.events);
        d.count = @min(@max(count, 1), max_count);
        d.hud = if (with_hud) try Hud.init(a, io, show_hint) else null;
        for (d.ents, 0..) |*e, i| {
            e.* = .{};
            try d.place(e, @intCast(i % 3), true);
        }
        return d;
    }

    fn deinit(d: *Demo) void {
        if (d.hud) |*h| h.deinit();
        d.drawer.releaseSpriteSheet(d.sheet);
        d.drawer.deinit();
        d.a.free(d.events);
        d.a.free(d.scratch);
        d.a.free(d.ys);
        d.a.free(d.order);
        d.a.free(d.instances);
        d.a.free(d.world);
        d.a.free(d.ents);
    }

    fn playBase(d: *Demo, e: *Entity, base: Base, restart: bool, speed: f32) !void {
        const clip = clipFor(e.kind, base);
        try horde_set.play(&e.player, clip, .{ .restart = restart, .speed = speed });
        d.played_mask |= @as(u32, 1) << @intCast(@backingInt(clip));
    }

    fn pickTarget(d: *Demo, e: *Entity) void {
        if (d.rng.chance(0.7)) {
            const angle = d.rng.float01() * std.math.tau;
            const radius = 150 + d.rng.float01() * 250;
            e.tx = std.math.clamp(hero_x + @cos(angle) * radius, 40, arena_w - 40);
            e.ty = std.math.clamp(hero_y + @sin(angle) * radius * 1.15, 90, arena_h - 80);
        } else {
            e.tx = 50 + d.rng.float01() * (arena_w - 100);
            e.ty = 100 + d.rng.float01() * (arena_h - 180);
        }
    }

    fn place(d: *Demo, e: *Entity, kind: u2, initial: bool) !void {
        const edge = d.rng.below(4);
        if (initial) {
            e.x = 50 + d.rng.float01() * (arena_w - 100);
            e.y = 100 + d.rng.float01() * (arena_h - 180);
        } else switch (edge) {
            0 => {
                e.x = 40;
                e.y = 100 + d.rng.float01() * (arena_h - 180);
            },
            1 => {
                e.x = arena_w - 40;
                e.y = 100 + d.rng.float01() * (arena_h - 180);
            },
            2 => {
                e.x = 50 + d.rng.float01() * (arena_w - 100);
                e.y = 90;
            },
            else => {
                e.x = 50 + d.rng.float01() * (arena_w - 100);
                e.y = arena_h - 70;
            },
        }
        e.kind = kind;
        e.state = .walk;
        e.state_left = 0;
        e.pending_die = false;
        e.cooldown = d.rng.float01() * 1.5;
        e.flash = 0;
        e.speed = 110 + d.rng.float01() * 150;
        e.anim_speed = 0.82 + d.rng.float01() * 0.45;
        e.scale = 0.50 + d.rng.float01() * 0.20;
        e.player = .{};
        try d.playBase(e, .walk, true, e.anim_speed);
        // Random phase so the horde does not march in lockstep.
        var events: anim.EventSink = .{ .buffer = d.events };
        anim.Player.step(&e.player, d.set, d.rng.below(560), &events);
        std.debug.assert(events.overflow == 0);
        d.pickTarget(e);
        e.flip = e.tx < e.x;
    }

    fn setCount(d: *Demo, count: usize) void {
        d.count = std.math.clamp(count, 1, max_count);
    }

    fn startAttack(d: *Demo, e: *Entity) !void {
        e.state = .attack;
        e.state_left = attack_s;
        e.cooldown = 1.2 + d.rng.float01() * 2.2;
        try d.playBase(e, .attack, true, 1.0 + d.rng.float01() * 0.2);
        e.flip = hero_x < e.x;
    }

    fn startHit(d: *Demo, e: *Entity) !void {
        e.state = .hit;
        e.state_left = hit_s;
        e.pending_die = d.rng.chance(0.22);
        e.flash = 0.12;
        try d.playBase(e, .hit, true, 1.0 + d.rng.float01() * 0.25);
    }

    fn startDie(d: *Demo, e: *Entity) !void {
        e.state = .die;
        e.state_left = die_s;
        e.pending_die = false;
        e.flash = 0;
        try d.playBase(e, .die, true, 0.9 + d.rng.float01() * 0.2);
    }

    fn update(d: *Demo, dt_s: f32) !void {
        if (d.paused) return;
        d.hero_flash = @max(0, d.hero_flash - dt_s);
        // Carry the fractional millisecond so 60 Hz steps 16/17/17 ms.
        d.anim_ns += @intFromFloat(dt_s * @as(f32, std.time.ns_per_s));
        const step_ms: u32 = @intCast(d.anim_ns / std.time.ns_per_ms);
        d.anim_ns %= std.time.ns_per_ms;
        var events: anim.EventSink = .{ .buffer = d.events };
        for (d.ents[0..d.count]) |*e| {
            e.cooldown = @max(0, e.cooldown - dt_s);
            e.flash = @max(0, e.flash - dt_s);
            e.state_left = @max(0, e.state_left - dt_s);
            switch (e.state) {
                .walk => {
                    const dx = e.tx - e.x;
                    const dy = e.ty - e.y;
                    const dist = @sqrt(dx * dx + dy * dy);
                    if (dist < 20) {
                        d.pickTarget(e);
                    } else {
                        const move = @min(e.speed * dt_s, dist);
                        e.x = std.math.clamp(e.x + dx / dist * move, 30, arena_w - 30);
                        e.y = std.math.clamp(e.y + dy / dist * move, 70, arena_h - 50);
                        if (@abs(dx) > 2) e.flip = dx < 0;
                    }
                    const hx = e.x - hero_x;
                    const hy = e.y - hero_y;
                    if (e.cooldown <= 0 and hx * hx + hy * hy < 210 * 210) try d.startAttack(e);
                },
                .attack => if (e.state_left <= 0) {
                    e.state = .walk;
                    try d.playBase(e, .walk, true, e.anim_speed);
                },
                .hit => if (e.state_left <= 0) {
                    if (e.pending_die) {
                        try d.startDie(e);
                    } else {
                        e.state = .walk;
                        try d.playBase(e, .walk, true, e.anim_speed);
                    }
                },
                .die => if (e.state_left <= 0) try d.place(e, @intCast(d.rng.below(3)), false),
            }
            const start = events.len;
            anim.Player.step(&e.player, d.set, step_ms, &events);
            for (events.items()[start..]) |ev| {
                if (ev.id == @backingInt(horde_set.Event.impact)) {
                    d.hero_flash = 0.08;
                    d.impacts += 1;
                }
            }
        }
        std.debug.assert(events.overflow == 0);
        const attempts = d.count / 60 + 1;
        for (0..attempts) |_| {
            if (!d.rng.chance(0.55)) continue;
            var tries: usize = 0;
            while (tries < 8) : (tries += 1) {
                const e = &d.ents[d.rng.below(@intCast(d.count))];
                if (e.state == .hit or e.state == .die) continue;
                try d.startHit(e);
                break;
            }
        }
    }

    fn background(d: *Demo, view: View) usize {
        var n: usize = 0;
        d.world[n] = .{ .solid = .{ .dst = .{
            .x = view.ox + 10 * view.scale,
            .y = view.oy + 10 * view.scale,
            .w = (arena_w - 20) * view.scale,
            .h = (arena_h - 20) * view.scale,
        }, .tint = .{ .r = 12, .g = 20, .b = 36, .a = 255 }, .blend = .premultiplied_alpha } };
        n += 1;
        var gx: f32 = 120;
        while (gx < arena_w) : (gx += 120) {
            d.world[n] = .{ .solid = .{ .dst = .{
                .x = view.ox + gx * view.scale,
                .y = view.oy + 20 * view.scale,
                .w = @max(1, view.scale),
                .h = (arena_h - 40) * view.scale,
            }, .tint = .{ .r = 8, .g = 12, .b = 19, .a = 60 }, .blend = .premultiplied_alpha } };
            n += 1;
        }
        var gy: f32 = 120;
        while (gy < arena_h) : (gy += 120) {
            d.world[n] = .{ .solid = .{ .dst = .{
                .x = view.ox + 20 * view.scale,
                .y = view.oy + gy * view.scale,
                .w = (arena_w - 40) * view.scale,
                .h = @max(1, view.scale),
            }, .tint = .{ .r = 8, .g = 12, .b = 19, .a = 60 }, .blend = .premultiplied_alpha } };
            n += 1;
        }
        return n;
    }

    /// Order the sprites back to front. The hero rides along as `hero_sentinel`.
    fn sortBodies(d: *Demo) void {
        const t = cpuTime();
        const len = d.count + 1;
        for (d.ents[0..d.count], 0..) |e, i| d.ys[i] = e.y;
        // The sort indexes the key table by index value, sentinel included.
        d.ys[hero_sentinel] = hero_y + 30;
        if (!d.mode.legacy and !d.mode.full_sort and d.order_count == d.count) {
            anim.resortByY(d.order[0..len], d.ys, d.scratch[0..len]);
        } else {
            for (d.order[0..d.count], 0..) |*idx, i| idx.* = @intCast(i);
            d.order[d.count] = hero_sentinel;
            anim.sortByY(d.order[0..len], d.ys, d.scratch[0..len]);
        }
        d.order_count = d.count;
        d.sort_ns = cpuTime() - t;
    }

    fn build(d: *Demo, view: View) Scene {
        var n = d.background(view);
        d.sortBodies();
        const len = d.count + 1;
        if (!d.mode.legacy) return .{ .world = d.world[0..n], .instances = d.buildInstances(len), .view = view };

        for (d.ents[0..d.count]) |*e| {
            if (anim.Player.frame(e.player, d.set) == null) continue;
            const q = d.set.quad(shadow_region, .{
                .x = view.ox + e.x * view.scale,
                .y = view.oy + (e.y + 2) * view.scale,
                .scale = e.scale * view.scale,
            });
            d.world[n] = .{ .sprite = .{ .texture = d.sheet.texture, .layer = q.page, .src = toRect(q.src), .dst = toRect(q.dst), .tint = white, .blend = .premultiplied_alpha } };
            n += 1;
        }
        for (d.order[0..len]) |idx| {
            const body = d.bodyOf(idx) orelse continue;
            const q = d.set.quad(body.region, .{
                .x = view.ox + body.x * view.scale,
                .y = view.oy + body.y * view.scale,
                .scale = body.scale * view.scale,
                .flip_x = body.flip,
            });
            d.world[n] = .{ .sprite = .{
                .texture = d.sheet.texture,
                .layer = q.page,
                .src = toRect(q.src),
                .dst = toRect(q.dst),
                .tint = white,
                .blend = .premultiplied_alpha,
                .flash = .{ .r = 255, .g = 255, .b = 255, .a = body.flash },
            } };
            n += 1;
        }
        return .{ .world = d.world[0..n], .instances = &.{}, .view = view };
    }

    /// All shadows first, then the bodies in `order`, in arena units.
    fn buildInstances(d: *Demo, len: usize) []const gpu.SpriteInstance {
        var n: usize = 0;
        for (d.ents[0..d.count]) |*e| {
            if (anim.Player.frame(e.player, d.set) == null) continue;
            d.instances[n] = .{ .x = e.x, .y = e.y + 2, .scale = e.scale, .region = shadow_region };
            n += 1;
        }
        for (d.order[0..len]) |idx| {
            const body = d.bodyOf(idx) orelse continue;
            d.instances[n] = .{
                .x = body.x,
                .y = body.y,
                .scale = body.scale,
                .region = body.region,
                .flags = if (body.flip) gpu.SpriteInstance.flip_x else 0,
                .flash = body.flash,
            };
            n += 1;
        }
        return d.instances[0..n];
    }

    const Body = struct { region: u16, x: f32, y: f32, scale: f32, flip: bool, flash: u8 };

    fn bodyOf(d: *const Demo, idx: u32) ?Body {
        if (idx == hero_sentinel) return .{
            .region = hero_region,
            .x = hero_x,
            .y = hero_y,
            .scale = 1.15,
            .flip = false,
            .flash = @intFromFloat(std.math.clamp(d.hero_flash / 0.08, 0, 1) * 255),
        };
        const e = &d.ents[idx];
        return .{
            .region = anim.Player.frame(e.player, d.set) orelse return null,
            .x = e.x,
            .y = e.y,
            .scale = e.scale,
            .flip = e.flip,
            .flash = @intFromFloat(std.math.clamp(e.flash / 0.12, 0, 1) * 255),
        };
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
        std.mem.sort(u64, tmp[0..d.frame_time_count], {}, std.sort.asc(u64));
        return @as(f64, @floatFromInt(tmp[(d.frame_time_count - 1) / 2])) / 1e6;
    }

    fn refreshHud(d: *Demo) void {
        const h = &(d.hud orelse return);
        const s = d.stats orelse gpu.Stats{ .quads = 0, .draws = 0 };
        const line = std.fmt.bufPrint(&d.hud_buf, "{d} enemies  |  {d} draws  |  {d} quads  |  {d:.1} ms", .{
            d.count, s.draws, s.quads, d.medianMs(),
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

    fn fillLayers(d: *const Demo, scene: Scene, out: *[3]gpu.Layer) usize {
        out[0] = .{ .world = scene.world };
        if (d.mode.legacy) return 1;
        out[1] = .{ .sprites = .{
            .sheet = d.sheet,
            .instances = scene.instances,
            .origin = .{ scene.view.ox, scene.view.oy },
            .scale = scene.view.scale,
        } };
        return 2;
    }

    fn renderOffscreen(d: *Demo, target: gpu.Offscreen, scene: Scene, with_hud: bool) !gpu.Stats {
        var layers: [3]gpu.Layer = undefined;
        var count = d.fillLayers(scene, &layers);
        var text: ?gpu.Text = null;
        var hf: ui.Frame = undefined;
        if (with_hud) {
            if (d.hud) |*h| {
                h.screen.setCanvas(.{ arena_w, arena_h }, null);
                hf = try h.screen.collect();
                if (hf.changed) h.revision +%= 1;
                layers[count] = .{ .ui = .{
                    .commands = hf.list.commands,
                    .paint_table = hf.list.paint_table,
                    .canvas_scale = hf.canvas_scale,
                    .revision = h.revision,
                    .patched = hf.patched,
                } };
                count += 1;
                text = gpu.Text.capture(h.engine.apiEngine());
            }
        }
        const stats = try d.drawer.render(target, .{ .layers = layers[0..count], .text = text, .clear = bg, .profile = &d.profile });
        try d.drawer.wait();
        return stats;
    }

    fn renderWindow(d: *Demo, ctx: *host.app.Context) !gpu.Stats {
        const pixels = ctx.metrics.pixels;
        const scale = @min(pixels[0] / arena_w, pixels[1] / arena_h);
        const view: View = .{
            .scale = scale,
            .ox = (pixels[0] - arena_w * scale) * 0.5,
            .oy = (pixels[1] - arena_h * scale) * 0.5,
        };
        var layers: [3]gpu.Layer = undefined;
        var count = d.fillLayers(d.build(view), &layers);
        var text: ?gpu.Text = null;
        var hf: ui.Frame = undefined;
        if (d.hud) |*h| {
            h.screen.view = ctx.metrics.applyWithScaler(&h.screen.runtime, .letterbox);
            hf = try h.screen.collect();
            if (hf.changed) h.revision +%= 1;
            layers[count] = .{ .ui = .{
                .commands = hf.list.commands,
                .paint_table = hf.list.paint_table,
                .canvas_scale = hf.canvas_scale,
                .revision = h.revision,
                .patched = hf.patched,
            } };
            count += 1;
            text = gpu.Text.capture(h.engine.apiEngine());
        }
        return d.drawer.present(ctx.window, .{ .layers = layers[0..count], .text = text, .clear = bg });
    }
};

fn cpuTime() u64 {
    if (builtin.os.tag != .linux) return sdl.SDL_GetTicksNS();
    var time: std.c.timespec = undefined;
    if (std.c.clock_gettime(.THREAD_CPUTIME_ID, &time) != 0) return sdl.SDL_GetTicksNS();
    return @as(u64, @intCast(time.sec)) * std.time.ns_per_s + @as(u64, @intCast(time.nsec));
}

fn fullPath(a: std.mem.Allocator, path: []const u8) ![]u8 {
    const ext = std.fs.path.extension(path);
    if (ext.len == 0) return std.fmt.allocPrint(a, "{s}-full.mp4", .{path});
    return std.fmt.allocPrint(a, "{s}-full{s}", .{ path[0 .. path.len - ext.len], ext });
}

fn finishEncoder(io: std.Io, child: *std.process.Child) !void {
    child.stdin.?.close(io);
    child.stdin = null;
    const term = try child.wait(io);
    if (term != .exited or term.exited != 0) return error.EncoderFailed;
}

fn ensureParent(io: std.Io, path: []const u8) !void {
    if (std.fs.path.dirname(path)) |dir| {
        if (dir.len != 0) try std.Io.Dir.cwd().createDirPath(io, dir);
    }
}

fn runCheck(init: std.process.Init, count: usize, mode: Mode) !void {
    _ = sdl.SDL_SetHint(sdl.SDL_HINT_VIDEO_DRIVER, "offscreen");
    if (!sdl.SDL_Init(sdl.SDL_INIT_VIDEO)) return error.SdlInit;
    defer sdl.SDL_Quit();
    var device = gpu.Device.init() catch {
        std.debug.print("horde check skipped: {s}\n", .{sdl.SDL_GetError()});
        return;
    };
    defer device.deinit();
    var counter = std.testing.FailingAllocator.init(init.gpa, .{});
    const a = counter.allocator();
    var target = try gpu.Offscreen.init(device, 720, 1440);
    defer target.deinit();
    var demo = try Demo.init(a, init.io, device, count, mode, true, false);
    defer demo.deinit();
    if (demo.set.pages.len < 3) return error.ExpectedMultiplePages;
    for (0..30) |_| try demo.update(dt);
    for (0..150) |i| {
        // Distinct labels warm the text layout cache past its first growth.
        demo.recordTime((i + 1) * 100_000);
        demo.refreshHud();
        _ = try demo.renderOffscreen(target, demo.build(offscreen_view), true);
        try demo.update(dt);
    }
    demo.played_mask = 0;
    demo.impacts = 0;
    const baseline = counter.allocated_bytes;
    const start = cpuTime();
    var samples: [300]u64 = undefined;
    var stage: [6][300]u64 = undefined;
    var uploads: [3]usize = @splat(0);
    var seen_layers: std.StaticBitSet(page_count) = .empty;
    for (&samples, 0..) |*sample, i| {
        const t = cpuTime();
        try demo.update(dt);
        const updated = cpuTime();
        const scene = demo.build(offscreen_view);
        const built = cpuTime();
        demo.refreshHud();
        const stats = try demo.renderOffscreen(target, scene, true);
        sample.* = cpuTime() - t;
        const times = demo.profile.times;
        for (&stage, [_]u64{ updated - t, built - updated, demo.sort_ns, times.prepare, times.staging, times.encode }) |*column, value| column[i] = value;
        for (&uploads, [_]usize{ stats.vertex_upload_bytes, stats.paint_upload_bytes, stats.instance_upload_bytes }) |*sum, bytes| sum.* += bytes;
        for (scene.world) |command| {
            if (command == .sprite) seen_layers.set(command.sprite.layer);
        }
        for (scene.instances) |instance| seen_layers.set(demo.set.regions[instance.region].page);
        demo.recordTime(sample.*);
        demo.max_draws = @max(demo.max_draws, stats.draws);
        demo.max_quads = @max(demo.max_quads, stats.quads);
    }
    const total = cpuTime() - start;
    const allocated = counter.allocated_bytes - baseline;
    std.mem.sort(u64, &samples, {}, std.sort.asc(u64));
    const median = samples[(samples.len - 1) / 2];
    var medians: [6]f64 = undefined;
    for (&stage, &medians) |*column, *out| {
        std.mem.sort(u64, column, {}, std.sort.asc(u64));
        out.* = @as(f64, @floatFromInt(column[(column.len - 1) / 2])) / 1e6;
    }
    const world = try demo.renderOffscreen(target, demo.build(offscreen_view), false);
    const clips: u32 = (1 << (std.enums.values(horde_set.Clip).len)) - 1;
    std.debug.print(
        "horde check: 300 frames, {d} enemies, {d} atlas pages, {d} world draws, {d} draws max, {d} quads max, {d:.2} ms median CPU, {d:.2} ms total/frame, {d} allocation bytes, {d}/12 clips, {d} impacts\n",
        .{ demo.count, seen_layers.count(), world.draws, demo.max_draws, demo.max_quads, @as(f64, @floatFromInt(median)) / 1e6, @as(f64, @floatFromInt(total)) / 1e6 / 300, allocated, @popCount(demo.played_mask), demo.impacts },
    );
    std.debug.print(
        "horde timing ({s}{s}), median ms: update {d:.3}, build {d:.3} (sort {d:.3}), prepare {d:.3}, staging {d:.3}, encode {d:.3}; upload bytes/frame: vertex {d}, paint {d}, instance {d}\n",
        .{
            if (mode.legacy) "legacy" else "instanced", if (mode.full_sort or mode.legacy) ", full sort" else ", resort",
            medians[0],                                 medians[1],
            medians[2],                                 medians[3],
            medians[4],                                 medians[5],
            uploads[0] / 300,                           uploads[1] / 300,
            uploads[2] / 300,
        },
    );
    if (allocated != 0) return error.FrameAllocated;
    if (world.draws != 2) return error.WorldDraws;
    if (demo.max_draws > 3) return error.TooManyDraws;
    if (demo.played_mask != clips) return error.MissingClip;
    if (demo.impacts == 0) return error.NoImpact;
    if (seen_layers.count() != demo.set.pages.len) return error.MissingPage;
}

fn runShot(init: std.process.Init, opts: Options, path: []const u8) !void {
    _ = sdl.SDL_SetHint(sdl.SDL_HINT_VIDEO_DRIVER, "offscreen");
    if (!sdl.SDL_Init(sdl.SDL_INIT_VIDEO)) return error.SdlInit;
    defer sdl.SDL_Quit();
    var device = try gpu.Device.init();
    defer device.deinit();
    std.debug.print("GPU: {s}\n", .{device.name()});
    var target = try gpu.Offscreen.init(device, arena_w, arena_h);
    defer target.deinit();
    var demo = try Demo.init(init.gpa, init.io, device, opts.count, opts.mode, true, false);
    defer demo.deinit();
    for (0..150) |_| {
        const t = cpuTime();
        try demo.update(dt);
        demo.stats = try demo.renderOffscreen(target, demo.build(offscreen_view), true);
        demo.recordTime(cpuTime() - t);
    }
    demo.refreshHud();
    demo.stats = try demo.renderOffscreen(target, demo.build(offscreen_view), true);
    try ensureParent(init.io, path);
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
    var target = try gpu.Offscreen.init(device, arena_w, arena_h);
    defer target.deinit();
    var demo = try Demo.init(init.gpa, init.io, device, opts.count, opts.mode, true, false);
    defer demo.deinit();
    const a = init.arena.allocator();
    const full = try fullPath(a, path);
    try ensureParent(init.io, path);
    const frames: usize = @intFromFloat(opts.seconds * fps);
    var encoder = try std.process.spawn(init.io, .{
        .argv = &.{
            "ffmpeg",                                       "-hide_banner",                                             "-loglevel",     "warning",    "-nostdin",                "-y",
            "-f",                                           "rawvideo",                                                 "-pixel_format", "rgba",       "-video_size",             "1080x2160",
            "-framerate",                                   "60",                                                       "-i",            "pipe:0",     "-filter_complex_threads", "2",
            "-filter_complex",                              "[0:v]split=2[full][small];[small]scale=540:1080[discord]", "-map",          "[full]",     "-c:v",                    "libx264",
            "-threads",                                     "4",                                                        "-preset",       "veryfast",   "-crf",                    "20",
            "-pix_fmt",                                     "yuv420p",                                                  "-movflags",     "+faststart", "-g",                      "120",
            try std.fmt.allocPrint(a, "file:{s}", .{full}), "-map",                                                     "[discord]",     "-c:v",       "libx264",                 "-threads",
            "2",                                            "-preset",                                                  "veryfast",      "-crf",       "23",                      "-maxrate",
            "1700k",                                        "-bufsize",                                                 "800k",          "-pix_fmt",   "yuv420p",                 "-movflags",
            "+faststart",                                   try std.fmt.allocPrint(a, "file:{s}", .{path}),
        },
        .stdin = .pipe,
        .stdout = .ignore,
        .stderr = .inherit,
    });
    defer encoder.kill(init.io);
    for (0..90) |_| {
        try demo.update(dt);
        demo.stats = try demo.renderOffscreen(target, demo.build(offscreen_view), true);
        demo.recordTime(0);
        demo.hudTick();
    }
    const rgba = try init.gpa.alloc(u8, @as(usize, target.width) * target.height * 4);
    defer init.gpa.free(rgba);
    for (0..frames) |_| {
        const t = cpuTime();
        try demo.update(dt);
        demo.hudTick();
        demo.stats = try demo.renderOffscreen(target, demo.build(offscreen_view), true);
        demo.recordTime(cpuTime() - t);
        try target.readRgba(rgba);
        try encoder.stdin.?.writeStreamingAll(init.io, rgba);
    }
    try finishEncoder(init.io, &encoder);
    const small = (try std.Io.Dir.cwd().statFile(init.io, path, .{})).size;
    const large = (try std.Io.Dir.cwd().statFile(init.io, full, .{})).size;
    std.debug.print("Wrote {s} ({d} bytes) and {s} ({d} bytes), {d} frames\n", .{ path, small, full, large, frames });
    if (small >= 10_000_000) return error.DiscordCopyTooLarge;
}

var window_init: std.process.Init = undefined;
var window_opts: Options = .{};

const Window = struct {
    pub const config: host.app.Config = .{ .title = "GabKit horde", .width = 450, .height = 900 };
    demo: Demo = undefined,

    pub fn init(w: *Window, ctx: *host.app.Context, _: [][*c]u8) !void {
        w.demo = try Demo.init(window_init.gpa, window_init.io, ctx.device, window_opts.count, window_opts.mode, true, true);
    }

    pub fn event(w: *Window, ctx: *host.app.Context, e: host.app.Event) !void {
        switch (e) {
            .back => ctx.stop = true,
            .sdl => |ev| {
                if (ev.type != sdl.SDL_EVENT_KEY_DOWN or ev.key.repeat) return;
                if (ev.key.key == sdl.SDLK_ESCAPE) ctx.stop = true;
                if (ev.key.key == sdl.SDLK_SPACE) {
                    w.demo.paused = !w.demo.paused;
                    w.demo.hud_timer = 10;
                }
                if (ev.key.key == sdl.SDLK_UP and w.demo.count < max_count) {
                    w.demo.setCount(w.demo.count + 100);
                    w.demo.hud_timer = 10;
                }
                if (ev.key.key == sdl.SDLK_DOWN and w.demo.count > 100) {
                    w.demo.setCount(w.demo.count - 100);
                    w.demo.hud_timer = 10;
                }
            },
            else => {},
        }
    }

    pub fn tick(w: *Window, _: *host.app.Context, dt_s: f32) !void {
        const t = cpuTime();
        if (!w.demo.paused) try w.demo.update(dt_s);
        w.demo.update_ns = cpuTime() - t;
    }

    pub fn frame(w: *Window, ctx: *host.app.Context, _: f32) !void {
        w.demo.hudTick();
        const t = cpuTime();
        w.demo.stats = w.demo.renderWindow(ctx) catch |err| {
            if (err == error.SwapchainUnavailable) return;
            return err;
        };
        w.demo.recordTime(cpuTime() - t + w.demo.update_ns);
        w.demo.max_draws = @max(w.demo.max_draws, w.demo.stats.?.draws);
        w.demo.max_quads = @max(w.demo.max_quads, w.demo.stats.?.quads);
    }

    pub fn quit(w: *Window, _: *host.app.Context) void {
        w.demo.deinit();
    }
};

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    const usage =
        "usage: zig build horde -- [--count N] [--legacy] [--full-sort] [--check] [--shot FILE.png] [--video FILE.mp4 --seconds S]\n";
    if (args.len == 2 and std.mem.eql(u8, args[1], "--help")) {
        std.debug.print("{s}", .{usage});
        return;
    }
    const opts = Options.parse(args[1..]) catch |err| {
        std.debug.print("{s}", .{usage});
        return err;
    };
    switch (opts.action) {
        .check => runCheck(init, if (opts.count_explicit) opts.count else 1000, opts.mode) catch |err| {
            std.debug.print("horde check: {s}\n", .{@errorName(err)});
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
