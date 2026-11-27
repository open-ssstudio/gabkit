//! Button demo (U9): button behaviours and feel on `gk_ui_controls` (`tools/button/Button.ui.zon`). A tap button with a
//! press feel (a mouse also hovers it), a hold-to-confirm button whose fill follows `hold_progress`, a repeat -/+ counter
//! that speeds up, and a small icon with a padded hit area.
//!
//!   zig build button-demo                              a window: mouse or touch; Tab, Enter and Space work too
//!   zig build button-demo -- --shot FILE.png           a frame offscreen, in the middle of the scripted hold
//!   zig build button-demo -- --video FILE.mp4 --seconds S   the scripted timeline at a fixed 60 fps, piped to ffmpeg
//!   zig build button-demo -- --check                   headless run of the timeline with asserts and a zero-allocation check
//!
//! Per frame a game does: `controls.step(dt_real)`, `bank.step(dt_game, dt_real)`, `screen.applyMotions()`, then drains
//! `controls.poll()` (and the bank's events, which carry `Controls.feel_user` for the feel motions).
const std = @import("std");
const host = @import("gk_host");
const kit = @import("gk_ui_controls");
const gpu = host.gpu;
const sdl = host.sdl;
const ui = host.ui;
const mb = ui.motion_bind;
const Feel = kit.controls.Feel;
const Behavior = kit.controls.Behavior;

const blob = @embedFile("button.uib");
const white_png = @embedFile("white.png");
const canvas: [2]f32 = .{ 480, 800 };
const usage = "usage: zig build button-demo -- [--shot FILE.png] [--video FILE.mp4 --seconds S] [--check]\n";
const fps = 60;
const dt: f32 = 1.0 / @as(f32, fps);
const bg: ui.draw.Color = .{ .r = 20, .g = 22, .b = 28, .a = 255 };
/// The scripted timeline's length, seconds.
const script_end: f64 = 10.8;
const hold_width: f32 = 260;

// ── behaviours and feels: data ───────────────────────────────────────────────────────────────

const hold_behavior: Behavior = .{ .hold_confirm = .{ .duration = 1.0 } };
const repeat_behavior: Behavior = .{ .repeat = .{ .delay = 0.4, .interval = 0.25, .accel = 0.8, .min = 0.04 } };

/// Cue ids are the host's: here they index `cue_names`.
const tap_feel: Feel = .{
    .hover = .{ .pose = .{ .scale = 1.04 }, .timing = .{ .duration = 0.1, .ease = .out_quad } },
    .press = .{ .pose = .{ .scale = 0.92 }, .timing = .{ .duration = 0.06, .ease = .out_quad } },
    .release = .{ .duration = 0.25, .ease = .out_back },
    .cues = .{ .hover = .{ .sound = 1 }, .press = .{ .sound = 2, .haptic = 1 }, .click = .{ .sound = 3 } },
};
const hold_feel: Feel = .{
    .press = .{ .pose = .{ .scale = 0.96 }, .timing = .{ .duration = 0.12, .ease = .out_quad } },
    .release = .{ .duration = 0.3, .ease = .out_back },
    .cues = .{ .press = .{ .sound = 2 }, .held = .{ .sound = 4, .haptic = 3 }, .canceled = .{ .sound = 5 } },
};
const step_feel: Feel = .{
    .press = .{ .pose = .{ .scale = 0.9 }, .timing = .{ .duration = 0.05, .ease = .out_quad } },
    .release = .{ .duration = 0.2, .ease = .out_back },
    .cues = .{ .repeat = .{ .sound = 6 } },
};
const icon_feel: Feel = .{
    .press = .{ .pose = .{ .scale = 0.85, .tint = .{ .r = 200, .g = 200, .b = 255 } }, .timing = .{ .duration = 0.06, .ease = .out_quad } },
    .release = .{ .duration = 0.2, .ease = .out_back },
    .cues = .{ .click = .{ .sound = 3 } },
};
const cue_names = [_][]const u8{ "none", "hover", "press", "click", "held", "canceled", "repeat" };

// ── the scripted timeline ────────────────────────────────────────────────────────────────────

const Action = union(enum) {
    hover: [2]f32,
    leave,
    down: struct { pos: [2]f32, touch: bool = false },
    up: [2]f32,
};

const Step = struct { at: f64, action: Action };

const tap_c: [2]f32 = .{ 240, 118 };
const hold_c: [2]f32 = .{ 240, 258 };
const minus_c: [2]f32 = .{ 142, 412 };
const plus_c: [2]f32 = .{ 338, 412 };
const pad_in: [2]f32 = .{ 214, 566 }; // inside the icon's padding, outside the icon
const pad_out: [2]f32 = .{ 200, 566 }; // outside both

const script = [_]Step{
    .{ .at = 0.4, .action = .{ .hover = tap_c } },
    .{ .at = 1.0, .action = .{ .down = .{ .pos = tap_c } } },
    .{ .at = 1.3, .action = .{ .up = tap_c } },
    .{ .at = 1.7, .action = .{ .down = .{ .pos = tap_c } } },
    .{ .at = 1.8, .action = .{ .up = tap_c } },
    .{ .at = 2.1, .action = .leave },
    .{ .at = 2.5, .action = .{ .down = .{ .pos = hold_c } } },
    .{ .at = 3.1, .action = .{ .up = hold_c } }, // released early: cancelled
    .{ .at = 3.6, .action = .{ .down = .{ .pos = hold_c } } },
    .{ .at = 4.8, .action = .{ .up = hold_c } }, // held at 4.6
    .{ .at = 5.4, .action = .{ .down = .{ .pos = plus_c } } },
    .{ .at = 8.4, .action = .{ .up = plus_c } },
    .{ .at = 8.8, .action = .{ .down = .{ .pos = minus_c } } },
    .{ .at = 8.9, .action = .{ .up = minus_c } },
    .{ .at = 9.3, .action = .{ .down = .{ .pos = pad_in, .touch = true } } },
    .{ .at = 9.5, .action = .{ .up = pad_in } },
    .{ .at = 10.0, .action = .{ .down = .{ .pos = pad_out, .touch = true } } },
    .{ .at = 10.2, .action = .{ .up = pad_out } },
};

const Options = struct {
    shot: ?[]const u8 = null,
    video: ?[]const u8 = null,
    seconds: f32 = @floatCast(script_end),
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
    controls: kit.Controls,
    tap: ui.host.Id,
    hold: ui.host.Id,
    fill: ui.host.Id,
    minus: ui.host.Id,
    plus: ui.host.Id,
    icon: ui.host.Id,
    tap_count: ui.host.Id,
    hold_status: ui.host.Id,
    count_text: ui.host.Id,
    repeat_info: ui.host.Id,
    icon_count: ui.host.Id,
    status: ui.host.Id,
    cue_text: ui.host.Id,

    time: f64 = 0,
    next_step: usize = 0,
    taps: u32 = 0,
    held: u32 = 0,
    hold_canceled: u32 = 0,
    count: i32 = 0,
    repeats: u32 = 0,
    icon_taps: u32 = 0,
    cues: u32 = 0,
    /// Progress events of the current hold only grow.
    progress_last: f32 = 0,
    progress_monotone: bool = true,
    repeat_times: [128]f64 = @splat(0),
    repeat_seq_ok: bool = true,
    last_repeat: u32 = 0,

    fn create(a: std.mem.Allocator, controls_alloc: std.mem.Allocator, io: std.Io) !*Demo {
        const d = try a.create(Demo);
        errdefer a.destroy(d);
        d.* = undefined;
        d.a = a;
        d.time = 0;
        d.next_step = 0;
        d.taps = 0;
        d.held = 0;
        d.hold_canceled = 0;
        d.count = 0;
        d.repeats = 0;
        d.icon_taps = 0;
        d.cues = 0;
        d.progress_last = 0;
        d.progress_monotone = true;
        d.repeat_times = @splat(0);
        d.repeat_seq_ok = true;
        d.last_repeat = 0;
        d.engine = try a.create(host.text.Engine);
        errdefer a.destroy(d.engine);
        d.engine.* = try host.text.Engine.init(a, io, .{ .atlas = .{}, .assets = host.text.bundled_assets, .fallback = .none });
        errdefer d.engine.deinit();
        _ = try d.engine.addStyle(.{ .name = "ui", .fonts = host.text.bundled_fonts, .size = 20, .mode = .sdf });
        d.project = try ui.Project.load(a, blob);
        errdefer d.project.deinit();
        d.screen = try d.project.create(a, "Button", .{ .pixels = canvas, .engine = d.engine.apiEngine() });
        errdefer d.screen.deinit();
        d.tap = d.find("Tap");
        d.hold = d.find("Hold");
        d.fill = d.find("Hold/Fill");
        d.minus = d.find("Minus");
        d.plus = d.find("Plus");
        d.icon = d.find("Icon");
        d.tap_count = d.find("TapCount");
        d.hold_status = d.find("HoldStatus");
        d.count_text = d.find("Count");
        d.repeat_info = d.find("RepeatInfo");
        d.icon_count = d.find("IconCount");
        d.status = d.find("Status");
        d.cue_text = d.find("Cue");
        for ([_]ui.host.Id{ d.tap_count, d.hold_status, d.count_text, d.repeat_info, d.icon_count, d.status, d.cue_text }) |id| {
            try d.screen.node(id).reserveText(64, null);
        }
        try d.screen.node(d.find("Minus/Label")).set(.text, .{ .literal = "-" });
        // The bank outlives the screen; four feel channels per feel button.
        d.bank = try mb.Motions.init(a, .{ .capacity = 64, .event_capacity = 64 });
        errdefer d.bank.deinit(a);
        d.controls = try kit.Controls.init(controls_alloc, &d.screen, .{ .device = .touch, .auto_device = true, .event_capacity = 128 });
        errdefer d.controls.deinit();
        d.controls.setMotions(&d.bank);
        try d.controls.bindButton(d.tap, .tap, &tap_feel);
        try d.controls.bindButton(d.hold, hold_behavior, &hold_feel);
        try d.controls.bindButton(d.minus, repeat_behavior, &step_feel);
        try d.controls.bindButton(d.plus, repeat_behavior, &step_feel);
        try d.controls.bindButton(d.icon, .tap, &icon_feel);
        try d.refreshText();
        return d;
    }

    fn destroy(d: *Demo) void {
        const a = d.a;
        d.controls.deinit();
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

    fn put(d: *Demo, id: ui.host.Id, comptime fmt: []const u8, args: anytype) !void {
        var buf: [64]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, fmt, args) catch buf[0..];
        try d.screen.node(id).set(.text, .{ .literal = line });
    }

    fn refreshText(d: *Demo) !void {
        try d.put(d.tap_count, "taps {d}", .{d.taps});
        try d.put(d.hold_status, "held {d} times", .{d.held});
        try d.put(d.count_text, "{d}", .{d.count});
        try d.put(d.repeat_info, "repeats {d}", .{d.repeats});
        try d.put(d.icon_count, "icon taps {d}", .{d.icon_taps});
    }

    fn setFill(d: *Demo, progress: f32) !void {
        try d.screen.node(d.fill).set(.w, .{ .px = progress * hold_width });
    }

    fn fillWidth(d: *Demo) f32 {
        return switch (d.screen.runtime.readNode(d.fill).?.p.size.w) {
            .px => |v| v,
            else => -1,
        };
    }

    /// Drains `Controls` into the screen's texts and the demo's counters.
    fn handle(d: *Demo) !void {
        while (d.controls.poll()) |e| {
            switch (e.kind) {
                .pressed => if (e.node == d.hold) {
                    try d.setFill(0);
                    d.progress_last = 0;
                } else {
                    d.last_repeat = 0;
                },
                .clicked => if (e.node == d.tap) {
                    d.taps += 1;
                } else if (e.node == d.plus) {
                    d.count += 1;
                } else if (e.node == d.minus) {
                    d.count -= 1;
                } else if (e.node == d.icon) {
                    d.icon_taps += 1;
                },
                .hold_progress => {
                    if (e.value > 0 and e.value < d.progress_last) d.progress_monotone = false;
                    d.progress_last = e.value;
                    try d.setFill(e.value);
                },
                .held => {
                    d.held += 1;
                    try d.put(d.status, "held: confirmed", .{});
                },
                .hold_canceled => {
                    d.hold_canceled += 1;
                    try d.put(d.status, "hold cancelled", .{});
                },
                .repeated => {
                    if (d.repeats < d.repeat_times.len) d.repeat_times[d.repeats] = d.time;
                    d.repeats += 1;
                    if (e.index != d.last_repeat + 1) d.repeat_seq_ok = false;
                    d.last_repeat = e.index;
                    d.count += if (e.node == d.minus) @as(i32, -1) else 1;
                    try d.put(d.status, "repeat {d}", .{e.index});
                },
                .cue => {
                    d.cues += 1;
                    try d.put(d.cue_text, "cue: {s} sound {d} haptic {d}", .{ @tagName(e.cue), e.sound, e.haptic });
                },
                .canceled => try d.put(d.status, "press cancelled", .{}),
                else => {},
            }
        }
        try d.refreshText();
    }

    fn act(d: *Demo, a: Action) !void {
        switch (a) {
            .hover => |p| try d.controls.hover(p[0], p[1]),
            .leave => try d.controls.hoverLeave(),
            .down => |s| try d.controls.pointerDownAs(if (s.touch) .touch else .mouse, 1, s.pos[0], s.pos[1]),
            .up => |p| try d.controls.pointerUp(1, p[0], p[1]),
        }
    }

    /// One fixed step: the scripted input due now, controls time, motions, their writes, then the events.
    fn tick(d: *Demo, scripted: bool) !void {
        if (scripted) while (d.next_step < script.len and d.time >= script[d.next_step].at) {
            try d.act(script[d.next_step].action);
            d.next_step += 1;
        };
        // Real frame time for both: a paused game would pass 0 as the game dt and the feel would still run.
        try d.controls.step(dt);
        _ = d.bank.step(dt, dt);
        _ = d.screen.applyMotions();
        d.time += dt;
        while (d.bank.pollEvent()) |_| {}
        try d.handle();
    }

    fn scale(d: *Demo, id: ui.host.Id) f32 {
        return d.screen.runtime.nodes[d.screen.runtime.slot(id).?].paint.sx;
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

fn runShot(init: std.process.Init, path: []const u8) !void {
    try initOffscreen();
    defer sdl.SDL_Quit();
    var device = try gpu.Device.init();
    defer device.deinit();
    var drawer = try gpu.Drawer.init(init.gpa, device, .{});
    defer drawer.deinit();
    var target = try gpu.Offscreen.init(device, @intFromFloat(canvas[0]), @intFromFloat(canvas[1]));
    defer target.deinit();
    const demo = try Demo.create(init.gpa, init.gpa, init.io);
    defer demo.destroy();
    var gfx = try Gfx.init(init.gpa, demo);
    defer gfx.deinit(&drawer);
    // A moment where the hold is half filled while the tap button still rings from its release.
    while (demo.time + dt / 2 < 4.1) try demo.tick(true);
    const display = try gfx.frame(&drawer, demo);
    const stats = try drawer.render(target, display);
    try drawer.wait();
    try ensureParent(init.io, path);
    const path_z = try init.arena.allocator().allocSentinel(u8, path.len, 0);
    @memcpy(path_z, path);
    try target.writePng(init.gpa, path_z);
    std.debug.print("button-demo: t={d:.2}s, {d} commands, {d} draws on {s}, wrote {s}\n", .{ demo.time, display.layers[0].ui.commands.len, stats.draws, device.name(), path });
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
    const demo = try Demo.create(init.gpa, init.gpa, init.io);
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
    std.debug.print("button-demo: wrote {s} ({d} bytes), {d} frames\n", .{ path, size, frames });
}

// ── --check ──────────────────────────────────────────────────────────────────────────────────

const Check = struct {
    demo: *Demo,
    passed: usize = 0,
    failed: usize = 0,
    tap_peak: f32 = 0,

    fn expect(c: *Check, ok: bool, comptime fmt: []const u8, args: anytype) void {
        if (ok) {
            c.passed += 1;
        } else {
            c.failed += 1;
            std.debug.print("button-demo check FAILED: " ++ fmt ++ "\n", args);
        }
    }

    fn until(c: *Check, seconds: f64) !void {
        while (c.demo.time + dt / 2 < seconds) {
            try c.demo.tick(true);
            // The tap button's overshoot after the first release (1.3 s) and before the second press (1.7 s).
            if (c.demo.time > 1.3 and c.demo.time < 1.7) c.tap_peak = @max(c.tap_peak, c.demo.scale(c.demo.tap));
        }
    }

    fn run(c: *Check) !void {
        const d = c.demo;
        // A mouse hover scales the tap button up; a press takes it to 0.92 and the release springs back past 1.
        try c.until(0.9);
        c.expect(@abs(d.scale(d.tap) - 1.04) < 1e-3, "hover pose {d}", .{d.scale(d.tap)});
        try c.until(1.2);
        c.expect(@abs(d.scale(d.tap) - 0.92) < 1e-3, "press pose {d}", .{d.scale(d.tap)});
        try c.until(1.65);
        c.expect(c.tap_peak > 1.04, "release overshoot peaked at {d}", .{c.tap_peak});
        try c.until(1.9);
        c.expect(d.taps == 2, "{d} taps", .{d.taps});
        // Hold: an early release cancels and the fill goes back to 0; a full hold fills and confirms once.
        try c.until(2.9);
        c.expect(d.fillWidth() > 0 and d.fillWidth() < hold_width, "fill mid-hold {d}", .{d.fillWidth()});
        try c.until(3.3);
        c.expect(d.hold_canceled == 1 and d.fillWidth() == 0 and d.held == 0, "early release: cancelled {d}, fill {d}, held {d}", .{ d.hold_canceled, d.fillWidth(), d.held });
        try c.until(4.4);
        c.expect(d.fillWidth() > 0 and d.fillWidth() < hold_width and d.held == 0, "second hold fill {d}", .{d.fillWidth()});
        try c.until(4.7);
        c.expect(d.held == 1 and d.fillWidth() == hold_width, "held {d} times, fill {d}", .{ d.held, d.fillWidth() });
        try c.until(5.2);
        c.expect(d.held == 1 and d.hold_canceled == 1 and d.progress_monotone, "release after held is quiet", .{});
        // Repeat: a click on the press, then repeats that accelerate to the floor.
        try c.until(5.5);
        c.expect(d.count == 1 and d.repeats == 0, "press clicked once: count {d}, repeats {d}", .{ d.count, d.repeats });
        try c.until(script_end + 0.1);
        c.expect(d.repeats >= 35 and d.repeat_seq_ok, "{d} repeats, numbered in order: {}", .{ d.repeats, d.repeat_seq_ok });
        c.expect(d.count == @as(i32, @intCast(d.repeats)), "count {d} after {d} repeats and one click each way", .{ d.count, d.repeats });
        const first_gap = d.repeat_times[1] - d.repeat_times[0];
        const last = @min(d.repeats, d.repeat_times.len) - 1;
        const last_gap = d.repeat_times[last] - d.repeat_times[last - 1];
        c.expect(first_gap > 0.15 and last_gap < 0.07 and last_gap > 0.02, "repeat gaps {d} then {d}", .{ first_gap, last_gap });
        // The padded icon takes the press in its padding and not outside it.
        c.expect(d.icon_taps == 1, "{d} icon taps", .{d.icon_taps});
        c.expect(d.cues >= 8, "{d} cues", .{d.cues});
        c.expect(d.controls.feel_dropped == 0, "{d} feel motions dropped", .{d.controls.feel_dropped});
        c.expect(d.bank.events_dropped == 0, "{d} bank events dropped", .{d.bank.events_dropped});
        c.expect(d.controls.dropped == 0, "{d} controls events dropped", .{d.controls.dropped});
        // Everything is at rest at the end.
        for ([_]ui.host.Id{ d.tap, d.hold, d.minus, d.plus, d.icon }) |id| {
            c.expect(@abs(d.scale(id) - 1) < 1e-3, "button {d} ended at scale {d}", .{ id, d.scale(id) });
        }
        _ = try d.screen.collectPaint(true);
    }
};

fn runCheck(init: std.process.Init) !void {
    // The controls get their own counting allocator: input, step and poll must not allocate once bound.
    var counter = std.testing.FailingAllocator.init(init.gpa, .{});
    const demo = try Demo.create(init.gpa, counter.allocator(), init.io);
    defer demo.destroy();
    const calls = counter.alloc_index;
    const resizes = counter.resize_index;
    var check: Check = .{ .demo = demo };
    try check.run();
    const alloc_calls = counter.alloc_index - calls;
    check.expect(alloc_calls == 0 and counter.resize_index == resizes, "the controls made {d} allocations", .{alloc_calls});
    std.debug.print("button-demo check: {d} checks passed, {d} failed, controls allocation {d} calls\n", .{ check.passed, check.failed, alloc_calls });
    if (check.failed != 0) return error.CheckFailed;
}

// ── window ───────────────────────────────────────────────────────────────────────────────────

var window_io: std.Io = undefined;

const Window = struct {
    pub const config: host.app.Config = .{ .title = "GabKit button", .width = 480, .height = 800, .hover_and_wheel = true };
    const a = std.heap.c_allocator;

    drawer: gpu.Drawer,
    demo: *Demo,
    gfx: Gfx,

    pub fn init(w: *Window, ctx: *host.app.Context, _: [][*c]u8) !void {
        w.drawer = try gpu.Drawer.init(a, ctx.device, .{});
        errdefer w.drawer.deinit();
        w.demo = try Demo.create(a, a, window_io);
        errdefer w.demo.destroy();
        w.gfx = try Gfx.init(a, w.demo);
    }

    fn view(w: *Window, ctx: *host.app.Context) void {
        w.demo.screen.view = ctx.metrics.apply(&w.demo.screen.runtime);
    }

    pub fn event(w: *Window, ctx: *host.app.Context, e: host.app.Event) !void {
        const d = w.demo;
        w.view(ctx);
        const c = &d.controls;
        switch (e) {
            .back => ctx.stop = true,
            // The device of the press: a finger switches the controls to touch (no hover), a mouse back to mouse.
            .pointer_down => |p| try c.pointerDownAs(if (ctx.pointer_device == .touch) .touch else .mouse, 1, p.x, p.y),
            .pointer_move => |s| try c.pointerMove(1, s.position.x, s.position.y),
            .pointer_up => |s| try c.pointerUp(1, s.position.x, s.position.y),
            .pointer_cancel => try c.pointerCancel(1),
            // Only a mouse hovers: with `auto_device` this switches the controls to the mouse.
            .hover => |p| try c.hover(p.x, p.y),
            .hover_leave => try c.hoverLeave(),
            .sdl => |raw| switch (raw.type) {
                sdl.SDL_EVENT_KEY_DOWN => if (!raw.key.repeat) {
                    const mapped: ?kit.Key = switch (raw.key.key) {
                        sdl.SDLK_TAB => .tab,
                        sdl.SDLK_SPACE => .space,
                        sdl.SDLK_RETURN => .enter,
                        sdl.SDLK_ESCAPE => .escape,
                        else => null,
                    };
                    if (mapped) |k| _ = try c.key(k, .{ .shift = raw.key.mod & sdl.SDL_KMOD_SHIFT != 0 });
                },
                // A keyboard hold or repeat ends with the key.
                sdl.SDL_EVENT_KEY_UP => switch (raw.key.key) {
                    sdl.SDLK_SPACE => _ = try c.keyUp(.space),
                    sdl.SDLK_RETURN => _ = try c.keyUp(.enter),
                    else => {},
                },
                else => {},
            },
            else => {},
        }
        try d.handle();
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
        std.debug.print("button-demo check: {s}\n", .{@errorName(err)});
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
