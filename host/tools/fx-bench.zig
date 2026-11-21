//! Particle benchmark: the same steady sprite effect in GabKit's particle module and in Effekseer, in one offscreen
//! frame loop, with per-frame CPU timing, draw counts, upload bytes and allocation. See docs/particles.md
//! "Benchmark vs Effekseer".
//!
//!   zig build fx-bench -Deffekseer=true -- [--counts 500,2000,10000] [--frames 600] [--shot-dir DIR] [--shot-count N]
//!
//! The workload is K staggered plays of one finite sprite effect, each replayed every `period_frames`, so the live
//! count is steady. Effekseer plays its own sample `Simple_Sprite_FixedYAxis.efk` (host/tests/data/efk, MIT);
//! `fx/bench_stream.zon` is matched to it. GPU time is not measured: the target is lavapipe, a CPU rasterizer.
const std = @import("std");
const builtin = @import("builtin");
const host = @import("gk_host");
const gpu = host.gpu;
const efk = host.efk;
const sdl = host.sdl;
const ui = host.ui;
const anim = @import("gk_anim");
const particles = @import("gk_particles");
const common = @import("demo-common.zig");

comptime {
    if (host.particles.alpha_premultiplied != @backingInt(anim.Alpha.premultiplied)) @compileError("host.particles.alpha_premultiplied drifted from anim.Alpha");
}

const stream: particles.Effect = @import("fx/bench_stream.zon");
comptime {
    particles.validate(&stream, .{}) catch |e| @compileError("fx/bench_stream.zon: " ++ @errorName(e));
}

const blob_file = @embedFile("fx_blob");
const builtin_blob: [blob_file.len:0]u8 align(4) = blob_file.*;
const builtin_pages = [_][]const u8{@embedFile("fx_page_0")};

const width: u32 = 800;
const height: u32 = 600;
const dt: f32 = 1.0 / 60.0;
const bg: ui.draw.Color = .{ .r = 10, .g = 14, .b = 24, .a = 255 };
/// One play every `period_frames`; the sample lasts about 3.5 s, so the previous play of a slot is over by then.
const period_frames = 180;
const warm_frames = 600;
const floor_frames = 120;
const margin: f32 = 90;

const efk_dir = "host/tests/data/efk/";
const efk_file = "Simple_Sprite_FixedYAxis.efk";
/// Effekseer units to pixels, applied with `setScale` (the sample is format version 7: load magnification does not scale it).
const efk_scale: f32 = 12;

const usage = "usage: zig build fx-bench -Deffekseer=true -- [--counts 500,2000,10000] [--frames 600] [--shot-dir DIR] [--shot-count N]\n";

const Options = struct {
    counts: []const usize = &.{ 500, 2000, 10000 },
    frames: usize = 600,
    shot_dir: []const u8 = "artifacts/fx-bench",
    shot_count: usize = 2000,

    fn parse(a: std.mem.Allocator, args: []const [:0]const u8) !Options {
        var o: Options = .{};
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (i + 1 >= args.len) return error.InvalidArguments;
            const value = args[i + 1];
            i += 1;
            if (std.mem.eql(u8, arg, "--counts")) {
                var list: std.ArrayList(usize) = .empty;
                var it = std.mem.tokenizeScalar(u8, value, ',');
                while (it.next()) |token| try list.append(a, try std.fmt.parseInt(usize, token, 10));
                o.counts = list.items;
            } else if (std.mem.eql(u8, arg, "--frames")) {
                o.frames = try std.fmt.parseInt(usize, value, 10);
            } else if (std.mem.eql(u8, arg, "--shot-dir")) {
                o.shot_dir = value;
            } else if (std.mem.eql(u8, arg, "--shot-count")) {
                o.shot_count = try std.fmt.parseInt(usize, value, 10);
            } else return error.InvalidArguments;
        }
        if (o.counts.len == 0 or o.frames < 10) return error.InvalidArguments;
        for (o.counts) |c| if (c == 0) return error.InvalidArguments;
        return o;
    }
};

/// Where and when each of `k` instances starts: positions spread over the screen (a low-discrepancy sequence), start
/// phases spread over the period, so the aggregate live count is steady. The same schedule feeds both systems.
const Schedule = struct {
    k: u32,
    pos: [][2]f32,
    head: [period_frames]i32,
    next: []i32,

    fn init(a: std.mem.Allocator, k: u32) !Schedule {
        var s: Schedule = .{ .k = k, .pos = try a.alloc([2]f32, k), .head = @splat(-1), .next = try a.alloc(i32, k) };
        var i: u32 = k;
        while (i > 0) {
            i -= 1;
            const fi: f32 = @floatFromInt(i + 1);
            const fx = fi * 0.7548776662;
            const fy = fi * 0.5698402910;
            s.pos[i] = .{ margin + (fx - @floor(fx)) * (@as(f32, width) - 2 * margin), margin + (fy - @floor(fy)) * (@as(f32, height) - 2 * margin) };
            const phase: usize = @intCast(@as(u64, i) * period_frames / k);
            s.next[i] = s.head[phase];
            s.head[phase] = @intCast(i);
        }
        return s;
    }
};

const Sprites = struct {
    set: anim.SpriteSet,
    fn load() !Sprites {
        return .{ .set = try anim.SpriteSet.load(&builtin_blob) };
    }
};

/// The drawer and its profile. Heap-allocated: the Effekseer manager keeps a pointer to the drawer.
const Gfx = struct {
    drawer: gpu.Drawer,
    profile: gpu.Profile = .{ .clock = common.cpuTime },

    fn render(g: *Gfx, target: gpu.Offscreen, layers: []const gpu.Layer) !gpu.Stats {
        const stats = try g.drawer.render(target, .{ .layers = layers, .clear = bg, .profile = &g.profile });
        try g.drawer.wait();
        return stats;
    }
};

const Mode = enum { world, instanced };

/// GabKit particles: a `System` drawn through the adapter, as `world` sprites or as instanced sprites.
const Ours = struct {
    mode: Mode,
    sys: particles.System,
    sched: Schedule,
    sprites: Sprites,
    gfx: *Gfx,
    texture: gpu.Texture = undefined,
    sheet: gpu.SpriteSheet = undefined,
    instances: []particles.Instance,
    world: []gpu.World = &.{},
    sprite_instances: []gpu.SpriteInstance = &.{},
    blend: gpu.Blend = .additive,
    a: std.mem.Allocator,

    fn init(a: std.mem.Allocator, gfx: *Gfx, mode: Mode, k: u32, pool: u32) !*Ours {
        const o = try a.create(Ours);
        errdefer a.destroy(o);
        const sprites = try Sprites.load();
        o.* = .{
            .mode = mode,
            .sys = try particles.System.init(a, .{ .max_particles = pool, .max_emitters = k + 8, .sprites = sprites.set }),
            .sched = undefined,
            .sprites = sprites,
            .gfx = gfx,
            .instances = &.{},
            .a = a,
        };
        errdefer o.sys.deinit();
        o.sched = try Schedule.init(a, k);
        errdefer {
            a.free(o.sched.pos);
            a.free(o.sched.next);
        }
        o.instances = try a.alloc(particles.Instance, pool);
        errdefer a.free(o.instances);
        switch (mode) {
            .world => {
                o.texture = try gfx.drawer.loadSpriteSet(sprites.set, &builtin_pages, .{});
                o.world = try a.alloc(gpu.World, pool);
            },
            .instanced => {
                o.sheet = try gfx.drawer.loadSpriteSheet(sprites.set, &builtin_pages, .{});
                o.sprite_instances = try a.alloc(gpu.SpriteInstance, pool);
                o.blend = host.particles.hostBlend(stream.renderer.blend, sprites.set.pages[0].alpha == host.particles.alpha_premultiplied);
            },
        }
        return o;
    }

    fn deinit(o: *Ours) void {
        const a = o.a;
        switch (o.mode) {
            .world => {
                a.free(o.world);
                o.gfx.drawer.releaseTexture(o.texture);
            },
            .instanced => {
                a.free(o.sprite_instances);
                o.gfx.drawer.releaseSpriteSheet(o.sheet);
            },
        }
        a.free(o.instances);
        a.free(o.sched.pos);
        a.free(o.sched.next);
        o.sys.deinit();
        a.destroy(o);
    }

    fn step(o: *Ours, frame: usize) void {
        var i = o.sched.head[frame % period_frames];
        while (i >= 0) : (i = o.sched.next[@intCast(i)]) _ = o.sys.play(&stream, o.sched.pos[@intCast(i)], .{});
        o.sys.step(dt);
    }

    /// Emits instances and fills the draw commands: the effect's own CPU cost before the drawer sees it.
    fn build(o: *Ours, out: *[1]gpu.Layer) void {
        const n = o.sys.emit(o.instances);
        switch (o.mode) {
            .world => {
                const w = host.particles.world(o.world, o.instances[0..n], o.sprites.set, o.texture, .{});
                out[0] = .{ .world = o.world[0..w] };
            },
            .instanced => {
                const c = host.particles.spriteInstances(o.sprite_instances, o.instances[0..n], o.sprites.set, null);
                out[0] = .{ .sprites = .{ .sheet = o.sheet, .instances = o.sprite_instances[0..c], .blend = o.blend } };
            },
        }
    }

    fn live(o: *const Ours) u32 {
        return @intCast(o.sys.count());
    }
};

/// Effekseer: K staggered plays of the sample, drawn through `Layer.external`.
const Efk = struct {
    manager: efk.Manager,
    effect: efk.Effect,
    sched: Schedule,
    gfx: *Gfx,
    files: Files,
    a: std.mem.Allocator,

    fn init(a: std.mem.Allocator, hooks: std.mem.Allocator, io: std.Io, gfx: *Gfx, k: u32, pool: u31) !*Efk {
        const e = try a.create(Efk);
        errdefer a.destroy(e);
        e.* = .{ .manager = undefined, .effect = undefined, .sched = undefined, .gfx = gfx, .files = .{ .io = io, .gpa = a }, .a = a };
        errdefer e.files.deinit();
        e.manager = try efk.Manager.init(.{ .max_instances = pool, .allocator = hooks, .drawer = &gfx.drawer });
        errdefer e.manager.deinit();
        const bytes = try e.files.load(efk_file);
        const copy = try a.dupe(u8, bytes);
        defer a.free(copy);
        e.effect = try e.manager.loadEffect(copy, .{ .loader = .{ .context = &e.files, .read = Files.read } });
        errdefer e.effect.release();
        if (e.effect.unsupported().any()) std.debug.print("fx-bench: the Effekseer sample uses unsupported features: {f}\n", .{e.effect.unsupported()});
        e.sched = try Schedule.init(a, k);
        errdefer {
            a.free(e.sched.pos);
            a.free(e.sched.next);
        }
        e.manager.setPixelCamera(width, height, 0, 0);
        try e.manager.warm(&.{e.effect}, .{});
        return e;
    }

    fn deinit(e: *Efk) void {
        const a = e.a;
        a.free(e.sched.pos);
        a.free(e.sched.next);
        e.effect.release();
        e.manager.deinit();
        e.files.deinit();
        a.destroy(e);
    }

    fn step(e: *Efk, frame: usize) void {
        var i = e.sched.head[frame % period_frames];
        while (i >= 0) : (i = e.sched.next[@intCast(i)]) {
            const p = e.sched.pos[@intCast(i)];
            const h = e.manager.play(e.effect, p[0], p[1], 0);
            e.manager.setScale(h, efk_scale, efk_scale, efk_scale);
        }
        e.manager.update(dt);
    }

    fn build(e: *Efk, out: *[1]gpu.Layer) void {
        e.manager.setPixelCamera(width, height, 0, 0);
        out[0] = .{ .external = e.manager.externalLayer(0) catch unreachable };
    }

    fn live(e: *const Efk) u32 {
        return e.manager.totalInstanceCount();
    }
};

const Files = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    last: ?[]u8 = null,

    fn read(context: ?*anyopaque, path: [:0]const u8) ?[]const u8 {
        const self: *Files = @ptrCast(@alignCast(context.?));
        return self.load(path) catch null;
    }

    fn load(self: *Files, path: []const u8) ![]u8 {
        if (self.last) |bytes| self.gpa.free(bytes);
        self.last = null;
        const full = try std.fmt.allocPrint(self.gpa, "{s}{s}", .{ efk_dir, path });
        defer self.gpa.free(full);
        self.last = try std.Io.Dir.cwd().readFileAlloc(self.io, full, self.gpa, .limited(64 << 20));
        return self.last.?;
    }

    fn deinit(self: *Files) void {
        if (self.last) |bytes| self.gpa.free(bytes);
    }
};

const Stat = struct {
    median: u64,
    p95: u64,

    fn of(samples: []u64) Stat {
        std.mem.sort(u64, samples, {}, std.sort.asc(u64));
        const n = samples.len;
        return .{ .median = samples[(n - 1) / 2], .p95 = samples[@min(n - 1, (n * 95 + 99) / 100 - 1)] };
    }
};

fn mean(samples: []const u64) f64 {
    var sum: f64 = 0;
    for (samples) |s| sum += @floatFromInt(s);
    return sum / @as(f64, @floatFromInt(samples.len));
}

const Result = struct {
    label: []const u8,
    k: u32,
    live_mean: f64,
    live_peak: u32,
    sim: Stat,
    /// Our emit and adapter; Effekseer's camera update and layer.
    build: Stat,
    /// The drawer's CPU: setup, prepare, staging and acquire (where Effekseer records and uploads) ...
    drawer_prep: Stat,
    /// ... then encode and submit.
    drawer_encode: Stat,
    total: Stat,
    floor: Stat,
    draws: f64,
    gpu_draws: f64,
    upload: f64,
    efk_upload: f64,
    alloc_bytes: u64,
    alloc_calls: u64,
    hook_bytes: u64,
    hook_calls: u64,
    memory: u64,
    hook_memory: u64,
    heap: i64,
    roots: f64 = 0,
};

/// glibc's in-use malloc bytes, to size what Effekseer's C++ allocates behind the hooks. Zero elsewhere.
fn heapInUse() u64 {
    if (builtin.os.tag != .linux or builtin.abi.isAndroid() or !builtin.link_libc) return 0;
    const Info = extern struct { arena: usize, ordblks: usize, smblks: usize, hblks: usize, hblkhd: usize, usmblks: usize, fsmblks: usize, uordblks: usize, fordblks: usize, keepcost: usize };
    const c = struct {
        extern "c" fn mallinfo2() Info;
    };
    const info = c.mallinfo2();
    return info.uordblks + info.hblkhd;
}

fn live(c: *const std.testing.FailingAllocator) u64 {
    return c.allocated_bytes - c.freed_bytes;
}

/// Runs `warm_frames` then `frames` measured frames of one rig. `Rig` provides `step`, `build`, `live`.
fn measure(comptime Rig: type, rig: *Rig, a: std.mem.Allocator, gfx: *Gfx, target_in: gpu.Offscreen, o: Options, label: []const u8, gabkit: *const std.testing.FailingAllocator, hooks: *const std.testing.FailingAllocator, floor: Stat, shot: ?[:0]const u8, heap_before: u64, mem_before: u64, hook_before: u64) !Result {
    var target = target_in;
    var layers: [1]gpu.Layer = undefined;
    for (0..warm_frames) |f| {
        rig.step(f);
        rig.build(&layers);
        _ = try gfx.render(target, &layers);
    }
    const mem_after = live(gabkit);
    const hook_after = live(hooks);
    const heap_after = heapInUse();
    const bytes0 = gabkit.allocated_bytes;
    const calls0 = gabkit.alloc_index;
    const hook_bytes0 = hooks.allocated_bytes;
    const hook_calls0 = hooks.alloc_index;
    const n = o.frames;
    const cols = try a.alloc(u64, n * 8);
    const sim = cols[0..n];
    const build = cols[n .. 2 * n];
    const prep = cols[2 * n .. 3 * n];
    const encode = cols[3 * n .. 4 * n];
    const total = cols[4 * n .. 5 * n];
    const live_counts = cols[5 * n .. 6 * n];
    const draws = cols[6 * n .. 7 * n];
    const uploads = cols[7 * n .. 8 * n];
    const efk_draws = try a.alloc(u64, n);
    const gpu_draws = try a.alloc(u64, n);
    const efk_upload = try a.alloc(u64, n);
    var peak: u32 = 0;
    for (0..n) |i| {
        const f = warm_frames + i;
        const t0 = common.cpuTime();
        rig.step(f);
        const t1 = common.cpuTime();
        rig.build(&layers);
        const t2 = common.cpuTime();
        const stats = try gfx.render(target, &layers);
        const t = gfx.profile.times;
        sim[i] = t1 - t0;
        build[i] = t2 - t1;
        prep[i] = t.setup + t.prepare + t.staging + t.acquire;
        encode[i] = t.encode + t.submit;
        total[i] = sim[i] + build[i] + prep[i] + encode[i];
        const l = rig.live();
        live_counts[i] = l;
        peak = @max(peak, l);
        gpu_draws[i] = stats.draws;
        uploads[i] = stats.vertex_upload_bytes + stats.paint_upload_bytes + stats.instance_upload_bytes;
        if (Rig == Efk) {
            efk_draws[i] = rig.manager.stats().draws;
            efk_upload[i] = rig.manager.stats().upload_bytes;
        } else {
            efk_draws[i] = 0;
            efk_upload[i] = 0;
        }
        draws[i] = if (Rig == Efk) efk_draws[i] else stats.draws;
    }
    if (shot) |path| try target.writePng(a, path);
    return .{
        .label = label,
        .k = rig.sched.k,
        .live_mean = mean(live_counts),
        .live_peak = peak,
        .sim = Stat.of(sim),
        .build = Stat.of(build),
        .drawer_prep = Stat.of(prep),
        .drawer_encode = Stat.of(encode),
        .total = Stat.of(total),
        .floor = floor,
        .draws = mean(draws),
        .gpu_draws = mean(gpu_draws),
        .upload = mean(uploads),
        .efk_upload = mean(efk_upload),
        .alloc_bytes = gabkit.allocated_bytes - bytes0,
        .alloc_calls = gabkit.alloc_index - calls0,
        .hook_bytes = hooks.allocated_bytes - hook_bytes0,
        .hook_calls = hooks.alloc_index - hook_calls0,
        .memory = mem_after -| mem_before,
        .hook_memory = hook_after -| hook_before,
        .heap = @as(i64, @intCast(heap_after)) - @as(i64, @intCast(heap_before)),
    };
}

/// A drawer frame with nothing to draw: what the loop costs without any effect.
fn measureFloor(a: std.mem.Allocator, gfx: *Gfx, target: gpu.Offscreen) !Stat {
    const samples = try a.alloc(u64, floor_frames);
    const empty = [_]gpu.Layer{.{ .world = &.{} }};
    for (0..30) |_| _ = try gfx.render(target, &empty);
    for (samples) |*s| {
        _ = try gfx.render(target, &empty);
        const t = gfx.profile.times;
        s.* = t.setup + t.prepare + t.staging + t.acquire + t.encode + t.submit;
    }
    return Stat.of(samples);
}

const Calibration = struct {
    /// Mean live particles of one play over a period.
    mean_live: f64,
    /// Frames of a period in which the play still exists.
    alive_frames: u32,
    peak: u32,
};

fn calibration(counts: *const [period_frames]u32, alive: u32, peak: u32) Calibration {
    var sum: u64 = 0;
    for (counts) |c| sum += c;
    return .{ .mean_live = @as(f64, @floatFromInt(sum)) / period_frames, .alive_frames = alive, .peak = peak };
}

fn calibrateOurs(a: std.mem.Allocator) !Calibration {
    const sprites = try Sprites.load();
    var sys = try particles.System.init(a, .{ .max_particles = 1024, .max_emitters = 4, .sprites = sprites.set });
    defer sys.deinit();
    const h = sys.play(&stream, .{ 0, 0 }, .{});
    var counts: [period_frames]u32 = undefined;
    var alive: u32 = 0;
    var peak: u32 = 0;
    for (0..period_frames) |f| {
        sys.step(dt);
        const c: u32 = @intCast(sys.count());
        counts[f] = c;
        peak = @max(peak, c);
        if (sys.alive(h)) alive += 1;
    }
    return calibration(&counts, alive, peak);
}

/// Effekseer counts one root node per play next to its particles; the mean excludes it.
fn calibrateEfk(a: std.mem.Allocator, io: std.Io) !Calibration {
    var files: Files = .{ .io = io, .gpa = a };
    defer files.deinit();
    const bytes = try a.dupe(u8, try files.load(efk_file));
    defer a.free(bytes);
    const m = try efk.Manager.init(.{ .max_instances = 1024 });
    defer m.deinit();
    const fx = try m.loadEffect(bytes, .{});
    defer fx.release();
    const h = m.play(fx, 0, 0, 0);
    var counts: [period_frames]u32 = undefined;
    var alive: u32 = 0;
    var peak: u32 = 0;
    for (0..period_frames) |f| {
        m.update(dt);
        const c = m.instanceCount(h) -| 1;
        counts[f] = c;
        peak = @max(peak, c);
        if (m.exists(h)) alive += 1;
    }
    return calibration(&counts, alive, peak);
}

fn instancesFor(count: usize, mean_live: f64) u32 {
    return @max(1, @as(u32, @intFromFloat(@round(@as(f64, @floatFromInt(count)) / mean_live))));
}

fn shotPath(a: std.mem.Allocator, o: Options, name: []const u8, count: usize) !?[:0]const u8 {
    if (count != o.shot_count) return null;
    return try std.fmt.allocPrintSentinel(a, "{s}/fx-bench-{s}-{d}.png", .{ o.shot_dir, name, count }, 0);
}

fn runOurs(init: std.process.Init, device: gpu.Device, target: gpu.Offscreen, o: Options, count: usize, mode: Mode, cal: Calibration) !Result {
    const a = init.arena.allocator();
    var gabkit = std.testing.FailingAllocator.init(init.gpa, .{});
    var hooks = std.testing.FailingAllocator.init(init.gpa, .{});
    const ga = gabkit.allocator();
    const k = instancesFor(count, cal.mean_live);
    const pool: u32 = @intCast(count + count / 4 + 64);
    const gfx = try ga.create(Gfx);
    defer ga.destroy(gfx);
    gfx.* = .{ .drawer = try gpu.Drawer.init(ga, device, .{ .linear = true, .max_quads = @max(8192, pool) }) };
    defer gfx.drawer.deinit();
    const floor = try measureFloor(a, gfx, target);
    const heap0 = heapInUse();
    const mem0 = live(&gabkit);
    const rig = try Ours.init(ga, gfx, mode, k, pool);
    defer rig.deinit();
    const name = if (mode == .world) "gabkit" else "gabkit-instanced";
    if (try shotPath(a, o, name, count)) |p| try common.ensureParent(init.io, p);
    return measure(Ours, rig, a, gfx, target, o, name, &gabkit, &hooks, floor, try shotPath(a, o, name, count), heap0, mem0, 0);
}

fn runEfk(init: std.process.Init, device: gpu.Device, target: gpu.Offscreen, o: Options, count: usize, cal: Calibration) !Result {
    const a = init.arena.allocator();
    var gabkit = std.testing.FailingAllocator.init(init.gpa, .{});
    var hooks = std.testing.FailingAllocator.init(init.gpa, .{});
    const ga = gabkit.allocator();
    const k = instancesFor(count, cal.mean_live);
    // Roots and the occasional overlap need room beyond the particles; a full pool silently drops spawns.
    const pool: u31 = @intCast(count + count / 4 + 2 * k + 64);
    const gfx = try ga.create(Gfx);
    defer ga.destroy(gfx);
    gfx.* = .{ .drawer = try gpu.Drawer.init(ga, device, .{}) };
    defer gfx.drawer.deinit();
    const floor = try measureFloor(a, gfx, target);
    const heap0 = heapInUse();
    const mem0 = live(&gabkit);
    const hook0 = live(&hooks);
    const rig = try Efk.init(ga, hooks.allocator(), init.io, gfx, k, pool);
    defer rig.deinit();
    if (try shotPath(a, o, "effekseer", count)) |p| try common.ensureParent(init.io, p);
    var r = try measure(Efk, rig, a, gfx, target, o, "effekseer", &gabkit, &hooks, floor, try shotPath(a, o, "effekseer", count), heap0, mem0, hook0);
    r.roots = @as(f64, @floatFromInt(k)) * @as(f64, @floatFromInt(cal.alive_frames)) / period_frames;
    return r;
}

fn per(ns: u64, n: f64) f64 {
    return @as(f64, @floatFromInt(ns)) / n;
}

fn printTable(count: usize, results: []const Result) void {
    std.debug.print("\n### {d} live particles\n\n", .{count});
    std.debug.print("| per frame | {s} | {s} | {s} |\n|---|---:|---:|---:|\n", .{ results[0].label, results[1].label, results[2].label });
    const rows = [_]struct { []const u8, enum { live, k, sim, build, prep, encode, total, net, floor, draws, upload, alloc, hooks, mem, netfloor } }{
        .{ "live particles, mean (peak)", .live },
        .{ "plays of the effect (K)", .k },
        .{ "simulation, ns median / p95", .sim },
        .{ "draw build (emit + adapter | camera), ns median / p95", .build },
        .{ "drawer prepare (setup, geometry, staging, Effekseer record + upload), ns median / p95", .prep },
        .{ "drawer encode + submit, ns median / p95", .encode },
        .{ "total effect CPU, ns median / p95", .total },
        .{ "total effect CPU per particle, ns median", .net },
        .{ "empty-frame floor inside the total, ns median", .floor },
        .{ "total minus floor per particle, ns median", .netfloor },
        .{ "draw calls (Effekseer: recorded | drawer)", .draws },
        .{ "upload bytes, mean (Effekseer: recorded | drawer)", .upload },
        .{ "GabKit allocation, bytes (calls) over warm frames", .alloc },
        .{ "Effekseer hook allocation, bytes (calls) over warm frames", .hooks },
        .{ "memory after warm-up: counted live | C heap delta, bytes", .mem },
    };
    for (rows) |row| {
        std.debug.print("| {s} |", .{row[0]});
        for (results) |r| {
            const particles_live = r.live_mean - r.roots;
            switch (row[1]) {
                .live => std.debug.print(" {d:.0} ({d}) |", .{ particles_live, r.live_peak }),
                .k => std.debug.print(" {d} |", .{r.k}),
                .sim => std.debug.print(" {d} / {d} |", .{ r.sim.median, r.sim.p95 }),
                .build => std.debug.print(" {d} / {d} |", .{ r.build.median, r.build.p95 }),
                .prep => std.debug.print(" {d} / {d} |", .{ r.drawer_prep.median, r.drawer_prep.p95 }),
                .encode => std.debug.print(" {d} / {d} |", .{ r.drawer_encode.median, r.drawer_encode.p95 }),
                .total => std.debug.print(" {d} / {d} |", .{ r.total.median, r.total.p95 }),
                .net => std.debug.print(" {d:.1} |", .{per(r.total.median, particles_live)}),
                .floor => std.debug.print(" {d} |", .{r.floor.median}),
                .netfloor => std.debug.print(" {d:.1} |", .{per(r.total.median -| r.floor.median, particles_live)}),
                .draws => if (std.mem.eql(u8, r.label, "effekseer")) std.debug.print(" {d:.1} \\| {d:.1} |", .{ r.draws, r.gpu_draws }) else std.debug.print(" {d:.1} |", .{r.draws}),
                .upload => if (std.mem.eql(u8, r.label, "effekseer")) std.debug.print(" {d:.0} \\| {d:.0} |", .{ r.efk_upload, r.upload }) else std.debug.print(" {d:.0} |", .{r.upload}),
                .alloc => std.debug.print(" {d} ({d}) |", .{ r.alloc_bytes, r.alloc_calls }),
                .hooks => if (std.mem.eql(u8, r.label, "effekseer")) std.debug.print(" {d} ({d}) |", .{ r.hook_bytes, r.hook_calls }) else std.debug.print(" n/a |", .{}),
                .mem => std.debug.print(" {d} \\| {d} |", .{ r.memory + r.hook_memory, r.heap }),
            }
        }
        std.debug.print("\n", .{});
    }
}

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    const o = Options.parse(a, args[1..]) catch |err| {
        std.debug.print("{s}", .{usage});
        return err;
    };
    _ = sdl.SDL_SetHint(sdl.SDL_HINT_VIDEO_DRIVER, "offscreen");
    if (!sdl.SDL_Init(sdl.SDL_INIT_VIDEO)) return error.SdlInit;
    defer sdl.SDL_Quit();
    var device = try gpu.Device.init();
    defer device.deinit();
    var target = try gpu.Offscreen.init(device, width, height);
    defer target.deinit();

    const cal_ours = try calibrateOurs(init.gpa);
    const cal_efk = try calibrateEfk(init.gpa, init.io);
    std.debug.print(
        "fx-bench: GPU {s}; {d} warm + {d} measured frames at {d} Hz; one play lasts {d} frames, mean live {d:.1} (peak {d}) in GabKit, {d} frames, mean live {d:.1} (peak {d}) in Effekseer; period {d} frames\n",
        .{ device.name(), warm_frames, o.frames, @as(u32, @intFromFloat(@round(1 / dt))), cal_ours.alive_frames, cal_ours.mean_live, cal_ours.peak, cal_efk.alive_frames, cal_efk.mean_live, cal_efk.peak, period_frames },
    );
    for (o.counts) |count| {
        const results = [3]Result{
            try runOurs(init, device, target, o, count, .world, cal_ours),
            try runOurs(init, device, target, o, count, .instanced, cal_ours),
            try runEfk(init, device, target, o, count, cal_efk),
        };
        printTable(count, &results);
    }
}
