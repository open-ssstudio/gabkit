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
const hostlog = @import("../log.zig");
const shader_reload = host.shader_reload;

pub const name = "render";

/// Transient: `start` rebuilds the drawer.
pub const transient = true;

pub const State = struct {
    /// The drawer uses libc through a counting view tagged "render": its per-frame work is allocation-free once warm,
    /// and a script's `allocs` budget sees any growth.
    counting: host.profiler.CountingAllocator = .{ .backing = std.heap.c_allocator, .tag = "render" },
    drawer: ?gpu.Drawer = null,
    /// `low_memory` releases the drawer's grown frame buffers (`Drawer.trim`); the next frame makes what it needs again.
    trim_on_low_memory: bool = true,
    /// Live builds only (`shader_reload.enabled`): the shader reloader of this drawer, started with the drawer and driven by the host at
    /// every frame boundary. It already watches every registered material that knows its source (`addMaterialShader` records it), so
    /// a game needs no code for those. For a game's own post effect call `ctx.get(engine.render).?.shaders.watchPipes(&pipes, source)`
    /// where the effect is set up, and `.shaders.watchBuiltins(.{ .post = true })` to edit GabKit's own. An engine game never creates its own
    /// `Reload` (there is one per process, and the host drives this one). **Before a game frees pipes it watched** (an effect it drops while
    /// running) it calls `shaders.unwatchPipes(&pipes)`: the reloader writes to them. At shutdown the loop does it for the game, before its
    /// `quit`, with `unwatchPipes` below. Inert until `start` and in a build without a window.
    shaders: if (shader_reload.enabled) shader_reload.Reload else void = if (shader_reload.enabled) shader_reload.Reload.dormant() else {},
};

/// The options `start` gives `Drawer.init`: the game's `Config.render`.
pub fn options(ctx: *const Ctx) gpu.Options {
    return appOf(ctx).render_options;
}

pub fn start(s: *State, ctx: *Ctx) !void {
    const hc = hostOf(ctx) orelse return;
    // The engine's drawer presents the game's frames: the one drawer whose frames the GPU pass timing follows.
    var drawer_options = options(ctx);
    drawer_options.gpu_timing = true;
    s.drawer = try gpu.Drawer.init(s.counting.allocator(), hc.device, drawer_options);
    if (comptime shader_reload.enabled) {
        s.shaders.deinit();
        s.shaders = shader_reload.Reload.dormant();
        s.shaders = try shader_reload.Reload.init(std.heap.c_allocator, .{ .drawer = &s.drawer.?, .watch_registered = true });
        s.shaders.driveFromHost();
        // A full query table only costs `get shaders`: the reloader still works.
        s.shaders.attachAgent(&hc.agent) catch hostlog.line(.warn, "engine: `get shaders` is not available: the agent's query table is full", .{});
    }
}

/// Stops watching every effect's pipes (live builds). The loop calls it at teardown before the game's `quit`, which may free the effects.
pub fn unwatchPipes(s: *State) void {
    if (comptime shader_reload.enabled) s.shaders.unwatchAllPipes();
}

pub fn event(s: *State, ctx: *Ctx, ev: host.app.Event) void {
    if (ev != .low_memory or !s.trim_on_low_memory or appOf(ctx).past) return;
    const drawer = &(s.drawer orelse return);
    const freed = drawer.trim();
    if (freed != 0) hostlog.line(.info, "engine: low memory: the drawer released %d KiB", .{@as(c_int, @intCast(freed / 1024))});
}

pub fn deinit(s: *State, _: *Ctx) void {
    if (comptime shader_reload.enabled) {
        s.shaders.deinit();
        s.shaders = shader_reload.Reload.dormant();
    }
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
            hostlog.line(.warn, "%s", .{sdl.SDL_GetError()});
            @import("app.zig").quit(f.ctx);
            return;
        },
        else => return failure,
    };
    host.agent.captureFrame(hc, drawer, display);
}
