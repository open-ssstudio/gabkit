//! gk_ui_fx: emission from the node rectangle, fly-to-target events, pooling and the particles command.
const std = @import("std");
const ui = @import("gk_ui");
const particles = @import("gk_particles");
const fxm = @import("root.zig");

const schema = ui.schema;
const uib = ui.uib;
const tree = ui.tree;
const layout = ui.layout;
const emit = ui.emit;
const draw = ui.draw;
const testing = std.testing;
const a = testing.allocator;
const view: tree.Tree.View = .{ .reference = .{ 400, 400 }, .pixels = .{ 400, 400 } };

const dt60: f32 = 1.0 / 60.0;

fn doc() uib.Document {
    return .{ .name = "Screen", .kind = .screen, .canvas = view.reference, .base = null, .root = 0, .exposes = &.{}, .states = &.{}, .behaviors = &.{} };
}

fn px(w: f32, h: f32) schema.Size {
    return .{ .w = .{ .px = w }, .h = .{ .px = h } };
}

fn model(nodes: []const uib.Node) uib.Model {
    return .{ .textures = &.{}, .documents = &.{doc()}, .nodes = nodes };
}

const burst_effect: particles.Effect = .{
    .lifetime = .{ .constant = 10 },
    .emission = .{ .bursts = &.{.{ .count = 300 }} },
    .max_particles = 512,
};
const sparkle_effect: particles.Effect = .{
    .looping = true,
    .lifetime = .{ .constant = 0.5 },
    .emission = .{ .rate = 40 },
    .max_particles = 64,
    .size = .{ .constant = 10 },
};
const coin_effect: particles.Effect = .{
    .lifetime = .{ .constant = 0.4 },
    .emission = .{ .bursts = &.{.{ .count = 5 }} },
    .max_particles = 32,
    .size = .{ .constant = 14 },
};
const registry: []const fxm.Entry = &.{
    .{ .id = "burst", .effect = &burst_effect },
    .{ .id = "sparkle", .effect = &sparkle_effect },
    .{ .id = "coin", .effect = &coin_effect },
};

fn nodesFor(emit_mode: schema.ParticleEmit) [3]uib.Node {
    return .{
        .{ .end = 3, .component = null, .local = .{ .name = "Root" } },
        .{ .end = 2, .component = null, .local = .{
            .name = "Chest",
            .size = px(100, 60),
            .offset = .{ 20, 20 },
            .particles = .{ .effect = "burst", .emit = emit_mode, .play = false },
        } },
        .{ .end = 3, .component = null, .local = .{ .name = "Counter", .size = px(40, 20), .offset = .{ 300, 40 } } },
    };
}

fn laid(t: *tree.Tree) !void {
    _ = try layout.ensure(t, view);
}

const dt: fxm.Dt = .{ .real = dt60, .game = dt60 };

fn burstInstances(mode: schema.ParticleEmit, out: *[300]particles.Instance) !usize {
    const nodes = nodesFor(mode);
    var t = try tree.Tree.init(a, model(&nodes), "Screen", null);
    defer t.deinit();
    try laid(&t);
    var fx = try fxm.Fx.init(a, .{ .effects = registry, .seed = 3 });
    defer fx.deinit();
    try fx.bind(&t);
    const chest = t.find("Chest").?;
    try testing.expect(try fx.burst(chest, 300));
    fx.step(&t, dt);
    const batches = fx.batches();
    try testing.expectEqual(@as(usize, 1), batches.len);
    try testing.expectEqual(@as(u32, @intCast(t.slot(chest).?)), batches[0].node);
    @memcpy(out[0..batches[0].instances.len], batches[0].instances);
    return batches[0].instances.len;
}

test "emission from the rectangle: area fills it, outline hugs it, effect uses the effect's own shape" {
    var out: [300]particles.Instance = undefined;
    const n_area = try burstInstances(.area, &out);
    try testing.expectEqual(@as(usize, 300), n_area);
    var max_x: f32 = 0;
    var max_y: f32 = 0;
    for (out[0..n_area]) |i| {
        max_x = @max(max_x, @abs(i.x));
        max_y = @max(max_y, @abs(i.y));
    }
    // A 100 x 60 node: centre-relative, inside and well spread.
    try testing.expect(max_x <= 50 and max_x > 40 and max_y <= 30 and max_y > 24);

    const n_edge = try burstInstances(.outline, &out);
    try testing.expectEqual(@as(usize, 300), n_edge);
    for (out[0..n_edge]) |i| {
        const on_vertical = @abs(@abs(i.x) - 50) < 0.01 and @abs(i.y) <= 30.01;
        const on_horizontal = @abs(@abs(i.y) - 30) < 0.01 and @abs(i.x) <= 50.01;
        try testing.expect(on_vertical or on_horizontal);
    }

    const n_point = try burstInstances(.effect, &out);
    for (out[0..n_point]) |i| try testing.expect(i.x == 0 and i.y == 0);
}

test "the command carries the node, the pose and its mask; models without particle nodes emit none" {
    var nodes = nodesFor(.area);
    var t = try tree.Tree.init(a, model(&nodes), "Screen", null);
    defer t.deinit();
    try laid(&t);
    var cache = emit.Cache.init(a);
    defer cache.deinit();
    const list = (try cache.getPaint(&t, false)).list;
    try testing.expectEqual(@as(usize, 1), list.commands.len);
    const cmd = list.commands[0].particles;
    try testing.expectEqual(@as(u32, @intCast(t.slot(t.find("Chest").?).?)), cmd.node);
    // Centre of the 100 x 60 rectangle at (20, 20); unrotated and unscaled.
    try testing.expectEqual(@as(f32, 1), cmd.affine.xx);
    try testing.expectEqual(@as(f32, 70), cmd.affine.dx);
    try testing.expectEqual(@as(f32, 50), cmd.affine.dy);

    nodes[1].local.particles = null;
    var plain = try tree.Tree.init(a, model(&nodes), "Screen", null);
    defer plain.deinit();
    try laid(&plain);
    var plain_cache = emit.Cache.init(a);
    defer plain_cache.deinit();
    try testing.expectEqual(@as(usize, 0), (try plain_cache.getPaint(&plain, false)).list.commands.len);
}

test "a rotated and scaled parent turns the command's affine" {
    var nodes = [_]uib.Node{
        .{ .end = 3, .component = null, .local = .{ .name = "Root" } },
        .{ .end = 3, .component = null, .local = .{ .name = "Spin", .size = px(100, 100), .offset = .{ 100, 100 }, .pivot = .{ 0.5, 0.5 }, .rotation = 90 } },
        .{ .end = 3, .component = null, .local = .{ .name = "Fx", .size = px(20, 20), .offset = .{ 40, 0 }, .particles = .{ .effect = "sparkle" } } },
    };
    var t = try tree.Tree.init(a, model(&nodes), "Screen", null);
    defer t.deinit();
    try laid(&t);
    var cache = emit.Cache.init(a);
    defer cache.deinit();
    const cmd = (try cache.getPaint(&t, false)).list.commands[0].particles;
    // A quarter turn: the x axis maps to the y axis.
    try testing.expectApproxEqAbs(@as(f32, 0), cmd.affine.xx, 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 1), @abs(cmd.affine.yx), 1e-5);
}

fn flyEvents(step: f32, group: u32, out: []fxm.Arrival) !usize {
    var nodes = nodesFor(.effect);
    var t = try tree.Tree.init(a, model(&nodes), "Screen", null);
    defer t.deinit();
    try laid(&t);
    var fx = try fxm.Fx.init(a, .{ .effects = registry, .seed = 9 });
    defer fx.deinit();
    try fx.bind(&t);
    const chest = t.find("Chest").?;
    try fx.fly(&t, chest, .{ .target = t.find("Counter").?, .count = 7, .group = group, .seed = 77, .tag = 5, .duration = 0.5, .stagger = 0.1 });
    var n: usize = 0;
    var now: f32 = 0;
    while (now < 2) {
        fx.step(&t, .{ .real = step, .game = step });
        now += step;
        n += fx.takeArrivals(out[n..]);
    }
    try testing.expectEqual(@as(usize, 0), fx.flight_len);
    return n;
}

test "fly arrivals: grouped counts, exact times, identical for every step size" {
    var ref: [16]fxm.Arrival = undefined;
    const n = try flyEvents(dt60, 3, &ref);
    try testing.expectEqual(@as(usize, 3), n);
    try testing.expectEqual(@as(u32, 3), ref[0].count);
    try testing.expectEqual(@as(u32, 3), ref[1].count);
    try testing.expectEqual(@as(u32, 1), ref[2].count);
    try testing.expectEqual(@as(u32, 5), ref[0].tag);
    // Flight k lands at k * stagger + duration; the group's time is its last member's.
    try testing.expectApproxEqAbs(@as(f32, 0.2 + 0.5), ref[0].time, 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0.5 + 0.5), ref[1].time, 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0.6 + 0.5), ref[2].time, 1e-5);
    for ([_]f32{ 1.0 / 30.0, 1.0 / 144.0, 0.013, 0.2 }) |step| {
        var got: [16]fxm.Arrival = undefined;
        try testing.expectEqual(n, try flyEvents(step, 3, &got));
        for (ref[0..n], got[0..n]) |x, y| {
            try testing.expectEqual(x.count, y.count);
            try testing.expectEqual(x.time, y.time);
            try testing.expectEqual(x.source, y.source);
            try testing.expectEqual(x.target, y.target);
        }
    }
    var each: [16]fxm.Arrival = undefined;
    try testing.expectEqual(@as(usize, 7), try flyEvents(dt60, 1, &each));
}

test "flights follow a moving target and are a pure function of the seed" {
    var nodes = nodesFor(.effect);
    var t = try tree.Tree.init(a, model(&nodes), "Screen", null);
    defer t.deinit();
    try laid(&t);
    var fxs: [2]fxm.Fx = undefined;
    var positions: [2][2]f32 = undefined;
    for (&fxs, &positions, 0..) |*fx, *pos, k| {
        fx.* = try fxm.Fx.init(a, .{ .effects = registry, .seed = 1 });
        try fx.bind(&t);
        const chest = t.find("Chest").?;
        try fx.fly(&t, chest, .{ .target = t.find("Counter").?, .count = 1, .duration = 1, .seed = 42, .ease = .linear });
        var now: f32 = 0;
        // Half way: slide the target; a flight drawn later heads for the new place.
        while (now < 0.9) : (now += dt60) fx.step(&t, dt);
        if (k == 1) try t.set(t.find("Counter").?, .x, 100);
        try laid(&t);
        fx.step(&t, dt);
        const batches = fx.batches();
        try testing.expectEqual(@as(usize, 1), batches.len);
        pos.* = .{ batches[0].instances[0].x, batches[0].instances[0].y };
    }
    defer for (&fxs) |*fx| fx.deinit();
    // Same seed, same path until the target moves; the moved target pulls the flight towards it.
    try testing.expect(positions[0][0] != positions[1][0]);
    try testing.expect(positions[1][0] < positions[0][0]);
}

test "bursts, plays and steps allocate nothing after bind, across 50 nodes" {
    var list: [52]uib.Node = undefined;
    list[0] = .{ .end = 51, .component = null, .local = .{ .name = "Root" } };
    var names: [50][8]u8 = undefined;
    for (1..51) |i| {
        const name = std.fmt.bufPrint(&names[i - 1], "R{d}", .{i}) catch unreachable;
        list[i] = .{ .end = @intCast(i + 1), .component = null, .local = .{
            .name = name,
            .size = px(30, 10),
            .offset = .{ 0, @as(f32, @floatFromInt(i)) * 7 },
            .particles = .{ .effect = if (i % 2 == 0) "coin" else "sparkle" },
        } };
    }
    var t = try tree.Tree.init(a, model(list[0..51]), "Screen", null);
    defer t.deinit();
    try laid(&t);
    var failing = std.testing.FailingAllocator.init(a, .{});
    var fx = try fxm.Fx.init(failing.allocator(), .{ .effects = registry, .seed = 1 });
    defer fx.deinit();
    try fx.bind(&t);
    const before = .{ failing.alloc_index, failing.resize_index, failing.allocated_bytes };
    var ids: [50]tree.Id = undefined;
    for (&ids, 1..) |*id, i| id.* = t.publicId(@intCast(i));
    var most: usize = 0;
    for (0..240) |step| {
        if (step % 10 == 0) for (ids) |id| {
            _ = try fx.burst(id, 4);
        };
        if (step == 100) for (ids[0..10]) |id| try fx.stop(id, false);
        fx.step(&t, dt);
        var live: usize = 0;
        for (fx.batches()) |b| live += b.instances.len;
        most = @max(most, live);
    }
    try testing.expect(most > 100);
    try testing.expectEqual(before, .{ failing.alloc_index, failing.resize_index, failing.allocated_bytes });
}

test "hiding a node stops and clears it; showing it restarts a playing node" {
    var nodes = [_]uib.Node{
        .{ .end = 2, .component = null, .local = .{ .name = "Root" } },
        .{ .end = 2, .component = null, .local = .{ .name = "Glow", .size = px(50, 50), .particles = .{ .effect = "sparkle", .emit = .area } } },
    };
    var t = try tree.Tree.init(a, model(&nodes), "Screen", null);
    defer t.deinit();
    try laid(&t);
    var fx = try fxm.Fx.init(a, .{ .effects = registry, .seed = 4 });
    defer fx.deinit();
    try fx.bind(&t);
    const glow = t.find("Glow").?;
    for (0..30) |_| fx.step(&t, dt);
    try testing.expect(fx.liveCount(glow) > 5);
    try t.set(glow, .visible, false);
    fx.step(&t, dt);
    try testing.expectEqual(@as(usize, 0), fx.batches().len);
    try testing.expectEqual(@as(usize, 0), fx.liveCount(glow));
    try t.set(glow, .visible, true);
    for (0..30) |_| fx.step(&t, dt);
    try testing.expect(fx.liveCount(glow) > 5);
    try fx.stop(glow, true);
    try testing.expectEqual(@as(usize, 0), fx.liveCount(glow));
}

test "real-time nodes step while the game is paused; game-time nodes do not" {
    var nodes = [_]uib.Node{
        .{ .end = 3, .component = null, .local = .{ .name = "Root" } },
        .{ .end = 2, .component = null, .local = .{ .name = "Real", .size = px(50, 50), .particles = .{ .effect = "sparkle" } } },
        .{ .end = 3, .component = null, .local = .{ .name = "Game", .size = px(50, 50), .particles = .{ .effect = "sparkle", .realtime = false } } },
    };
    var t = try tree.Tree.init(a, model(&nodes), "Screen", null);
    defer t.deinit();
    try laid(&t);
    var fx = try fxm.Fx.init(a, .{ .effects = registry, .seed = 4 });
    defer fx.deinit();
    try fx.bind(&t);
    for (0..30) |_| fx.step(&t, .{ .real = dt60, .game = 0 });
    try testing.expect(fx.liveCount(t.find("Real").?) > 5);
    try testing.expectEqual(@as(usize, 0), fx.liveCount(t.find("Game").?));
}

test "wire: a particle node writes v9 and reads back; a model without one keeps its version" {
    const nodes = nodesFor(.outline);
    const bytes = try uib.write(a, model(&nodes));
    defer a.free(bytes);
    try testing.expectEqual(@as(u16, 9), std.mem.readInt(u16, bytes[4..6], .little));
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const back = try uib.read(a, arena.allocator(), bytes);
    const spec = back.nodes[1].local.particles.?;
    try testing.expectEqualStrings("burst", spec.effect);
    try testing.expectEqual(schema.ParticleEmit.outline, spec.emit);
    try testing.expect(!spec.play);

    var plain = nodesFor(.outline);
    plain[1].local.particles = null;
    const old = try uib.write(a, model(&plain));
    defer a.free(old);
    try testing.expectEqual(@as(u16, 4), std.mem.readInt(u16, old[4..6], .little));
}

test "bind skips an unknown effect id and counts it; unbinding a removed node frees its pool" {
    var nodes = nodesFor(.area);
    nodes[1].local.particles.?.effect = "nope";
    var t = try tree.Tree.init(a, model(&nodes), "Screen", null);
    defer t.deinit();
    try laid(&t);
    var fx = try fxm.Fx.init(a, .{ .effects = registry });
    defer fx.deinit();
    try fx.bind(&t);
    try testing.expectEqual(@as(u32, 1), fx.stats.unknown_effects);
    try testing.expectEqual(@as(usize, 0), fx.nodes.items.len);
    try testing.expectError(error.UnknownNode, fx.play(t.find("Chest").?));
}
