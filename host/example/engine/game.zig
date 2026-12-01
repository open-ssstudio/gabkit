//! A game on the engine App: a few units bounce around an arena. The World is plain data, `tick` is a plain function
//! that calls the rest in order, and `draw` reads a const World. `zig build engine-smoke` runs it headless under a
//! script; `zig build test-engine` ticks it without a window (`engine.headless`) and checks the hash. A windowed run
//! nobody drives saves on quit and loads on start (`--fresh` starts a new World). See docs/engine.md and docs/world.md
//! "Saves".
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

pub const Team = enum(u8) { cats, dogs };

/// A table row for the World paths (`gk-ctl world spawn crates ...`).
pub const Crate = struct {
    hp: u16 = 10,
    team: Team = .cats,
};

pub const World = struct {
    /// What a save keeps (docs/world.md "Saves"): `fail_tick` is a run flag, not game state.
    pub const save = .{ .rng, .units, .wave, .crates };
    rng: engine.Rng = .{ .s = @splat(0) },
    units: [unit_count]Unit = @splat(.{}),
    /// Counts up once a second; `wait_until` on it in the smoke script reads it by path (`wave`).
    wave: u32 = 0,
    crates: engine.world.Table(Crate, 16) = .{},
    /// `--fail-tick=N` makes tick N fail once, to see what a failing hook does under a script or live control.
    fail_tick: u64 = std.math.maxInt(u64),
};

pub fn start(world: *World, ctx: *engine.Ctx) !void {
    world.rng = ctx.rng(.units);
    for (engine.args(ctx)) |arg| {
        const text = std.mem.span(arg);
        if (std.mem.startsWith(u8, text, "--fail-tick=")) world.fail_tick = try std.fmt.parseInt(u64, text["--fail-tick=".len..], 10);
    }
    for (&world.units) |*u| {
        u.pos = .{ radius + world.rng.float01() * (arena[0] - 2 * radius), radius + world.rng.float01() * (arena[1] - 2 * radius) };
        u.vel = .{ (world.rng.float01() - 0.5) * 240, (world.rng.float01() - 0.5) * 240 };
    }
    // A save replaces the new World and the clock (all or nothing); a missing or unreadable one keeps the new World.
    if (usesSaves(ctx)) loadSave(ctx) catch |err| std.log.warn("engine example: save not loaded: {s}", .{@errorName(err)});
    // Live control: `gk-ctl get units` answers with the World's hash.
    if (engine.host(ctx)) |hc| try hc.agent.registerQuery("units", world, hashQuery);
    // A named World condition: `.{ .wait_until = .{ .query = "crowded" } }`.
    try engine.worldQuery(ctx, world, "crowded", crowded);
}

pub fn quit(_: *World, ctx: *engine.Ctx) void {
    if (!usesSaves(ctx)) return;
    // A held tick failure leaves the World part-way through a tick: keep the last good save instead.
    if (engine.appOf(ctx).failure != null) return std.log.warn("engine example: save not written: a hook failure is held", .{});
    writeSave(ctx) catch |err| std.log.warn("engine example: save not written: {s}", .{@errorName(err)});
}

// -- saves ------------------------------------------------------------------------------------------------------------

const Save = engine.save.WorldModule(World, .{});
const save_slot = "run";

/// Saves belong to a windowed run nobody drives: scripts, recordings, a given `--gk-seed` and tests start from their
/// seed, and under `zig build dev` the watcher's image or a fresh World (F5, `gk-ctl fresh`) is the start.
fn usesSaves(ctx: *const engine.Ctx) bool {
    const hc = engine.host(ctx) orelse return false;
    if (hc.agent.has_script or hc.agent.recording() or hc.agent_seed != null) return false;
    if (engine.appOf(ctx).live) return false;
    for (engine.args(ctx)) |arg| if (std.mem.eql(u8, std.mem.span(arg), "--fresh")) return false;
    return true;
}

/// A file runtime rooted at the per-user data directory; the caller destroys it.
fn openFiles(gpa: std.mem.Allocator) !*engine.io.Runtime {
    const sdl = @import("gk_host").sdl;
    const pref = sdl.SDL_GetPrefPath("GabKit", "engine-example") orelse return error.NoPrefPath;
    defer sdl.SDL_free(pref);
    return engine.io.Runtime.create(gpa, std.mem.span(pref), .{});
}

fn loadSave(ctx: *engine.Ctx) !void {
    // The document's own allocator; `applyApp` takes the World's from the Ctx.
    const gpa = std.heap.smp_allocator;
    const rt = try openFiles(gpa);
    defer rt.destroy();
    var store = engine.save.Store.init(rt, engine.save.store.default_dir);
    defer store.deinit();
    var loaded = store.loadDoc(save_slot) catch |err| switch (err) {
        error.NotFound => return,
        else => return err,
    };
    defer loaded.doc.deinit();
    var report: engine.world.RestoreReport = .{};
    _ = try loaded.doc.applyApp(Save, ctx, &report, .{ .on_field_error = .default });
    std.log.info("engine example: loaded the save at tick {d}", .{ctx.ticks});
}

fn writeSave(ctx: *engine.Ctx) !void {
    const gpa = std.heap.smp_allocator;
    const rt = try openFiles(gpa);
    defer rt.destroy();
    var store = engine.save.Store.init(rt, engine.save.store.default_dir);
    defer store.deinit();
    var doc = engine.save.Doc.init(gpa);
    defer doc.deinit();
    try doc.putApp(Save, ctx);
    try store.saveDoc(save_slot, &doc);
}

fn crowded(world: *const World) bool {
    return world.crates.count() >= 3;
}

pub fn tick(world: *World, ctx: *engine.Ctx) !void {
    if (ctx.ticks == world.fail_tick) {
        world.fail_tick = std.math.maxInt(u64);
        return error.RequestedFailure;
    }
    for (&world.units) |*u| step(u, ctx.dt);
    if (ctx.ticks % config.hz == config.hz - 1) world.wave += 1;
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
        .back => engine.quit(ctx),
        else => {},
    }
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
    var h = try engine.headless(@This(), gpa, .{ .seed = seed });
    defer h.deinit();
    try h.tick(ticks);
    return h.hash();
}

test "engine example: the same seed and ticks give the same hash" {
    const a = try simulate(testing.allocator, 7, 600);
    try testing.expectEqual(a, try simulate(testing.allocator, 7, 600));
    try testing.expect(a != try simulate(testing.allocator, 8, 600));
    try testing.expect(a != try simulate(testing.allocator, 7, 601));
}

test "engine example: units stay in the arena and bounce" {
    var h = try engine.headless(@This(), testing.allocator, .{ .seed = 1 });
    defer h.deinit();
    try h.tick(900);
    var bounces: u32 = 0;
    for (h.world().units) |u| {
        for (0..2) |axis| try testing.expect(u.pos[axis] >= radius and u.pos[axis] <= arena[axis] - radius);
        bounces += u.bounces;
    }
    try testing.expect(bounces > 0);
}
