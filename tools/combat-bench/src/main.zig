//! sunward: `bench` (the timed GPU gate), `relay` and `siege` (the two battles in a window).
const std = @import("std");
const host = @import("gk_host");
const sdl = host.sdl;
const rules = @import("combat.zig");
const render = @import("render.zig");
const replay = @import("replay.zig");
const panel = @import("panel.zig");
const siege_view = @import("siege_view.zig");
const Scene = @import("scene.zig").Scene;

const usage = "usage: sunward bench [--record | --no-gate] [--shot-dir DIR] | relay | siege\n";

var window_init: std.process.Init = undefined;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 2) {
        std.debug.print(usage, .{});
        return error.InvalidArguments;
    }
    if (std.mem.eql(u8, args[1], "bench")) return @import("bench.zig").main(init, args[2..]);
    window_init = init;
    // The host's own `--gk-*` agent flags follow the mode.
    const argv = try arena.allocSentinel([*c]u8, args.len - 1, null);
    argv[0] = @constCast(args[0].ptr);
    for (args[2..], argv[1..]) |arg, *slot| slot.* = @constCast(arg.ptr);
    const argc: c_int = @intCast(args.len - 1);
    const rc = if (std.mem.eql(u8, args[1], "relay"))
        host.app.Callbacks(Window(.relay)).run(argc, argv.ptr)
    else if (std.mem.eql(u8, args[1], "siege"))
        host.app.Callbacks(Window(.siege)).run(argc, argv.ptr)
    else {
        std.debug.print(usage, .{});
        return error.InvalidArguments;
    };
    if (rc != 0) return error.WindowFailed;
}

const Kind = replay.Kind;

fn Window(comptime kind: Kind) type {
    return struct {
        pub const config: host.app.Config = .{
            .title = if (kind == .relay) "Sunward Relay" else "Sunward Relay: Siege",
            .width = 600,
            .height = 960,
            .hz = 60,
        };

        const Self = @This();
        renderer: *render.Renderer,
        rig: *replay.Rig,
        scene: Scene = .{},
        session: siege_view.Session = undefined,

        pub fn init(w: *Self, ctx: *host.app.Context, _: [][*c]u8) !void {
            const a = window_init.gpa;
            w.renderer = try render.Renderer.onDevice(a, window_init.io, ctx.device);
            errdefer w.renderer.deinit();
            w.rig = try replay.Rig.create(a, window_init.io, w.renderer, kind);
            w.scene = .{};
            w.session = siege_view.Session.init();
        }

        pub fn event(w: *Self, ctx: *host.app.Context, e: host.app.Event) !void {
            switch (e) {
                .back => ctx.stop = true,
                .pointer_down => |p| {
                    const at = render.Fit.of(ctx.metrics.pixels).canvas(p.x, p.y);
                    w.input(.{ .press = at });
                },
                .sdl => |ev| {
                    if (ev.type != sdl.SDL_EVENT_KEY_DOWN or ev.key.repeat) return;
                    switch (ev.key.key) {
                        sdl.SDLK_ESCAPE => ctx.stop = true,
                        sdl.SDLK_SPACE, sdl.SDLK_RETURN => w.input(.primary),
                        sdl.SDLK_R => w.input(.reset),
                        else => {},
                    }
                },
                else => {},
            }
        }

        fn input(w: *Self, event_: panel.Input) void {
            switch (kind) {
                .relay => w.rig.hud.input(&w.scene, event_),
                .siege => w.rig.siege.input(&w.session, event_),
            }
        }

        pub fn tick(w: *Self, _: *host.app.Context, _: f32) !void {
            switch (kind) {
                .relay => w.scene.advance(),
                .siege => w.session.advance(),
            }
        }

        pub fn frame(w: *Self, ctx: *host.app.Context, _: f32) !void {
            const frame_ = switch (kind) {
                .relay => try w.rig.hud.frame(&w.scene, &w.rig.draw),
                .siege => try w.rig.siege.frame(&w.session, &w.rig.draw),
            };
            w.renderer.present(ctx.window, ctx.metrics.pixels, frame_) catch |failure| {
                if (failure == error.SwapchainUnavailable) return;
                return failure;
            };
        }

        pub fn quit(w: *Self, _: *host.app.Context) void {
            if (w.renderer.live) |*live| live.drawer.wait() catch {};
            w.rig.destroy();
            w.renderer.deinit();
        }
    };
}
