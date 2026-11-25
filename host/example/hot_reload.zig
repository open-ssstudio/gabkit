//! Asset hot reload: a texture, a sprite sheet with its animation, a clip, a music stream, a config value and a loc string
//! from one baked pack, kept current while the game runs (docs/assets.md "Hot reload (A3)"). Edit anything under the asset
//! root and the window, the sound and the numbers follow within a second; `gk-ctl push` does the same on a device.
//! Usage: host-hot-reload-example ASSET_SRC OUT BAKER UI_DIR [--push-only] [--gk-... flags]
//! `tests/hot_reload.zig` drives it. The pack is baked by `gk-asset-bake` (BAKER) into OUT; --push-only never watches
//! the sources and waits for a pushed pack instead.
const std = @import("std");
const host = @import("gk_host");
const gk_anim = @import("gk_anim");
const gk_loc = @import("gk_loc");
const gk_assets = @import("gk_assets");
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

/// The one constant the example reads: `{ "Speed": N }` bakes to a GKCN blob whose only value is an i32 at offset 40
/// (docs/formats/config-blob.md). A game uses the `Constants.load` the baker generates for its own shape the same way.
const Speed = struct {
    value: i32,

    pub fn load(bytes: []const u8) !Speed {
        if (bytes.len < 44 or !std.mem.eql(u8, bytes[0..4], "GKCN")) return error.BadConstants;
        return .{ .value = std.mem.readInt(i32, bytes[40..44], .little) };
    }
};

const Game = struct {
    pub const config: host.app.Config = .{ .title = "GabKit asset hot reload example", .width = 360, .height = 640 };
    const a = std.heap.c_allocator;
    const Sheet = host.asset_reload.SheetSlot(gk_anim.SpriteSet);
    const Bridge = ui.LocBridge(gk_loc.Catalog);

    drawer: gpu.Drawer,
    engine: host.text.Engine,
    mixer: *host.audio.Mixer,
    assets: host.asset_reload.Reload,
    ui_reload: host.ui_reload.Reload,
    screen: ui.Screen,
    /// Localizes the screen's `.str = .{ .key = ... }` nodes. A reloaded catalog does not reach it by itself: `onReload`
    /// tells it to switch to the (refreshed) catalog slot.
    bridge: Bridge,
    hero: *host.asset_reload.TextureSlot,
    sheet: *Sheet,
    speed: *Speed,
    catalog: *gk_loc.Catalog,
    clip: host.audio.ClipId,
    music: *host.asset_reload.MusicSlot,
    shown_generation: u32 = 0,
    frames: u32 = 0,
    reloads_seen: u32 = 0,

    pub fn init(game: *Game, ctx: *host.app.Context, args: [][*c]u8) !void {
        if (args.len < 5) return error.Usage;
        const src = std.mem.span(args[1]);
        const out = std.mem.span(args[2]);
        const baker = std.mem.span(args[3]);
        const ui_dir = std.mem.span(args[4]);
        const push_only = args.len > 5 and std.mem.eql(u8, std.mem.span(args[5]), "--push-only");

        game.drawer = try gpu.Drawer.init(a, ctx.device, .{});
        errdefer game.drawer.deinit();
        game.engine = try host.text.Engine.init(a, .failing, .{});
        errdefer game.engine.deinit();
        _ = try game.engine.addStyle(.{ .name = "ui", .fonts = host.text.bundled_fonts[0..1], .size = 28 });
        game.mixer = try host.audio.Mixer.init(a, .{ .clips = 4, .voices = 4, .streams = 3 });
        errdefer game.mixer.deinit();

        game.frames = 0;
        game.reloads_seen = 0;
        game.assets = try .init(a, .{
            .io = process_io,
            .source = if (push_only) null else src,
            .baker = if (push_only) null else baker,
            .out = out,
            .drawer = &game.drawer,
            .mixer = game.mixer,
            .on_reload = onReload,
            .userdata = game,
        });
        errdefer game.assets.deinit();
        const A = &game.assets;
        game.hero = try A.watchTexture(gk_assets.idOfPath("hero.png"));
        game.sheet = try A.watchSpriteSheet(gk_anim.SpriteSet, gk_assets.idOfPath("walker.sprites"), false, .{});
        game.speed = try A.watchBlob(Speed, gk_assets.idOfPath("speed.constants.json"), .config_constants);
        game.catalog = try A.watchBlob(gk_loc.Catalog, gk_assets.localeId(gk_assets.idOfPath("hud.loc"), "en"), .loc_blob);
        game.clip = try A.watchClip(gk_assets.idOfPath("click.ogg"), .{});
        game.music = try A.watchMusic(gk_assets.idOfPath("music.ogg"), .{ .loop = true });
        // The device starts paused; the audio thread applies reloads only while it runs.
        try game.mixer.@"resume"();
        _ = try game.mixer.play(game.clip, .{ .loop = true });
        _ = try game.mixer.playStream(game.music.stream, 0);

        game.ui_reload = try .init(a, process_io, .{ .dir = ui_dir });
        errdefer game.ui_reload.deinit();
        const options: ui.host.Options = .{ .pixels = ctx.metrics.pixels, .engine = game.engine.apiEngine() };
        try game.ui_reload.createScreen(ctx, a, null, &game.screen, "Hot", options, rebind, game);
        errdefer {
            game.ui_reload.removeScreen(ctx, &game.screen);
            game.screen.deinit();
        }
        try game.bind(&game.screen);
        // The names the fixture's markup uses (`<style=info>`, `<icon=gold/>`); without them those entries are rejected.
        game.bridge = try Bridge.init(a, game.catalog, "en", false, .{
            .styles = &.{.{ .name = "info", .value = 0 }},
            .icons = &.{.{ .name = "gold", .value = .{ .id = 0 } }},
        });
        errdefer game.bridge.deinit();
        try game.bridge.attach(&game.screen);
        A.attachUi(&game.ui_reload);
        try A.attachAgent(&ctx.agent);
        try ctx.agent.registerQuery("hot", game, queryHot);
        game.shown_generation = std.math.maxInt(u32);
    }

    fn bind(_: *Game, screen: *ui.Screen) !void {
        try screen.node(screen.runtime.find("Speed").?).reserveText(32, null);
    }

    fn rebind(userdata: ?*anyopaque, screen: *ui.Screen, _: *const host.ui_reload.Report) !void {
        const game: *Game = @ptrCast(@alignCast(userdata));
        try game.bind(screen);
        game.shown_generation = std.math.maxInt(u32);
    }

    fn onReload(userdata: ?*anyopaque, report: *const host.asset_reload.Report) void {
        const game: *Game = @ptrCast(@alignCast(userdata));
        game.reloads_seen = report.generation;
        // The slot already holds the new catalog; the bridge re-localizes every attached screen from it.
        game.bridge.switchTo(game.catalog, "en", false) catch |err| std.log.warn("loc bridge: {s}", .{@errorName(err)});
        std.debug.print("assets reloaded: generation {d}, {d} ids changed, {d} watched reloaded, {d} failed\n", .{ report.generation, report.changes.len, report.reloaded, report.failed });
    }

    fn queryHot(userdata: ?*anyopaque, w: *std.Io.Writer) anyerror!void {
        const game: *Game = @ptrCast(@alignCast(userdata));
        const t = game.hero.texture;
        try w.print("{{\"speed\":{d},\"title\":", .{game.speed.value});
        try std.json.Stringify.encodeJsonString(game.catalog.plain(game.catalog.find("UI.title") orelse return error.NoTitle), .{}, w);
        try w.print(",\"hero_w\":{d},\"hero_h\":{d},\"sheet_regions\":{d},\"frames\":{d}}}", .{ t.width, t.height, game.sheet.sheet.region_count, game.frames });
    }

    fn showText(game: *Game) !void {
        var buf: [64]u8 = undefined;
        const speed = game.screen.node(game.screen.runtime.find("Speed").?);
        try speed.set(.text, .{ .literal = try std.fmt.bufPrint(&buf, "{d}", .{game.speed.value}) });
    }

    pub fn event(_: *Game, ctx: *host.app.Context, e: host.app.Event) !void {
        switch (e) {
            .back => ctx.stop = true,
            else => {},
        }
    }

    pub fn tick(game: *Game, _: *host.app.Context, dt: f32) !void {
        _ = game.assets.tick(dt);
        game.frames += 1;
        if (game.shown_generation != game.assets.generation) {
            try game.showText();
            game.shown_generation = game.assets.generation;
        }
    }

    pub fn frame(game: *Game, ctx: *host.app.Context, _: f32) !void {
        game.screen.view = ctx.metrics.apply(&game.screen.runtime);
        const painted = try game.screen.frame();
        const w = ctx.metrics.pixels[0];
        const h = ctx.metrics.pixels[1];

        // The texture: a square left of centre, from the baked size (a reload that changes the size updates the slot).
        const hero = game.hero.texture;
        const tex_w: f32 = @floatFromInt(@max(hero.width, 1));
        const tex_h: f32 = @floatFromInt(@max(hero.height, 1));
        const world = [_]gpu.World{.{ .sprite = .{
            .texture = hero.texture,
            .src = .{ .x = 0, .y = 0, .w = tex_w, .h = tex_h },
            .dst = .{ .x = 0.05 * w, .y = 0.35 * h, .w = 0.4 * w, .h = 0.4 * w },
            .tint = .{ .r = 255, .g = 255, .b = 255, .a = 255 },
        } }};

        // The sheet: every region of the set in a row at 0.4 h, and the walk clip's current frame below it.
        var instances: [9]gpu.SpriteInstance = undefined;
        const set = game.sheet.set;
        const cell = 0.1 * w / 16.0;
        var n: usize = 0;
        for (0..@min(set.regions.len, 8)) |i| {
            instances[n] = .{ .x = (0.55 + 0.12 * @as(f32, @floatFromInt(i))) * w / cell, .y = 0.4 * h / cell, .scale = 1, .region = @intCast(i) };
            n += 1;
        }
        const clip = set.clips[0];
        const step = (game.frames / 20) % @max(clip.frame_count, 1);
        instances[n] = .{ .x = 0.7 * w / cell, .y = 0.5 * h / cell, .scale = 1, .region = set.frames[clip.first_frame + step].region };
        n += 1;

        const layers = [_]gpu.Layer{
            .{ .world = &world },
            .{ .sprites = .{ .sheet = game.sheet.sheet, .instances = instances[0..n], .scale = cell } },
            .{ .ui = .{ .commands = painted.list.commands, .mask_table = painted.list.mask_table, .canvas_scale = painted.canvas_scale } },
        };
        const failed = game.assets.diagnostic() != null or game.ui_reload.diagnostic() != null;
        const display: gpu.Frame = .{
            .layers = &layers,
            .text = .{ .engine = game.engine.apiEngine(), .uploads = painted.uploads },
            .clear = if (failed) .{ .r = 90, .g = 24, .b = 24, .a = 255 } else .{ .r = 24, .g = 24, .b = 36, .a = 255 },
        };
        _ = game.drawer.present(ctx.window, display) catch |failure| switch (failure) {
            error.SwapchainUnavailable => return,
            else => return failure,
        };
        host.agent.captureFrame(ctx, &game.drawer, display);
    }

    pub fn quit(game: *Game, ctx: *host.app.Context) void {
        game.bridge.deinit(); // before the screen it localizes
        game.ui_reload.removeScreen(ctx, &game.screen);
        game.screen.deinit();
        game.ui_reload.deinit();
        game.assets.deinit();
        game.mixer.deinit();
        game.engine.deinit();
        game.drawer.deinit();
    }
};
