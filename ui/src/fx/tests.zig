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

/// A model borrows its documents: they live in static storage, not in the helper's frame.
const documents = [_]uib.Document{doc()};

fn model(nodes: []const uib.Node) uib.Model {
    return .{ .textures = &.{}, .documents = &documents, .nodes = nodes };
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
    _ = try fx.step(&t, view, dt);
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
    try fx.fly(&t, view, chest, .{ .target = t.find("Counter").?, .count = 7, .group = group, .seed = 77, .tag = 5, .duration = 0.5, .stagger = 0.1 });
    var n: usize = 0;
    var now: f32 = 0;
    while (now < 2) {
        _ = try fx.step(&t, view, .{ .real = step, .game = step });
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
    try testing.expectApproxEqAbs(@as(f64, @as(f32, 0.2 + 0.5)), ref[0].time, 1e-5);
    try testing.expectApproxEqAbs(@as(f64, @as(f32, 0.5 + 0.5)), ref[1].time, 1e-5);
    try testing.expectApproxEqAbs(@as(f64, @as(f32, 0.6 + 0.5)), ref[2].time, 1e-5);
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
        try fx.fly(&t, view, chest, .{ .target = t.find("Counter").?, .count = 1, .duration = 1, .seed = 42, .ease = .linear });
        var now: f32 = 0;
        // Half way: slide the target; a flight drawn later heads for the new place.
        while (now < 0.9) : (now += dt60) _ = try fx.step(&t, view, dt);
        if (k == 1) try t.set(t.find("Counter").?, .x, 100);
        try laid(&t);
        _ = try fx.step(&t, view, dt);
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
        _ = try fx.step(&t, view, dt);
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
    for (0..30) |_| _ = try fx.step(&t, view, dt);
    try testing.expect(fx.liveCount(glow) > 5);
    try t.set(glow, .visible, false);
    _ = try fx.step(&t, view, dt);
    try testing.expectEqual(@as(usize, 0), fx.batches().len);
    try testing.expectEqual(@as(usize, 0), fx.liveCount(glow));
    try t.set(glow, .visible, true);
    for (0..30) |_| _ = try fx.step(&t, view, dt);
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
    for (0..30) |_| _ = try fx.step(&t, view, .{ .real = dt60, .game = 0 });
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

test "bind skips an unknown effect id and counts it" {
    var nodes = nodesFor(.area);
    nodes[1].local.particles.?.effect = "nope";
    var t = try tree.Tree.init(a, model(&nodes), "Screen", null);
    defer t.deinit();
    var fx = try fxm.Fx.init(a, .{ .effects = registry });
    defer fx.deinit();
    try fx.bind(&t);
    try testing.expectEqual(@as(u32, 1), fx.stats.unknown_effects);
    try testing.expectEqual(@as(usize, 0), fx.nodes.items.len);
    try testing.expectError(error.UnknownNode, fx.play(t.find("Chest").?));
}

test "step and fly work before the tree's first layout and lay it out for the view they are given" {
    const nodes = nodesFor(.area);
    var t = try tree.Tree.init(a, model(&nodes), "Screen", null);
    defer t.deinit();
    try testing.expect(t.view == null);
    var fx = try fxm.Fx.init(a, .{ .effects = registry, .seed = 2 });
    defer fx.deinit();
    try fx.bind(&t);
    const chest = t.find("Chest").?;
    try testing.expect(try fx.burst(chest, 5));
    _ = try fx.step(&t, view, dt);
    try testing.expectEqual(@as(usize, 1), fx.batches().len);
    try testing.expect(t.view != null);

    // fly before any layout, then a step with another view: the tree follows the view it is given.
    var fresh = try tree.Tree.init(a, model(&nodes), "Screen", null);
    defer fresh.deinit();
    var fx2 = try fxm.Fx.init(a, .{ .effects = registry, .seed = 2 });
    defer fx2.deinit();
    try fx2.bind(&fresh);
    try fx2.fly(&fresh, view, fresh.find("Chest").?, .{ .target = fresh.find("Counter").?, .count = 2 });
    const wide: tree.Tree.View = .{ .reference = .{ 400, 400 }, .pixels = .{ 800, 800 } };
    _ = try fx2.step(&fresh, wide, dt);
    try testing.expectEqual(@as(f32, 800), fresh.view.?.pixels[0]);
    try testing.expectEqual(@as(usize, 1), fx2.batches().len);
}

fn rowModel() uib.Model {
    const rows = struct {
        const nodes = [_]uib.Node{
            .{ .end = 1, .component = null, .local = .{ .name = "Root" } },
            .{ .end = 3, .component = null, .local = .{ .name = "Row", .size = px(40, 24) } },
            .{ .end = 3, .component = null, .local = .{ .name = "Glow", .size = px(30, 20), .particles = .{ .effect = "sparkle", .emit = .area } } },
        };
        const docs = [_]uib.Document{
            .{ .name = "Screen", .kind = .screen, .canvas = view.reference, .base = null, .root = 0, .exposes = &.{}, .states = &.{}, .behaviors = &.{} },
            .{ .name = "Row", .kind = .component, .canvas = view.reference, .base = null, .root = 1, .exposes = &.{}, .states = &.{}, .behaviors = &.{} },
        };
    };
    return .{ .textures = &.{}, .documents = &rows.docs, .nodes = &rows.nodes };
}

test "a node whose slot is recycled never draws at the stale index" {
    var t = try tree.Tree.init(a, rowModel(), "Screen", null);
    defer t.deinit();
    try t.reserve("Row", 1);
    var fx = try fxm.Fx.init(a, .{ .effects = registry, .seed = 6 });
    defer fx.deinit();
    const first = try t.addItem(0, "Row");
    const glow = try t.itemNode(first, 1);
    try fx.bind(&t);
    for (0..30) |_| _ = try fx.step(&t, view, dt);
    try testing.expect(fx.liveCount(glow) > 3);
    try testing.expectEqual(@as(usize, 1), fx.batches().len);

    try t.removeItem(first);
    _ = try fx.step(&t, view, dt);
    try testing.expectEqual(@as(usize, 0), fx.batches().len);
    try testing.expectEqual(@as(usize, 0), fx.liveCount(glow));
    // The pool hands the slot to a new item that is not bound: it must draw nothing, and the old node stays inert.
    const second = try t.addItem(0, "Row");
    try testing.expectEqual(@as(u32, @truncate(t.itemNode(second, 1) catch unreachable)), @as(u32, @truncate(glow)));
    for (0..10) |_| _ = try fx.step(&t, view, dt);
    try testing.expectEqual(@as(usize, 0), fx.batches().len);
    try testing.expect(!fx.active(glow));
    // Bound, the new item plays; the dead node is released.
    try fx.bind(&t);
    try testing.expectEqual(@as(usize, 1), fx.nodes.items.len);
    for (0..30) |_| _ = try fx.step(&t, view, dt);
    try testing.expectEqual(@as(usize, 1), fx.batches().len);
}

const stage_nodes = [_]uib.Node{
    .{ .end = 6, .component = null, .local = .{ .name = "Root" } },
    .{ .end = 4, .component = null, .local = .{ .name = "List", .size = px(200, 200), .clip = true } },
    .{ .end = 3, .component = null, .local = .{ .name = "Chest", .size = px(40, 20), .offset = .{ 10, 10 }, .particles = .{ .effect = "sparkle", .play = false } } },
    .{ .end = 4, .component = null, .local = .{ .name = "Counter", .size = px(20, 20), .offset = .{ 100, 150 } } },
    .{ .end = 5, .component = null, .local = .{ .name = "Overlay", .size = px(400, 400), .particles = .{ .effect = "sparkle", .play = false } } },
    .{ .end = 6, .component = null, .local = .{ .name = "Header", .size = px(60, 20), .offset = .{ 300, 10 } } },
};

test "flights draw in the batch of their host node, placed in its space" {
    var nodes = stage_nodes;
    var t = try tree.Tree.init(a, model(&nodes), "Screen", null);
    defer t.deinit();
    var fx = try fxm.Fx.init(a, .{ .effects = registry, .seed = 8 });
    defer fx.deinit();
    try fx.bind(&t);
    const chest = t.find("List/Chest").?;
    const overlay = t.find("Overlay").?;
    try fx.fly(&t, view, chest, .{ .target = t.find("Header").?, .count = 1, .duration = 10, .ease = .linear, .spread = 0, .layer = overlay });
    _ = try fx.step(&t, view, dt);
    const b = fx.batches();
    try testing.expectEqual(@as(usize, 1), b.len);
    try testing.expectEqual(@as(u32, @intCast(t.slot(overlay).?)), b[0].node);
    // At the start the flight sits on the chest's centre (30, 20), in the overlay's local space (centre 200, 200).
    try testing.expectApproxEqAbs(@as(f32, 30 - 200), b[0].instances[0].x, 3);
    try testing.expectApproxEqAbs(@as(f32, 20 - 200), b[0].instances[0].y, 3);

    // The source hidden (or culled) does not take the flight with it, and a host that is not a particle node is refused.
    try t.set(chest, .visible, false);
    _ = try fx.step(&t, view, dt);
    try testing.expectEqual(@as(usize, 1), fx.batches().len);
    try testing.expectError(error.NotParticleNode, fx.fly(&t, view, t.find("Overlay").?, .{ .target = t.find("Header").?, .count = 1, .layer = t.find("List/Counter").? }));

    // No layer, no common particle ancestor: the source hosts. A particle ancestor of both hosts instead.
    var plain = try tree.Tree.init(a, model(&nodes), "Screen", null);
    defer plain.deinit();
    var fx2 = try fxm.Fx.init(a, .{ .effects = registry, .seed = 8 });
    defer fx2.deinit();
    try fx2.bind(&plain);
    try fx2.fly(&plain, view, plain.find("List/Chest").?, .{ .target = plain.find("Header").?, .count = 1, .duration = 10 });
    _ = try fx2.step(&plain, view, dt);
    try testing.expectEqual(@as(u32, @intCast(plain.slot(plain.find("List/Chest").?).?)), fx2.batches()[0].node);

    var inside = nodes;
    inside[1].local.particles = .{ .effect = "sparkle", .play = false };
    var nested = try tree.Tree.init(a, model(&inside), "Screen", null);
    defer nested.deinit();
    var fx3 = try fxm.Fx.init(a, .{ .effects = registry, .seed = 8 });
    defer fx3.deinit();
    try fx3.bind(&nested);
    try fx3.fly(&nested, view, nested.find("List/Chest").?, .{ .target = nested.find("List/Counter").?, .count = 1, .duration = 10 });
    _ = try fx3.step(&nested, view, dt);
    try testing.expectEqual(@as(u32, @intCast(nested.slot(nested.find("List").?).?)), fx3.batches()[0].node);
}

test "arrivals of different requests come in landing order, whatever the step size" {
    for ([_]f32{ dt60, 1.0 / 7.0, 1 }) |step| {
        var nodes = nodesFor(.effect);
        var t = try tree.Tree.init(a, model(&nodes), "Screen", null);
        defer t.deinit();
        var fx = try fxm.Fx.init(a, .{ .effects = registry, .seed = 9 });
        defer fx.deinit();
        try fx.bind(&t);
        const chest = t.find("Chest").?;
        const counter = t.find("Counter").?;
        try fx.fly(&t, view, chest, .{ .target = counter, .count = 1, .duration = 0.7, .tag = 1, .seed = 1 });
        try fx.fly(&t, view, chest, .{ .target = counter, .count = 1, .duration = 0.3, .tag = 2, .seed = 2 });
        var got: [4]fxm.Arrival = undefined;
        var n: usize = 0;
        var now: f32 = 0;
        while (now < 2) : (now += step) {
            _ = try fx.step(&t, view, .{ .real = step, .game = step });
            n += fx.takeArrivals(got[n..]);
        }
        try testing.expectEqual(@as(usize, 2), n);
        try testing.expectEqual(@as(u32, 2), got[0].tag);
        try testing.expectEqual(@as(u32, 1), got[1].tag);
        try testing.expectEqual(@as(f64, @as(f32, 0.3)), got[0].time);
        try testing.expectEqual(@as(f64, @as(f32, 0.7)), got[1].time);
    }
}

const death_effect: particles.Effect = .{
    .lifetime = .{ .constant = 0.2 },
    .emission = .{ .bursts = &.{.{ .count = 20 }} },
    .max_particles = 32,
    .sub_emitters = .{ .on_death = &.{.{ .effect = .{
        .lifetime = .{ .constant = 0.3 },
        .emission = .{ .bursts = &.{.{ .count = 3 }} },
        .max_particles = 8,
    } }} },
};

test "the pools cover an effect with sub-emitters: every death plays a child" {
    const entries: []const fxm.Entry = &.{.{ .id = "death", .effect = &death_effect }};
    var nodes = nodesFor(.effect);
    nodes[1].local.particles.?.effect = "death";
    var t = try tree.Tree.init(a, model(&nodes), "Screen", null);
    defer t.deinit();
    var fx = try fxm.Fx.init(a, .{ .effects = entries, .seed = 1 });
    defer fx.deinit();
    try fx.bind(&t);
    const chest = t.find("Chest").?;
    try testing.expect(try fx.burst(chest, 20));
    for (0..60) |_| _ = try fx.step(&t, view, dt);
    const stats = fx.nodes.items[0].system.stats;
    try testing.expectEqual(@as(u64, 0), stats.emitters_dropped);
    try testing.expectEqual(@as(u64, 0), stats.dropped);
    try testing.expectEqual(@as(u64, 20 + 20 * 3), stats.spawned);

    // The override sets the pool, however small.
    var small = try fxm.Fx.init(a, .{ .effects = entries, .seed = 1, .max_emitters_per_node = 3 });
    defer small.deinit();
    try small.bind(&t);
    try testing.expect(try small.burst(chest, 20));
    for (0..60) |_| _ = try small.step(&t, view, dt);
    try testing.expect(small.nodes.items[0].system.stats.emitters_dropped > 0);
}

test "burst slots are never overwritten, and a hidden node drops its bursts" {
    var nodes = nodesFor(.area);
    var t = try tree.Tree.init(a, model(&nodes), "Screen", null);
    defer t.deinit();
    var fx = try fxm.Fx.init(a, .{ .effects = registry, .seed = 3, .bursts_per_node = 2 });
    defer fx.deinit();
    try fx.bind(&t);
    const chest = t.find("Chest").?;
    try testing.expect(try fx.burst(chest, 10));
    try testing.expect(try fx.burst(chest, 20));
    _ = try fx.step(&t, view, dt);
    try testing.expectEqual(@as(usize, 30), fx.liveCount(chest));
    // Both slots hold particles that live for 10 s: a third burst is refused and the running ones keep their count.
    try testing.expect(!try fx.burst(chest, 40));
    _ = try fx.step(&t, view, dt);
    try testing.expectEqual(@as(usize, 30), fx.liveCount(chest));
    try testing.expectEqual(@as(u64, 2), fx.stats.bursts);

    try t.set(chest, .visible, false);
    _ = try fx.step(&t, view, dt);
    try testing.expect(!try fx.burst(chest, 5));
    try t.set(chest, .visible, true);
    _ = try fx.step(&t, view, dt);
    try testing.expect(try fx.burst(chest, 5));
}

test "rebinding keeps what stays, restarts a changed node and frees a removed one, on a new tree too" {
    var nodes = [_]uib.Node{
        .{ .end = 4, .component = null, .local = .{ .name = "Root" } },
        .{ .end = 2, .component = null, .local = .{ .name = "A", .size = px(40, 40), .particles = .{ .effect = "burst", .emit = .area, .play = false } } },
        .{ .end = 3, .component = null, .local = .{ .name = "B", .size = px(40, 40), .offset = .{ 50, 0 }, .particles = .{ .effect = "burst", .play = false } } },
        .{ .end = 4, .component = null, .local = .{ .name = "C", .size = px(40, 40), .offset = .{ 100, 0 }, .particles = .{ .effect = "burst", .play = false } } },
    };
    var t = try tree.Tree.init(a, model(&nodes), "Screen", null);
    defer t.deinit();
    var fx = try fxm.Fx.init(a, .{ .effects = registry, .seed = 5 });
    defer fx.deinit();
    try fx.bind(&t);
    try testing.expectEqual(@as(usize, 3), fx.nodes.items.len);
    const ids = .{ t.find("A").?, t.find("B").?, t.find("C").? };
    inline for (ids) |id| try testing.expect(try fx.burst(id, 10));
    _ = try fx.step(&t, view, dt);

    // The same tree again: everything stays, state included.
    try fx.bind(&t);
    inline for (ids) |id| try testing.expectEqual(@as(usize, 10), fx.liveCount(id));

    // A reloaded tree where A's emission changed and C is gone.
    var reloaded_nodes = [_]uib.Node{
        .{ .end = 3, .component = null, .local = .{ .name = "Root" } },
        .{ .end = 2, .component = null, .local = .{ .name = "A", .size = px(40, 40), .particles = .{ .effect = "burst", .emit = .outline, .play = false } } },
        .{ .end = 3, .component = null, .local = .{ .name = "B", .size = px(40, 40), .offset = .{ 50, 0 }, .particles = .{ .effect = "burst", .play = false } } },
    };
    var next = try tree.Tree.init(a, model(&reloaded_nodes), "Screen", null);
    defer next.deinit();
    try fx.bind(&next);
    try testing.expectEqual(@as(usize, 2), fx.nodes.items.len);
    try testing.expectEqual(@as(usize, 0), fx.liveCount(ids[0])); // restarted
    try testing.expectEqual(@as(usize, 10), fx.liveCount(ids[1])); // kept
    try testing.expectEqual(@as(usize, 0), fx.liveCount(ids[2])); // gone
    try testing.expectError(error.UnknownNode, fx.play(ids[2]));
    _ = try fx.step(&next, view, dt);
    try testing.expectEqual(@as(usize, 1), fx.batches().len);
    try testing.expectEqual(@as(u32, 2), fx.batches()[0].node);
}

test "setEffects: flights stop referring to the old definitions, and ones whose effect left the registry land undrawn" {
    var live = coin_effect;
    const old_entries = [_]fxm.Entry{.{ .id = "coin", .effect = &live }};
    var nodes = nodesFor(.effect);
    nodes[1].local.particles.?.effect = "coin";
    var t = try tree.Tree.init(a, model(&nodes), "Screen", null);
    defer t.deinit();
    var fx = try fxm.Fx.init(a, .{ .effects = &old_entries, .seed = 4 });
    defer fx.deinit();
    try fx.bind(&t);
    const chest = t.find("Chest").?;
    try fx.fly(&t, view, chest, .{ .target = t.find("Counter").?, .count = 2, .duration = 1, .ease = .linear, .stagger = 0 });
    for (0..10) |_| _ = try fx.step(&t, view, dt);

    var replaced = coin_effect;
    replaced.size = .{ .constant = 20 };
    const new_entries = [_]fxm.Entry{.{ .id = "coin", .effect = &replaced }};
    try fx.setEffects(&t, &new_entries);
    live = undefined; // the old definition is gone
    _ = try fx.step(&t, view, dt);
    try testing.expectEqual(@as(usize, 1), fx.batches().len);
    try testing.expectApproxEqAbs(@as(f32, 20), fx.batches()[0].instances[0].size, 1e-4);

    // The effect leaves the registry: the node goes, the two flights keep their time and arrive undrawn.
    try fx.setEffects(&t, &.{});
    var got: [4]fxm.Arrival = undefined;
    var n: usize = 0;
    for (0..80) |_| {
        _ = try fx.step(&t, view, dt);
        try testing.expectEqual(@as(usize, 0), fx.batches().len);
        n += fx.takeArrivals(got[n..]);
    }
    try testing.expectEqual(@as(usize, 2), n);
}

test "a bind that cannot reserve its buffers leaves the Fx inert, and every call stays safe" {
    var nodes = nodesFor(.area);
    var t = try tree.Tree.init(a, model(&nodes), "Screen", null);
    defer t.deinit();
    for (0..24) |k| {
        var failing = std.testing.FailingAllocator.init(a, .{});
        var fx = try fxm.Fx.init(failing.allocator(), .{ .effects = registry, .seed = 1 });
        defer fx.deinit();
        failing.fail_index = failing.alloc_index + k;
        fx.bind(&t) catch {
            _ = try fx.step(&t, view, dt);
            try testing.expectEqual(@as(usize, 0), fx.batches().len);
            _ = fx.fly(&t, view, t.find("Chest").?, .{ .target = t.find("Counter").?, .count = 1 }) catch {};
            _ = try fx.step(&t, view, dt);
            continue;
        };
        _ = try fx.step(&t, view, dt);
    }
}

const big_child: particles.Effect = .{
    .lifetime = .{ .constant = 0.3 },
    .emission = .{ .bursts = &.{.{ .count = 256 }} },
    .max_particles = 256,
};
const big_death: particles.Effect = .{
    .lifetime = .{ .constant = 0.2 },
    .emission = .{ .bursts = &.{.{ .count = 256 }} },
    .max_particles = 256,
    .sub_emitters = .{ .on_death = &.{.{ .effect = big_child }} },
};

test "a node's particle pool is capped, and what does not fit is counted as dropped" {
    const entries: []const fxm.Entry = &.{.{ .id = "big", .effect = &big_death }};
    var nodes = nodesFor(.effect);
    nodes[1].local.particles.?.effect = "big";
    var t = try tree.Tree.init(a, model(&nodes), "Screen", null);
    defer t.deinit();
    const chest = t.find("Chest").?;
    // 256 parents die and each starts a 256-particle child: 65,536 children against the default cap of 4,096.
    var fx = try fxm.Fx.init(a, .{ .effects = entries, .seed = 1 });
    defer fx.deinit();
    try fx.bind(&t);
    try testing.expect(fx.nodes.items[0].system.particles.capacity <= 4096);
    try testing.expect(try fx.burst(chest, 256));
    var peak: usize = 0;
    for (0..60) |_| {
        _ = try fx.step(&t, view, dt);
        peak = @max(peak, fx.liveCount(chest));
    }
    try testing.expect(peak <= 4096);
    try testing.expect(fx.nodes.items[0].system.stats.dropped > 0);

    // The cap is an option, and the sub-emitter share follows the emitters actually reserved.
    var small = try fxm.Fx.init(a, .{ .effects = entries, .seed = 1, .max_particles_per_node = 300 });
    defer small.deinit();
    try small.bind(&t);
    try testing.expect(small.nodes.items[0].system.particles.capacity <= 300);
    var few = try fxm.Fx.init(a, .{ .effects = entries, .seed = 1, .max_emitters_per_node = 9 });
    defer few.deinit();
    try few.bind(&t);
    // 1 main + 8 burst slots and no sub-emitter emitter: the pool holds the node's own particles and a burst's worth.
    try testing.expect(few.nodes.items[0].system.particles.capacity <= 3 * 256 + 256);
}

test "setEffects follows the flights of a registry edited in place" {
    var edited = [_]fxm.Entry{.{ .id = "coin", .effect = &coin_effect }};
    var nodes = nodesFor(.effect);
    nodes[1].local.particles.?.effect = "coin";
    var t = try tree.Tree.init(a, model(&nodes), "Screen", null);
    defer t.deinit();
    var fx = try fxm.Fx.init(a, .{ .effects = &edited, .seed = 4 });
    defer fx.deinit();
    try fx.bind(&t);
    try fx.fly(&t, view, t.find("Chest").?, .{ .target = t.find("Counter").?, .count = 2, .duration = 1, .ease = .linear, .stagger = 0 });
    _ = try fx.step(&t, view, dt);
    var bigger = coin_effect;
    bigger.size = .{ .constant = 30 };
    edited[0].effect = &bigger; // the same slice, a new definition
    try fx.setEffects(&t, &edited);
    _ = try fx.step(&t, view, dt);
    try testing.expectEqual(@as(usize, 1), fx.batches().len);
    try testing.expectEqual(@as(usize, 2), fx.batches()[0].instances.len);
    try testing.expectApproxEqAbs(@as(f32, 30), fx.batches()[0].instances[0].size, 1e-4);
}

test "arrivals across real and game time order by how long before the end of the step each landed" {
    var nodes = [_]uib.Node{
        .{ .end = 4, .component = null, .local = .{ .name = "Root" } },
        .{ .end = 2, .component = null, .local = .{ .name = "Real", .size = px(20, 20), .particles = .{ .effect = "coin", .play = false } } },
        .{ .end = 3, .component = null, .local = .{ .name = "Game", .size = px(20, 20), .offset = .{ 50, 0 }, .particles = .{ .effect = "coin", .play = false, .realtime = false } } },
        .{ .end = 4, .component = null, .local = .{ .name = "Counter", .size = px(20, 20), .offset = .{ 200, 200 } } },
    };
    var t = try tree.Tree.init(a, model(&nodes), "Screen", null);
    defer t.deinit();
    var fx = try fxm.Fx.init(a, .{ .effects = registry, .seed = 2 });
    defer fx.deinit();
    try fx.bind(&t);
    const counter = t.find("Counter").?;
    // Real lands at 0.5 s of real time, game at 0.9 s of game time. One step of 0.55 real and 1.0 game seconds finishes
    // both: the real one landed 0.05 s before the end of the step and the game one 0.1 s, so the game one came first,
    // although its raw time is later.
    try fx.fly(&t, view, t.find("Real").?, .{ .target = counter, .count = 1, .duration = 0.5, .tag = 1 });
    try fx.fly(&t, view, t.find("Game").?, .{ .target = counter, .count = 1, .duration = 0.9, .tag = 2 });
    _ = try fx.step(&t, view, .{ .real = 0.55, .game = 1.0 });
    var got: [2]fxm.Arrival = undefined;
    try testing.expectEqual(@as(usize, 2), fx.takeArrivals(&got));
    try testing.expectEqual(@as(u32, 2), got[0].tag);
    try testing.expectEqual(@as(u32, 1), got[1].tag);
}

test "step reports whether the layout ran, and does nothing before a bind" {
    var nodes = nodesFor(.effect);
    var t = try tree.Tree.init(a, model(&nodes), "Screen", null);
    defer t.deinit();
    var fx = try fxm.Fx.init(a, .{ .effects = registry, .seed = 2 });
    defer fx.deinit();
    try testing.expect(!try fx.step(&t, view, dt)); // not bound: nothing ran
    try fx.bind(&t);
    try testing.expect(try fx.step(&t, view, dt)); // the first layout
    try testing.expect(!try fx.step(&t, view, dt)); // nothing changed
    var wide = view;
    wide.pixels = .{ 800, 400 };
    try testing.expect(try fx.step(&t, wide, dt)); // a new view lays out again
}

test "flights hosted under a rotated, mirrored parent start where the source is on the canvas" {
    var nodes = [_]uib.Node{
        .{ .end = 5, .component = null, .local = .{ .name = "Root" } },
        .{ .end = 3, .component = null, .local = .{ .name = "Parent", .size = px(200, 200), .offset = .{ 50, 50 } } },
        .{ .end = 3, .component = null, .local = .{ .name = "Host", .size = px(100, 100), .offset = .{ 20, 30 }, .particles = .{ .effect = "sparkle", .play = false } } },
        .{ .end = 4, .component = null, .local = .{ .name = "Chest", .size = px(40, 20), .offset = .{ 300, 40 }, .particles = .{ .effect = "sparkle", .play = false } } },
        .{ .end = 5, .component = null, .local = .{ .name = "Counter", .size = px(20, 20), .offset = .{ 100, 300 } } },
    };
    var t = try tree.Tree.init(a, model(&nodes), "Screen", null);
    defer t.deinit();
    var fx = try fxm.Fx.init(a, .{ .effects = registry, .seed = 8 });
    defer fx.deinit();
    try fx.bind(&t);
    const parent = t.find("Parent").?;
    const host = t.find("Parent/Host").?;
    const chest = t.find("Chest").?;
    try t.setPaintTransform(parent, .{ .sx = -1, .rotation = 30 });
    try fx.fly(&t, view, chest, .{ .target = t.find("Counter").?, .count = 1, .duration = 100, .ease = .linear, .spread = 0, .layer = host });
    _ = try fx.step(&t, view, dt);
    const b = fx.batches();
    try testing.expectEqual(@as(usize, 1), b.len);
    const hi = t.slot(host).?;
    try testing.expectEqual(@as(u32, @intCast(hi)), b[0].node);
    // Back through the host's paint map (the forward map of `paint.Paint`): local pixels from its centre to the canvas.
    const map = emit.paintGeometry(&t, hi).map;
    try testing.expect(map.rotated);
    const rect = t.nodes[hi].rect;
    const lx: f64 = @as(f64, b[0].instances[0].x) + rect.x + rect.w / 2;
    const ly: f64 = @as(f64, b[0].instances[0].y) + rect.y + rect.h / 2;
    const cx = map.sx * lx + map.xy * ly + map.dx;
    const cy = map.yx * lx + map.sy * ly + map.dy;
    const src = t.nodes[t.slot(chest).?].rect;
    // One tick into a 100 s linear flight: still on the source's centre.
    try testing.expectApproxEqAbs(@as(f64, src.x + src.w / 2), cx, 1);
    try testing.expectApproxEqAbs(@as(f64, src.y + src.h / 2), cy, 1);
}
