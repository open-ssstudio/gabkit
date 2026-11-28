//! Optional development services. Attach after registering the game's settings.
const std = @import("std");
const host = @import("../../root.zig");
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

    pub fn addTunables(dev: *Dev, comptime group: []const u8, settings: anytype) !void {
        try dev.registry.addTunables(group, settings);
    }

    pub fn attach(dev: *Dev, ctx: *host.app.Context) void {
        std.debug.assert(ctx.dev == null);
        ctx.dev = dev;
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
};
