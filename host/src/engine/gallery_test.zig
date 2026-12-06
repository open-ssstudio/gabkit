//! The gallery plugin with no window: the clock, the scenes, the keys and the stateful replay.
const std = @import("std");
const testing = std.testing;
const host = @import("../../root.zig");
const sdl = host.sdl;
const engine = @import("engine.zig");
const Loop = @import("loop.zig").Loop;
const history = @import("history.zig");
const Ops = Loop(Game).History;

/// A scene's own state: the plugin hands it to `init`, `tick` and `draw` as `userdata`, and the World is never written.
const Counter = struct {
    steps: u32 = 0,
    inits: u32 = 0,
    /// The step the last `tick` saw, to prove steps run in order.
    last_t: f64 = -1,
    fail_draw: bool = false,
    fail_init: bool = false,
};

const Game = struct {
    pub const config: engine.Config = .{ .title = "gallery test", .hz = 30 };
    pub const World = struct { ticks: u32 = 0 };

    var drawn_t: f64 = -1;
    var draws: u32 = 0;
    var counter: Counter = .{};

    pub fn plugins(app: *engine.App) !void {
        try app.add(engine.defaults);
        try app.add(engine.gallery);
    }

    pub fn tick(w: *World, _: *engine.Ctx) !void {
        w.ticks += 1;
    }

    pub fn start(_: *World, ctx: *engine.Ctx) !void {
        const g = ctx.get(engine.gallery).?;
        try g.add(.{ .name = "pure", .length = 2, .still = 0.5, .draw = drawPure });
        try g.add(.{ .name = "state", .userdata = &counter, .init = initState, .tick = tickState, .draw = drawState });
    }

    fn drawPure(_: ?*anyopaque, _: *engine.Frame, t: f64) !void {
        drawn_t = t;
        draws += 1;
    }

    fn drawState(userdata: ?*anyopaque, _: *engine.Frame, _: f64) !void {
        const c: *Counter = @ptrCast(@alignCast(userdata));
        if (c.fail_draw) return error.Boom;
    }

    fn initState(userdata: ?*anyopaque) !void {
        const c: *Counter = @ptrCast(@alignCast(userdata));
        if (c.fail_init) return error.Boom;
        c.steps = 0;
        c.last_t = -1;
        c.inits += 1;
    }

    fn tickState(userdata: ?*anyopaque, t: f64) !void {
        const c: *Counter = @ptrCast(@alignCast(userdata));
        std.debug.assert(t > c.last_t);
        c.last_t = t;
        c.steps += 1;
    }
};

fn loop() !*Loop(Game) {
    const l = try testing.allocator.create(Loop(Game));
    errdefer testing.allocator.destroy(l);
    Game.drawn_t = -1;
    Game.draws = 0;
    Game.counter = .{};
    try l.setup(testing.allocator, null, &.{}, .{ .hz = 30 });
    return l;
}

fn key(l: *Loop(Game), code: u32) !void {
    return keyRepeat(l, code, false);
}

fn keyRepeat(l: *Loop(Game), code: u32, repeat: bool) !void {
    var e = std.mem.zeroes(sdl.SDL_Event);
    e.type = sdl.SDL_EVENT_KEY_DOWN;
    e.key.key = code;
    e.key.repeat = repeat;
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
    const w = &Game.counter;
    g.want = .{ .scene = 1, .time = 1, .paused = true };
    try l.frameOnce(.{ 100, 100 }, 0, 0);
    try testing.expectEqual(@as(u32, 60), w.steps);
    const inits = w.inits;
    // Forward: only the missing steps run. Back: init and replay.
    g.want = .{ .time = 1.5 };
    try l.frameOnce(.{ 100, 100 }, 0, 0);
    try testing.expectEqual(@as(u32, 90), w.steps);
    try testing.expectEqual(inits, w.inits);
    g.want = .{ .time = 0.5 };
    try l.frameOnce(.{ 100, 100 }, 0, 0);
    try testing.expectEqual(@as(u32, 30), w.steps);
    try testing.expectEqual(inits + 1, w.inits);
    g.want = .{ .time = 1 };
    try l.frameOnce(.{ 100, 100 }, 0, 0);
    try testing.expectEqual(@as(u32, 60), w.steps);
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
    try l.frameOnce(.{ 100, 100 }, 0, 0);
    try testing.expectEqual(@as(u32, 2), Game.counter.steps);
    try key(l, sdl.SDLK_COMMA);
    try l.frameOnce(.{ 100, 100 }, 0, 0);
    try testing.expectEqual(@as(u32, 1), Game.counter.steps);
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
    // A name of 128 bytes is the longest; the still must be inside the loop.
    const long: [129]u8 = @splat('n');
    try s.add(.{ .name = long[0..128] });
    try testing.expectError(error.BadScene, s.add(.{ .name = &long }));
    try s.add(.{ .name = "d", .length = 2, .still = 1.9 });
    try testing.expectError(error.BadScene, s.add(.{ .name = "e", .length = 2, .still = 2 }));
    try testing.expectError(error.BadScene, s.add(.{ .name = "f", .length = 2, .still = 3 }));
}

test "engine gallery: a jump far into a stateful scene catches up over several frames" {
    const l = try loop();
    defer testing.allocator.destroy(l);
    defer l.teardown();
    const g = l.core.context().get(engine.gallery).?;
    const per_frame = @import("gallery.zig").max_steps_per_frame;
    // 100 s is 6000 steps: three frames of 2000, and the clock shows the time at once.
    g.want = .{ .scene = 1, .time = 100, .paused = true };
    try l.frameOnce(.{ 100, 100 }, 0, 0);
    try testing.expectEqual(@as(u32, per_frame), Game.counter.steps);
    try testing.expectApproxEqAbs(@as(f64, 100), g.t, 1e-9);
    var line: [128]u8 = undefined;
    try testing.expect(std.mem.indexOf(u8, g.hudLine(&line), "catching up") != null);
    try l.frameOnce(.{ 100, 100 }, 0, 0);
    try testing.expectEqual(@as(u32, 2 * per_frame), Game.counter.steps);
    try l.frameOnce(.{ 100, 100 }, 0, 0);
    try testing.expectEqual(@as(u32, 6000), Game.counter.steps);
    try testing.expect(std.mem.indexOf(u8, g.hudLine(&line), "catching up") == null);
    // Going back inside a catch-up restarts it from init.
    g.want = .{ .time = 100 + 1.0 / 60.0 };
    try l.frameOnce(.{ 100, 100 }, 0, 0);
    g.want = .{ .time = 50 };
    try l.frameOnce(.{ 100, 100 }, 0, 0);
    g.want = .{ .time = 70 };
    try l.frameOnce(.{ 100, 100 }, 0, 0);
    try l.frameOnce(.{ 100, 100 }, 0, 0);
    try testing.expectEqual(@as(u32, 4200), Game.counter.steps);
}

test "engine gallery: a held key does not replay a stateful scene backward, and a pure scene still scrubs" {
    const l = try loop();
    defer testing.allocator.destroy(l);
    defer l.teardown();
    const g = l.core.context().get(engine.gallery).?;
    try key(l, sdl.SDLK_RIGHT);
    g.want = .{ .time = 2, .paused = true };
    try l.frameOnce(.{ 100, 100 }, 0, 0);
    const inits = Game.counter.inits;
    try keyRepeat(l, sdl.SDLK_DOWN, true);
    try keyRepeat(l, sdl.SDLK_COMMA, true);
    try testing.expectEqual(@as(f64, 2), g.t);
    try testing.expectEqual(inits, Game.counter.inits);
    try keyRepeat(l, sdl.SDLK_UP, true);
    try testing.expectEqual(@as(f64, 2.25), g.t);
    try key(l, sdl.SDLK_DOWN);
    try testing.expectEqual(@as(f64, 2), g.t);
    try key(l, sdl.SDLK_LEFT);
    try keyRepeat(l, sdl.SDLK_UP, true);
    try testing.expectEqual(@as(f64, 0.25), g.t);
    try keyRepeat(l, sdl.SDLK_DOWN, true);
    try testing.expectEqual(@as(f64, 0), g.t);
}

fn runJobToEnd(l: *Loop(Game), g: *engine.gallery.State) !void {
    g.job = .{ .active = true, .back = .{ .scene = g.current, .t = g.t, .paused = g.paused } };
    g.last = .{ .total = g.count };
    var frames: usize = 0;
    while (g.job.active) : (frames += 1) {
        if (frames == 50) return error.TestJobStalled;
        try l.frameOnce(.{ 100, 100 }, 0, 0);
    }
}

test "engine gallery: a scene whose init, tick or draw fails is counted and the shots run goes on" {
    const l = try loop();
    defer testing.allocator.destroy(l);
    defer l.teardown();
    const g = l.core.context().get(engine.gallery).?;
    g.paused = true;
    // No agent: nothing is written, so "pure" counts as failed too; the point is that the run ends and counts each scene once.
    Game.counter.fail_draw = true;
    try runJobToEnd(l, g);
    try testing.expect(g.last.ran);
    try testing.expectEqual(@as(usize, 2), g.last.failed);
    Game.counter.fail_draw = false;
    Game.counter.fail_init = true;
    try runJobToEnd(l, g);
    try testing.expectEqual(@as(usize, 2), g.last.failed);
}

test "engine gallery: a shots run waits for each shot to be captured and for the scene to catch up" {
    const l = try loop();
    defer testing.allocator.destroy(l);
    defer l.teardown();
    const g = l.core.context().get(engine.gallery).?;
    var agent: host.agent.Agent = .{ .gpa = testing.allocator };
    defer agent.deinit();
    g.agent = &agent;
    g.paused = true;
    g.job = .{ .active = true };
    g.last = .{ .total = g.count };
    @memcpy(g.job.dir[0..3], "out");
    g.job.dir_len = 3;
    // "pure": enter, then the first shot is asked for.
    try l.frameOnce(.{ 100, 100 }, 0, 0);
    try l.frameOnce(.{ 100, 100 }, 0, 0);
    try testing.expect(agent.shot_pending);
    try testing.expect(std.mem.endsWith(u8, g.job.a[0..g.job.a_len], "out/pure.png"));
    // A present that was skipped leaves the shot pending: the run does not move on to the next time.
    const t_shot = g.t;
    for (0..5) |_| try l.frameOnce(.{ 100, 100 }, 0, 0);
    try testing.expect(agent.shot_pending);
    try testing.expectEqual(t_shot, g.t);
    agent.shot_pending = false;
    try l.frameOnce(.{ 100, 100 }, 0, 0);
    try testing.expect(g.t != t_shot);
}

test "engine gallery: a stateful scene does not make history verify diverge" {
    if (comptime !history.enabled) return error.SkipZigTest;
    const l = try loop();
    defer testing.allocator.destroy(l);
    defer l.teardown();
    try l.startHistory(30, 256 << 20, 1 << 20);
    const g = l.core.context().get(engine.gallery).?;
    // Running, not paused: the scene ticks from its frame hook between the game's ticks, and goes back to init now and then.
    g.want = .{ .scene = 1 };
    for (0..100) |i| {
        try l.tickN(1);
        try l.frameOnce(.{ 100, 100 }, 0.1, 0.0167);
        if (i == 60) g.want = .{ .time = 0.2 };
    }
    const steps = Game.counter.steps;
    const head = l.hash();
    const v = try Ops.verify(l, 0, std.math.maxInt(u64));
    try testing.expect(!v.mismatch);
    try testing.expect(v.checked > 0);
    // A replay runs no scene step, and the World is what it was.
    try testing.expectEqual(steps, Game.counter.steps);
    try testing.expectEqual(head, l.hash());
}

test "engine gallery: a resume after a rewind gives the exact still" {
    if (comptime !history.enabled) return error.SkipZigTest;
    const l = try loop();
    defer testing.allocator.destroy(l);
    defer l.teardown();
    try l.startHistory(30, 256 << 20, 1 << 20);
    const g = l.core.context().get(engine.gallery).?;
    g.want = .{ .scene = 1, .time = 1, .paused = true };
    for (0..40) |_| {
        try l.tickN(1);
        try l.frameOnce(.{ 100, 100 }, 0, 0.0167);
    }
    try testing.expectEqual(@as(u32, 60), Game.counter.steps);
    const inits = Game.counter.inits;
    _ = try Ops.rewind(l, 10);
    try testing.expect(l.hist.in_history);
    // The World is held in the past: no frame hook runs, so the scene keeps the steps it had.
    try l.frameOnce(.{ 100, 100 }, 0, 0.5);
    try testing.expectEqual(@as(u32, 60), Game.counter.steps);
    _ = try Ops.replayTo(l, null, false, false);
    try testing.expect(!l.hist.in_history);
    try testing.expectEqual(@as(u32, 60), Game.counter.steps);
    // Resume: half a second on, the scene runs exactly the missing 30 steps, with no init, and its last step is the one at 1.5 s.
    g.want = .{ .paused = false };
    try l.frameOnce(.{ 100, 100 }, 0, 0.5);
    try testing.expectApproxEqAbs(@as(f64, 1.5), g.t, 1e-9);
    try testing.expectEqual(@as(u32, 90), Game.counter.steps);
    try testing.expectEqual(inits, Game.counter.inits);
    try testing.expectApproxEqAbs(@as(f64, 89) * (1.0 / 60.0), Game.counter.last_t, 1e-9);
}
