//! A GabKit UI screen loaded from `.ui.zon` sources that reloads while it runs: edit `example/ui/Reload.ui.zon`, save,
//! and the window updates within a second, keeping the tap count. `tests/reload.zig` drives it with `scripts/reload.zon`.
//! Usage: host-reload-example [ui source dir, default example/ui]; see docs/host.md "UI hot reload".
const std = @import("std");
const host = @import("gk_host");
const gpu = host.gpu;
const ui = host.ui;

pub const panic = host.crash.panic;

var process_io: std.Io = undefined;

pub fn main(init: std.process.Init) !void {
    process_io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const argv = try arena.allocSentinel([*c]u8, args.len, null);
    for (args, argv) |arg, *ptr| ptr.* = @constCast(arg.ptr);
    const result = host.app.Callbacks(Game).run(@intCast(argv.len), argv.ptr);
    if (result != 0) std.process.exit(@intCast(result));
}

const Game = struct {
    pub const config: host.app.Config = .{ .title = "GabKit UI hot reload example", .width = 360, .height = 640 };
    const a = std.heap.c_allocator;

    drawer: gpu.Drawer,
    engine: host.text.Engine,
    reload: host.ui_reload.Reload,
    screen: ui.Screen,
    counter: u32 = 0,

    pub fn init(game: *Game, ctx: *host.app.Context, args: [][*c]u8) !void {
        const dir: []const u8 = if (args.len > 1) std.mem.span(args[1]) else "example/ui";
        game.drawer = try gpu.Drawer.init(a, ctx.device, .{});
        errdefer game.drawer.deinit();
        game.engine = try host.text.Engine.init(a, .failing, .{});
        errdefer game.engine.deinit();
        _ = try game.engine.addStyle(.{ .name = "ui", .fonts = host.text.bundled_fonts[0..1], .size = 28 });
        game.reload = try .init(a, process_io, .{ .dir = dir });
        errdefer game.reload.deinit();
        const options: ui.host.Options = .{ .pixels = ctx.metrics.pixels, .engine = game.engine.apiEngine() };
        try game.reload.createScreen(ctx, a, null, &game.screen, "Reload", options, rebind, game);
        errdefer {
            game.reload.removeScreen(ctx, &game.screen);
            game.screen.deinit();
        }
        game.counter = 0;
        try game.bind(&game.screen);
    }

    /// Setup that does not survive a swap: capacities. Called at start and after every reload.
    fn bind(_: *Game, screen: *ui.Screen) !void {
        try screen.node(screen.runtime.find("Counter").?).reserveText(16, null);
    }

    fn rebind(userdata: ?*anyopaque, screen: *ui.Screen, report: *const host.ui_reload.Report) !void {
        const game: *Game = @ptrCast(@alignCast(userdata));
        try game.bind(screen);
        std.debug.print("ui reloaded: generation {d}, {d} carried, {d} dropped, bake {d} us, swap {d} us\n", .{ report.generation, report.carried, report.dropped, report.bake_ns / 1000, report.swap_ns / 1000 });
    }

    fn showCounter(game: *Game) !void {
        var buf: [16]u8 = undefined;
        const counter = game.screen.node(game.screen.runtime.find("Counter").?);
        try counter.set(.text, .{ .literal = try std.fmt.bufPrint(&buf, "{d}", .{game.counter}) });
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
                }
            },
            else => {},
        }
    }

    pub fn tick(game: *Game, _: *host.app.Context, dt: f32) !void {
        _ = game.reload.tick(dt);
    }

    fn solid(game: *Game, path: []const u8, tint: ui.draw.Color) !gpu.World {
        const rt = &game.screen.runtime;
        const info = try game.screen.read(rt.find(path) orelse return error.MissingNode);
        const origin = ui.layout.canvasToDevice(rt, .{ info.rect.x, info.rect.y });
        return .{ .solid = .{ .dst = .{ .x = origin[0], .y = origin[1], .w = info.rect.w * rt.scale, .h = info.rect.h * rt.scale }, .tint = tint } };
    }

    pub fn frame(game: *Game, ctx: *host.app.Context, _: f32) !void {
        game.screen.view = ctx.metrics.apply(&game.screen.runtime);
        const painted = try game.screen.frame();
        const failed = game.reload.diagnostic() != null;
        const below = [_]gpu.World{try game.solid("Button", .{ .r = 181, .g = 205, .b = 178, .a = 255 })};
        const display: gpu.Frame = .{
            .below_ui = &below,
            .ui_commands = painted.list.commands,
            .ui_mask_table = painted.list.mask_table,
            .ui_canvas_scale = painted.canvas_scale,
            .text = .{ .engine = game.engine.apiEngine(), .uploads = painted.uploads },
            // A red-tinted background while the last edit does not bake; the diagnostic is in the log.
            .clear = if (failed) .{ .r = 90, .g = 24, .b = 24, .a = 255 } else .{ .r = 24, .g = 24, .b = 36, .a = 255 },
        };
        _ = game.drawer.present(ctx.window, display) catch |failure| switch (failure) {
            error.SwapchainUnavailable => return,
            else => return failure,
        };
        host.agent.captureFrame(ctx, &game.drawer, display);
    }

    pub fn quit(game: *Game, ctx: *host.app.Context) void {
        game.reload.removeScreen(ctx, &game.screen);
        game.screen.deinit();
        game.reload.deinit();
        game.engine.deinit();
        game.drawer.deinit();
    }
};
