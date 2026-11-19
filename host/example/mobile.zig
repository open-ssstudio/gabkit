const std = @import("std");
const builtin = @import("builtin");
const host = @import("gk_host");
const gpu = host.gpu;
const ui = host.ui;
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

const Game = struct {
    pub const config: host.app.Config = .{ .title = "GabKit Host" };
    drawer: gpu.Drawer,
    text: host.text.Engine,
    tree: ui.tree.Tree,
    cache: ui.emit.Cache,
    elapsed: f32 = 0,
    logged_first_frame: bool = false,
    log_resumed_frame: bool = false,

    pub fn init(game: *Game, ctx: *host.app.Context, _: [][*c]u8) !void {
        if (builtin.abi.isAndroid()) debugSmoke();
        var message: [256]u8 = undefined;
        const len = host.assets.readInto("fixture/message.txt", &message) catch |failure| switch (failure) {
            error.NotFound => 0,
            else => return failure,
        };
        if (len != 0) host.sdl.SDL_Log("GabKit asset (%zu bytes): %.*s", len, @as(c_int, @intCast(len)), message[0..len].ptr);
        const a = std.heap.c_allocator;
        game.drawer = try gpu.Drawer.init(a, ctx.device, .{});
        errdefer game.drawer.deinit();
        game.text = try host.text.Engine.init(a, .failing, .{});
        errdefer game.text.deinit();
        _ = try game.text.addStyle(.{ .name = "title", .fonts = host.text.bundled_fonts[0..1], .size = 24 });
        game.tree = try ui.tree.Tree.init(a, .{
            .documents = &.{.{ .name = "Title", .kind = .screen, .canvas = .{ 360, 640 }, .base = null, .root = 0, .exposes = &.{}, .states = &.{}, .behaviors = &.{} }},
            .nodes = &.{.{ .end = 1, .component = null, .local = .{
                .name = "Title",
                .padding = .{ 16, 16 },
                .text = .{ .style = "title", .str = .{ .literal = config.title } },
            } }},
            .textures = &.{},
        }, "Title", game.text.apiEngine());
        game.cache = .init(a);
        game.elapsed = 0;
        game.logged_first_frame = false;
        game.log_resumed_frame = false;
    }

    pub fn event(game: *Game, ctx: *host.app.Context, e: host.app.Event) !void {
        if (e == .back) ctx.stop = true;
        if (builtin.abi.isAndroid()) switch (e) {
            .background => host.sdl.SDL_Log("GabKit lifecycle .background"),
            .foreground => {
                host.sdl.SDL_Log("GabKit lifecycle .foreground");
                game.log_resumed_frame = game.logged_first_frame;
            },
            else => {},
        };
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
        _ = try ui.layout.ensure(&game.tree, ctx.metrics.apply(&game.tree));
        const display = try game.cache.get(&game.tree);
        _ = game.drawer.present(ctx.window, .{
            .below_ui = &.{rect},
            .ui_commands = display.list.commands,
            .text = .{ .engine = game.text.apiEngine(), .uploads = game.text.takeUploads() },
        }) catch |failure| switch (failure) {
            error.SwapchainUnavailable => return,
            else => return failure,
        };
        if (builtin.abi.isAndroid()) {
            if (!game.logged_first_frame) {
                host.sdl.SDL_Log("GabKit first frame submitted");
                game.logged_first_frame = true;
            } else if (game.log_resumed_frame) {
                host.sdl.SDL_Log("GabKit resumed frame submitted");
                game.log_resumed_frame = false;
            }
        }
    }

    pub fn quit(game: *Game, _: *host.app.Context) void {
        game.cache.deinit();
        game.tree.deinit();
        game.text.deinit();
        game.drawer.deinit();
    }
};

extern fn __system_property_get(name: [*:0]const u8, value: [*]u8) c_int;

/// Android startup checks for `debug.gabkit.share=1` and `debug.gabkit.crash=segv|abort|panic`.
fn debugSmoke() void {
    var report: [host.crash.max_report_bytes]u8 = undefined;
    const pending = host.crash.pending(&report);
    if (pending) |text| {
        const line = std.mem.sliceTo(text, '\n');
        host.sdl.SDL_Log("GabKit pending crash report (%zu bytes): %.*s", text.len, @as(c_int, @intCast(line.len)), line.ptr);
        host.crash.clear();
    }
    var value: [92]u8 = undefined;
    if (__system_property_get("debug.gabkit.share", &value) == 1 and value[0] == '1') {
        if (host.share.text("GabKit Host", pending orelse "GabKit Android share test.")) {
            host.sdl.SDL_Log("GabKit share request queued");
        } else |failure| {
            host.sdl.SDL_Log("GabKit share request failed: %s", @errorName(failure).ptr);
        }
    }
    const len: usize = @intCast(@max(0, __system_property_get("debug.gabkit.crash", &value)));
    const mode = value[0..len];
    if (mode.len == 0) return;
    host.sdl.SDL_Log("GabKit crash smoke: %.*s", @as(c_int, @intCast(mode.len)), mode.ptr);
    if (std.mem.eql(u8, mode, "segv")) {
        const p: *volatile u32 = @ptrFromInt(@as(usize, 16));
        p.* = 1;
    } else if (std.mem.eql(u8, mode, "abort")) {
        std.c.abort();
    } else if (std.mem.eql(u8, mode, "panic")) {
        @panic("GabKit crash smoke panic");
    }
}
