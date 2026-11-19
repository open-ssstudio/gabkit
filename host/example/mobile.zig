const std = @import("std");
const host = @import("gk_host");
const gpu = host.gpu;

comptime {
    host.app.Callbacks(Game).exportMobile();
}

const Game = struct {
    pub const config: host.app.Config = .{ .title = "GabKit Host" };
    drawer: gpu.Drawer,
    target: gpu.Offscreen,
    elapsed: f32 = 0,

    pub fn init(game: *Game, ctx: *host.app.Context, _: [][*c]u8) !void {
        game.drawer = try gpu.Drawer.init(std.heap.c_allocator, ctx.device, .{});
        errdefer game.drawer.deinit();
        game.target = try makeTarget(ctx);
        game.elapsed = 0;
    }

    pub fn event(game: *Game, ctx: *host.app.Context, e: host.app.Event) !void {
        switch (e) {
            .resized => |m| {
                if (@as(u32, @intFromFloat(m.pixels[0])) == game.target.width and
                    @as(u32, @intFromFloat(m.pixels[1])) == game.target.height) return;
                const next = try makeTarget(ctx);
                game.target.deinit();
                game.target = next;
            },
            .back => ctx.stop = true,
            else => {},
        }
    }

    pub fn tick(game: *Game, _: *host.app.Context, dt: f32) !void {
        game.elapsed = @mod(game.elapsed + dt, 2 * std.math.pi);
    }

    pub fn frame(game: *Game, ctx: *host.app.Context, alpha: f32) !void {
        const w = ctx.metrics.pixels[0];
        const h = ctx.metrics.pixels[1];
        const pulse = @sin(game.elapsed + alpha / @as(f32, @floatFromInt(config.hz)));
        const rect: gpu.World = .{ .solid = .{
            .dst = .{ .x = w * 0.25, .y = h * (0.45 + 0.15 * pulse), .w = w * 0.5, .h = h * 0.1 },
            .tint = .{ .r = 181, .g = 205, .b = 178, .a = 255 },
        } };
        _ = try game.drawer.render(game.target, .{ .below_ui = &.{rect} });
        game.target.present(ctx.window) catch |failure| switch (failure) {
            error.SwapchainUnavailable => {},
            else => return failure,
        };
    }

    pub fn quit(game: *Game, _: *host.app.Context) void {
        game.target.deinit();
        game.drawer.deinit();
    }

    fn makeTarget(ctx: *host.app.Context) !gpu.Offscreen {
        return gpu.Offscreen.init(ctx.device, @intFromFloat(ctx.metrics.pixels[0]), @intFromFloat(ctx.metrics.pixels[1]));
    }
};
