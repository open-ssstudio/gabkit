//! The ui plugin: owns the text engine and paints the attached GabKit UI screen into the frame. Screens, their
//! input handling and their data stay the game's. It does nothing without a host window.
const std = @import("std");
const host = @import("../../root.zig");
const Ctx = @import("app.zig").Ctx;
const Frame = @import("frame.zig").Frame;

pub const name = "ui";
pub const transient = true;

pub const State = struct {
    /// Add styles with `engine.addStyle`, and pass `engine.apiEngine()` to `Project.create`.
    engine: ?host.text.Engine = null,
    screen: ?*host.ui.Screen = null,

    /// Paints `screen` every frame and lets agent control address it. The screen must outlive the attachment.
    pub fn attach(s: *State, ctx: *Ctx, screen: *host.ui.Screen) !void {
        std.debug.assert(s.screen == null);
        if (ctx.host) |hc| try hc.agent.addScreen(null, screen);
        s.screen = screen;
    }

    pub fn detach(s: *State, ctx: *Ctx) void {
        const screen = s.screen orelse return;
        if (ctx.host) |hc| hc.agent.removeScreen(screen);
        s.screen = null;
    }
};

pub fn start(s: *State, ctx: *Ctx) !void {
    if (ctx.host == null) return;
    s.engine = try host.text.Engine.init(std.heap.c_allocator, .failing, .{});
}

pub fn deinit(s: *State, ctx: *Ctx) void {
    s.detach(ctx);
    if (s.engine) |*engine| engine.deinit();
    s.engine = null;
}

pub fn draw(s: *State, f: *Frame) !void {
    const hc = f.ctx.host orelse return;
    const screen = s.screen orelse return;
    screen.view = hc.metrics.apply(&screen.runtime);
    const painted = try screen.frame();
    f.ui = .{
        .commands = painted.list.commands,
        .mask_table = painted.list.mask_table,
        .canvas_scale = painted.canvas_scale,
        .text = if (s.engine) |*engine| .{ .engine = engine.apiEngine(), .uploads = painted.uploads } else null,
    };
}
