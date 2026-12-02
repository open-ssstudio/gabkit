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

/// Desktop games read the baked pack from `../assets` beside the binary (`game.installAssets` puts it there for both profiles);
/// a device build reads `hello.txt` from the package's assets.
const desktop = !builtin.abi.isAndroid() and builtin.os.tag != .ios;

fn loadMessage(gpa: std.mem.Allocator, out: []u8) !usize {
    if (comptime desktop) {
        const assets = @import("assets"); // typed ids, from `addAssets`
        var pack = try host.asset_pack.Pack.open(gpa, "main.gkpack");
        defer pack.close();
        const bytes = try pack.payload(assets.Raw.hello.id(), .raw);
        if (bytes.len > out.len) return error.TooLarge;
        @memcpy(out[0..bytes.len], bytes);
        return bytes.len;
    } else {
        return host.assets.readInto("hello.txt", out);
    }
}

const Game = struct {
    pub const config: host.app.Config = .{ .title = "GabKit Minimal", .asset_root = if (desktop) "../assets" else "" };
    drawer: gpu.Drawer,
    text: host.text.Engine,
    tree: ui.tree.Tree,
    cache: ui.emit.Cache,
    message: [128]u8,

    pub fn init(game: *Game, ctx: *host.app.Context, _: [][*c]u8) !void {
        const a = ctx.gpa;
        const len = try loadMessage(a, &game.message);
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
                .text = .{ .style = "title", .str = .{ .literal = std.mem.trim(u8, game.message[0..len], "\n") } },
            } }},
            .textures = &.{},
        }, "Title", game.text.apiEngine());
        game.cache = .init(a);
    }

    pub fn event(_: *Game, ctx: *host.app.Context, e: host.app.Event) !void {
        if (e == .back) ctx.stop = true;
    }

    pub fn tick(_: *Game, _: *host.app.Context, _: f32) !void {}

    pub fn frame(game: *Game, ctx: *host.app.Context, _: f32) !void {
        _ = try ui.layout.ensure(&game.tree, ctx.metrics.apply(&game.tree));
        const display = try game.cache.get(&game.tree);
        _ = game.drawer.present(ctx.window, .{
            .ui_commands = display.list.commands,
            .ui_mask_table = display.list.mask_table,
            .text = .{ .engine = game.text.apiEngine(), .uploads = game.text.takeUploads() },
        }) catch |failure| switch (failure) {
            error.SwapchainUnavailable => return,
            else => return failure,
        };
    }

    pub fn quit(game: *Game, _: *host.app.Context) void {
        game.cache.deinit();
        game.tree.deinit();
        game.text.deinit();
        game.drawer.deinit();
    }
};
