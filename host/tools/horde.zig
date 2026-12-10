//! Horde: hundreds of frame-animated enemies on one atlas, sorted and batched.
const std = @import("std");
const host = @import("gk_host");
const gpu = host.gpu;
const sdl = host.sdl;
const ui = host.ui;
const anim = @import("gk_anim");
const Rng = @import("gk_rng").Rng;
const gk_assets = @import("gk_assets");
const baked = @import("assets");
const horde_set = baked.sprite_set_horde;
const common = @import("demo-common.zig");
const Hud = common.Hud;
const cpuTime = common.cpuTime;
const ensureParent = common.ensureParent;
const finishEncoder = common.finishEncoder;

/// Engine and game `std.log` lines also reach the dev tools console.
pub const std_options: std.Options = .{ .logFn = host.agent.logFn };

// The pack is baked by `gk-asset-bake` from the `horde.sprites` folder; its blob and pages are slices of this copy.
const pack_file = @embedFile("horde_pack");
const pack_bytes: [pack_file.len]u8 align(gk_assets.alignment) = pack_file.*;
const horde_id = @backingInt(baked.SpriteSet.horde);
const page_count = @import("horde_options").page_count;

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

const hw = host.profiler.hardware;

/// Hardware counts of one scope over the measured frames of `--check` (instructions per frame, ring of 300).
const HwStat = struct {
    instr: [300]u64 = @splat(0),
    cycles: u64 = 0,
    llc_miss: u64 = 0,
    n: usize = 0,

    fn add(s: *HwStat, delta: ?hw.Delta) void {
        const d = delta orelse return;
        if (!d.has(.instructions, .cycles) or !d.has(.llc_miss, .llc_miss)) return;
        s.instr[s.n % s.instr.len] = d.counts[@intFromEnum(hw.Event.instructions)];
        s.cycles += d.counts[@intFromEnum(hw.Event.cycles)];
        s.llc_miss += d.counts[@intFromEnum(hw.Event.llc_miss)];
        s.n += 1;
    }

    fn medianInstr(s: *const HwStat) u64 {
        var tmp = s.instr;
        const n = @min(s.n, tmp.len);
        if (n == 0) return 0;
        std.mem.sort(u64, tmp[0..n], {}, std.sort.asc(u64));
        return tmp[(n - 1) / 2];
    }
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
    /// A dissolve layer for dying enemies, the one effect the default path cannot draw (the hit flash is the default
    /// path's `Sprite.flash`). `--no-materials` fades them like any other enemy; `--legacy` has no sprite layers, so
    /// it implies `--no-materials`.
    materials: bool = true,
    /// Post-processing (docs/host.md "Render targets and post-processing"): bloom on hit sparks, a grade and a vignette
    /// over the world, a flash on a kill; the HUD stays crisp. `--post [off|low|medium|high]`; no tier picks the
    /// device's default (`Drawer.defaultPostQuality`).
    post: bool = false,
    post_tier: ?gpu.PostQuality = null,
    /// Night (docs/host.md "2D lighting"): a dark ambient, the hero's lantern, torches and a glow on each hit enemy, lit by
    /// the drawer's light target. `--lights [off|low|medium|high]`; no tier picks the device's default
    /// (`Drawer.defaultLightQuality`). Works with `--post` (then bloom sees the lit image) and without it.
    lights: bool = false,
    lights_tier: ?gpu.LightQuality = null,
};

/// The render columns `gpu.writeSprites` reads: one row per enemy and the hero at `hero_sentinel`, written by `update`
/// where an entity changes (`setRow`). A row whose clip is not playing has `live` 0. `dying` routes a row to the dissolve layer.
const Columns = struct {
    x: []f32 = &.{},
    y: []f32 = &.{},
    scale: []f32 = &.{},
    region: []u16 = &.{},
    flags: []u8 = &.{},
    flash: []u8 = &.{},
    live: []u8 = &.{},
    dying: []u8 = &.{},

    fn alloc(a: std.mem.Allocator) !Columns {
        var c: Columns = .{};
        errdefer c.free(a);
        inline for (@typeInfo(Columns).@"struct".field_names) |name| {
            @field(c, name) = try a.alloc(@typeInfo(@TypeOf(@field(c, name))).pointer.child, max_count + 1);
        }
        return c;
    }

    fn free(c: *Columns, a: std.mem.Allocator) void {
        inline for (@typeInfo(Columns).@"struct".field_names) |name| a.free(@field(c.*, name));
    }
};

const Scene = struct {
    world: []const gpu.World,
    instances: []const gpu.SpriteInstance,
    /// Dying enemies, drawn over `instances` with the dissolve material (empty without materials).
    dying: []const gpu.SpriteInstance = &.{},
    /// Bright additive quads on the enemies just hit: what the bloom picks up (empty without post).
    sparks: []const gpu.World = &.{},
    /// The night's lights (empty without lights).
    lights: gpu.LightLayer = .{},
    view: View,
};

const HordeTuning = struct {
    speed: f32 = 1,
    pub const tune = .{ .speed = .{ .min = 0, .max = 4, .step = 0.05, .unit = "x", .doc = "Simulation speed of the horde demo." } };
};

/// The values behind the demo's dev window (`dev.window`): a few rows of each kind.
const GameRows = struct {
    boost: f32 = 1,
    lives: u32 = 3,
    shield: bool = false,
    clicks: u32 = 0,
    runs: u32 = 0,
};

fn drawGameRows(w: *Window, rows: *host.devtools.Rows) void {
    const g = &w.game_rows;
    g.runs += 1;
    rows.text("Enemies {d}   presses {d}", .{ w.demo.count, w.presses });
    rows.valueIn("Boost", &g.boost, .{ .min = 0, .max = 4, .step = 0.1 });
    rows.value("Lives", &g.lives);
    rows.value("Shield", &g.shield);
    if (rows.button("Add a life")) {
        g.clicks += 1;
        g.lives += 1;
    }
}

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
    devtools_check: bool = false,
    /// `--devtools-shots WxH`: the dev tools screenshot script at that window size, into `artifacts/devui`.
    devtools_shots: ?[2]c_int = null,
    /// `--devtools-touch SCALE` with `--devtools-shots`: the touch layout at that zoom, opened by the three-finger gesture,
    /// into `artifacts/devui/touch-*.png`.
    devtools_touch: ?f32 = null,
    devtools_prof: if (host.devtools.enabled) []const u8 else void = if (host.devtools.enabled) "zig-out/bin/gk-prof" else {},
    tune_file: if (host.devtools.enabled) ?[]const u8 else void = if (host.devtools.enabled) null else {},

    fn parse(args: []const [*c]u8) !Options {
        var o: Options = .{};
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const arg = std.mem.span(args[i]);
            if (std.mem.eql(u8, arg, "--check")) {
                o.action = .check;
            } else if (std.mem.eql(u8, arg, "--devtools")) {
                o.devtools_check = true;
            } else if (std.mem.eql(u8, arg, "--devtools-shots")) {
                i += 1;
                if (i >= args.len) return error.InvalidArguments;
                const size = std.mem.span(args[i]);
                const x = std.mem.indexOfScalar(u8, size, 'x') orelse return error.InvalidArguments;
                o.devtools_check = true;
                o.action = .check;
                o.devtools_shots = .{ try std.fmt.parseInt(c_int, size[0..x], 10), try std.fmt.parseInt(c_int, size[x + 1 ..], 10) };
            } else if (std.mem.eql(u8, arg, "--devtools-touch")) {
                i += 1;
                if (i >= args.len) return error.InvalidArguments;
                o.devtools_touch = try std.fmt.parseFloat(f32, std.mem.span(args[i]));
            } else if (host.devtools.enabled and std.mem.eql(u8, arg, "--devtools-prof")) {
                i += 1;
                if (i >= args.len) return error.InvalidArguments;
                o.devtools_prof = std.mem.span(args[i]);
            } else if (std.mem.eql(u8, arg, "--legacy")) {
                o.mode.legacy = true;
            } else if (std.mem.eql(u8, arg, "--post")) {
                o.mode.post = true;
                if (i + 1 < args.len) {
                    if (std.meta.stringToEnum(gpu.PostQuality, std.mem.span(args[i + 1]))) |tier| {
                        o.mode.post_tier = tier;
                        i += 1;
                    }
                }
            } else if (std.mem.eql(u8, arg, "--lights")) {
                o.mode.lights = true;
                if (i + 1 < args.len) {
                    if (std.meta.stringToEnum(gpu.LightQuality, std.mem.span(args[i + 1]))) |tier| {
                        o.mode.lights_tier = tier;
                        i += 1;
                    }
                }
            } else if (std.mem.eql(u8, arg, "--no-materials")) {
                o.mode.materials = false;
            } else if (std.mem.eql(u8, arg, "--full-sort")) {
                o.mode.full_sort = true;
            } else if (std.mem.eql(u8, arg, "--window")) {
                o.action = .window;
            } else if (std.mem.eql(u8, arg, "--count")) {
                i += 1;
                if (i >= args.len) return error.InvalidArguments;
                o.count = try std.fmt.parseInt(usize, std.mem.span(args[i]), 10);
                o.count_explicit = true;
            } else if (std.mem.eql(u8, arg, "--seconds")) {
                i += 1;
                if (i >= args.len) return error.InvalidArguments;
                o.seconds = try std.fmt.parseFloat(f32, std.mem.span(args[i]));
                o.seconds_explicit = true;
            } else if (std.mem.eql(u8, arg, "--video")) {
                i += 1;
                if (i >= args.len) return error.InvalidArguments;
                o.action = .{ .video = std.mem.span(args[i]) };
            } else if (std.mem.eql(u8, arg, "--shot")) {
                i += 1;
                if (i >= args.len) return error.InvalidArguments;
                o.action = .{ .shot = std.mem.span(args[i]) };
            } else return error.InvalidArguments;
        }
        if (o.count == 0) return error.InvalidArguments;
        o.count = @min(o.count, max_count);
        if (!std.math.isFinite(o.seconds) or o.seconds <= 0) return error.InvalidArguments;
        if (o.seconds_explicit and std.meta.activeTag(o.action) != .video) return error.InvalidArguments;
        if (o.mode.legacy) o.mode.materials = false;
        if (o.mode.legacy and (o.mode.post or o.mode.lights)) return error.InvalidArguments;
        return o;
    }
};

const PostStage = enum { full, neutral, bloom };
const max_point_lights: usize = 96;
const night: ui.draw.Color = .{ .r = 30, .g = 40, .b = 84, .a = 255 };
const max_sparks: usize = 768;
const kill_flash_s: f32 = 0.22;
/// A crowd dies every few frames; without a cooldown the flash never decays and washes out the whole frame.
const kill_flash_cooldown_s: f32 = 1.5;

/// A 16 x 16 x 16 strip LUT: a gentle teal-shadow, warm-highlight grade with a touch of contrast.
fn gradeLut(out: *[16 * 16 * 16 * 4]u8) void {
    for (0..16) |g| for (0..256) |x| {
        const r = @as(f32, @floatFromInt(x % 16)) / 15;
        const gr = @as(f32, @floatFromInt(g)) / 15;
        const b = @as(f32, @floatFromInt(x / 16)) / 15;
        const luma = r * 0.3 + gr * 0.59 + b * 0.11;
        const c = [3]f32{
            r + (luma - 0.4) * 0.25 + 0.04,
            gr + (luma - 0.5) * 0.08,
            b + (0.5 - luma) * 0.22,
        };
        for (c, 0..) |v, k| {
            const contrast = (v - 0.5) * 1.12 + 0.5;
            out[(g * 256 + x) * 4 + k] = @intFromFloat(@round(std.math.clamp(contrast, 0, 1) * 255));
        }
        out[(g * 256 + x) * 4 + 3] = 255;
    };
}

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
    dying_len: usize = 0,
    dying: []gpu.SpriteInstance,
    dissolve_material: gpu.Material,
    /// Post state: the strip LUT, the sparks of this frame and the kill flash (seconds left).
    lut: ?gpu.Texture = null,
    sparks: []gpu.World,
    spark_len: usize = 0,
    kill_flash: f32 = 0,
    kill_flash_cooldown: f32 = 0,
    /// Light state: the frame's point lights, how many, and the clock the torches flicker by.
    lights: []gpu.PointLight,
    light_len: usize = 0,
    time_s: f32 = 0,
    /// What `postParams` fills: the whole chain, or one stage of it (the check's differential timing).
    post_stage: PostStage = .full,
    /// Kept across frames: the population is unchanged while `order_count == count`.
    order: []u32,
    order_count: usize = 0,
    sort_ns: u64 = 0,
    hw_on: bool = false,
    /// Time `sortBodies` spent reading counters this frame, taken out of the build stage's timing.
    hw_ns: u64 = 0,
    hw_sort: HwStat = .{},
    hw_build: HwStat = .{},
    hw_update: HwStat = .{},
    ys: []f32,
    cols: Columns = .{},
    scratch: []u32,
    keys: []u64,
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
            .dying = &.{},
            .dissolve_material = .dissolve(0, .{ .r = 255, .g = 150, .b = 40, .a = 255 }, 0.18, 3),
            .sparks = &.{},
            .lights = &.{},
            .order = &.{},
            .ys = &.{},
            .scratch = &.{},
            .keys = &.{},
            .events = &.{},
        };
        const pack = try gk_assets.Pack.parse(&pack_bytes);
        const blob = (pack.findKind(horde_id, .sprite_set) orelse return error.MissingSpriteSet).payload;
        var page_pngs: [page_count][]const u8 = undefined;
        for (&page_pngs, 0..) |*page, i| {
            page.* = (pack.findKind(gk_assets.pageId(horde_id, @intCast(i), false), .sprite_page) orelse return error.MissingSpritePage).payload;
        }
        // The pack holds exactly the pages this build expects.
        if (pack.find(gk_assets.pageId(horde_id, page_count, false)) != null) return error.UnexpectedSpritePage;
        d.set = try anim.SpriteSet.load(blob);
        d.drawer = try gpu.Drawer.init(a, device, .{ .linear = true, .gpu_timing = host.profiler.enabled and !gpu.Device.videoIsHeadless() });
        errdefer d.drawer.deinit();
        // Pipelines for every material are built here, never mid-frame.
        if (mode.materials and !mode.legacy) try d.drawer.enableMaterials();
        d.sheet = try d.drawer.loadSpriteSheet(d.set, &page_pngs, .{});
        errdefer d.drawer.releaseSpriteSheet(d.sheet);
        if (mode.post) {
            try d.drawer.enablePost(.{ .quality = mode.post_tier orelse d.drawer.defaultPostQuality() });
            var lut: [16 * 16 * 16 * 4]u8 = undefined;
            gradeLut(&lut);
            d.lut = try d.drawer.loadRgba(&lut, 256, 16, 1024);
        }
        errdefer if (d.lut) |lut| d.drawer.releaseTexture(lut);
        if (mode.lights) {
            try d.drawer.enableLighting(.{ .quality = mode.lights_tier orelse d.drawer.defaultLightQuality() });
            d.lights = try a.alloc(gpu.PointLight, max_point_lights);
        }
        errdefer a.free(d.lights);
        // Only the post mode draws sparks.
        d.sparks = if (mode.post) try a.alloc(gpu.World, max_sparks) else &.{};
        errdefer a.free(d.sparks);
        d.ents = try a.alloc(Entity, max_count);
        errdefer a.free(d.ents);
        d.world = try a.alloc(gpu.World, max_count * 2 + 64);
        errdefer a.free(d.world);
        d.instances = try a.alloc(gpu.SpriteInstance, max_count * 2 + 2);
        errdefer a.free(d.instances);
        d.dying = try a.alloc(gpu.SpriteInstance, max_count + 1);
        errdefer a.free(d.dying);
        d.order = try a.alloc(u32, max_count + 1);
        errdefer a.free(d.order);
        d.ys = try a.alloc(f32, max_count + 1);
        errdefer a.free(d.ys);
        d.cols = try Columns.alloc(a);
        errdefer d.cols.free(a);
        d.scratch = try a.alloc(u32, max_count + 1);
        errdefer a.free(d.scratch);
        d.keys = try a.alloc(u64, 2 * (max_count + 1));
        errdefer a.free(d.keys);
        d.events = try a.alloc(anim.Event, max_count + 8);
        errdefer a.free(d.events);
        d.count = @min(@max(count, 1), max_count);
        d.hud = if (with_hud) try Hud.init(a, io, .{ arena_w, arena_h }, "horde", if (show_hint) "up/down count  |  space pause" else null) else null;
        for (d.ents, 0..) |*e, i| {
            e.* = .{};
            try d.place(e, @intCast(i % 3), true);
        }
        d.refreshColumns();
        return d;
    }

    fn deinit(d: *Demo) void {
        if (d.hud) |*h| h.deinit();
        if (d.lut) |lut| d.drawer.releaseTexture(lut);
        d.drawer.releaseSpriteSheet(d.sheet);
        d.drawer.deinit();
        d.a.free(d.lights);
        d.a.free(d.sparks);
        d.a.free(d.events);
        d.a.free(d.scratch);
        d.a.free(d.keys);
        d.cols.free(d.a);
        d.a.free(d.ys);
        d.a.free(d.order);
        d.a.free(d.dying);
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
        d.refreshColumns();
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
        if (d.kill_flash_cooldown <= 0) {
            d.kill_flash = kill_flash_s;
            d.kill_flash_cooldown = kill_flash_cooldown_s;
        }
        try d.playBase(e, .die, true, 0.9 + d.rng.float01() * 0.2);
    }

    fn update(d: *Demo, dt_s: f32) !void {
        if (d.paused) return;
        d.time_s += dt_s;
        d.hero_flash = @max(0, d.hero_flash - dt_s);
        d.kill_flash = @max(0, d.kill_flash - dt_s);
        d.kill_flash_cooldown = @max(0, d.kill_flash_cooldown - dt_s);
        // Carry the fractional millisecond so 60 Hz steps 16/17/17 ms.
        d.anim_ns += @intFromFloat(dt_s * @as(f32, std.time.ns_per_s));
        const step_ms: u32 = @intCast(d.anim_ns / std.time.ns_per_ms);
        d.anim_ns %= std.time.ns_per_ms;
        var events: anim.EventSink = .{ .buffer = d.events };
        for (d.ents[0..d.count], 0..) |*e, i| {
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
            d.setRow(i, d.bodyOf(@intCast(i)));
        }
        std.debug.assert(events.overflow == 0);
        const attempts = d.count / 60 + 1;
        for (0..attempts) |_| {
            if (!d.rng.chance(0.55)) continue;
            var tries: usize = 0;
            while (tries < 8) : (tries += 1) {
                const k = d.rng.below(@intCast(d.count));
                const e = &d.ents[k];
                if (e.state == .hit or e.state == .die) continue;
                try d.startHit(e);
                d.setRow(k, d.bodyOf(@intCast(k)));
                break;
            }
        }
        d.setRow(hero_sentinel, d.bodyOf(hero_sentinel));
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
        const before = cpuTime();
        const hw_slot = if (d.hw_on) hw.scopeBegin() else hw.Slot{};
        const t = cpuTime();
        if (d.hw_on) d.hw_ns += t - before;
        const len = d.count + 1;
        // `setRow` keeps the keys (`ys`) current. The sort indexes the key table by index value, sentinel included.
        if (!d.mode.legacy and !d.mode.full_sort and d.order_count == d.count) {
            anim.resortByYKeyed(d.order[0..len], d.ys, d.keys[0 .. 2 * len]);
        } else {
            for (d.order[0..d.count], 0..) |*idx, i| idx.* = @intCast(i);
            d.order[d.count] = hero_sentinel;
            anim.sortByY(d.order[0..len], d.ys, d.scratch[0..len]);
        }
        d.order_count = d.count;
        const sorted = cpuTime();
        d.sort_ns = sorted - t;
        if (d.hw_on) {
            d.hw_sort.add(hw.scopeEnd(hw_slot));
            d.hw_ns += cpuTime() - sorted;
        }
    }

    fn build(d: *Demo, view: View) Scene {
        var scene = d.buildScene(view);
        if (d.mode.post) scene.sparks = d.buildSparks(view);
        if (d.mode.lights) scene.lights = d.buildLights(view);
        return scene;
    }

    /// The hero's lantern, six flickering torches and a short glow on every enemy just hit, in arena units: the layer's
    /// origin and scale carry them to the screen like the sprites.
    fn buildLights(d: *Demo, view: View) gpu.LightLayer {
        const t = d.time_s;
        var n: usize = 0;
        d.lights[n] = .{ .pos = .{ hero_x, hero_y - 40 }, .radius = 460, .color = .{ .r = 255, .g = 214, .b = 150, .a = 255 }, .intensity = 1.15 + 0.06 * @sin(t * 7), .falloff = 1.6 };
        n += 1;
        for (0..6) |i| {
            const fi: f32 = @floatFromInt(i);
            d.lights[n] = .{
                .pos = .{ if (i % 2 == 0) 110 else arena_w - 110, 260 + fi / 2 * 640 },
                .radius = 340,
                .color = .{ .r = 255, .g = 150, .b = 70, .a = 255 },
                .intensity = 0.95 + 0.12 * @sin(t * 9 + fi * 1.7) * @sin(t * 3.1 + fi),
                .falloff = 2,
            };
            n += 1;
        }
        for (d.ents[0..d.count]) |*e| {
            if (n == d.lights.len) break;
            if (e.state != .hit or e.state_left < hit_s - 0.12) continue;
            d.lights[n] = .{ .pos = .{ e.x, e.y - 70 * e.scale }, .radius = 150 * e.scale, .color = .{ .r = 255, .g = 236, .b = 150, .a = 255 }, .intensity = 1.2, .falloff = 1.5 };
            n += 1;
        }
        d.light_len = n;
        return .{ .ambient = night, .point = d.lights[0..n], .origin = .{ view.ox, view.oy }, .scale = view.scale };
    }

    /// Three bright additive quads on every enemy in the first moments of a hit.
    fn buildSparks(d: *Demo, view: View) []const gpu.World {
        var n: usize = 0;
        const spark: ui.draw.Color = .{ .r = 255, .g = 236, .b = 150, .a = 255 };
        for (d.ents[0..d.count], 0..) |*e, i| {
            if (e.state != .hit or e.state_left < hit_s - 0.12 or n + 3 > d.sparks.len) continue;
            const life = (hit_s - e.state_left) / 0.12;
            for (0..3) |k| {
                const angle = @as(f32, @floatFromInt(i % 7)) * 0.9 + @as(f32, @floatFromInt(k)) * 2.1;
                const reach = (14 + 26 * life) * e.scale * view.scale * 1.8;
                const size = (13 - 8 * life) * view.scale;
                d.sparks[n] = .{ .solid = .{
                    .dst = .{
                        .x = view.ox + e.x * view.scale + @cos(angle) * reach - size * 0.5,
                        .y = view.oy + (e.y - 70 * e.scale) * view.scale + @sin(angle) * reach - size * 0.5,
                        .w = size,
                        .h = size,
                    },
                    .tint = spark,
                    .blend = .additive,
                } };
                n += 1;
            }
        }
        d.spark_len = n;
        return d.sparks[0..n];
    }

    /// The chain's parameters this frame: plain data, no allocation. The stages are the check's differential timing.
    fn postParams(d: *const Demo) gpu.PostParams {
        const kill = d.kill_flash / kill_flash_s;
        const full: gpu.PostParams = .{
            .bloom = .{ .threshold = 0.72, .knee = 0.25, .intensity = 0.75, .scatter = 0.7 },
            .grade = .{ .lut = d.lut, .strength = 0.85 },
            .vignette = .{ .intensity = 0.55, .radius = 0.5, .softness = 0.5, .color = .{ .r = 4, .g = 6, .b = 18, .a = 255 } },
            .flash = .{ .color = .{ .r = 255, .g = 244, .b = 220, .a = 255 }, .amount = 0.18 * kill },
        };
        return switch (d.post_stage) {
            .full => full,
            .neutral => .{},
            .bloom => .{ .bloom = full.bloom },
        };
    }

    fn buildScene(d: *Demo, view: View) Scene {
        var n = d.background(view);
        d.sortBodies();
        const len = d.count + 1;
        if (!d.mode.legacy) return .{ .world = d.world[0..n], .instances = d.buildInstances(len), .dying = d.dying[0..d.dying_len], .view = view };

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

    /// Every row from the entities: at init and when the count grows (`update` keeps the rows current after that).
    fn refreshColumns(d: *Demo) void {
        for (0..d.count) |i| d.setRow(i, d.bodyOf(@intCast(i)));
        d.setRow(hero_sentinel, d.bodyOf(hero_sentinel));
    }

    /// One render row and its sort key, written where the entity changes (`update`), not once per build.
    fn setRow(d: *Demo, i: usize, body: ?Body) void {
        const c = &d.cols;
        d.ys[i] = if (i == hero_sentinel) hero_y + 30 else d.ents[i].y;
        const b = body orelse {
            c.live[i] = 0;
            return;
        };
        c.live[i] = 1;
        c.x[i] = b.x;
        c.y[i] = b.y;
        c.scale[i] = b.scale;
        c.region[i] = b.region;
        c.flags[i] = if (b.flip) gpu.SpriteInstance.flip_x else 0;
        c.flash[i] = b.flash;
        c.dying[i] = @intFromBool(b.dying);
    }

    /// All shadows first, then the bodies in `order`, in arena units.
    fn buildInstances(d: *Demo, len: usize) []const gpu.SpriteInstance {
        const c = &d.cols;
        const count = d.count;
        d.dying_len = 0;
        const shadows = gpu.writeSprites(d.instances, .{
            .x = c.x[0..count],
            .y = c.y[0..count],
            .scale = c.scale[0..count],
            .live = c.live[0..count],
        }, .{ .offset = .{ 0, 2 }, .defaults = .{ .region = shadow_region } });
        const bodies: gpu.SpriteColumns = .{ .x = c.x, .y = c.y, .scale = c.scale, .region = c.region, .flags = c.flags, .flash = c.flash, .live = c.live };
        const order = d.order[0..len];
        if (!d.mode.materials) return d.instances[0 .. shadows + gpu.writeSprites(d.instances[shadows..], bodies, .{ .order = order })];
        const written = gpu.writeSpritesSplit(d.instances[shadows..], .{ .mask = c.dying, .out = d.dying }, bodies, .{ .order = order });
        d.dying_len = written.split_len;
        return d.instances[0 .. shadows + written.len];
    }

    /// `flash` is the per-instance material amount: the hit flash, or for a dying enemy the dissolve progress.
    const Body = struct { region: u16, x: f32, y: f32, scale: f32, flip: bool, flash: u8, dying: bool = false };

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
            .flash = if (e.state == .die and d.mode.materials)
                @intFromFloat(std.math.clamp(1 - e.state_left / die_s, 0, 1) * 255)
            else
                @intFromFloat(std.math.clamp(e.flash / 0.12, 0, 1) * 255),
            .dying = e.state == .die,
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

    fn fillLayers(d: *const Demo, scene: Scene, out: *[8]gpu.Layer) usize {
        var n: usize = 0;
        // Post and lighting share the bracket: lighting alone gives it a world target and a composite with no effect.
        const bracket = d.mode.post or d.mode.lights;
        if (bracket) {
            out[n] = .post_world;
            n += 1;
        }
        out[n] = .{ .world = scene.world };
        n += 1;
        if (!d.mode.legacy) {
            out[n] = .{ .sprites = .{
                .sheet = d.sheet,
                .instances = scene.instances,
                .origin = .{ scene.view.ox, scene.view.oy },
                .scale = scene.view.scale,
            } };
            n += 1;
            if (d.mode.materials) {
                out[n] = .{ .sprites = .{
                    .sheet = d.sheet,
                    .instances = scene.dying,
                    .origin = .{ scene.view.ox, scene.view.oy },
                    .scale = scene.view.scale,
                    .material = d.dissolve_material,
                } };
                n += 1;
            }
        }
        if (d.mode.lights) {
            out[n] = .{ .lights = scene.lights };
            n += 1;
        }
        // After the lights: the sparks are emissive, drawn unlit so the night does not darken them, and they bloom.
        if (d.mode.post) {
            out[n] = .{ .world = scene.sparks };
            n += 1;
        }
        if (bracket) {
            out[n] = .{ .post = d.postParams() };
            n += 1;
        }
        return n;
    }

    fn renderOffscreen(d: *Demo, target: gpu.Offscreen, scene: Scene, with_hud: bool) !gpu.Stats {
        var layers: [9]gpu.Layer = undefined;
        var count = d.fillLayers(scene, layers[0..8]);
        var text: ?gpu.Text = null;
        if (with_hud) {
            if (d.hud) |*h| {
                h.screen.setCanvas(.{ arena_w, arena_h }, null);
                layers[count] = try h.layer();
                count += 1;
                text = gpu.Text.capture(h.engine.apiEngine());
            }
        }
        const stats = try d.drawer.render(target, .{ .layers = layers[0..count], .text = text, .clear = bg, .profile = &d.profile });
        try d.drawer.wait();
        return stats;
    }

    fn renderWindow(d: *Demo, ctx: *host.app.Context, dev: *host.devtools.Dev) !gpu.Stats {
        // The dev shell draws over the game, which never resizes.
        const play_metrics = ctx.metrics;
        const pixels = play_metrics.pixels;
        const scale = @min(pixels[0] / arena_w, pixels[1] / arena_h);
        const view: View = .{
            .scale = scale,
            .ox = (pixels[0] - arena_w * scale) * 0.5,
            .oy = (pixels[1] - arena_h * scale) * 0.5,
        };
        var layers: [11]gpu.Layer = undefined;
        const build_scope = host.profiler.scope("build");
        var count = d.fillLayers(d.build(view), layers[0..8]);
        build_scope.end();
        var text: ?gpu.Text = null;
        if (d.hud) |*h| {
            h.screen.view = play_metrics.applyWithScaler(&h.screen.runtime, .letterbox);
            layers[count] = try h.layer();
            count += 1;
            text = gpu.Text.capture(h.engine.apiEngine());
        }
        // F3 (or `gk-ctl profile show`) shows the frame profiler's graph and counters over the scene.
        const overlay = host.profiler.overlay(8, 8, @max(2, @round(pixels[0] / 225)));
        if (overlay.len != 0) {
            layers[count] = .{ .world = overlay };
            count += 1;
        }
        if (dev.frame(ctx)) |layer| {
            layers[count] = layer;
            count += 1;
        }
        const present_scope = host.profiler.scope("present");
        defer present_scope.end();
        const frame: gpu.Frame = .{ .layers = layers[0..count], .text = text, .clear = bg };
        const stats = try d.drawer.present(ctx.window, frame);
        host.agent.captureFrame(ctx, &d.drawer, frame);
        return stats;
    }
};

fn runCheck(init: std.process.Init, count: usize, mode: Mode) !void {
    _ = sdl.SDL_SetHint(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER);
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
    // A live build keeps the shader reloader running idle through the measured frames, on the counting allocator and polling every frame:
    // watching the built-in sources must cost no allocation once it is set up (docs/host.md "Live shaders").
    var reload: if (host.shader_reload.enabled) host.shader_reload.Reload else void = undefined;
    if (comptime host.shader_reload.enabled) {
        reload = try .init(a, .{ .drawer = &demo.drawer, .poll_ms = 1 });
        try reload.watchBuiltins(.{ .post = true, .scene3d = true, .ui = true });
        // An idle reloader that watches nothing would prove nothing.
        if (!reload.active() or reload.entries.items.len == 0) return error.ReloaderIdle;
    }
    defer if (comptime host.shader_reload.enabled) reload.deinit();
    const baseline = counter.allocated_bytes;
    const start = cpuTime();
    var samples: [300]u64 = undefined;
    var stage: [6][300]u64 = undefined;
    var uploads: [3]usize = @splat(0);
    var seen_layers: std.StaticBitSet(page_count) = .empty;
    var written: usize = 0;
    hw.open();
    defer hw.close();
    demo.hw_on = true;
    for (&samples, 0..) |*sample, i| {
        // The time stamps sit inside the counter scopes, so the timings below never include reading the counters; what
        // lies between a scope's last stamp and the next one is subtracted from the frame total.
        const upd_slot = if (demo.hw_on) hw.scopeBegin() else hw.Slot{};
        if (comptime host.shader_reload.enabled) reload.tick();
        const t = cpuTime();
        try demo.update(dt);
        const updated = cpuTime();
        if (demo.hw_on) demo.hw_update.add(hw.scopeEnd(upd_slot));
        const hw_slot = if (demo.hw_on) hw.scopeBegin() else hw.Slot{};
        const build_start = cpuTime();
        var excluded = build_start - updated;
        demo.hw_ns = 0;
        const scene = demo.build(offscreen_view);
        written = scene.instances.len + scene.dying.len;
        const built = cpuTime();
        if (demo.hw_on) demo.hw_build.add(hw.scopeEnd(hw_slot));
        excluded += cpuTime() - built + demo.hw_ns;
        demo.refreshHud();
        const stats = try demo.renderOffscreen(target, scene, true);
        sample.* = cpuTime() - t - excluded;
        const times = demo.profile.times;
        for (&stage, [_]u64{ updated - t, built - build_start - demo.hw_ns, demo.sort_ns, times.prepare, times.staging, times.encode }) |*column, value| column[i] = value;
        for (&uploads, [_]usize{ stats.vertex_upload_bytes, stats.paint_upload_bytes, stats.instance_upload_bytes }) |*sum, bytes| sum.* += bytes;
        for (scene.world) |command| {
            if (command == .sprite) seen_layers.set(command.sprite.layer);
        }
        for (scene.instances) |instance| seen_layers.set(demo.set.regions[instance.region].page);
        for (scene.dying) |instance| seen_layers.set(demo.set.regions[instance.region].page);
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
    if (demo.hw_build.n != 0) {
        const per = @as(f64, @floatFromInt(demo.hw_build.medianInstr())) / @as(f64, @floatFromInt(@max(written, 1)));
        std.debug.print(
            "horde hw (user-space, median of {d} frames): build {d} instr = {d:.2} per instance written ({d} instances), sort {d} instr, build cycles {d}/frame, build llc_miss {d}/frame, update {d} instr\n",
            .{ demo.hw_build.n, demo.hw_build.medianInstr(), per, written, demo.hw_sort.medianInstr(), demo.hw_build.cycles / demo.hw_build.n, demo.hw_build.llc_miss / demo.hw_build.n, demo.hw_update.medianInstr() },
        );
    } else std.debug.print("horde hw: counters unavailable\n", .{});
    if (allocated != 0) return error.FrameAllocated;
    // The world layer, the instanced layer and, with materials, the dissolve layer for dying enemies.
    const layer_draws: u32 = if (mode.materials and !mode.legacy) 3 else 2;
    if (world.draws != layer_draws) return error.WorldDraws;
    if (demo.max_draws > layer_draws + 1) return error.TooManyDraws;
    if (demo.played_mask != clips) return error.MissingClip;
    if (demo.impacts == 0) return error.NoImpact;
    if (seen_layers.count() != demo.set.pages.len) return error.MissingPage;
}

/// Median wall time of `n` frames, each rendered and waited for: with the GPU the bottleneck this is the GPU time of
/// the frame, which is the only way to price a pass here (SDL has no timestamp queries).
fn timeFrames(demo: *Demo, target: gpu.Offscreen, n: usize) !f64 {
    var samples: [64]u64 = undefined;
    std.debug.assert(n <= samples.len);
    for (0..4) |_| _ = try demo.renderOffscreen(target, demo.build(offscreen_view), true);
    for (samples[0..n]) |*sample| {
        const t = sdl.SDL_GetTicksNS();
        _ = try demo.renderOffscreen(target, demo.build(offscreen_view), true);
        sample.* = sdl.SDL_GetTicksNS() - t;
    }
    std.mem.sort(u64, samples[0..n], {}, std.sort.asc(u64));
    return @as(f64, @floatFromInt(samples[(n - 1) / 2])) / 1e6;
}

/// `--check --post`: the scene at every tier. Zero allocation per frame once warm, the documented pass counts, and the
/// price of each stage by differential timing (draw the same frozen frame with a stage on and off).
fn runPostCheck(init: std.process.Init, count: usize) !void {
    _ = sdl.SDL_SetHint(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER);
    if (!sdl.SDL_Init(sdl.SDL_INIT_VIDEO)) return error.SdlInit;
    defer sdl.SDL_Quit();
    var device = gpu.Device.init() catch {
        std.debug.print("horde post check skipped: {s}\n", .{sdl.SDL_GetError()});
        return;
    };
    defer device.deinit();
    std.debug.print("GPU: {s}\n", .{device.name()});
    var target = try gpu.Offscreen.init(device, 720, 1440);
    defer target.deinit();
    const tiers = [_]gpu.PostQuality{ .off, .low, .medium, .high };
    // Passes per frame: the world pass, the bloom chain (n down, n - 1 up), the main pass.
    const expected_passes = [_]usize{ 1, 2, 7, 11 };
    for (tiers, expected_passes) |tier, want| {
        var counter = std.testing.FailingAllocator.init(init.gpa, .{});
        var demo = try Demo.init(counter.allocator(), init.io, device, count, .{ .post = true, .post_tier = tier }, true, false);
        defer demo.deinit();
        for (0..30) |_| try demo.update(dt);
        for (0..150) |i| {
            demo.recordTime((i + 1) * 100_000);
            demo.refreshHud();
            _ = try demo.renderOffscreen(target, demo.build(offscreen_view), true);
            try demo.update(dt);
        }
        const baseline = counter.allocated_bytes;
        var stats: gpu.Stats = undefined;
        var draws_max: usize = 0;
        for (0..120) |_| {
            try demo.update(dt);
            demo.refreshHud();
            stats = try demo.renderOffscreen(target, demo.build(offscreen_view), true);
            draws_max = @max(draws_max, stats.draws);
        }
        const allocated = counter.allocated_bytes - baseline;
        const world = demo.drawer.post.width;
        const mips = demo.drawer.builtin.bloom.mip_count;
        // Freeze the frame, then time the stages.
        demo.paused = true;
        demo.kill_flash = kill_flash_s;
        const full_ms = try timeFrames(&demo, target, 24);
        if (tier == .off) {
            std.debug.print("horde post off: {d} passes ({d} post), {d} draws max, no target, {d} allocation bytes; GPU-bound {d:.2} ms/frame\n", .{ stats.passes, stats.post_passes, draws_max, allocated, full_ms });
        } else {
            demo.post_stage = .neutral;
            const neutral_ms = try timeFrames(&demo, target, 24);
            demo.post_stage = .bloom;
            const bloom_ms = try timeFrames(&demo, target, 24);
            demo.post_stage = .full;
            try demo.drawer.setPostConfig(.{ .quality = .off });
            const off_ms = try timeFrames(&demo, target, 24);
            try demo.drawer.setPostConfig(.{ .quality = tier });
            std.debug.print(
                "horde post {s}: {d} passes ({d} post), {d} draws max, world target {d}, {d} bloom mips, {d} allocation bytes; GPU-bound ms/frame: post off {d:.2}, target+composite {d:.2}, +bloom {d:.2}, full {d:.2} => target+composite {d:.2}, bloom {d:.2}, grade+vignette+flash {d:.2}\n",
                .{
                    @tagName(tier),        stats.passes,       stats.post_passes, draws_max,
                    world,                 mips,               allocated,         off_ms,
                    neutral_ms,            bloom_ms,           full_ms,           neutral_ms - off_ms,
                    bloom_ms - neutral_ms, full_ms - bloom_ms,
                },
            );
            // Every tier draws the world at the drawable's size.
            if (world != 720) return error.PostTargetSize;
        }
        if (allocated != 0) return error.FrameAllocated;
        if (stats.passes != want) return error.PostPassCount;
        if ((stats.post_passes != 0) != (tier != .off)) return error.PostPassCount;
        if (tier != .off and demo.spark_len == 0 and demo.impacts == 0) return error.NoSparks;
    }
}

/// `--check --lights`: the night at every tier. Zero allocation per frame once warm, the documented pass counts, the
/// light target's size, and the price of the lights by differential timing (the same frozen frame with lighting off).
fn runLightCheck(init: std.process.Init, count: usize, with_post: bool, post_tier: ?gpu.PostQuality) !void {
    _ = sdl.SDL_SetHint(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER);
    if (!sdl.SDL_Init(sdl.SDL_INIT_VIDEO)) return error.SdlInit;
    defer sdl.SDL_Quit();
    var device = gpu.Device.init() catch {
        std.debug.print("horde lights check skipped: {s}\n", .{sdl.SDL_GetError()});
        return;
    };
    defer device.deinit();
    std.debug.print("GPU: {s}\n", .{device.name()});
    var target = try gpu.Offscreen.init(device, 720, 1440);
    defer target.deinit();
    const tiers = [_]gpu.LightQuality{ .off, .low, .medium, .high };
    // Passes per frame with post off: the light pass, the world pass, the composite's main pass; none at the off tier. With
    // `--post` at medium the chain's seven passes (world, bloom levels, composite) plus the light pass.
    const post_passes: usize = 7;
    const expected_passes = if (with_post) [_]usize{ post_passes, post_passes + 1, post_passes + 1, post_passes + 1 } else [_]usize{ 1, 3, 3, 3 };
    const expected_edge = [_]u32{ 0, 180, 360, 360 };
    for (tiers, expected_passes, expected_edge) |tier, want, edge| {
        var counter = std.testing.FailingAllocator.init(init.gpa, .{});
        var demo = try Demo.init(counter.allocator(), init.io, device, count, .{ .lights = true, .lights_tier = tier, .post = with_post, .post_tier = if (with_post) (post_tier orelse .medium) else null }, true, false);
        defer demo.deinit();
        for (0..30) |_| try demo.update(dt);
        for (0..150) |i| {
            demo.recordTime((i + 1) * 100_000);
            demo.refreshHud();
            _ = try demo.renderOffscreen(target, demo.build(offscreen_view), true);
            try demo.update(dt);
        }
        const baseline = counter.allocated_bytes;
        var stats: gpu.Stats = undefined;
        var draws_max: usize = 0;
        var lights_max: usize = 0;
        for (0..120) |_| {
            try demo.update(dt);
            demo.refreshHud();
            stats = try demo.renderOffscreen(target, demo.build(offscreen_view), true);
            draws_max = @max(draws_max, stats.draws);
            lights_max = @max(lights_max, stats.lights);
        }
        const allocated = counter.allocated_bytes - baseline;
        const size = demo.drawer.lightTargetSize();
        demo.paused = true;
        const on_ms = try timeFrames(&demo, target, 24);
        try demo.drawer.setLightConfig(.{ .quality = .off });
        const off_ms = try timeFrames(&demo, target, 24);
        try demo.drawer.setLightConfig(.{ .quality = tier });
        std.debug.print(
            "horde lights{s} {s}: {d} lights max ({d} dropped last frame), light target {d}x{d}, {d} passes ({d} light, {d} post), {d} draws max, {d} allocation bytes; GPU-bound ms/frame: lights off {d:.2}, lit {d:.2} => lights {d:.2}\n",
            .{ if (with_post) " + post" else "", @tagName(tier), lights_max, stats.lights_dropped, size[0], size[1], stats.passes, stats.light_passes, stats.post_passes, draws_max, allocated, off_ms, on_ms, on_ms - off_ms },
        );
        if (allocated != 0) return error.FrameAllocated;
        if (stats.passes != want) return error.LightPassCount;
        if (size[0] != edge) return error.LightTargetSize;
        if ((stats.light_passes != 0) != (tier != .off)) return error.LightPassCount;
        if (tier != .off and lights_max == 0) return error.NoLights;
    }
}

fn runShot(init: std.process.Init, opts: Options, path: []const u8) !void {
    _ = sdl.SDL_SetHint(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER);
    if (!sdl.SDL_Init(sdl.SDL_INIT_VIDEO)) return error.SdlInit;
    defer sdl.SDL_Quit();
    var device = try gpu.Device.init();
    defer device.deinit();
    std.debug.print("GPU: {s}\n", .{device.name()});
    var target = try gpu.Offscreen.init(device, arena_w, arena_h);
    defer target.deinit();
    var demo = try Demo.init(init.gpa, init.io, device, opts.count, opts.mode, true, false);
    defer demo.deinit();
    var offline_dev: host.devtools.Dev = .{};
    var offline_tuning: HordeTuning = .{};
    var offline_ctx: if (host.devtools.enabled) host.app.Context else void = undefined;
    const scope: ?host.devtools.builtins.Scope = if (host.devtools.enabled and opts.tune_file != null) blk: {
        offline_ctx = .{
            .window = undefined,
            .device = device,
            .metrics = undefined,
            .pointer = .init(Window.config.input_policy),
            .origin = 0,
            .tune_file = opts.tune_file,
        };
        try offline_dev.init(init.gpa, .{});
        errdefer offline_dev.deinit();
        errdefer offline_ctx.agent.deinit();
        try host.tune.register(&offline_dev, "horde", &offline_tuning);
        try offline_dev.attach(&offline_ctx);
        errdefer offline_dev.detach(&offline_ctx);
        try offline_dev.boundary(&offline_ctx, dt);
        break :blk host.devtools.builtins.enter(&offline_ctx);
    } else null;
    defer if (scope) |active| {
        active.leave();
        offline_dev.detach(&offline_ctx);
        offline_dev.deinit();
        offline_ctx.agent.deinit();
    };
    // No frame times are recorded: the HUD's median would print this machine's load into the picture, and shots must
    // match byte for byte across runs (the HUD reads 0.0 ms here).
    for (0..150) |_| {
        try demo.update(dt * offline_tuning.speed);
        demo.stats = try demo.renderOffscreen(target, demo.build(offscreen_view), true);
    }
    demo.refreshHud();
    // A kill's flash would wash the frame out; the shot shows the standing look (grade, vignette, bloom).
    demo.kill_flash = 0;
    demo.stats = try demo.renderOffscreen(target, demo.build(offscreen_view), true);
    try ensureParent(init.io, path);
    const path_z = try init.arena.allocator().allocSentinel(u8, path.len, 0);
    @memcpy(path_z, path);
    try target.writePng(init.gpa, path_z);
    std.debug.print("Wrote {s}\n", .{path});
}

fn runVideo(init: std.process.Init, opts: Options, path: []const u8) !void {
    _ = sdl.SDL_SetHint(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER);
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
    const full = try common.fullPath(a, path);
    try ensureParent(init.io, path);
    const frames: usize = @intFromFloat(opts.seconds * fps);
    var encoder = try common.spawnEncoder(init.io, a, path, full, "1080x2160", "540:1080");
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

var check_capture_path: ?[]const u8 = null;

const Window = struct {
    pub const config: host.app.Config = .{ .title = "GabKit horde", .width = 450, .height = 900, .profiler_key = sdl.SDLK_F3, .gpa = std.heap.c_allocator };
    demo: Demo = undefined,
    dev: host.devtools.Dev = .{},
    /// The World window's content in the `--devtools-shots` run: a small World of the demo's own, browsed through the same
    /// source the engine installs.
    shot_world: if (host.devtools.enabled) ShotWorld else void = undefined,
    tuning: if (host.devtools.enabled) HordeTuning else void = if (host.devtools.enabled) .{} else {},
    touched: bool = false,
    presses: u32 = 0,
    /// What the demo's own dev window edits and counts, for the `--devtools` checks.
    game_rows: GameRows = .{},

    pub fn init(w: *Window, ctx: *host.app.Context, _: [][*c]u8) !void {
        w.* = .{};
        w.demo = try Demo.init(ctx.gpa, window_init.io, ctx.device, window_opts.count, window_opts.mode, true, true);
        errdefer w.demo.deinit();
        if (host.devtools.enabled) {
            if (window_opts.devtools_check) {
                const size = window_opts.devtools_shots orelse .{ 960, 640 };
                if (!sdl.SDL_SetWindowSize(ctx.window, size[0], size[1])) return error.DevtoolsWindowSize;
            }
            try w.dev.init(ctx.gpa, .{ .touch_ui = if (window_opts.devtools_touch != null) .always else .auto, .touch_scale = window_opts.devtools_touch });
            if (window_opts.devtools_touch != null) ctx.fingers_cfg = .{};
            errdefer if (ctx.dev == null) w.dev.deinit();
            try host.tune.register(&w.dev, "horde", &w.tuning);
            if (window_opts.devtools_shots != null) {
                w.shot_world = .{};
                for (0..6) |i| _ = try w.shot_world.crates.add(.{ .hp = @intCast(40 + 9 * i), .team = if (i % 2 == 0) .cat else .dog, .burning = i == 3 });
                w.dev.commands.world = host.devtools.world_source.of(ShotWorld, &w.shot_world);
            }
            try w.dev.window("horde_game", .{ .title = "Horde", .rows = 8 }, w, drawGameRows);
            try w.dev.command("set_enemy_count", setEnemyCount, w, .{ .doc = "Set the number of enemies in the demo.", .example = "gk-ctl call set_enemy_count --json '{\"n\":300}'" });
            if (window_opts.devtools_check) {
                try w.dev.command("dt1.expect_speed", expectSpeed, w, .{});
                try w.dev.command("dt1.expect_count", expectCount, w, .{});
                try w.dev.command("dt1.expect_surface", expectSurface, w, .{});
                try w.dev.command("dt1.window", windowAction, w, .{});
                try w.dev.command("dt1.world_go", worldGo, w, .{});
                try w.dev.command("dt1.expect_open", expectOpen, w, .{});
                try w.dev.command("dt1.drag_window", dragWindow, w, .{});
                try w.dev.command("dt1.expect_layout", expectLayout, w, .{});
                try w.dev.command("dt1.expect_tabs", expectTabs, w, .{});
                try w.dev.command("dt1.expect_dock", expectDock, w, .{});
                try w.dev.command("dt1.expect_shown", expectShown, w, .{});
                try w.dev.command("dt1.expect_width", expectWidth, w, .{});
                try w.dev.command("dt1.expect_middle", expectMiddle, w, .{});
                try w.dev.command("dt1.expect_game", expectGame, w, .{});
                try w.dev.command("dt1.click_game", clickGame, w, .{});
                try w.dev.command("dt1.expect_collapsed", expectCollapsed, w, .{});
                try w.dev.command("dt1.expect_rect", expectRect, w, .{});
                try w.dev.command("dt1.opacity", setOpacity, w, .{});
                try w.dev.command("dt1.expect_presses", expectPresses, w, .{});
                try w.dev.command("dt1.expect_focus", expectFocus, w, .{});
                try w.dev.command("dt1.fill_log", fillLog, w, .{});
                try w.dev.command("dt1.allocs", measureAllocs, w, .{});
                try w.dev.command("dt1.replace_overrides", replaceOverrides, w, .{});
                if (host.profiler.enabled) {
                    try w.dev.command("dt1.expect_profile", expectProfile, w, .{});
                    try w.dev.command("dt1.expect_capture", expectCapture, w, .{});
                }
            }
            try w.dev.attach(ctx);
            w.dev.onTouch(w, markTouched);
        }
    }

    fn markTouched(w: *Window) void {
        w.touched = true;
    }

    fn setEnemyCount(w: *Window, n: usize) !void {
        if (n < 1 or n > max_count) return error.InvalidEnemyCount;
        w.demo.setCount(n);
    }

    fn expectSpeed(w: *Window, n: f32) !void {
        if (w.tuning.speed != n) return error.UnexpectedSpeed;
    }

    fn expectCount(w: *Window, n: usize) !void {
        if (w.demo.count != n or !w.touched) return error.UnexpectedCountOrTouch;
    }

    fn expectSurface(w: *Window, panel: bool, console: bool) !void {
        const dev = &w.dev;
        if (dev.panel_open != panel or dev.console_open != console or dev.visible() != (panel or console))
            return error.UnexpectedSurface;
    }

    /// Whether any shell field holds keyboard focus: a closed window or a press on the game must clear it.
    fn expectFocus(w: *Window, on: bool) !void {
        const panel = w.dev.panel orelse return error.MissingPanel;
        const focused = panel.search.isFocused() or panel.edit.isFocused() or panel.controls.focused() != null;
        if (focused != on) return error.UnexpectedFocus;
    }

    fn windowIndex(w: *Window, name: []const u8) !struct { *@TypeOf(w.dev.panel.?.set), usize } {
        const panel = w.dev.panel orelse return error.MissingPanel;
        return .{ &panel.set, panel.set.index(name) orelse return error.UnknownWindow };
    }

    /// `name` is tunables, profiler, world or console; `action` is open, close, collapse or expand.
    fn windowAction(w: *Window, name: []const u8, action: []const u8) !void {
        const set, const i = try windowIndex(w, name);
        if (std.mem.eql(u8, action, "open")) {
            set.show(i);
        } else if (std.mem.eql(u8, action, "close")) {
            set.hide(i);
        } else if (std.mem.eql(u8, action, "collapse")) {
            set.setCollapsed(i, true);
        } else if (std.mem.eql(u8, action, "expand")) {
            set.setCollapsed(i, false);
        } else return error.UnknownAction;
    }

    /// Moves the World window to a path (`-` is the root), as a click on a row would.
    fn worldGo(w: *Window, path: []const u8) !void {
        const panel = w.dev.panel orelse return error.MissingPanel;
        panel.world_view.goTo(if (std.mem.eql(u8, path, "-")) "" else path);
    }

    fn expectOpen(w: *Window, name: []const u8, on: bool) !void {
        const set, const i = try windowIndex(w, name);
        if (set.open(i) != on) return error.UnexpectedWindowOpen;
    }

    /// Drags a window by its title bar through the set's own press, move and release, as a pointer would: `target` is `left`,
    /// `right`, `bottom`, `float` (the middle of the game) or `tab:NAME` (the title bar of that window).
    fn dragWindow(w: *Window, name: []const u8, target: []const u8) !void {
        const set, const i = try windowIndex(w, name);
        const b = set.bounds;
        // The target is raised first so nothing covers its title bar, then the dragged window comes to the front.
        if (std.mem.startsWith(u8, target, "tab:")) set.raise(set.index(target[4..]) orelse return error.UnknownWindow);
        set.show(i);
        var x = b.x + b.w / 2;
        var y = b.y + b.h / 2;
        if (std.mem.eql(u8, target, "left")) {
            x = b.x + 8;
        } else if (std.mem.eql(u8, target, "right")) {
            x = b.x + b.w - 8;
        } else if (std.mem.eql(u8, target, "bottom")) {
            y = b.y + b.h - 8;
        } else if (std.mem.startsWith(u8, target, "tab:")) {
            const other = set.index(target[4..]) orelse return error.UnknownWindow;
            const r = set.items[other].state.rect;
            x = r.x + 24;
            y = r.y + 10;
        } else if (!std.mem.eql(u8, target, "float")) return error.UnknownTarget;
        const r = set.items[i].state.rect;
        const hit = set.press(r.x + 24, r.y + 10) orelse return error.DragMissedWindow;
        if (hit.window != i) return error.DragMissedWindow;
        // Out to the middle first: a short move would stay under the drag slop and count as a click.
        _ = set.move(b.x + b.w / 2, b.y + b.h / 2);
        _ = set.move(x, y);
        _ = set.release();
    }

    /// Every open window is wholly inside the bounds and drawn where its state says; docked columns leave the game its room.
    fn expectLayout(w: *Window) !void {
        const panel = w.dev.panel orelse return error.MissingPanel;
        const set = &panel.set;
        const b = set.bounds;
        var left: f32 = b.x;
        var right: f32 = b.x + b.w;
        for (set.items, 0..) |item, i| {
            if (!set.open(i)) continue;
            const r = item.state.rect;
            if (r.x < b.x - 0.5 or r.y < b.y - 0.5 or r.x + r.w > b.x + b.w + 0.5 or r.y + r.h > b.y + b.h + 0.5) {
                std.debug.print("window {s} is at {d} {d} {d} {d}, outside the bounds {d} {d} {d} {d}\n", .{ item.name, r.x, r.y, r.w, r.h, b.x, b.y, b.w, b.h });
                return error.WindowOutsideBounds;
            }
            const shown = set.shown(i);
            const node = (try panel.screen.read(item.binding.?.frame)).rect;
            if (@abs(node.x - shown.x) > 1.5 or @abs(node.y - shown.y) > 1.5 or @abs(node.w - shown.w) > 1.5 or @abs(node.h - shown.h) > 1.5) {
                std.debug.print("window {s} is drawn at {d} {d} {d} {d}, its state is {d} {d} {d} {d}\n", .{ item.name, node.x, node.y, node.w, node.h, shown.x, shown.y, shown.w, shown.h });
                return error.UnexpectedWindowNodeRect;
            }
            if (item.state.dock == .left) left = @max(left, r.x + r.w);
            if (item.state.dock == .right) right = @min(right, r.x);
        }
        const room = @min(160, b.w * 0.25);
        if (right - left < room - 0.5) {
            std.debug.print("the game has {d} px between the columns, expected {d}\n", .{ right - left, room });
            return error.NoRoomForTheGame;
        }
    }

    fn expectTabs(w: *Window, name: []const u8, n: usize) !void {
        const set, const i = try windowIndex(w, name);
        if (set.tabCount(i) != n) {
            std.debug.print("window {s} has {d} tabs, expected {d}\n", .{ name, set.tabCount(i), n });
            return error.UnexpectedTabs;
        }
    }

    fn expectDock(w: *Window, name: []const u8, dock: []const u8) !void {
        const set, const i = try windowIndex(w, name);
        if (!std.mem.eql(u8, @tagName(set.items[i].state.dock), dock)) return error.UnexpectedDock;
    }

    /// `name` is the shown tab of its group (or a window of its own that is open).
    fn expectShown(w: *Window, name: []const u8) !void {
        const set, const i = try windowIndex(w, name);
        if (!set.open(i)) return error.WindowNotShown;
    }

    /// The window's stored width, within a pixel and a half.
    fn expectWidth(w: *Window, name: []const u8, width: f32) !void {
        const set, const i = try windowIndex(w, name);
        if (@abs(set.items[i].state.rect.w - width) > 1.5) {
            std.debug.print("window {s} is {d} wide, expected {d}\n", .{ name, set.items[i].state.rect.w, width });
            return error.UnexpectedWindowWidth;
        }
    }

    /// A press in the free middle of the screen (between the columns, above the bottom strip) hits no window.
    fn expectMiddle(w: *Window) !void {
        const panel = w.dev.panel orelse return error.MissingPanel;
        const set = &panel.set;
        var left: f32 = set.bounds.x;
        var right: f32 = set.bounds.x + set.bounds.w;
        var bottom: f32 = set.bounds.y + set.bounds.h;
        for (set.items, 0..) |item, i| {
            if (!set.open(i)) continue;
            const r = item.state.rect;
            switch (item.state.dock) {
                .left => left = @max(left, r.x + r.w),
                .right => right = @min(right, r.x),
                .bottom => bottom = @min(bottom, r.y),
                .float => {},
            }
        }
        // A floating window may stand in the middle; a docked one never does.
        const hit = set.at((left + right) / 2, (set.bounds.y + bottom) / 2) orelse return;
        if (set.items[hit.window].state.dock != .float) return error.MiddleIsNotTheGame;
    }

    /// `what` is `runs`, `clicks` or `lives`, `min` the least it may be.
    fn expectGame(w: *Window, what: []const u8, min: u32) !void {
        const value: u32 = if (std.mem.eql(u8, what, "runs")) w.game_rows.runs else if (std.mem.eql(u8, what, "clicks")) w.game_rows.clicks else if (std.mem.eql(u8, what, "lives")) w.game_rows.lives else return error.UnknownValue;
        if (value < min) {
            std.debug.print("game {s} is {d}, expected at least {d}\n", .{ what, value, min });
            return error.UnexpectedGameValue;
        }
    }

    /// Presses the dev window's "Add a life" button as a click on its row would.
    fn clickGame(w: *Window) !void {
        w.dev.game_windows[0].rows.queueClick(4);
        w.dev.game_windows[0].wake = true;
    }

    fn expectCollapsed(w: *Window, name: []const u8, on: bool) !void {
        const set, const i = try windowIndex(w, name);
        if (set.items[i].state.collapsed != on) return error.UnexpectedWindowCollapse;
    }

    /// The window's stored rectangle, within a pixel and a half; an open window's frame node must be drawn there too.
    fn expectRect(w: *Window, name: []const u8, x: f32, y: f32, width: f32, height: f32) !void {
        const set, const i = try windowIndex(w, name);
        const r = set.items[i].state.rect;
        const tolerance = 1.5;
        if (@abs(r.x - x) > tolerance or @abs(r.y - y) > tolerance or @abs(r.w - width) > tolerance or @abs(r.h - height) > tolerance) {
            std.debug.print("window {s} is at {d} {d} {d} {d}, expected {d} {d} {d} {d}\n", .{ name, r.x, r.y, r.w, r.h, x, y, width, height });
            return error.UnexpectedWindowRect;
        }
        if (!set.open(i)) return;
        const panel = w.dev.panel.?;
        const shown = set.shown(i);
        const node = (try panel.screen.read(set.items[i].binding.?.frame)).rect;
        if (@abs(node.x - shown.x) > tolerance or @abs(node.y - shown.y) > tolerance or @abs(node.w - shown.w) > tolerance or @abs(node.h - shown.h) > tolerance) {
            std.debug.print("window {s} is drawn at {d} {d} {d} {d}, its state is {d} {d} {d} {d}\n", .{ name, node.x, node.y, node.w, node.h, shown.x, shown.y, shown.w, shown.h });
            return error.UnexpectedWindowNodeRect;
        }
    }

    fn setOpacity(w: *Window, name: []const u8, opacity: f32) !void {
        const set, const i = try windowIndex(w, name);
        set.setOpacity(i, opacity);
    }

    /// Presses that reached the game: one outside every window and strip, none through a window.
    fn expectPresses(w: *Window, n: u32) !void {
        if (w.presses != n) {
            std.debug.print("{d} presses reached the game, expected {d}\n", .{ w.presses, n });
            return error.UnexpectedPresses;
        }
    }

    /// Mixed severities and categories over a few seconds, for the console screenshots.
    fn fillLog(w: *Window) !void {
        const ring = &w.dev.commands.ring;
        const Line = struct { ms: u64, severity: host.devtools.logs.Severity, category: host.devtools.logs.Category, text: []const u8 };
        const lines = [_]Line{
            .{ .ms = 1204, .severity = .info, .category = .engine, .text = "Pipeline cache warmed in 38 ms" },
            .{ .ms = 1390, .severity = .info, .category = .game, .text = "Level 3 loaded: 240 enemies" },
            .{ .ms = 2875, .severity = .info, .category = .agent, .text = "gk-ctl connected from 127.0.0.1" },
            .{ .ms = 3410, .severity = .warn, .category = .tune, .text = "horde.speed: clamped to 2" },
            .{ .ms = 4960, .severity = .info, .category = .build, .text = "build 41 ok in 2.3 s" },
            .{ .ms = 5122, .severity = .warn, .category = .engine, .text = "texture atlas 87% full" },
            .{ .ms = 6031, .severity = .warn, .category = .game, .text = "enemy spawn delayed: arena full" },
            .{ .ms = 6200, .severity = .warn, .category = .game, .text = "enemy spawn delayed: arena full" },
            .{ .ms = 6407, .severity = .warn, .category = .game, .text = "enemy spawn delayed: arena full" },
            .{ .ms = 7340, .severity = .@"error", .category = .engine, .text = "audio device lost, retrying" },
            .{ .ms = 7345, .severity = .@"error", .category = .build, .text = "src/waves.zig:42:13: error: expected type 'u32', found 'f32'" },
            .{ .ms = 8812, .severity = .info, .category = .cmd, .text = "> give_xp 500" },
            .{ .ms = 9650, .severity = .info, .category = .tune, .text = "bloom.intensity = 0.875" },
        };
        for (lines) |line| ring.pushAt(line.ms, line.severity, line.category, line.text);
    }

    var alloc_baseline: u64 = 0;

    /// `closed` records the busiest frame's allocation count of the last 30 frames; `open` allows no more than that.
    /// A non-zero closed count is the game's or the engine's own (the profiler counts every allocation on the frame),
    /// so the check compares against it and reports it rather than demanding zero.
    fn measureAllocs(_: *Window, mode: []const u8) !void {
        if (!host.profiler.enabled) return error.ProfilerDisabled;
        var most: u64 = 0;
        for (0..30) |i| {
            const sample = host.profiler.global.recent(@intCast(i)) orelse break;
            most = @max(most, sample.allocs);
        }
        if (std.mem.eql(u8, mode, "closed")) {
            alloc_baseline = most;
        } else if (most > alloc_baseline) {
            std.debug.print("allocs per frame with the UI open: {d}, closed: {d}\n", .{ most, alloc_baseline });
            return error.UiAllocates;
        }
        std.debug.print("allocs per frame ({s}): {d}\n", .{ mode, most });
    }

    fn expectProfile(w: *Window) !void {
        const panel = w.dev.panel orelse return error.MissingPanel;
        if (!panel.profile.pinned or panel.profile.snapshot.count == 0) return error.MissingProfileSelection;
    }

    fn expectCapture(w: *Window) !void {
        const panel = w.dev.panel orelse return error.MissingPanel;
        const capture = panel.profile.handle orelse return error.MissingCapture;
        if (!capture.submitted()) return error.CaptureStillRecording;
        check_capture_path = try window_init.arena.allocator().dupe(u8, capture.path);
    }

    fn replaceOverrides(w: *Window) !void {
        const dev = &w.dev;
        const io = window_init.io;
        const dir = std.Io.Dir.cwd();
        var bytes: [1024]u8 = undefined;
        const saved = try dir.readFile(io, dev.path, &bytes);
        var scratch: [2048]u8 = undefined;
        var fixed: std.heap.FixedBufferAllocator = .init(&scratch);
        const copy = try std.json.parseFromSliceLeaky(std.json.Value, fixed.allocator(), saved, .{});
        if (copy != .object or copy.object.count() != 2) return error.UnexpectedOverrides;
        const speed = copy.object.get("horde.speed") orelse return error.UnexpectedOverrides;
        const bloom = copy.object.get("bloom.intensity") orelse return error.UnexpectedOverrides;
        if (speed != .float or speed.float != 0.75 or bloom != .float or bloom.float != 0.875)
            return error.UnexpectedOverrides;
        var update = try dir.createFileAtomic(io, dev.path, .{ .replace = true });
        defer update.deinit(io);
        try update.file.writeStreamingAll(io, "{\"horde.speed\":1.25,\"bloom.intensity\":0.45}\n");
        try update.replace(io);
        // The check advances simulated frames; let the normal watcher poll again without a wall-clock delay.
        dev.watch.?.next_ns = 0;
        dev.watch.?.interval_ns = 0;
        try dev.exportDiff("artifacts/dt1/overrides.diff");
    }

    pub fn event(w: *Window, ctx: *host.app.Context, e: host.app.Event) !void {
        switch (e) {
            .back => ctx.stop = true,
            .pointer_down => w.presses += 1,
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
        const update_scope = host.profiler.scope("update");
        defer update_scope.end();
        const t = cpuTime();
        if (!w.demo.paused) try w.demo.update(if (host.devtools.enabled) dt_s * w.tuning.speed else dt_s);
        w.demo.update_ns = cpuTime() - t;
    }

    pub fn frame(w: *Window, ctx: *host.app.Context, _: f32) !void {
        w.demo.hudTick();
        host.profiler.plot("enemies", w.demo.count);
        const t = cpuTime();
        w.demo.stats = w.demo.renderWindow(ctx, &w.dev) catch |err| {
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

const ShotTeam = enum { cat, dog };
const ShotCrate = struct { hp: u16 = 10, team: ShotTeam = .cat, burning: bool = false };
const ShotWorld = struct {
    wave: u32 = 3,
    gold: i64 = 1250,
    speed: f32 = 1.5,
    boss_alive: bool = true,
    crates: @import("gk_world").Table(ShotCrate, 5000) = .{},
};

/// `--devtools-shots WxH`: the shell and the console drawer at one window size, into `artifacts/devui`.
fn devtoolsShots(init: std.process.Init, opts: Options, size: [2]c_int) !void {
    const folder = "artifacts/devui";
    const path = folder ++ "/overrides.json";
    const script = folder ++ "/horde-shots.zon";
    const dir = std.Io.Dir.cwd();
    try dir.createDirPath(init.io, folder);
    try dir.writeFile(init.io, .{ .sub_path = path, .data = "{}\n" });
    dir.deleteFile(init.io, folder ++ "/devtools-windows.json") catch {};
    var label: [24]u8 = undefined;
    const text = try std.fmt.bufPrint(&label, "{d}x{d}", .{ size[0], size[1] });
    const script_text = if (opts.devtools_touch != null) @embedFile("horde-devtools/touch-shots.zon") else @embedFile("horde-devtools/shots.zon");
    const source = try std.mem.replaceOwned(u8, init.arena.allocator(), script_text, "@SIZE@", text);
    try dir.writeFile(init.io, .{ .sub_path = script, .data = source });
    const args = [_][:0]const u8{ "horde", "--tune-file", path, "--gk-script", script, "--gk-headless", "--gk-out", folder };
    var pointers: [args.len:null][*c]u8 = undefined;
    pointers[args.len] = null;
    for (args, pointers[0..]) |arg, *ptr| ptr.* = @constCast(arg.ptr);
    window_init = init;
    window_opts = opts;
    window_opts.count = 240;
    window_opts.mode.post = true;
    window_opts.mode.post_tier = .low;
    window_opts.mode.lights = true;
    window_opts.mode.lights_tier = .low;
    if (host.app.Callbacks(Window).run(args.len, &pointers) != 0) return error.DevtoolsShotsFailed;
    std.debug.print("horde devtools: shots written to {s}\n", .{folder});
}

fn devtoolsCheck(init: std.process.Init, opts: Options) !void {
    if (!host.devtools.enabled) return error.DevtoolsDisabled;
    if (!host.profiler.enabled) return error.ProfilerDisabled;
    const folder = "artifacts/dt1";
    const path = folder ++ "/overrides.json";
    const script = folder ++ "/horde-check.zon";
    const dir = std.Io.Dir.cwd();
    try dir.createDirPath(init.io, folder);
    try dir.writeFile(init.io, .{ .sub_path = path, .data = "{\"horde.speed\":0.5}\n" });
    // A layout saved by the last run (its dragged and folded windows) would move what the check taps.
    dir.deleteFile(init.io, folder ++ "/devtools-windows.json") catch {};
    try dir.writeFile(init.io, .{ .sub_path = script, .data = @embedFile("horde-devtools/check.zon") });
    if (opts.devtools_shots) |size| return devtoolsShots(init, opts, size);
    const args = [_][:0]const u8{ "horde", "--tune-file", path, "--gk-script", script, "--gk-headless", "--gk-out", folder };
    var pointers: [args.len:null][*c]u8 = undefined;
    pointers[args.len] = null;
    for (args, pointers[0..]) |arg, *ptr| ptr.* = @constCast(arg.ptr);
    window_init = init;
    window_opts = opts;
    window_opts.count = 240;
    window_opts.mode.post = true;
    window_opts.mode.post_tier = .low;
    window_opts.mode.lights = true;
    window_opts.mode.lights_tier = .low;
    check_capture_path = null;
    const result = host.app.Callbacks(Window).run(args.len, &pointers);
    if (result != 0) return error.DevtoolsCheckFailed;
    const capture_path = check_capture_path orelse return error.MissingCapture;
    const a = init.arena.allocator();
    const summary = try std.process.run(a, init.io, .{ .argv = &.{ opts.devtools_prof, "summary", capture_path } });
    if (summary.term != .exited or summary.term.exited != 0) {
        std.debug.print("{s}", .{summary.stderr});
        return error.CaptureSummaryFailed;
    }
    const stats = try std.json.parseFromSliceLeaky(struct { frame_count: usize, truncated: bool }, a, summary.stdout, .{ .ignore_unknown_fields = true });
    if (stats.frame_count != 120 or stats.truncated) return error.IncompleteCapture;
    std.debug.print("horde devtools: startup override, console, agent, save, watch, panel and profiler shots passed; gk-prof read {d} frames from {s}\n", .{ stats.frame_count, capture_path });
}

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    const usage =
        "usage: zig build horde -- [--count N] [--legacy] [--full-sort] [--no-materials] [--post [off|low|medium|high]] [--lights [off|low|medium|high]] [--check] [--shot FILE.png] [--video FILE.mp4 --seconds S]\n";
    if (args.len == 2 and std.mem.eql(u8, args[1], "--help")) {
        std.debug.print("{s}", .{usage});
        return;
    }
    const argv = try a.allocSentinel([*c]u8, args.len, null);
    for (args, argv) |arg, *ptr| ptr.* = @constCast(arg.ptr);
    var bad_flag: []const u8 = "";
    const parsed = host.agent.flags.parse(try a.dupe([*c]u8, argv), &bad_flag) catch |err| {
        std.debug.print("invalid host flag: {s}\n", .{bad_flag});
        return err;
    };
    var opts = Options.parse(parsed.rest[1..]) catch |err| {
        std.debug.print("{s}", .{usage});
        return err;
    };
    if (host.devtools.enabled) opts.tune_file = parsed.flags.tune_file;
    if (opts.devtools_check and opts.action == .check) return devtoolsCheck(init, opts);
    switch (opts.action) {
        .check => (if (opts.mode.lights) runLightCheck(init, if (opts.count_explicit) opts.count else 1000, opts.mode.post, opts.mode.post_tier) else if (opts.mode.post) runPostCheck(init, if (opts.count_explicit) opts.count else 1000) else runCheck(init, if (opts.count_explicit) opts.count else 1000, opts.mode)) catch |err| {
            std.debug.print("horde check: {s}\n", .{@errorName(err)});
            return err;
        },
        .shot => |path| try runShot(init, opts, path),
        .video => |path| try runVideo(init, opts, path),
        .window => {
            window_init = init;
            window_opts = opts;
            const rc = host.app.Callbacks(Window).run(@intCast(argv.len), argv.ptr);
            if (rc != 0) return error.WindowFailed;
        },
    }
}
