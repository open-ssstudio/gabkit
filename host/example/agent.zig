//! A GabKit UI screen an agent can drive: a button that counts, a text field, and a `reset` command.
//! `zig build agent-smoke` runs `scripts/smoke.zon` against it headless; `zig build test-agent-live` drives it over
//! live control (`--gk-listen`, `gk-ctl`). See docs/host.md "Agent control".
const std = @import("std");
const host = @import("gk_host");
const gpu = host.gpu;
const ui = host.ui;

pub const panic = host.crash.panic;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const argv = try arena.allocSentinel([*c]u8, args.len, null);
    for (args, argv) |arg, *ptr| ptr.* = @constCast(arg.ptr);
    const result = host.app.Callbacks(Game).run(@intCast(argv.len), argv.ptr);
    if (result != 0) std.process.exit(@intCast(result));
}

const Game = struct {
    pub const config: host.app.Config = .{ .title = "GabKit agent example", .width = 360, .height = 640 };
    const a = std.heap.c_allocator;
    const field_cap = 96;

    drawer: gpu.Drawer,
    engine: host.text.Engine,
    project: ui.Project,
    screen: ui.Screen,
    counter: u32 = 0,
    focused: bool = false,
    typed: [field_cap]u8 = undefined,
    typed_len: usize = 0,
    shade: u8 = 24,
    /// Opened by the `beep` command, so a run that never beeps never touches the audio device.
    mixer: ?*host.audio.Mixer = null,
    tone: ?host.audio.ClipId = null,

    const nodes = [_]ui.uib.Node{
        .{ .end = 4, .component = null, .local = .{ .name = "Root" } },
        .{ .end = 2, .component = null, .local = .{
            .name = "Counter",
            .offset = .{ 40, 60 },
            .size = .{ .w = .{ .px = 280 }, .h = .{ .px = 60 } },
            .text = .{ .style = "ui", .str = .{ .literal = "0" } },
        } },
        .{ .end = 3, .component = null, .local = .{
            .name = "Button",
            .offset = .{ 40, 160 },
            .size = .{ .w = .{ .px = 280 }, .h = .{ .px = 80 } },
            .padding = .{ 16, 20 },
            .text = .{ .style = "ui", .str = .{ .literal = "Tap me" }, .tint = "#101820" },
        } },
        .{ .end = 4, .component = null, .local = .{
            .name = "Field",
            .offset = .{ 40, 520 },
            .size = .{ .w = .{ .px = 280 }, .h = .{ .px = 60 } },
            .padding = .{ 12, 14 },
            .text = .{ .style = "ui", .str = .{ .literal = "" }, .wrap = .none },
        } },
    };

    pub fn init(game: *Game, ctx: *host.app.Context, _: [][*c]u8) !void {
        game.drawer = try gpu.Drawer.init(a, ctx.device, .{});
        errdefer game.drawer.deinit();
        game.engine = try host.text.Engine.init(a, .failing, .{});
        errdefer game.engine.deinit();
        _ = try game.engine.addStyle(.{ .name = "ui", .fonts = host.text.bundled_fonts[0..1], .size = 28 });
        game.project = .{
            .arena = .init(a),
            .model = .{
                .documents = &.{.{ .name = "Agent", .kind = .screen, .canvas = .{ 360, 640 }, .base = null, .root = 0, .exposes = &.{}, .states = &.{}, .behaviors = &.{} }},
                .nodes = &nodes,
                .textures = &.{},
            },
            .content_hash = 0,
        };
        errdefer game.project.deinit();
        game.screen = try game.project.create(a, "Agent", .{ .pixels = ctx.metrics.pixels, .engine = game.engine.apiEngine() });
        errdefer game.screen.deinit();
        game.counter = 0;
        game.focused = false;
        game.typed_len = 0;
        game.mixer = null;
        game.tone = null;
        // The seed picks the background shade, so a seeded run is reproducible and another seed differs.
        game.shade = 24 + 24 * @as(u8, @intCast((ctx.agent_seed orelse 0) % 4));
        try game.node("Counter").reserveText(16, null);
        try game.node("Field").reserveText(field_cap, null);
        try ctx.agent.addScreen(null, &game.screen);
        try ctx.agent.register("reset", game, reset);
        try ctx.agent.register("beep", game, beep);
        try ctx.agent.registerQuery("counter", game, counterJson);
    }

    fn node(game: *Game, path: []const u8) ui.NodeHandle {
        return game.screen.node(game.screen.runtime.find(path).?);
    }

    fn reset(userdata: ?*anyopaque, _: []const u8) !void {
        const game: *Game = @ptrCast(@alignCast(userdata));
        game.counter = 0;
        try game.showCounter();
    }

    /// Plays a 0.25 s tone: the audio a capture run (`media_start`) records.
    fn beep(userdata: ?*anyopaque, _: []const u8) !void {
        const game: *Game = @ptrCast(@alignCast(userdata));
        if (game.mixer == null) {
            const mixer = try host.audio.Mixer.init(a, .{ .clips = 1, .voices = 2 });
            errdefer mixer.deinit();
            var samples: [12000]f32 = undefined;
            for (&samples, 0..) |*sample, i| sample.* = 0.4 * @sin(@as(f32, @floatFromInt(i)) * 2 * std.math.pi * 440 / 48000);
            game.tone = try mixer.loadPcm(.{ .format = host.sdl.SDL_AUDIO_F32, .channels = 1, .freq = 48000 }, std.mem.sliceAsBytes(&samples), .{});
            game.mixer = mixer;
            try mixer.@"resume"();
        }
        _ = try game.mixer.?.play(game.tone.?, .{});
    }

    /// What `gk-ctl get counter` answers: the game's number, not the text on screen.
    fn counterJson(userdata: ?*anyopaque, w: *std.Io.Writer) !void {
        const game: *Game = @ptrCast(@alignCast(userdata));
        try w.print("{d}", .{game.counter});
    }

    fn showCounter(game: *Game) !void {
        var buf: [16]u8 = undefined;
        try game.node("Counter").set(.text, .{ .literal = try std.fmt.bufPrint(&buf, "{d}", .{game.counter}) });
    }

    fn showTyped(game: *Game) !void {
        try game.node("Field").set(.text, .{ .literal = game.typed[0..game.typed_len] });
    }

    fn unfocus(game: *Game, ctx: *host.app.Context) !void {
        if (!game.focused) return;
        game.focused = false;
        try ctx.stopText();
    }

    pub fn event(game: *Game, ctx: *host.app.Context, e: host.app.Event) !void {
        switch (e) {
            .back => ctx.stop = true,
            .pointer_up => |p| if (p.type == .tap) {
                game.screen.view = ctx.metrics.apply(&game.screen.runtime);
                const hit = try game.screen.hitTest(p.position.x, p.position.y, null);
                if (hit != null and hit == game.screen.runtime.find("Button")) {
                    game.counter += 1;
                    try game.showCounter();
                } else if (hit != null and hit == game.screen.runtime.find("Field")) {
                    if (!game.focused) try ctx.startTextWith(.{ .type = .name });
                    game.focused = true;
                } else try game.unfocus(ctx);
            },
            .text => |text| if (game.focused and game.typed_len + text.len <= field_cap) {
                @memcpy(game.typed[game.typed_len..][0..text.len], text);
                game.typed_len += text.len;
                try game.showTyped();
            },
            .key => |k| switch (k.key) {
                .backspace => if (game.typed_len > 0) {
                    game.typed_len -= 1;
                    while (game.typed_len > 0 and game.typed[game.typed_len] & 0xC0 == 0x80) game.typed_len -= 1;
                    try game.showTyped();
                },
                .enter, .escape => try game.unfocus(ctx),
                else => {},
            },
            else => {},
        }
    }

    pub fn tick(_: *Game, _: *host.app.Context, _: f32) !void {}

    fn solid(game: *Game, path: []const u8, tint: ui.draw.Color) !gpu.World {
        const rt = &game.screen.runtime;
        const info = try game.screen.read(rt.find(path).?);
        const origin = ui.layout.canvasToDevice(rt, .{ info.rect.x, info.rect.y });
        return .{ .solid = .{ .dst = .{ .x = origin[0], .y = origin[1], .w = info.rect.w * rt.scale, .h = info.rect.h * rt.scale }, .tint = tint } };
    }

    pub fn frame(game: *Game, ctx: *host.app.Context, _: f32) !void {
        game.screen.view = ctx.metrics.apply(&game.screen.runtime);
        const painted = try game.screen.frame();
        const field_fill: u8 = if (game.focused) 120 else 70;
        const below = [_]gpu.World{
            try game.solid("Button", .{ .r = 181, .g = 205, .b = 178, .a = 255 }),
            try game.solid("Field", .{ .r = field_fill, .g = field_fill, .b = 140, .a = 255 }),
        };
        const display: gpu.Frame = .{
            .below_ui = &below,
            .ui_commands = painted.list.commands,
            .ui_mask_table = painted.list.mask_table,
            .ui_canvas_scale = painted.canvas_scale,
            .text = .{ .engine = game.engine.apiEngine(), .uploads = painted.uploads },
            .clear = .{ .r = game.shade, .g = game.shade, .b = game.shade + 12, .a = 255 },
        };
        _ = game.drawer.present(ctx.window, display) catch |failure| switch (failure) {
            error.SwapchainUnavailable => return,
            else => return failure,
        };
        host.agent.captureFrame(ctx, &game.drawer, display);
    }

    pub fn quit(game: *Game, ctx: *host.app.Context) void {
        // What a script left behind, for tests that replay a recording and cannot see the screen.
        std.debug.print("agent example: counter {d}, field \"{s}\"\n", .{ game.counter, game.typed[0..game.typed_len] });
        ctx.agent.removeScreen(&game.screen);
        game.screen.deinit();
        game.project.deinit();
        game.engine.deinit();
        game.drawer.deinit();
        if (game.mixer) |mixer| mixer.deinit();
    }
};
