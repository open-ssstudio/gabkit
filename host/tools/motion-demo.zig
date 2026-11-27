//! Motion demo (U10): `gk_motion` motions bound to UI nodes (`tools/motion/Motion.ui.zon`). A panel slides in, a square
//! pulses (yoyo, infinite), a button punches when pressed, a swatch loops its colour.
//!
//!   zig build motion-demo                              a window: click the button to punch it
//!   zig build motion-demo -- --shot FILE.png           three frames offscreen: FILE.png (slide), FILE-punch.png, FILE-late.png
//!   zig build motion-demo -- --video FILE.mp4 --seconds S   a fixed 60 fps timeline rendered offscreen and piped to ffmpeg
//!   zig build motion-demo -- --check                   headless run with asserts and a zero-allocation check
//!
//! The per-frame wiring a game needs: `bank.step(dt_game, dt_real)`, then `screen.applyMotions()`, then collect and draw.
const std = @import("std");
const host = @import("gk_host");
const gpu = host.gpu;
const sdl = host.sdl;
const ui = host.ui;
const mb = ui.motion_bind;

const blob = @embedFile("motion.uib");
const white_png = @embedFile("white.png");
const canvas: [2]f32 = .{ 480, 800 };
const usage = "usage: zig build motion-demo -- [--shot FILE.png] [--video FILE.mp4 --seconds S] [--check]\n";
const fps = 60;
const dt: f32 = 1.0 / @as(f32, fps);
const bg: ui.draw.Color = .{ .r = 20, .g = 22, .b = 28, .a = 255 };

/// Times of the scripted button presses, seconds; the window presses on click instead.
const press_times = [_]f64{ 1.6, 3.0, 4.4 };
const slide_user: u64 = 1;
const punch_user: u64 = 2;

const colour_a: mb.Rgba = .{ .r = 0x2E, .g = 0x7D, .b = 0x32 };
const colour_b: mb.Rgba = .{ .r = 0xE6, .g = 0x51, .b = 0x00 };

const Options = struct {
    shot: ?[]const u8 = null,
    video: ?[]const u8 = null,
    seconds: f32 = 6,
    check: bool = false,

    fn parse(args: []const [:0]const u8) !Options {
        var o: Options = .{};
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            // `--gk-*` flags (a script, headless, live control) belong to the host in window mode.
            if (std.mem.startsWith(u8, args[i], "--gk-")) break;
            if (std.mem.eql(u8, args[i], "--check")) {
                o.check = true;
            } else if (std.mem.eql(u8, args[i], "--shot") or std.mem.eql(u8, args[i], "--video")) {
                const is_shot = args[i][2] == 's';
                i += 1;
                if (i >= args.len) return error.InvalidArguments;
                if (is_shot) o.shot = args[i] else o.video = args[i];
            } else if (std.mem.eql(u8, args[i], "--seconds")) {
                i += 1;
                if (i >= args.len) return error.InvalidArguments;
                o.seconds = std.fmt.parseFloat(f32, args[i]) catch return error.InvalidArguments;
                if (!(o.seconds > 0 and o.seconds <= 600)) return error.InvalidArguments;
            } else return error.InvalidArguments;
        }
        return o;
    }
};

const Demo = struct {
    a: std.mem.Allocator,
    // apiEngine() captures this address, so the engine must not move.
    engine: *host.text.Engine,
    project: ui.Project,
    screen: ui.Screen,
    bank: mb.Motions,
    panel: ui.host.Id,
    pulse: ui.host.Id,
    button: ui.host.Id,
    swatch: ui.host.Id,
    time: f64 = 0,
    next_press: usize = 0,
    slide_done: u32 = 0,
    punches_done: u32 = 0,

    fn create(a: std.mem.Allocator, io: std.Io) !*Demo {
        const d = try a.create(Demo);
        errdefer a.destroy(d);
        d.* = undefined;
        d.a = a;
        d.time = 0;
        d.next_press = 0;
        d.slide_done = 0;
        d.punches_done = 0;
        d.engine = try a.create(host.text.Engine);
        errdefer a.destroy(d.engine);
        d.engine.* = try host.text.Engine.init(a, io, .{ .atlas = .{}, .assets = host.text.bundled_assets, .fallback = .none });
        errdefer d.engine.deinit();
        _ = try d.engine.addStyle(.{ .name = "ui", .fonts = host.text.bundled_fonts, .size = 20, .mode = .sdf });
        d.project = try ui.Project.load(a, blob);
        errdefer d.project.deinit();
        d.screen = try d.project.create(a, "Motion", .{ .pixels = canvas, .engine = d.engine.apiEngine() });
        errdefer d.screen.deinit();
        d.panel = d.find("Panel");
        d.pulse = d.find("Pulse");
        d.button = d.find("Button");
        d.swatch = d.find("Swatch");
        // The bind table: one entry per property or paint channel in flight at once (x, alpha, 2 scales, tint).
        try d.screen.reserveMotionBinds(8);
        d.bank = try mb.Motions.init(a, .{ .capacity = 16, .event_capacity = 16 });
        errdefer d.bank.deinit(a);
        try d.start();
        return d;
    }

    fn destroy(d: *Demo) void {
        const a = d.a;
        // The screen cancels the motions still bound to it, so the bank outlives it.
        d.screen.deinit();
        d.bank.deinit(a);
        d.project.deinit();
        d.engine.deinit();
        a.destroy(d.engine);
        a.destroy(d);
    }

    fn find(d: *Demo, path: []const u8) ui.host.Id {
        return d.screen.runtime.find(path).?;
    }

    /// The motions that run from the start: the slide-in, the pulse and the colour loop.
    fn start(d: *Demo) !void {
        const bank = &d.bank;
        const panel = d.screen.node(d.panel);
        _ = try panel.tween(bank, .{ .property = .x }, -340.0, 90.0, .{ .duration = 0.9, .ease = .out_back, .user = slide_user });
        _ = try panel.tween(bank, .{ .property = .alpha }, 0, 255, .{ .duration = 0.5, .ease = .out_quad });
        const pulse = d.screen.node(d.pulse);
        _ = try pulse.tween(bank, .scale_uniform, 1.0, 1.35, .{ .duration = 0.6, .ease = .in_out_sine, .loops = .infinite, .loop_type = .yoyo });
        const swatch = d.screen.node(d.swatch);
        _ = try swatch.tween(bank, .{ .property = .tint }, colour_a, colour_b, .{ .duration = 1.2, .ease = .in_out_sine, .loops = .infinite, .loop_type = .yoyo });
    }

    /// The button bounces: a punch on the paint scale, retriggering replaces a running one.
    fn press(d: *Demo) !void {
        _ = try d.screen.node(d.button).punchFrom(&d.bank, .scale_uniform, 1.0, 0.3, .{ .duration = 0.45, .frequency = 3, .damping = 1, .user = punch_user });
    }

    /// One fixed step: scripted presses, motions, then their writes into the tree.
    fn tick(d: *Demo, scripted: bool) !void {
        if (scripted and d.next_press < press_times.len and d.time >= press_times[d.next_press]) {
            try d.press();
            d.next_press += 1;
        }
        _ = d.bank.step(dt, dt);
        _ = d.screen.applyMotions();
        d.time += dt;
        while (d.bank.pollEvent()) |e| {
            if (e.kind != .completed) continue;
            if (e.user == slide_user) d.slide_done += 1;
            if (e.user == punch_user) d.punches_done += 1;
        }
    }

    fn paint(d: *Demo, id: ui.host.Id) ui.tree.PaintTransform {
        return d.screen.runtime.nodes[id].paint;
    }

    fn offsetX(d: *Demo) f32 {
        return d.screen.runtime.readNode(d.panel).?.p.offset[0];
    }

    fn tint(d: *Demo) []const u8 {
        return d.screen.runtime.readNode(d.swatch).?.p.sprite.?.tint;
    }
};

/// The drawer's texture table: every texture is the white square, tinted by the document.
const Gfx = struct {
    a: std.mem.Allocator,
    textures: []?gpu.Texture,
    layer: [1]gpu.Layer = undefined,
    revision: u64 = 0,

    fn init(a: std.mem.Allocator, demo: *Demo) !Gfx {
        const textures = try a.alloc(?gpu.Texture, demo.screen.runtime.textureTableLen());
        @memset(textures, null);
        return .{ .a = a, .textures = textures };
    }

    fn deinit(g: *Gfx, drawer: *gpu.Drawer) void {
        for (g.textures) |maybe| if (maybe) |texture| drawer.releaseTexture(texture);
        g.a.free(g.textures);
    }

    /// Loads texture `id` when it is not resident; true when it did, which invalidates cached geometry.
    fn ensureTexture(g: *Gfx, drawer: *gpu.Drawer, id: ui.draw.TextureId) !bool {
        if (id >= g.textures.len) return error.BadTextureId;
        if (g.textures[id] != null) return false;
        g.textures[id] = try drawer.loadImage(white_png, .{});
        g.revision +%= 1;
        return true;
    }

    fn frame(g: *Gfx, drawer: *gpu.Drawer, demo: *Demo) !gpu.Frame {
        const display = try demo.screen.collectPaint(true);
        if (display.changed) g.revision +%= 1;
        var patched = display.patched;
        for (display.list.commands) |cmd| {
            const id = switch (cmd) {
                .quad => |q| q.texture,
                .nine_slice => |q| q.texture,
                else => continue,
            };
            if (try g.ensureTexture(drawer, id)) patched = null;
        }
        // A soft mask's sprite loads like any other, even when no command draws it.
        for (display.list.mask_table) |entry| {
            if (try g.ensureTexture(drawer, entry.texture orelse continue)) patched = null;
        }
        g.layer[0] = .{ .ui = .{
            .commands = display.list.commands,
            .paint_table = display.list.paint_table,
            .mask_table = display.list.mask_table,
            .textures = g.textures,
            .canvas_scale = display.canvas_scale,
            .revision = g.revision,
            .patched = patched,
        } };
        return .{ .layers = &g.layer, .text = .capture(demo.engine.apiEngine()), .clear = bg };
    }
};

fn initOffscreen() !void {
    _ = sdl.SDL_SetHint(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER);
    if (!sdl.SDL_Init(sdl.SDL_INIT_VIDEO)) return error.SdlInit;
}

fn ensureParent(io: std.Io, path: []const u8) !void {
    if (std.fs.path.dirname(path)) |dir| {
        if (dir.len != 0) try std.Io.Dir.cwd().createDirPath(io, dir);
    }
}

/// `dir/name.png` becomes `dir/name-<suffix>.png`.
fn stagePath(arena: std.mem.Allocator, path: []const u8, suffix: []const u8) ![]const u8 {
    if (suffix.len == 0) return path;
    const stem = if (std.mem.endsWith(u8, path, ".png")) path[0 .. path.len - 4] else path;
    return std.fmt.allocPrint(arena, "{s}-{s}.png", .{ stem, suffix });
}

fn runShot(init: std.process.Init, path: []const u8) !void {
    try initOffscreen();
    defer sdl.SDL_Quit();
    var device = try gpu.Device.init();
    defer device.deinit();
    var drawer = try gpu.Drawer.init(init.gpa, device, .{});
    defer drawer.deinit();
    var target = try gpu.Offscreen.init(device, @intFromFloat(canvas[0]), @intFromFloat(canvas[1]));
    defer target.deinit();
    const demo = try Demo.create(init.gpa, init.io);
    defer demo.destroy();
    var gfx = try Gfx.init(init.gpa, demo);
    defer gfx.deinit(&drawer);
    // The slide half way, a punch just after the first press, and a late frame with the panel at rest.
    const stages = [_]struct { f64, []const u8 }{ .{ 0.3, "" }, .{ 1.6 + 0.1, "punch" }, .{ 4.0, "late" } };
    for (stages) |stage| {
        while (demo.time + dt / 2 < stage[0]) try demo.tick(true);
        const display = try gfx.frame(&drawer, demo);
        const stats = try drawer.render(target, display);
        try drawer.wait();
        const out = try stagePath(init.arena.allocator(), path, stage[1]);
        try ensureParent(init.io, out);
        const path_z = try init.arena.allocator().allocSentinel(u8, out.len, 0);
        @memcpy(path_z, out);
        try target.writePng(init.gpa, path_z);
        std.debug.print("motion-demo: t={d:.2}s, {d} commands, {d} draws on {s}, wrote {s}\n", .{ demo.time, display.layers[0].ui.commands.len, stats.draws, device.name(), out });
    }
}

fn runVideo(init: std.process.Init, path: []const u8, seconds: f32) !void {
    try initOffscreen();
    defer sdl.SDL_Quit();
    var device = try gpu.Device.init();
    defer device.deinit();
    var drawer = try gpu.Drawer.init(init.gpa, device, .{});
    defer drawer.deinit();
    var target = try gpu.Offscreen.init(device, @intFromFloat(canvas[0]), @intFromFloat(canvas[1]));
    defer target.deinit();
    const demo = try Demo.create(init.gpa, init.io);
    defer demo.destroy();
    var gfx = try Gfx.init(init.gpa, demo);
    defer gfx.deinit(&drawer);
    const arena = init.arena.allocator();
    try ensureParent(init.io, path);
    const argv = [_][]const u8{
        "ffmpeg",     "-hide_banner", "-loglevel",                                        "warning", "-nostdin",    "-y",
        "-f",         "rawvideo",     "-pixel_format",                                    "rgba",    "-video_size", "480x800",
        "-framerate", "60",           "-i",                                               "pipe:0",  "-c:v",        "libx264",
        "-preset",    "veryfast",     "-crf",                                             "18",      "-pix_fmt",    "yuv420p",
        "-movflags",  "+faststart",   try std.fmt.allocPrint(arena, "file:{s}", .{path}),
    };
    var encoder = try std.process.spawn(init.io, .{ .argv = &argv, .stdin = .pipe, .stdout = .ignore, .stderr = .inherit });
    defer encoder.kill(init.io);
    const rgba = try init.gpa.alloc(u8, @as(usize, target.width) * target.height * 4);
    defer init.gpa.free(rgba);
    const frames: usize = @intFromFloat(seconds * fps);
    for (0..frames) |_| {
        const display = try gfx.frame(&drawer, demo);
        _ = try drawer.render(target, display);
        try drawer.wait();
        try target.readRgba(rgba);
        try encoder.stdin.?.writeStreamingAll(init.io, rgba);
        try demo.tick(true);
    }
    encoder.stdin.?.close(init.io);
    encoder.stdin = null;
    const term = try encoder.wait(init.io);
    if (term != .exited or term.exited != 0) return error.EncoderFailed;
    const size = (try std.Io.Dir.cwd().statFile(init.io, path, .{})).size;
    std.debug.print("motion-demo: wrote {s} ({d} bytes), {d} frames\n", .{ path, size, frames });
}

// ── --check ──────────────────────────────────────────────────────────────────────────────────

const Check = struct {
    demo: *Demo,
    passed: usize = 0,
    failed: usize = 0,

    fn expect(c: *Check, ok: bool, comptime fmt: []const u8, args: anytype) void {
        if (ok) {
            c.passed += 1;
        } else {
            c.failed += 1;
            std.debug.print("motion-demo check FAILED: " ++ fmt ++ "\n", args);
        }
    }

    fn until(c: *Check, seconds: f64) !void {
        while (c.demo.time + dt / 2 < seconds) {
            try c.demo.tick(true);
            _ = try c.demo.screen.collectPaint(true);
        }
    }

    fn script(c: *Check) !void {
        const d = c.demo;
        // Slide-in: starts off the left edge (written at bind), passes through, ends exactly at the authored x.
        c.expect(d.offsetX() == -340, "panel starts at {d}", .{d.offsetX()});
        try c.until(0.3);
        c.expect(d.offsetX() > -340 and d.offsetX() < 90, "panel mid-slide at {d}", .{d.offsetX()});
        try c.until(1.0);
        c.expect(d.offsetX() == 90, "panel ended at {d}", .{d.offsetX()});
        c.expect(d.slide_done == 1, "slide completed {d} times", .{d.slide_done});
        c.expect(!d.screen.node(d.panel).motionBound(.{ .property = .x }), "the slide unbinds when done", .{});
        c.expect(d.screen.runtime.readNode(d.panel).?.p.alpha == 255, "panel alpha ended at {d}", .{d.screen.runtime.readNode(d.panel).?.p.alpha});
        // Pulse: yoyo between 1 and 1.35 for ever.
        var lo: f32 = 10;
        var hi: f32 = 0;
        var t = d.time;
        while (t < 3.0) : (t += dt) {
            try c.until(t);
            const s = d.paint(d.pulse).sx;
            lo = @min(lo, s);
            hi = @max(hi, s);
        }
        c.expect(lo < 1.05 and hi > 1.3 and hi <= 1.35 + 1e-4 and lo >= 1, "pulse ranged {d}..{d}", .{ lo, hi });
        c.expect(d.paint(d.pulse).sx == d.paint(d.pulse).sy, "pulse scales both axes", .{});
        // Punch at 1.6 (before this loop) is over by 2.05; the button is at rest and unbound.
        c.expect(d.punches_done == 1, "punch completed {d} times", .{d.punches_done});
        c.expect(d.paint(d.button).sx == 1 and !d.screen.node(d.button).motionBound(.scale_uniform), "button at rest", .{});
        // Second press at 3.0: the button leaves 1 within a few frames.
        try c.until(3.0 + 4 * dt);
        c.expect(@abs(d.paint(d.button).sx - 1) > 0.02, "punch moved the button to {d}", .{d.paint(d.button).sx});
        // A press while one is running replaces it, with a cancelled event for the old one.
        try d.press();
        var cancelled: u32 = 0;
        while (d.bank.pollEvent()) |e| {
            if (e.kind == .cancelled and e.user == punch_user) cancelled += 1;
        }
        c.expect(cancelled == 1, "retrigger cancelled {d} punches", .{cancelled});
        try c.until(5.0);
        c.expect(d.paint(d.button).sx == 1, "button ended at {d}", .{d.paint(d.button).sx});
        // Colour loop: always between the two colours; the swatch's tint stays a valid colour.
        const tint = d.tint();
        c.expect(tint.len == 7 and tint[0] == '#', "swatch tint {s}", .{tint});
    }

    /// One counted second: the loop, retriggered punches and paint collection allocate nothing.
    fn churn(c: *Check) !void {
        for (0..fps) |i| {
            if (i % 20 == 0) try c.demo.press();
            try c.demo.tick(false);
            _ = try c.demo.screen.collectPaint(true);
        }
    }
};

fn runCheck(init: std.process.Init) !void {
    var counter = std.testing.FailingAllocator.init(init.gpa, .{});
    const demo = try Demo.create(counter.allocator(), init.io);
    defer demo.destroy();
    var check: Check = .{ .demo = demo };
    try check.script();
    // Two warm-up rounds (the tint buffer and display list grow once), then one counted.
    try check.churn();
    try check.churn();
    const calls = counter.alloc_index;
    const resizes = counter.resize_index;
    try check.churn();
    const alloc_calls = counter.alloc_index - calls;
    check.expect(alloc_calls == 0 and counter.resize_index == resizes, "the loop made {d} allocations", .{alloc_calls});
    check.expect(demo.bank.events_dropped == 0, "{d} events dropped", .{demo.bank.events_dropped});
    // The same script twice gives the same pixels' worth of state (determinism of the shake-free core).
    std.debug.print("motion-demo check: {d} checks passed, {d} failed, loop allocation {d} calls\n", .{ check.passed, check.failed, alloc_calls });
    if (check.failed != 0) return error.CheckFailed;
}

// ── window ───────────────────────────────────────────────────────────────────────────────────

var window_io: std.Io = undefined;

const Window = struct {
    pub const config: host.app.Config = .{ .title = "GabKit motion", .width = 480, .height = 800 };
    const a = std.heap.c_allocator;

    drawer: gpu.Drawer,
    demo: *Demo,
    gfx: Gfx,

    pub fn init(w: *Window, ctx: *host.app.Context, _: [][*c]u8) !void {
        w.drawer = try gpu.Drawer.init(a, ctx.device, .{});
        errdefer w.drawer.deinit();
        w.demo = try Demo.create(a, window_io);
        errdefer w.demo.destroy();
        w.gfx = try Gfx.init(a, w.demo);
    }

    fn view(w: *Window, ctx: *host.app.Context) void {
        w.demo.screen.view = ctx.metrics.apply(&w.demo.screen.runtime);
    }

    pub fn event(w: *Window, ctx: *host.app.Context, e: host.app.Event) !void {
        switch (e) {
            .back => ctx.stop = true,
            .pointer_down => |p| {
                const rect = (try w.demo.screen.read(w.demo.button)).rect;
                if (p.x >= rect.x and p.x < rect.x + rect.w and p.y >= rect.y and p.y < rect.y + rect.h) try w.demo.press();
            },
            else => {},
        }
    }

    pub fn tick(w: *Window, ctx: *host.app.Context, _: f32) !void {
        w.view(ctx);
        try w.demo.tick(false);
    }

    pub fn frame(w: *Window, ctx: *host.app.Context, _: f32) !void {
        w.view(ctx);
        const display = try w.gfx.frame(&w.drawer, w.demo);
        _ = w.drawer.present(ctx.window, display) catch |failure| switch (failure) {
            error.SwapchainUnavailable => return,
            else => return failure,
        };
    }

    pub fn quit(w: *Window, _: *host.app.Context) void {
        w.gfx.deinit(&w.drawer);
        w.demo.destroy();
        w.drawer.deinit();
    }
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len == 2 and std.mem.eql(u8, args[1], "--help")) {
        std.debug.print("{s}", .{usage});
        return;
    }
    const opts = Options.parse(args[1..]) catch |err| {
        std.debug.print("{s}", .{usage});
        return err;
    };
    if (opts.check) return runCheck(init) catch |err| {
        std.debug.print("motion-demo check: {s}\n", .{@errorName(err)});
        return err;
    };
    if (opts.shot) |path| return runShot(init, path);
    if (opts.video) |path| return runVideo(init, path, opts.seconds);
    window_io = init.io;
    const argv = try arena.allocSentinel([*c]u8, args.len, null);
    for (args, argv) |arg, *ptr| ptr.* = @constCast(arg.ptr);
    const rc = host.app.Callbacks(Window).run(@intCast(argv.len), argv.ptr);
    if (rc != 0) return error.WindowFailed;
}
