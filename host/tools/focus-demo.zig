//! Focus demo: a 3 x 3 grid of buttons (the middle one disabled) and a wide one, moved by a gamepad, the arrow keys, Enter
//! and Escape through `host.pad` and `Controls.nav` (docs/host.md "Gamepads", docs/ui-stack.md "Pad and directional navigation").
//!
//!   zig build focus-demo                         a window: a pad, the arrow keys, Enter or Space, Escape
//!   zig build focus-demo -- --shot FILE.png      renders the focus moving through the grid offscreen: FILE-0.png to FILE-4.png
//!   zig build focus-demo -- --check              scripted pad and key events with asserts; exits non-zero on failure
//!
//! The window also takes the agent's pad (`--gk-script tools/focus/smoke.zon`, `gk-ctl pad button dpad_right`).
const std = @import("std");
const host = @import("gk_host");
const kit = @import("gk_ui_controls");
const gpu = host.gpu;
const sdl = host.sdl;
const ui = host.ui;
const pad = host.pad;

const Id = ui.host.Id;
const blob = @embedFile("focus.uib");
const white_png = @embedFile("white.png");
const canvas: [2]f32 = .{ 480, 340 };
const usage = "usage: zig build focus-demo -- [--shot FILE.png] [--check]\n";
const bg: ui.draw.Color = .{ .r = 20, .g = 22, .b = 28, .a = 255 };

const Options = struct {
    shot: ?[]const u8 = null,
    check: bool = false,

    fn parse(args: []const [:0]const u8) !Options {
        var o: Options = .{};
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            if (std.mem.startsWith(u8, args[i], "--gk-")) break;
            if (std.mem.eql(u8, args[i], "--check")) {
                o.check = true;
            } else if (std.mem.eql(u8, args[i], "--shot")) {
                i += 1;
                if (i >= args.len) return error.InvalidArguments;
                o.shot = args[i];
            } else return error.InvalidArguments;
        }
        return o;
    }
};

const Demo = struct {
    a: std.mem.Allocator,
    engine: *host.text.Engine,
    project: ui.Project,
    screen: ui.Screen,
    controls: kit.Controls,
    pads: pad.Pads,
    nav: pad.Navigator,
    status: Id,
    quit: bool = false,
    /// `held` and `hold_canceled` events seen on the hold button B2.
    held: u32 = 0,
    canceled: u32 = 0,

    fn create(a: std.mem.Allocator, io: std.Io) !*Demo {
        const d = try a.create(Demo);
        errdefer a.destroy(d);
        d.a = a;
        d.quit = false;
        d.held = 0;
        d.canceled = 0;
        d.pads = .init(.{});
        d.nav = .{};
        d.engine = try a.create(host.text.Engine);
        errdefer a.destroy(d.engine);
        d.engine.* = try host.text.Engine.init(a, io, .{ .atlas = .{}, .assets = host.text.bundled_assets, .fallback = .none });
        errdefer d.engine.deinit();
        _ = try d.engine.addStyle(.{ .name = "ui", .fonts = host.text.bundled_fonts, .size = 20, .mode = .sdf });
        d.project = try ui.Project.load(a, blob);
        errdefer d.project.deinit();
        d.screen = try d.project.create(a, "Pad", .{ .pixels = canvas, .engine = d.engine.apiEngine() });
        errdefer d.screen.deinit();
        d.status = d.find("Status");
        try d.screen.node(d.status).reserveText(64, null);
        d.controls = try kit.Controls.init(a, &d.screen, .{});
        errdefer d.controls.deinit();
        try d.controls.setEnabled(d.find("B4"), false);
        try d.controls.setBehavior(d.find("B2"), .{ .hold_confirm = .{ .duration = 0.5 } });
        d.controls.clearEvents();
        return d;
    }

    fn destroy(d: *Demo) void {
        const a = d.a;
        d.pads.deinit();
        d.controls.deinit();
        d.screen.deinit();
        d.project.deinit();
        d.engine.deinit();
        a.destroy(d.engine);
        a.destroy(d);
    }

    fn find(d: *Demo, path: []const u8) Id {
        return d.screen.runtime.find(path) orelse std.debug.panic("focus demo has no node {s}", .{path});
    }

    fn say(d: *Demo, comptime fmt: []const u8, args: anytype) !void {
        var buf: [64]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, fmt, args) catch buf[0..];
        try d.screen.node(d.status).set(.text, .{ .literal = line });
    }

    fn focusedName(d: *Demo) []const u8 {
        const id = d.controls.focused() orelse return "";
        return d.screen.runtime.readNode(id).?.p.name;
    }

    /// One SDL event from the window, a script or a test: the pad's state, the pad and the keyboard as UI actions.
    fn feed(d: *Demo, raw: *const sdl.SDL_Event) !void {
        var pad_event = d.pads.feed(raw);
        while (pad_event) |p| : (pad_event = d.pads.poll()) {
            switch (p) {
                .connected => |i| try d.say("pad {d} connected: {s}", .{ i, d.pads.name(i) }),
                .disconnected => |i| try d.say("pad {d} gone", .{i}),
                else => {},
            }
            if (d.nav.pad(p)) |s| try d.apply(s);
        }
        if (d.nav.key(raw)) |s| try d.apply(s);
    }

    /// What a game does when it rewinds or restores: nothing stays held, and a held confirm is released.
    fn reset(d: *Demo) !void {
        d.pads.reset();
        if (d.nav.reset()) |s| try d.apply(s);
    }

    fn apply(d: *Demo, s: pad.Step) !void {
        const used = try s.apply(&d.controls);
        try d.drain();
        if (s.down and !used and s.nav == .back) try d.say("back: nothing to close", .{});
    }

    fn drain(d: *Demo) !void {
        while (d.controls.poll()) |e| switch (e.kind) {
            .clicked => {
                const name = d.screen.runtime.readNode(e.node).?.p.name;
                d.quit = std.mem.eql(u8, name, "Quit");
                try d.say("clicked {s}", .{name});
            },
            .focus_changed => if (e.focused) try d.say("focus {s}", .{d.focusedName()}),
            .held => d.held += 1,
            .hold_canceled => d.canceled += 1,
            else => {},
        };
    }

    fn step(d: *Demo, dt: f32) !void {
        if (d.nav.update(dt)) |s| try d.apply(s);
        try d.controls.step(dt);
        try d.drain();
    }
};

// ── synthetic SDL events, the way SDL and the agent send them ───────────────────────────────────────

fn padAdded() sdl.SDL_Event {
    return .{ .gdevice = .{ .type = sdl.SDL_EVENT_GAMEPAD_ADDED, .which = pad.agent_id } };
}

fn padButton(button: pad.Button, down: bool) sdl.SDL_Event {
    return .{ .gbutton = .{
        .type = if (down) sdl.SDL_EVENT_GAMEPAD_BUTTON_DOWN else sdl.SDL_EVENT_GAMEPAD_BUTTON_UP,
        .which = pad.agent_id,
        .button = @intFromEnum(button),
        .down = down,
    } };
}

fn padAxis(axis: pad.Axis, value: f32) sdl.SDL_Event {
    return .{ .gaxis = .{ .type = sdl.SDL_EVENT_GAMEPAD_AXIS_MOTION, .which = pad.agent_id, .axis = @intFromEnum(axis), .value = @intFromFloat(value * 32767) } };
}

fn keyEvent(code: sdl.SDL_Keycode, down: bool) sdl.SDL_Event {
    return .{ .key = .{ .type = if (down) sdl.SDL_EVENT_KEY_DOWN else sdl.SDL_EVENT_KEY_UP, .key = code, .down = down } };
}

/// A press and release of a pad button.
fn tapButton(d: *Demo, button: pad.Button) !void {
    var down = padButton(button, true);
    try d.feed(&down);
    var up = padButton(button, false);
    try d.feed(&up);
}

fn tapKey(d: *Demo, code: sdl.SDL_Keycode) !void {
    var down = keyEvent(code, true);
    try d.feed(&down);
    var up = keyEvent(code, false);
    try d.feed(&up);
}

fn plugIn(d: *Demo) !void {
    var added = padAdded();
    try d.feed(&added);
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
            std.debug.print("focus-demo check FAILED: " ++ fmt ++ "\n", args);
        }
    }

    fn focus(c: *Check, want: []const u8) void {
        const got = c.demo.focusedName();
        c.expect(std.mem.eql(u8, got, want), "focus is \"{s}\", wanted \"{s}\"", .{ got, want });
    }

    fn tint(c: *Check, path: []const u8) []const u8 {
        return c.demo.screen.runtime.readNode(c.demo.find(path)).?.p.sprite.?.tint;
    }

    fn ring(c: *Check, path: []const u8) bool {
        const id = c.demo.screen.runtime.findFrom(c.demo.find(path), "Ring").?;
        return c.demo.screen.runtime.readNode(id).?.p.visible;
    }

    /// One round of everything the demo does with a pad and keys, the same from every start.
    fn round(c: *Check) !void {
        const d = c.demo;
        try d.controls.blur();
        d.controls.clearEvents();
        try tapButton(d, .dpad_down);
        try tapButton(d, .dpad_right);
        try tapButton(d, .dpad_down);
        try tapButton(d, .dpad_right);
        try tapButton(d, .dpad_down);
        try tapKey(d, sdl.SDLK_LEFT);
        try tapKey(d, sdl.SDLK_UP);
        var stick = padAxis(.left_x, 1);
        try d.feed(&stick);
        try d.step(0.5);
        stick = padAxis(.left_x, 0);
        try d.feed(&stick);
        try tapButton(d, .south);
        try tapKey(d, sdl.SDLK_ESCAPE);
        try d.step(1.0 / 60.0);
    }
};

fn runCheck(init: std.process.Init) !void {
    var counter = std.testing.FailingAllocator.init(init.gpa, .{});
    const demo = try Demo.create(counter.allocator(), init.io);
    defer demo.destroy();
    var c: Check = .{ .demo = demo };
    c.focus("");
    // Nothing focuses by itself, and a pad that plugs in does not either.
    try plugIn(demo);
    c.expect(demo.pads.count() == 1, "the agent pad is plugged in", .{});
    c.focus("");
    c.expect(!c.ring("B0"), "no ring before any input", .{});
    try tapButton(demo, .dpad_down);
    c.focus("B0");
    c.expect(c.ring("B0"), "B0 shows its ring", .{});
    try tapButton(demo, .dpad_right);
    c.focus("B1");
    c.expect(!c.ring("B0") and c.ring("B1"), "the ring moved to B1", .{});
    // The disabled middle button is skipped.
    try tapButton(demo, .dpad_down);
    c.focus("B7");
    try tapButton(demo, .dpad_down);
    c.focus("Quit");
    try tapButton(demo, .dpad_down);
    c.focus("Quit");
    try tapKey(demo, sdl.SDLK_UP);
    c.focus("B7");
    // The left stick moves with a dead zone and a repeat.
    var stick = padAxis(.left_x, 0.3);
    try demo.feed(&stick);
    c.focus("B7");
    stick = padAxis(.left_x, 1);
    try demo.feed(&stick);
    c.focus("B8");
    stick = padAxis(.left_x, 0);
    try demo.feed(&stick);
    stick = padAxis(.left_x, -1);
    try demo.feed(&stick);
    c.focus("B7");
    try demo.step(0.45);
    c.focus("B6");
    try demo.step(0.12);
    c.focus("B6");
    stick = padAxis(.left_x, 0);
    try demo.feed(&stick);
    // Activate clicks; back with nothing open does nothing to the focus.
    try tapButton(demo, .south);
    c.expect(std.mem.eql(u8, demo.screen.runtime.readNode(demo.status).?.p.text.?.str.literal, "clicked B6"), "A clicks the focused button", .{});
    try tapButton(demo, .east);
    c.focus("B6");
    try tapKey(demo, sdl.SDLK_RETURN);
    try tapKey(demo, sdl.SDLK_ESCAPE);
    c.focus("B6");
    // A pad that goes away stops a held direction.
    var down = padButton(.dpad_right, true);
    try demo.feed(&down);
    var gone: sdl.SDL_Event = .{ .gdevice = .{ .type = sdl.SDL_EVENT_GAMEPAD_REMOVED, .which = pad.agent_id } };
    try demo.feed(&gone);
    c.expect(demo.nav.active == null and demo.pads.count() == 0, "an unplugged pad releases its direction", .{});
    c.focus("B7");
    // A pad that goes away while confirm is held releases it: a hold button must not finish by itself.
    try plugIn(demo);
    _ = try demo.controls.focus(demo.find("B2"));
    var south = padButton(.south, true);
    try demo.feed(&south);
    try demo.step(0.2);
    try demo.feed(&gone);
    try demo.step(1.0);
    c.expect(demo.held == 0 and demo.canceled == 1, "a hold cut by a disconnect: held {d}, canceled {d}", .{ demo.held, demo.canceled });
    // A rewind or restore does the same, through the game's reset.
    try plugIn(demo);
    try demo.feed(&south);
    try demo.step(0.2);
    try demo.reset();
    try demo.step(1.0);
    c.expect(demo.held == 0 and demo.canceled == 2 and !demo.pads.isDown(0, .south), "a hold cut by reset: held {d}, canceled {d}", .{ demo.held, demo.canceled });
    // The same press held on, without a disconnect, does finish.
    south = padButton(.south, false);
    try demo.feed(&south);
    south = padButton(.south, true);
    try demo.feed(&south);
    try demo.step(0.6);
    c.expect(demo.held == 1, "a held confirm finishes: held {d}", .{demo.held});
    south = padButton(.south, false);
    try demo.feed(&south);
    try demo.controls.blur();
    // The nav path allocates nothing: two rounds to warm, then one counted.
    try plugIn(demo);
    try c.round();
    try c.round();
    const bytes = counter.allocated_bytes;
    const calls = counter.alloc_index;
    try c.round();
    const allocated = counter.allocated_bytes - bytes;
    const alloc_calls = counter.alloc_index - calls;
    c.expect(allocated == 0 and alloc_calls == 0, "pad input allocated {d} bytes in {d} calls", .{ allocated, alloc_calls });
    c.expect(demo.controls.dropped == 0, "{d} events dropped", .{demo.controls.dropped});
    std.debug.print("focus-demo check: {d} checks passed, {d} failed, input allocation {d} bytes in {d} calls\n", .{ c.passed, c.failed, allocated, alloc_calls });
    if (c.failed != 0) return error.CheckFailed;
}

// ── --shot ───────────────────────────────────────────────────────────────────────────────────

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
            if (id >= g.textures.len) return error.BadTextureId;
            if (g.textures[id] != null) continue;
            g.textures[id] = try drawer.loadImage(white_png, .{});
            g.revision +%= 1;
            patched = null;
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

fn runShot(init: std.process.Init, path: []const u8) !void {
    _ = sdl.SDL_SetHint(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER);
    if (!sdl.SDL_Init(sdl.SDL_INIT_VIDEO)) return error.SdlInit;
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
    const stem = if (std.mem.endsWith(u8, path, ".png")) path[0 .. path.len - 4] else path;
    if (std.fs.path.dirname(path)) |dir| if (dir.len != 0) try std.Io.Dir.cwd().createDirPath(init.io, dir);
    // Nothing, the first press, a step right, a step down past the disabled button, and the wide button.
    const moves = [_]?pad.Button{ null, .dpad_down, .dpad_right, .dpad_down, .dpad_down };
    try plugIn(demo);
    for (moves, 0..) |move, i| {
        if (move) |button| try tapButton(demo, button);
        const display = try gfx.frame(&drawer, demo);
        const stats = try drawer.render(target, display);
        try drawer.wait();
        const out = try std.fmt.allocPrintSentinel(arena, "{s}-{d}.png", .{ stem, i }, 0);
        try target.writePng(init.gpa, out);
        std.debug.print("focus-demo: {d} draws on {s}, focus \"{s}\", wrote {s}\n", .{ stats.draws, device.name(), demo.focusedName(), out });
    }
}

// ── window ───────────────────────────────────────────────────────────────────────────────────

var window_io: std.Io = undefined;

const Window = struct {
    pub const config: host.app.Config = .{ .title = "GabKit focus", .width = 480, .height = 340, .init_flags = sdl.SDL_INIT_GAMEPAD };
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
        try ctx.agent.addScreen(null, &w.demo.screen);
    }

    pub fn event(w: *Window, ctx: *host.app.Context, e: host.app.Event) !void {
        w.demo.screen.view = ctx.metrics.apply(&w.demo.screen.runtime);
        switch (e) {
            .back => if (w.demo.nav.systemBack()) {
                ctx.stop = true;
            },
            .sdl => |raw| try w.demo.feed(raw),
            else => {},
        }
        if (w.demo.quit) ctx.stop = true;
    }

    pub fn tick(w: *Window, ctx: *host.app.Context, dt: f32) !void {
        w.demo.screen.view = ctx.metrics.apply(&w.demo.screen.runtime);
        try w.demo.step(dt);
    }

    pub fn frame(w: *Window, ctx: *host.app.Context, _: f32) !void {
        w.demo.screen.view = ctx.metrics.apply(&w.demo.screen.runtime);
        const display = try w.gfx.frame(&w.drawer, w.demo);
        _ = w.drawer.present(ctx.window, display) catch |failure| switch (failure) {
            error.SwapchainUnavailable => return,
            else => return failure,
        };
        host.agent.captureFrame(ctx, &w.drawer, display);
    }

    pub fn quit(w: *Window, ctx: *host.app.Context) void {
        ctx.agent.removeScreen(&w.demo.screen);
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
        std.debug.print("focus-demo check: {s}\n", .{@errorName(err)});
        return err;
    };
    if (opts.shot) |path| return runShot(init, path);
    window_io = init.io;
    const argv = try arena.allocSentinel([*c]u8, args.len, null);
    for (args, argv) |arg, *ptr| ptr.* = @constCast(arg.ptr);
    const rc = host.app.Callbacks(Window).run(@intCast(argv.len), argv.ptr);
    if (rc != 0) return error.WindowFailed;
}
