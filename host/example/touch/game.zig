//! A stick and a dash button on the engine App with `gk_touch` (docs/touch.md): finger 0 in the lower left drives the
//! hero through `gk_parts` steering, a tap on the button right dashes. The Pad lives in the World, the rules own the dash
//! charges and mirror them into the Pad for display and `denied`. `zig build touch-smoke` drives it with two scripted
//! fingers; `zig build test-engine` ticks it without a window.
const std = @import("std");
const engine = @import("gk_host").engine;
const touch = @import("gk_touch");
const parts = @import("gk_parts");

const Vec2 = parts.Vec2;
const Color = @FieldType(engine.Frame, "clear");
const Finger = @FieldType(engine.Event, "finger");

pub const config: engine.Config = .{ .title = "GabKit touch example", .width = 360, .height = 640, .hz = 30, .fingers = .{} };

/// Layout units are pixels of a 360-wide design; `viewportOf` scales them to the drawable.
const design_width = 360;
pub const arena: [2]f32 = .{ 360, 640 };
const hero_radius = 12;

pub const sticks = [_]touch.StickDef{.{
    .zone = .{ .anchor = .bottom_left, .w = 180, .h = 320 },
    .rest = .{ .anchor = .bottom_left, .x = 90, .y = -90 },
    .max_radius = 50,
}};
pub const buttons = [_]touch.ButtonDef{.{
    .at = .{ .anchor = .bottom_right, .x = -60, .y = -70 },
    .radius = 34,
    .gate_on_empty = true,
}};
pub const layout: touch.Layout = .{ .sticks = &sticks, .buttons = &buttons };

const steer: parts.Steering = .{ .max_speed = 200, .max_force = 2000 };
const dash_distance = 60;
const dash_charges_max = 2;
const dash_recharge_seconds = 1.5;

pub const World = struct {
    pad: touch.Pad(sticks.len, buttons.len) = .{},
    hero: parts.Body = .{ .pos = .{ .x = 180, .y = 320 }, .radius = hero_radius },
    facing: Vec2 = .{ .x = 1 },
    /// Rules, not the Pad: the Pad only mirrors them.
    dash_charges: u8 = dash_charges_max,
    dash_wait: f32 = 0,
    dashes: u32 = 0,
    denied: u32 = 0,
};

fn viewportOf(pixels: [2]f32, safe: [4]f32) touch.Viewport {
    return .{ .size_px = pixels, .safe_px = safe, .unit_px = pixels[0] / design_width };
}

pub fn start(world: *World, ctx: *engine.Ctx) !void {
    world.pad.setCharges(0, world.dash_charges, 0);
    if (engine.host(ctx)) |hc| {
        world.pad.setViewport(viewportOf(hc.metrics.pixels, hc.metrics.safe));
    } else world.pad.setViewport(viewportOf(arena, .{ 0, 0, 0, 0 }));
}

pub fn event(world: *World, ctx: *engine.Ctx, ev: engine.Event) !void {
    switch (ev) {
        .back => engine.quit(ctx),
        .resized => |m| world.pad.setViewport(viewportOf(m.pixels, m.safe)),
        .finger => |f| world.pad.feed(&layout, f),
        else => {},
    }
}

pub fn tick(world: *World, ctx: *engine.Ctx) !void {
    const input = world.pad.sample(&layout, ctx.dt);
    const stick = input.sticks[0].value;
    if (stick.lenSq() > 0) world.facing = stick.normalized();

    if (world.dash_charges < dash_charges_max) {
        world.dash_wait -= ctx.dt;
        if (world.dash_wait <= 0) {
            world.dash_charges += 1;
            world.dash_wait = if (world.dash_charges < dash_charges_max) dash_recharge_seconds else 0;
        }
    }
    const dash = input.buttons[0];
    world.denied += dash.denied;
    // The Pad gated each down against the charges it mirrored then; presses beyond what the rules have left are denied too.
    for (0..dash.presses) |_| {
        if (world.dash_charges == 0) {
            world.denied += 1;
            continue;
        }
        if (world.dash_charges == dash_charges_max) world.dash_wait = dash_recharge_seconds;
        world.dash_charges -= 1;
        world.dashes += 1;
        world.hero.pos = world.hero.pos.add(world.facing.scale(dash_distance));
    }
    world.pad.setCharges(0, world.dash_charges, world.dash_wait / dash_recharge_seconds);

    const desired = stick.scale(steer.max_speed);
    parts.steering.apply(steer, &world.hero, desired.sub(world.hero.vel).scale(10), ctx.dt);
    parts.body.step(&world.hero, ctx.dt);
    world.hero.pos.x = std.math.clamp(world.hero.pos.x, hero_radius, arena[0] - hero_radius);
    world.hero.pos.y = std.math.clamp(world.hero.pos.y, hero_radius, arena[1] - hero_radius);
}

pub fn draw(world: *const World, f: *engine.Frame) !void {
    f.clear = .{ .r = 22, .g = 26, .b = 38, .a = 255 };
    const scale = f.size[0] / arena[0];
    const hero = world.hero.pos;
    try f.solid((hero.x - hero_radius) * scale, (hero.y - hero_radius) * scale, 2 * hero_radius * scale, 2 * hero_radius * scale, .{ .r = 90, .g = 200, .b = 255, .a = 255 });

    const visual = world.pad.visual(&layout);
    const stick = visual.sticks[0];
    const idle: u8 = if (stick.pressed) 120 else 50;
    try square(f, stick.base, stick.radius, .{ .r = 255, .g = 255, .b = 255, .a = idle });
    try square(f, stick.knob, stick.radius * 0.4, .{ .r = 255, .g = 255, .b = 255, .a = idle + 60 });
    const button = visual.buttons[0];
    const lit: u8 = if (button.pressed) 160 else 70;
    try square(f, button.center, button.radius, .{ .r = 255, .g = if (button.charges == 0) 80 else 200, .b = 80, .a = lit });
}

fn square(f: *engine.Frame, center: Vec2, radius: f32, color: Color) !void {
    try f.solid(center.x - radius, center.y - radius, 2 * radius, 2 * radius, color);
}

pub fn worldHash(world: *const World) u64 {
    var hasher: engine.hash.Fnv64 = .{};
    engine.hash.hashValue(&hasher, world.*);
    return hasher.final();
}

const testing = std.testing;

/// A contact through the loop's event path, as the host delivers it: `Game.event` feeds the Pad.
fn finger(h: anytype, id: u8, phase: @FieldType(Finger, "phase"), x: f32, y: f32) !void {
    try h.loop.deliver(.{ .finger = .{ .id = id, .phase = phase, .pos = .{ .x = x, .y = y }, .device = .touch, .captured = false } });
}

test "touch example: the stick steers the hero, tap dashes, charges run out" {
    var h = try engine.headless(@This(), testing.allocator, .{});
    defer h.deinit();
    const w = h.world();
    try testing.expectEqual(@as(f32, 180), w.hero.pos.x);
    try finger(&h, 0, .down, 90, 550);
    try finger(&h, 0, .move, 140, 550);
    try h.tick(10);
    try testing.expect(w.hero.pos.x > 200 and w.hero.pos.x < 280);
    try testing.expect(w.hero.vel.x > 100);
    const x = w.hero.pos.x;
    try finger(&h, 1, .down, 300, 570);
    try finger(&h, 1, .up, 300, 570);
    try h.tick(1);
    try testing.expectEqual(@as(u32, 1), w.dashes);
    try testing.expect(w.hero.pos.x > x + dash_distance / 2);
    // Two charges: the third tap in a row is denied.
    for (0..2) |_| {
        try finger(&h, 1, .down, 300, 570);
        try finger(&h, 1, .up, 300, 570);
        try h.tick(1);
    }
    try testing.expectEqual(@as(u32, 2), w.dashes);
    try testing.expectEqual(@as(u32, 1), w.denied);
    try testing.expectEqual(@as(u8, 0), w.dash_charges);
    try finger(&h, 0, .up, 140, 550);
    try h.tick(60);
    try testing.expect(@abs(w.hero.vel.x) < 1);
    try testing.expectEqual(@as(u8, 1), w.dash_charges);
}

test "touch example: taps beyond the charges inside one tick are denied" {
    var h = try engine.headless(@This(), testing.allocator, .{});
    defer h.deinit();
    const w = h.world();
    for (0..3) |_| {
        try finger(&h, 1, .down, 300, 570);
        try finger(&h, 1, .up, 300, 570);
    }
    try h.tick(1);
    try testing.expectEqual(@as(u32, 2), w.dashes);
    try testing.expectEqual(@as(u32, 1), w.denied);
}

fn simulate(gpa: std.mem.Allocator) !u64 {
    var h = try engine.headless(@This(), gpa, .{});
    defer h.deinit();
    try finger(&h, 0, .down, 90, 550);
    try finger(&h, 0, .move, 60, 520);
    try h.tick(20);
    try finger(&h, 1, .down, 300, 570);
    try h.tick(5);
    try finger(&h, 1, .up, 300, 570);
    try h.tick(40);
    return h.hash();
}

test "touch example: the same fingers give the same hash" {
    try testing.expectEqual(try simulate(testing.allocator), try simulate(testing.allocator));
}
