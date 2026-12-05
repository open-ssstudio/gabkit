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
    pub const config: host.app.Config = .{ .title = "GabKit Host", .asset_root = if (builtin.os.tag == .ios) "assets" else "" };
    drawer: gpu.Drawer,
    text: host.text.Engine,
    tree: ui.tree.Tree,
    cache: ui.emit.Cache,
    elapsed: f32 = 0,
    logged_first_frame: bool = false,
    log_resumed_frame: bool = false,
    // Text field smoke: tap the bar near the bottom, type, watch it lift clear of the keyboard.
    focused: bool = false,
    typed: u32 = 0,
    // Two buttons at the top: the left one opens the share sheet, the right one plays the next haptic effect.
    next_effect: u32 = 1,
    // `--smoke` (an iOS launch argument): on its own, play the four haptic effects, raise the keyboard, then open the share sheet, and
    // log what the host saw, so a device run needs no touches (docs/host.md "UIKit calls").
    smoke: bool = false,
    smoke_time: f32 = 0,
    smoke_step: u8 = 0,

    pub fn init(game: *Game, ctx: *host.app.Context, args: [][*c]u8) !void {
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
        game.focused = false;
        game.typed = 0;
        game.smoke = false;
        game.smoke_time = 0;
        game.smoke_step = 0;
        for (args) |arg| {
            if (std.mem.eql(u8, std.mem.span(arg), "--smoke")) game.smoke = true;
        }
    }

    pub fn event(game: *Game, ctx: *host.app.Context, e: host.app.Event) !void {
        if (e == .back) ctx.stop = true;
        switch (e) {
            .pointer_up => |p| if (p.type == .tap) try game.tap(ctx, p.position),
            .keyboard_inset => |px| {
                host.sdl.SDL_Log("GabKit keyboard inset %d px", @as(c_int, @intFromFloat(px)));
                if (game.focused) try game.placeArea(ctx);
            },
            .keyboard_shown => host.sdl.SDL_Log("GabKit keyboard shown"),
            .keyboard_hidden => host.sdl.SDL_Log("GabKit keyboard hidden"),
            .text => |text| {
                game.typed += @intCast(text.len);
                host.sdl.SDL_Log("GabKit text: %.*s", @as(c_int, @intCast(text.len)), text.ptr);
            },
            .key => |k| {
                host.sdl.SDL_Log("GabKit key: %s", @tagName(k.key).ptr);
                switch (k.key) {
                    .backspace => game.typed -|= 1,
                    .enter, .escape => try game.unfocus(ctx),
                    else => {},
                }
            },
            else => {},
        }
        if (builtin.abi.isAndroid() or builtin.os.tag == .ios) switch (e) {
            .background => host.sdl.SDL_Log("GabKit lifecycle .background"),
            .foreground => {
                host.sdl.SDL_Log("GabKit lifecycle .foreground");
                game.log_resumed_frame = game.logged_first_frame;
            },
            else => {},
        };
    }

    /// The field in drawable pixels, lifted so its bottom edge clears the keyboard.
    fn field(ctx: *host.app.Context) struct { x: f32, y: f32, w: f32, h: f32 } {
        const w = ctx.metrics.pixels[0];
        const h = ctx.metrics.pixels[1];
        const height = h * 0.08;
        return .{ .x = w * 0.1, .y = @min(h * 0.85, h - ctx.keyboard_inset - height - h * 0.02), .w = w * 0.8, .h = height };
    }

    fn placeArea(_: *Game, ctx: *host.app.Context) !void {
        const f = field(ctx);
        const sx = ctx.metrics.window[0] / ctx.metrics.pixels[0];
        const sy = ctx.metrics.window[1] / ctx.metrics.pixels[1];
        try ctx.setTextArea(.{ .x = @intFromFloat(f.x * sx), .y = @intFromFloat(f.y * sy), .w = @intFromFloat(f.w * sx), .h = @intFromFloat(f.h * sy) }, 0);
    }

    fn unfocus(game: *Game, ctx: *host.app.Context) !void {
        if (!game.focused) return;
        game.focused = false;
        try ctx.stopText();
    }

    /// The share (`index` 0) and haptic (1) buttons in drawable pixels.
    fn button(ctx: *host.app.Context, index: usize) struct { x: f32, y: f32, w: f32, h: f32 } {
        const w = ctx.metrics.pixels[0];
        const h = ctx.metrics.pixels[1];
        const top = @max(ctx.metrics.safe[1], h * 0.04);
        return .{ .x = w * (0.1 + 0.45 * @as(f32, @floatFromInt(index))), .y = top, .w = w * 0.35, .h = h * 0.07 };
    }

    fn inside(r: anytype, p: host.input.Vec2) bool {
        return p.x >= r.x and p.x <= r.x + r.w and p.y >= r.y and p.y <= r.y + r.h;
    }

    fn tap(game: *Game, ctx: *host.app.Context, p: host.input.Vec2) !void {
        if (inside(button(ctx, 0), p)) {
            host.share.text("GabKit Host", "Shared from the GabKit Host example.") catch |failure| {
                host.sdl.SDL_Log("GabKit share failed: %s", @errorName(failure).ptr);
                return;
            };
            host.sdl.SDL_Log("GabKit share requested");
            return;
        }
        if (inside(button(ctx, 1), p)) {
            host.haptics.play(game.next_effect);
            host.sdl.SDL_Log("GabKit haptic effect %u", game.next_effect);
            game.next_effect = game.next_effect % 4 + 1;
            return;
        }
        const f = field(ctx);
        if (p.x < f.x or p.x > f.x + f.w or p.y < f.y or p.y > f.y + f.h) return game.unfocus(ctx);
        if (game.focused) return;
        game.focused = true;
        const sx = ctx.metrics.window[0] / ctx.metrics.pixels[0];
        const sy = ctx.metrics.window[1] / ctx.metrics.pixels[1];
        try ctx.startTextWith(.{
            .type = .name,
            .capitalization = .words,
            .area = .{ .x = @intFromFloat(f.x * sx), .y = @intFromFloat(f.y * sy), .w = @intFromFloat(f.w * sx), .h = @intFromFloat(f.h * sy) },
        });
    }

    pub fn tick(game: *Game, ctx: *host.app.Context, dt: f32) !void {
        game.elapsed = @mod(game.elapsed + dt, 2 * std.math.pi);
        if (game.smoke) try game.runSmoke(ctx, dt);
    }

    /// One timeline of the device smoke: haptics at 2 to 3.5 s, the keyboard at 6 s (hidden at 12 s), the share sheet at 15 s.
    fn runSmoke(game: *Game, ctx: *host.app.Context, dt: f32) !void {
        game.smoke_time += dt;
        const t = game.smoke_time;
        const step = game.smoke_step;
        if (step < 4 and t > 2 + 0.5 * @as(f32, @floatFromInt(step))) {
            host.haptics.play(step + 1);
            const s = host.haptics.stats();
            host.sdl.SDL_Log("GabKit smoke haptic effect %u requested %u performed %u failed %u", step + 1, s.requested, s.performed, s.failed);
            game.smoke_step += 1;
        } else if (step == 4 and t > 6) {
            game.smoke_step += 1;
            game.tap(ctx, .{ .x = field(ctx).x + 4, .y = field(ctx).y + 4 }) catch |failure| host.sdl.SDL_Log("GabKit smoke keyboard failed: %s", @errorName(failure).ptr);
            host.sdl.SDL_Log("GabKit smoke keyboard asked");
        } else if (step == 5 and t > 9) {
            game.smoke_step += 1;
            const f = field(ctx);
            host.sdl.SDL_Log("GabKit smoke keyboard inset %d px, field top %d of %d px, text active %d", @as(c_int, @intFromFloat(ctx.keyboard_inset)), @as(c_int, @intFromFloat(f.y)), @as(c_int, @intFromFloat(ctx.metrics.pixels[1])), @as(c_int, @intFromBool(host.sdl.SDL_TextInputActive(ctx.window))));
        } else if (step == 6 and t > 12) {
            game.smoke_step += 1;
            try game.unfocus(ctx);
        } else if (step == 7 and t > 15) {
            game.smoke_step += 1;
            host.share.text("GabKit Host", "Shared from the GabKit Host smoke.") catch |failure| {
                host.sdl.SDL_Log("GabKit smoke share failed: %s", @errorName(failure).ptr);
                return;
            };
            host.sdl.SDL_Log("GabKit smoke share requested");
        }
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
        const f = field(ctx);
        const fill: u8 = if (game.focused) 110 else 60;
        const bar: gpu.World = .{ .solid = .{ .dst = .{ .x = f.x, .y = f.y, .w = f.w, .h = f.h }, .tint = .{ .r = fill, .g = fill, .b = 120, .a = 255 } } };
        const typed: gpu.World = .{ .solid = .{
            .dst = .{ .x = f.x, .y = f.y, .w = @min(f.w, 8 * @as(f32, @floatFromInt(game.typed))), .h = f.h },
            .tint = .{ .r = 240, .g = 200, .b = 90, .a = 255 },
        } };
        const share = button(ctx, 0);
        const haptic = button(ctx, 1);
        const below = [_]gpu.World{
            rect,
            bar,
            typed,
            .{ .solid = .{ .dst = .{ .x = share.x, .y = share.y, .w = share.w, .h = share.h }, .tint = .{ .r = 70, .g = 150, .b = 200, .a = 255 } } },
            .{ .solid = .{ .dst = .{ .x = haptic.x, .y = haptic.y, .w = haptic.w, .h = haptic.h }, .tint = .{ .r = 200, .g = 110, .b = 70, .a = 255 } } },
        };
        const drawn: gpu.Frame = .{
            .below_ui = &below,
            .ui_commands = display.list.commands,
            .ui_mask_table = display.list.mask_table,
            .text = .{ .engine = game.text.apiEngine(), .uploads = game.text.takeUploads() },
        };
        _ = game.drawer.present(ctx.window, drawn) catch |failure| switch (failure) {
            error.SwapchainUnavailable => return,
            else => return failure,
        };
        host.agent.captureFrame(ctx, &game.drawer, drawn);
        if (builtin.abi.isAndroid() or builtin.os.tag == .ios) {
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
