//! Optional development services. Attach after registering the game's settings.
const std = @import("std");
const host = @import("../../root.zig");
const Panel = @import("panel.zig").Panel;
const Time = @import("../dev_time.zig").Time;
const sdl = host.sdl;
const Watch = @import("../file_watch.zig").Watch;
pub const tune = @import("tune.zig");
const overrides = @import("overrides.zig");

pub const enabled = @import("host_options").agent_control;
const io = std.Io.Threaded.global_single_threaded.io();
const dir = std.Io.Dir.cwd();

pub const Dev = if (enabled) struct {
    registry: tune.Registry = .{},
    watch: ?Watch = null,
    path: []const u8 = overrides.default_path,
    explicit_path: bool = false,
    panel: ?*Panel = null,
    panel_open: bool = false,
    panel_was_open: bool = false,
    time: Time = .init(0),

    pub fn addTunables(dev: *Dev, comptime group: []const u8, settings: anytype) !void {
        try dev.registry.addTunables(group, settings);
    }

    pub fn attach(dev: *Dev, ctx: *host.app.Context) void {
        std.debug.assert(ctx.dev == null);
        ctx.dev = dev;
        ctx.hover_and_wheel = true;
        dev.time = .init(ctx.origin);
        dev.path = ctx.tune_file orelse overrides.default_path;
        dev.explicit_path = ctx.tune_file != null;
    }

    pub fn firstBoundary(dev: *Dev) void {
        // Take the signature before reading, so a concurrent replacement is noticed on the next poll.
        dev.watch = .initIn(io, dir, dev.path);
        dev.reload();
        dev.apply();
    }

    fn reload(dev: *Dev) void {
        overrides.loadFile(&dev.registry, dir, io, dev.path, .{}) catch |err| {
            if (err != error.FileNotFound or dev.explicit_path)
                std.log.scoped(.tune).warn("{s}: {s}", .{ dev.path, @errorName(err) });
        };
    }

    pub fn pollOverrides(dev: *Dev, now: u64) void {
        if (dev.watch) |*watch| {
            if (watch.poll(io, now)) dev.reload();
        }
    }

    pub fn apply(dev: *Dev) void {
        _ = dev.registry.apply();
    }

    pub fn timeFor(dev: *Dev, ctx: *host.app.Context) *Time {
        return ctx.agent.liveTime() orelse &dev.time;
    }

    pub fn consume(dev: *Dev, ctx: *host.app.Context, e: host.app.Event) !bool {
        switch (e) {
            .sdl => |raw| if (raw.type == sdl.SDL_EVENT_KEY_DOWN or raw.type == sdl.SDL_EVENT_KEY_UP) {
                if (raw.key.key == sdl.SDLK_F1) {
                    if (raw.type == sdl.SDL_EVENT_KEY_DOWN and !raw.key.repeat) dev.panel_open = !dev.panel_open;
                    return true;
                }
                if (dev.panel_open and raw.key.key == sdl.SDLK_S and raw.key.mod & sdl.SDL_KMOD_CTRL != 0) {
                    if (raw.type == sdl.SDL_EVENT_KEY_DOWN and !raw.key.repeat) {
                        if (dev.panel) |p| p.want_save = true;
                    }
                    return true;
                }
            },
            else => {},
        }
        if (dev.panel) |panel| return panel.consume(dev, ctx, e);
        return false;
    }

    pub fn boundary(dev: *Dev, ctx: *host.app.Context, dt: f32) !void {
        dev.apply();
        if (dev.panel_open) {
            if (dev.panel == null) dev.panel = try Panel.create(ctx);
            try dev.panel.?.update(dev, ctx, dt);
        } else if (dev.panel_was_open) {
            try dev.panel.?.close(ctx);
        }
        dev.panel_was_open = dev.panel_open;
    }

    /// Append the layer after the game's UI. The host prepared its contents before entering the game callbacks.
    pub fn frame(dev: *Dev, ctx: *const host.app.Context) ?host.gpu.Layer {
        if (!dev.panel_open) return null;
        if (dev.panel) |p| if (p.painted) return p.layer(ctx);
        return null;
    }

    pub fn deinit(dev: *Dev) void {
        if (dev.panel) |panel| panel.destroy();
        dev.panel = null;
    }

    pub fn save(dev: *Dev) !void {
        try overrides.save(&dev.registry, dir, io, dev.path, .json);
        if (dev.watch) |*watch| watch.refresh(io);
    }

    pub fn exportDiff(dev: *const Dev, path: []const u8) !void {
        try overrides.save(&dev.registry, dir, io, path, .diff);
    }
} else struct {
    pub fn addTunables(_: *Dev, comptime _: []const u8, _: anytype) !void {}
    pub fn attach(_: *Dev, _: *host.app.Context) void {}
    pub inline fn frame(_: *Dev, _: *const host.app.Context) ?host.gpu.Layer {
        return null;
    }
};
