//! Rect lists (`Tree.setRects`): many solids from one node, re-emitted alone and without layout; and the splice of a
//! node whose command count changes.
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
const view: tree.Tree.View = .{ .reference = .{ 200, 200 }, .pixels = .{ 400, 400 } };

fn px(w: f32, h: f32) schema.Size {
    return .{ .w = .{ .px = w }, .h = .{ .px = h } };
}

fn model(list: []const uib.Node) uib.Model {
    const doc: uib.Document = .{ .name = "Screen", .kind = .screen, .canvas = view.reference, .base = null, .root = 0, .exposes = &.{}, .states = &.{}, .behaviors = &.{} };
    return .{ .textures = &.{}, .documents = &.{doc}, .nodes = list };
}

// Root > Panel (clip) > Plot (half alpha) and Label-less Sibling
const nodes: []const uib.Node = &.{
    .{ .end = 4, .component = null, .local = .{ .name = "Root" } },
    .{ .end = 4, .component = null, .local = .{ .name = "Panel", .size = px(150, 150), .offset = .{ 10, 10 }, .clip = true } },
    .{ .end = 3, .component = null, .local = .{ .name = "Plot", .size = px(100, 40), .offset = .{ 5, 20 }, .alpha = 128 } },
    .{ .end = 4, .component = null, .local = .{ .name = "Sibling", .size = px(10, 10), .offset = .{ 0, 100 } } },
};

const red: draw.Color = .{ .r = 255, .g = 0, .b = 0, .a = 255 };

fn rectsOf(list: draw.CommandList) ?*const draw.Rects {
    for (list.commands) |*c| if (c.* == .rects) return &c.rects;
    return null;
}

test "a rect list is one command whose items sit on the node, cut to it and tinted by its alpha" {
    var t = try tree.Tree.init(a, model(nodes), "Screen", null);
    defer t.deinit();
    var cache = emit.Cache.init(a);
    defer cache.deinit();
    const items = [_]draw.RectFill{
        .{ .rect = .{ .x = 0, .y = 0, .w = 10, .h = 5 }, .tint = red },
        // Cut at the node's right edge (100).
        .{ .rect = .{ .x = 95, .y = 10, .w = 20, .h = 5 } },
        // Wholly outside, empty and not a number: nothing.
        .{ .rect = .{ .x = 120, .y = 0, .w = 5, .h = 5 } },
        .{ .rect = .{ .x = 3, .y = 3, .w = 0, .h = 5 } },
        .{ .rect = .{ .x = std.math.nan(f32), .y = 0, .w = 5, .h = 5 } },
    };
    try t.setRects(t.find("Panel/Plot").?, &items);
    _ = try layout.ensure(&t, view);
    const list = (try cache.getPaint(&t, false)).list;
    var count: usize = 0;
    for (list.commands) |c| count += @intFromBool(c == .rects);
    try testing.expectEqual(@as(usize, 1), count);
    const r = rectsOf(list).?;
    // The plot sits at (15, 30) canvas, twice that in device pixels.
    const first = r.solid(0).?;
    try testing.expectEqual(draw.Rect{ .x = 30, .y = 60, .w = 20, .h = 10 }, first.dst);
    try testing.expectEqual(draw.Color{ .r = 255, .g = 0, .b = 0, .a = 128 }, first.tint);
    try testing.expectEqual(draw.Rect{ .x = 220, .y = 80, .w = 10, .h = 10 }, r.solid(1).?.dst);
    for (2..5) |i| try testing.expect(r.solid(i) == null);
}

test "a new rect list patches one command and runs no layout, whatever its length" {
    var t = try tree.Tree.init(a, model(nodes), "Screen", null);
    defer t.deinit();
    var cache = emit.Cache.init(a);
    defer cache.deinit();
    var items: [64]draw.RectFill = undefined;
    for (&items, 0..) |*item, i| item.* = .{ .rect = .{ .x = @floatFromInt(i), .y = 0, .w = 1, .h = 10 } };
    const plot = t.find("Panel/Plot").?;
    try t.setRects(plot, items[0..8]);
    _ = try layout.ensure(&t, view);
    _ = try cache.getPaint(&t, false);
    const rebuilds = cache.rebuilds;
    for ([_]usize{ 8, 64, 3, 40 }) |len| {
        for (items[0..len]) |*item| item.rect.h += 1;
        try t.setRects(plot, items[0..len]);
        try testing.expect(!try layout.ensure(&t, view));
        const frame = try cache.getPaint(&t, false);
        try testing.expect(frame.changed);
        try testing.expect(frame.patched != null);
        try testing.expectEqual(len, rectsOf(frame.list).?.items.len);
        try testing.expectEqual(items[0].rect.h * 2, rectsOf(frame.list).?.solid(0).?.dst.h);
    }
    try testing.expectEqual(rebuilds, cache.rebuilds);
}

test "a node whose command count changes is spliced in place, its later neighbours moved, with no rebuild" {
    var t = try tree.Tree.init(a, model(nodes), "Screen", null);
    defer t.deinit();
    var cache = emit.Cache.init(a);
    defer cache.deinit();
    const plot = t.find("Panel/Plot").?;
    const sibling = t.find("Panel/Sibling").?;
    try t.setRects(plot, &.{.{ .rect = .{ .x = 0, .y = 0, .w = 4, .h = 4 } }});
    _ = try layout.ensure(&t, view);
    const before = try cache.getPaint(&t, false);
    const length = before.list.commands.len;
    const sibling_at = t.nodes[sibling].cmd_begin;
    const rebuilds = cache.rebuilds;
    // One command to none: the list shrinks by one and the sibling's range moves down with it.
    try t.setRects(plot, &.{});
    try testing.expect(!try layout.ensure(&t, view));
    const after = try cache.getPaint(&t, false);
    try testing.expect(after.changed and after.patched == null);
    try testing.expectEqual(rebuilds, cache.rebuilds);
    try testing.expectEqual(@as(u64, 1), cache.splices);
    try testing.expectEqual(length - 1, after.list.commands.len);
    try testing.expectEqual(sibling_at - 1, t.nodes[sibling].cmd_begin);
    try testing.expect(rectsOf(after.list) == null);
    // A node with no commands has no place to splice at: back to one command is a rebuild.
    try t.setRects(plot, &.{.{ .rect = .{ .x = 0, .y = 0, .w = 4, .h = 4 } }});
    _ = try layout.ensure(&t, view);
    _ = try cache.getPaint(&t, false);
    try testing.expectEqual(rebuilds + 1, cache.rebuilds);
    try testing.expectEqual(sibling_at, t.nodes[sibling].cmd_begin);
}

test "twin: incremental patches match a full rebuild over rect list writes" {
    var pair = try twin.Twin.init(a, model(nodes), "Screen", null, view.pixels);
    defer pair.deinit();
    try pair.check();
    const id = pair.incremental.find("Panel/Plot").?;
    const lists = [_][]const draw.RectFill{
        &.{.{ .rect = .{ .x = 1, .y = 2, .w = 3, .h = 4 } }},
        &.{ .{ .rect = .{ .x = 1, .y = 2, .w = 3, .h = 4 } }, .{ .rect = .{ .x = 50, .y = 5, .w = 80, .h = 4 }, .tint = red } },
        &.{},
        &.{.{ .rect = .{ .x = 9, .y = 9, .w = 9, .h = 9 } }},
    };
    for (lists) |list| {
        try pair.incremental.setRects(id, list);
        try pair.reference.setRects(id, list);
        try pair.check();
    }
    // A rotated node places its items with the node's affine.
    try pair.incremental.setPaintTransform(id, .{ .rotation = 30 });
    try pair.reference.setPaintTransform(id, .{ .rotation = 30 });
    try pair.check();
}
