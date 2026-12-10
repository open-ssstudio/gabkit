const std = @import("std");
const schema = @import("schema.zig");
const uib = @import("uib.zig");
const tree = @import("tree.zig");
const layout = @import("layout.zig");
const emit = @import("emit.zig");
const hit = @import("hit.zig");
const text = @import("gk_ui_text_api");
const twin = @import("twin.zig");
const bake = @import("bake.zig");
const zon = @import("zon.zig");

const testing = std.testing;
const a = testing.allocator;
const view: tree.Tree.View = .{ .reference = .{ 200, 200 }, .pixels = .{ 200, 200 } };
const textures: []const uib.Texture = &.{.{ .path = "art.png", .width = 30, .height = 20 }};

fn doc(name: []const u8, kind: schema.Kind, root: u32) uib.Document {
    return .{ .name = name, .kind = kind, .canvas = view.reference, .base = null, .root = root, .exposes = &.{}, .states = &.{}, .behaviors = &.{} };
}

fn px(w: f32, h: f32) schema.Size {
    return .{ .w = .{ .px = w }, .h = .{ .px = h } };
}

fn rect(t: *const tree.Tree, path: []const u8, x: f32, y: f32, w: f32, h: f32) !void {
    const r = t.nodes[t.find(path).?].rect;
    try testing.expectApproxEqAbs(x, r.x, 0.0001);
    try testing.expectApproxEqAbs(y, r.y, 0.0001);
    try testing.expectApproxEqAbs(w, r.w, 0.0001);
    try testing.expectApproxEqAbs(h, r.h, 0.0001);
}

test "free anchors, stretch, bounds, aspect, percentage and texture aspect" {
    const model: uib.Model = .{
        .documents = &.{doc("Screen", .screen, 0)},
        .textures = textures,
        .nodes = &.{
            .{ .end = 5, .component = null, .local = .{ .name = "Root", .padding = .{ 10, 20 } } },
            .{ .end = 2, .component = null, .local = .{
                .name = "Photo",
                .anchor = .bottom_end,
                .pivot = .{ 1, 1 },
                .size = .{ .w = .{ .texture_aspect = 1 }, .h = .{ .px = 30 } },
                .min = .{ .w = 35 },
                .max = .{ .h = 20 },
                .sprite = .{ .tex = "art.png" },
            } },
            .{ .end = 3, .component = null, .local = .{
                .name = "Percent",
                .anchor = .center,
                .pivot = .{ 0.5, 0.5 },
                .size = .{ .w = .{ .percent = 25 }, .h = .{ .aspect = 0.5 } },
                .offset = .{ 4, -3 },
            } },
            .{ .end = 4, .component = null, .local = .{
                .name = "Stretch",
                .anchor = .stretch,
                .size = px(12, 12),
            } },
            .{ .end = 5, .component = null, .local = .{ .name = "Fill" } },
        },
    };
    var t = try tree.Tree.init(a, model, "Screen", null);
    defer t.deinit();
    _ = try layout.ensure(&t, view);
    try rect(&t, "Photo", 155, 160, 35, 20);
    try rect(&t, "Percent", 81.5, 85.75, 45, 22.5);
    try rect(&t, "Stretch", 10, 20, 180, 160);
    try rect(&t, "Fill", 10, 20, 180, 160);
    var rtl = view;
    rtl.rtl = true;
    _ = try layout.ensure(&t, rtl);
    try rect(&t, "Photo", 10, 160, 35, 20);
    try rect(&t, "Percent", 73.5, 85.75, 45, 22.5);
}

test "row weights redistribute clamped shares and mirror, column aligns its cross axis" {
    const model: uib.Model = .{
        .documents = &.{doc("Screen", .screen, 0)},
        .textures = &.{},
        .nodes = &.{
            .{ .end = 9, .component = null, .local = .{ .name = "Root" } },
            .{ .end = 6, .component = null, .local = .{
                .name = "Row",
                .size = px(180, 60),
                .layout = .{ .row = .{ .gap = 10, .align_cross = .center } },
                .padding = .{ 5, 10 },
            } },
            .{ .end = 3, .component = null, .local = .{ .name = "Fixed", .size = px(20, 20) } },
            .{ .end = 4, .component = null, .local = .{
                .name = "Cap",
                .size = .{ .w = .{ .fill_weight = 2 }, .h = .{ .px = 10 } },
                .max = .{ .w = 60 },
            } },
            .{ .end = 5, .component = null, .local = .{
                .name = "Rest",
                .size = .{ .h = .{ .px = 30 } },
            } },
            .{ .end = 6, .component = null, .local = .{
                .name = "Hidden",
                .visible = false,
            } },
            .{ .end = 9, .component = null, .local = .{
                .name = "Column",
                .size = px(100, 100),
                .anchor = .bottom_start,
                .pivot = .{ 0, 1 },
                .layout = .{ .column = .{ .align_main = .space_between, .align_cross = .end } },
            } },
            .{ .end = 8, .component = null, .local = .{ .name = "Top", .size = px(15, 20) } },
            .{ .end = 9, .component = null, .local = .{ .name = "Bottom", .size = px(30, 20) } },
        },
    };
    var t = try tree.Tree.init(a, model, "Screen", null);
    defer t.deinit();
    _ = try layout.ensure(&t, view);
    try rect(&t, "Row/Fixed", 5, 20, 20, 20);
    try rect(&t, "Row/Cap", 35, 25, 60, 10);
    try rect(&t, "Row/Rest", 105, 15, 70, 30);
    try rect(&t, "Column/Top", 85, 100, 15, 20);
    try rect(&t, "Column/Bottom", 70, 180, 30, 20);
    var rtl = view;
    rtl.rtl = true;
    _ = try layout.ensure(&t, rtl);
    try rect(&t, "Row/Fixed", 175, 20, 20, 20);
    try rect(&t, "Row/Cap", 105, 25, 60, 10);
    try rect(&t, "Row/Rest", 25, 15, 70, 30);
    try rect(&t, "Column/Top", 100, 100, 15, 20);
    try rect(&t, "Column/Bottom", 100, 180, 30, 20);
}

test "nested fit resolves against incoming width and keeps final parent-relative children" {
    const model: uib.Model = .{
        .documents = &.{doc("Screen", .screen, 0)},
        .textures = &.{},
        .nodes = &.{
            .{ .end = 6, .component = null, .local = .{ .name = "Root", .size = px(64, 200) } },
            .{ .end = 6, .component = null, .local = .{
                .name = "Fit",
                .size = .{ .w = .{ .fit = 0 }, .h = .{ .fit = 0 } },
                .layout = .{ .column = .{ .gap = 5 } },
                .padding = .{ 2, 3 },
            } },
            .{ .end = 3, .component = null, .local = .{
                .name = "Text",
                .size = .{ .w = .{ .fit = 0 }, .h = .{ .fit = 0 } },
                .text = .{ .style = "test", .str = .{ .literal = "abcdefghij" } },
            } },
            .{ .end = 6, .component = null, .local = .{
                .name = "Nested",
                .size = .{ .w = .{ .fit = 0 }, .h = .{ .fit = 0 } },
            } },
            .{ .end = 5, .component = null, .local = .{ .name = "Box", .size = px(30, 20) } },
            .{ .end = 6, .component = null, .local = .{
                .name = "Overlay",
                .size = .{ .w = .{ .percent = 50 }, .h = .{ .percent = 50 } },
                .anchor = .bottom_end,
                .pivot = .{ 1, 1 },
            } },
        },
    };
    var probe: TextProbe = .{};
    var t = try tree.Tree.init(a, model, "Screen", probe.engine());
    defer t.deinit();
    _ = try layout.ensure(&t, view);
    try testing.expectEqual(@as(?f32, 60), probe.last_width);
    try rect(&t, "Fit", 0, 0, 64, 55);
    try rect(&t, "Fit/Text", 2, 3, 60, 24);
    try rect(&t, "Fit/Nested/Overlay", 17, 42, 15, 10);
    var scratch = [_]u8{ 'a', 'b' };
    try t.set(t.find("Fit/Text").?, .text, .{ .literal = &scratch });
    scratch[0] = 'z';
    try testing.expectEqualStrings("ab", t.nodes[t.find("Fit/Text").?].p.text.?.str.literal);
    _ = try layout.ensure(&t, view);
    try rect(&t, "Fit", 0, 0, 34, 43);

    var imported_nodes = model.nodes[0..6].*;
    imported_nodes[2].local.text.?.fit_unwrapped = true;
    imported_nodes[2].local.size.w = .{ .fit = 8 };
    var imported_model = model;
    imported_model.nodes = &imported_nodes;
    var imported = try tree.Tree.init(a, imported_model, "Screen", probe.engine());
    defer imported.deinit();
    _ = try layout.ensure(&imported, view);
    try rect(&imported, "Fit/Text", 2, 3, 108, 12);
    try imported.set(imported.find("Fit/Text").?, .max_w, 56);
    _ = try layout.ensure(&imported, view);
    try rect(&imported, "Fit/Text", 2, 3, 56, 24);
}

const TextProbe = struct {
    last_width: ?f32 = null,
    mode: text.GlyphMode = .bitmap,
    slots: [64]Slot = @splat(.{}),
    created: u32 = 0,
    released: u32 = 0,

    const Slot = struct {
        id: ?text.LayoutId = null,
        len: usize = 0,
        glyphs: [64]text.Glyph = undefined,
    };

    fn engine(p: *TextProbe) text.Engine {
        return .{ .ptr = p, .vtable = &.{ .style = style, .layout = shape, .glyphs = glyphs, .release = release, .atlasInfo = atlas, .takeUploads = uploads } };
    }

    fn style(_: *anyopaque, name: []const u8) text.Error!text.StyleId {
        if (schema.eql(name, "test")) return 0;
        if (schema.eql(name, "alternate")) return 1;
        if (schema.eql(name, "wide")) return 2;
        return error.UnknownStyle;
    }

    fn shape(ptr: *anyopaque, req: *const text.Request) text.Error!text.Layout {
        const p: *TextProbe = @ptrCast(@alignCast(ptr));
        p.last_width = req.max_width;
        const char_width: f32 = switch (req.style) {
            0 => 10,
            1 => 7.1,
            else => 9.5,
        };
        const advance = char_width * @as(f32, @floatFromInt(req.text.len));
        const width = if (req.style == 2) advance else @max(if (req.style == 0) @as(f32, 10) else 1, req.max_width orelse advance);
        const lines = @ceil(advance / width);
        const i = for (&p.slots, 0..) |*slot, index| {
            if (slot.id == null) break index;
        } else unreachable;
        const slot = &p.slots[i];
        p.created += 1;
        slot.id = @fromBackingInt(p.created * @as(u32, p.slots.len) + @as(u32, @intCast(i)));
        slot.len = req.text.len;
        for (slot.glyphs[0..slot.len], 0..) |*glyph, character| {
            const offset = @as(f32, @floatFromInt(character)) * char_width;
            const padding: f32 = if (p.mode == .sdf) 3 else 0;
            glyph.* = .{
                .atlas = 0,
                .mode = p.mode,
                .src = .{ .x = 0, .y = 0, .w = 8, .h = 8 },
                .dst = .{ .x = @mod(offset, width) - padding, .y = @floor(offset / width) * 12, .w = char_width + 2 * padding, .h = 8 },
            };
        }
        return .{ .id = slot.id.?, .metrics = .{
            .w = @min(advance, width),
            .h = lines * 12 * req.line_height,
            .baseline = 9,
            .lines = @intFromFloat(lines),
        } };
    }

    fn live(ptr: *anyopaque, id: text.LayoutId) *Slot {
        const p: *TextProbe = @ptrCast(@alignCast(ptr));
        const slot = &p.slots[@backingInt(id) % p.slots.len];
        std.debug.assert(slot.id == id);
        return slot;
    }

    fn glyphs(ptr: *anyopaque, id: text.LayoutId) []const text.Glyph {
        const slot = live(ptr, id);
        return slot.glyphs[0..slot.len];
    }

    fn release(ptr: *anyopaque, id: text.LayoutId) void {
        const p: *TextProbe = @ptrCast(@alignCast(ptr));
        live(ptr, id).id = null;
        p.released += 1;
    }

    fn atlas(_: *anyopaque, _: u16) text.AtlasInfo {
        return .{ .w = 8, .h = 8, .mode = .bitmap };
    }

    fn uploads(_: *anyopaque) []const text.Upload {
        return &.{};
    }
};

test "extends, mounts, preorder IDs, nested selections and ordinary override precedence" {
    var base = doc("Base", .component, 0);
    base.exposes = &.{.{ .name = "Position", .node = "Panel/Label", .prop = .x }};
    base.states = &.{
        .{ .name = "theme", .states = &.{
            .{ .name = "lit", .set = &.{.{ .node = "Panel/Label", .prop = .x, .value = .{ .number = 8 } }} },
            .{ .name = "dark", .set = &.{
                .{ .node = "Panel/Label", .prop = .x, .value = .{ .number = 17 } },
                .{ .prop = .alpha, .value = .{ .byte = 128 } },
            } },
        } },
        .{ .name = "accent", .states = &.{.{ .name = "green", .set = &.{
            .{ .node = "Panel/Label", .prop = .x, .value = .{ .number = 23 } },
        } }} },
    };
    var derived = doc("Derived", .component, 4);
    derived.base = 0;
    derived.states = &.{.{ .name = "mode", .states = &.{.{ .name = "active", .set = &.{
        .{ .node = "Panel/Label", .prop = .x, .value = .{ .number = 42 } },
        .{ .prop = .state, .value = .{ .state = &.{.{ .category = "theme", .name = "dark" }} } },
    } }} }};
    var screen = doc("Screen", .screen, 6);
    screen.states = &.{.{ .name = "screen", .states = &.{.{ .name = "hide", .set = &.{
        .{ .node = "Item/Panel", .prop = .visible, .value = .{ .boolean = false } },
    } }} }};
    const model: uib.Model = .{
        .documents = &.{ base, derived, screen },
        .textures = &.{},
        .nodes = &.{
            .{ .end = 4, .component = null, .local = .{ .name = "Root", .size = px(80, 80) } },
            .{ .end = 3, .component = null, .local = .{ .name = "Panel" } },
            .{ .end = 3, .component = null, .local = .{ .name = "Label", .size = px(10, 10) } },
            .{ .end = 4, .component = null, .local = .{ .name = "Tail", .size = px(10, 10) } },
            .{ .end = 6, .component = null, .local = .{ .name = "Variant", .state = &.{
                .{ .category = "mode", .name = "active" },
            } } },
            .{ .end = 6, .component = null, .local = .{ .name = "Mounted", .mount = "Panel" } },
            .{ .end = 8, .component = null, .local = .{ .name = "Root" } },
            .{ .end = 8, .component = 1, .local = .{ .name = "Item", .state = &.{
                .{ .category = "accent", .name = "green" },
                .{ .category = "theme", .name = "lit" },
            }, .overrides = &.{
                .{ .node = "Panel/Label", .prop = .x, .value = .{ .number = 12 } },
            } } },
        },
    };
    const bytes = try uib.write(a, model);
    defer a.free(bytes);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const decoded = try uib.read(a, arena.allocator(), bytes);
    var t = try tree.Tree.init(a, decoded, "Screen", null);
    defer t.deinit();
    const item = t.find("Item").?;
    const label = t.find("Item/Panel/Label").?;
    try testing.expectEqual(@as(tree.Id, 3), label);
    try testing.expectEqual(@as(?tree.Id, 4), t.find("Item/Panel/Mounted"));
    try testing.expectEqual(@as(?tree.Id, 5), t.find("Item/Tail"));
    try testing.expectEqual(label, t.exposure(item, "Position").?.id);
    try testing.expectEqual(@as(u8, 128), t.nodes[item].p.alpha);
    _ = try layout.ensure(&t, view);
    try rect(&t, "Item/Panel/Label", 12, 0, 10, 10);
    try t.setState(item, "mode", "active");
    _ = try layout.ensure(&t, view);
    try rect(&t, "Item/Panel/Label", 42, 0, 10, 10);
    try testing.expectError(error.UnknownState, t.set(item, .state, &.{
        .{ .category = "theme", .name = "lit" },
        .{ .category = "theme", .name = "missing" },
    }));
    try testing.expectEqual(@as(f32, 42), t.nodes[label].p.offset[0]);
    try t.setState(0, "screen", "hide");
    try testing.expect(!t.nodes[t.find("Item/Panel").?].p.visible);
}

const paint_model: uib.Model = .{
    .documents = &.{doc("Screen", .screen, 0)},
    .textures = textures,
    .nodes = &.{
        .{ .end = 6, .component = null, .local = .{ .name = "Root" } },
        .{ .end = 6, .component = null, .local = .{ .name = "Clip", .size = px(100, 90), .clip = true } },
        .{ .end = 3, .component = null, .local = .{
            .name = "Tile",
            .size = px(30, 30),
            .offset = .{ 0.19, 0.75 },
            .sprite = .{ .tex = "art.png" },
        } },
        .{ .end = 6, .component = null, .local = .{
            .name = "Stack",
            .anchor = .bottom,
            .size = .{ .w = .{ .fit = 0 }, .h = .{ .fit = 0 } },
            .layout = .{ .row = .{ .gap = 2 } },
        } },
        .{ .end = 5, .component = null, .local = .{
            .name = "Text",
            .size = .{ .w = .{ .fit = 0 }, .h = .{ .fit = 0 } },
            .text = .{ .style = "test", .str = .{ .literal = "abc" } },
        } },
        .{ .end = 6, .component = null, .local = .{
            .name = "Frame",
            .size = px(20, 20),
            .nine = .{ .tex = "art.png", .border = 8, .border_scale = 0.5 },
        } },
    },
};

test "safe area, fractional device snapping, clip and paint-only patch" {
    var probe: TextProbe = .{};
    var t = try tree.Tree.init(a, paint_model, "Screen", probe.engine());
    defer t.deinit();
    var cache = emit.Cache.init(a);
    defer cache.deinit();
    var zoomed = view;
    zoomed.zoom = 1.5;
    zoomed.safe = .{ 3, 6, 9, 12 };
    _ = try layout.ensure(&t, zoomed);
    try rect(&t, "", 2, 4, 192, 188);
    const initial = try cache.get(&t);
    try testing.expectEqual(@as(f32, 3), initial.list.commands[0].scissor_push.x);
    try testing.expectEqual(@as(f32, 3), initial.list.commands[1].quad.dst.x);
    try testing.expectEqual(@as(f32, 7), initial.list.commands[1].quad.dst.y);
    const tile = t.find("Clip/Tile").?;
    try testing.expectEqual(@as(?tree.Id, tile), hit.hitTest(&t, 5, 8, null));
    try testing.expectEqual(@as(?tree.Id, 0), hit.hitTest(&t, 80, 144, null));
    try t.setPaintTransform(tile, .{ .sx = 2, .dx = 2 });
    _ = try layout.ensure(&t, zoomed);
    const patched = try cache.get(&t);
    try testing.expectEqual(emit.Cache.Span{ .begin = 1, .end = 2 }, patched.patched.?);
    try testing.expectEqual(@as(f32, 90), patched.list.commands[1].quad.dst.w);
    try testing.expectEqual(@as(?tree.Id, tile), hit.hitTest(&t, 5, 8, null));
    try testing.expect(!(try cache.get(&t)).changed);
}

const hidden_nodes: []const uib.Node = &.{
    .{ .end = 5, .component = null, .local = .{ .name = "Root" } },
    .{ .end = 5, .component = null, .local = .{ .name = "A", .size = px(150, 150) } },
    .{ .end = 5, .component = null, .local = .{ .name = "C", .size = px(120, 120) } },
    .{ .end = 5, .component = null, .local = .{ .name = "B", .size = px(100, 100) } },
    .{ .end = 5, .component = null, .local = .{ .name = "D", .size = px(10, 10) } },
};

test "hidden boundary keeps a dirty path through clean layout boundaries" {
    const model: uib.Model = .{ .documents = &.{doc("Screen", .screen, 0)}, .textures = &.{}, .nodes = hidden_nodes };
    var t = try tree.Tree.init(a, model, "Screen", null);
    defer t.deinit();
    const ancestor = t.find("A").?;
    const leaf = t.find("A/C/B/D").?;
    _ = try layout.ensure(&t, view);
    try t.set(ancestor, .visible, false);
    _ = try layout.ensure(&t, view);
    try t.set(leaf, .x, 30);
    _ = try layout.ensure(&t, view);
    try t.set(ancestor, .visible, true);
    _ = try layout.ensure(&t, view);
    try testing.expectEqual(@as(f32, 30), t.nodes[leaf].rect.x);
}

test "twin matches full layout and draw lists over random writes" {
    var screen = doc("Screen", .screen, 0);
    screen.states = &.{.{ .name = "look", .states = &.{
        .{ .name = "dim", .set = &.{.{ .node = "Tile", .prop = .alpha, .value = .{ .byte = 10 } }}, .reset = &.{.{ .node = "Tile", .prop = .x }} },
        .{ .name = "lit", .set = &.{.{ .node = "Tile", .prop = .x, .value = .{ .number = 6 } }}, .reset = &.{.{ .node = "Tile", .prop = .alpha }} },
    } }};
    var nodes = hidden_nodes[0..5].* ++ paint_model.nodes[2..6].*;
    nodes[0].end = nodes.len;
    nodes[5].end = 6;
    nodes[6].end = nodes.len;
    nodes[7].end = 8;
    nodes[8].end = 9;
    const model: uib.Model = .{
        .documents = &.{screen},
        .textures = &(textures[0..1].* ++ [_]uib.Texture{.{ .path = "alt.png", .width = 23, .height = 40 }}),
        .nodes = &nodes,
    };
    var applied: [twin.operation_count]usize = @splat(0);
    for ([_]u64{ 1, 42, 9001 }) |seed| {
        var probe: TextProbe = .{};
        {
            var check = try twin.Twin.init(a, model, "Screen", probe.engine(), view.pixels);
            defer check.deinit();
            check.alternate_style = "alternate";
            errdefer std.debug.print("twin seed {d}, step {d}, op {d}, node {d}\n", .{ seed, check.steps, check.last_operation, check.last_node });
            try check.check();
            var random = std.Random.DefaultPrng.init(seed);
            const rng = random.random();
            const ancestor = check.incremental.find("A").?;
            const leaf = check.incremental.find("A/C/B/D").?;
            try check.apply(ancestor, 3, rng);
            try check.apply(leaf, 0, rng);
            try check.apply(ancestor, 3, rng);
            for (0..3000) |_| try check.step(rng);
            for (23..26) |op| try check.apply(0, @intCast(op), rng);
            const label = check.incremental.find("Stack/Text").?;
            const stack = check.incremental.find("Stack").?;
            if (!check.incremental.nodes[stack].p.visible) try check.apply(stack, 3, rng);
            if (!check.incremental.nodes[label].p.visible) try check.apply(label, 3, rng);
            try check.apply(label, 39, rng);
            const layouts_before_locale = probe.created;
            try check.apply(label, 40, rng);
            try testing.expect(probe.created > layouts_before_locale);
            for (&applied, check.applied) |*total, count| total.* += count;
            try testing.expect(check.cache.patches > 0);
            try testing.expect(check.cache.rebuilds > 0);
            try testing.expect(check.size_modes.parent_positive and check.size_modes.parent_negative);
            try testing.expect(check.size_modes.fit_positive and check.size_modes.texture_percent and check.size_modes.texture_aspect);
        }
        try testing.expect(probe.created > 0);
        try testing.expectEqual(probe.created, probe.released);
    }
    for (applied[0..42], 0..) |count, op| {
        if (count == 0) std.debug.print("twin never applied operation {d}\n", .{op});
        try testing.expect(count > 0);
    }
    try testing.expect(applied[twin.rects_op] > 0);
}

test "main stretch shares spare space and cross stretch fixes the other axis" {
    const model: uib.Model = .{
        .documents = &.{doc("Screen", .screen, 0)},
        .textures = &.{},
        .nodes = &.{
            .{ .end = 3, .component = null, .local = .{
                .name = "Root",
                .layout = .{ .row = .{ .gap = 10, .align_main = .stretch, .align_cross = .stretch } },
                .padding = .{ 10, 15 },
            } },
            .{ .end = 2, .component = null, .local = .{ .name = "Cap", .size = px(20, 20), .max = .{ .w = 40 } } },
            .{ .end = 3, .component = null, .local = .{ .name = "Rest", .size = px(40, 40) } },
        },
    };
    var t = try tree.Tree.init(a, model, "Screen", null);
    defer t.deinit();
    _ = try layout.ensure(&t, view);
    try rect(&t, "Cap", 10, 15, 40, 170);
    try rect(&t, "Rest", 60, 15, 130, 170);
}

test "dirty boundary can become visible before its first arrangement" {
    const model: uib.Model = .{
        .documents = &.{doc("Screen", .screen, 0)},
        .textures = &.{},
        .nodes = &.{
            .{ .end = 4, .component = null, .local = .{ .name = "Root" } },
            .{ .end = 4, .component = null, .local = .{ .name = "Hidden", .visible = false } },
            .{ .end = 4, .component = null, .local = .{ .name = "Boundary", .size = px(70, 70) } },
            .{ .end = 4, .component = null, .local = .{ .name = "Child" } },
        },
    };
    var t = try tree.Tree.init(a, model, "Screen", null);
    defer t.deinit();
    _ = try layout.ensure(&t, view);
    try t.set(t.find("Hidden/Boundary").?, .padding, .{ 2, 3 });
    try t.set(t.find("Hidden").?, .visible, true);
    _ = try layout.ensure(&t, view);
    try rect(&t, "Hidden/Boundary/Child", 2, 3, 66, 64);
}

test "wire rejects overrides that make both axes depend on each other" {
    const model: uib.Model = .{
        .documents = &.{ doc("Base", .component, 0), doc("Screen", .screen, 1) },
        .textures = &.{},
        .nodes = &.{
            .{ .end = 1, .component = null, .local = .{ .name = "Root", .size = .{ .w = .{ .aspect = 2 }, .h = .{ .px = 10 } } } },
            .{ .end = 2, .component = 0, .local = .{ .name = "Root", .overrides = &.{
                .{ .prop = .h, .value = .{ .size = .{ .aspect = 0.5 } } },
            } } },
        },
    };
    const bytes = try uib.write(a, model);
    defer a.free(bytes);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    try testing.expectError(error.BadUiBinary, uib.read(a, arena.allocator(), bytes));
    try testing.expectError(error.InvalidValue, tree.Tree.init(a, model, "Screen", null));
}

test "root instance finds inherited states alongside same-category local states" {
    var base = doc("Base", .component, 0);
    base.states = &.{.{ .name = "theme", .states = &.{.{ .name = "base", .set = &.{
        .{ .prop = .alpha, .value = .{ .byte = 119 } },
    } }} }};
    var screen = doc("Screen", .screen, 1);
    screen.states = &.{.{ .name = "theme", .states = &.{.{ .name = "local" }} }};
    const model: uib.Model = .{
        .documents = &.{ base, screen },
        .textures = &.{},
        .nodes = &.{
            .{ .end = 1, .component = null, .local = .{ .name = "Base" } },
            .{ .end = 2, .component = 0, .local = .{ .name = "Screen", .state = &.{.{ .category = "theme", .name = "base" }} } },
        },
    };
    const bytes = try uib.write(a, model);
    defer a.free(bytes);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const decoded = try uib.read(a, arena.allocator(), bytes);
    var t = try tree.Tree.init(a, decoded, "Screen", null);
    defer t.deinit();
    try testing.expectEqual(@as(u8, 119), t.nodes[0].p.alpha);
}

test "additive fit uses child edges and remeasures on source changes" {
    const model: uib.Model = .{
        .documents = &.{doc("Screen", .screen, 0)},
        .textures = &.{
            textures[0],
            .{ .path = "large.png", .width = 60, .height = 60 },
        },
        .nodes = &.{
            .{ .end = 5, .component = null, .local = .{ .name = "Root" } },
            .{ .end = 5, .component = null, .local = .{
                .name = "Fit",
                .size = .{ .w = .{ .fit = 7 }, .h = .{ .fit = -4 } },
                .padding = .{ 2, 3 },
            } },
            .{ .end = 4, .component = null, .local = .{
                .name = "Nested",
                .size = .{ .w = .{ .fit = -3 }, .h = .{ .fit = 4 } },
                .min = .{ .h = 25 },
                .offset = .{ 8, 4 },
                .pivot = .{ 0.5, 0 },
            } },
            .{ .end = 4, .component = null, .local = .{
                .name = "Sprite",
                .size = .{ .w = .{ .texture = 150 }, .h = .{ .texture = 50 } },
                .max = .{ .w = 40 },
                .sprite = .{ .tex = "art.png" },
            } },
            .{ .end = 5, .component = null, .local = .{
                .name = "Overlay",
                .size = .{ .w = .{ .parent = 5 }, .h = .{ .parent = -6 } },
                .max = .{ .w = 36 },
            } },
        },
    };
    var t = try tree.Tree.init(a, model, "Screen", null);
    defer t.deinit();
    _ = try layout.ensure(&t, view);
    try rect(&t, "Fit", 0, 0, 37.5, 31);
    try rect(&t, "Fit/Overlay", 2, 3, 36, 19);

    const sprite = t.find("Fit/Nested/Sprite").?;
    try t.set(sprite, .region, .{ 2, 2, 12, 14 });
    _ = try layout.ensure(&t, view);
    try rect(&t, "Fit", 0, 0, 26.5, 31);
    try rect(&t, "Fit/Overlay", 2, 3, 27.5, 19);
    try rect(&t, "Fit/Nested/Sprite", 2.5, 7, 18, 7);

    try t.set(sprite, .region, null);
    try t.set(sprite, .tex, "large.png");
    _ = try layout.ensure(&t, view);
    try rect(&t, "Fit", 0, 0, 37.5, 40);
    try rect(&t, "Fit/Overlay", 2, 3, 36, 28);
    try t.set(sprite, .tex, "");
    _ = try layout.ensure(&t, view);
    try rect(&t, "Fit/Nested/Sprite", -8.5, 7, 40, 32);
    try t.set(sprite, .region, .{ 2, 2, 12, 14 });
    _ = try layout.ensure(&t, view);
    try rect(&t, "Fit/Nested/Sprite", 2.5, 7, 18, 7);

    try t.set(sprite, .region, null);
    try t.set(sprite, .w, .{ .texture_aspect = 0.5 });
    try t.set(sprite, .h, .{ .px = 20 });
    _ = try layout.ensure(&t, view);
    try rect(&t, "Fit/Nested/Sprite", -4.5, 7, 32, 20);
    try t.set(sprite, .tex, "art.png");
    _ = try layout.ensure(&t, view);
    try rect(&t, "Fit/Nested/Sprite", 4, 7, 15, 20);

    try t.set(sprite, .w, .{ .texture = 100 });
    try t.set(sprite, .region, .{ 0, 0, 0, 0 });
    _ = try layout.ensure(&t, view);
    try rect(&t, "Fit/Nested/Sprite", 10, 7, 0, 20);
    var cache = emit.Cache.init(a);
    defer cache.deinit();
    try testing.expectEqual(@as(usize, 0), (try cache.get(&t)).list.commands.len);
}

test "Gum stacks give additive parent sizes their full axis and measure only independent children" {
    const stack: schema.Stack = .{ .gap = 3, .gum_positions = true };
    const model: uib.Model = .{
        .documents = &.{doc("Screen", .screen, 0)},
        .textures = textures,
        .nodes = &.{
            .{ .end = 4, .component = null, .local = .{ .name = "Root", .padding = .{ 10, 20 }, .layout = .{ .row = stack } } },
            .{ .end = 2, .component = null, .local = .{
                .name = "First",
                .size = px(20, 20),
                .offset = .{ 4, 5 },
            } },
            .{ .end = 3, .component = null, .local = .{
                .name = "Parent",
                .size = .{ .w = .{ .parent = -10 }, .h = .{ .parent = 6 } },
                .anchor = .center,
                .pivot = .{ 0.5, 0.5 },
            } },
            .{ .end = 4, .component = null, .local = .{
                .name = "Texture",
                .size = .{ .w = .{ .texture = 50 }, .h = .{ .texture = 50 } },
                .sprite = .{ .tex = "art.png" },
            } },
        },
    };
    var t = try tree.Tree.init(a, model, "Screen", null);
    defer t.deinit();
    _ = try layout.ensure(&t, view);
    try rect(&t, "Parent", -48, 17, 170, 166);
    try rect(&t, "Texture", 125, 20, 15, 10);

    try t.set(0, .w, .{ .fit = 6 });
    try t.set(0, .max_w, 66);
    _ = try layout.ensure(&t, view);
    try rect(&t, "", 0, 0, 66, 200);
    try rect(&t, "Parent", 19, 17, 36, 166);

    try t.set(0, .layout, .{ .column = stack });
    try t.set(0, .h, .{ .fit = -3 });
    _ = try layout.ensure(&t, view);
    try rect(&t, "", 0, 0, 50, 75);
    try rect(&t, "Parent", 15, 27.5, 20, 41);

    var safe = view;
    safe.safe = .{ 12, 8, 18, 12 };
    try t.set(0, .h, .{ .parent = 0 });
    _ = try layout.ensure(&t, safe);
    try rect(&t, "", 12, 8, 50, 180);
    try rect(&t, "Parent", 27, -17, 20, 146);
}

test "outline is carried on glyph commands in canvas units and patched without relayout" {
    var probe: TextProbe = .{};
    var t = try tree.Tree.init(a, paint_model, "Screen", probe.engine());
    defer t.deinit();
    var cache = emit.Cache.init(a);
    defer cache.deinit();
    var zoomed = view;
    zoomed.zoom = 2;
    try t.set(t.find("Clip/Stack").?, .y, -20);
    _ = try layout.ensure(&t, zoomed);
    _ = try cache.get(&t);
    const label = t.find("Clip/Stack/Text").?;
    try t.set(label, .outline, .{ .width = 3, .color = .{ 8, 16, 32 } });
    try testing.expectEqual(@as(usize, 0), t.layout_dirty.items.len);
    _ = try layout.ensure(&t, zoomed);
    const frame = try cache.get(&t);
    try testing.expect(frame.patched != null);
    const effect = frame.list.commands[t.nodes[label].cmd_begin].glyph.outline.?;
    try testing.expectEqual(@as(f32, 3), effect.width);
    try testing.expectEqual(@import("draw.zig").Color{ .r = 8, .g = 16, .b = 32, .a = 255 }, effect.color);
}

test "weighted Gum stack children contribute their fit edges on the cross axis" {
    const model: uib.Model = .{
        .documents = &.{doc("Screen", .screen, 0)},
        .textures = &.{},
        .nodes = &.{
            .{ .end = 3, .component = null, .local = .{
                .name = "Root",
                .size = .{ .w = .{ .px = 100 }, .h = .{ .fit = 4 } },
                .layout = .{ .row = .{ .gum_positions = true } },
            } },
            .{ .end = 2, .component = null, .local = .{
                .name = "Weighted",
                .size = .{ .w = .fill, .h = .{ .px = 20 } },
                .offset = .{ 0, 10 },
            } },
            .{ .end = 3, .component = null, .local = .{
                .name = "Overlay",
                .size = .{ .w = .fill, .h = .{ .parent = 2 } },
                .min = .{ .h = 40 },
            } },
        },
    };
    var t = try tree.Tree.init(a, model, "Screen", null);
    defer t.deinit();
    _ = try layout.ensure(&t, view);
    try rect(&t, "", 0, 0, 100, 34);
    try rect(&t, "Weighted", 0, 10, 50, 20);
    try rect(&t, "Overlay", 50, 0, 50, 40);
}

test "fit excludes percentage-positioned children and preserves their placement after resize" {
    const model: uib.Model = .{
        .documents = &.{doc("Screen", .screen, 0)},
        .textures = &.{},
        .nodes = &.{
            .{ .end = 3, .component = null, .local = .{
                .name = "Root",
                .size = .{ .w = .{ .fit = 10 }, .h = .{ .fit = 20 } },
            } },
            .{ .end = 2, .component = null, .local = .{
                .name = "Fixed",
                .size = px(10, 10),
            } },
            .{ .end = 3, .component = null, .local = .{
                .name = "Percent",
                .size = px(40, 40),
                .x_percent = 50,
                .y_percent = 50,
            } },
        },
    };
    var t = try tree.Tree.init(a, model, "Screen", null);
    defer t.deinit();
    _ = try layout.ensure(&t, view);
    try rect(&t, "", 0, 0, 20, 30);
    try rect(&t, "Percent", 10, 15, 40, 40);

    try t.set(0, .layout, .{ .row = .{ .gap = 2, .gum_positions = true } });
    _ = try layout.ensure(&t, view);
    try rect(&t, "Percent", 10, 15, 40, 40);
    try t.set(0, .layout, .{ .column = .{ .gap = 2, .gum_positions = true } });
    _ = try layout.ensure(&t, view);
    try rect(&t, "Percent", 10, 27, 40, 40);

    try t.set(t.find("Percent").?, .x_percent, null);
    _ = try layout.ensure(&t, view);
    try rect(&t, "", 0, 0, 50, 30);
    try rect(&t, "Percent", 0, 27, 40, 40);
}

test "Gum stacks stop measuring at max and use unclamped parent sizes in ratio budgets" {
    const model: uib.Model = .{
        .documents = &.{doc("Screen", .screen, 0)},
        .textures = &.{},
        .nodes = &.{
            .{ .end = 3, .component = null, .local = .{
                .name = "Root",
                .size = .{ .w = .{ .fit = 3 }, .h = .{ .px = 20 } },
                .max = .{ .w = 50 },
                .layout = .{ .row = .{ .gap = 2, .gum_positions = true } },
            } },
            .{ .end = 2, .component = null, .local = .{ .name = "First", .size = px(40, 10) } },
            .{ .end = 3, .component = null, .local = .{ .name = "Second", .size = px(30, 10) } },
        },
    };
    var t = try tree.Tree.init(a, model, "Screen", null);
    defer t.deinit();
    _ = try layout.ensure(&t, view);
    try rect(&t, "", 0, 0, 45, 20);

    try t.set(0, .max_w, null);
    try t.set(0, .gap, -35);
    _ = try layout.ensure(&t, view);
    try rect(&t, "", 0, 0, 38, 20);

    try t.set(0, .w, .{ .px = 100 });
    try t.set(0, .gap, 0);
    const first = t.find("First").?;
    try t.set(first, .w, .{ .parent = -70 });
    try t.set(first, .min_w, 40);
    try t.set(first, .ignore_layout, true);
    try t.set(t.find("Second").?, .w, .{ .fill_weight = 1 });
    _ = try layout.ensure(&t, view);
    try rect(&t, "First", 0, 0, 40, 10);
    try rect(&t, "Second", 40, 0, 70, 10);
}

test "canvas scaler formulas, safe layout, hit testing and retained allocation across view changes" {
    const reference: [2]f32 = .{ 270, 480 };
    var screen_doc = doc("Screen", .screen, 0);
    screen_doc.canvas = reference;
    screen_doc.scaler = .{ .scale_with_screen_size = .{ .screen_match_mode = .expand } };
    const model: uib.Model = .{
        .documents = &.{screen_doc},
        .textures = textures,
        .nodes = &.{
            .{ .end = 3, .component = null, .local = .{ .name = "Root", .clip = true } },
            .{ .end = 2, .component = null, .local = .{
                .name = "Button",
                .anchor = .bottom,
                .pivot = .{ 0.5, 1 },
                .size = px(30, 12),
                .nine = .{ .tex = "art.png", .border = 3 },
            } },
            .{ .end = 3, .component = null, .local = .{
                .name = "Outside",
                .anchor = .bottom_end,
                .offset = .{ 10, 10 },
                .size = px(10, 10),
                .sprite = .{ .tex = "art.png" },
            } },
        },
    };
    var counter = testing.FailingAllocator.init(a, .{});
    var t = try tree.Tree.init(counter.allocator(), model, "Screen", null);
    defer t.deinit();
    var cache = emit.Cache.init(counter.allocator());
    defer cache.deinit();
    const button = t.find("Button").?;
    const outside = t.slot(t.find("Outside").?).?;
    const button_slot = t.slot(button).?;
    var target = layout.defaultView(&t, .{ 720, 1600 });
    target.safe = .{ 14, 190, 26, 170 };
    _ = try layout.ensure(&t, target);
    _ = try cache.get(&t);
    try testing.expectEqual([2]f32{ 270, 600 }, t.reference);
    const allocated = counter.allocated_bytes;

    const cases = [_]struct { scaler: schema.CanvasScaler, dpi: ?f32 = null }{
        .{ .scaler = .letterbox },
        .{ .scaler = .{ .constant_pixel_size = .{ .scale_factor = 2 } } },
        .{ .scaler = .{ .scale_with_screen_size = .{} } },
        .{ .scaler = .{ .scale_with_screen_size = .{ .match = 0.5 } } },
        .{ .scaler = .{ .scale_with_screen_size = .{ .match = 1 } } },
        .{ .scaler = .{ .scale_with_screen_size = .{ .screen_match_mode = .expand } } },
        .{ .scaler = .{ .scale_with_screen_size = .{ .screen_match_mode = .shrink } } },
        .{ .scaler = .{ .constant_physical_size = .{ .physical_unit = .centimeter } }, .dpi = 254 },
        .{ .scaler = .{ .constant_physical_size = .{ .physical_unit = .millimeter } }, .dpi = 254 },
        .{ .scaler = .{ .constant_physical_size = .{ .physical_unit = .inch } }, .dpi = 240 },
        .{ .scaler = .{ .constant_physical_size = .{ .physical_unit = .point } }, .dpi = 144 },
        .{ .scaler = .{ .constant_physical_size = .{ .physical_unit = .pica, .fallback_screen_dpi = 120 } }, .dpi = 0 },
        .{ .scaler = .{ .constant_physical_size = .{} } },
        .{ .scaler = .{ .scale_with_screen_size = .{ .reference_resolution = .{ 360, 640 }, .match = 0.5 } } },
    };
    for ([_][2]f32{ .{ 720, 1600 }, .{ 1080, 2160 }, .{ 1600, 720 }, .{ 1080, 1920 } }) |pixels| {
        const x: f64 = @as(f64, pixels[0]) / 270;
        const y: f64 = @as(f64, pixels[1]) / 480;
        const expected_scales = [_]f64{
            @min(x, y), 2,  x,   @sqrt(x * y), y,  @min(x, y),  @max(x, y),
            100,        10, 240, 2,            20, 96.0 / 72.0, @sqrt((@as(f64, pixels[0]) / 360) * (@as(f64, pixels[1]) / 640)),
        };
        for (cases, expected_scales) |case, expected_scale| {
            target.pixels = pixels;
            target.scaler = case.scaler;
            target.screen_dpi = case.dpi;
            _ = try layout.ensure(&t, target);
            const frame = try cache.get(&t);
            const expected: f32 = @floatCast(expected_scale);
            try testing.expectApproxEqAbs(expected, t.scale, 1e-6);

            const letterbox = case.scaler == .letterbox;
            const offset = layout.origin(&t);
            var expected_safe: [4]f32 = undefined;
            for (0..2) |axis| {
                const extent: f32 = if (letterbox) reference[axis] else @floatCast(@as(f64, pixels[axis]) / expected_scale);
                const margin = if (letterbox) @max(0, (pixels[axis] - reference[axis] * expected) / 2) else 0;
                try testing.expectApproxEqRel(extent, t.reference[axis], 1e-6);
                try testing.expectApproxEqAbs(margin, offset[axis], 1e-6);
                expected_safe[axis] = @max(0, target.safe[axis] - margin) / expected;
                expected_safe[axis + 2] = @max(0, target.safe[axis + 2] - margin) / expected;
            }

            const root_rect = t.nodes[0].rect;
            try testing.expectApproxEqAbs(expected_safe[0], root_rect.x, 1e-6);
            try testing.expectApproxEqAbs(expected_safe[1], root_rect.y, 1e-6);
            try testing.expectApproxEqRel(@max(0, t.reference[0] - expected_safe[0] - expected_safe[2]), root_rect.w, 1e-6);
            try testing.expectApproxEqRel(@max(0, t.reference[1] - expected_safe[1] - expected_safe[3]), root_rect.h, 1e-6);
            const culled = emit.commandNode(&t, outside);
            try testing.expectEqual(culled.cmd_begin, culled.cmd_end);

            const command = frame.list.commands[emit.commandNode(&t, button_slot).cmd_begin];
            const border_scale = switch (case.scaler) {
                .constant_physical_size => |physical| physical.physical_unit.unitsPerInch() / physical.default_sprite_dpi,
                else => 1,
            };
            try testing.expectApproxEqRel(@as(f32, @floatCast(3 * expected_scale * border_scale)), command.nine_slice.dst_border, 1e-6);

            // The physical sizes can place most of this button outside the root clip.
            // Pick one drawable pixel inside the visible part at the bottom center.
            const pick = [2]f32{
                offset[0] + (root_rect.x + root_rect.w / 2) * expected,
                offset[1] + (root_rect.y + root_rect.h) * expected - 1,
            };
            try testing.expectEqual(button, hit.hitTest(&t, pick[0], pick[1], null));
            const canvas = layout.deviceToCanvas(&t, pick);
            try testing.expectApproxEqRel(root_rect.x + root_rect.w / 2, canvas[0], 1e-6);
            try testing.expectApproxEqRel(root_rect.y + root_rect.h - 1 / expected, canvas[1], 1e-6);
            const device = layout.canvasToDevice(&t, canvas);
            for (device, pick) |actual, want| try testing.expectApproxEqRel(want, actual, 1e-6);
        }
    }
    try testing.expectEqual(allocated, counter.allocated_bytes);

    target.scaler = .{ .scale_with_screen_size = .{ .match = -0.1 } };
    try testing.expectError(error.InvalidView, layout.ensure(&t, target));
}

test "safe area only consumes the part beyond the letterbox" {
    const model: uib.Model = .{
        .documents = &.{doc("Screen", .screen, 0)},
        .textures = &.{},
        .nodes = &.{.{ .end = 1, .component = null, .local = .{ .name = "Root" } }},
    };
    var t = try tree.Tree.init(a, model, "Screen", null);
    defer t.deinit();
    const target: tree.Tree.View = .{
        .reference = .{ 200, 200 },
        .pixels = .{ 600, 400 },
        .safe = .{ 80, 24, 140, 10 },
    };
    _ = try layout.ensure(&t, target);
    try rect(&t, "", 0, 12, 180, 183);
    var tall = target;
    tall.pixels = .{ 400, 600 };
    tall.safe = .{ 16, 160, 4, 90 };
    _ = try layout.ensure(&t, tall);
    try rect(&t, "", 8, 30, 190, 170);
}

test "fit text emission keeps the measured width across padding roundoff" {
    const model: uib.Model = .{
        .documents = &.{doc("Screen", .screen, 0)},
        .textures = &.{},
        .nodes = &.{
            .{ .end = 2, .component = null, .local = .{ .name = "Root" } },
            .{ .end = 2, .component = null, .local = .{
                .name = "Label",
                .size = .{ .w = .{ .fit = 0 }, .h = .{ .fit = 0 } },
                .padding = .{ 0.9, 0.9 },
                .text = .{ .style = "alternate", .str = .{ .literal = "x" }, .wrap = .word },
            } },
        },
    };
    var probe: TextProbe = .{};
    var t = try tree.Tree.init(a, model, "Screen", probe.engine());
    defer t.deinit();
    var cache = emit.Cache.init(a);
    defer cache.deinit();
    _ = try layout.ensure(&t, view);
    const n = t.nodes[t.find("Label").?];
    try testing.expect(n.rect.w - 2 * n.p.padding[0] < n.fit_text_width.?);
    _ = try cache.get(&t);
    try testing.expectEqual(n.fit_text_width, probe.last_width);
}

test "binary reader and runtime reject exponential instance counts" {
    const levels = 16;
    var docs: [levels]uib.Document = undefined;
    var nodes: [levels * 3]uib.Node = undefined;
    var names: [levels][8]u8 = undefined;
    for (0..levels) |i| {
        const name = try std.fmt.bufPrint(&names[i], "C{d:0>2}", .{i});
        docs[i] = doc(name, if (i == levels - 1) .screen else .component, @intCast(i * 3));
        const component: ?u32 = if (i == 0) null else @intCast(i - 1);
        nodes[i * 3] = .{ .end = @intCast(i * 3 + 3), .component = null, .local = .{ .name = "R" } };
        nodes[i * 3 + 1] = .{ .end = @intCast(i * 3 + 2), .component = component, .local = .{ .name = "L" } };
        nodes[i * 3 + 2] = .{ .end = @intCast(i * 3 + 3), .component = component, .local = .{ .name = "M" } };
    }
    const model: uib.Model = .{ .documents = &docs, .textures = &.{}, .nodes = &nodes };
    const bytes = try uib.write(a, model);
    defer a.free(bytes);
    try testing.expect(bytes.len < 8192);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    try testing.expectError(error.ValidationLimit, uib.read(a, arena.allocator(), bytes));
    try testing.expectError(error.ExpansionLimit, tree.Tree.init(a, model, docs[levels - 1].name, null));
    var inputs: [levels]bake.Input = undefined;
    var children: [levels][2]schema.Node = undefined;
    for (&inputs, &children, docs, 0..) |*input, *kids, d, i| {
        const instance = if (i == 0) null else docs[i - 1].name;
        kids.* = .{ .{ .name = "L", .instance = instance }, .{ .name = "M", .instance = instance } };
        input.* = .{ .path = d.name, .document = .{
            .kind = d.kind,
            .name = d.name,
            .root = .{ .name = "R", .children = kids },
        } };
    }
    var diag: zon.Diagnostics = .{ .arena = arena.allocator() };
    try testing.expectError(error.BakeFailed, bake.build(a, &diag, testing.io, std.Io.Dir.cwd(), &inputs, .{}));
    try testing.expect(std.mem.indexOf(u8, diag.messages.items[0], "instantiation exceeds the limit") != null);
}

test "baked category restores instance and base values when switching states" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var diag: zon.Diagnostics = .{ .arena = arena.allocator() };
    errdefer for (diag.messages.items) |message| std.debug.print("{s}\n", .{message});
    const component = try zon.parse(a, "Part.ui.zon",
        \\.{
        \\    .kind = .component, .name = "Part", .root = .{ .name = "Root" },
        \\    .states = .{
        \\        .look = .{
        \\            .A = .{ .{ "", .alpha, 10 } },
        \\            .B = .{ .{ "", .x, 5 } },
        \\        },
        \\        .theme = .{ .dark = .{ .{ "", .alpha, 80 } } },
        \\    },
        \\}
    , &diag);
    const screen = try zon.parse(a, "Screen.ui.zon",
        \\.{
        \\    .kind = .screen, .name = "Screen",
        \\    .root = .{ .name = "Root", .children = .{
        \\        .{ .name = "Default", .instance = "Part" },
        \\        .{ .name = "Themed", .instance = "Part", .state = .{ .theme = "dark", .look = "A" } },
        \\        .{ .name = "Custom", .instance = "Part", .state = .{ .look = "A" }, .overrides = .{ .alpha = 83 } },
        \\    } },
        \\    .states = .{ .outer = .{
        \\        .A = .{ .{ "Custom", .state, .{ .look = "A" } }, .{ "Themed", .state, .{ .look = "B" } } },
        \\        .B = .{},
        \\    } },
        \\}
    , &diag);
    const before = try zon.writeAlloc(a, component);
    defer a.free(before);
    const model = try bake.build(a, &diag, testing.io, std.Io.Dir.cwd(), &.{
        .{ .path = "Part.ui.zon", .document = component },
        .{ .path = "Screen.ui.zon", .document = screen },
    }, .{});
    const after = try zon.writeAlloc(a, component);
    defer a.free(after);
    try testing.expectEqualStrings(before, after);
    try testing.expectEqual(schema.Property.alpha, model.documents[0].states[0].states[1].reset[0].prop);
    const bytes = try uib.write(a, model);
    defer a.free(bytes);
    const decoded = try uib.read(a, arena.allocator(), bytes);
    var t = try tree.Tree.init(a, decoded, "Screen", null);
    defer t.deinit();
    for ([_][]const u8{ "Default", "Custom", "Themed" }, [_]u8{ 255, 83, 80 }, [_]u8{ 255, 83, 10 }) |path, alpha, initial| {
        const id = t.find(path).?;
        try testing.expectEqual(initial, t.nodes[id].p.alpha);
        try t.setState(id, "look", "A");
        try testing.expectEqual(@as(u8, 10), t.nodes[id].p.alpha);
        try t.setState(id, "look", "B");
        try testing.expectEqual(alpha, t.nodes[id].p.alpha);
        try testing.expectEqual(@as(f32, 5), t.nodes[id].p.offset[0]);
    }
    const custom = t.find("Custom").?;
    const themed = t.find("Themed").?;
    try t.setState(0, "outer", "A");
    try testing.expectEqual(@as(u8, 10), t.nodes[custom].p.alpha);
    try testing.expectEqual(@as(u8, 80), t.nodes[themed].p.alpha);
    try t.setState(0, "outer", "B");
    try testing.expectEqual(@as(u8, 83), t.nodes[custom].p.alpha);
    try testing.expectEqual(@as(u8, 10), t.nodes[themed].p.alpha);
}

test "bake checks state bounds against the restored default" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var diag: zon.Diagnostics = .{ .arena = arena.allocator() };
    const document = try zon.parse(a, "Screen.ui.zon",
        \\.{
        \\    .kind = .screen, .name = "Screen",
        \\    .root = .{
        \\        .name = "Root",
        \\        .state = .{ .look = "A" },
        \\        .children = .{ .{ .name = "Child", .max = .{ .w = 50 } } },
        \\    },
        \\    .states = .{ .look = .{
        \\        .A = .{ .{ "Child", .max_w, 100 } },
        \\        .B = .{ .{ "Child", .min_w, 75 } },
        \\    } },
        \\}
    , &diag);
    const inputs: []const bake.Input = &.{.{ .path = "Screen.ui.zon", .document = document }};
    try testing.expectError(error.BakeFailed, bake.build(a, &diag, testing.io, std.Io.Dir.cwd(), inputs, .{}));
    try testing.expectEqual(@as(usize, 1), diag.messages.items.len);
    try testing.expect(std.mem.indexOf(u8, diag.messages.items[0], ".states.look.B: state writes conflict with restored base properties") != null);

    const valid = try zon.parse(a, "Part.ui.zon",
        \\.{
        \\    .kind = .component, .name = "Part",
        \\    .root = .{
        \\        .name = "Root",
        \\        .state = .{ .look = "A" },
        \\        .children = .{ .{ .name = "Child" } },
        \\    },
        \\    .states = .{ .look = .{
        \\        .A = .{ .{ "Child", .min_w, 100 } },
        \\        .B = .{ .{ "Child", .max_w, 75 } },
        \\    } },
        \\}
    , &diag);
    const screen = try zon.parse(a, "Outer.ui.zon",
        \\.{
        \\    .kind = .screen, .name = "Outer",
        \\    .root = .{ .name = "Root", .children = .{ .{ .name = "Part", .instance = "Part" } } },
        \\    .states = .{ .outer = .{ .on = .{ .{ "Part", .state, .{ .look = "B" } } } } },
        \\}
    , &diag);
    diag.messages.clearRetainingCapacity();
    const model = try bake.build(a, &diag, testing.io, std.Io.Dir.cwd(), &.{
        .{ .path = "Part.ui.zon", .document = valid },
        .{ .path = "Outer.ui.zon", .document = screen },
    }, .{});
    const bytes = try uib.write(a, model);
    defer a.free(bytes);
    const decoded = try uib.read(a, arena.allocator(), bytes);
    var t = try tree.Tree.init(a, decoded, "Outer", null);
    defer t.deinit();
    try t.setState(0, "outer", "on");
    const p = t.nodes[t.find("Part/Child").?].p;
    try testing.expectEqual(@as(?f32, null), p.min.w);
    try testing.expectEqual(@as(?f32, 75), p.max.w);
}

test "layered root instances normalize inherited states and remember authored restores" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var diag: zon.Diagnostics = .{ .arena = arena.allocator() };
    const part = try zon.parse(a, "Part.ui.zon",
        \\.{
        \\    .kind = .component, .name = "Part",
        \\    .root = .{ .name = "Root", .state = .{ .look = "A" } },
        \\    .states = .{ .look = .{
        \\        .A = .{ .{ "", .alpha, 10 } },
        \\        .B = .{ .{ "", .x, 5 } },
        \\    } },
        \\}
    , &diag);
    const screen = try zon.parse(a, "Screen.ui.zon",
        \\.{
        \\    .kind = .screen, .name = "Screen",
        \\    .root = .{ .name = "Root", .instance = "Part", .state = .{ .look = "B" } },
        \\    .states = .{
        \\        .look = .{ .C = .{ .{ "", .y, 6 } } },
        \\        .blink = .{
        \\            .A = .{ .{ "", .alpha, 20 } },
        \\            .B = .{},
        \\        },
        \\    },
        \\}
    , &diag);
    const model = try bake.build(a, &diag, testing.io, std.Io.Dir.cwd(), &.{
        .{ .path = "Part.ui.zon", .document = part },
        .{ .path = "Screen.ui.zon", .document = screen },
    }, .{});
    var t = try tree.Tree.init(a, model, "Screen", null);
    defer t.deinit();
    try testing.expectEqual(@as(u8, 255), t.nodes[0].p.alpha);
    try t.setState(0, "blink", "A");
    try t.setState(0, "blink", "B");
    try testing.expectEqual(@as(u8, 255), t.nodes[0].p.alpha);
    try t.setState(0, "look", "A");
    try testing.expectEqual(@as(u8, 10), t.nodes[0].p.alpha);
    try t.setState(0, "look", "C");
    try testing.expectEqual(@as(u8, 255), t.nodes[0].p.alpha);
    try testing.expectEqual([2]f32{ 0, 6 }, t.nodes[0].p.offset);
    try t.setState(0, "look", "B");
    try testing.expectEqual([2]f32{ 5, 0 }, t.nodes[0].p.offset);
}

test "batched twin checks item recycling, nesting, reordering and writes" {
    const model: uib.Model = .{
        .textures = textures,
        .documents = &.{ doc("List", .screen, 0), doc("Row", .component, 2) },
        .nodes = &.{
            .{ .end = 2, .component = null, .local = .{ .name = "Root", .clip = true } },
            .{ .end = 2, .component = null, .local = .{ .name = "Rows", .layout = .{ .column = .{} } } },
            .{ .end = 4, .component = null, .local = .{ .name = "Row", .size = px(40, 24) } },
            .{ .end = 4, .component = null, .local = .{ .name = "Icon", .size = px(12, 12), .sprite = .{ .tex = "art.png" } } },
        },
    };
    var pair = try twin.Twin.init(a, model, "List", null, view.pixels);
    defer pair.deinit();
    pair.batch = 8;
    try pair.incremental.reserve("Row", 5);
    try pair.reference.reserve("Row", 5);
    try pair.check();
    const first = try pair.addItem(1, "Row");
    const second = try pair.addItem(1, "Row");
    const nested = try pair.addItem(first, "Row");
    const icon = try pair.incremental.itemNode(first, 1);
    try testing.expectEqual(icon, pair.incremental.findFrom(first, "Icon").?);
    try pair.check();
    try pair.moveItem(second, first);
    try testing.expectEqual(@as(f32, 24), pair.incremental.readNode(second).?.rect.y);
    try pair.check();
    try testing.expectEqual(@as(f32, 0), pair.incremental.readNode(second).?.rect.y);
    try pair.removeItem(first);
    try testing.expectEqual(null, pair.incremental.slot(nested));
    try testing.expectEqual(null, pair.incremental.slot(icon));
    const replacement = try pair.addItem(1, "Row");
    try testing.expect(replacement > nested);
    var prng = std.Random.DefaultPrng.init(42);
    var nested_randomly = false;
    for (0..1024) |step| {
        if (step == 512) {
            try pair.check();
            pair.batch = 1;
        }
        try pair.step(prng.random());
        if (pair.last_operation != twin.add_item_op) continue;
        const parent = pair.incremental.readNode(pair.last_node).?;
        if (parent.item_root != null and parent.last != null and pair.incremental.nodes[parent.last.?].component != null)
            nested_randomly = true;
    }
    try pair.check();
    try testing.expect(nested_randomly);
    for (pair.applied[twin.add_item_op..]) |count| try testing.expect(count > 0);
}

test "moveNode reorders authored siblings for paint and hit testing, and refuses the root" {
    const model: uib.Model = .{
        .textures = textures,
        .documents = &.{doc("Screen", .screen, 0)},
        .nodes = &.{
            .{ .end = 5, .component = null, .local = .{ .name = "Root" } },
            .{ .end = 2, .component = null, .local = .{ .name = "A", .size = px(60, 60), .sprite = .{ .tex = "art.png" } } },
            .{ .end = 3, .component = null, .local = .{ .name = "B", .size = px(60, 60), .offset = .{ 20, 20 }, .sprite = .{ .tex = "art.png" } } },
            .{ .end = 5, .component = null, .local = .{ .name = "C", .size = px(10, 10), .offset = .{ 100, 100 } } },
            .{ .end = 5, .component = null, .local = .{ .name = "D", .size = px(4, 4) } },
        },
    };
    var pair = try twin.Twin.init(a, model, "Screen", null, view.pixels);
    defer pair.deinit();
    try pair.check();
    const t = &pair.incremental;
    const first = t.find("A").?;
    const second = t.find("B").?;
    try testing.expectEqual(@as(?tree.Id, second), hit.hitTest(t, 30, 30, null));
    try pair.moveNode(first, null);
    try pair.check();
    try testing.expectEqual(@as(?tree.Id, first), hit.hitTest(t, 30, 30, null));
    try testing.expectEqual(@as(?tree.Id, second), hit.hitTest(t, 70, 70, null));
    try pair.moveNode(first, second);
    try pair.check();
    try testing.expectEqual(@as(?tree.Id, second), hit.hitTest(t, 30, 30, null));
    try testing.expectError(error.UnknownNode, t.moveNode(0, null));
    // Before a node of another parent is refused; before itself, or before the sibling it already precedes, is a no-op.
    try testing.expectError(error.InvalidValue, t.moveNode(first, t.find("C/D").?));
    const revision = t.revision;
    try pair.moveNode(first, first);
    try pair.moveNode(first, second);
    try testing.expectEqual(revision, t.revision);
    try pair.check();
    try testing.expectEqual(@as(?tree.Id, second), hit.hitTest(t, 30, 30, null));
}

test "non-wrapping text aligns signed overflow and reuses intrinsic layout" {
    const model: uib.Model = .{
        .documents = &.{doc("Screen", .screen, 0)},
        .textures = &.{},
        .nodes = &.{
            .{ .end = 2, .component = null, .local = .{ .name = "Root" } },
            .{ .end = 2, .component = null, .local = .{
                .name = "Label",
                .size = .{ .w = .{ .px = 80 }, .h = .{ .fit = 0 } },
                .text = .{ .style = "wide", .str = .{ .literal = "0123456789" }, .wrap = .none, .halign = .center },
            } },
        },
    };
    var probe: TextProbe = .{};
    var t = try tree.Tree.init(a, model, "Screen", probe.engine());
    defer t.deinit();
    var cache = emit.Cache.init(a);
    defer cache.deinit();
    _ = try layout.ensure(&t, view);
    const center = try cache.get(&t);
    try testing.expectEqual(@as(f32, -7), center.list.commands[0].glyph.dst.x);
    try testing.expectEqual(@as(?f32, null), probe.last_width);
    try testing.expectEqual(@as(u32, 1), probe.created);
    var rtl = view;
    rtl.rtl = true;
    _ = try layout.ensure(&t, rtl);
    _ = try cache.get(&t);
    try testing.expectEqual(@as(u32, 2), probe.created);
    try t.set(1, .halign, .end);
    _ = try layout.ensure(&t, view);
    const end = try cache.get(&t);
    try testing.expectEqual(@as(f32, -15), end.list.commands[0].glyph.dst.x);
    try t.set(1, .wrap, .word);
    _ = try layout.ensure(&t, view);
    const wrapped = try cache.get(&t);
    try testing.expectEqual(@as(?f32, 80), probe.last_width);
    try testing.expectEqual(@as(f32, -15), wrapped.list.commands[0].glyph.dst.x);
}

test "runtime IDs reject stale generations and skip zero on wrap" {
    const model: uib.Model = .{
        .textures = &.{},
        .documents = &.{ doc("List", .screen, 0), doc("Row", .component, 2) },
        .nodes = &.{
            .{ .end = 2, .component = null, .local = .{ .name = "Root" } },
            .{ .end = 2, .component = null, .local = .{ .name = "Row" } },
            .{ .end = 4, .component = null, .local = .{ .name = "Row" } },
            .{ .end = 4, .component = null, .local = .{ .name = "Icon" } },
        },
    };
    var t = try tree.Tree.init(a, model, "List", null);
    defer t.deinit();
    const first = try t.addItem(0, "Row");
    const icon = try t.itemNode(first, 1);
    const slot = t.slot(first).?;
    try t.moveItem(first, 1);
    try testing.expectEqual(@as(?tree.Id, 1), t.find("Row"));
    try testing.expectEqual(first + 1, icon);
    try testing.expectEqual(@as(tree.Id, 1), first >> 32);
    try testing.expectEqual(null, t.slot(slot));
    try testing.expectEqual(null, t.slot((@as(tree.Id, 1) << 32) | 1));

    try t.removeItem(first);
    const second = try t.addItem(0, "Row");
    try testing.expectEqual(slot, t.slot(second).?);
    try testing.expectEqual(@as(tree.Id, 2), second >> 32);
    try testing.expectError(error.UnknownNode, t.set(icon, .visible, false));
    try testing.expectError(error.UnknownNode, t.removeItem(first));

    try t.removeItem(second);
    t.nodes[slot].generation = std.math.maxInt(u32) - 1;
    const last = try t.addItem(0, "Row");
    try testing.expectEqual(@as(tree.Id, std.math.maxInt(u32)), last >> 32);
    try t.removeItem(last);
    const wrapped = try t.addItem(0, "Row");
    try testing.expectEqual(first, wrapped);
    try testing.expectEqual(slot, t.slot(wrapped).?);
    try testing.expectError(error.UnknownNode, t.removeItem(last));
    try testing.expectEqual(@as(?tree.Id, 1), t.find("Row"));
}

test "50 eleven-node rows recycle for 200000 frames without growing at the default cap" {
    var nodes: [13]uib.Node = undefined;
    nodes[0] = .{ .end = 2, .component = null, .local = .{ .name = "Viewport" } };
    nodes[1] = .{ .end = 2, .component = null, .local = .{ .name = "List" } };
    nodes[2] = .{ .end = 13, .component = null, .local = .{ .name = "Row" } };
    for (3..13) |i| nodes[i] = .{ .end = @intCast(i + 1), .component = null, .local = .{ .name = "Child" } };
    const model: uib.Model = .{
        .textures = &.{},
        .documents = &.{ doc("List", .screen, 0), doc("Row", .component, 2) },
        .nodes = &nodes,
    };
    var allocator = testing.FailingAllocator.init(a, .{});
    var t = try tree.Tree.init(allocator.allocator(), model, "List", null);
    defer t.deinit();
    try testing.expectEqual(@as(usize, 1024), t.max_nodes);
    var ids: [50]tree.Id = undefined;
    for (&ids) |*id| id.* = try t.addItem(1, "Row");
    const first = ids[0];
    const list_node = t.readNode(1).?;
    const allocated = allocator.allocated_bytes;
    for (0..200_000) |_| {
        for (ids) |id| try t.removeItem(id);
        for (&ids) |*id| id.* = try t.addItem(1, "Row");
    }
    try testing.expectEqual(allocated, allocator.allocated_bytes);
    try testing.expect(list_node == t.readNode(1).?);
    try testing.expectEqual(@as(usize, 552), t.nodes.len);
    try testing.expectEqual(@as(tree.Id, 200_001), ids[0] >> 32);
    try testing.expectError(error.UnknownNode, t.removeItem(first));
}

test "scroll patches visible nodes and culls subtrees consistently with picking" {
    const model: uib.Model = .{
        .textures = textures,
        .documents = &.{doc("Screen", .screen, 0)},
        .nodes = &.{
            .{ .end = 6, .component = null, .local = .{ .name = "Root", .size = px(60, 30), .clip = true } },
            .{ .end = 6, .component = null, .local = .{ .name = "NestedClip", .size = px(60, 60), .clip = true } },
            .{ .end = 6, .component = null, .local = .{ .name = "Content", .size = px(60, 80) } },
            .{ .end = 4, .component = null, .local = .{ .name = "First", .size = px(20, 20), .sprite = .{ .tex = "art.png" } } },
            .{ .end = 6, .component = null, .local = .{ .name = "Second", .size = px(20, 20), .offset = .{ 0, 35 } } },
            .{ .end = 6, .component = null, .local = .{ .name = "Overflow", .size = px(20, 20), .offset = .{ 0, -10 }, .sprite = .{ .tex = "art.png" } } },
        },
    };
    var pair = try twin.Twin.init(a, model, "Screen", null, view.pixels);
    defer pair.deinit();
    try pair.check();
    const t = &pair.incremental;
    try testing.expectEqual(@as(usize, 6), pair.cache.commands.items.len);
    try testing.expectEqual(@as(?tree.Id, 5), hit.hitTest(t, 5, 27, null));

    for ([_]f32{ -2, -12, 6, 0 }) |offset| {
        try t.setPositionOffset(2, .{ 0, offset });
        try pair.reference.setPositionOffset(2, .{ 0, offset });
        try testing.expect(!try layout.ensure(t, pair.view));
        // An individual paint write can share a dirty subtree with a scroll write.
        try t.set(3, .alpha, 170);
        try pair.reference.set(3, .alpha, 170);
        _ = try layout.ensure(t, pair.view);
        const frame = try pair.cache.get(t);
        if (offset == -2) try testing.expectEqual(emit.Cache.Span{ .begin = 2, .end = 4 }, frame.patched.?);
        if (offset == 6) {
            try testing.expect(frame.patched == null);
            try testing.expectEqual(@as(usize, 5), frame.list.commands.len);
            const culled = emit.commandNode(t, 5);
            try testing.expectEqual(culled.cmd_begin, culled.cmd_end);
            try testing.expectEqual(@as(?tree.Id, 2), hit.hitTest(t, 5, 27, null));
        } else {
            try testing.expectEqual(@as(usize, 6), frame.list.commands.len);
            const y: f32 = if (offset == -12) 15 else 27;
            try testing.expectEqual(@as(?tree.Id, 5), hit.hitTest(t, 5, y, null));
        }
        try pair.check();
    }
}

test "dirty descendant rebuilds when its arranged ancestor returns to the clip" {
    const model: uib.Model = .{
        .textures = textures,
        .documents = &.{doc("Screen", .screen, 0)},
        .nodes = &.{
            .{ .end = 8, .component = null, .local = .{ .name = "Root", .size = px(100, 100), .clip = true } },
            .{ .end = 8, .component = null, .local = .{ .name = "Y", .size = px(100, 100) } },
            .{ .end = 3, .component = null, .local = .{ .name = "S1", .size = px(5, 5), .sprite = .{ .tex = "art.png" } } },
            .{ .end = 4, .component = null, .local = .{ .name = "S2", .size = px(5, 5), .sprite = .{ .tex = "art.png" } } },
            .{ .end = 5, .component = null, .local = .{ .name = "S3", .size = px(5, 5), .sprite = .{ .tex = "art.png" } } },
            .{ .end = 6, .component = null, .local = .{ .name = "S4", .size = px(5, 5), .sprite = .{ .tex = "art.png" } } },
            .{ .end = 7, .component = null, .local = .{ .name = "S5", .size = px(5, 5), .sprite = .{ .tex = "art.png" } } },
            .{ .end = 8, .component = null, .local = .{ .name = "X", .size = px(5, 5), .sprite = .{ .tex = "art.png" } } },
        },
    };
    var t = try tree.Tree.init(a, model, "Screen", null);
    defer t.deinit();
    var cache = emit.Cache.init(a);
    defer cache.deinit();
    _ = try layout.ensure(&t, view);
    try testing.expectEqual(@as(usize, 8), (try cache.get(&t)).list.commands.len);
    try t.set(1, .y, 300);
    _ = try layout.ensure(&t, view);
    try testing.expectEqual(@as(usize, 2), (try cache.get(&t)).list.commands.len);
    try t.set(7, .alpha, 100); // X queued before Y
    try t.set(1, .y, 0);
    _ = try layout.ensure(&t, view);
    const frame = try cache.get(&t);
    try testing.expect(frame.patched == null);
    try testing.expectEqual(@as(usize, 8), frame.list.commands.len);
    try testing.expectEqual(@as(u8, 100), frame.list.commands[6].quad.tint.a);
}

test "zero-size groups and transformed overflowing children draw and hit inside the ancestor clip" {
    const model: uib.Model = .{
        .textures = textures,
        .documents = &.{doc("Screen", .screen, 0)},
        .nodes = &.{
            .{ .end = 5, .component = null, .local = .{ .name = "Viewport", .size = px(100, 100), .clip = true } },
            .{ .end = 3, .component = null, .local = .{ .name = "Row", .size = px(100, 20), .offset = .{ 0, -25 } } },
            .{ .end = 3, .component = null, .local = .{ .name = "Badge", .size = px(20, 20), .offset = .{ 0, 15 }, .sprite = .{ .tex = "art.png" } } },
            .{ .end = 5, .component = null, .local = .{ .name = "Group", .size = px(0, 0) } },
            .{ .end = 5, .component = null, .local = .{ .name = "Icon", .size = px(20, 20), .offset = .{ 40, 10 }, .sprite = .{ .tex = "art.png" } } },
        },
    };
    var t = try tree.Tree.init(a, model, "Screen", null);
    defer t.deinit();
    var cache = emit.Cache.init(a);
    defer cache.deinit();
    _ = try layout.ensure(&t, view);
    const frame = try cache.get(&t);
    try testing.expectEqual(@as(usize, 4), frame.list.commands.len);
    try testing.expectEqual(@as(f32, -10), frame.list.commands[1].quad.dst.y);
    try testing.expectEqual(@as(?tree.Id, 2), hit.hitTest(&t, 5, 5, null));
    try testing.expectEqual(@as(?tree.Id, 4), hit.hitTest(&t, 45, 15, null));
    try testing.expectEqual(@as(?tree.Id, null), hit.hitTest(&t, 5, -5, null));

    try t.setPaintTransform(2, .{ .dy = -20 });
    try testing.expect(!try layout.ensure(&t, view));
    try testing.expectEqual(@as(usize, 3), (try cache.get(&t)).list.commands.len);
    try testing.expect(t.nodes[1].paint_skipped);
    try testing.expectEqual(@as(?tree.Id, 0), hit.hitTest(&t, 5, 5, null));
    try t.setPaintTransform(2, .{ .dy = 5, .sy = 2, .pivot = .{ 0.5, 0 } });
    try testing.expect(!try layout.ensure(&t, view));
    try testing.expectEqual(@as(usize, 4), (try cache.get(&t)).list.commands.len);
    try testing.expectEqual(@as(?tree.Id, 2), hit.hitTest(&t, 5, 5, null));

    try t.set(1, .clip, true);
    _ = try layout.ensure(&t, view);
    try testing.expectEqual(@as(usize, 3), (try cache.get(&t)).list.commands.len);
    try testing.expectEqual(@as(?tree.Id, 0), hit.hitTest(&t, 5, 5, null));
}

test "text layout precedes culling and accounts for signed overflow and outline extent" {
    const model: uib.Model = .{
        .textures = &.{},
        .documents = &.{doc("Screen", .screen, 0)},
        .nodes = &.{
            .{ .end = 4, .component = null, .local = .{ .name = "Viewport", .size = px(100, 100), .clip = true } },
            .{ .end = 2, .component = null, .local = .{
                .name = "Overflow",
                .size = px(5, 12),
                .offset = .{ 104, 0 },
                .text = .{ .style = "test", .str = .{ .literal = "AB" }, .wrap = .none, .halign = .end },
            } },
            .{ .end = 3, .component = null, .local = .{
                .name = "Outlined",
                .size = px(10, 12),
                .offset = .{ 102, 25 },
                .text = .{
                    .style = "test",
                    .str = .{ .literal = "C" },
                    .wrap = .none,
                    .outline = .{ .width = 3, .color = .{ 8, 16, 32 } },
                },
            } },
            .{ .end = 4, .component = null, .local = .{
                .name = "Offscreen",
                .size = px(10, 12),
                .offset = .{ 120, 50 },
                .text = .{ .style = "test", .str = .{ .literal = "D" }, .wrap = .none },
            } },
        },
    };
    var probe: TextProbe = .{ .mode = .sdf };
    var t = try tree.Tree.init(a, model, "Screen", probe.engine());
    defer t.deinit();
    var cache = emit.Cache.init(a);
    defer cache.deinit();
    _ = try layout.ensure(&t, view);
    try testing.expectEqual(@as(u32, 3), probe.created);
    const initial = try cache.get(&t);
    try testing.expectEqual(@as(usize, 5), initial.list.commands.len);
    try testing.expectEqual(@as(f32, 86), initial.list.commands[1].glyph.dst.x);
    try testing.expectEqual(@as(?tree.Id, 1), hit.hitTest(&t, 90, 5, null));
    try testing.expectEqual(@as(f32, 102), t.nodes[2].rect.x);
    try testing.expectEqual(@as(f32, 99), initial.list.commands[3].glyph.dst.x);
    try testing.expectEqual(@as(f32, 3), initial.list.commands[3].glyph.outline.?.width);
    try testing.expectEqual(@as(?tree.Id, 2), hit.hitTest(&t, 99, 29, null));

    try t.setPositionOffset(3, .{ -30, 0 });
    try testing.expect(!try layout.ensure(&t, view));
    try testing.expectEqual(@as(usize, 6), (try cache.get(&t)).list.commands.len);
    try testing.expectEqual(@as(u32, 3), probe.created);
}

test "subtree bounds retain pixels at fractional paint boundaries" {
    const edge: f32 = 1 + 0x1p-23;
    const model: uib.Model = .{
        .textures = textures,
        .documents = &.{doc("Screen", .screen, 0)},
        .nodes = &.{
            .{ .end = 3, .component = null, .local = .{ .name = "Clip", .size = px(1, 10), .clip = true } },
            .{ .end = 3, .component = null, .local = .{ .name = "Group", .size = px(0, 0) } },
            .{ .end = 3, .component = null, .local = .{
                .name = "Icon",
                .size = px(edge, 10),
                .offset = .{ edge, 0 },
                .sprite = .{ .tex = "art.png" },
            } },
        },
    };
    var t = try tree.Tree.init(a, model, "Screen", null);
    defer t.deinit();
    var cache = emit.Cache.init(a);
    defer cache.deinit();
    try t.setPaintTransform(1, .{ .dx = 1024 });
    try t.setPaintTransform(2, .{ .dx = -1024, .sx = 0.5 - 0x1p-24, .pivot = .{ -1, 0.5 } });
    _ = try layout.ensure(&t, view);
    const frame = try cache.get(&t);
    try testing.expectEqual(@as(usize, 3), frame.list.commands.len);
    try testing.expectEqual(@as(f32, 0), frame.list.commands[1].quad.dst.x);
    try testing.expectEqual(@as(?tree.Id, 2), hit.hitTest(&t, 0, 5, null));
}

fn acceptAll(_: *anyopaque, _: tree.Id) bool {
    return true;
}

test "hit policy follows Gum: a non-root parent only exposes children over its own rect" {
    const nodes = [_]uib.Node{
        .{ .end = 3, .component = null, .local = .{ .name = "Root", .size = px(200, 200) } },
        .{ .end = 3, .component = null, .local = .{ .name = "Panel", .size = px(50, 50) } },
        .{ .end = 3, .component = null, .local = .{ .name = "Button", .size = px(20, 20), .offset = .{ 100, 100 }, .sprite = .{ .tex = "art.png" } } },
    };
    const model: uib.Model = .{ .textures = textures, .documents = &.{doc("Screen", .screen, 0)}, .nodes = &nodes };
    var t = try tree.Tree.init(a, model, "Screen", null);
    defer t.deinit();
    _ = try layout.ensure(&t, view);
    var dummy: u8 = 0;
    const policy: hit.Policy = .{ .ptr = &dummy, .accepts = acceptAll, .expose_children = acceptAll };
    try testing.expectEqual(@as(?tree.Id, 0), hit.hitTest(&t, 110, 110, policy));
    try testing.expectEqual(@as(?tree.Id, 2), hit.hitTest(&t, 110, 110, null));
}

test "rotation brings descendant ink into a clip and inverse-picks a badge without relayout or reshape" {
    const model: uib.Model = .{
        .documents = &.{doc("Screen", .screen, 0)},
        .textures = textures,
        .nodes = &.{
            .{ .end = 5, .component = null, .local = .{ .name = "Viewport", .size = px(100, 100), .clip = true } },
            .{ .end = 3, .component = null, .local = .{ .name = "Group", .size = px(0, 0), .offset = .{ 108, 20 } } },
            .{ .end = 3, .component = null, .local = .{ .name = "Overflow", .size = px(26, 14), .sprite = .{ .tex = "art.png" } } },
            .{ .end = 5, .component = null, .local = .{
                .name = "Badge",
                .size = px(40, 20),
                .offset = .{ 40, 60 },
                .pivot = .{ 0.5, 0.5 },
                .rotation = 45,
                .nine = .{ .tex = "art.png", .border = 4 },
            } },
            .{ .end = 5, .component = null, .local = .{ .name = "Label", .size = px(20, 12), .text = .{ .str = .{ .literal = "Hi" }, .style = "test" } } },
        },
    };
    var counter = testing.FailingAllocator.init(a, .{});
    var probe: TextProbe = .{};
    var t = try tree.Tree.init(counter.allocator(), model, "Screen", probe.engine());
    defer t.deinit();
    var cache = emit.Cache.init(counter.allocator());
    defer cache.deinit();
    _ = try layout.ensure(&t, view);
    _ = try cache.get(&t);
    try testing.expect(t.nodes[1].paint_skipped);
    try testing.expectEqual(@as(?tree.Id, 3), hit.hitTest(&t, 42, 60, null));
    try testing.expectEqual(@as(?tree.Id, 0), hit.hitTest(&t, 60, 80, null));

    try t.set(1, .rotation, -90);
    try testing.expect(!try layout.ensure(&t, view));
    const frame = try cache.get(&t);
    try testing.expect(!t.nodes[1].paint_skipped);
    try testing.expectEqual(@as(?tree.Id, 2), hit.hitTest(&t, 96, 25, null));
    try expectQuadCorners(frame.list.commands[1].quad, .{ .{ 108, 20 }, .{ 108, 46 }, .{ 94, 20 }, .{ 94, 46 } });

    try t.set(3, .rotation, 30);
    _ = try layout.ensure(&t, view);
    try testing.expect((try cache.get(&t)).patched != null);
    const allocated = counter.allocated_bytes;
    const shaped = probe.created;
    const before = t.nodes[4].rect;
    for (0..64) |i| {
        try t.set(3, .rotation, @as(f32, @floatFromInt(i)) - 32);
        try testing.expect(!try layout.ensure(&t, view));
        try testing.expect((try cache.get(&t)).patched != null);
    }
    try testing.expectEqual(allocated, counter.allocated_bytes);
    try testing.expectEqual(shaped, probe.created);
    try testing.expectEqual(before, t.nodes[4].rect);
    try testing.expectError(error.InvalidValue, t.set(3, .rotation, std.math.inf(f32)));
}

test "rotation uses the mirrored placement pivot in RTL and keeps its angle sign" {
    const model: uib.Model = .{
        .documents = &.{doc("Screen", .screen, 0)},
        .textures = textures,
        .nodes = &.{
            .{ .end = 3, .component = null, .local = .{ .name = "Root", .clip = true } },
            .{ .end = 3, .component = null, .local = .{ .name = "Group", .size = px(0, 0) } },
            .{ .end = 3, .component = null, .local = .{
                .name = "Badge",
                .size = px(40, 20),
                .offset = .{ 10, 10 },
                .pivot = .{ 0, 0 },
                .rotation = 90,
                .sprite = .{ .tex = "art.png" },
            } },
        },
    };
    var t = try tree.Tree.init(a, model, "Screen", null);
    defer t.deinit();
    var cache = emit.Cache.init(a);
    defer cache.deinit();
    for ([_]bool{ false, true }) |rtl| {
        var v = view;
        v.rtl = rtl;
        _ = try layout.ensure(&t, v);
        const q = (try cache.get(&t)).list.commands[1].quad;
        const expected: [4][2]f32 = if (rtl)
            .{ .{ 190, 50 }, .{ 190, 10 }, .{ 210, 50 }, .{ 210, 10 } }
        else
            .{ .{ 10, 10 }, .{ 10, -30 }, .{ 30, 10 }, .{ 30, -30 } };
        try expectQuadCorners(q, expected);
        try testing.expectEqual(@as(?tree.Id, 2), if (rtl) hit.hitTest(&t, 195, 15, null) else hit.hitTest(&t, 15, 5, null));
        try testing.expectEqual(@as(?tree.Id, 0), hit.hitTest(&t, if (rtl) 155 else 35, 5, null));
    }
}

test "runtime rotation adds to authored state and patches without allocating" {
    var screen = doc("Screen", .screen, 0);
    screen.states = &.{.{ .name = "tilt", .states = &.{
        .{ .name = "active", .set = &.{.{ .node = "Badge", .prop = .rotation, .value = .{ .number = 35 } }} },
    } }};
    const model: uib.Model = .{
        .documents = &.{screen},
        .textures = textures,
        .nodes = &.{
            .{ .end = 2, .component = null, .local = .{ .name = "Root" } },
            .{ .end = 2, .component = null, .local = .{
                .name = "Badge",
                .size = px(40, 20),
                .offset = .{ 60, 60 },
                .pivot = .{ 0, 0 },
                .rotation = 15,
                .sprite = .{ .tex = "art.png" },
            } },
        },
    };
    var counter = testing.FailingAllocator.init(a, .{});
    var t = try tree.Tree.init(counter.allocator(), model, "Screen", null);
    defer t.deinit();
    var cache = emit.Cache.init(counter.allocator());
    defer cache.deinit();
    _ = try layout.ensure(&t, view);
    _ = try cache.get(&t);

    try testing.expectError(error.InvalidValue, t.setPaintTransform(1, .{ .rotation = std.math.inf(f32) }));
    try t.setPaintTransform(1, .{ .rotation = 10 });
    try testing.expect(!try layout.ensure(&t, view));
    const tilted = try cache.get(&t);
    try testing.expect(tilted.patched != null);
    try expectQuadCorners(tilted.list.commands[0].quad, .{
        .{ 60, 60 }, .{ 96.25231, 43.09527 }, .{ 68.45237, 78.12616 }, .{ 104.70468, 61.22143 },
    });

    try t.setState(0, "tilt", "active");
    try testing.expect(!try layout.ensure(&t, view));
    const active = try cache.get(&t);
    try testing.expect(active.patched != null);
    try expectQuadCorners(active.list.commands[0].quad, .{
        .{ 60, 60 }, .{ 88.28427, 31.71573 }, .{ 74.14214, 74.14214 }, .{ 102.42641, 45.85786 },
    });

    const allocated = counter.allocated_bytes;
    for (0..64) |i| {
        try t.setPaintTransform(1, .{ .rotation = @as(f32, @floatFromInt(i)) - 32 });
        try testing.expect(!try layout.ensure(&t, view));
        try testing.expect((try cache.get(&t)).patched != null);
    }
    try testing.expectEqual(allocated, counter.allocated_bytes);
}

fn expectQuadCorners(q: @import("draw.zig").Quad, expected: [4][2]f32) !void {
    for (expected, 0..) |want, i| {
        const x = q.dst.x + if (i % 2 == 0) 0 else q.dst.w;
        const y = q.dst.y + if (i < 2) 0 else q.dst.h;
        const got = q.affine.?.point(x, y);
        for (want, got) |axis, value| try testing.expectApproxEqAbs(axis, value, 0.0001);
    }
}

test "a rotated clipping node uses the outward-rounded device AABB for descendants" {
    const model: uib.Model = .{
        .documents = &.{doc("Screen", .screen, 0)},
        .textures = textures,
        .nodes = &.{
            .{ .end = 3, .component = null, .local = .{ .name = "Root" } },
            .{ .end = 3, .component = null, .local = .{ .name = "Clip", .size = px(20, 20), .offset = .{ 40, 40 }, .rotation = 45, .clip = true } },
            .{ .end = 3, .component = null, .local = .{ .name = "Child", .size = px(20, 20), .offset = .{ 0, -12 }, .sprite = .{ .tex = "art.png" } } },
        },
    };
    var t = try tree.Tree.init(a, model, "Screen", null);
    defer t.deinit();
    var cache = emit.Cache.init(a);
    defer cache.deinit();
    _ = try layout.ensure(&t, view);
    const frame = try cache.get(&t);
    try testing.expectEqual(@as(text.Rect, .{ .x = 40, .y = 25, .w = 29, .h = 30 }), frame.list.commands[0].scissor_push);
    try testing.expectEqual(@as(?tree.Id, 2), hit.hitTest(&t, 42, 28, null));
    try testing.expectEqual(@as(?tree.Id, 0), hit.hitTest(&t, 38, 28, null));
    const Hooks = struct {
        fn all(_: *anyopaque, _: tree.Id) bool {
            return true;
        }
    };
    const policy: hit.Policy = .{ .ptr = &t, .accepts = Hooks.all, .expose_children = Hooks.all };
    try testing.expectEqual(@as(?tree.Id, 0), hit.hitTest(&t, 42, 28, policy));
    try testing.expectEqual(@as(?tree.Id, 2), hit.hitTest(&t, 48, 37, policy));
}

test "nested rotations compose with each node's scale pivot and translation" {
    const model: uib.Model = .{
        .documents = &.{doc("Screen", .screen, 0)},
        .textures = textures,
        .nodes = &.{
            .{ .end = 3, .component = null, .local = .{ .name = "Root" } },
            .{ .end = 3, .component = null, .local = .{ .name = "Parent", .size = px(48, 36), .offset = .{ 60, 50 }, .rotation = 90 } },
            .{ .end = 3, .component = null, .local = .{
                .name = "Badge",
                .size = px(12, 8),
                .offset = .{ 10, 6 },
                .rotation = -45,
                .sprite = .{ .tex = "art.png" },
            } },
        },
    };
    var t = try tree.Tree.init(a, model, "Screen", null);
    defer t.deinit();
    var cache = emit.Cache.init(a);
    defer cache.deinit();
    try t.setPaintTransform(1, .{ .sx = 2, .sy = 3, .dx = 5, .dy = -2, .pivot = .{ 0, 0 } });
    try t.setPaintTransform(2, .{ .sx = 0.5, .sy = 1.5, .dx = 2, .dy = -1, .pivot = .{ 0, 0 } });
    _ = try layout.ensure(&t, view);
    const quad = (try cache.get(&t)).list.commands[0].quad;
    const diagonal = @sqrt(@as(f32, 0.5));
    for ([_]f32{ 0, 8 }) |y| for ([_]f32{ 0, 12 }) |x| {
        const pos = quad.affine.?.point(quad.dst.x + x, quad.dst.y + y);
        try testing.expectApproxEqAbs(80 + 3 * diagonal * (0.5 * x + 1.5 * y), pos[0], 0.0001);
        try testing.expectApproxEqAbs(24 - 2 * diagonal * (0.5 * x - 1.5 * y), pos[1], 0.0001);
    };
    try testing.expectEqual(@as(?tree.Id, 2), hit.hitTest(&t, 80 + 27 * diagonal, 24 + 6 * diagonal, null));
}

test "pivot writes and layout size changes update a rotated ancestor's cached child affine" {
    const model: uib.Model = .{
        .documents = &.{doc("Screen", .screen, 0)},
        .textures = textures,
        .nodes = &.{
            .{ .end = 2, .component = null, .local = .{ .name = "Root", .size = px(100, 100), .rotation = 90 } },
            .{ .end = 2, .component = null, .local = .{ .name = "Badge", .size = px(20, 10), .offset = .{ 10, 10 }, .sprite = .{ .tex = "art.png" } } },
        },
    };
    var pair = try twin.Twin.init(a, model, "Screen", null, view.pixels);
    defer pair.deinit();
    try pair.check();
    try testing.expectEqual([2]f32{ 10, -10 }, pair.cache.commands.items[0].quad.affine.?.point(0, 0));
    try pair.incremental.set(0, .pivot, .{ 0.5, 0.5 });
    try pair.reference.set(0, .pivot, .{ 0.5, 0.5 });
    try pair.check();
    try testing.expectEqual([2]f32{ 10, 90 }, pair.cache.commands.items[0].quad.affine.?.point(0, 0));
    try pair.incremental.set(0, .w, .{ .px = 120 });
    try pair.reference.set(0, .w, .{ .px = 120 });
    try pair.check();
    try testing.expectEqual([2]f32{ 20, 100 }, pair.cache.commands.items[0].quad.affine.?.point(0, 0));
}

test "rotated commands retain small dimensions after scrolling from a distant canvas origin" {
    const model: uib.Model = .{
        .documents = &.{doc("Screen", .screen, 0)},
        .textures = textures,
        .nodes = &.{
            .{ .end = 2, .component = null, .local = .{ .name = "Root", .clip = true } },
            .{ .end = 2, .component = null, .local = .{
                .name = "Badge",
                .size = px(2, 4),
                .offset = .{ 100_000_000, 10 },
                .rotation = 90,
                .sprite = .{ .tex = "art.png" },
            } },
        },
    };
    var t = try tree.Tree.init(a, model, "Screen", null);
    defer t.deinit();
    var cache = emit.Cache.init(a);
    defer cache.deinit();
    try t.setPositionOffset(1, .{ -100_000_000, 0 });
    _ = try layout.ensure(&t, view);
    const quad = (try cache.get(&t)).list.commands[1].quad;
    try testing.expectEqual([2]f32{ 0, 10 }, quad.affine.?.point(0, 0));
    try testing.expectEqual([2]f32{ 4, 8 }, quad.affine.?.point(quad.dst.w, quad.dst.h));
    try testing.expectEqual(@as(?tree.Id, 1), hit.hitTest(&t, 2, 9, null));
}

test "screen backdrop bleeds across safe insets with canvas clipping" {
    var screen_doc = doc("Screen", .screen, 0);
    screen_doc.canvas = .{ 270, 480 };
    screen_doc.scaler = .{ .scale_with_screen_size = .{ .screen_match_mode = .expand } };
    const model: uib.Model = .{
        .documents = &.{screen_doc},
        .textures = textures,
        .nodes = &.{
            .{ .end = 4, .component = null, .local = .{ .name = "Root", .clip = true, .layout = .{ .column = .{} } } },
            .{ .end = 3, .component = null, .local = .{
                .name = "Backdrop",
                .ignore_safe_area = true,
                .sprite = .{ .tex = "art.png" },
            } },
            .{ .end = 3, .component = null, .local = .{
                .name = "Corner",
                .anchor = .bottom_end,
                .pivot = .{ 1, 1 },
                .size = px(5, 8),
                .ignore_safe_area = true,
            } },
            .{ .end = 4, .component = null, .local = .{
                .name = "Content",
                .sprite = .{ .tex = "art.png" },
            } },
        },
    };
    var t = try tree.Tree.init(a, model, "Screen", null);
    defer t.deinit();
    var cache = emit.Cache.init(a);
    defer cache.deinit();

    var target = layout.defaultView(&t, .{ 720, 1600 });
    target.safe = .{ 0, 190, 0, 96 };
    _ = try layout.ensure(&t, target);
    const commands = (try cache.get(&t)).list.commands;
    const backdrop = t.find("Backdrop").?;
    const normal = t.find("Content").?;
    const canvas: @import("draw.zig").Rect = .{ .x = 0, .y = 0, .w = 720, .h = 1600 };
    const safe: @import("draw.zig").Rect = .{ .x = 0, .y = 190, .w = 720, .h = 1314 };
    try rect(&t, "Backdrop", 0, 0, 270, 600);
    try rect(&t, "Backdrop/Corner", 265, 592, 5, 8);
    try rect(&t, "Content", 0, 190 / t.scale, 270, 1314 / t.scale);
    try testing.expectEqual(canvas, commands[0].scissor_push);
    try testing.expectEqual(canvas, commands[1].quad.dst);
    try testing.expectEqual(.scissor_pop, std.meta.activeTag(commands[2]));
    try testing.expectEqual(safe, commands[3].scissor_push);
    try testing.expectEqual(safe, commands[4].quad.dst);
    try testing.expectEqual(backdrop, hit.hitTest(&t, 360, 0, null));
    try testing.expectEqual(backdrop, hit.hitTest(&t, 360, 1599, null));
    try testing.expectEqual(normal, hit.hitTest(&t, 360, 190, null));
    try testing.expectEqual(null, hit.hitTest(&t, 360, 1600, null));

    try t.setPaintTransform(0, .{ .dy = 3 });
    _ = try layout.ensure(&t, target);
    _ = try cache.getPaint(&t, true);
    try t.setPaintTransform(0, .{ .dy = 6 });
    _ = try layout.ensure(&t, target);
    const table = try cache.getPaint(&t, true);
    try testing.expect(!table.changed);
    try testing.expectEqual(canvas, table.list.commands[0].scissor_push);
    const painted_clip = table.list.commands[3].paint_scissor_push;
    try testing.expectEqual(safe.y + 16, painted_clip.bounds.y + table.list.paint_table[painted_clip.slot].y[2]);
    try t.setPaintTransform(0, .{});
    _ = try layout.ensure(&t, target);
    _ = try cache.get(&t);

    try t.set(backdrop, .alpha, 128);
    _ = try layout.ensure(&t, target);
    const patched = try cache.get(&t);
    try testing.expect(patched.patched != null);
    try testing.expectEqual(@as(u8, 128), patched.list.commands[1].quad.tint.a);

    try t.set(backdrop, .y, -700);
    _ = try layout.ensure(&t, target);
    _ = try cache.get(&t);
    const culled = emit.commandNode(&t, t.slot(backdrop).?);
    try testing.expectEqual(culled.cmd_begin, culled.cmd_end);
    try testing.expectEqual(null, hit.hitTest(&t, 360, 0, null));
    try testing.expectEqual(normal, hit.hitTest(&t, 360, 190, null));

    try t.set(backdrop, .y, 0);
    target.scaler = .letterbox;
    _ = try layout.ensure(&t, target);
    const boxed = (try cache.get(&t)).list.commands;
    const letterbox: @import("draw.zig").Rect = .{ .x = 0, .y = 160, .w = 720, .h = 1280 };
    try testing.expectEqual(letterbox, boxed[0].scissor_push);
    try testing.expectEqual(letterbox, boxed[1].quad.dst);
    try testing.expectEqual(null, hit.hitTest(&t, 360, 159, null));
    try testing.expectEqual(backdrop, hit.hitTest(&t, 360, 160, null));

    try t.set(backdrop, .ignore_safe_area, false);
    _ = try layout.ensure(&t, target);
    const inset = (try cache.get(&t)).list.commands;
    try testing.expectEqual(@as(usize, 4), inset.len);
    try testing.expectEqual(@as(f32, 190), inset[0].scissor_push.y);
    try testing.expectEqual(null, hit.hitTest(&t, 360, 160, null));
}

test "physical sprite DPI sizes source regions, preserves aspect and scales borders" {
    const model: uib.Model = .{
        .documents = &.{doc("Screen", .screen, 0)},
        .textures = textures,
        .nodes = &.{
            .{ .end = 3, .component = null, .local = .{ .name = "Root" } },
            .{ .end = 2, .component = null, .local = .{
                .name = "Texture",
                .size = .{ .w = .{ .texture = 100 }, .h = .{ .texture = 100 } },
                .nine = .{ .tex = "art.png", .border = 2 },
            } },
            .{ .end = 3, .component = null, .local = .{
                .name = "Region",
                .size = .{ .w = .{ .texture = 100 }, .h = .{ .texture_aspect = 1 } },
                .nine = .{ .tex = "art.png", .region = .{ 0, 0, 16, 8 }, .border = 2 },
            } },
        },
    };
    const bytes = try uib.write(a, model);
    defer a.free(bytes);
    const ui_host = @import("host.zig");
    var project = try ui_host.Project.load(a, bytes);
    defer project.deinit();
    var screen = try project.create(a, "Screen", .{ .pixels = .{ 200, 200 } });
    defer screen.deinit();

    screen.setScaler(.{ .constant_physical_size = .{ .default_sprite_dpi = 144, .fallback_screen_dpi = 144 } });
    for ([_]?f32{ null, 0.5, 10_001, std.math.nan(f32), std.math.inf(f32) }) |dpi| {
        screen.setScreenDpi(dpi);
        const frame = try screen.frame();
        try testing.expectEqual(@as(f32, 2), frame.canvas_scale);
        try rect(&screen.runtime, "Texture", 0, 0, 15, 10);
        try rect(&screen.runtime, "Region", 0, 0, 8, 4);
        try testing.expectEqual(@as(f32, 2), frame.list.commands[1].nine_slice.dst_border);
    }
    for ([_]f32{ 1, 10_000 }) |dpi| {
        screen.setScreenDpi(dpi);
        try testing.expectEqual(dpi / 72, (try screen.frame()).canvas_scale);
    }

    screen.setScreenDpi(null);
    screen.setScaler(null);
    try testing.expectEqual(@as(f32, 1), (try screen.frame()).canvas_scale);
    try rect(&screen.runtime, "Texture", 0, 0, 30, 20);
    try rect(&screen.runtime, "Region", 0, 0, 16, 8);

    const tiny_dpi: f32 = 1e-39;
    const tiny_percent: f32 = 1e-36;
    const texture = screen.runtime.find("Texture").?;
    try screen.runtime.set(texture, .w, .{ .texture = tiny_percent });
    try screen.runtime.set(texture, .h, .{ .texture = tiny_percent });
    screen.setScaler(.{ .constant_physical_size = .{ .default_sprite_dpi = tiny_dpi } });
    _ = try layout.ensure(&screen.runtime, screen.view);
    const expected: f32 = @floatCast(30 * @as(f64, tiny_percent) / 100 * 72 / tiny_dpi);
    try testing.expectApproxEqRel(expected, screen.runtime.nodes[screen.runtime.slot(texture).?].rect.w, 1e-6);
}

test "paint table reuses the bytes of nested geometry and moves scissors with their slot" {
    const draw = @import("draw.zig");
    const model: uib.Model = .{
        .textures = textures,
        .documents = &.{doc("Screen", .screen, 0)},
        .nodes = &.{
            .{ .end = 6, .component = null, .local = .{ .name = "Root" } },
            .{ .end = 4, .component = null, .local = .{ .name = "Panel", .dynamic = .{ .transform = true } } },
            .{ .end = 3, .component = null, .local = .{ .name = "Icon", .sprite = .{ .tex = "art.png" }, .size = px(10, 10) } },
            .{ .end = 4, .component = null, .local = .{ .name = "Tint", .sprite = .{ .tex = "art.png" }, .size = px(5, 5) } },
            .{ .end = 6, .component = null, .local = .{ .name = "ClippingPanel", .clip = true, .size = px(30, 30) } },
            .{ .end = 6, .component = null, .local = .{ .name = "Clipped", .sprite = .{ .tex = "art.png" }, .size = px(10, 10) } },
        },
    };
    var allocator = testing.FailingAllocator.init(a, .{});
    var t = try tree.Tree.init(allocator.allocator(), model, "Screen", null);
    defer t.deinit();
    var cache = emit.Cache.init(allocator.allocator());
    defer cache.deinit();
    try t.setDynamicPaint(3, .{ .color = true });
    try t.setDynamicPaint(4, .{ .transform = true });
    _ = try layout.ensure(&t, view);
    const first = (try cache.getPaint(&t, true)).list;
    try testing.expectEqual(@as(usize, 4), first.paint_table.len);
    try testing.expectEqual(@as(u16, 1), first.commands[0].quad.paint_slot);
    try testing.expectEqual(@as(u16, 2), first.commands[1].quad.paint_slot);
    try testing.expectEqual(@as(u16, 3), first.commands[3].quad.paint_slot);
    const bytes = try a.dupe(u8, std.mem.sliceAsBytes(first.commands));
    defer a.free(bytes);
    const allocated = allocator.allocated_bytes;
    for (2..66) |i| {
        const x: f32 = @floatFromInt(i);
        try t.setPaintTransform(1, .{ .dx = x + 0.25, .tint = .{ .r = 255, .g = 255, .b = 255, .a = 128 } });
        try t.setPaintTransform(3, .{ .dx = 4, .tint = .{ .r = 96, .g = 255, .b = 255, .a = 128 } });
        try testing.expect(!try layout.ensure(&t, view));
        const next = try cache.getPaint(&t, true);
        try testing.expect(!next.changed);
        try testing.expectEqualSlices(u8, bytes, std.mem.sliceAsBytes(next.list.commands));
        try testing.expectEqual(x, next.list.paint_table[1].x[2]);
        try testing.expectEqual(x + 4, next.list.paint_table[2].x[2]);
        try testing.expectApproxEqAbs(@as(f32, 64.0 / 255.0), next.list.paint_table[2].color[3], 0.00001);
    }
    try testing.expectEqual(allocated, allocator.allocated_bytes);
    try t.setPaintTransform(4, .{ .dx = 7 });
    _ = try layout.ensure(&t, view);
    const moved = try cache.getPaint(&t, true);
    try testing.expect(!moved.changed);
    const clip = moved.list.commands[2].paint_scissor_push;
    try testing.expectEqual(@as(f32, 7), clip.bounds.x + moved.list.paint_table[clip.slot].x[2]);
    const cpu = (try cache.get(&t)).list;
    try testing.expectEqual(@as(usize, 0), cpu.paint_table.len);
    try testing.expectEqual(draw.Color{ .r = 96, .g = 255, .b = 255, .a = 64 }, cpu.commands[1].quad.tint);
}

test "paint table scroll emits a guard band and rebuilds when it runs out" {
    const model: uib.Model = .{
        .textures = textures,
        .documents = &.{doc("Screen", .screen, 0)},
        .nodes = &.{
            .{ .end = 5, .component = null, .local = .{ .name = "Root", .size = px(100, 20), .clip = true } },
            .{ .end = 5, .component = null, .local = .{ .name = "Content", .size = px(100, 100) } },
            .{ .end = 3, .component = null, .local = .{ .name = "First", .sprite = .{ .tex = "art.png" }, .size = px(8, 8) } },
            .{ .end = 4, .component = null, .local = .{ .name = "Next", .sprite = .{ .tex = "art.png" }, .size = px(8, 8), .offset = .{ 0, 24 } } },
            .{ .end = 5, .component = null, .local = .{ .name = "Far", .sprite = .{ .tex = "art.png" }, .size = px(8, 8), .offset = .{ 0, 64 } } },
        },
    };
    var t = try tree.Tree.init(a, model, "Screen", null);
    defer t.deinit();
    var cache = emit.Cache.init(a);
    defer cache.deinit();
    try t.setPositionOffset(1, .{ 0, -1 });
    _ = try layout.ensure(&t, view);
    const first = try cache.getPaint(&t, true);
    try testing.expectEqual(@as(usize, 4), first.list.commands.len);
    try testing.expectEqual(@as(f32, 23), first.list.commands[2].quad.dst.y);
    try t.setPositionOffset(1, .{ 0, -7 });
    _ = try layout.ensure(&t, view);
    const inside = try cache.getPaint(&t, true);
    try testing.expect(!inside.changed);
    try testing.expectEqual(@as(f32, -6), inside.list.paint_table[1].y[2]);
    try testing.expectEqual(@as(?tree.Id, 3), hit.hitTest(&t, 3, 18, null));
    try t.setPositionOffset(1, .{ 0, -55 });
    _ = try layout.ensure(&t, view);
    const outside = try cache.getPaint(&t, true);
    try testing.expect(outside.changed);
    try testing.expectEqual(@as(u64, 1), cache.margin_rebuilds);
    try testing.expectEqual(@as(f32, 9), outside.list.commands[t.nodes[4].cmd_begin].quad.dst.y);
    try t.setPositionOffset(1, .{ 0, -1 });
    _ = try layout.ensure(&t, view);
    const back = try cache.getPaint(&t, true);
    try testing.expect(!back.changed);
    try testing.expectEqual(@as(u64, 1), cache.margin_rebuilds);
}

test "a dynamic hint on an authored instance survives bake and instantiation" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var diag: zon.Diagnostics = .{ .arena = arena.allocator() };
    const part = try zon.parse(a, "Part.ui.zon",
        \\.{ .kind = .component, .name = "Part", .root = .{ .name = "Part" } }
    , &diag);
    const screen = try zon.parse(a, "Screen.ui.zon",
        \\.{ .kind = .screen, .name = "Screen", .root = .{
        \\    .name = "Root",
        \\    .children = .{ .{ .name = "Instance", .instance = "Part", .dynamic = .{ .color = true } } },
        \\} }
    , &diag);
    const model = try bake.build(a, &diag, testing.io, std.Io.Dir.cwd(), &.{
        .{ .path = "Part.ui.zon", .document = part },
        .{ .path = "Screen.ui.zon", .document = screen },
    }, .{});
    const bytes = try uib.write(a, model);
    defer a.free(bytes);
    var t = try tree.Tree.init(a, try uib.read(a, arena.allocator(), bytes), "Screen", null);
    defer t.deinit();
    const index = t.find("Instance").?;
    try testing.expect(t.nodes[index].p.dynamic.color);
}

test "scaling a snapped dynamic quad recovers collapsed edges" {
    const model: uib.Model = .{
        .textures = textures,
        .documents = &.{doc("Screen", .screen, 0)},
        .nodes = &.{
            .{ .end = 2, .component = null, .local = .{ .name = "Root" } },
            .{ .end = 2, .component = null, .local = .{
                .name = "Line",
                .dynamic = .{ .transform = true },
                .sprite = .{ .tex = "art.png" },
                .size = px(0.4, 10),
            } },
        },
    };
    var t = try tree.Tree.init(a, model, "Screen", null);
    defer t.deinit();
    var cache = emit.Cache.init(a);
    defer cache.deinit();
    _ = try layout.ensure(&t, view);
    const first = try cache.getPaint(&t, true);
    try testing.expectEqual(@as(f32, 0), first.list.commands[0].quad.dst.w);
    try t.setPaintTransform(1, .{ .sx = 10, .pivot = .{ 0, 0.5 } });
    _ = try layout.ensure(&t, view);
    const scaled = try cache.getPaint(&t, true);
    try testing.expect(scaled.changed);
    try testing.expectEqual(@as(f32, 4), scaled.list.commands[0].quad.dst.w);
}

test "mixed paint frames patch siblings, fade clips, and ignore hidden tweens" {
    const model: uib.Model = .{
        .textures = textures,
        .documents = &.{doc("Screen", .screen, 0)},
        .nodes = &.{
            .{ .end = 10, .component = null, .local = .{ .name = "Root" } },
            .{ .end = 6, .component = null, .local = .{ .name = "Dialog" } },
            .{ .end = 6, .component = null, .local = .{ .name = "Viewport", .clip = true, .size = px(100, 20) } },
            .{ .end = 6, .component = null, .local = .{ .name = "Content", .size = px(100, 200) } },
            .{ .end = 6, .component = null, .local = .{ .name = "Bar", .clip = true, .offset = .{ 5, 15 }, .size = px(10, 10) } },
            .{ .end = 6, .component = null, .local = .{ .name = "Fill", .sprite = .{ .tex = "art.png" }, .size = px(30, 10) } },
            .{ .end = 7, .component = null, .local = .{ .name = "Timer", .sprite = .{ .tex = "art.png" }, .size = px(10, 10) } },
            .{ .end = 8, .component = null, .local = .{ .name = "Button", .sprite = .{ .tex = "art.png" }, .size = px(10, 10) } },
            .{ .end = 10, .component = null, .local = .{ .name = "Hidden", .visible = false } },
            .{ .end = 10, .component = null, .local = .{ .name = "HiddenChild", .sprite = .{ .tex = "art.png" }, .size = px(10, 10) } },
        },
    };
    const Case = enum { scroll_timer, parked_timer, fade, scrolled_fade, hidden, pulse, clipped_rows };
    for (std.enums.values(Case)) |case| {
        var t = try tree.Tree.init(a, model, "Screen", null);
        defer t.deinit();
        var cache = emit.Cache.init(a);
        defer cache.deinit();
        const scrolled = case != .fade and case != .hidden;
        if (scrolled) try t.setPositionOffset(3, .{ 0, -1 });
        if (case == .fade or case == .scrolled_fade) try t.setPaintTransform(1, .{ .tint = .{ .r = 255, .g = 255, .b = 255, .a = 64 } });
        _ = try layout.ensure(&t, view);
        _ = try cache.getPaint(&t, true);
        for (2..8) |i| {
            const offset: f32 = @floatFromInt(i);
            switch (case) {
                .scroll_timer, .clipped_rows => {
                    try t.setPositionOffset(3, .{ 0, -offset });
                    if (case == .scroll_timer) try t.set(6, .tint, if (i % 2 == 0) "#E2BC81" else "#81BCE2");
                },
                .parked_timer => try t.set(6, .tint, if (i % 2 == 0) "#E2BC81" else "#81BCE2"),
                .fade, .scrolled_fade => try t.setPaintTransform(1, .{ .tint = .{ .r = 255, .g = 255, .b = 255, .a = @intCast(64 + i) } }),
                .hidden => try t.setPaintTransform(9, .{ .dx = offset }),
                .pulse => try t.setPaintTransform(7, .{ .sx = 1 + offset / 10, .sy = 1 + offset / 10 }),
            }
            _ = try layout.ensure(&t, view);
            const frame = try cache.getPaint(&t, true);
            const patched = case == .scroll_timer or case == .parked_timer or case == .pulse;
            try testing.expectEqual(patched, frame.changed);
            if (patched) {
                const node = &t.nodes[if (case == .pulse) 7 else 6];
                try testing.expectEqual(emit.Cache.Span{ .begin = node.cmd_begin, .end = node.cmd_end }, frame.patched.?);
            }
            if (case == .clipped_rows) {
                const clip = frame.list.commands[t.nodes[4].cmd_begin].paint_scissor_push;
                try testing.expectEqual(@as(f32, 15) - offset, clip.bounds.y + frame.list.paint_table[clip.slot].y[2]);
            }
        }
        try testing.expectEqual(@as(u64, 1), cache.rebuilds);
        try testing.expectEqual(@as(u64, if (case == .scroll_timer or case == .parked_timer or case == .pulse) 6 else 0), cache.patches);
        if (case == .pulse) {
            try t.setPaintTransform(7, .{});
            try t.setPositionOffset(3, .{ 0, 0 });
            cache.invalidate();
            _ = try layout.ensure(&t, view);
            try testing.expectEqual(@as(usize, 0), (try cache.getPaint(&t, true)).list.paint_table.len);
        }
    }
}

test "a content edit can bring a skipped descendant into the scroll margin" {
    const model: uib.Model = .{
        .documents = &.{doc("Screen", .screen, 0)},
        .textures = textures,
        .nodes = &.{
            .{ .end = 5, .component = null, .local = .{ .name = "Root" } },
            .{ .end = 5, .component = null, .local = .{ .name = "Viewport", .clip = true, .size = px(100, 100) } },
            .{ .end = 5, .component = null, .local = .{ .name = "Scroll", .size = px(100, 300) } },
            .{ .end = 5, .component = null, .local = .{ .name = "Group", .offset = .{ 0, 220 }, .size = px(10, 10) } },
            .{ .end = 5, .component = null, .local = .{ .name = "Icon", .sprite = .{ .tex = "art.png" }, .size = px(10, 10) } },
        },
    };
    var t = try tree.Tree.init(a, model, "Screen", null);
    defer t.deinit();
    var cache = emit.Cache.init(a);
    defer cache.deinit();
    try t.setPositionOffset(2, .{ 0, -1 });
    _ = try layout.ensure(&t, view);
    try testing.expectEqual(@as(usize, 2), (try cache.getPaint(&t, true)).list.commands.len);

    try t.setPositionOffset(4, .{ 0, -40 });
    _ = try layout.ensure(&t, view);
    const retained = try cache.getPaint(&t, true);
    try testing.expect(retained.changed and retained.patched == null);
    try testing.expectEqual(@as(usize, 3), retained.list.commands.len);

    try t.setPositionOffset(2, .{ 0, -90 });
    _ = try layout.ensure(&t, view);
    const moved = try cache.getPaint(&t, true);
    try testing.expect(!moved.changed);
    const icon = moved.list.commands[1].quad;
    try testing.expectEqual(@as(f32, 90), icon.dst.y + moved.list.paint_table[icon.paint_slot].y[2]);
}

test "runtime sprite regions drive intrinsic size and reject unregister while bound" {
    const model: uib.Model = .{
        .documents = &.{doc("Screen", .screen, 0)},
        .textures = textures,
        .nodes = &.{
            .{ .end = 2, .component = null, .local = .{ .name = "Root" } },
            .{ .end = 2, .component = null, .local = .{
                .name = "Icon",
                .size = .{ .w = .{ .texture = 100 }, .h = .{ .texture = 100 } },
                .sprite = .{ .tex = "art.png" },
            } },
        },
    };
    var t = try tree.Tree.init(a, model, "Screen", null);
    defer t.deinit();
    const icon = t.find("Icon").?;
    var cache = emit.Cache.init(a);
    defer cache.deinit();

    var name = "runtime".*;
    const id = try t.registerTexture(&name, 64, 64, .{ 11, 13, 8, 6 });
    name[0] = 'X';
    try t.set(icon, .tex, "runtime");
    try testing.expectError(error.TextureInUse, t.unregisterTexture(id));
    try testing.expectError(error.InvalidValue, t.set(icon, .region, .{ 0, 0, 9, 6 }));
    _ = try layout.ensure(&t, view);
    try rect(&t, "Icon", 0, 0, 8, 6);
    try testing.expectEqual(id, (try cache.get(&t)).list.commands[0].quad.texture);

    try t.replaceTexture(id, 64, 64, .{ 3, 2, 8, 6 });
    try testing.expect(!try layout.ensure(&t, view));
    const moved = try cache.get(&t);
    try testing.expect(moved.changed);
    try testing.expectEqual(id, moved.list.commands[0].quad.texture);
    try testing.expectEqual(text.Rect{ .x = 3, .y = 2, .w = 8, .h = 6 }, moved.list.commands[0].quad.src);

    try t.replaceTextureNamed("runtime", 64, 64, .{ 11, 13, 10, 8 });
    try testing.expect(try layout.ensure(&t, view));
    try rect(&t, "Icon", 0, 0, 10, 8);

    try t.set(icon, .region, .{ 2, 3, 4, 3 });
    _ = try layout.ensure(&t, view);
    try rect(&t, "Icon", 0, 0, 4, 3);
    try testing.expectEqual(text.Rect{ .x = 13, .y = 16, .w = 4, .h = 3 }, (try cache.get(&t)).list.commands[0].quad.src);

    try testing.expectError(error.InvalidTexture, t.replaceTexture(id, 3, 3, null));
    try testing.expectEqual(text.Rect{ .x = 13, .y = 16, .w = 4, .h = 3 }, (try cache.get(&t)).list.commands[0].quad.src);
    try t.replaceTexture(id, 64, 64, .{ 11, 13, 8, 6 });
    try testing.expect(!try layout.ensure(&t, view));

    try t.setTexture(icon, 0);
    try t.unregisterTexture(id);
    try testing.expectError(error.InvalidValue, t.setTexture(icon, id));
    try testing.expectError(error.InvalidValue, t.set(icon, .tex, "runtime"));
    const next_id = try t.registerTexture("other", 12, 10, .{ 3, 4, 8, 6 });
    try testing.expectEqual(id, next_id);
    try testing.expectEqual(@as(usize, id) + 1, t.textureTableLen());
    try t.setTexture(icon, next_id);
    _ = try layout.ensure(&t, view);
    const next_quad = (try cache.get(&t)).list.commands[0].quad;
    try testing.expectEqual(id, next_quad.texture);
    try testing.expectEqual(text.Rect{ .x = 5, .y = 7, .w = 4, .h = 3 }, next_quad.src);
}

test "mirrored clipping and picking follow scroll and both scale signs" {
    const model: uib.Model = .{
        .documents = &.{doc("Screen", .screen, 0)},
        .textures = textures,
        .nodes = &.{
            .{ .end = 4, .component = null, .local = .{ .name = "Viewport", .size = px(40, 30), .clip = true } },
            .{ .end = 4, .component = null, .local = .{ .name = "Content", .size = px(40, 60) } },
            .{ .end = 4, .component = null, .local = .{ .name = "Clip", .offset = .{ 12, 24 }, .size = px(10, 10), .clip = true } },
            .{ .end = 4, .component = null, .local = .{ .name = "Sprite", .offset = .{ -2, -1 }, .size = px(5, 5), .sprite = .{ .tex = "art.png" } } },
        },
    };
    var t = try tree.Tree.init(a, model, "Screen", null);
    defer t.deinit();
    var cpu = emit.Cache.init(a);
    defer cpu.deinit();
    var table = emit.Cache.init(a);
    defer table.deinit();
    _ = try layout.ensure(&t, view);
    try testing.expectError(error.InvalidValue, t.setPaintTransform(2, .{ .sx = 0 }));
    try testing.expectError(error.InvalidValue, t.setPaintTransform(2, .{ .sy = -std.math.inf(f32) }));

    try t.setPaintTransform(2, .{ .sx = -1, .sy = -1 });
    try t.setPositionOffset(1, .{ 0, -8 });
    _ = try layout.ensure(&t, view);
    const cpu_frame = try cpu.get(&t);
    const scissor = cpu_frame.list.commands[1].scissor_push;
    try testing.expectEqual(@as(text.Rect, .{ .x = 12, .y = 16, .w = 10, .h = 10 }), scissor);
    const sprite = cpu_frame.list.commands[2].quad;
    try testing.expectEqual(@as([2]f32, .{ 24, 27 }), sprite.affine.?.point(sprite.dst.x, sprite.dst.y));
    try testing.expectEqual(@as(?tree.Id, 3), hit.hitTest(&t, 20, 24, null));
    try testing.expectEqual(@as(?tree.Id, 2), hit.hitTest(&t, 13, 17, null));
    try testing.expect(hit.hitTest(&t, 23, 24, null) != 3);

    const table_frame = try table.getPaint(&t, true);
    try testing.expectEqual(5, table_frame.list.commands.len);
    try t.setPositionOffset(1, .{ 0, -40 });
    _ = try layout.ensure(&t, view);
    try testing.expect((try cpu.get(&t)).list.commands.len < 5);
    try testing.expect(hit.hitTest(&t, 20, 24, null) != 3);
}

const splice_text_size: schema.Size = px(90, 12);
const splice_nodes: []const uib.Node = &.{
    .{ .end = 14, .component = null, .local = .{ .name = "Root" } },
    .{ .end = 10, .component = null, .local = .{ .name = "Panel", .size = px(150, 150), .offset = .{ 5, 5 }, .clip = true } },
    .{ .end = 6, .component = null, .local = .{ .name = "Row", .size = .{ .w = .{ .fit = 0 }, .h = .{ .fit = 0 } }, .layout = .{ .row = .{ .gap = 2 } } } },
    .{ .end = 4, .component = null, .local = .{ .name = "L1", .size = splice_text_size, .text = .{ .style = "test", .str = .{ .literal = "abc" } } } },
    .{ .end = 5, .component = null, .local = .{ .name = "Plot", .size = px(60, 20) } },
    .{ .end = 6, .component = null, .local = .{ .name = "L2", .size = splice_text_size, .text = .{ .style = "test", .str = .{ .literal = "xy" } } } },
    .{ .end = 10, .component = null, .local = .{ .name = "Inner", .size = px(80, 60), .offset = .{ 10, 60 }, .clip = true, .sprite = .{ .tex = "art.png" } } },
    .{ .end = 8, .component = null, .local = .{ .name = "Tile", .size = px(30, 30), .offset = .{ 0.19, 0.75 }, .sprite = .{ .tex = "art.png" } } },
    .{ .end = 9, .component = null, .local = .{ .name = "L3", .size = splice_text_size, .offset = .{ 3, 33 }, .text = .{ .style = "test", .str = .{ .literal = "hello" } } } },
    .{ .end = 10, .component = null, .local = .{ .name = "Bars", .size = px(70, 40), .offset = .{ 4, 4 }, .sprite = .{ .tex = "art.png" } } },
    .{ .end = 11, .component = null, .local = .{ .name = "L4", .size = splice_text_size, .offset = .{ 0, 160 }, .text = .{ .style = "test", .str = .{ .literal = "tail" } } } },
    .{ .end = 12, .component = null, .local = .{ .name = "Frame", .size = px(20, 20), .offset = .{ 120, 170 }, .nine = .{ .tex = "art.png", .border = 8, .border_scale = 0.5 } } },
    .{ .end = 14, .component = null, .local = .{ .name = "Plot2", .size = px(50, 50), .offset = .{ 140, 100 }, .clip = true } },
    .{ .end = 14, .component = null, .local = .{ .name = "L5", .size = splice_text_size, .text = .{ .style = "test", .str = .{ .literal = "q" } } } },
};

test "twin: splices match a full rebuild over random rect lists and labels under clips, rotations and hidden nodes" {
    const model: uib.Model = .{ .documents = &.{doc("Screen", .screen, 0)}, .textures = textures, .nodes = splice_nodes };
    const letters = "abcdefghijklmnopqrstuvwxyz0123456789";
    const text_names = [_][]const u8{ "Panel/Row/L1", "Panel/Row/L2", "Panel/Inner/L3", "L4", "Plot2/L5" };
    var total_splices: u64 = 0;
    var bufs: [splice_nodes.len][12]@import("draw.zig").RectFill = undefined;
    for ([_]u64{ 1, 7, 42, 1234 }) |seed| {
        var probe: TextProbe = .{};
        var pair = try twin.Twin.init(a, model, "Screen", probe.engine(), view.pixels);
        defer pair.deinit();
        // Several writes per frame, checked once per frame.
        pair.batch = std.math.maxInt(usize);
        // One seed caps the splices per pass at one, so a second splice in a frame rebuilds it instead.
        if (seed == 7) pair.cache.max_splices = 1;
        var capped: usize = 0;
        var random = std.Random.DefaultPrng.init(seed);
        const rng = random.random();
        var texts: [text_names.len]tree.Id = undefined;
        for (&texts, text_names) |*id, name| id.* = pair.incremental.find(name).?;
        var step: usize = 0;
        errdefer std.debug.print("splice twin seed {d}, step {d}, op {d}, node {d}\n", .{ seed, step, pair.last_operation, pair.last_node });
        try pair.check();
        while (step < 2000) : (step += 1) {
            for (0..1 + rng.uintLessThan(usize, 6)) |_| {
                const kind = rng.uintLessThan(u8, 14);
                if (kind < 3) {
                    const index = rng.uintLessThan(usize, splice_nodes.len);
                    const id = pair.incremental.publicId(@intCast(index));
                    const len = if (rng.uintLessThan(u8, 4) == 0) 0 else rng.uintLessThan(usize, 13);
                    for (bufs[index][0..len]) |*item| {
                        const nan = rng.uintLessThan(u8, 40) == 0;
                        item.* = .{
                            .rect = .{
                                .x = if (nan) std.math.nan(f32) else @as(f32, @floatFromInt(rng.intRangeAtMost(i16, -20, 120))) / 3,
                                .y = @as(f32, @floatFromInt(rng.intRangeAtMost(i16, -20, 120))) / 3,
                                .w = @as(f32, @floatFromInt(rng.intRangeAtMost(i16, -5, 80))) / 2,
                                .h = @as(f32, @floatFromInt(rng.intRangeAtMost(i16, -5, 80))) / 2,
                            },
                            .tint = .{ .r = rng.int(u8), .g = rng.int(u8), .b = rng.int(u8), .a = rng.int(u8) },
                        };
                    }
                    try pair.incremental.setRects(id, bufs[index][0..len]);
                    try pair.reference.setRects(id, bufs[index][0..len]);
                } else if (kind < 10) {
                    const id = texts[rng.uintLessThan(usize, texts.len)];
                    const start = rng.uintLessThan(usize, letters.len);
                    const value = letters[start..][0..rng.uintLessThan(usize, @min(20, letters.len - start + 1))];
                    try pair.incremental.set(id, .text, .{ .literal = value });
                    try pair.reference.set(id, .text, .{ .literal = value });
                } else if (kind < 13) {
                    // Move, hide, clip, fade, rotate, scale or tint a node: splices under rotated paint, nested clips
                    // and culled subtrees.
                    const curated = [_]u8{ 0, 1, 2, 3, 5, 13, 22, 41, 42, 42 };
                    const id = pair.incremental.publicId(@intCast(rng.uintLessThan(usize, splice_nodes.len)));
                    try pair.apply(id, curated[rng.uintLessThan(usize, curated.len)], rng);
                } else if (rng.uintLessThan(u8, 4) == 0) {
                    // Any twin operation but the soft masks (which turn splicing off for good) and, mostly, view changes.
                    var op = rng.uintLessThan(u8, twin.mask_op);
                    if (op >= 23 and op <= 25 and rng.uintLessThan(u8, 16) != 0) op = 0;
                    const index = rng.uintLessThan(usize, pair.incremental.nodes.len);
                    try pair.apply(pair.incremental.publicId(@intCast(index)), op, rng);
                }
            }
            _ = try layout.ensure(&pair.incremental, pair.view);
            const splices = pair.cache.splices;
            const rebuilds = pair.cache.rebuilds;
            const frame = try pair.cache.get(&pair.incremental);
            if (pair.cache.splices != splices) {
                // A splice moves every later command: the list is new to its consumers, with no rebuild.
                try testing.expect(frame.changed);
                try testing.expect(frame.patched == null);
                try testing.expectEqual(rebuilds, pair.cache.rebuilds);
                var any = false;
                for (frame.list.commands) |c| any = any or c == .view3d;
                try testing.expectEqual(any, frame.list.has_view3d);
            } else if (pair.cache.rebuilds != rebuilds and pair.cache.pass_splices == pair.cache.max_splices) capped += 1;
            try pair.check();
        }
        try testing.expect(!pair.cache.mask_active);
        if (seed == 7) try testing.expect(capped > 0);
        total_splices += pair.cache.splices;
    }
    try testing.expect(total_splices > 1000);
}

test "paint pivot keeps its point fixed under scale and turn, with and without authored rotation and in RTL" {
    for ([_]f32{ 0, 15 }) |authored| {
        for ([_]bool{ false, true }) |rtl| {
            const model: uib.Model = .{
                .documents = &.{doc("Screen", .screen, 0)},
                .textures = textures,
                .nodes = &.{
                    .{ .end = 2, .component = null, .local = .{ .name = "Root" } },
                    .{ .end = 2, .component = null, .local = .{
                        .name = "Badge",
                        .size = px(40, 20),
                        .offset = .{ 60, 60 },
                        .pivot = .{ 0, 0 },
                        .rotation = authored,
                        .sprite = .{ .tex = "art.png" },
                    } },
                },
            };
            var t = try tree.Tree.init(a, model, "Screen", null);
            defer t.deinit();
            var cache = emit.Cache.init(a);
            defer cache.deinit();
            var v = view;
            v.rtl = rtl;
            _ = try layout.ensure(&t, v);
            const r = t.nodes[1].rect;
            // The authored turn is about the placement pivot, mirrored in RTL; the paint pivot is not.
            const ax = r.x + if (rtl) r.w else 0;
            const ay = r.y;
            const qx = r.x + r.w * 0.75;
            const qy = r.y + r.h * 0.25;
            const rad = authored * std.math.pi / 180.0;
            const want: [2]f32 = .{
                ax + @cos(rad) * (qx - ax) + @sin(rad) * (qy - ay),
                ay - @sin(rad) * (qx - ax) + @cos(rad) * (qy - ay),
            };
            try t.setPaintTransform(1, .{ .sx = 2, .sy = 0.5, .rotation = 30, .pivot = .{ 0.75, 0.25 } });
            _ = try layout.ensure(&t, v);
            const q = (try cache.get(&t)).list.commands[0].quad;
            // A rotated node's quad is in local coordinates, from the node's top-left.
            const got = q.affine.?.point(qx - r.x, qy - r.y);
            try testing.expectApproxEqAbs(want[0], got[0], 0.001);
            try testing.expectApproxEqAbs(want[1], got[1], 0.001);
            // The scale part is still sx by sy turned by 30 degrees.
            try testing.expectApproxEqAbs(2 * @cos(@as(f32, (authored + 30) * std.math.pi / 180.0)), q.affine.?.xx, 0.0001);
            // Hit test follows the image of the pivot point.
            try testing.expectEqual(@as(?tree.Id, 1), hit.hitTest(&t, want[0], want[1], null));
        }
    }
}

test "a null paint pivot scales about the centre, and a pivot moves the scale to its point" {
    const model: uib.Model = .{
        .documents = &.{doc("Screen", .screen, 0)},
        .textures = textures,
        .nodes = &.{
            .{ .end = 2, .component = null, .local = .{ .name = "Root" } },
            .{ .end = 2, .component = null, .local = .{ .name = "Badge", .size = px(40, 20), .offset = .{ 60, 60 }, .sprite = .{ .tex = "art.png" } } },
        },
    };
    var t = try tree.Tree.init(a, model, "Screen", null);
    defer t.deinit();
    var cache = emit.Cache.init(a);
    defer cache.deinit();
    _ = try layout.ensure(&t, view);
    try t.setPaintTransform(1, .{ .sx = 2 });
    _ = try layout.ensure(&t, view);
    const centred = (try cache.get(&t)).list.commands[0].quad;
    try testing.expectEqual(@as(f32, 40), centred.dst.x);
    try testing.expectEqual(@as(f32, 80), centred.dst.w);
    try t.setPaintTransform(1, .{ .sx = 2, .pivot = .{ 0, 0 } });
    _ = try layout.ensure(&t, view);
    const pivoted = (try cache.get(&t)).list.commands[0].quad;
    try testing.expectEqual(@as(f32, 60), pivoted.dst.x);
    try testing.expectEqual(@as(f32, 80), pivoted.dst.w);
    try testing.expectError(error.InvalidValue, t.setPaintTransform(1, .{ .pivot = .{ std.math.nan(f32), 0 } }));
}
