//! Effekseer demo: effects drawn between world sprite layers. Ground below, then effects layer 0, a translucent
//! pillar sprite, then effects layer 1 on top of it, so the shots show the layer order.
const std = @import("std");
const host = @import("gk_host");
const gpu = host.gpu;
const efk = host.efk;
const sdl = host.sdl;
const ui = host.ui;
const g3 = host.scene3d;
const common = @import("demo-common.zig");

const arena_w: f32 = 640;
const arena_h: f32 = 360;
const fps = 60;
const dt: f32 = 1.0 / 60.0;
const data_dir = "host/tests/data/efk/";
const bg: ui.draw.Color = .{ .r = 24, .g = 30, .b = 44, .a = 255 };

const Spec = struct {
    file: []const u8,
    x: f32,
    y: f32,
    /// Effekseer layer; the frame draws 0 below the pillar and 1 above it.
    layer: u5,
    /// Applied to most parameters only for effect format versions 8 and up (see `Effect.version`); older samples use `scale`.
    magnification: f32 = 1,
    scale: f32 = 1,
    /// Rotation around z in radians.
    rotation: f32 = 0,
    /// Rotation around x in radians; some samples were authored to lie in the xz plane.
    pitch: f32 = 0,
};

const specs = [_]Spec{
    .{ .file = "Laser01.efkefc", .x = 130, .y = 100, .layer = 0, .magnification = 10 },
    .{ .file = "square_b.efkefc", .x = 330, .y = 70, .layer = 0, .magnification = 4 },
    .{ .file = "Simple_Ring_Shape1.efk", .x = 520, .y = 90, .layer = 0, .scale = 20, .pitch = 1.5708 },
    .{ .file = "Simple_Track1.efk", .x = 110, .y = 270, .layer = 0, .scale = 20 },
    .{ .file = "Simple_Ribbon_Parent.efk", .x = 280, .y = 200, .layer = 0, .scale = 15, .pitch = 1.5708 },
    .{ .file = "block_simple.efk", .x = 420, .y = 250, .layer = 0, .magnification = 6 },
    .{ .file = "block.efk", .x = 540, .y = 250, .layer = 0, .scale = 20 },
    // GPU particles: compute shaders move them, a vertex shader reads the pool.
    .{ .file = "GpuParticles_sprite_simple.efkefc", .x = 470, .y = 170, .layer = 0, .magnification = 20 },
    .{ .file = "GpuParticles_trails_simple.efkefc", .x = 170, .y = 180, .layer = 0, .magnification = 20 },
    // Straddles the pillar and draws above it.
    .{ .file = "square_r.efkefc", .x = 320, .y = 180, .layer = 1, .magnification = 4 },
    // Straddles the pillar and draws below it.
    .{ .file = "Laser01.efkefc", .x = 320, .y = 250, .layer = 0, .magnification = 10, .rotation = 0.5 },
};

/// `--only FILE` keeps one effect, for debugging.
var only: ?[]const u8 = null;
/// `--watch DIR` reads the effects and their textures from DIR and reloads a file when it changes.
var watch_dir: ?[]const u8 = null;

const Files = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    root: []const u8,
    owns_root: bool = false,
    last: ?[]u8 = null,

    fn read(context: ?*anyopaque, path: [:0]const u8) ?[]const u8 {
        const self: *Files = @ptrCast(@alignCast(context.?));
        return self.load(path) catch null;
    }

    fn load(self: *Files, path: []const u8) ![]u8 {
        if (self.last) |bytes| self.gpa.free(bytes);
        self.last = null;
        const full = try std.fmt.allocPrint(self.gpa, "{s}{s}", .{ self.root, path });
        defer self.gpa.free(full);
        self.last = try std.Io.Dir.cwd().readFileAlloc(self.io, full, self.gpa, .limited(64 << 20));
        return self.last.?;
    }

    fn deinit(self: *Files) void {
        if (self.last) |bytes| self.gpa.free(bytes);
        if (self.owns_root) self.gpa.free(self.root);
    }
};

const Emitter = struct {
    spec: Spec,
    effect: efk.Effect,
    handle: efk.Handle = .invalid,
    watch: ?efk.Watch = null,
    path: []u8 = &.{},
};

const Demo = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    drawer: gpu.Drawer,
    manager: efk.Manager = undefined,
    files: Files,
    emitters: [specs.len]Emitter = undefined,
    loaded: usize = 0,
    frame: usize = 0,
    /// `--check` only: draw inside a post bracket (the HDR world after `enablePost` with HDR).
    post: bool = false,

    /// In place: the manager keeps a pointer to the drawer.
    fn init(d: *Demo, gabkit: std.mem.Allocator, hooks: std.mem.Allocator, io: std.Io, device: gpu.Device) !void {
        const root = if (watch_dir) |dir| try std.fmt.allocPrint(gabkit, "{s}/", .{dir}) else data_dir;
        d.* = .{ .gpa = gabkit, .io = io, .drawer = undefined, .files = .{ .io = io, .gpa = gabkit, .root = root, .owns_root = watch_dir != null } };
        d.drawer = try gpu.Drawer.init(gabkit, device, .{});
        errdefer d.drawer.deinit();
        d.manager = try efk.Manager.init(.{ .max_instances = 4000, .allocator = hooks, .drawer = &d.drawer });
        errdefer d.manager.deinit();
        errdefer for (d.emitters[0..d.loaded]) |e| e.effect.release();
        for (specs) |spec| {
            if (only) |name| if (!std.mem.eql(u8, name, spec.file)) continue;
            const bytes = try d.files.load(spec.file);
            const effect = try d.manager.loadEffect(bytes, .{
                .magnification = spec.magnification,
                .loader = .{ .context = &d.files, .read = Files.read },
            });
            d.emitters[d.loaded] = .{ .spec = spec, .effect = effect };
            d.loaded += 1;
            if (watch_dir != null) {
                const e = &d.emitters[d.loaded - 1];
                e.path = try std.fmt.allocPrint(d.gpa, "{s}{s}", .{ d.files.root, spec.file });
                e.watch = efk.Watch.init(io, e.path);
            }
        }
        // Before warm: the winding of culled pipelines follows the camera.
        d.manager.setPixelCamera(arena_w, arena_h, 0, 0);
        var effects: [specs.len]efk.Effect = undefined;
        for (d.emitters[0..d.loaded], &effects) |e, *out| out.* = e.effect;
        try d.manager.warm(effects[0..d.loaded], .{});
        d.manager.setLight(.{ 0.3, -0.5, 1 }, 0xffffffff, 0x606060ff);
    }

    fn deinit(d: *Demo) void {
        for (d.emitters[0..d.loaded]) |e| {
            e.effect.release();
            d.gpa.free(e.path);
        }
        d.manager.deinit();
        d.drawer.deinit();
        d.files.deinit();
    }

    fn reloadChanged(d: *Demo) void {
        const now = sdl.SDL_GetTicksNS();
        for (d.emitters[0..d.loaded]) |*e| {
            var watch = &(e.watch orelse continue);
            if (!watch.poll(d.io, now)) continue;
            const bytes = d.files.load(e.spec.file) catch continue;
            d.manager.reloadEffect(e.effect, bytes, .{ .context = &d.files, .read = Files.read }) catch |err| {
                std.debug.print("reload {s}: {s}\n", .{ e.spec.file, @errorName(err) });
                continue;
            };
            std.debug.print("reloaded {s}\n", .{e.spec.file});
        }
    }

    fn update(d: *Demo, seconds: f32) void {
        if (watch_dir != null) d.reloadChanged();
        for (d.emitters[0..d.loaded]) |*e| {
            if (!d.manager.exists(e.handle)) {
                e.handle = d.manager.play(e.effect, e.spec.x, e.spec.y, 0);
                d.manager.setLayer(e.handle, e.spec.layer);
                d.manager.setRotation(e.handle, e.spec.pitch, 0, e.spec.rotation);
                d.manager.setScale(e.handle, e.spec.scale, e.spec.scale, e.spec.scale);
            }
        }
        d.manager.update(seconds);
        d.frame += 1;
    }

    const ground = blk: {
        var cells: [8 * 5]ui.draw.Rect = undefined;
        for (&cells, 0..) |*cell, i| cell.* = .{ .x = @floatFromInt(i % 8 * 80), .y = @floatFromInt(i / 8 * 72), .w = 78, .h = 70 };
        break :blk cells;
    };
    var ground_world: [ground.len]gpu.World = undefined;
    var ground_ready = false;
    const pillar = [_]gpu.World{
        .{ .solid = .{ .dst = .{ .x = 296, .y = 40, .w = 48, .h = 280 }, .tint = .{ .r = 40, .g = 80, .b = 150, .a = 150 } } },
        .{ .solid = .{ .dst = .{ .x = 296, .y = 40, .w = 4, .h = 280 }, .tint = .{ .r = 220, .g = 230, .b = 255, .a = 255 } } },
    };

    fn layers(d: *Demo, out: *[6]gpu.Layer) error{NoRenderer}![]const gpu.Layer {
        if (!ground_ready) {
            ground_ready = true;
            for (&ground_world, ground, 0..) |*w, cell, i| {
                const shade: u8 = if ((i % 8 + i / 8) % 2 == 0) 52 else 64;
                w.* = .{ .solid = .{ .dst = cell, .tint = .{ .r = shade, .g = shade + 8, .b = shade + 20, .a = 255 } } };
            }
        }
        d.manager.setPixelCamera(arena_w, arena_h, 0, 0);
        const first: usize = if (d.post) 1 else 0;
        out[0] = .post_world;
        out[first..][0..4].* = .{
            .{ .world = &ground_world },
            .{ .external = try d.manager.externalLayer(0) },
            .{ .world = &pillar },
            .{ .external = try d.manager.externalLayer(1) },
        };
        if (!d.post) return out[0..4];
        out[5] = .{ .post = .{ .tonemap = .none } };
        return out[0..6];
    }

    fn render(d: *Demo, target: gpu.Offscreen) !gpu.Stats {
        var buffer: [6]gpu.Layer = undefined;
        const stats = try d.drawer.render(target, .{ .layers = try d.layers(&buffer), .clear = bg });
        try d.drawer.wait();
        return stats;
    }
};

/// `--soft` (G3-4 phase 2): a 3D scene, a ground and three pillars, with a square effect standing on it and cutting through it.
/// The scene keeps its depth (`Scene3d.soft_particles`) and the effect's soft particles fade it where it meets the geometry;
/// `--off` draws the same frame without the fade, `--ab` alternates every two seconds (off first). The camera orbits slowly.
const soft_w = 960;
const soft_h = 540;

const Soft = struct {
    gpa: std.mem.Allocator,
    drawer: gpu.Drawer,
    manager: efk.Manager = undefined,
    files: Files,
    effect: efk.Effect = undefined,
    handles: [3]efk.Handle = undefined,
    ground: gpu.MeshId = undefined,
    cube: gpu.MeshId = undefined,
    list: [4]gpu.Instance3d = undefined,
    layers: [2]gpu.Layer = undefined,
    time: f32 = 0,
    off: bool = false,
    alternate: bool = false,

    const positions = [3][3]f32{ .{ -3.2, 0, 0.5 }, .{ 0, 0, -1.2 }, .{ 3.2, 0, 0.5 } };
    const sky: ui.draw.Color = .{ .r = 28, .g = 34, .b = 52, .a = 255 };

    /// In place: the manager keeps a pointer to the drawer.
    fn init(d: *Soft, gabkit: std.mem.Allocator, hooks: std.mem.Allocator, io: std.Io, device: gpu.Device) !void {
        d.* = .{ .gpa = gabkit, .drawer = undefined, .files = .{ .io = io, .gpa = gabkit, .root = data_dir } };
        d.drawer = try gpu.Drawer.init(gabkit, device, .{});
        errdefer d.drawer.deinit();
        d.manager = try efk.Manager.init(.{ .max_instances = 500, .allocator = hooks, .drawer = &d.drawer });
        errdefer d.manager.deinit();
        const ground_bytes = try host.shapes.plane(gabkit, 40, 1, .{ .base_color = .{ 0.3, 0.34, 0.3, 1 }, .metallic = 0, .roughness = 0.9 }, &.{});
        defer gabkit.free(ground_bytes);
        d.ground = try d.drawer.loadMesh(ground_bytes, null);
        const cube_bytes = try host.shapes.cube(gabkit, 1, .{ .base_color = .{ 0.55, 0.5, 0.45, 1 }, .metallic = 0, .roughness = 0.8 }, &.{});
        defer gabkit.free(cube_bytes);
        d.cube = try d.drawer.loadMesh(cube_bytes, null);
        const bytes = try d.files.load("square_r.efkefc");
        d.effect = try d.manager.loadEffect(bytes, .{ .magnification = 0.2, .loader = .{ .context = &d.files, .read = Files.read } });
        errdefer d.effect.release();
        d.effect.setSoftDistance(1.2, 0, 0);
        d.manager.setSceneCamera(d.camera(0), soft_w, soft_h);
        try d.manager.warm(&.{d.effect}, .{});
        try d.drawer.prepareSoftParticles(.{ .viewport = .{ soft_w, soft_h } });
        for (&d.handles, positions) |*h, p| h.* = d.manager.play(d.effect, p[0], p[1], p[2]);
    }

    fn deinit(d: *Soft) void {
        d.effect.release();
        d.manager.deinit();
        d.drawer.deinit();
        d.files.deinit();
    }

    fn camera(d: *const Soft, t: f32) g3.Camera {
        _ = d;
        var cam = g3.Camera.perspective(0.8, @as(f32, soft_w) / soft_h, 0.5, 80, .metal);
        const a = 0.3 * @sin(t * 0.6);
        cam.lookAt(g3.Vec3.init(12 * @sin(a), 4.2, 12 * @cos(a)), g3.Vec3.init(0, 0.6, 0), g3.Vec3.unit_y);
        return cam;
    }

    fn softOn(d: *const Soft) bool {
        if (d.alternate) return @mod(@floor(d.time / 2), 2) == 1;
        return !d.off;
    }

    fn update(d: *Soft, seconds: f32) void {
        d.time += seconds;
        for (&d.handles, positions) |*h, p| {
            if (!d.manager.exists(h.*)) h.* = d.manager.play(d.effect, p[0], p[1], p[2]);
        }
        d.manager.update(seconds);
    }

    fn render(d: *Soft, target: gpu.Offscreen) !gpu.Stats {
        const cam = d.camera(d.time);
        d.manager.setSceneCamera(cam, soft_w, soft_h);
        const world = struct {
            fn at(x: f32, z: f32, sx: f32, sy: f32, sz: f32) g3.Mat4 {
                return g3.Mat4.fromTrs(.{ .translation = g3.Vec3.init(x, sy / 2, z), .scale = g3.Vec3.init(sx, sy, sz) });
            }
        };
        d.list = .{
            .{ .mesh = d.ground },
            .{ .mesh = d.cube, .world = world.at(-1.6, -2.4, 0.9, 1.4, 0.9) },
            .{ .mesh = d.cube, .world = world.at(1.7, -2.9, 1.1, 0.7, 1.1) },
            .{ .mesh = d.cube, .world = world.at(0, 1.6, 1.0, 0.5, 1.0) },
        };
        d.layers = .{
            .{ .scene3d = .{
                .camera = cam,
                .clear = .{ .color_depth = sky },
                .lighting = .{ .sun = .{ .direction = .{ -0.4, -1, -0.5 }, .intensity = 0.7 }, .ambient = .{ .flat = .{ 0.12, 0.14, 0.2 } } },
                .instances = &d.list,
                .soft_particles = d.softOn(),
            } },
            .{ .external = try d.manager.externalLayer(0) },
        };
        const stats = try d.drawer.render(target, .{ .layers = &d.layers, .clear = sky });
        try d.drawer.wait();
        return stats;
    }
};

const Options = struct {
    action: union(enum) { window, check, shot: []const u8, video: []const u8 } = .window,
    soft: bool = false,
    off: bool = false,
    alternate: bool = false,
    seconds: f32 = 6,
    at: f32 = 1.5,
    watch: ?[]const u8 = null,
    only: ?[]const u8 = null,

    fn parse(args: []const [:0]const u8) !Options {
        var o: Options = .{};
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (std.mem.eql(u8, arg, "--soft")) {
                o.soft = true;
            } else if (std.mem.eql(u8, arg, "--off")) {
                o.off = true;
            } else if (std.mem.eql(u8, arg, "--ab")) {
                o.alternate = true;
            } else if (std.mem.eql(u8, arg, "--check")) {
                o.action = .check;
            } else if (std.mem.eql(u8, arg, "--window")) {
                o.action = .window;
            } else if (std.mem.eql(u8, arg, "--shot") or std.mem.eql(u8, arg, "--video") or std.mem.eql(u8, arg, "--seconds") or
                std.mem.eql(u8, arg, "--at") or std.mem.eql(u8, arg, "--watch") or std.mem.eql(u8, arg, "--only"))
            {
                i += 1;
                if (i >= args.len) return error.InvalidArguments;
                if (std.mem.eql(u8, arg, "--shot")) o.action = .{ .shot = args[i] };
                if (std.mem.eql(u8, arg, "--video")) o.action = .{ .video = args[i] };
                if (std.mem.eql(u8, arg, "--seconds")) o.seconds = try std.fmt.parseFloat(f32, args[i]);
                if (std.mem.eql(u8, arg, "--at")) o.at = try std.fmt.parseFloat(f32, args[i]);
                if (std.mem.eql(u8, arg, "--watch")) o.watch = args[i];
                if (std.mem.eql(u8, arg, "--only")) o.only = args[i];
            } else return error.InvalidArguments;
        }
        if (!std.math.isFinite(o.seconds) or o.seconds <= 0 or !std.math.isFinite(o.at) or o.at < 0) return error.InvalidArguments;
        return o;
    }
};

fn openGpu() !gpu.Device {
    _ = sdl.SDL_SetHint(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER);
    if (!sdl.SDL_Init(sdl.SDL_INIT_VIDEO)) return error.SdlInit;
    return gpu.Device.init();
}

fn runCheck(init: std.process.Init) !void {
    var device = openGpu() catch {
        std.debug.print("efk-demo check skipped: {s}\n", .{sdl.SDL_GetError()});
        return;
    };
    defer sdl.SDL_Quit();
    defer device.deinit();
    var gabkit = std.testing.FailingAllocator.init(init.gpa, .{});
    var hooks = std.testing.FailingAllocator.init(init.gpa, .{});
    var target = try gpu.Offscreen.init(device, 640, 360);
    defer target.deinit();
    var demo: Demo = undefined;
    try demo.init(gabkit.allocator(), hooks.allocator(), init.io, device);
    defer demo.deinit();

    for (demo.emitters[0..demo.loaded]) |e| {
        if (e.effect.unsupported().any()) std.debug.print("efk-demo: {s} not drawn: {f}\n", .{ e.spec.file, e.effect.unsupported() });
    }
    // Four seconds warm everything, including effects that start drawing later. A trail's renderer reserves exactly its
    // instance count, so its vector grows (once, through the hooks) until the longest trail was drawn, at 3.4 s.
    for (0..240) |_| {
        demo.update(dt);
        _ = try demo.render(target);
    }
    const warm_pipelines = demo.manager.stats().pipelines;
    const warm_growths = demo.manager.stats().growths;
    const gabkit_before = gabkit.allocated_bytes;
    const hooks_before = hooks.allocated_bytes;
    const hook_calls_before = hooks.allocations + hooks.deallocations;
    var draws_max: u32 = 0;
    var draws_total: u64 = 0;
    var upload_total: u64 = 0;
    var upload_max: u32 = 0;
    var instances_max: u32 = 0;
    var dispatch_total: u64 = 0;
    var emitters_max: u32 = 0;
    var particles_max: u32 = 0;
    const frames = 600;
    for (0..frames) |_| {
        demo.update(dt);
        _ = try demo.render(target);
        const s = demo.manager.stats();
        draws_max = @max(draws_max, s.draws);
        draws_total += s.draws;
        upload_total += s.upload_bytes;
        upload_max = @max(upload_max, s.upload_bytes);
        instances_max = @max(instances_max, demo.manager.totalInstanceCount());
        dispatch_total += s.dispatches;
        const live = demo.manager.gpuParticles();
        emitters_max = @max(emitters_max, live.emitters);
        particles_max = @max(particles_max, live.particles);
    }
    const stats = demo.manager.stats();
    const gabkit_bytes = gabkit.allocated_bytes - gabkit_before;
    const hooks_bytes = hooks.allocated_bytes - hooks_before;
    const hook_calls = hooks.allocations + hooks.deallocations - hook_calls_before;
    std.debug.print(
        "efk-demo check: {d} frames, {d} effects, {d} instances max, {d} recorded draws/frame (max {d}), {d} pipelines ({d} created after warm-up), {d} upload bytes/frame (max {d}), {d} model buffers\n",
        .{ frames, demo.loaded, instances_max, draws_total / frames, draws_max, stats.pipelines, stats.pipelines - warm_pipelines, upload_total / frames, upload_max, stats.model_buffers },
    );
    std.debug.print(
        "efk-demo GPU particles {s}: {d:.1} compute dispatches/frame, {d} emitters active (max), {d} particles (max)\n",
        .{ if (demo.manager.gpuParticlesSupported()) "supported" else "unsupported on this device", @as(f64, @floatFromInt(dispatch_total)) / frames, emitters_max, particles_max },
    );
    std.debug.print(
        "efk-demo allocation over {d} warm frames: GabKit {d} bytes, Effekseer hooks {d} bytes in {d} allocator calls (pool: {d} chunks, {d} large blocks since load), renderer buffer growths {d}\n",
        .{ frames, gabkit_bytes, hooks_bytes, hook_calls, efk.hookPoolStats().grows, efk.hookPoolStats().passed, stats.growths - warm_growths },
    );
    if (gabkit_bytes != 0) return error.FrameAllocated;
    // The effects replay as they end, so play and update run every frame: their blocks come from the hook pool (GKIT-55).
    if (hook_calls != 0) return error.EffectsAllocated;
    if (stats.pipelines != warm_pipelines) return error.PipelineAfterWarmup;
    if (stats.growths != warm_growths) return error.BufferGrowth;
    if (draws_max == 0) return error.NothingDrawn;
    if (demo.manager.gpuParticlesSupported() and (dispatch_total == 0 or emitters_max == 0)) return error.GpuParticlesIdle;
    // The format listener: post with HDR turns on while the demo runs, and the listener warms the HDR world's pipelines at that boundary, so the
    // frames drawn in it create none (after the plain run above, so its figures cover the plain path; the HDR frames below are checked on their own).
    try demo.manager.listenFormats();
    const before_hdr = demo.manager.stats().pipelines;
    try demo.drawer.enablePost(.{ .quality = .medium, .hdr = true });
    demo.post = true;
    const hdr_warmed = demo.drawer.post.wantsHdr();
    if (hdr_warmed and demo.manager.stats().pipelines <= before_hdr) return error.ListenerDidNotWarm;
    const violations_before = gpu.gpu_counters.violations;
    for (0..8) |_| {
        demo.update(dt);
        _ = try demo.render(target);
    }
    const hdr_pipelines = demo.manager.stats().pipelines;
    std.debug.print("efk-demo format listener: HDR {s}, {d} pipelines before the toggle, {d} after it, {d} guard violations over the first 8 HDR frames\n", .{ if (hdr_warmed) "on" else "unavailable", before_hdr, hdr_pipelines, gpu.gpu_counters.violations - violations_before });
    if (gpu.gpu_counters.violations != violations_before) return error.PipelineMidFrame;
    // The rest of a second in the HDR world: still nothing created, and nothing allocated in GabKit code.
    const hdr_gabkit_before = gabkit.allocated_bytes;
    for (0..60) |_| {
        demo.update(dt);
        _ = try demo.render(target);
    }
    if (demo.manager.stats().pipelines != hdr_pipelines) return error.PipelineAfterWarmup;
    if (gabkit.allocated_bytes != hdr_gabkit_before) return error.FrameAllocated;
}

fn runShot(init: std.process.Init, opts: Options, path: []const u8) !void {
    var device = try openGpu();
    defer sdl.SDL_Quit();
    defer device.deinit();
    std.debug.print("GPU: {s}\n", .{device.name()});
    var target = try gpu.Offscreen.init(device, 640, 360);
    defer target.deinit();
    var demo: Demo = undefined;
    try demo.init(init.gpa, init.gpa, init.io, device);
    defer demo.deinit();
    const frames: usize = @intFromFloat(opts.at * fps);
    for (0..frames) |_| {
        demo.update(dt);
        _ = try demo.render(target);
    }
    try common.ensureParent(init.io, path);
    const path_z = try init.arena.allocator().allocSentinel(u8, path.len, 0);
    @memcpy(path_z, path);
    try target.writePng(init.gpa, path_z);
    std.debug.print("Wrote {s} at {d:.2} s, {d} instances, {d} draws\n", .{ path, opts.at, demo.manager.totalInstanceCount(), demo.manager.stats().draws });
}

fn runVideo(init: std.process.Init, opts: Options, path: []const u8) !void {
    var device = try openGpu();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var target = try gpu.Offscreen.init(device, 640, 360);
    defer target.deinit();
    var demo: Demo = undefined;
    try demo.init(init.gpa, init.gpa, init.io, device);
    defer demo.deinit();
    const a = init.arena.allocator();
    const full = try common.fullPath(a, path);
    try common.ensureParent(init.io, path);
    var encoder = try common.spawnEncoder(init.io, a, path, full, "640x360", "640:360");
    defer encoder.kill(init.io);
    const rgba = try init.gpa.alloc(u8, @as(usize, target.width) * target.height * 4);
    defer init.gpa.free(rgba);
    const frames: usize = @intFromFloat(opts.seconds * fps);
    for (0..frames) |_| {
        demo.update(dt);
        _ = try demo.render(target);
        try target.readRgba(rgba);
        try encoder.stdin.?.writeStreamingAll(init.io, rgba);
    }
    try common.finishEncoder(init.io, &encoder);
    std.debug.print("Wrote {s} and {s}, {d} frames\n", .{ path, full, frames });
}

fn pixelAt(px: []const u8, x: usize, y: usize) [3]u8 {
    return px[(y * soft_w + x) * 4 ..][0..3].*;
}

fn runSoftCheck(init: std.process.Init) !void {
    var device = openGpu() catch {
        std.debug.print("efk-demo soft check skipped: {s}\n", .{sdl.SDL_GetError()});
        return;
    };
    defer sdl.SDL_Quit();
    defer device.deinit();
    var gabkit = std.testing.FailingAllocator.init(init.gpa, .{});
    var hooks = std.testing.FailingAllocator.init(init.gpa, .{});
    var target = try gpu.Offscreen.init(device, soft_w, soft_h);
    defer target.deinit();
    var demo: Soft = undefined;
    try demo.init(gabkit.allocator(), hooks.allocator(), init.io, device);
    defer demo.deinit();
    const on = try init.gpa.alloc(u8, @as(usize, soft_w) * soft_h * 4);
    defer init.gpa.free(on);
    const off = try init.gpa.alloc(u8, on.len);
    defer init.gpa.free(off);

    for (0..30) |_| {
        demo.update(dt);
        _ = try demo.render(target);
    }
    const warm_pipelines = demo.manager.stats().pipelines;
    const warm_growths = demo.manager.stats().growths;
    const gabkit_before = gabkit.allocated_bytes;
    var soft_frames: u32 = 0;
    for (0..120) |_| {
        demo.update(dt);
        _ = try demo.render(target);
        soft_frames += demo.drawer.scene3dStats().soft_scenes;
    }
    const gabkit_bytes = gabkit.allocated_bytes - gabkit_before;
    // Same instant, with and without the fade.
    demo.time = 3;
    _ = try demo.render(target);
    try target.readRgba(on);
    const stats = demo.drawer.scene3dStats();
    demo.off = true;
    _ = try demo.render(target);
    try target.readRgba(off);
    demo.off = false;
    const off_stats = demo.drawer.scene3dStats();
    var differ: usize = 0;
    var i: usize = 0;
    while (i < on.len) : (i += 4) {
        if (@abs(@as(i32, on[i]) - off[i]) > 12 or @abs(@as(i32, on[i + 1]) - off[i + 1]) > 12) differ += 1;
    }
    std.debug.print("efk-demo soft check: {d} soft scenes in 120 frames, {d} pixels differ with the fade off, {d} bytes allocated warm, {d} pipelines ({d} after warm-up), {d} kept-depth bytes\n", .{ soft_frames, differ, gabkit_bytes, demo.manager.stats().pipelines, demo.manager.stats().pipelines - warm_pipelines, stats.dof_bytes });
    if (soft_frames != 120 or stats.soft_scenes != 1 or stats.soft_refused != 0) return error.SoftSceneMissing;
    if (off_stats.soft_scenes != 0) return error.SoftSceneOn;
    if (differ < 500) return error.SoftFadeInvisible;
    if (gabkit_bytes != 0) return error.FrameAllocated;
    if (demo.manager.stats().pipelines != warm_pipelines) return error.PipelineAfterWarmup;
    if (demo.manager.stats().growths != warm_growths) return error.BufferGrowth;
}

fn runSoftShot(init: std.process.Init, opts: Options, path: []const u8) !void {
    var device = try openGpu();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var target = try gpu.Offscreen.init(device, soft_w, soft_h);
    defer target.deinit();
    var demo: Soft = undefined;
    try demo.init(init.gpa, init.gpa, init.io, device);
    defer demo.deinit();
    demo.off = opts.off;
    demo.alternate = opts.alternate;
    const frames: usize = @intFromFloat(opts.at * fps);
    for (0..frames) |_| {
        demo.update(dt);
        _ = try demo.render(target);
    }
    try common.ensureParent(init.io, path);
    const path_z = try init.arena.allocator().allocSentinel(u8, path.len, 0);
    @memcpy(path_z, path);
    try target.writePng(init.gpa, path_z);
    std.debug.print("Wrote {s} at {d:.2} s (soft particles {s})\n", .{ path, opts.at, if (demo.softOn()) "on" else "off" });
}

fn runSoftVideo(init: std.process.Init, opts: Options, path: []const u8) !void {
    var device = try openGpu();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var target = try gpu.Offscreen.init(device, soft_w, soft_h);
    defer target.deinit();
    var demo: Soft = undefined;
    try demo.init(init.gpa, init.gpa, init.io, device);
    defer demo.deinit();
    demo.off = opts.off;
    demo.alternate = opts.alternate;
    const a = init.arena.allocator();
    const full = try common.fullPath(a, path);
    try common.ensureParent(init.io, path);
    var encoder = try common.spawnEncoder(init.io, a, path, full, "960x540", "640:360");
    defer encoder.kill(init.io);
    const rgba = try init.gpa.alloc(u8, @as(usize, soft_w) * soft_h * 4);
    defer init.gpa.free(rgba);
    const frames: usize = @intFromFloat(opts.seconds * fps);
    for (0..frames) |_| {
        demo.update(dt);
        _ = try demo.render(target);
        try target.readRgba(rgba);
        try encoder.stdin.?.writeStreamingAll(init.io, rgba);
    }
    try common.finishEncoder(init.io, &encoder);
    std.debug.print("Wrote {s} and {s}, {d} frames\n", .{ path, full, frames });
}

var window_init: std.process.Init = undefined;

const Window = struct {
    pub const config: host.app.Config = .{ .title = "GabKit effects", .width = 640, .height = 360 };
    demo: Demo = undefined,

    pub fn init(w: *Window, ctx: *host.app.Context, _: [][*c]u8) !void {
        try w.demo.init(window_init.gpa, window_init.gpa, window_init.io, ctx.device);
    }

    pub fn event(_: *Window, ctx: *host.app.Context, e: host.app.Event) !void {
        switch (e) {
            .back => ctx.stop = true,
            .sdl => |ev| if (ev.type == sdl.SDL_EVENT_KEY_DOWN and ev.key.key == sdl.SDLK_ESCAPE) {
                ctx.stop = true;
            },
            else => {},
        }
    }

    pub fn tick(w: *Window, _: *host.app.Context, dt_s: f32) !void {
        w.demo.update(dt_s);
    }

    pub fn frame(w: *Window, ctx: *host.app.Context, _: f32) !void {
        const pixels = ctx.metrics.pixels;
        var buffer: [6]gpu.Layer = undefined;
        const layer_list = try w.demo.layers(&buffer);
        // The scene sits at the window's top left in device pixels.
        w.demo.manager.setPixelCamera(pixels[0], pixels[1], 0, 0);
        _ = w.demo.drawer.present(ctx.window, .{ .layers = layer_list, .clear = bg }) catch |err| {
            if (err == error.SwapchainUnavailable) return;
            return err;
        };
    }

    pub fn quit(w: *Window, _: *host.app.Context) void {
        w.demo.deinit();
    }
};

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    const usage = "usage: zig build efk-demo -- [--check] [--shot FILE.png [--at S]] [--video FILE.mp4 --seconds S] [--only EFFECT] [--watch DIR] | --soft [--off | --ab] [--check | --shot FILE.png | --video FILE.mp4]\n";
    const opts = Options.parse(args[1..]) catch |err| {
        std.debug.print("{s}", .{usage});
        return err;
    };
    only = opts.only;
    watch_dir = opts.watch;
    if (opts.soft) switch (opts.action) {
        .check => return runSoftCheck(init) catch |err| {
            std.debug.print("efk-demo soft check: {s}\n", .{@errorName(err)});
            return err;
        },
        .shot => |path| return runSoftShot(init, opts, path),
        .video => |path| return runSoftVideo(init, opts, path),
        .window => return error.InvalidArguments,
    };
    switch (opts.action) {
        .check => runCheck(init) catch |err| {
            std.debug.print("efk-demo check: {s}\n", .{@errorName(err)});
            return err;
        },
        .shot => |path| try runShot(init, opts, path),
        .video => |path| try runVideo(init, opts, path),
        .window => {
            window_init = init;
            const argv = try a.allocSentinel([*c]u8, args.len, null);
            for (args, argv) |arg, *ptr| ptr.* = @constCast(arg.ptr);
            const rc = host.app.Callbacks(Window).run(@intCast(argv.len), argv.ptr);
            if (rc != 0) return error.WindowFailed;
        },
    }
}
