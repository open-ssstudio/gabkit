//! Node fill, filter and tile (docs/ui-stack.md): the commands they add, how a write patches them, and the checks.
const std = @import("std");
const schema = @import("schema.zig");
const uib = @import("uib.zig");
const tree = @import("tree.zig");
const layout = @import("layout.zig");
const emit = @import("emit.zig");
const draw = @import("draw.zig");
const twin = @import("twin.zig");

const testing = std.testing;
const a = testing.allocator;
const view: tree.Tree.View = .{ .reference = .{ 200, 200 }, .pixels = .{ 200, 200 } };
const textures: []const uib.Texture = &.{.{ .path = "art.png", .width = 30, .height = 20 }};

fn px(w: f32, h: f32) schema.Size {
    return .{ .w = .{ .px = w }, .h = .{ .px = h } };
}

fn model(list: []const uib.Node) uib.Model {
    const doc: uib.Document = .{ .name = "Screen", .kind = .screen, .canvas = view.reference, .base = null, .root = 0, .exposes = &.{}, .states = &.{}, .behaviors = &.{} };
    return .{ .textures = textures, .documents = &.{doc}, .nodes = list };
}

// Root > Group (point filter) > Ring (radial fill), Bar (nine-slice, from start), Sky (tile); Plain beside Group.
const nodes: []const uib.Node = &.{
    .{ .end = 6, .component = null, .local = .{ .name = "Root" } },
    .{ .end = 5, .component = null, .local = .{ .name = "Group", .size = px(100, 100), .filter = .point } },
    .{ .end = 3, .component = null, .local = .{ .name = "Ring", .size = px(40, 40), .sprite = .{ .tex = "art.png" }, .fill = .{ .amount = 0.5 } } },
    .{ .end = 4, .component = null, .local = .{ .name = "Bar", .size = px(60, 20), .offset = .{ 0, 50 }, .nine = .{ .tex = "art.png", .border = 4 }, .fill = .{ .amount = 0.5, .kind = .from_start }, .filter = .linear } },
    .{ .end = 5, .component = null, .local = .{ .name = "Sky", .size = px(60, 40), .offset = .{ 0, 80 }, .sprite = .{ .tex = "art.png" }, .tile = .{ .scale = 2, .offset = .{ 0.25, 0 } } } },
    .{ .end = 6, .component = null, .local = .{ .name = "Plain", .size = px(10, 10), .sprite = .{ .tex = "art.png" } } },
};

fn commandOf(list: draw.CommandList, t: *const tree.Tree, path: []const u8) draw.Command {
    return list.commands[t.nodes[t.find(path).?].cmd_begin];
}

test "fill, tile and filter reach the commands, resolved through the ancestors" {
    var t = try tree.Tree.init(a, model(nodes), "Screen", null);
    defer t.deinit();
    var cache = emit.Cache.init(a);
    defer cache.deinit();
    _ = try layout.ensure(&t, view);
    const list = (try cache.get(&t)).list;

    const ring = commandOf(list, &t, "Group/Ring").quad;
    try testing.expectEqual(@as(?draw.Filter, .point), ring.filter);
    try testing.expectEqual(@as(f32, 0.5), ring.fill.?.amount);
    try testing.expect(!ring.isTiled());

    const bar = commandOf(list, &t, "Group/Bar").nine_slice;
    try testing.expectEqual(@as(?draw.Filter, .linear), bar.filter);
    try testing.expectEqual(schema.Fill.Shape.from_start, bar.fill.?.kind);

    const sky = commandOf(list, &t, "Group/Sky").quad;
    try testing.expect(sky.tiled);
    try testing.expect(sky.isTiled());
    try testing.expectEqual(@as(?draw.Filter, .point), sky.filter);
    try testing.expectEqual(@as(?draw.Fill, null), sky.fill);
    // 60 by 40 canvas pixels at 2 canvas pixels per texel is a 30 by 20 texel window: one whole tile, moved by 0.25.
    try testing.expectEqual(draw.Rect{ .x = 7.5, .y = 0, .w = 30, .h = 20 }, sky.src);

    const plain = commandOf(list, &t, "Plain").quad;
    try testing.expectEqual(@as(?draw.Filter, null), plain.filter);
    try testing.expectEqual(@as(?draw.Fill, null), plain.fill);
    try testing.expectEqual(draw.Rect{ .x = 0, .y = 0, .w = 30, .h = 20 }, plain.src);
}

test "from_start and from_end mirror in RTL and a radial fill does not" {
    var t = try tree.Tree.init(a, model(nodes), "Screen", null);
    defer t.deinit();
    var cache = emit.Cache.init(a);
    defer cache.deinit();
    var v = view;
    v.rtl = true;
    _ = try layout.ensure(&t, v);
    const list = (try cache.get(&t)).list;
    try testing.expectEqual(schema.Fill.Shape.from_end, commandOf(list, &t, "Group/Bar").nine_slice.fill.?.kind);
    try testing.expectEqual(schema.Fill.Shape.radial, commandOf(list, &t, "Group/Ring").quad.fill.?.kind);
}

test "the tile offset wraps, so a scroll of whole tiles is the same window" {
    var t = try tree.Tree.init(a, model(nodes), "Screen", null);
    defer t.deinit();
    var cache = emit.Cache.init(a);
    defer cache.deinit();
    _ = try layout.ensure(&t, view);
    const sky = t.find("Group/Sky").?;
    var windows: [3]draw.Rect = undefined;
    for (&windows, [_]f32{ 0.5, 3.5, -2.5 }) |*window, offset| {
        try t.set(sky, .tile_offset, .{ offset, 0 });
        _ = try layout.ensure(&t, view);
        window.* = commandOf((try cache.get(&t)).list, &t, "Group/Sky").quad.src;
    }
    try testing.expectEqual(windows[0], windows[1]);
    try testing.expectEqual(windows[0], windows[2]);
    try testing.expectEqual(@as(f32, 15), windows[0].x);
}

test "an amount or offset write patches one command, allocates nothing and runs no layout" {
    var counter = testing.FailingAllocator.init(a, .{});
    var t = try tree.Tree.init(counter.allocator(), model(nodes), "Screen", null);
    defer t.deinit();
    var cache = emit.Cache.init(counter.allocator());
    defer cache.deinit();
    _ = try layout.ensure(&t, view);
    _ = try cache.get(&t);
    const ring = t.find("Group/Ring").?;
    const sky = t.find("Group/Sky").?;
    // The first patch sizes the scratch lists.
    try t.set(ring, .fill_amount, 0.1);
    _ = try layout.ensure(&t, view);
    _ = try cache.get(&t);
    const allocated = counter.allocated_bytes;
    for ([_]f32{ 0, 0.25, 1, 1.5 }) |amount| {
        try t.set(ring, .fill_amount, amount);
        try testing.expect(!try layout.ensure(&t, view));
        const frame = try cache.get(&t);
        const span = frame.patched.?;
        try testing.expectEqual(@as(u32, 1), span.end - span.begin);
        try testing.expectEqual(amount, frame.list.commands[span.begin].quad.fill.?.amount);
    }
    try t.set(sky, .tile_offset, .{ 0.75, 0.5 });
    try testing.expect(!try layout.ensure(&t, view));
    const frame = try cache.get(&t);
    try testing.expectEqual(@as(u32, 1), frame.patched.?.end - frame.patched.?.begin);
    try testing.expectEqual(allocated, counter.allocated_bytes);
}

test "a write is refused on a node without the field, and bad values are refused" {
    var t = try tree.Tree.init(a, model(nodes), "Screen", null);
    defer t.deinit();
    try testing.expectError(error.InvalidProperty, t.set(t.find("Plain").?, .fill_amount, 0.5));
    try testing.expectError(error.InvalidProperty, t.set(t.find("Group/Ring").?, .tile_offset, .{ 0, 0 }));
    try testing.expectError(error.InvalidValue, t.set(t.find("Group/Ring").?, .fill_amount, std.math.nan(f32)));
    try testing.expectError(error.InvalidValue, t.set(t.find("Group/Sky").?, .tile_offset, .{ std.math.inf(f32), 0 }));
    // Any finite amount and offset is fine.
    try t.set(t.find("Group/Ring").?, .fill_amount, -3);
    try t.set(t.find("Group/Sky").?, .tile_offset, .{ -1e4, 1e4 });
}

test "a tiled sprite cannot take a region or an atlas region texture" {
    var t = try tree.Tree.init(a, model(nodes), "Screen", null);
    defer t.deinit();
    const sky = t.find("Group/Sky").?;
    try testing.expectError(error.InvalidValue, t.set(sky, .region, .{ 0, 0, 10, 10 }));
    const atlas = try t.registerTexture("atlas-entry", 64, 64, .{ 0, 0, 16, 16 });
    const whole = try t.registerTexture("whole", 32, 32, null);
    try testing.expectError(error.InvalidValue, t.set(sky, .tex, "atlas-entry"));
    try t.set(sky, .tex, "whole");
    try testing.expectError(error.InvalidTexture, t.replaceTexture(whole, 32, 32, .{ 0, 0, 8, 8 }));
    _ = atlas;
}

test "twin: incremental patches match a full rebuild over fill, tile, pivot and direction writes" {
    var pair = try twin.Twin.init(a, model(nodes), "Screen", null, view.pixels);
    defer pair.deinit();
    try pair.check();
    var prng = std.Random.DefaultPrng.init(7);
    const random = prng.random();
    const ring = pair.incremental.find("Group/Ring").?;
    const bar = pair.incremental.find("Group/Bar").?;
    const sky = pair.incremental.find("Group/Sky").?;
    for (0..300) |step| {
        const value: f32 = @as(f32, @floatFromInt(random.intRangeAtMost(i16, -40, 140))) / 100;
        switch (random.uintLessThan(u8, 5)) {
            0 => {
                try pair.incremental.set(ring, .fill_amount, value);
                try pair.reference.set(ring, .fill_amount, value);
            },
            1 => {
                try pair.incremental.set(bar, .fill_amount, value);
                try pair.reference.set(bar, .fill_amount, value);
            },
            2 => {
                try pair.incremental.set(sky, .tile_offset, .{ value * 7, -value * 3 });
                try pair.reference.set(sky, .tile_offset, .{ value * 7, -value * 3 });
            },
            3 => {
                const paint: tree.PaintTransform = if (random.boolean()) .{} else .{ .sx = 1.5, .sy = 0.7, .rotation = value * 90, .pivot = if (random.boolean()) .{ value, 1 - value } else null };
                const ids = [_]tree.Id{ ring, bar, sky };
                const id = ids[random.uintLessThan(usize, 3)];
                try pair.incremental.setPaintTransform(id, paint);
                try pair.reference.setPaintTransform(id, paint);
            },
            else => if (step % 25 == 0) {
                pair.view.rtl = !pair.view.rtl;
            },
        }
        try pair.check();
    }
}

test "a state patch writes the fill amount and the tile offset" {
    const states = [_]schema.Category{.{ .name = "meter", .states = &.{
        .{ .name = "full", .set = &.{
            .{ .node = "Group/Ring", .prop = .fill_amount, .value = .{ .number = 0.8 } },
            .{ .node = "Group/Sky", .prop = .tile_offset, .value = .{ .pair = .{ 2.5, 1 } } },
        } },
    } }};
    var m = model(nodes);
    var docs = [_]uib.Document{m.documents[0]};
    docs[0].states = &states;
    m.documents = &docs;
    var t = try tree.Tree.init(a, m, "Screen", null);
    defer t.deinit();
    try t.setState(0, "meter", "full");
    try testing.expectEqual(@as(f32, 0.8), t.nodes[t.find("Group/Ring").?].p.fill.?.amount);
    try testing.expectEqual([2]f32{ 2.5, 1 }, t.nodes[t.find("Group/Sky").?].p.tile.?.offset);
}

test "the deprecated Fill.Mode name is the same type as Fill.Shape" {
    try testing.expect(schema.Fill.Mode == schema.Fill.Shape);
}

test "the deprecated Quad.repeat still tiles a quad" {
    const zero: draw.Rect = .{ .x = 0, .y = 0, .w = 1, .h = 1 };
    const base: draw.Quad = .{ .texture = 0, .src = zero, .dst = zero, .tint = draw.Color.white };
    try testing.expect(!base.isTiled());
    var old = base;
    old.repeat = true;
    try testing.expect(old.isTiled());
    var new = base;
    new.tiled = true;
    try testing.expect(new.isTiled());
}

test "flip_x and flip_y mirror the source of a sprite, a nine-slice and a tile window, and not the fill" {
    var t = try tree.Tree.init(a, model(nodes), "Screen", null);
    defer t.deinit();
    var cache = emit.Cache.init(a);
    defer cache.deinit();
    for ([_][]const u8{ "Plain", "Group/Bar", "Group/Sky" }) |path| {
        try t.set(t.find(path).?, .flip_x, true);
        try t.set(t.find(path).?, .flip_y, true);
    }
    _ = try layout.ensure(&t, view);
    const list = (try cache.get(&t)).list;
    try testing.expectEqual(draw.Rect{ .x = 30, .y = 20, .w = -30, .h = -20 }, commandOf(list, &t, "Plain").quad.src);
    const bar = commandOf(list, &t, "Group/Bar").nine_slice;
    try testing.expectEqual(draw.Rect{ .x = 30, .y = 20, .w = -30, .h = -20 }, bar.src);
    try testing.expectEqual(schema.Fill.Shape.from_start, bar.fill.?.kind);
    // The border is read from the far edge first.
    try testing.expectEqual([2][4]f32{ .{ 30, 26, 4, 0 }, .{ 20, 16, 4, 0 } }, bar.sourceEdges());
    // A 30 by 20 window read backwards. The 0.25 scroll runs backwards with it (the window starts at 0.75 of a tile), so
    // the picture still moves the way it does unflipped.
    try testing.expectEqual(draw.Rect{ .x = 52.5, .y = 20, .w = -30, .h = -20 }, commandOf(list, &t, "Group/Sky").quad.src);

    // A node without a sprite or nine-slice has no flip.
    try testing.expectError(error.InvalidProperty, t.set(t.find("Group").?, .flip_x, true));
}
