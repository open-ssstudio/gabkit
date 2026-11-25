//! 3D views: the `view3d` node property and its `view3d` draw command. The drawer side is in host/.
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
const textures: []const uib.Texture = &.{.{ .path = "shape.png", .width = 16, .height = 16 }};

fn px(w: f32, h: f32) schema.Size {
    return .{ .w = .{ .px = w }, .h = .{ .px = h } };
}

fn model(list: []const uib.Node) uib.Model {
    const doc: uib.Document = .{ .name = "Screen", .kind = .screen, .canvas = view.reference, .base = null, .root = 0, .exposes = &.{}, .states = &.{}, .behaviors = &.{} };
    return .{ .textures = textures, .documents = &.{doc}, .nodes = list };
}

// Root > Frame (clip) > Mask (soft mask) > Scene (3D view 7, no sprite) > Label-less child
const nodes: []const uib.Node = &.{
    .{ .end = 4, .component = null, .local = .{ .name = "Root" } },
    .{ .end = 4, .component = null, .local = .{ .name = "Frame", .size = px(100, 100), .offset = .{ 10, 10 }, .clip = true } },
    .{ .end = 4, .component = null, .local = .{ .name = "Mask", .size = px(80, 80), .offset = .{ 5, 5 }, .mask = true, .sprite = .{ .tex = "shape.png" } } },
    .{ .end = 4, .component = null, .local = .{ .name = "Scene", .size = px(40, 30), .offset = .{ 6, 8 }, .view3d = 7 } },
};

fn emitted(t: *tree.Tree, cache: *emit.Cache) !draw.CommandList {
    _ = try layout.ensure(t, view);
    return (try cache.getPaint(t, false)).list;
}

fn find(list: draw.CommandList) ?draw.View3d {
    for (list.commands) |c| if (c == .view3d) return c.view3d;
    return null;
}

test "a view3d node emits one command with its rect, mask refs and scissor, without a sprite" {
    var t = try tree.Tree.init(a, model(nodes), "Screen", null);
    defer t.deinit();
    var cache = emit.Cache.init(a);
    defer cache.deinit();
    const list = try emitted(&t, &cache);
    var count: usize = 0;
    var depth: i32 = 0;
    var inside_scissor = false;
    for (list.commands) |c| switch (c) {
        .scissor_push => depth += 1,
        .scissor_pop => depth -= 1,
        .view3d => {
            count += 1;
            inside_scissor = depth > 0;
        },
        else => {},
    };
    try testing.expectEqual(@as(usize, 1), count);
    try testing.expect(inside_scissor);
    const v = find(list).?;
    try testing.expectEqual(@as(u16, 7), v.id);
    try testing.expectEqual(draw.Rect{ .x = 21, .y = 23, .w = 40, .h = 30 }, v.dst);
    try testing.expectEqual(draw.Color.white, v.tint);
    try testing.expectEqual(@as(u16, 1), v.mask[0]);
    try testing.expectEqual(@as(u16, 0), v.mask[1]);
    try testing.expectEqual(@as(usize, 1), list.mask_table.len);
}

test "alpha scales the tint; zero alpha, an invisible node or id zero emit nothing" {
    var t = try tree.Tree.init(a, model(nodes), "Screen", null);
    defer t.deinit();
    var cache = emit.Cache.init(a);
    defer cache.deinit();
    _ = try emitted(&t, &cache);
    const id = t.find("Frame/Mask/Scene").?;

    try t.set(id, .alpha, 128);
    try testing.expectEqual(@as(u8, 128), find(try emitted(&t, &cache)).?.tint.a);

    try t.set(id, .alpha, 0);
    try testing.expect(find(try emitted(&t, &cache)) == null);

    try t.set(id, .alpha, 255);
    try t.set(id, .visible, false);
    try testing.expect(find(try emitted(&t, &cache)) == null);

    try t.set(id, .visible, true);
    try testing.expect(find(try emitted(&t, &cache)) != null);
    try t.set(id, .view3d, 0);
    try testing.expect(find(try emitted(&t, &cache)) == null);
    try t.set(id, .view3d, 300);
    try testing.expectEqual(@as(u16, 300), find(try emitted(&t, &cache)).?.id);
    try testing.expectError(error.InvalidValue, t.set(id, .view3d, 70000));
}

test "a moving 3D view takes a paint slot like a quad" {
    var moving = nodes[0..].*;
    moving[3].local.dynamic = .{ .transform = true };
    var t = try tree.Tree.init(a, model(&moving), "Screen", null);
    defer t.deinit();
    var cache = emit.Cache.init(a);
    defer cache.deinit();
    _ = try layout.ensure(&t, view);
    const list = (try cache.getPaint(&t, true)).list;
    try testing.expect(find(list).?.paint_slot != 0);
}

test "twin: incremental patches match a full rebuild over view3d writes" {
    var pair = try twin.Twin.init(a, model(nodes), "Screen", null, view.pixels);
    defer pair.deinit();
    try pair.check();
    const id = pair.incremental.find("Frame/Mask/Scene").?;
    for ([_]u32{ 0, 3, 3, 9, 0 }) |value| {
        try pair.incremental.set(id, .view3d, value);
        try pair.reference.set(id, .view3d, value);
        try pair.check();
    }
}

test "the list says whether it holds a view3d command, through rebuilds" {
    var t = try tree.Tree.init(a, model(nodes), "Screen", null);
    defer t.deinit();
    var cache = emit.Cache.init(a);
    defer cache.deinit();
    try testing.expect((try emitted(&t, &cache)).has_view3d);
    // Cleared by a rebuild: with no view3d command the flag is exact.
    const id = t.find("Frame/Mask/Scene").?;
    try t.set(id, .view3d, 0);
    cache.invalidate();
    try testing.expect(!(try emitted(&t, &cache)).has_view3d);
    // Adding one changes the command count, which rebuilds.
    try t.set(id, .view3d, 5);
    const list = try emitted(&t, &cache);
    try testing.expect(find(list) != null);
    try testing.expect(list.has_view3d);
    var none = nodes[0..].*;
    none[3].local.view3d = 0;
    var plain = try tree.Tree.init(a, model(&none), "Screen", null);
    defer plain.deinit();
    var plain_cache = emit.Cache.init(a);
    defer plain_cache.deinit();
    try testing.expect(!(try emitted(&plain, &plain_cache)).has_view3d);
}
