//! Live shaders: a checker sprite drawn through a custom material whose GLSL is watched. Edit `example/shader_live/live.frag`
//! while it runs and the checker follows within a second; a syntax error keeps the old look and `gk-ctl get shaders` says
//! where it is. `zig build shader-live-example -- [--gk-listen] [SOURCE.frag]`; see docs/host.md "Live shaders".
//! The shader tools come from GABKIT_GLSLANG and GABKIT_SPIRV_CROSS (built glslang and SPIRV-Cross), or from the build cache
//! `addMaterialShader` builds them in.
const std = @import("std");
const host = @import("gk_host");
const gpu = host.gpu;

pub const panic = host.crash.panic;
// So `gk-ctl logs` carries the reload messages.
pub const std_options: std.Options = .{ .logFn = host.agent.logFn };

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const argv = try arena.allocSentinel([*c]u8, args.len, null);
    for (args, argv) |arg, *ptr| ptr.* = @constCast(arg.ptr);
    const result = host.app.Callbacks(Game).run(@intCast(argv.len), argv.ptr);
    if (result != 0) std.process.exit(@intCast(result));
}

/// `checker.frag`'s std140 block: two colours and the cell size in texels.
const Params = extern struct { a: [4]f32, b: [4]f32, cell: [4]f32 };

const Game = struct {
    pub const config: host.app.Config = .{ .title = "GabKit live shader example", .width = 360, .height = 640 };
    const a = std.heap.c_allocator;

    drawer: gpu.Drawer,
    texture: gpu.Texture,
    material: gpu.Material,
    shaders: host.shader_reload.Reload,

    pub fn init(game: *Game, ctx: *host.app.Context, args: [][*c]u8) !void {
        const source: []const u8 = if (args.len > 1) std.mem.span(args[1]) else "example/shader_live/live.frag";
        game.drawer = try gpu.Drawer.init(a, ctx.device, .{});
        errdefer game.drawer.deinit();
        // The embedded build (GabKit's own checker) starts the game; the first edit of `live.frag` replaces it.
        const id = try game.drawer.registerMaterial(.{
            .name = "live",
            .abi = gpu.material_abi,
            .samplers = 1,
            .fragment = host.shaders.checker,
            .fragment_array = host.shaders.checker_array,
            .fragment_straight = host.shaders.checker_straight,
            .fragment_straight_array = host.shaders.checker_straight_array,
        });
        const white: [8 * 8 * 4]u8 = @splat(255);
        game.texture = try game.drawer.loadRgba(&white, 8, 8, 32);
        errdefer game.drawer.releaseTexture(game.texture);
        game.material = .custom(id, Params{ .a = .{ 0.9, 0.2, 0.2, 1 }, .b = .{ 0.2, 0.3, 0.9, 1 }, .cell = .{ 2, 0, 0, 0 } }, 0, null);
        game.shaders = try .init(a, .{ .drawer = &game.drawer });
        errdefer game.shaders.deinit();
        try game.shaders.watchMaterial(.{ .id = id, .source = source });
        try game.shaders.attachAgent(&ctx.agent);
        // The host calls the reloader at every frame boundary, so an edit also applies while the game is paused.
        game.shaders.driveFromHost();
    }

    pub fn event(_: *Game, ctx: *host.app.Context, e: host.app.Event) !void {
        if (e == .back) ctx.stop = true;
    }

    pub fn tick(_: *Game, _: *host.app.Context, _: f32) !void {}

    pub fn frame(game: *Game, ctx: *host.app.Context, _: f32) !void {
        const sprite: gpu.Sprite = .{
            .texture = game.texture,
            .src = .{ .x = 0, .y = 0, .w = 8, .h = 8 },
            .dst = .{ .x = 40, .y = 160, .w = 280, .h = 280 },
            .tint = .{ .r = 255, .g = 255, .b = 255, .a = 255 },
            .blend = .premultiplied_alpha,
            .material = &game.material,
        };
        const world = [_]gpu.World{.{ .sprite = sprite }};
        const display: gpu.Frame = .{ .below_ui = &world, .clear = .{ .r = 20, .g = 20, .b = 30, .a = 255 } };
        _ = game.drawer.present(ctx.window, display) catch |failure| switch (failure) {
            error.SwapchainUnavailable => return,
            else => return failure,
        };
        host.agent.captureFrame(ctx, &game.drawer, display);
    }

    pub fn quit(game: *Game, _: *host.app.Context) void {
        game.shaders.deinit();
        game.drawer.releaseTexture(game.texture);
        game.drawer.deinit();
    }
};
