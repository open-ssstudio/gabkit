//! Soft masks: the emitted mask table, nesting, patches and the wire format. The drawer side is in host/tests/drawer.zig.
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
const textures: []const uib.Texture = &.{
    .{ .path = "art.png", .width = 30, .height = 20 },
    .{ .path = "shape.png", .width = 16, .height = 16 },
};

fn doc(root: u32) uib.Document {
    return .{ .name = "Screen", .kind = .screen, .canvas = view.reference, .base = null, .root = root, .exposes = &.{}, .states = &.{}, .behaviors = &.{} };
}

fn px(w: f32, h: f32) schema.Size {
    return .{ .w = .{ .px = w }, .h = .{ .px = h } };
}

/// A model borrows its documents: they live in static storage, not in the helper's frame.
const documents = [_]uib.Document{doc(0)};

fn model(nodes: []const uib.Node) uib.Model {
    return .{ .textures = textures, .documents = &documents, .nodes = nodes };
}

const icon_nodes: []const uib.Node = &.{
    .{ .end = 4, .component = null, .local = .{ .name = "Root" } },
    .{ .end = 3, .component = null, .local = .{ .name = "Mask", .size = px(40, 40), .offset = .{ 10, 20 }, .mask = true, .sprite = .{ .tex = "shape.png" } } },
    .{ .end = 3, .component = null, .local = .{ .name = "Portrait", .size = px(60, 60), .sprite = .{ .tex = "art.png" } } },
    .{ .end = 4, .component = null, .local = .{ .name = "After", .size = px(8, 8), .offset = .{ 0, 100 }, .sprite = .{ .tex = "art.png" } } },
};

fn emitted(t: *tree.Tree, cache: *emit.Cache, paint: bool) !emit.Cache.Frame {
    _ = try layout.ensure(t, view);
    return cache.getPaint(t, paint);
}

test "a mask node's sprite becomes a table entry and its descendants reference it" {
    var t = try tree.Tree.init(a, model(icon_nodes), "Screen", null);
    defer t.deinit();
    var cache = emit.Cache.init(a);
    defer cache.deinit();
    const frame = try emitted(&t, &cache, false);
    const list = frame.list;
    try testing.expectEqual(@as(usize, 1), list.mask_table.len);
    // The mask draws nothing itself: the portrait and the sibling after the mask subtree are the only quads.
    try testing.expectEqual(@as(usize, 2), list.commands.len);
    const entry = list.mask_table[0];
    try testing.expectEqual(@as(?draw.TextureId, 1), entry.texture);
    try testing.expectEqualSlices(f32, &.{ 10, 10, 50, 50 }, &entry.edges[0]);
    try testing.expectEqualSlices(f32, &.{ 20, 20, 60, 60 }, &entry.edges[1]);
    try testing.expectEqualSlices(f32, &.{ 0, 0, 16, 16 }, &entry.texels[0]);
    try testing.expect(!entry.invert);
    try testing.expectEqual(@as(u16, 1), list.commands[0].quad.mask[0]);
    try testing.expectEqual(@as(u16, 0), list.commands[0].quad.mask[1]);
    // A node after the mask's subtree is not masked.
    try testing.expectEqual(draw.no_masks, list.commands[1].quad.mask);
}

test "the mask graphic draws only when asked and invert is carried" {
    var nodes = icon_nodes[0..].*;
    nodes[1].local.mask_show_graphic = true;
    nodes[1].local.mask_invert = true;
    var t = try tree.Tree.init(a, model(&nodes), "Screen", null);
    defer t.deinit();
    var cache = emit.Cache.init(a);
    defer cache.deinit();
    const list = (try emitted(&t, &cache, false)).list;
    try testing.expectEqual(@as(usize, 3), list.commands.len);
    try testing.expect(list.mask_table[0].invert);
    // The graphic is itself outside the mask.
    try testing.expectEqual(draw.no_masks, list.commands[0].quad.mask);
}

test "a nine-slice mask maps its borders and a plain node masks by its rectangle" {
    const nodes: []const uib.Node = &.{
        .{ .end = 4, .component = null, .local = .{ .name = "Root" } },
        .{ .end = 3, .component = null, .local = .{ .name = "Panel", .size = px(80, 60), .mask = true, .nine = .{ .tex = "shape.png", .border = 4, .border_scale = 2 } } },
        .{ .end = 3, .component = null, .local = .{ .name = "Fill", .size = px(80, 60), .sprite = .{ .tex = "art.png" } } },
        .{ .end = 4, .component = null, .local = .{ .name = "Plain", .size = px(20, 20), .mask = true } },
    };
    var t = try tree.Tree.init(a, model(nodes), "Screen", null);
    defer t.deinit();
    var cache = emit.Cache.init(a);
    defer cache.deinit();
    const list = (try emitted(&t, &cache, false)).list;
    try testing.expectEqual(@as(usize, 2), list.mask_table.len);
    const nine = list.mask_table[0];
    try testing.expectEqualSlices(f32, &.{ 0, 4, 12, 16 }, &nine.texels[0]);
    // Borders keep their authored device width (4 texels x border_scale 2) and the middle stretches.
    try testing.expectEqualSlices(f32, &.{ 0, 8, 72, 80 }, &nine.edges[0]);
    try testing.expectEqualSlices(f32, &.{ 0, 8, 52, 60 }, &nine.edges[1]);
    try testing.expectEqual(@as(?draw.TextureId, null), list.mask_table[1].texture);
}

test "masks nest to the limit and a deeper mask is rejected with a diagnostic error" {
    const two = [_]uib.Node{
        .{ .end = 4, .component = null, .local = .{ .name = "Root" } },
        .{ .end = 4, .component = null, .local = .{ .name = "Outer", .size = px(100, 100), .mask = true, .sprite = .{ .tex = "shape.png" } } },
        .{ .end = 4, .component = null, .local = .{ .name = "Inner", .size = px(50, 50), .mask = true, .sprite = .{ .tex = "shape.png" } } },
        .{ .end = 4, .component = null, .local = .{ .name = "Leaf", .size = px(20, 20), .sprite = .{ .tex = "art.png" } } },
    };
    var t = try tree.Tree.init(a, model(&two), "Screen", null);
    defer t.deinit();
    var cache = emit.Cache.init(a);
    defer cache.deinit();
    const list = (try emitted(&t, &cache, false)).list;
    try testing.expectEqual(@as(usize, 2), list.mask_table.len);
    // Outermost first: the product of both applies to the leaf.
    try testing.expectEqual(draw.MaskRefs{ 1, 2 }, list.commands[0].quad.mask);

    var three = two ++ [_]uib.Node{.{ .end = 5, .component = null, .local = .{ .name = "Third", .size = px(10, 10), .mask = true } }};
    for (&three) |*n| n.end = 5;
    try testing.expectError(error.MaskDepth, tree.Tree.init(a, model(&three), "Screen", null));

    // Setting the third mask at runtime is refused too, and leaves the tree as it was.
    var live = try tree.Tree.init(a, model(&two), "Screen", null);
    defer live.deinit();
    const leaf = live.find("Outer/Inner/Leaf").?;
    try testing.expectError(error.MaskDepth, live.set(leaf, .mask, true));
    try testing.expect(!live.nodes[leaf].p.mask);
}

test "a moving mask patches its paint slot and leaves its subtree's commands alone" {
    var nodes = icon_nodes[0..].*;
    nodes[1].local.dynamic = .{ .transform = true };
    var t = try tree.Tree.init(a, model(&nodes), "Screen", null);
    defer t.deinit();
    var cache = emit.Cache.init(a);
    defer cache.deinit();
    const first = try emitted(&t, &cache, true);
    const entry = first.list.mask_table[0];
    try testing.expect(entry.slot != 0);
    const before = first.list.commands[0];
    const mask_id = t.find("Mask").?;
    try t.setPaintTransform(mask_id, .{ .dx = 7, .dy = -3 });
    const moved = try emitted(&t, &cache, true);
    try testing.expectEqual(@as(usize, 1), moved.list.mask_table.len);
    // The slot is the same and the table row carries the new pose; no command was re-emitted.
    try testing.expectEqual(entry.slot, moved.list.mask_table[0].slot);
    try testing.expectEqual(@as(f32, 7), moved.list.paint_table[entry.slot].x[2]);
    try testing.expectEqual(@as(f32, -3), moved.list.paint_table[entry.slot].y[2]);
    try testing.expect(std.meta.eql(before, moved.list.commands[0]));
}

test "masked content in a scroll view keeps the paint-table scroll path" {
    const nodes: []const uib.Node = &.{
        .{ .end = 5, .component = null, .local = .{ .name = "Root" } },
        .{ .end = 5, .component = null, .local = .{ .name = "Panel", .size = px(100, 40), .clip = true, .mask = true, .nine = .{ .tex = "shape.png", .border = 4 } } },
        .{ .end = 5, .component = null, .local = .{ .name = "Content", .size = px(100, 200) } },
        .{ .end = 4, .component = null, .local = .{ .name = "Row", .size = px(100, 20), .sprite = .{ .tex = "art.png" } } },
        .{ .end = 5, .component = null, .local = .{ .name = "Far", .size = px(100, 20), .offset = .{ 0, 100 }, .sprite = .{ .tex = "art.png" } } },
    };
    var pair = try twin.Twin.init(a, model(nodes), "Screen", null, view.pixels);
    defer pair.deinit();
    try pair.check();
    var t = try tree.Tree.init(a, model(nodes), "Screen", null);
    defer t.deinit();
    var cache = emit.Cache.init(a);
    defer cache.deinit();
    const content = t.find("Panel/Content").?;
    try t.setPositionOffset(content, .{ 0, -1 });
    const first = try emitted(&t, &cache, true);
    const row = first.list.commands[t.nodes[t.find("Panel/Content/Row").?].cmd_begin].quad;
    try testing.expectEqual(@as(u16, 1), row.mask[0]);
    try testing.expect(row.paint_slot != 0);
    try t.setPositionOffset(content, .{ 0, -9 });
    const scrolled = try emitted(&t, &cache, true);
    // Inside the guard band: no rebuild and no new geometry, only the slot moved.
    try testing.expect(!scrolled.changed);
    try testing.expectEqual(@as(f32, -8), scrolled.list.paint_table[row.paint_slot].y[2]);
    try testing.expectEqual(@as(u16, 1), scrolled.list.commands[t.nodes[t.find("Panel/Content/Row").?].cmd_begin].quad.mask[0]);
}

test "twin: incremental patches match a full rebuild over mask writes" {
    var pair = try twin.Twin.init(a, model(icon_nodes), "Screen", null, view.pixels);
    defer pair.deinit();
    try pair.check();
    const mask_id = pair.incremental.find("Mask").?;
    for ([_]bool{ true, false, true }) |on| {
        try pair.incremental.set(mask_id, .mask_invert, on);
        try pair.reference.set(mask_id, .mask_invert, on);
        try pair.check();
    }
    try pair.incremental.set(mask_id, .mask, false);
    try pair.reference.set(mask_id, .mask, false);
    try pair.check();
    try testing.expectEqual(@as(usize, 0), pair.cache.masks.items.len);
}

test "wire: a model with masks writes v8 and reads back; one without keeps its old bytes" {
    const masked = model(icon_nodes);
    const bytes = try uib.write(a, masked);
    defer a.free(bytes);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const back = try uib.read(a, arena.allocator(), bytes);
    try testing.expect(back.nodes[1].local.mask);
    try testing.expect(!back.nodes[1].local.mask_show_graphic);
    try testing.expectEqual(@as(u16, uib.mask_version), std.mem.readInt(u16, bytes[4..6], .little));

    var plain = icon_nodes[0..].*;
    plain[1].local.mask = false;
    const old = try uib.write(a, model(&plain));
    defer a.free(old);
    try testing.expect(std.mem.readInt(u16, old[4..6], .little) < uib.mask_version);
}

test "bake: a mask inside two masks is a located problem, including through a component instance" {
    const bake = @import("bake.zig");
    const zon = @import("zon.zig");
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var diag: zon.Diagnostics = .{ .arena = arena.allocator() };
    const part = try zon.parse(a, "Part.ui.zon",
        \\.{ .kind = .component, .name = "Part",
        \\  .root = .{ .name = "Root", .mask = true, .children = .{ .{ .name = "Leaf", .mask = true } } } }
    , &diag);
    const screen = try zon.parse(a, "Screen.ui.zon",
        \\.{ .kind = .screen, .name = "Screen",
        \\  .root = .{ .name = "Root", .mask = true, .children = .{
        \\    .{ .name = "Holder", .children = .{ .{ .name = "Inner", .instance = "Part" } } } } } }
    , &diag);
    const inputs: []const bake.Input = &.{
        .{ .path = "Part.ui.zon", .document = part },
        .{ .path = "Screen.ui.zon", .document = screen },
    };
    try testing.expectError(error.BakeFailed, bake.build(a, &diag, testing.io, std.Io.Dir.cwd(), inputs, .{}));
    var found = false;
    for (diag.messages.items) |message| found = found or std.mem.indexOf(u8, message, "soft masks nest deeper than 2") != null;
    try testing.expect(found);
}

const state_nodes = [_]uib.Node{
    .{ .end = 4, .component = null, .local = .{ .name = "Root" } },
    .{ .end = 4, .component = null, .local = .{ .name = "Outer", .size = px(100, 100), .mask = true, .sprite = .{ .tex = "shape.png" } } },
    .{ .end = 4, .component = null, .local = .{ .name = "Inner", .size = px(50, 50), .mask = true, .sprite = .{ .tex = "shape.png" } } },
    .{ .end = 4, .component = null, .local = .{ .name = "Leaf", .size = px(20, 20), .sprite = .{ .tex = "art.png" } } },
};

const state_document: uib.Document = .{
    .name = "Screen",
    .kind = .screen,
    .canvas = view.reference,
    .base = null,
    .root = 0,
    .exposes = &.{},
    .states = &.{.{ .name = "m", .states = &.{.{
        .name = "on",
        .set = &.{.{ .node = "Outer/Inner/Leaf", .prop = .mask, .value = .{ .boolean = true } }},
    }} }},
    .behaviors = &.{},
};

fn stateModel(nodes: []const uib.Node) uib.Model {
    return .{ .textures = textures, .documents = &.{state_document}, .nodes = nodes };
}

test "a state that turns a third mask on is refused at runtime and flagged by the baker's pessimistic check" {
    var t = try tree.Tree.init(a, stateModel(&state_nodes), "Screen", null);
    defer t.deinit();
    const root = t.find("").?;
    const leaf = t.find("Outer/Inner/Leaf").?;
    try testing.expectError(error.MaskDepth, t.validateRootState("m", "on"));
    try testing.expectError(error.MaskDepth, t.setState(root, "m", "on"));
    try testing.expect(!t.nodes[t.slot(leaf).?].p.mask);
    try testing.expectError(error.MaskDepth, t.checkStateMasks());

    // Two levels are fine: the same state on a node that has only one mask above it.
    var shallow = state_nodes;
    shallow[2].local.mask = false;
    var ok = try tree.Tree.init(a, stateModel(&shallow), "Screen", null);
    defer ok.deinit();
    try ok.checkStateMasks();
    try ok.setState(ok.find("").?, "m", "on");
    try testing.expect(ok.nodes[ok.slot(ok.find("Outer/Inner/Leaf").?).?].p.mask);
}

const alt_nodes = [_]uib.Node{
    .{ .end = 4, .component = null, .local = .{ .name = "Root" } },
    .{ .end = 4, .component = null, .local = .{ .name = "Outer", .size = px(100, 100), .mask = true, .sprite = .{ .tex = "shape.png" } } },
    .{ .end = 4, .component = null, .local = .{ .name = "Inner", .size = px(50, 50), .sprite = .{ .tex = "shape.png" } } },
    .{ .end = 4, .component = null, .local = .{ .name = "Leaf", .size = px(20, 20), .sprite = .{ .tex = "art.png" } } },
};

/// One category with two states, each turning one more mask on: never both at once.
const same_category_document: uib.Document = .{
    .name = "Screen",
    .kind = .screen,
    .canvas = view.reference,
    .base = null,
    .root = 0,
    .exposes = &.{},
    .states = &.{.{ .name = "m", .states = &.{
        .{ .name = "a", .set = &.{.{ .node = "Outer/Inner", .prop = .mask, .value = .{ .boolean = true } }}, .reset = &.{.{ .node = "Outer/Inner/Leaf", .prop = .mask }} },
        .{ .name = "b", .set = &.{.{ .node = "Outer/Inner/Leaf", .prop = .mask, .value = .{ .boolean = true } }}, .reset = &.{.{ .node = "Outer/Inner", .prop = .mask }} },
    } }},
    .behaviors = &.{},
};

/// Two categories, one state each: both can be active together.
const cross_category_document: uib.Document = .{
    .name = "Screen",
    .kind = .screen,
    .canvas = view.reference,
    .base = null,
    .root = 0,
    .exposes = &.{},
    .states = &.{
        .{ .name = "p", .states = &.{.{ .name = "on", .set = &.{.{ .node = "Outer/Inner", .prop = .mask, .value = .{ .boolean = true } }} }} },
        .{ .name = "q", .states = &.{.{ .name = "on", .set = &.{.{ .node = "Outer/Inner/Leaf", .prop = .mask, .value = .{ .boolean = true } }} }} },
    },
    .behaviors = &.{},
};

test "checkStateMasks: states of one category are alternatives, categories combine" {
    var same = try tree.Tree.init(a, .{ .textures = textures, .documents = &.{same_category_document}, .nodes = &alt_nodes }, "Screen", null);
    defer same.deinit();
    try same.checkStateMasks();
    try same.setState(same.find("").?, "m", "a");
    try same.setState(same.find("").?, "m", "b");

    var cross = try tree.Tree.init(a, .{ .textures = textures, .documents = &.{cross_category_document}, .nodes = &alt_nodes }, "Screen", null);
    defer cross.deinit();
    try testing.expectError(error.MaskDepth, cross.checkStateMasks());
    // Each alone is legal at runtime; the second one is the refusal.
    try cross.setState(cross.find("").?, "p", "on");
    try testing.expectError(error.MaskDepth, cross.setState(cross.find("").?, "q", "on"));
}

test "bake: a state that nests a third mask is a located problem" {
    const bake = @import("bake.zig");
    const zon = @import("zon.zig");
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var diag: zon.Diagnostics = .{ .arena = arena.allocator() };
    const screen = try zon.parse(a, "Screen.ui.zon",
        \\.{ .kind = .screen, .name = "Screen",
        \\  .states = .{ .m = .{ .on = .{ .{ "Outer/Inner/Leaf", .mask, true } } } },
        \\  .root = .{ .name = "Root", .children = .{
        \\    .{ .name = "Outer", .mask = true, .children = .{
        \\      .{ .name = "Inner", .mask = true, .children = .{ .{ .name = "Leaf" } } } } } } } }
    , &diag);
    const inputs: []const bake.Input = &.{.{ .path = "Screen.ui.zon", .document = screen }};
    try testing.expectError(error.BakeFailed, bake.build(a, &diag, testing.io, std.Io.Dir.cwd(), inputs, .{}));
    var found = false;
    for (diag.messages.items) |message| found = found or std.mem.indexOf(u8, message, "nest") != null and std.mem.indexOf(u8, message, "deeper than 2") != null;
    try testing.expect(found);
}

test "twin: random writes over nested masks (alpha, size, offset, texture, mask flags) match a rebuild, mask table included" {
    const nodes = [_]uib.Node{
        .{ .end = 7, .component = null, .local = .{ .name = "Root" } },
        .{ .end = 6, .component = null, .local = .{ .name = "Outer", .size = px(120, 120), .offset = .{ 10, 10 }, .mask = true, .sprite = .{ .tex = "shape.png" } } },
        .{ .end = 5, .component = null, .local = .{ .name = "Inner", .size = px(70, 70), .offset = .{ 5, 5 }, .rotation = 20, .mask = true, .nine = .{ .tex = "shape.png", .border = 4 } } },
        .{ .end = 4, .component = null, .local = .{ .name = "Leaf", .size = px(30, 30), .sprite = .{ .tex = "art.png" } } },
        .{ .end = 5, .component = null, .local = .{ .name = "Fill", .size = px(20, 20), .offset = .{ 30, 30 } } },
        .{ .end = 6, .component = null, .local = .{ .name = "Side", .size = px(40, 40), .offset = .{ 60, 0 }, .sprite = .{ .tex = "art.png" } } },
        .{ .end = 7, .component = null, .local = .{ .name = "After", .size = px(30, 30), .offset = .{ 0, 150 }, .sprite = .{ .tex = "art.png" } } },
    };
    var fixed = nodes;
    fixed[0].end = 7;
    for ([_]u64{ 3, 77, 2026 }) |seed| {
        var pair = try twin.Twin.init(a, model(&fixed), "Screen", null, view.pixels);
        defer pair.deinit();
        errdefer std.debug.print("twin seed {d}, step {d}, op {d}, node {d}\n", .{ seed, pair.steps, pair.last_operation, pair.last_node });
        try pair.check();
        var random = std.Random.DefaultPrng.init(seed);
        for (0..1500) |_| try pair.step(random.random());
        try testing.expect(pair.cache.patches > 0);
        for (pair.applied[twin.mask_op..][0..3]) |count| try testing.expect(count > 0);
    }
}
