//! UI hot reload glue for SDL hosts (docs/host.md "UI hot reload"). A thin layer over `ui.HotReload`: it registers a
//! screen with both the reloader and the agent control, and ticks the reloader once per frame.
//!
//! Compiled in only when the host is built with `-Dui-hot-reload` (default on for Debug, off otherwise). Guard the use
//! with `if (comptime host.ui_reload.enabled)`; naming `Reload` in a build without the option is a compile error.
const std = @import("std");
const host = @import("../root.zig");
const ui = host.ui;

pub const enabled = @import("host_options").ui_hot_reload;

pub const Options = ui.reload.Options;
pub const Report = ui.reload.Report;
pub const Callback = ui.reload.Callback;
pub const Outcome = ui.reload.Outcome;

pub const Reload = if (enabled) Impl else @compileError("UI hot reload is disabled; build the host with -Dui-hot-reload=true (the default for Debug)");

const Impl = struct {
    inner: ui.HotReload,

    /// Bakes the sources now; take the project from `project()` instead of the embedded blob. A failed bake prints its
    /// diagnostics to stderr and returns `error.BakeFailed`.
    pub fn init(gpa: std.mem.Allocator, io: std.Io, options: Options) !Impl {
        var buffer: [1024]u8 = undefined;
        var err = std.Io.File.stderr().writerStreaming(io, &buffer);
        defer err.interface.flush() catch {};
        return .{ .inner = try .init(gpa, io, options, &err.interface) };
    }

    pub fn deinit(r: *Impl) void {
        r.inner.deinit();
    }

    pub fn project(r: *const Impl) *const ui.Project {
        return r.inner.project();
    }

    /// Text of the last failed reload, or null. Draw it as an overlay if you like; it is also logged.
    pub fn diagnostic(r: *const Impl) ?[]const u8 {
        return r.inner.diagnostic();
    }

    /// Registers a screen made by hand from `project()` (document `doc`, created with `options`) with the reloader, and with the agent control as
    /// `agent_name`. A reload swaps `screen.*` in place, so the agent keeps addressing the same pointer.
    pub fn addScreen(r: *Impl, ctx: *host.app.Context, agent_name: ?[]const u8, screen: *ui.Screen, doc: []const u8, options: ui.host.Options, callback: ?Callback, userdata: ?*anyopaque) !void {
        try r.inner.add(screen, doc, options, callback, userdata);
        errdefer r.inner.remove(screen);
        try ctx.agent.addScreen(agent_name, screen);
    }

    /// Creates `screen` from the current project and registers it with the reloader and the agent control in one step, so
    /// no screen can outlive a swap unregistered. Prefer it to `project().create` plus `addScreen`.
    pub fn createScreen(r: *Impl, ctx: *host.app.Context, a: std.mem.Allocator, agent_name: ?[]const u8, screen: *ui.Screen, doc: []const u8, options: ui.host.Options, callback: ?Callback, userdata: ?*anyopaque) !void {
        try r.inner.create(a, screen, doc, options, callback, userdata);
        errdefer {
            r.inner.remove(screen);
            screen.deinit();
        }
        try ctx.agent.addScreen(agent_name, screen);
    }

    pub fn removeScreen(r: *Impl, ctx: *host.app.Context, screen: *ui.Screen) void {
        ctx.agent.removeScreen(screen);
        r.inner.remove(screen);
    }

    /// Call from the game's `tick` with its `dt` in seconds. Looks at the files about once a second. The swapped screens
    /// keep their view; the callback registered in `addScreen` re-binds what the game holds.
    pub fn tick(r: *Impl, dt: f32) Outcome {
        return r.inner.update(dt);
    }
};
