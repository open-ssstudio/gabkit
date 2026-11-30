//! The render plugin: owns the `gpu.Drawer` and the fixed storage `Frame` draws into, and presents the frame after
//! the game's `draw`. It does nothing without a host window.
const std = @import("std");
const host = @import("../../root.zig");
const sdl = host.sdl;
const gpu = host.gpu;
const Ctx = @import("app.zig").Ctx;
const Frame = @import("frame.zig").Frame;

pub const name = "render";
/// Draw commands per frame, under the UI and over it. A frame that needs more fails with `error.CapacityExceeded`.
pub const world_capacity = 4096;
pub const overlay_capacity = 2560;

/// Transient: `start` rebuilds the drawer and its buffers.
pub const transient = true;

pub const State = struct {
    /// The drawer uses the libc allocator, like every host game: its per-frame work is allocation-free once warm,
    /// and the game allocator's accounting would report its one-time growth as a violation.
    drawer: ?gpu.Drawer = null,
    below: []gpu.World = &.{},
    above: []gpu.World = &.{},
};

pub fn start(s: *State, ctx: *Ctx) !void {
    const hc = ctx.host orelse return;
    const gpa = ctx.app.gpa;
    s.below = try gpa.alloc(gpu.World, world_capacity);
    errdefer gpa.free(s.below);
    s.above = try gpa.alloc(gpu.World, overlay_capacity);
    errdefer gpa.free(s.above);
    s.drawer = try gpu.Drawer.init(std.heap.c_allocator, hc.device, .{});
}

pub fn deinit(s: *State, ctx: *Ctx) void {
    if (s.drawer) |*drawer| drawer.deinit();
    s.drawer = null;
    ctx.app.gpa.free(s.below);
    ctx.app.gpa.free(s.above);
    s.below = &.{};
    s.above = &.{};
}

/// Binds the buffers first, so every later `draw` hook and the game's can push into them.
pub fn draw(s: *State, f: *Frame) !void {
    f.below = .{ .buf = s.below };
    f.above = .{ .buf = s.above };
}

pub fn present(s: *State, f: *Frame) !void {
    const hc = f.ctx.host orelse return;
    const drawer = &(s.drawer orelse return);
    const display: gpu.Frame = .{
        .below_ui = f.below.slice(),
        .above_ui = f.above.slice(),
        .ui_commands = if (f.ui) |ui| ui.commands else &.{},
        .ui_mask_table = if (f.ui) |ui| ui.mask_table else &.{},
        .ui_canvas_scale = if (f.ui) |ui| ui.canvas_scale else 1,
        .text = if (f.ui) |ui| ui.text else null,
        .clear = f.clear,
    };
    _ = drawer.present(hc.window, display) catch |failure| switch (failure) {
        error.SwapchainUnavailable => return,
        error.AtlasCapacity => {
            sdl.SDL_Log("%s", sdl.SDL_GetError());
            f.ctx.quit();
            return;
        },
        else => return failure,
    };
    host.agent.captureFrame(hc, drawer, display);
}
