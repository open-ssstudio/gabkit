//! The live-restart test game (`tests/live_restart.zig`), built twice from this file. Version 2's World adds `added`,
//! drops `removed`, turns `kind` from a u32 into an enum the old value cannot convert to, and adds a field to every unit,
//! so the restore migrates every row. `drops` is a runtime-capacity list version 1 never starts and version 2's `start`
//! sizes: the image holds it unstarted, so it must be the one `start` made after a restore. In build 4, once the file
//! `LIVE_FAIL` exists, a tick fails with a partial effect (the GKIT-D69 replay; build 5 is the fix), from the tick it was
//! first seen on, so the history's replay of earlier ticks does not fail. Build 4 also changes `added` every tick: the
//! same World type with other behaviour, which the rewind history's hash check across a restart reports (D1). A plugin
//! reads the World in `ready`. It prints what the driver checks on stderr; the first frame is printed by `draw`, which
//! runs while the game waits paused in history after a restart.
const std = @import("std");
const gk_host = @import("gk_host");
const engine = gk_host.engine;
const options = @import("live_options");

pub const panic = gk_host.crash.panic;
pub const config: engine.Config = .{ .title = "live restart test", .width = 320, .height = 240, .hz = 60 };

const v1 = options.version == 1;

const Drop = struct { id: u32 = 0 };

const Unit = if (v1) struct { x: u32 = 0, y: u32 = 0 } else struct { x: u32 = 0, y: u32 = 0, z: u16 = 3 };

const Drops = engine.world.ListOf(Drop, .runtime, .{ .warn = false });

pub const World = if (v1) struct {
    counter: u64 = 0,
    kept: u32 = 0,
    removed: u32 = 0,
    kind: u32 = 0,
    units: [options.entities]Unit = @splat(.{}),
    drops: Drops = .{},
} else struct {
    counter: u64 = 0,
    kept: u32 = 0,
    added: u16 = 9,
    kind: enum(u8) { a, b } = .b,
    units: [options.entities]Unit = @splat(.{}),
    drops: Drops = .{},
};

var first_tick = true;
var first_frame = true;
/// The watcher's build this process was launched for (`GK_DEV_BUILD`).
var build: []const u8 = "?";
/// `LIVE_FAIL`: in build 4, a tick fails once this file exists.
var fail_path: ?[]const u8 = null;
/// The first tick that saw `LIVE_FAIL`: ticks before it (replayed by the history) do not fail.
var fail_from: ?u64 = null;

pub fn main(init: std.process.Init) !void {
    build = init.environ_map.get("GK_DEV_BUILD") orelse "?";
    fail_path = init.environ_map.get("LIVE_FAIL");
    return engine.main(@This(), init);
}

pub fn plugins(app: *engine.App) !void {
    try app.add(engine.defaults);
    try app.add(Probe);
}

/// A plugin that captures World-derived state in `ready` through `ctx.world`: after a live restart it must see the
/// restored World.
const Probe = struct {
    pub const name = "probe";
    pub fn ready(ctx: *engine.Ctx) !void {
        std.debug.print("live v{d} probe ready build={s} kept={d}\n", .{ options.version, build, ctx.world(World).kept });
    }
};

pub fn start(world: *World, ctx: *engine.Ctx) !void {
    std.debug.print("live v{d} start build={s}\n", .{ options.version, build });
    world.kept = if (v1) 42 else 1;
    if (v1) {
        world.removed = 5;
        world.kind = 7;
    } else {
        world.added = 11; // not the default 9: a restore that gave added fields their default would show 9
        try world.drops.start(engine.appOf(ctx).gpa, 64);
        _ = try world.drops.push(.{ .id = 7 });
        // A build that lands while this game starts, before it announces (tests/live_restart.zig, build 3): it never
        // announces, so build 4 always finds it starting, however slow the machine. The watcher stops it.
        if (std.mem.eql(u8, build, "3")) std.Io.Threaded.global_single_threaded.io().sleep(.fromSeconds(60), .awake) catch {};
    }
    for (&world.units, 0..) |*u, i| u.* = .{ .x = @intCast(i), .y = @intCast(i * 2) };
}


pub fn tick(world: *World, ctx: *engine.Ctx) !void {
    if (!v1 and first_tick) {
        first_tick = false;
        var units_ok = true;
        for (world.units, 0..) |u, i| units_ok = units_ok and u.x == i and u.y == i * 2 and u.z == 3;
        const pushed = if (world.drops.push(.{ .id = 8 })) |_| "ok" else |_| "full";
        std.debug.print("live v2 first tick build={s} ticks={d} counter={d} kept={d} added={d} kind={t} units={s} drops={d}/{d} push={s}\n", .{ build, ctx.ticks, world.counter, world.kept, world.added, world.kind, if (units_ok) "ok" else "bad", world.drops.len(), world.drops.capacity(), pushed });
    }
    world.counter += 1;
    if (v1 and world.counter == 30) std.debug.print("live v1 tick 30\n", .{});
    if (!v1 and std.mem.eql(u8, build, "4")) world.added +%= 1;
    if (!v1 and std.mem.eql(u8, build, "4")) if (fail_path) |path| {
        if (std.Io.Dir.cwd().access(std.Io.Threaded.global_single_threaded.io(), path, .{})) |_| {
            if (fail_from == null) fail_from = ctx.ticks;
            if (ctx.ticks < fail_from.?) return;
            world.counter += 1000; // the partial effect the image must not hold
            std.debug.print("live v2 tick failed build={s} ticks={d}\n", .{ build, ctx.ticks });
            return error.LiveTestTickFailed;
        } else |_| {}
    };
}

pub fn draw(world: *const World, f: *engine.Frame) !void {
    _ = world;
    _ = f;
    if (v1 or !first_frame) return;
    first_frame = false;
    const now = std.Io.Clock.real.now(std.Io.Threaded.global_single_threaded.io()).nanoseconds;
    std.debug.print("live v2 first frame build={s} real_ns={d}\n", .{ build, now });
}
