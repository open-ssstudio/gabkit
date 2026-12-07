//! Particle effect preview: plays a `.zon` effect at the centre of a dark window (click to play it at the cursor),
//! with optional hot reload, a screenshot mode and a headless check.
//!
//!   zig build fx-preview -- <effect.zon> [--sprites <baked set prefix>] [--watch] [--shot out.png] [--seconds S] [--check] [--world]
//!                           [--stateless] [--time-scale K]
//!
//! `--stateless` draws the effect with `particles.stateless` at the clock's time instead of a `System`; with `--shot` it renders the
//! still at `--seconds` twice, with other times drawn in between, and fails unless both images are identical. `--time-scale` sets the
//! system's `time_scale`.
//!
//! Without `--sprites` the effect draws with the built-in `fx` set (see tools/fx-gen.zig). A baked set prefix names
//! `<prefix>.gkss` and `<prefix>-0.png`, `<prefix>-1.png`, ... as `zig build sprite-bake` writes them.
//!
//! Particles draw through the instanced particle layer (one draw per blend); `--world` draws them as per-particle
//! `gpu.World` quads instead, for comparison.
const std = @import("std");
const host = @import("gk_host");
const gpu = host.gpu;
const sdl = host.sdl;
const ui = host.ui;
const anim = @import("gk_anim");
const particles = @import("gk_particles");
const common = @import("demo-common.zig");

comptime {
    if (host.particles.alpha_premultiplied != @backingInt(anim.Alpha.premultiplied)) @compileError("host.particles.alpha_premultiplied drifted from anim.Alpha");
}

const builtin_blob_file = @embedFile("fx-preview_blob");
const builtin_blob: [builtin_blob_file.len:0]u8 align(4) = builtin_blob_file.*;
const builtin_pages = [_][]const u8{@embedFile("fx-preview_page_0")};

const width: u32 = 800;
const height: u32 = 600;
const dt: f32 = 1.0 / 60.0;
const bg: ui.draw.Color = .{ .r = 10, .g = 14, .b = 24, .a = 255 };
const centre: [2]f32 = .{ @as(f32, width) / 2, @as(f32, height) / 2 };
const max_particles = 4096;
const max_emitters = 256;
const usage = "usage: zig build fx-preview -- <effect.zon> [--sprites <baked set prefix>] [--watch] [--shot out.png] [--seconds S] [--check] [--world] [--stateless] [--time-scale K]\n";

const Options = struct {
    path: []const u8,
    sprites: ?[]const u8 = null,
    watch: bool = false,
    shot: ?[]const u8 = null,
    seconds: f32 = 0.4,
    check: bool = false,
    world: bool = false,
    stateless: bool = false,
    time_scale: f32 = 1,

    fn parse(args: []const [:0]const u8) !Options {
        var o: Options = .{ .path = "" };
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (std.mem.eql(u8, arg, "--watch")) {
                o.watch = true;
            } else if (std.mem.eql(u8, arg, "--check")) {
                o.check = true;
            } else if (std.mem.eql(u8, arg, "--world")) {
                o.world = true;
            } else if (std.mem.eql(u8, arg, "--stateless")) {
                o.stateless = true;
            } else if (std.mem.eql(u8, arg, "--sprites") or std.mem.eql(u8, arg, "--shot") or std.mem.eql(u8, arg, "--seconds") or std.mem.eql(u8, arg, "--time-scale")) {
                i += 1;
                if (i >= args.len) return error.InvalidArguments;
                if (std.mem.eql(u8, arg, "--sprites")) o.sprites = args[i];
                if (std.mem.eql(u8, arg, "--shot")) o.shot = args[i];
                if (std.mem.eql(u8, arg, "--seconds")) o.seconds = try std.fmt.parseFloat(f32, args[i]);
                if (std.mem.eql(u8, arg, "--time-scale")) o.time_scale = try std.fmt.parseFloat(f32, args[i]);
            } else if (arg.len > 0 and arg[0] != '-' and o.path.len == 0) {
                o.path = arg;
            } else return error.InvalidArguments;
        }
        if (o.path.len == 0 or !std.math.isFinite(o.seconds) or o.seconds < 0 or o.check and o.stateless) return error.InvalidArguments;
        return o;
    }
};

/// The sprite set the effect draws with, plus the owner of any bytes read from disk.
const Sprites = struct {
    set: anim.SpriteSet,
    pages: []const []const u8,
    blob: ?[]align(4) u8 = null,
    page_bytes: [][]u8 = &.{},

    fn load(a: std.mem.Allocator, io: std.Io, prefix: ?[]const u8) !Sprites {
        const p = prefix orelse return .{ .set = try anim.SpriteSet.load(&builtin_blob), .pages = &builtin_pages };
        const dir = std.Io.Dir.cwd();
        const blob_path = try std.fmt.allocPrint(a, "{s}.gkss", .{p});
        defer a.free(blob_path);
        const blob = try dir.readFileAllocOptions(io, blob_path, a, .limited(64 << 20), .of(u32), null);
        errdefer a.free(blob);
        const set = try anim.SpriteSet.load(blob);
        const bytes = try a.alloc([]u8, set.pages.len);
        errdefer a.free(bytes);
        var done: usize = 0;
        errdefer for (bytes[0..done]) |b| a.free(b);
        for (bytes, 0..) |*b, i| {
            const page_path = try std.fmt.allocPrint(a, "{s}-{d}.png", .{ p, i });
            defer a.free(page_path);
            b.* = try dir.readFileAlloc(io, page_path, a, .limited(64 << 20));
            done += 1;
        }
        return .{ .set = set, .pages = @ptrCast(bytes), .blob = blob, .page_bytes = bytes };
    }

    fn deinit(s: *Sprites, a: std.mem.Allocator) void {
        for (s.page_bytes) |b| a.free(b);
        a.free(s.page_bytes);
        if (s.blob) |b| a.free(b);
    }
};

/// Everything that needs no GPU: the sprite set, the watched effect and the particle system.
const Sim = struct {
    a: std.mem.Allocator,
    sprites: Sprites,
    watcher: particles.Watcher,
    sys: particles.System,
    /// Owners of the sample hooks registered below, so effects can say `.custom = "spiral"`, `"swirl"` or `"shake"`.
    spiral: particles.examples.Spiral = .{},
    swirl: particles.examples.Swirl = .{},
    shake: particles.examples.Turbulence = .{},
    watch: bool,
    centre_handle: particles.Handle = particles.Handle.none,
    idle: f32 = 0,
    /// Set with `--stateless`: the effect is drawn from this time by `particles.stateless`, and the system plays nothing.
    stateless_time: ?f64 = null,

    fn init(a: std.mem.Allocator, io: std.Io, o: Options) !Sim {
        var s: Sim = .{ .a = a, .sprites = try Sprites.load(a, io, o.sprites), .watcher = undefined, .sys = undefined, .watch = o.watch };
        errdefer s.sprites.deinit(a);
        var report: std.Io.Writer.Allocating = .init(a);
        defer report.deinit();
        s.watcher = particles.Watcher.init(a, io, o.path, &report.writer, .{ .sprites = s.sprites.set }) catch |err| {
            std.debug.print("{s}", .{report.written()});
            return err;
        };
        errdefer s.watcher.deinit();
        s.sys = try particles.System.init(a, .{ .max_particles = max_particles, .max_emitters = max_emitters, .sprites = s.sprites.set, .time_scale = o.time_scale });
        if (o.stateless) s.stateless_time = 0;
        return s;
    }

    /// This frame's draw instances: from the system, or the stateless still at `stateless_time`.
    fn emit(s: *Sim, out: []particles.Instance) usize {
        const t = s.stateless_time orelse return s.sys.emit(out);
        return particles.stateless.emit(s.watcher.effect(), .{ .seed = 1, .at = centre, .sprites = s.sprites.set }, t, out);
    }

    /// Registers the sample hooks. Called once the Sim sits at its final address (the hooks point at its fields).
    fn registerHooks(s: *Sim) !void {
        try s.sys.registerShape("spiral", s.spiral.hook());
        try s.sys.registerModifier("swirl", s.swirl.hook());
        try s.sys.registerModifier("shake", s.shake.hook());
    }

    fn deinit(s: *Sim) void {
        s.sys.deinit();
        s.watcher.deinit();
        s.sprites.deinit(s.a);
    }

    fn playAt(s: *Sim, at: [2]f32) particles.Handle {
        if (s.stateless_time != null) return particles.Handle.none;
        return s.watcher.play(&s.sys, at, .{});
    }

    /// One fixed step: reload on change, replay the centre effect once it has finished and its particles are gone.
    fn update(s: *Sim, step_dt: f32) void {
        if (s.stateless_time) |*t| {
            t.* += @as(f64, step_dt) * s.sys.time_scale;
            return;
        }
        if (s.watch) {
            var report: std.Io.Writer.Allocating = .init(s.a);
            defer report.deinit();
            if (s.watcher.update(step_dt, &report.writer)) std.debug.print("reloaded {s}\n", .{s.watcher.path});
            if (report.written().len != 0) std.debug.print("{s}", .{report.written()});
            s.watcher.collect(&s.sys);
        }
        s.sys.step(step_dt);
        s.replay(step_dt);
    }

    fn replay(s: *Sim, step_dt: f32) void {
        if (s.sys.alive(s.centre_handle)) {
            s.idle = 0;
            return;
        }
        s.idle += step_dt;
        if (s.idle >= 0.5 or s.centre_handle.isNone()) {
            s.centre_handle = s.playAt(centre);
            s.idle = 0;
        }
    }
};

/// The drawer, the sprite texture and the per-frame buffers.
const Gfx = struct {
    a: std.mem.Allocator,
    drawer: gpu.Drawer,
    sheet: gpu.SpriteSheet,
    instances: []particles.Instance,
    world: []gpu.World,
    shapes: []gpu.Shape,
    particle_records: []gpu.ParticleInstance,
    /// One particle layer per blend, then the solid squares the particle layer cannot draw.
    layers: [host.particles.layer_blends.len + 1]gpu.Layer = undefined,
    use_world: bool,
    /// CPU time of the last `frameLayers` call: draining the system and filling the draw records.
    fill_ns: u64 = 0,
    profile: gpu.Profile = .{ .clock = common.cpuTime },
    diag: host.particles.Diag = .{},
    warned: bool = false,

    fn init(a: std.mem.Allocator, device: gpu.Device, sprites: Sprites, use_world: bool) !Gfx {
        var g: Gfx = .{
            .a = a,
            .drawer = try gpu.Drawer.init(a, device, .{ .linear = true }),
            .sheet = undefined,
            .instances = &.{},
            .world = &.{},
            .shapes = &.{},
            .particle_records = &.{},
            .use_world = use_world,
        };
        errdefer g.drawer.deinit();
        try g.drawer.enableShapes();
        g.sheet = try g.drawer.loadSpriteSheet(sprites.set, sprites.pages, .{});
        errdefer g.drawer.releaseSpriteSheet(g.sheet);
        g.instances = try a.alloc(particles.Instance, max_particles);
        errdefer a.free(g.instances);
        // A particle is a solid square or up to `max_shapes_per_instance` shapes.
        g.world = try a.alloc(gpu.World, max_particles * host.particles.max_shapes_per_instance);
        errdefer a.free(g.world);
        g.shapes = try a.alloc(gpu.Shape, max_particles * host.particles.max_shapes_per_instance);
        errdefer a.free(g.shapes);
        g.particle_records = try a.alloc(gpu.ParticleInstance, if (use_world) 0 else max_particles);
        return g;
    }

    fn deinit(g: *Gfx) void {
        g.a.free(g.particle_records);
        g.a.free(g.shapes);
        g.a.free(g.world);
        g.a.free(g.instances);
        g.drawer.releaseSpriteSheet(g.sheet);
        g.drawer.deinit();
    }

    /// The layers for this frame: one world layer, or one particle layer per blend that has particles plus a world
    /// layer for any solid squares (region-less particles) and built-in shapes, drawn after them.
    fn frameLayers(g: *Gfx, sim: *Sim) []const gpu.Layer {
        const t0 = common.cpuTime();
        const n = sim.emit(g.instances);
        const view: host.particles.View = .{ .diag = &g.diag };
        const used: []const gpu.Layer = if (g.use_world) used: {
            const w = host.particles.world(g.world, g.instances[0..n], sim.sprites.set, g.sheet.texture, view);
            g.layers[0] = .{ .world = g.world[0..w] };
            break :used g.layers[0..1];
        } else used: {
            const sprites = host.particles.particleLayers(g.layers[0..host.particles.layer_blends.len], g.particle_records, g.instances[0..n], sim.sprites.set, g.sheet, view);
            var squares = host.particles.solids(g.world, g.instances[0..n], view);
            const ns = host.particles.shapes(g.shapes, g.instances[0..n], view);
            for (g.shapes[0..ns]) |sh| {
                g.world[squares] = .{ .shape = sh };
                squares += 1;
            }
            if (squares == 0) break :used sprites;
            g.layers[sprites.len] = .{ .world = g.world[0..squares] };
            break :used g.layers[0 .. sprites.len + 1];
        };
        g.fill_ns = common.cpuTime() - t0;
        if (g.diag.unknown_regions != 0 and !g.warned) {
            g.warned = true;
            std.debug.print("warning: the effect names a sprite region the set does not have; {s}\n", .{if (g.use_world) "drawing solid squares" else "skipping those particles"});
        }
        return used;
    }

    fn renderOffscreen(g: *Gfx, sim: *Sim, target: gpu.Offscreen) !gpu.Stats {
        const stats = try g.drawer.render(target, .{ .layers = g.frameLayers(sim), .clear = bg, .profile = &g.profile });
        try g.drawer.wait();
        return stats;
    }

    fn renderWindow(g: *Gfx, sim: *Sim, ctx: *host.app.Context) !gpu.Stats {
        return g.drawer.present(ctx.window, .{ .layers = g.frameLayers(sim), .clear = bg });
    }
};

fn initSdl() !void {
    _ = sdl.SDL_SetHint(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER);
    if (!sdl.SDL_Init(sdl.SDL_INIT_VIDEO)) return error.SdlInit;
}

fn runShot(init: std.process.Init, o: Options, path: []const u8) !void {
    try initSdl();
    defer sdl.SDL_Quit();
    var device = try gpu.Device.init();
    defer device.deinit();
    var target = try gpu.Offscreen.init(device, width, height);
    defer target.deinit();
    var sim = try Sim.init(init.gpa, init.io, o);
    defer sim.deinit();
    try sim.registerHooks();
    var gfx = try Gfx.init(init.gpa, device, sim.sprites, o.world);
    defer gfx.deinit();
    sim.centre_handle = sim.playAt(centre);
    const steps: usize = @intFromFloat(@round(o.seconds / dt));
    if (sim.stateless_time != null) {
        // The still at `--seconds`, rendered twice with other moments drawn in between: nothing may carry over.
        const bytes = try init.gpa.alloc(u8, 2 * @as(usize, width) * height * 4);
        defer init.gpa.free(bytes);
        const half = bytes.len / 2;
        sim.stateless_time = o.seconds;
        _ = try gfx.renderOffscreen(&sim, target);
        try target.readRgba(bytes[0..half]);
        for ([_]f64{ 0.05, o.seconds + 1.3, 0, o.seconds * 0.5 }) |other| {
            sim.stateless_time = other;
            _ = try gfx.renderOffscreen(&sim, target);
        }
        sim.stateless_time = o.seconds;
        _ = try gfx.renderOffscreen(&sim, target);
        try target.readRgba(bytes[half..]);
        var differ: usize = 0;
        for (bytes[0..half], bytes[half..]) |x, y| differ += @intFromBool(x != y);
        var lit: usize = 0;
        for (bytes[0..half], 0..) |x, k| lit += @intFromBool(k % 4 != 3 and x > 60);
        std.debug.print("stateless still at {d:.3} s: two renders, {d} bytes compared, {d} differ ({s}); {d} bytes lit\n", .{ o.seconds, half, differ, if (differ == 0) "identical" else "DIFFERENT", lit });
        if (differ != 0) return error.StatelessStillDiffers;
    } else {
        for (0..steps) |_| sim.sys.step(dt);
        _ = try gfx.renderOffscreen(&sim, target);
    }
    try common.ensureParent(init.io, path);
    const path_z = try init.arena.allocator().allocSentinel(u8, path.len, 0);
    @memcpy(path_z, path);
    try target.writePng(init.gpa, path_z);
    std.debug.print("{s}: {d} particles alive after {d:.2} s, wrote {s}\n", .{ o.path, sim.sys.count(), o.seconds, path });
}

fn medianRaw(samples: []u64) u64 {
    std.mem.sort(u64, samples, {}, std.sort.asc(u64));
    return samples[(samples.len - 1) / 2];
}

fn median(samples: []u64) f64 {
    return @as(f64, @floatFromInt(medianRaw(samples))) / 1e6;
}

fn runCheck(init: std.process.Init, o: Options) !void {
    try initSdl();
    defer sdl.SDL_Quit();
    var device = gpu.Device.init() catch null;
    defer if (device) |*dev| dev.deinit();
    var counter = std.testing.FailingAllocator.init(init.gpa, .{});
    const a = counter.allocator();
    var target: ?gpu.Offscreen = if (device) |dev| try gpu.Offscreen.init(dev, width, height) else null;
    defer if (target) |*t| t.deinit();
    var sim = try Sim.init(a, init.io, o);
    defer sim.deinit();
    try sim.registerHooks();
    var gfx: ?Gfx = if (device) |dev| try Gfx.init(a, dev, sim.sprites, o.world) else null;
    defer if (gfx) |*g| g.deinit();
    var scratch: [max_particles]particles.Instance = undefined;

    // Warm: several replays of the effect, and enough frames for the drawer's buffers to settle.
    sim.centre_handle = sim.playAt(centre);
    for (0..180) |_| {
        sim.sys.step(dt);
        sim.replay(dt);
        if (gfx) |*g| _ = try g.renderOffscreen(&sim, target.?);
    }
    sim.sys.stats = .{};
    const baseline = counter.allocated_bytes;
    const calls = counter.alloc_index;
    var step_ns: [300]u64 = undefined;
    var fill_ns: [300]u64 = undefined;
    var prepare_ns: [300]u64 = undefined;
    var upload: [300]u64 = undefined;
    var peak: usize = 0;
    var instances_peak: usize = 0;
    var draws: usize = 0;
    for (&step_ns, &fill_ns, &prepare_ns, &upload) |*ns, *fill, *prepare, *bytes| {
        const t0 = common.cpuTime();
        sim.sys.step(dt);
        ns.* = common.cpuTime() - t0;
        sim.replay(dt);
        peak = @max(peak, sim.sys.count());
        if (gfx) |*g| {
            const stats = try g.renderOffscreen(&sim, target.?);
            draws = @max(draws, stats.draws);
            instances_peak = @max(instances_peak, stats.quads);
            fill.* = g.fill_ns;
            prepare.* = g.profile.times.prepare + g.profile.times.staging;
            bytes.* = stats.vertex_upload_bytes + stats.paint_upload_bytes + stats.instance_upload_bytes + stats.particle_upload_bytes;
        } else {
            instances_peak = @max(instances_peak, sim.sys.emit(&scratch));
            fill.* = 0;
            prepare.* = 0;
            bytes.* = 0;
        }
    }
    const allocated = counter.allocated_bytes - baseline;
    const alloc_calls = counter.alloc_index - calls;
    const s = sim.sys.stats;
    std.debug.print(
        "fx-preview check {s} ({s}): 300 warm frames, {d} particles peak, {d} emitted, {d} dropped, {d} drawn peak, {d} draws max, {d:.4} ms step median, {d:.4} ms fill median, {d:.4} ms prepare median, {d} upload bytes/frame median, {d} allocation bytes in {d} calls{s}\n",
        .{
            std.fs.path.basename(o.path),
            if (o.world) "world" else "particle layer",
            peak,
            s.spawned,
            s.dropped,
            instances_peak,
            draws,
            median(&step_ns),
            median(&fill_ns),
            median(&prepare_ns),
            medianRaw(&upload),
            allocated,
            alloc_calls,
            if (gfx != null) "" else " (no GPU: simulation only)",
        },
    );
    if (allocated != 0 or alloc_calls != 0) return error.FrameAllocated;
    if (s.spawned == 0) return error.NothingEmitted;
}

var window_init: std.process.Init = undefined;
var window_opts: Options = undefined;

const Window = struct {
    pub const config: host.app.Config = .{ .title = "GabKit fx preview", .width = width, .height = height };
    sim: Sim = undefined,
    gfx: Gfx = undefined,
    frames: u32 = 0,

    pub fn init(w: *Window, ctx: *host.app.Context, _: [][*c]u8) !void {
        w.sim = try Sim.init(window_init.gpa, window_init.io, window_opts);
        errdefer w.sim.deinit();
        try w.sim.registerHooks();
        w.gfx = try Gfx.init(window_init.gpa, ctx.device, w.sim.sprites, window_opts.world);
    }

    pub fn event(w: *Window, ctx: *host.app.Context, e: host.app.Event) !void {
        switch (e) {
            .back => ctx.stop = true,
            .pointer_down => |p| _ = w.sim.playAt(.{ p.x, p.y }),
            .sdl => |ev| if (ev.type == sdl.SDL_EVENT_KEY_DOWN and ev.key.key == sdl.SDLK_ESCAPE) {
                ctx.stop = true;
            },
            else => {},
        }
    }

    pub fn tick(w: *Window, _: *host.app.Context, step_dt: f32) !void {
        w.sim.update(step_dt);
    }

    pub fn frame(w: *Window, ctx: *host.app.Context, _: f32) !void {
        _ = w.gfx.renderWindow(&w.sim, ctx) catch |err| {
            if (err == error.SwapchainUnavailable) return;
            return err;
        };
        w.frames += 1;
        if (w.frames % 60 == 0) {
            const s = w.sim.sys.stats;
            std.debug.print("fx: {d} alive, {d} emitters, {d} spawned, {d} dropped, peak {d}\n", .{ w.sim.sys.count(), w.sim.sys.emitterCount(), s.spawned, s.dropped, s.peak_alive });
        }
    }

    pub fn quit(w: *Window, _: *host.app.Context) void {
        w.gfx.deinit();
        w.sim.deinit();
    }
};

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len == 2 and std.mem.eql(u8, args[1], "--help")) {
        std.debug.print("{s}", .{usage});
        return;
    }
    const opts = Options.parse(args[1..]) catch |err| {
        std.debug.print("{s}", .{usage});
        return err;
    };
    if (opts.check) return runCheck(init, opts) catch |err| {
        std.debug.print("fx-preview check: {s}\n", .{@errorName(err)});
        return err;
    };
    if (opts.shot) |path| return runShot(init, opts, path);
    window_init = init;
    window_opts = opts;
    const argv = try a.allocSentinel([*c]u8, args.len, null);
    for (args, argv) |arg, *ptr| ptr.* = @constCast(arg.ptr);
    const rc = host.app.Callbacks(Window).run(@intCast(argv.len), argv.ptr);
    if (rc != 0) return error.WindowFailed;
}
