//! Node materials (`Tree.setMaterial`): the slot reaches the node's sprite command, only that node is emitted again, and
//! a command without one is byte-for-byte what it was. The drawer side is in host/tests/drawer.zig.
const std = @import("std");
const schema = @import("schema.zig");
const uib = @import("uib.zig");
const tree = @import("tree.zig");
const layout = @import("layout.zig");
const emit = @import("emit.zig");
const draw = @import("draw.zig");

const testing = std.testing;
const a = testing.allocator;
const view: tree.Tree.View = .{ .reference = .{ 200, 200 }, .pixels = .{ 200, 200 } };
const textures: []const uib.Texture = &.{.{ .path = "art.png", .width = 30, .height = 20 }};
const documents = [_]uib.Document{.{ .name = "Screen", .kind = .screen, .canvas = view.reference, .base = null, .root = 0, .exposes = &.{}, .states = &.{}, .behaviors = &.{} }};

fn px(w: f32, h: f32) schema.Size {
    return .{ .w = .{ .px = w }, .h = .{ .px = h } };
}

const nodes: []const uib.Node = &.{
    .{ .end = 4, .component = null, .local = .{ .name = "Root" } },
    .{ .end = 2, .component = null, .local = .{ .name = "Glow", .size = px(40, 40), .offset = .{ 10, 20 }, .sprite = .{ .tex = "art.png" } } },
    .{ .end = 3, .component = null, .local = .{ .name = "Plain", .size = px(40, 40), .offset = .{ 80, 20 }, .sprite = .{ .tex = "art.png" } } },
    .{ .end = 4, .component = null, .local = .{ .name = "Slice", .size = px(40, 40), .offset = .{ 10, 100 }, .nine = .{ .tex = "art.png", .border = 4 } } },
};

fn quadAt(list: draw.CommandList, at: usize) draw.Quad {
    return list.commands[at].quad;
}

test "a node's material slot reaches its sprite command and no other, and zero takes it back" {
    var t = try tree.Tree.init(a, .{ .textures = textures, .documents = &documents, .nodes = nodes }, "Screen", null);
    defer t.deinit();
    var cache = emit.Cache.init(a);
    defer cache.deinit();
    _ = try layout.ensure(&t, view);
    const before = (try cache.getPaint(&t, false)).list;
    try testing.expectEqual(@as(usize, 3), before.commands.len);
    for (before.commands[0..2]) |c| try testing.expectEqual(@as(u16, 0), c.quad.material);
    const plain_before = quadAt(before, 1);

    try t.setMaterial(t.find("Glow").?, 2);
    try t.setMaterial(t.find("Slice").?, 1);
    _ = try layout.ensure(&t, view);
    const after = (try cache.getPaint(&t, false)).list;
    try testing.expectEqual(@as(u16, 2), quadAt(after, 0).material);
    try testing.expectEqual(plain_before, quadAt(after, 1));
    // A nine-slice has no material: the command is the one it was.
    try testing.expect(after.commands[2] == .nine_slice);

    try t.setMaterial(t.find("Glow").?, 0);
    _ = try layout.ensure(&t, view);
    try testing.expectEqual(@as(u16, 0), quadAt((try cache.getPaint(&t, false)).list, 0).material);
}
