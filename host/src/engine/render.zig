//! The render plugin: owns the `gpu.Drawer` and presents the frame after the game's `draw`. The frame's storage is the
//! Loop's (`Frame.display()` composes it), so a game can replace this plugin (`app.replace(engine.render, Mine)`) and
//! the other plugins still draw. It does nothing without a host window.
const std = @import("std");
const host = @import("../../root.zig");
const sdl = host.sdl;
const gpu = host.gpu;
const Ctx = @import("app.zig").Ctx;
const hostOf = @import("app.zig").hostOf;
const appOf = @import("app.zig").appOf;
const Frame = @import("frame.zig").Frame;

pub const name = "render";

/// Transient: `start` rebuilds the drawer.
pub const transient = true;

pub const State = struct {
    /// The drawer uses libc through a counting view tagged "render": its per-frame work is allocation-free once warm,
    /// and a script's `allocs` budget sees any growth.
    counting: host.profiler.CountingAllocator = .{ .backing = std.heap.c_allocator, .tag = "render" },
    drawer: ?gpu.Drawer = null,
};

/// The options `start` gives `Drawer.init`: the game's `Config.render`.
pub fn options(ctx: *const Ctx) gpu.Options {
    return appOf(ctx).render_options;
}

pub fn start(s: *State, ctx: *Ctx) !void {
    const hc = hostOf(ctx) orelse return;
    s.drawer = try gpu.Drawer.init(s.counting.allocator(), hc.device, options(ctx));
}

pub fn deinit(s: *State, _: *Ctx) void {
    if (s.drawer) |*drawer| drawer.deinit();
    s.drawer = null;
}

pub fn present(s: *State, f: *Frame) !void {
    const hc = hostOf(f.ctx) orelse return;
    const drawer = &(s.drawer orelse return);
    const display = f.display();
    _ = drawer.present(hc.window, display) catch |failure| switch (failure) {
        error.SwapchainUnavailable => return,
        error.AtlasCapacity => {
            sdl.SDL_Log("%s", sdl.SDL_GetError());
            @import("app.zig").quit(f.ctx);
            return;
        },
        else => return failure,
    };
    host.agent.captureFrame(hc, drawer, display);
}
