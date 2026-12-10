//! Motion demo (U10): `gk_motion` motions bound to UI nodes (`tools/motion/Motion.ui.zon`). A panel slides in, a square
//! pulses (yoyo, infinite), a button punches when pressed, a swatch loops its colour, and five coins fly from a button
//! to a counter (`RewardFlight`, scripted at 2.0 s; a second claim at 5.2 s runs with reduced motion). In a window, the
//! Claim reward button starts a flight on click.
//!
//!   zig build motion-demo                              a window: click Punch to punch it, Claim reward to fly the coins
//!   zig build motion-demo -- --shot FILE.png           three frames offscreen: FILE.png (slide), FILE-punch.png, FILE-late.png
//!   zig build motion-demo -- --video FILE.mp4 --seconds S   a fixed 60 fps timeline rendered offscreen and piped to ffmpeg
//!   zig build motion-demo -- --check                   headless run with asserts and a zero-allocation check
//!   zig build motion-demo-dev -- --devtools-shot DIR    the dev tools' Motions window over the demo: DIR/motions.png
//!
//! In the Debug build (`motion-demo-dev`), the window lists the bank in the dev tools (F1, View > Motions) and answers
//! `gk-ctl get motions`.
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
const usage = "usage: zig build motion-demo -- [--shot FILE.png] [--video FILE.mp4 --seconds S] [--check] [--devtools-shot DIR]\n";
const fps = 60;
const dt: f32 = 1.0 / @as(f32, fps);
const bg: ui.draw.Color = .{ .r = 20, .g = 22, .b = 28, .a = 255 };

/// Times of the scripted button presses, seconds; the window presses on click instead.
const press_times = [_]f64{ 1.6, 3.0, 4.4 };
/// Scripted reward claims: the second one runs with reduced motion.
const claim_times = [_]f64{ 2.0, 5.2 };
const coin_count = 5;
const claim_amount: i64 = 1250;
const slide_user: u64 = 1;
const punch_user: u64 = 2;

const colour_a: mb.Rgba = .{ .r = 0x2E, .g = 0x7D, .b = 0x32 };
const colour_b: mb.Rgba = .{ .r = 0xE6, .g = 0x51, .b = 0x00 };

const Options = struct {
    shot: ?[]const u8 = null,
    video: ?[]const u8 = null,
    seconds: f32 = 6,
    check: bool = false,
    devtools_shot: ?[]const u8 = null,

    fn parse(args: []const [:0]const u8) !Options {
        var o: Options = .{};
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            // `--gk-*` flags (a script, headless, live control) belong to the host in window mode.
            if (std.mem.startsWith(u8, args[i], "--gk-")) break;
            if (std.mem.eql(u8, args[i], "--check")) {
                o.check = true;
            } else if (std.mem.eql(u8, args[i], "--devtools-shot")) {
                i += 1;
                if (i >= args.len) return error.InvalidArguments;
                o.devtools_shot = args[i];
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
    coins: [coin_count]ui.host.Id,
    coin_rest: [coin_count][2]f32 = @splat(.{ 0, 0 }),
    claim_button: ui.host.Id,
    bank_node: ui.host.Id,
    bank_count: ui.host.Id,
    flight: mb.motion_module.RewardFlight = .{ .count = coin_count, .to = .{ 0, 0 } },
    claim_at: ?f64 = null,
    /// What the counter held before the running claim, and what it holds when it ends.
    held_before: i64 = 0,
    held: i64 = 0,
    shown: i64 = 0,
    next_claim: usize = 0,
    peak_visible: u32 = 0,
    peak_ring: f32 = 1,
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
        d.next_claim = 0;
        d.claim_at = null;
        d.held_before = 0;
        d.held = 0;
        d.shown = 0;
        d.peak_visible = 0;
        d.peak_ring = 1;
        d.coin_rest = @splat(.{ 0, 0 });
        d.flight = .{ .count = coin_count, .to = .{ 0, 0 } };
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
        d.bank_node = d.find("Bank");
        d.claim_button = d.find("Claim");
        d.bank_count = d.find("Bank/BankCount");
        inline for (&d.coins, 1..) |*coin, n| coin.* = d.find(std.fmt.comptimePrint("Coin{d}", .{n}));
        try d.screen.node(d.bank_count).reserveText(32, null);
        // The bind table: one entry per property or paint channel in flight at once (x, alpha, 2 scales, tint).
        try d.screen.reserveMotionBinds(8);
        // A hidden node has no rect: read where each coin rests now, then hide them until the first claim.
        for (d.coins, &d.coin_rest) |coin, *rest| rest.* = try d.center(coin);
        try d.placeCoins(-1);
        d.bank = try mb.Motions.init(a, .{ .capacity = 16, .general_capacity = 16, .event_capacity = 16 });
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
        _ = try panel.tween(bank, .{ .property = .x }, -340.0, 90.0, .{ .duration = 0.9, .ease = .out_back, .user = slide_user, .debug_name = "panel slide" });
        _ = try panel.tween(bank, .{ .property = .alpha }, 0, 255, .{ .duration = 0.5, .ease = .out_quad, .debug_name = "panel fade" });
        const pulse = d.screen.node(d.pulse);
        _ = try pulse.tween(bank, .scale_uniform, 1.0, 1.35, .{ .duration = 0.6, .ease = .in_out_sine, .loops = .infinite, .loop_type = .yoyo, .debug_name = "pulse" });
        const swatch = d.screen.node(d.swatch);
        _ = try swatch.tween(bank, .{ .property = .tint }, colour_a, colour_b, .{ .duration = 1.2, .ease = .in_out_sine, .loops = .infinite, .loop_type = .yoyo, .debug_name = "swatch colour" });
    }

    /// The button bounces: a punch on the paint scale, retriggering replaces a running one.
    fn press(d: *Demo) !void {
        _ = try d.screen.node(d.button).punchFrom(&d.bank, .scale_uniform, 1.0, 0.3, .{ .duration = 0.45, .frequency = 3, .damping = 1, .user = punch_user, .debug_name = "button punch" });
    }

    fn center(d: *Demo, id: ui.host.Id) ![2]f32 {
        const r = (try d.screen.read(id)).rect;
        return .{ r.x + r.w / 2, r.y + r.h / 2 };
    }

    /// Starts a flight of the coins to the bank. The rest places were read once at the start, while the coins were shown.
    fn claim(d: *Demo, reduced: bool) !void {
        d.held_before = d.held;
        d.held += claim_amount;
        d.flight = .{ .count = coin_count, .to = try d.center(d.bank_node), .config = .{ .reduced_motion = reduced, .reduced = .skip } };
        d.claim_at = d.time;
    }

    /// Puts the coins, the counter and the bank's ring where the flight says they are `age` seconds in.
    fn placeCoins(d: *Demo, age: f32) !void {
        var visible: u32 = 0;
        for (d.coins, d.coin_rest, 0..) |coin, rest, i| {
            const icon = d.flight.icon(i, age, rest);
            try d.screen.node(coin).placeFlightIcon(icon, rest);
            visible += @intFromBool(icon.visible);
        }
        d.peak_visible = @max(d.peak_visible, visible);
        const ring = d.flight.ring(age);
        if (@abs(ring - 1) > @abs(d.peak_ring - 1)) d.peak_ring = ring;
        try d.screen.node(d.bank_node).setPaintChannels(.{ .scale = true }, .{ .sx = ring, .sy = ring });
        const value = if (d.claim_at != null) d.flight.counter(age, d.held_before, d.held) else d.held;
        if (value != d.shown) {
            d.shown = value;
            var buf: [24]u8 = undefined;
            try d.screen.node(d.bank_count).set(.text, .{ .literal = std.fmt.bufPrint(&buf, "{d}", .{value}) catch unreachable });
        }
    }

    /// One fixed step: scripted presses, motions, then their writes into the tree.
    fn tick(d: *Demo, scripted: bool) !void {
        if (scripted and d.next_claim < claim_times.len and d.time >= claim_times[d.next_claim]) {
            try d.claim(d.next_claim == 1);
            d.next_claim += 1;
        }
        if (d.claim_at) |at| try d.placeCoins(@floatCast(d.time - at));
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
    /// The demo's UI, then the dev tools' overlay when they are shown.
    layer: [2]gpu.Layer = undefined,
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

    fn frame(g: *Gfx, drawer: *gpu.Drawer, demo: *Demo, top: ?gpu.Layer) !gpu.Frame {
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
        var n: usize = 1;
        if (top) |layer| {
            g.layer[1] = layer;
            n = 2;
        }
        return .{ .layers = g.layer[0..n], .text = .capture(demo.engine.apiEngine()), .clear = bg };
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
    // Then the coins: hopping, in flight, the last ones arriving while the counter rings, and settled.
    const stages = [_]struct { f64, []const u8 }{
        .{ 0.3, "" },
        .{ 1.6 + 0.1, "punch" },
        .{ 2.0 + 0.30, "coins-hop" },
        .{ 2.0 + 0.50, "coins-fly" },
        .{ 2.0 + 0.66, "coins-fly2" },
        .{ 2.0 + 0.80, "coins-ring" },
        .{ 2.0 + 0.95, "coins-ring2" },
        .{ 4.0, "late" },
    };
    for (stages) |stage| {
        while (demo.time + dt / 2 < stage[0]) try demo.tick(true);
        const display = try gfx.frame(&drawer, demo, null);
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
        const display = try gfx.frame(&drawer, demo, null);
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
        try c.rewards();
    }

    /// The scripted claims: the first flew at 2.0 s (already over), the second runs with reduced motion at 5.2 s.
    fn rewards(c: *Check) !void {
        const d = c.demo;
        c.expect(d.peak_visible >= 3, "up to {d} coins were in the air", .{d.peak_visible});
        c.expect(d.peak_ring > 1.05, "the bank rang to {d}", .{d.peak_ring});
        c.expect(d.shown == claim_amount, "the counter shows {d} after the first claim", .{d.shown});
        for (d.coins, d.coin_rest) |coin, rest| {
            c.expect(!d.screen.runtime.nodes[coin].p.visible, "a coin is hidden after it landed", .{});
            c.expect(rest[0] > 0, "coin rest {d}", .{rest[0]});
        }
        c.expect(d.paint(d.bank_node).sx == 1, "the bank rests at {d}", .{d.paint(d.bank_node).sx});
        // Reduced motion: no coin in the air at any frame, the counter is on the final value at once.
        const before = d.peak_visible;
        d.peak_visible = 0;
        try c.until(claim_times[1] + 2 * dt);
        c.expect(d.shown == 2 * claim_amount, "the counter jumped to {d}", .{d.shown});
        c.expect(d.peak_visible == 0, "{d} coins showed under reduced motion", .{d.peak_visible});
        c.expect(d.paint(d.bank_node).sx == 1, "the bank did not ring under reduced motion", .{});
        d.peak_visible = before;
    }

    /// One counted second: the loop, retriggered punches and paint collection allocate nothing.
    fn churn(c: *Check) !void {
        for (0..fps) |i| {
            if (i % 20 == 0) try c.demo.press();
            if (i % 30 == 0) try c.demo.claim(false);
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
    dev: host.devtools.Dev,

    pub fn init(w: *Window, ctx: *host.app.Context, _: [][*c]u8) !void {
        w.drawer = try gpu.Drawer.init(a, ctx.device, .{});
        errdefer w.drawer.deinit();
        w.demo = try Demo.create(a, window_io);
        errdefer w.demo.destroy();
        w.gfx = try Gfx.init(a, w.demo);
        errdefer w.gfx.deinit(&w.drawer);
        w.dev = .{};
        if (host.devtools.enabled) {
            try w.dev.init(ctx.gpa, .{});
            errdefer if (ctx.dev == null) w.dev.deinit();
            // The Motions window and `gk-ctl get motions`; the screen names the nodes the motions drive.
            try w.dev.addMotions("demo", &w.demo.bank);
            try ctx.agent.addScreen("motion", &w.demo.screen);
            try w.dev.command("demo.window", windowAction, w, .{ .doc = "Open or close a dev tools window.", .args = &.{ "name", "action" }, .example = "gk-ctl call demo.window motions open" });
            try w.dev.attach(ctx);
        }
    }

    /// `name` is a dev tools window (`motions`, `tunables`, `console` ...); `action` is open or close.
    fn windowAction(w: *Window, name: []const u8, action: []const u8) !void {
        const panel = w.dev.panel orelse return error.MissingPanel;
        const i = panel.set.index(name) orelse return error.UnknownWindow;
        if (std.mem.eql(u8, action, "open")) panel.set.show(i) else if (std.mem.eql(u8, action, "close")) panel.set.hide(i) else return error.UnknownAction;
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
                const claim = (try w.demo.screen.read(w.demo.claim_button)).rect;
                if (p.x >= claim.x and p.x < claim.x + claim.w and p.y >= claim.y and p.y < claim.y + claim.h) try w.demo.claim(false);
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
        const display = try w.gfx.frame(&w.drawer, w.demo, w.dev.frame(ctx));
        _ = w.drawer.present(ctx.window, display) catch |failure| switch (failure) {
            error.SwapchainUnavailable => return,
            else => return failure,
        };
        host.agent.captureFrame(ctx, &w.drawer, display);
    }

    pub fn quit(w: *Window, _: *host.app.Context) void {
        w.gfx.deinit(&w.drawer);
        w.demo.destroy();
        w.drawer.deinit();
    }
};

/// Runs the window headless with a script that opens the dev tools and their Motions window while the demo's motions
/// run, and shoots it to `dir/motions.png`.
fn devtoolsShot(init: std.process.Init, dir_path: []const u8) !void {
    if (!host.devtools.enabled) return error.DevtoolsDisabled;
    const a = init.arena.allocator();
    const dir = std.Io.Dir.cwd();
    try dir.createDirPath(init.io, dir_path);
    // A layout saved by an earlier run would move the window.
    const layout = try std.fs.path.join(a, &.{ dir_path, "devtools-windows.json" });
    dir.deleteFile(init.io, layout) catch {};
    const overrides = try std.fs.path.join(a, &.{ dir_path, "overrides.json" });
    try dir.writeFile(init.io, .{ .sub_path = overrides, .data = "{}\n" });
    const script = try std.fs.path.join(a, &.{ dir_path, "motions-shot.zon" });
    try dir.writeFile(init.io, .{ .sub_path = script, .data = devtools_script });
    const args = [_][:0]const u8{ "motion-demo", "--tune-file", try a.dupeSentinel(u8, overrides, 0), "--gk-script", try a.dupeSentinel(u8, script, 0), "--gk-headless", "--gk-out", try a.dupeSentinel(u8, dir_path, 0) };
    var pointers: [args.len:null][*c]u8 = undefined;
    pointers[args.len] = null;
    for (args, pointers[0..]) |arg, *ptr| ptr.* = @constCast(arg.ptr);
    window_io = init.io;
    if (host.app.Callbacks(Window).run(args.len, &pointers) != 0) return error.DevtoolsShotFailed;
    std.debug.print("motion-demo: dev tools shot written to {s}/motions.png\n", .{dir_path});
}

/// F1 opens the dev tools and the Motions window comes in front; the shot is at about 0.4 s, while the panel still
/// slides and fades in and the pulse and colour loop.
const devtools_script =
    \\.{
    \\    .max_frames = 400,
    \\    .steps = .{
    \\        .{ .key_raw = .{ .code = 1073741882 } },
    \\        .{ .wait_frames = 4 },
    \\        .{ .call = .{ .name = "demo.window", .args = "tunables close" } },
    \\        .{ .call = .{ .name = "demo.window", .args = "console close" } },
    \\        .{ .call = .{ .name = "demo.window", .args = "motions open" } },
    \\        .{ .wait_frames = 20 },
    \\        .{ .shot = "motions.png" },
    \\    },
    \\}
;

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
    if (opts.devtools_shot) |dir| return devtoolsShot(init, dir);
    if (opts.video) |path| return runVideo(init, path, opts.seconds);
    window_io = init.io;
    const argv = try arena.allocSentinel([*c]u8, args.len, null);
    for (args, argv) |arg, *ptr| ptr.* = @constCast(arg.ptr);
    const rc = host.app.Callbacks(Window).run(@intCast(argv.len), argv.ptr);
    if (rc != 0) return error.WindowFailed;
}
