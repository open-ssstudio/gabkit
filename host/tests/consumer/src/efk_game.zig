//! The consumer's dev-profile app (`apk-dev`): plays one Effekseer sample from the APK's assets, so a device check sees the effect
//! runtime, the asset path and live control (`apk-dev-ctl`) work together. Built with `.host = .{ .effekseer = true }`.
const std = @import("std");
const builtin = @import("builtin");
const host = @import("gk_host");
const gpu = host.gpu;
const efk = host.efk;
pub const panic = host.crash.panic;

comptime {
    if (builtin.abi.isAndroid() or builtin.os.tag == .ios) host.app.Callbacks(Game).exportMobile();
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const argv = try arena.allocSentinel([*c]u8, args.len, null);
    for (args, argv) |arg, *ptr| ptr.* = @constCast(arg.ptr);
    const result = host.app.Callbacks(Game).run(@intCast(argv.len), argv.ptr);
    if (result != 0) std.process.exit(@intCast(result));
}

/// Effekseer's `Simple_Sprite_FixedYAxis.efk` (host/tests/data/efk): format version 7, so `setScale` sizes it, not the load magnification.
const effect_path = "efk/Simple_Sprite_FixedYAxis.efk";
const effect_scale: f32 = 12;
const background: host.ui.draw.Color = .{ .r = 24, .g = 30, .b = 44, .a = 255 };

const Game = struct {
    pub const config: host.app.Config = .{ .title = "GabKit Consumer Dev" };
    drawer: gpu.Drawer,
    manager: efk.Manager,
    effect: efk.Effect,
    handles: [6]efk.Handle = @splat(.invalid),
    /// The dependent file the loader last returned; it only needs to live until the next call.
    dependent: ?[]u8 = null,
    logged_first_frame: bool = false,
    /// A pointer press (touch, `adb input tap` or `gk-ctl tap`) plays one more effect there and is counted in the log, so an emulator check sees input.
    taps: u32 = 0,

    pub fn init(game: *Game, ctx: *host.app.Context, _: [][*c]u8) !void {
        const a = std.heap.c_allocator;
        game.dependent = null;
        game.handles = @splat(.invalid);
        game.logged_first_frame = false;
        game.taps = 0;
        game.drawer = try gpu.Drawer.init(a, ctx.device, .{});
        errdefer game.drawer.deinit();
        // The manager keeps a pointer to the drawer: both stay where they are in `game`.
        game.manager = try efk.Manager.init(.{ .max_instances = 2000, .drawer = &game.drawer });
        errdefer game.manager.deinit();
        const bytes = try host.assets.read(a, effect_path);
        defer a.free(bytes);
        game.effect = try game.manager.loadEffect(bytes, .{ .loader = .{ .context = game, .read = readDependent } });
        errdefer game.effect.release();
        game.manager.setPixelCamera(ctx.metrics.pixels[0], ctx.metrics.pixels[1], 0, 0);
        try game.manager.warm(&.{game.effect}, .{});
        host.sdl.SDL_Log("GabKit effect loaded: %s", effect_path.ptr);
    }

    /// Effekseer asks for the effect's textures by the path written in the effect, relative to the effect's folder.
    fn readDependent(context: ?*anyopaque, path: [:0]const u8) ?[]const u8 {
        const game: *Game = @ptrCast(@alignCast(context.?));
        var buffer: [256]u8 = undefined;
        const full = std.fmt.bufPrint(&buffer, "efk/{s}", .{path}) catch return null;
        if (game.dependent) |old| std.heap.c_allocator.free(old);
        game.dependent = host.assets.read(std.heap.c_allocator, full) catch null;
        return game.dependent;
    }

    pub fn event(game: *Game, ctx: *host.app.Context, e: host.app.Event) !void {
        switch (e) {
            .back => ctx.stop = true,
            .pointer_down => |at| {
                game.taps += 1;
                const handle = game.manager.play(game.effect, at.x, at.y, 0);
                game.manager.setScale(handle, effect_scale, effect_scale, effect_scale);
                host.sdl.SDL_Log("GabKit tap %u at %d,%d", game.taps, @as(c_int, @intFromFloat(at.x)), @as(c_int, @intFromFloat(at.y)));
            },
            else => {},
        }
    }

    pub fn tick(game: *Game, ctx: *host.app.Context, dt: f32) !void {
        const w = ctx.metrics.pixels[0];
        const h = ctx.metrics.pixels[1];
        for (&game.handles, 0..) |*handle, i| {
            if (game.manager.exists(handle.*)) continue;
            const column: f32 = @floatFromInt(i % 2);
            const row: f32 = @floatFromInt(i / 2);
            handle.* = game.manager.play(game.effect, w * (0.3 + 0.4 * column), h * (0.25 + 0.25 * row), 0);
            game.manager.setScale(handle.*, effect_scale, effect_scale, effect_scale);
        }
        game.manager.update(dt);
    }

    pub fn frame(game: *Game, ctx: *host.app.Context, _: f32) !void {
        game.manager.setPixelCamera(ctx.metrics.pixels[0], ctx.metrics.pixels[1], 0, 0);
        const layers = [_]gpu.Layer{.{ .external = try game.manager.externalLayer(0) }};
        const drawn: gpu.Frame = .{ .layers = &layers, .clear = background };
        _ = game.drawer.present(ctx.window, drawn) catch |failure| switch (failure) {
            error.SwapchainUnavailable => return,
            else => return failure,
        };
        host.agent.captureFrame(ctx, &game.drawer, drawn);
        if (!game.logged_first_frame) {
            game.logged_first_frame = true;
            host.sdl.SDL_Log("GabKit first frame submitted");
        }
    }

    pub fn quit(game: *Game, _: *host.app.Context) void {
        game.effect.release();
        game.manager.deinit();
        game.drawer.deinit();
        if (game.dependent) |bytes| std.heap.c_allocator.free(bytes);
    }
};
