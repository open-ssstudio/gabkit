//! The live-restart test game (`tests/live_restart.zig`), built twice from this file. Version 2's World adds `added`,
//! drops `removed`, turns `kind` from a u32 into an enum the old value cannot convert to, and adds a field to every unit,
//! so the restore migrates every row. It prints what the driver checks on stderr.
const std = @import("std");
const gk_host = @import("gk_host");
const engine = gk_host.engine;
const options = @import("live_options");

pub const panic = gk_host.crash.panic;
pub const config: engine.Config = .{ .title = "live restart test", .width = 320, .height = 240, .hz = 60 };

const v1 = options.version == 1;

const Unit = if (v1) struct { x: u32 = 0, y: u32 = 0 } else struct { x: u32 = 0, y: u32 = 0, z: u16 = 3 };

pub const World = if (v1) struct {
    counter: u64 = 0,
    kept: u32 = 0,
    removed: u32 = 0,
    kind: u32 = 0,
    units: [options.entities]Unit = @splat(.{}),
} else struct {
    counter: u64 = 0,
    kept: u32 = 0,
    added: u16 = 9,
    kind: enum(u8) { a, b } = .b,
    units: [options.entities]Unit = @splat(.{}),
};

var first_tick = true;
var first_frame = true;
/// The watcher's build this process was launched for (`GK_DEV_BUILD`).
var build: []const u8 = "?";

pub fn main(init: std.process.Init) !void {
    build = init.environ_map.get("GK_DEV_BUILD") orelse "?";
    return engine.main(@This(), init);
}

pub fn start(world: *World, ctx: *engine.Ctx) !void {
    _ = ctx;
    std.debug.print("live v{d} start\n", .{options.version});
    world.kept = if (v1) 42 else 1;
    if (v1) {
        world.removed = 5;
        world.kind = 7;
    }
    for (&world.units, 0..) |*u, i| u.* = .{ .x = @intCast(i), .y = @intCast(i * 2) };
}

pub fn tick(world: *World, ctx: *engine.Ctx) !void {
    if (!v1 and first_tick) {
        first_tick = false;
        var units_ok = true;
        for (world.units, 0..) |u, i| units_ok = units_ok and u.x == i and u.y == i * 2 and u.z == 3;
        std.debug.print("live v2 first tick build={s} ticks={d} counter={d} kept={d} added={d} kind={t} units={s}\n", .{ build, ctx.ticks, world.counter, world.kept, world.added, world.kind, if (units_ok) "ok" else "bad" });
    }
    world.counter += 1;
    if (v1 and world.counter == 30) std.debug.print("live v1 tick 30\n", .{});
}

pub fn frame(world: *World, ctx: *engine.Ctx) !void {
    _ = world;
    _ = ctx;
    if (v1 or !first_frame) return;
    first_frame = false;
    const now = std.Io.Clock.real.now(std.Io.Threaded.global_single_threaded.io()).nanoseconds;
    std.debug.print("live v2 first frame build={s} real_ns={d}\n", .{ build, now });
}
