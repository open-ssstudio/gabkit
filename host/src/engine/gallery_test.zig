//! The gallery plugin with no window: the clock, the scenes, the keys and the stateful replay.
const std = @import("std");
const testing = std.testing;
const host = @import("../../root.zig");
const sdl = host.sdl;
const engine = @import("engine.zig");
const Loop = @import("loop.zig").Loop;

const Game = struct {
    pub const config: engine.Config = .{ .title = "gallery test", .hz = 30 };
    pub const World = struct { ticks: u32 = 0, inits: u32 = 0 };

    var drawn_t: f64 = -1;
    var draws: u32 = 0;

    pub fn plugins(app: *engine.App) !void {
        try app.add(engine.defaults);
        try app.add(engine.gallery);
    }

    pub fn tick(_: *World, _: *engine.Ctx) !void {}

    pub fn start(_: *World, ctx: *engine.Ctx) !void {
        const g = ctx.get(engine.gallery).?;
        try g.add(.{ .name = "pure", .length = 2, .still = 0.5, .draw = drawPure });
        try g.add(.{ .name = "state", .init = initState, .tick = tickState });
    }

    fn drawPure(_: ?*anyopaque, _: *engine.Frame, t: f64) !void {
        drawn_t = t;
        draws += 1;
    }

    fn initState(_: ?*anyopaque, ctx: *engine.Ctx) !void {
        const w = ctx.world(World);
        w.ticks = 0;
        w.inits += 1;
    }

    fn tickState(_: ?*anyopaque, ctx: *engine.Ctx, _: f64) !void {
        ctx.world(World).ticks += 1;
    }
};

fn loop() !*Loop(Game) {
    const l = try testing.allocator.create(Loop(Game));
    errdefer testing.allocator.destroy(l);
    try l.setup(testing.allocator, null, &.{}, .{ .hz = 30 });
    Game.drawn_t = -1;
    Game.draws = 0;
    return l;
}

fn key(l: *Loop(Game), code: u32) !void {
    var e = std.mem.zeroes(sdl.SDL_Event);
    e.type = sdl.SDL_EVENT_KEY_DOWN;
    e.key.key = code;
    try l.deliver(.{ .sdl = &e });
}

test "engine gallery: the clock follows the frame, wraps at the scene's length and holds when paused" {
    const l = try loop();
    defer testing.allocator.destroy(l);
    defer l.teardown();
    const g = l.core.context().get(engine.gallery).?;
    try testing.expectEqual(@as(usize, 2), g.count);
    try l.frameOnce(.{ 100, 100 }, 0, 0.5);
    try testing.expectEqual(@as(f64, 0.5), g.t);
    try testing.expectEqual(@as(f64, 0.5), Game.drawn_t);
    try l.frameOnce(.{ 100, 100 }, 0, 1.75);
    try testing.expectApproxEqAbs(@as(f64, 0.25), g.t, 1e-9);
    g.paused = true;
    try l.frameOnce(.{ 100, 100 }, 0, 0.25);
    try testing.expectApproxEqAbs(@as(f64, 0.25), g.t, 1e-9);
    try testing.expectEqual(@as(u32, 3), Game.draws);
}

test "engine gallery: a request from an action is applied by the next frame, scene before time" {
    const l = try loop();
    defer testing.allocator.destroy(l);
    defer l.teardown();
    const g = l.core.context().get(engine.gallery).?;
    g.want = .{ .scene = 1, .time = 0.5, .paused = true };
    try l.frameOnce(.{ 100, 100 }, 0, 0.1);
    try testing.expectEqual(@as(usize, 1), g.current);
    try testing.expectEqual(@as(f64, 0.5), g.t);
    try testing.expect(g.paused);
    g.want = .{ .step = -3 };
    try l.frameOnce(.{ 100, 100 }, 0, 0);
    try testing.expectApproxEqAbs(@as(f64, 0.5 - 3.0 / 60.0), g.t, 1e-9);
}

test "engine gallery: a scene with a tick is rebuilt from init for any time, so the same time gives the same state" {
    const l = try loop();
    defer testing.allocator.destroy(l);
    defer l.teardown();
    const g = l.core.context().get(engine.gallery).?;
    const w = l.core.world;
    g.want = .{ .scene = 1, .time = 1, .paused = true };
    try l.frameOnce(.{ 100, 100 }, 0, 0);
    try testing.expectEqual(@as(u32, 60), w.ticks);
    const inits = w.inits;
    // Forward: only the missing steps run. Back: init and replay.
    g.want = .{ .time = 1.5 };
    try l.frameOnce(.{ 100, 100 }, 0, 0);
    try testing.expectEqual(@as(u32, 90), w.ticks);
    try testing.expectEqual(inits, w.inits);
    g.want = .{ .time = 0.5 };
    try l.frameOnce(.{ 100, 100 }, 0, 0);
    try testing.expectEqual(@as(u32, 30), w.ticks);
    try testing.expectEqual(inits + 1, w.inits);
    g.want = .{ .time = 1 };
    try l.frameOnce(.{ 100, 100 }, 0, 0);
    try testing.expectEqual(@as(u32, 60), w.ticks);
}

test "engine gallery: keys change scene, pause, step and restart" {
    const l = try loop();
    defer testing.allocator.destroy(l);
    defer l.teardown();
    const g = l.core.context().get(engine.gallery).?;
    try key(l, sdl.SDLK_RIGHT);
    try testing.expectEqual(@as(usize, 1), g.current);
    try key(l, sdl.SDLK_RIGHT);
    try testing.expectEqual(@as(usize, 0), g.current);
    try key(l, sdl.SDLK_LEFT);
    try testing.expectEqual(@as(usize, 1), g.current);
    try key(l, sdl.SDLK_SPACE);
    try testing.expect(g.paused);
    try key(l, sdl.SDLK_PERIOD);
    try key(l, sdl.SDLK_PERIOD);
    try testing.expectApproxEqAbs(@as(f64, 2.0 / 60.0), g.t, 1e-9);
    try testing.expectEqual(@as(u32, 2), l.core.world.ticks);
    try key(l, sdl.SDLK_COMMA);
    try testing.expectEqual(@as(u32, 1), l.core.world.ticks);
    try key(l, sdl.SDLK_HOME);
    try testing.expectEqual(@as(f64, 0), g.t);
    try key(l, sdl.SDLK_SPACE);
    try testing.expect(!g.paused);
}

test "engine gallery: a scene with no length wraps at the limit, and stepping back at 0 wraps to it" {
    const l = try loop();
    defer testing.allocator.destroy(l);
    defer l.teardown();
    const g = l.core.context().get(engine.gallery).?;
    const max = @import("gallery.zig").max_time;
    g.want = .{ .scene = 0, .time = 0, .paused = true };
    try l.frameOnce(.{ 100, 100 }, 0, 0);
    g.want = .{ .time = 2 };
    try l.frameOnce(.{ 100, 100 }, 0, 0);
    try testing.expectEqual(@as(f64, 0), g.t);
    // The "pure" scene has a length of 2, so it wraps there; "state" has none and wraps at the limit.
    g.want = .{ .scene = 1, .time = max + 1.5 };
    try l.frameOnce(.{ 100, 100 }, 0, 0);
    try testing.expectApproxEqAbs(@as(f64, 1.5), g.t, 1e-9);
    g.want = .{ .time = 0 };
    try l.frameOnce(.{ 100, 100 }, 0, 0);
    g.want = .{ .step = -1 };
    try l.frameOnce(.{ 100, 100 }, 0, 0);
    try testing.expectApproxEqAbs(max - 1.0 / 60.0, g.t, 1e-9);
}

test "engine gallery: names are checked when a scene is added" {
    var s: engine.gallery.State = .{};
    try s.add(.{ .name = "a" });
    try testing.expectError(error.DuplicateScene, s.add(.{ .name = "a" }));
    try testing.expectError(error.BadScene, s.add(.{ .name = "../x" }));
    try testing.expectError(error.BadScene, s.add(.{ .name = "" }));
    try testing.expectError(error.BadScene, s.add(.{ .name = "b", .length = -1 }));
    try testing.expectError(error.BadScene, s.add(.{ .name = "c", .still = std.math.nan(f32) }));
}
