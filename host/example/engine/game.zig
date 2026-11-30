//! A game on the engine App: a few units bounce around an arena. The World is plain data, `tick` is a plain function
//! that calls the rest in order, and `draw` reads a const World. `zig build engine-smoke` runs it headless under a
//! script; `zig build test-engine-example` ticks it without a window and checks the hash. See docs/engine.md.
const std = @import("std");
const engine = @import("gk_host").engine;

pub const config: engine.Config = .{ .title = "GabKit engine example", .width = 360, .height = 640, .hz = 30 };

pub const arena: [2]f32 = .{ 360, 640 };
pub const unit_count = 24;
const radius = 10;

pub const Unit = struct {
    pos: [2]f32 = .{ 0, 0 },
    vel: [2]f32 = .{ 0, 0 },
    bounces: u32 = 0,
};

pub const World = struct {
    rng: engine.Rng = .{ .s = @splat(0) },
    units: [unit_count]Unit = @splat(.{}),
};

pub fn start(world: *World, ctx: *engine.Ctx) !void {
    world.rng = ctx.rng(.units);
    for (&world.units) |*u| {
        u.pos = .{ radius + world.rng.float01() * (arena[0] - 2 * radius), radius + world.rng.float01() * (arena[1] - 2 * radius) };
        u.vel = .{ (world.rng.float01() - 0.5) * 240, (world.rng.float01() - 0.5) * 240 };
    }
    // Live control: `gk-ctl get units` answers with the World's hash.
    if (ctx.host) |hc| try hc.agent.registerQuery("units", world, hashQuery);
}

pub fn tick(world: *World, ctx: *engine.Ctx) !void {
    for (&world.units) |*u| step(u, ctx.dt);
}

fn step(u: *Unit, dt: f32) void {
    inline for (0..2) |axis| {
        u.pos[axis] += u.vel[axis] * dt;
        if (u.pos[axis] < radius or u.pos[axis] > arena[axis] - radius) {
            u.pos[axis] = std.math.clamp(u.pos[axis], radius, arena[axis] - radius);
            u.vel[axis] = -u.vel[axis];
            u.bounces += 1;
        }
    }
}

pub fn draw(world: *const World, f: *engine.Frame) !void {
    f.clear = .{ .r = 22, .g = 26, .b = 38, .a = 255 };
    const scale = f.size[0] / arena[0];
    for (world.units, 0..) |u, i| {
        const tint: u8 = @intCast(120 + (i * 5) % 120);
        const x = (u.pos[0] + u.vel[0] * f.alpha * f.ctx.dt - radius) * scale;
        const y = (u.pos[1] + u.vel[1] * f.alpha * f.ctx.dt - radius) * scale;
        try f.solid(x, y, 2 * radius * scale, 2 * radius * scale, .{ .r = tint, .g = 190, .b = 255 - tint, .a = 255 });
    }
}

pub fn event(_: *World, ctx: *engine.Ctx, ev: engine.Event) !void {
    switch (ev) {
        .back => ctx.quit(),
        else => {},
    }
}

/// What a run left behind, for tests that cannot see the screen.
pub fn quit(world: *World, ctx: *engine.Ctx) void {
    std.debug.print("engine example: ticks {d} hash {x:0>16}\n", .{ ctx.ticks, worldHash(world) });
}

pub fn worldHash(world: *const World) u64 {
    var hasher: engine.hash.Fnv64 = .{};
    engine.hash.hashValue(&hasher, world.*);
    return hasher.final();
}

fn hashQuery(userdata: ?*anyopaque, w: *std.Io.Writer) !void {
    const world: *const World = @ptrCast(@alignCast(userdata));
    try w.print("\"{x:0>16}\"", .{worldHash(world)});
}

const testing = std.testing;

fn simulate(gpa: std.mem.Allocator, seed: u64, ticks: usize) !u64 {
    const loop = try gpa.create(engine.Loop(@This()));
    defer gpa.destroy(loop);
    try loop.setup(gpa, null, &.{}, seed, 1.0 / @as(f32, @floatFromInt(config.hz)));
    defer loop.teardown();
    try loop.tickN(ticks);
    return loop.hash();
}

test "engine example: the same seed and ticks give the same hash" {
    const a = try simulate(testing.allocator, 7, 600);
    try testing.expectEqual(a, try simulate(testing.allocator, 7, 600));
    try testing.expect(a != try simulate(testing.allocator, 8, 600));
    try testing.expect(a != try simulate(testing.allocator, 7, 601));
}

test "engine example: units stay in the arena and bounce" {
    const loop = try testing.allocator.create(engine.Loop(@This()));
    defer testing.allocator.destroy(loop);
    try loop.setup(testing.allocator, null, &.{}, 1, 1.0 / @as(f32, @floatFromInt(config.hz)));
    defer loop.teardown();
    try loop.tickN(900);
    var bounces: u32 = 0;
    for (loop.world.units) |u| {
        for (0..2) |axis| try testing.expect(u.pos[axis] >= radius and u.pos[axis] <= arena[axis] - radius);
        bounces += u.bounces;
    }
    try testing.expect(bounces > 0);
}
