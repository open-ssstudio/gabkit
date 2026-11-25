//! Hit padding: a node property that grows the hit rectangle without changing layout, paint or the wire format of
//! models that do not use it.
const std = @import("std");
const schema = @import("schema.zig");
const uib = @import("uib.zig");
const tree = @import("tree.zig");
const layout = @import("layout.zig");
const hit = @import("hit.zig");

const testing = std.testing;
const a = testing.allocator;
const view: tree.Tree.View = .{ .reference = .{ 200, 200 }, .pixels = .{ 200, 200 } };

fn px(w: f32, h: f32) schema.Size {
    return .{ .w = .{ .px = w }, .h = .{ .px = h } };
}

/// A model borrows its documents: they live in static storage, not in the helper's frame.
const documents = [_]uib.Document{.{ .name = "Screen", .kind = .screen, .canvas = view.reference, .base = null, .root = 0, .exposes = &.{}, .states = &.{}, .behaviors = &.{} }};

fn model(nodes: []const uib.Node) uib.Model {
    return .{ .textures = &.{}, .documents = &documents, .nodes = nodes };
}

// Icon: 20 x 20 at (90, 90); Neighbour: 20 x 20 at (120, 90), drawn after Icon so it is frontmost where they overlap.
const base_nodes: []const uib.Node = &.{
    .{ .end = 4, .component = null, .local = .{ .name = "Root" } },
    .{ .end = 2, .component = null, .local = .{ .name = "Icon", .size = px(20, 20), .offset = .{ 90, 90 }, .hit_padding = .{ 15, 10 } } },
    .{ .end = 3, .component = null, .local = .{ .name = "Neighbour", .size = px(20, 20), .offset = .{ 120, 90 } } },
    .{ .end = 4, .component = null, .local = .{ .name = "Clipper", .size = px(40, 40), .offset = .{ 0, 0 }, .clip = true } },
};

fn at(t: *tree.Tree, x: f32, y: f32) !?tree.Id {
    _ = try layout.ensure(t, view);
    return hit.hitTest(t, x, y, null);
}

test "hit padding grows the hit rect, not the layout" {
    var t = try tree.Tree.init(a, model(base_nodes), "Screen", null);
    defer t.deinit();
    const icon = t.publicId(1);
    try testing.expectEqual(@as(?tree.Id, icon), try at(&t, 100, 100));
    // 15 px left of the icon and 10 px above it are inside the padding.
    try testing.expectEqual(@as(?tree.Id, icon), try at(&t, 76, 100));
    try testing.expectEqual(@as(?tree.Id, icon), try at(&t, 100, 81));
    try testing.expectEqual(@as(?tree.Id, icon), try at(&t, 100, 119));
    // Beyond the padding is the root.
    try testing.expectEqual(@as(?tree.Id, 0), try at(&t, 74, 100));
    try testing.expectEqual(@as(?tree.Id, 0), try at(&t, 100, 79));
    try testing.expectEqual(@as(?tree.Id, 0), try at(&t, 100, 121));
    // Layout is untouched.
    try testing.expectEqual(@as(f32, 20), t.nodes[1].rect.w);
    try testing.expectEqual(@as(f32, 90), t.nodes[1].rect.x);
}

test "a frontmost neighbour keeps the points it covers" {
    var t = try tree.Tree.init(a, model(base_nodes), "Screen", null);
    defer t.deinit();
    // The icon's padding reaches x = 125, which the neighbour (120..140) covers: the neighbour wins there.
    try testing.expectEqual(@as(?tree.Id, t.publicId(2)), try at(&t, 122, 100));
    try testing.expectEqual(@as(?tree.Id, t.publicId(1)), try at(&t, 112, 100));
}

test "the padding is a property: a runtime set widens the target and clears it again" {
    var t = try tree.Tree.init(a, model(base_nodes), "Screen", null);
    defer t.deinit();
    try testing.expectEqual(@as(?tree.Id, 0), try at(&t, 45, 20));
    try t.set(t.publicId(3), .hit_padding, .{ 0, 0 });
    try testing.expectEqual(@as(?tree.Id, t.publicId(3)), try at(&t, 20, 20));
    try testing.expectEqual(@as(?tree.Id, 0), try at(&t, 45, 20));
    try t.set(t.publicId(3), .hit_padding, .{ 8, 8 });
    try testing.expectEqual(@as(?tree.Id, t.publicId(3)), try at(&t, 45, 20));
    try testing.expectEqual(@as(?tree.Id, 0), try at(&t, 49, 20));
    try t.set(t.publicId(3), .hit_padding, .{ 0, 0 });
    try testing.expectEqual(@as(?tree.Id, 0), try at(&t, 45, 20));
    // Negative padding is invalid.
    try testing.expectError(error.InvalidValue, t.set(t.publicId(3), .hit_padding, .{ -1, 0 }));
}

test "wire: a model with hit padding writes v10 and reads back; one without keeps its old bytes" {
    const bytes = try uib.write(a, model(base_nodes));
    defer a.free(bytes);
    try testing.expectEqual(@as(u16, uib.hit_padding_version), std.mem.readInt(u16, bytes[4..6], .little));
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const back = try uib.read(a, arena.allocator(), bytes);
    try testing.expectEqual([2]f32{ 15, 10 }, back.nodes[1].local.hit_padding);
    try testing.expectEqual([2]f32{ 0, 0 }, back.nodes[2].local.hit_padding);

    var plain = base_nodes[0..].*;
    plain[1].local.hit_padding = .{ 0, 0 };
    const old = try uib.write(a, model(&plain));
    defer a.free(old);
    try testing.expect(std.mem.readInt(u16, old[4..6], .little) < uib.hit_padding_version);
}

test "wire: a state or override naming hit_padding needs v10" {
    var plain = base_nodes[0..].*;
    plain[1].local.hit_padding = .{ 0, 0 };
    var doc = model(&plain).documents[0];
    doc.exposes = &.{.{ .name = "pad", .prop = .hit_padding }};
    const m: uib.Model = .{ .textures = &.{}, .documents = &.{doc}, .nodes = &plain };
    try testing.expect(uib.usesHitPadding(m));
    const bytes = try uib.write(a, m);
    defer a.free(bytes);
    try testing.expectEqual(@as(u16, uib.hit_padding_version), std.mem.readInt(u16, bytes[4..6], .little));
}

test "a padded later sibling does not take a tap that lands on an earlier sibling's real rect" {
    // Earlier: 20 x 20 at (90, 90), no padding. Later: 20 x 20 at (120, 90), padded 15 px, so its padding reaches x = 105.
    const nodes: []const uib.Node = &.{
        .{ .end = 3, .component = null, .local = .{ .name = "Root" } },
        .{ .end = 2, .component = null, .local = .{ .name = "Earlier", .size = px(20, 20), .offset = .{ 90, 90 } } },
        .{ .end = 3, .component = null, .local = .{ .name = "Later", .size = px(20, 20), .offset = .{ 120, 90 }, .hit_padding = .{ 15, 15 } } },
    };
    var t = try tree.Tree.init(a, model(nodes), "Screen", null);
    defer t.deinit();
    try testing.expectEqual(@as(?tree.Id, t.publicId(1)), try at(&t, 107, 100));
    try testing.expectEqual(@as(?tree.Id, t.publicId(2)), try at(&t, 112, 100));
    // its padding still beats the root behind it
    try testing.expectEqual(@as(?tree.Id, t.publicId(2)), try at(&t, 150, 100));
}

test "padding does not reach a scrolled-out node into the clip, and a clipped parent bounds it" {
    // Clip: 40 x 40 at (0, 0). Inside: 20 x 20 at (25, 10), sticking out of the clip on the right, padded 15 px sideways.
    // Gone: 20 x 20 at y = 50, below the clip, padded 15: its padding reaches y = 35, inside the clip.
    const nodes: []const uib.Node = &.{
        .{ .end = 4, .component = null, .local = .{ .name = "Root" } },
        .{ .end = 4, .component = null, .local = .{ .name = "Clip", .size = px(40, 40), .offset = .{ 0, 0 }, .clip = true } },
        .{ .end = 3, .component = null, .local = .{ .name = "Inside", .size = px(20, 20), .offset = .{ 25, 10 }, .hit_padding = .{ 15, 0 } } },
        .{ .end = 4, .component = null, .local = .{ .name = "Gone", .size = px(20, 20), .offset = .{ 10, 50 }, .hit_padding = .{ 15, 15 } } },
    };
    var t = try tree.Tree.init(a, model(nodes), "Screen", null);
    defer t.deinit();
    // (20, 38) is in Gone's padding and inside the clip, but Gone itself is entirely outside it.
    try testing.expectEqual(@as(?tree.Id, t.publicId(1)), try at(&t, 20, 38));
    // Inside sticks out of the clip; its padding works inside the clip and is cut by it.
    try testing.expectEqual(@as(?tree.Id, t.publicId(2)), try at(&t, 12, 20));
    try testing.expectEqual(@as(?tree.Id, 0), try at(&t, 50, 20));
}

test "padding scales and rotates with the node" {
    var t = try tree.Tree.init(a, model(base_nodes), "Screen", null);
    defer t.deinit();
    const icon = t.publicId(1);
    // Icon is centred at (100, 100); its padded rect is 50 x 40 (half 25 x 20).
    try testing.expectEqual(@as(?tree.Id, 0), try at(&t, 145, 100));
    try t.setPaintTransform(icon, .{ .sx = 2, .sy = 2 });
    // scaled 2x about the centre: half 50 x 40
    try testing.expectEqual(@as(?tree.Id, icon), try at(&t, 145, 100));
    try testing.expectEqual(@as(?tree.Id, icon), try at(&t, 100, 139));
    try testing.expectEqual(@as(?tree.Id, 0), try at(&t, 100, 141));
    try t.setPaintTransform(icon, .{});
    // rotated a quarter turn: the padding turns with the node (15 along the local x, which is now vertical)
    try t.setPaintTransform(icon, .{ .rotation = 90 });
    const padded = try bounds(&t, icon);
    try t.set(icon, .hit_padding, .{ 0, 0 });
    const plain = try bounds(&t, icon);
    try testing.expectEqual([4]f32{ plain[0] - 10, plain[1] - 15, plain[2], plain[3] + 15 }, .{ padded[0], padded[1], plain[2], padded[3] });
}

/// The bounding box (min x, min y, max x, max y) of the scanned points that hit `id`, x limited to 60..118.
fn bounds(t: *tree.Tree, id: tree.Id) ![4]f32 {
    var b: [4]f32 = .{ 999, 999, -1, -1 };
    var y: f32 = 30;
    while (y < 140) : (y += 1) {
        var x: f32 = 60;
        while (x < 118) : (x += 1) {
            if ((try at(t, x, y)) != id) continue;
            b = .{ @min(b[0], x), @min(b[1], y), @max(b[2], x), @max(b[3], y) };
        }
    }
    return b;
}

const Decor = struct {
    decorative: tree.Id,
    fn blocks(ptr: *anyopaque, id: tree.Id) bool {
        const d: *const Decor = @ptrCast(@alignCast(ptr));
        return id != d.decorative;
    }
};

test "a host can let a decorative sibling give way to the padding" {
    // Backdrop (60 x 60 at (80, 80)) is drawn behind Icon (20 x 20 at (100, 100), padded 15); the padding is over the backdrop.
    const nodes: []const uib.Node = &.{
        .{ .end = 3, .component = null, .local = .{ .name = "Root" } },
        .{ .end = 2, .component = null, .local = .{ .name = "Backdrop", .size = px(60, 60), .offset = .{ 80, 80 } } },
        .{ .end = 3, .component = null, .local = .{ .name = "Icon", .size = px(20, 20), .offset = .{ 100, 100 }, .hit_padding = .{ 15, 15 } } },
    };
    var t = try tree.Tree.init(a, model(nodes), "Screen", null);
    defer t.deinit();
    _ = try layout.ensure(&t, view);
    const backdrop = t.publicId(1);
    const icon = t.publicId(2);
    var decor: Decor = .{ .decorative = backdrop };
    const blocks: hit.Blocks = .{ .ptr = &decor, .blocks = Decor.blocks };
    // Plain: the backdrop's real rect wins over a sibling's padding; the icon's own rect is its own.
    try testing.expectEqual(@as(?tree.Id, backdrop), hit.hitTest(&t, 90, 110, null));
    try testing.expectEqual(@as(?tree.Id, icon), hit.hitTest(&t, 110, 110, null));
    // A host that knows the backdrop takes no input: the padding wins there, the rest is unchanged.
    try testing.expectEqual(@as(?tree.Id, icon), hit.hitTestWith(&t, 90, 110, null, blocks));
    try testing.expectEqual(@as(?tree.Id, backdrop), hit.hitTestWith(&t, 82, 85, null, blocks));
}

test "padding never clicks through an overlay drawn after the padded node" {
    // Button: 20 x 20 at (100, 100), padded 15. Dialog: 100 x 100 at (50, 50), drawn after it (in front).
    const nodes: []const uib.Node = &.{
        .{ .end = 3, .component = null, .local = .{ .name = "Root" } },
        .{ .end = 2, .component = null, .local = .{ .name = "Button", .size = px(20, 20), .offset = .{ 100, 100 }, .hit_padding = .{ 15, 15 } } },
        .{ .end = 3, .component = null, .local = .{ .name = "Dialog", .size = px(100, 100), .offset = .{ 50, 50 } } },
    };
    var t = try tree.Tree.init(a, model(nodes), "Screen", null);
    defer t.deinit();
    _ = try layout.ensure(&t, view);
    const button = t.publicId(1);
    const dialog = t.publicId(2);
    // a host whose only input node is the button: the dialog does not block, and still wins in front of it
    var only: Only = .{ .id = button };
    const blocks: hit.Blocks = .{ .ptr = &only, .blocks = Only.blocks };
    for ([_][2]f32{ .{ 110, 110 }, .{ 90, 110 }, .{ 110, 90 }, .{ 130, 130 } }) |p| {
        try testing.expectEqual(@as(?tree.Id, dialog), hit.hitTest(&t, p[0], p[1], null));
        try testing.expectEqual(@as(?tree.Id, dialog), hit.hitTestWith(&t, p[0], p[1], null, blocks));
    }
    // the dialog is the later node: swap their paint order and the padding wins over the dialog's real rect
    const swapped: []const uib.Node = &.{
        .{ .end = 3, .component = null, .local = .{ .name = "Root" } },
        .{ .end = 2, .component = null, .local = .{ .name = "Dialog", .size = px(100, 100), .offset = .{ 50, 50 } } },
        .{ .end = 3, .component = null, .local = .{ .name = "Button", .size = px(20, 20), .offset = .{ 100, 100 }, .hit_padding = .{ 15, 15 } } },
    };
    var u = try tree.Tree.init(a, model(swapped), "Screen", null);
    defer u.deinit();
    _ = try layout.ensure(&u, view);
    var only2: Only = .{ .id = u.publicId(2) };
    const blocks2: hit.Blocks = .{ .ptr = &only2, .blocks = Only.blocks };
    try testing.expectEqual(@as(?tree.Id, u.publicId(2)), hit.hitTestWith(&u, 90, 110, null, blocks2));
    try testing.expectEqual(@as(?tree.Id, u.publicId(2)), hit.hitTestWith(&u, 110, 110, null, blocks2));
}

test "a decorative backdrop painted before a padded node gives way; a descendant of the real hit is in front of it" {
    const nodes: []const uib.Node = &.{
        .{ .end = 5, .component = null, .local = .{ .name = "Root" } },
        .{ .end = 2, .component = null, .local = .{ .name = "Backdrop", .size = px(100, 100), .offset = .{ 50, 50 } } },
        .{ .end = 3, .component = null, .local = .{ .name = "Button", .size = px(20, 20), .offset = .{ 100, 100 }, .hit_padding = .{ 15, 15 } } },
        // a panel with a padded child: the child is painted after (in front of) the panel's own rect
        .{ .end = 5, .component = null, .local = .{ .name = "Panel", .size = px(60, 60), .offset = .{ 0, 0 } } },
        .{ .end = 5, .component = null, .local = .{ .name = "Icon", .size = px(10, 10), .offset = .{ 20, 20 }, .hit_padding = .{ 10, 10 } } },
    };
    var t = try tree.Tree.init(a, model(nodes), "Screen", null);
    defer t.deinit();
    _ = try layout.ensure(&t, view);
    var only: Only = .{ .id = t.publicId(2) };
    const blocks: hit.Blocks = .{ .ptr = &only, .blocks = Only.blocks };
    try testing.expectEqual(@as(?tree.Id, t.publicId(2)), hit.hitTestWith(&t, 90, 110, null, blocks));
    try testing.expectEqual(@as(?tree.Id, t.publicId(1)), hit.hitTest(&t, 90, 110, null));
    // the icon's padding over its own panel: the panel is behind the icon
    try testing.expectEqual(@as(?tree.Id, t.publicId(4)), hit.hitTestWith(&t, 15, 25, null, blocks));
}

/// A host whose only input node is `id`: every other real hit is decorative.
const Only = struct {
    id: tree.Id,
    fn blocks(ptr: *anyopaque, id: tree.Id) bool {
        const o: *const Only = @ptrCast(@alignCast(ptr));
        return id == o.id;
    }
};
