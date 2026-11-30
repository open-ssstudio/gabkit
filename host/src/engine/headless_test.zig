//! The engine loop with no window: the default plugins stand down, the game's start and tick run, and the World hashes
//! the same for the same seed and ticks.
const std = @import("std");
const testing = std.testing;
const host = @import("../../root.zig");
const engine = @import("engine.zig");

const Probe = struct {
    pub const config: engine.Config = .{ .title = "probe", .hz = 30 };
    pub const World = struct {
        rng: engine.Rng = .{ .s = @splat(1) },
        total: u64 = 0,
        steps: u32 = 0,
        log: [4]u8 = @splat(0),
    };

    var started: u32 = 0;
    var quit_seen: u32 = 0;
    var fail_at: ?u32 = null;

    pub fn start(world: *World, ctx: *engine.Ctx) !void {
        world.rng = ctx.rng(.probe);
        started += 1;
    }

    pub fn tick(world: *World, ctx: *engine.Ctx) !void {
        if (fail_at == world.steps) return error.Probe;
        world.total +%= world.rng.next() >> 40;
        world.steps += 1;
        _ = ctx;
    }

    pub fn quit(_: *World, _: *engine.Ctx) void {
        quit_seen += 1;
    }
};

const Order = struct {
    var seen: [16]u8 = undefined;
    var n: usize = 0;
    fn push(c: u8) void {
        seen[n] = c;
        n += 1;
    }
};

const First = struct {
    pub const State = struct {};
    pub fn start(_: *State, _: *engine.Ctx) !void {
        Order.push('a');
    }
    pub fn tick(_: *State, _: *engine.Ctx) !void {
        Order.push('A');
    }
};
const Second = struct {
    pub fn start(_: *engine.Ctx) !void {
        Order.push('b');
    }
    pub fn tick(_: *engine.Ctx) !void {
        Order.push('B');
    }
};

const Ordered = struct {
    pub const config = Probe.config;
    pub const World = Probe.World;
    pub fn plugins(app: *engine.App) !void {
        try app.add(First);
        try app.add(Second);
    }
    pub fn start(world: *World, ctx: *engine.Ctx) !void {
        Order.push('g');
        return Probe.start(world, ctx);
    }
    pub fn tick(world: *World, ctx: *engine.Ctx) !void {
        Order.push('G');
        return Probe.tick(world, ctx);
    }
};

fn run(gpa: std.mem.Allocator, seed: u64, ticks: usize) !u64 {
    const L = engine.Loop(Probe);
    const loop = try gpa.create(L);
    defer gpa.destroy(loop);
    try loop.setup(gpa, null, &.{}, seed, 1.0 / 30.0);
    defer loop.teardown();
    try loop.tickN(ticks);
    return loop.hash();
}

test "engine headless: the same seed and ticks give the same hash, another seed differs" {
    const a = try run(testing.allocator, 7, 500);
    const b = try run(testing.allocator, 7, 500);
    const c = try run(testing.allocator, 8, 500);
    const d = try run(testing.allocator, 7, 501);
    try testing.expectEqual(a, b);
    try testing.expect(a != c);
    try testing.expect(a != d);
}

test "engine headless: default plugins run without a window and ticking does not allocate" {
    var counting = std.testing.FailingAllocator.init(testing.allocator, .{});
    const gpa = counting.allocator();
    const L = engine.Loop(Probe);
    const loop = try testing.allocator.create(L);
    defer testing.allocator.destroy(loop);
    Probe.quit_seen = 0;
    try loop.setup(gpa, null, &.{}, 1, 1.0 / 30.0);
    try testing.expect(loop.app.count == 7);
    try loop.tickN(8);
    const before = counting.allocations;
    try loop.tickN(1000);
    try testing.expectEqual(before, counting.allocations);
    try testing.expectEqual(@as(u64, 1008), loop.app.ctx.ticks);
    loop.teardown();
    try testing.expectEqual(@as(u32, 1), Probe.quit_seen);
}

test "engine headless: plugin hooks run in the order they were added, then the game's" {
    const L = engine.Loop(Ordered);
    const loop = try testing.allocator.create(L);
    defer testing.allocator.destroy(loop);
    Order.n = 0;
    try loop.setup(testing.allocator, null, &.{}, 0, 0.1);
    defer loop.teardown();
    try loop.tickN(2);
    try testing.expectEqualStrings("abgABGABG", Order.seen[0..Order.n]);
}

test "engine headless: a failing tick pauses with state kept and resumes, or ends the app" {
    const L = engine.Loop(Probe);
    const loop = try testing.allocator.create(L);
    defer testing.allocator.destroy(loop);
    try loop.setup(testing.allocator, null, &.{}, 3, 0.1);
    defer loop.teardown();
    Probe.fail_at = 5;
    defer Probe.fail_at = null;
    loop.app.pause_on_error = true;
    try loop.tickN(20);
    try testing.expectEqual(@as(u32, 5), loop.world.steps);
    try testing.expectEqualStrings("game", loop.app.failure.?.who);
    try testing.expectEqual(Hookv.tick, loop.app.failure.?.hook);
    Probe.fail_at = null;
    loop.app.resumeRun();
    try loop.tickN(3);
    try testing.expectEqual(@as(u32, 8), loop.world.steps);

    Probe.fail_at = 8;
    loop.app.pause_on_error = false;
    try testing.expectError(error.Probe, loop.tickOnce());
}

const Hookv = engine.Hook;
