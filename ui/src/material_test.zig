//! Materials in the screen format (docs/ui-stack.md, "Materials"): presets and node values checked against the shader's
//! layout, baked into flat records that read back unchanged, each node with its own copy of the block, a material track's
//! offset and lanes, and the emit table the host turns into draw materials. The drawer side is in host/tests/drawer.zig.
const std = @import("std");
const zon = @import("zon.zig");
const bake = @import("bake.zig");
const uib = @import("uib.zig");
const schema = @import("schema.zig");
const tree = @import("tree.zig");
const layout = @import("layout.zig");
const emit = @import("emit.zig");
const draw = @import("draw.zig");
const material_layout = @import("material_layout.zig");
const node_material = @import("node_material.zig");
const clip = @import("clip.zig");
const text_api = @import("gk_ui_text_api");
const motion_bind = @import("motion_bind.zig");

const testing = std.testing;
const png = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x00\x20\x00\x00\x00\x18";

/// A game shader as `shaders.sh --material` would describe it, with the two members the runtime fills.
const sheen: material_layout.Layout = .{ .name = "sheen", .size = 48, .members = &.{
    .{ .name = "width", .kind = .float, .offset = 0 },
    .{ .name = "kind", .kind = .int, .offset = 4 },
    .{ .name = "tint", .kind = .vec4, .offset = 16 },
    .{ .name = "node_size", .kind = .vec2, .offset = 32 },
    .{ .name = "time", .kind = .float, .offset = 40 },
} };

/// The block of the host's sheen example shader (`host/tools/mask-demo.zig`): a band across the node at `phase`.
const sweep_layout: material_layout.Layout = .{ .name = "sweep", .size = 28, .members = &.{
    .{ .name = "tint", .kind = .vec4, .offset = 0 },
    .{ .name = "phase", .kind = .float, .offset = 16 },
    .{ .name = "width", .kind = .float, .offset = 20 },
    .{ .name = "slant", .kind = .float, .offset = 24 },
} };

const Baked = struct {
    arena: std.heap.ArenaAllocator,
    diag: zon.Diagnostics,
    model: ?uib.Model,

    fn deinit(b: *Baked) void {
        b.arena.deinit();
    }
};

fn bakeSource(source: [:0]const u8) !Baked {
    return bakeSources(&.{source});
}

/// Bakes `sources` as `Hud.ui.zon`, `Doc1.ui.zon` and so on.
fn bakeSources(sources: []const [:0]const u8) !Baked {
    const gpa = testing.allocator;
    const io = testing.io;
    var out: Baked = .{ .arena = .init(gpa), .diag = undefined, .model = null };
    errdefer out.arena.deinit();
    out.diag = .{ .arena = out.arena.allocator() };
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "sheet.png", .data = png });
    try tmp.dir.writeFile(io, .{ .sub_path = "noise.png", .data = png });
    const palette = try bake.readPalette(&out.diag, "palette.json", "{\"gold\":\"ffcc00\"}");
    const inputs = try out.arena.allocator().alloc(bake.Input, sources.len);
    for (inputs, sources, 0..) |*input, source, i| {
        const path = if (i == 0) "Hud.ui.zon" else try std.fmt.allocPrint(out.arena.allocator(), "Doc{d}.ui.zon", .{i});
        input.* = .{ .path = path, .document = zon.parse(gpa, path, source, &out.diag) catch |err| switch (err) {
            error.ParseZon => return out,
            else => return err,
        } };
    }
    out.model = bake.buildWithMaterials(gpa, &out.diag, io, tmp.dir, inputs, palette, .{}, null, &.{ sheen, sweep_layout }) catch |err| switch (err) {
        error.BakeFailed => null,
        else => return err,
    };
    return out;
}

const good =
    \\.{ .name = "Hud", .kind = .screen, .canvas = .{ 100, 100 },
    \\  .root = .{ .name = "Root", .children = .{
    \\    .{ .name = "A", .size = .{ .w = 20, .h = 10 }, .sprite = .{ .tex = "sheet.png" }, .material = "shine" },
    \\    .{ .name = "B", .size = .{ .w = 30, .h = 10 }, .offset = .{ 0, 20 }, .sprite = .{ .tex = "sheet.png" }, .material = .{ "shine", .{ .width = 0.25, .tint = "gold" } } },
    \\    .{ .name = "C", .size = .{ .w = 20, .h = 10 }, .offset = .{ 0, 40 }, .sprite = .{ .tex = "sheet.png" }, .material = "rim" },
    \\    .{ .name = "D", .size = .{ .w = 20, .h = 10 }, .offset = .{ 0, 60 }, .sprite = .{ .tex = "sheet.png" } },
    \\  } },
    \\  .materials = .{
    \\    .shine = .{ .shader = "sheen", .params = .{ .width = 0.9, .kind = 3, .tint = .{ 1, 0.5, 0.25, 1 } }, .pad = 2, .texture = "noise.png" },
    \\    .rim = .{ .shader = "outline", .params = .{ .width = 2, .color = "#ff000080" } },
    \\  },
    \\  .clips = .{
    \\    .glint = .{ .length = 1, .tracks = .{
    \\      .{ "B", .@"material.tint", .{.{ .dur = 0.5, .from = .{ 0, 0, 0, 0 }, .to = "gold" }} },
    \\      .{ "B", .@"material.width", .{.{ .dur = 1, .to = 1 }} },
    \\      .{ "C", .@"material.color", .{.{ .dur = 1, .wobble = .{ .amount = .{ 0, 0, 0, 0.5 }, .hz = 2 } }} },
    \\    } },
    \\  },
    \\}
;

test "material presets, node values and material tracks bake into flat records that read back unchanged" {
    var b = try bakeSource(good);
    defer b.deinit();
    for (b.diag.messages.items) |m| std.debug.print("{s}\n", .{m});
    const model = b.model.?;
    try testing.expectEqual(@as(usize, 2), model.materials.len);
    const shine = model.materials[0];
    try testing.expectEqualStrings("shine", shine.name);
    try testing.expectEqualStrings("sheen", shine.shader);
    try testing.expectEqual(material_layout.hash(sheen), shine.layout_hash);
    try testing.expectEqual(@as(u32, 48), shine.size);
    try testing.expectEqual(@as(u32, 2), shine.pad);
    try testing.expectEqual(@as(u32, 32), shine.node_size);
    try testing.expectEqual(@as(u32, 40), shine.time);
    try testing.expectEqualStrings("noise.png", model.textures[shine.texture].path);
    try testing.expectEqual(@as(f32, 0.9), @as(f32, @bitCast(shine.block[0])));
    try testing.expectEqual(@as(u32, 3), shine.block[1]);
    try testing.expectEqual(@as(f32, 0.25), @as(f32, @bitCast(shine.block[6])));
    // A built-in starts from its constructor's block: amount 1 and the id word.
    const rim = model.materials[1];
    try testing.expectEqual(material_layout.hash(material_layout.builtin("outline").?.layout), rim.layout_hash);
    try testing.expectEqual(@as(f32, 1), @as(f32, @bitCast(rim.block[0])));
    try testing.expectEqual(@as(f32, 2), @as(f32, @bitCast(rim.block[1])));
    try testing.expectEqual(@as(f32, 3), @as(f32, @bitCast(rim.block[3])));
    try testing.expectEqual(@as(f32, 128.0 / 255.0), @as(f32, @bitCast(rim.block[7])));

    // A: the preset; B: its own block; D: none.
    const a_node = model.nodes[1];
    const b_node = model.nodes[2];
    try testing.expectEqual(@as(u32, 0), a_node.material);
    try testing.expectEqual(uib.no_index, a_node.material_block);
    try testing.expectEqual(@as(u32, 0), b_node.material);
    const own = model.material_blocks[b_node.material_block];
    try testing.expectEqual(@as(f32, 0.25), @as(f32, @bitCast(own[0])));
    try testing.expectEqual(@as(f32, 1), @as(f32, @bitCast(own[4])));
    try testing.expectEqual(@as(f32, 0.8), @as(f32, @bitCast(own[5])));
    try testing.expectEqual(uib.no_index, model.nodes[4].material);

    // Tracks of one node sort by parameter offset and carry offset and lanes.
    const tracks = model.tracks;
    try testing.expectEqual(@as(usize, 3), tracks.len);
    try testing.expectEqual(uib.materialParam(0, 1), tracks[0].param);
    try testing.expectEqual(uib.materialParam(16, 4), tracks[1].param);
    try testing.expectEqual(uib.materialParam(16, 4), tracks[2].param);
    try testing.expectEqual(@as(f32, 0.5), model.blocks[tracks[2].blocks.start].to[3]);

    const bytes = try uib.write(testing.allocator, model);
    defer testing.allocator.free(bytes);
    try testing.expectEqual(uib.version, std.mem.readInt(u16, bytes[4..6], .little));
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const back = try uib.read(testing.allocator, arena.allocator(), bytes);
    try testing.expectEqualDeep(model.materials, back.materials);
    try testing.expectEqualDeep(model.material_blocks, back.material_blocks);
    for (model.nodes, back.nodes) |n, m| {
        try testing.expectEqual(n.material, m.material);
        try testing.expectEqual(n.material_block, m.material_block);
        try testing.expectEqual(@as(?schema.NodeMaterial, null), m.local.material);
    }
    try testing.expectEqualDeep(model.tracks, back.tracks);
}

fn expectProblem(source: []const u8, message: []const u8) !void {
    const z = try testing.allocator.dupeSentinel(u8, source, 0);
    defer testing.allocator.free(z);
    var b = try bakeSource(z);
    defer b.deinit();
    for (b.diag.messages.items) |m| if (std.mem.indexOf(u8, m, message) != null) return;
    std.debug.print("expected a problem containing '{s}', got:\n", .{message});
    for (b.diag.messages.items) |m| std.debug.print("  {s}\n", .{m});
    return error.TestExpectedProblem;
}

test "every material rule reports the preset, node or track it breaks" {
    var buffer: [1024]u8 = undefined;
    const presets = [_][2][]const u8{
        .{ ".x = .{ .shader = \"nope\" }", "no shader 'nope'" },
        .{ ".x = .{ .shader = \"sheen\", .params = .{ .depth = 1 } }", "parameter 'depth': the shader has no such parameter" },
        .{ ".x = .{ .shader = \"sheen\", .params = .{ .width = .{ 1, 2 } } }", "expected a finite number (float)" },
        .{ ".x = .{ .shader = \"sheen\", .params = .{ .kind = 1.5 } }", "expected a finite whole number (int)" },
        .{ ".x = .{ .shader = \"sheen\", .params = .{ .time = 1 } }", "parameter 'time': the runtime fills it" },
        .{ ".x = .{ .shader = \"sheen\", .pad = 17 }", "pad must be 0 to 16 texels" },
    };
    for (presets) |case| try expectProblem(try std.fmt.bufPrint(&buffer,
        \\.{{ .name = "Hud", .kind = .screen, .root = .{{ .name = "Root" }}, .materials = .{{ {s} }} }}
    , .{case[0]}), case[1]);
    const nodes = [_][2][]const u8{
        .{ ".{ .name = \"N\", .material = \"shine\" }", "a material draws the node's sprite, nine-slice or text: the node has none" },
        .{ ".{ .name = \"N\", .sprite = .{ .tex = \"sheet.png\" }, .material = \"gone\" }", "no material 'gone'" },
        .{ ".{ .name = \"N\", .sprite = .{ .tex = \"sheet.png\" }, .material = .{ \"shine\", .{ .tint = 2 } } }", "parameter 'tint': expected a finite list of four numbers or a colour (vec4)" },
    };
    for (nodes) |case| try expectProblem(try std.fmt.bufPrint(&buffer,
        \\.{{ .name = "Hud", .kind = .screen, .root = .{{ .name = "Root", .children = .{{ {s} }} }},
        \\  .materials = .{{ .shine = .{{ .shader = "sheen" }} }} }}
    , .{case[0]}), case[1]);
    const tracks = [_][2][]const u8{
        .{ ".{ \"N\", .@\"material.kind\", .{.{ .to = 1 }} }", "only float, vec2, vec3 and vec4 parameters can be animated" },
        .{ ".{ \"N\", .@\"material.node_size\", .{.{ .to = .{ 1, 2 } }} }", "the runtime fills it" },
        .{ ".{ \"N\", .@\"material.tint\", .{.{ .to = 1 }} }", "expected a list of four numbers or a colour (vec4)" },
        .{ ".{ \"P\", .@\"material.width\", .{.{ .to = 1 }} }", "the node has no .material" },
        .{ ".{ \"N\", .@\"material.tint\", .{.{ .to = \"gold\" }} }, .{ \"N\", .@\"material.tint\", .{.{ .at = 0.5, .to = \"gold\" }} }", "the clip already has this track" },
    };
    for (tracks) |case| try expectProblem(try std.fmt.bufPrint(&buffer,
        \\.{{ .name = "Hud", .kind = .screen, .root = .{{ .name = "Root", .children = .{{
        \\  .{{ .name = "N", .sprite = .{{ .tex = "sheet.png" }}, .material = "shine" }}, .{{ .name = "P", .sprite = .{{ .tex = "sheet.png" }} }} }} }},
        \\  .materials = .{{ .shine = .{{ .shader = "sheen" }} }},
        \\  .clips = .{{ .c = .{{ .length = 1, .tracks = .{{ {s} }} }} }} }}
    , .{case[0]}), case[1]);
}

test "the source writer keeps materials, node values and material tracks" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var diag: zon.Diagnostics = .{ .arena = arena.allocator() };
    const first = try zon.parse(gpa, "Hud.ui.zon", good, &diag);
    const written = try zon.writeAlloc(gpa, first);
    defer gpa.free(written);
    const again = try zon.parse(gpa, "Hud.ui.zon", try arena.allocator().dupeSentinel(u8, written, 0), &diag);
    try testing.expectEqualDeep(first.materials, again.materials);
    try testing.expectEqualDeep(first.root.children[1].material, again.root.children[1].material);
    try testing.expectEqualDeep(first.clips, again.clips);
    try testing.expect(std.mem.indexOf(u8, written, ".@\"material.tint\"") != null);
}

test "each node draws its own copy: a write changes one node's entry, and node_size is filled per node" {
    var b = try bakeSource(good);
    defer b.deinit();
    const view: tree.Tree.View = .{ .reference = .{ 100, 100 }, .pixels = .{ 200, 200 } };
    var t = try tree.Tree.init(testing.allocator, b.model.?, "Hud", null);
    defer t.deinit();
    var cache = emit.Cache.init(testing.allocator);
    defer cache.deinit();
    _ = try layout.ensure(&t, view);
    const before = (try cache.getPaint(&t, false)).list;
    try testing.expectEqual(@as(usize, 3), before.material_table.len);
    try testing.expectEqual(@as(u16, 1), before.commands[0].quad.material);
    try testing.expectEqual(@as(u16, 0), before.commands[3].quad.material);
    // A and B share the preset but B changed two values; node_size is each node's own size in device pixels.
    const a_entry = before.material_table[0];
    try testing.expectEqual(@as(f32, 0.9), @as(f32, @bitCast(a_entry.block[0])));
    try testing.expectEqual(@as(f32, 40), @as(f32, @bitCast(a_entry.block[8])));
    try testing.expectEqual(@as(f32, 60), @as(f32, @bitCast(before.material_table[1].block[8])));
    try testing.expectEqual(@as(f32, 0.25), @as(f32, @bitCast(before.material_table[1].block[0])));

    const a_id = t.find("A").?;
    try t.setMaterialParam(a_id, @offsetOf(material_layout.Params(sheen), "width"), @as(f32, 0.5));
    try testing.expectError(error.InvalidValue, t.setMaterialParam(a_id, 44, [2]f32{ 1, 2 }));
    try testing.expectError(error.InvalidProperty, t.setMaterialParam(t.find("D").?, 0, @as(f32, 1)));
    // A 3-lane vector writes its 12 bytes, not the 16 it takes in memory.
    const a_index = t.slot(a_id).?;
    const old = node_material.readTrack(&t, a_index, uib.materialParam(16, 4));
    try t.setMaterialParam(a_id, 16, @Vector(3, f32){ 7, 8, 9 });
    try testing.expectEqual([4]f32{ 7, 8, 9, old[3] }, node_material.readTrack(&t, a_index, uib.materialParam(16, 4)));
    comptime std.debug.assert(node_material.kindOf([2]u32) == .uvec2 and node_material.kindOf(i32) == .int and node_material.kindOf(@Vector(4, f32)) == .vec4);
    _ = try layout.ensure(&t, view);
    const after = try cache.getPaint(&t, false);
    try testing.expect(after.patched != null);
    try testing.expectEqual(@as(f32, 0.5), @as(f32, @bitCast(after.list.material_table[0].block[0])));
    try testing.expectEqual(@as(f32, 0.25), @as(f32, @bitCast(after.list.material_table[1].block[0])));

    // The clip player's path: offset and lanes from `Track.param`.
    const b_index = t.slot(t.find("B").?).?;
    node_material.writeTrack(&t, b_index, uib.materialParam(16, 4), .{ 0.1, 0.2, 0.3, 0.4 });
    try testing.expectEqual([4]f32{ 0.1, 0.2, 0.3, 0.4 }, node_material.readTrack(&t, b_index, uib.materialParam(16, 4)));
    try testing.expectEqual([4]f32{ 0.25, 0, 0, 0 }, node_material.readTrack(&t, b_index, uib.materialParam(0, 1)));
    _ = try layout.ensure(&t, view);
    const tinted = (try cache.getPaint(&t, false)).list;
    try testing.expectEqual(@as(f32, 0.4), @as(f32, @bitCast(tinted.material_table[1].block[7])));
    // The model's blocks are untouched: another screen from the same project starts from the baked values.
    try testing.expectEqual(@as(f32, 0.9), @as(f32, @bitCast(b.model.?.materials[0].block[0])));
}

/// A text engine that lays every string out as two glyphs, for the emit test of a text node with a material.
const TwoGlyphs = struct {
    const glyph_list = [_]text_api.Glyph{
        .{ .atlas = 0, .mode = .sdf, .src = .{ .x = 0, .y = 0, .w = 8, .h = 8 }, .dst = .{ .x = 0, .y = 0, .w = 8, .h = 8 } },
        .{ .atlas = 0, .mode = .sdf, .src = .{ .x = 8, .y = 0, .w = 8, .h = 8 }, .dst = .{ .x = 8, .y = 0, .w = 8, .h = 8 } },
    };
    fn style(_: *anyopaque, _: []const u8) text_api.Error!text_api.StyleId {
        return 0;
    }
    fn shape(_: *anyopaque, _: *const text_api.Request) text_api.Error!text_api.Layout {
        return .{ .id = @enumFromInt(0), .metrics = .{ .w = 16, .h = 8, .baseline = 6, .lines = 1 } };
    }
    fn glyphs(_: *anyopaque, _: text_api.LayoutId) []const text_api.Glyph {
        return &glyph_list;
    }
    fn release(_: *anyopaque, _: text_api.LayoutId) void {}
    fn atlas(_: *anyopaque, _: u16) text_api.AtlasInfo {
        return .{ .w = 16, .h = 8, .mode = .sdf };
    }
    fn uploads(_: *anyopaque) []const text_api.Upload {
        return &.{};
    }
    fn engine(self: *TwoGlyphs) text_api.Engine {
        return .{ .ptr = self, .vtable = &.{ .style = style, .layout = shape, .glyphs = glyphs, .release = release, .atlasInfo = atlas, .takeUploads = uploads } };
    }
};

test "a nine-slice, a tiled and a filled sprite and a text node draw with their materials" {
    var b = try bakeSource(
        \\.{ .name = "Hud", .kind = .screen, .canvas = .{ 100, 100 },
        \\  .root = .{ .name = "Root", .children = .{
        \\    .{ .name = "Nine", .size = .{ .w = 40, .h = 20 }, .nine = .{ .tex = "sheet.png", .border = 4 }, .material = "shine" },
        \\    .{ .name = "Tiled", .size = .{ .w = 40, .h = 10 }, .offset = .{ 0, 20 }, .sprite = .{ .tex = "sheet.png" }, .tile = .{}, .material = "shine" },
        \\    .{ .name = "Filled", .size = .{ .w = 20, .h = 20 }, .offset = .{ 0, 30 }, .sprite = .{ .tex = "sheet.png" }, .fill = .{ .amount = 0.5 }, .material = "shine" },
        \\    .{ .name = "Label", .size = .{ .w = 30, .h = 10 }, .offset = .{ 0, 50 }, .text = .{ .style = "ui", .str = "Hi" }, .material = "shine" },
        \\  } },
        \\  .materials = .{ .shine = .{ .shader = "sheen", .params = .{ .width = 0.5 } } },
        \\}
    );
    defer b.deinit();
    for (b.diag.messages.items) |m| std.debug.print("{s}\n", .{m});
    var fake: TwoGlyphs = .{};
    var t = try tree.Tree.init(testing.allocator, b.model.?, "Hud", fake.engine());
    defer t.deinit();
    var cache = emit.Cache.init(testing.allocator);
    defer cache.deinit();
    _ = try layout.ensure(&t, .{ .reference = .{ 100, 100 }, .pixels = .{ 200, 200 } });
    const list = (try cache.getPaint(&t, false)).list;
    // One entry per node, with node_size the node's own size in device pixels (a text node's too).
    try testing.expectEqual(@as(usize, 4), list.material_table.len);
    try testing.expectEqual(@as(f32, 60), @as(f32, @bitCast(list.material_table[3].block[8])));
    var seen: [4]u32 = @splat(0);
    for (list.commands) |c| switch (c) {
        .nine_slice => |q| {
            try testing.expectEqual(@as(u16, 1), q.material);
            seen[0] += 1;
        },
        .quad => |q| {
            if (q.tiled) {
                try testing.expectEqual(@as(u16, 2), q.material);
                seen[1] += 1;
            } else {
                try testing.expectEqual(@as(u16, 3), q.material);
                seen[2] += 1;
            }
        },
        .glyph => |g| {
            // Every glyph sees the whole label, in device pixels.
            try testing.expectEqual(@as(u16, 4), g.material);
            try testing.expectEqual(draw.Rect{ .x = 0, .y = 100, .w = 60, .h = 20 }, g.node);
            seen[3] += 1;
        },
        else => {},
    };
    try testing.expectEqual([4]u32{ 1, 1, 1, 2 }, seen);
}

test "pooled items keep their own material blocks: a recycled item starts from the preset again" {
    var b = try bakeSources(&.{
        \\.{ .name = "Hud", .kind = .screen, .canvas = .{ 100, 100 }, .root = .{ .name = "Root" } }
    ,
        \\.{ .name = "Chip", .kind = .component, .root = .{ .name = "Chip", .children = .{
        \\    .{ .name = "Gem", .size = .{ .w = 10, .h = 10 }, .sprite = .{ .tex = "sheet.png" }, .material = "shine" },
        \\    .{ .name = "Label", .size = .{ .w = 10, .h = 10 } },
        \\  } },
        \\  .materials = .{ .shine = .{ .shader = "sheen", .params = .{ .width = 0.9 } } } }
    });
    defer b.deinit();
    for (b.diag.messages.items) |m| std.debug.print("{s}\n", .{m});
    var t = try tree.Tree.init(testing.allocator, b.model.?, "Hud", null);
    defer t.deinit();
    try testing.expectEqual(@as(usize, 0), t.material_blocks.items.len);
    const width = @offsetOf(material_layout.Params(sheen), "width");
    const one = try t.addItem(0, "Chip");
    const two = try t.addItem(0, "Chip");
    const gem_one = t.slot(t.findFrom(one, "Gem").?).?;
    const gem_two = t.slot(t.findFrom(two, "Gem").?).?;
    try t.setMaterialParam(t.findFrom(one, "Gem").?, width, @as(f32, 0.5));
    try testing.expectEqual([4]f32{ 0.5, 0, 0, 0 }, node_material.readTrack(&t, gem_one, uib.materialParam(width, 1)));
    try testing.expectEqual([4]f32{ 0.9, 0, 0, 0 }, node_material.readTrack(&t, gem_two, uib.materialParam(width, 1)));
    // A node without a material holds no block.
    try testing.expectEqual(node_material.no_slot, t.nodes[t.slot(t.findFrom(one, "Label").?).?].material_slot);
    // Removed and added again, the item reuses its nodes and slots, from the preset's values.
    try t.removeItem(one);
    const three = try t.addItem(0, "Chip");
    const gem_three = t.slot(t.findFrom(three, "Gem").?).?;
    try testing.expectEqual([4]f32{ 0.9, 0, 0, 0 }, node_material.readTrack(&t, gem_three, uib.materialParam(width, 1)));
    try testing.expectEqual(@as(usize, 2), t.material_blocks.items.len);
}

fn clipNamed(t: *const tree.Tree, name: []const u8) u32 {
    for (t.document.clip_names, 0..) |n, i| if (std.mem.eql(u8, n, name)) return @intCast(i);
    unreachable;
}

test "a clip plays a material track: it restores on stop, a second clip on the same parameter takes it over, another parameter stays" {
    var b = try bakeSource(
        \\.{ .name = "Hud", .kind = .screen, .canvas = .{ 100, 100 },
        \\  .root = .{ .name = "Root", .children = .{
        \\    .{ .name = "B", .size = .{ .w = 30, .h = 10 }, .sprite = .{ .tex = "sheet.png" }, .material = .{ "shine", .{ .width = 0.25 } } },
        \\  } },
        \\  .materials = .{ .shine = .{ .shader = "sheen" } },
        \\  .clips = .{
        \\    .pulse = .{ .length = 1, .tracks = .{ .{ "B", .@"material.width", .{.{ .dur = 1, .from = 0, .to = 1, .ease = .linear }} } } },
        \\    .flare = .{ .length = 1, .tracks = .{ .{ "B", .@"material.width", .{.{ .dur = 1, .from = 2, .to = 4, .ease = .linear }} } } },
        \\    .shade = .{ .length = 1, .tracks = .{ .{ "B", .@"material.tint", .{.{ .dur = 1, .to = .{ 1, 1, 1, 1 }, .ease = .linear }} } } },
        \\  },
        \\}
    );
    defer b.deinit();
    for (b.diag.messages.items) |m| std.debug.print("{s}\n", .{m});
    var t = try tree.Tree.init(testing.allocator, b.model.?, "Hud", null);
    defer t.deinit();
    const node = t.slot(t.find("B").?).?;
    const width = uib.materialParam(0, 1);
    const tint = uib.materialParam(16, 4);
    const widthNow = struct {
        fn of(tr: *const tree.Tree, at: tree.Index, param: u32) f32 {
            return node_material.readTrack(tr, at, param)[0];
        }
    }.of;

    // Played and stopped with restore: the node's own value comes back.
    const pulse = try clip.play(&t, clipNamed(&t, "pulse"), .{});
    clip.step(&t, 0.5);
    try testing.expectApproxEqAbs(@as(f32, 0.5), widthNow(&t, node, width), 1e-5);
    try testing.expect(clip.stop(&t, pulse, true));
    try testing.expectEqual(@as(f32, 0.25), widthNow(&t, node, width));

    // A second clip on the same parameter takes it; the first no longer writes or restores it.
    const first = try clip.play(&t, clipNamed(&t, "pulse"), .{});
    clip.step(&t, 0.25);
    const shade = try clip.play(&t, clipNamed(&t, "shade"), .{});
    const second = try clip.play(&t, clipNamed(&t, "flare"), .{});
    clip.step(&t, 0.5);
    try testing.expectApproxEqAbs(@as(f32, 3), widthNow(&t, node, width), 1e-5);
    try testing.expect(clip.stop(&t, first, true));
    try testing.expectApproxEqAbs(@as(f32, 3), widthNow(&t, node, width), 1e-5);
    // The tint clip on other bytes of the same node kept playing.
    try testing.expect(node_material.readTrack(&t, node, tint)[3] > 0);
    // The taker restores the value the first clip started from.
    try testing.expect(clip.stop(&t, second, true));
    try testing.expectEqual(@as(f32, 0.25), widthNow(&t, node, width));
    try testing.expect(clip.stop(&t, shade, true));
    try testing.expectEqual([4]f32{ 0, 0, 0, 0 }, node_material.readTrack(&t, node, tint));

    // A write from code takes the parameter from a playing clip.
    const third = try clip.play(&t, clipNamed(&t, "pulse"), .{});
    try t.setMaterialParam(t.find("B").?, 0, @as(f32, 9));
    clip.step(&t, 0.5);
    try testing.expectEqual(@as(f32, 9), widthNow(&t, node, width));
    _ = clip.stop(&t, third, true);
    try testing.expectEqual(@as(f32, 9), widthNow(&t, node, width));
}

test "a rarity sheen is one material with a phase and one looping clip, with no code per frame" {
    var b = try bakeSource(
        \\.{ .name = "Hud", .kind = .screen, .canvas = .{ 100, 100 },
        \\  .root = .{ .name = "Root", .children = .{
        \\    .{ .name = "Frame", .size = .{ .w = 40, .h = 40 }, .nine = .{ .tex = "sheet.png", .border = 4 }, .material = "rare" },
        \\  } },
        \\  .materials = .{ .rare = .{ .shader = "sweep", .params = .{ .tint = "gold", .width = 0.12, .slant = 0.3 } } },
        \\  .clips = .{ .shine = .{ .length = 1.25, .loop = true, .tracks = .{
        \\    .{ "Frame", .@"material.phase", .{.{ .dur = 1, .from = 0, .to = 1, .ease = .linear }} },
        \\  } } },
        \\}
    );
    defer b.deinit();
    for (b.diag.messages.items) |m| std.debug.print("{s}\n", .{m});
    var t = try tree.Tree.init(testing.allocator, b.model.?, "Hud", null);
    defer t.deinit();
    var cache = emit.Cache.init(testing.allocator);
    defer cache.deinit();
    const view: tree.Tree.View = .{ .reference = .{ 100, 100 }, .pixels = .{ 100, 100 } };
    // The game plays the clip once. Every frame after is the screen's step and draw: the band crosses the frame in a
    // second, stays off its far edge for a quarter, and starts again.
    _ = try clip.play(&t, clipNamed(&t, "shine"), .{});
    for ([_]f32{ 0.375, 0.75, 1, 0.25, 0.625, 1, 0.125 }) |phase| {
        clip.step(&t, 0.375);
        _ = try layout.ensure(&t, view);
        const list = (try cache.getPaint(&t, false)).list;
        try testing.expectEqual(@as(usize, 1), list.material_table.len);
        try testing.expectEqual(@as(u16, 1), list.commands[0].nine_slice.material);
        try testing.expectApproxEqAbs(phase, @as(f32, @bitCast(list.material_table[0].block[4])), 1e-5);
    }
    try testing.expectEqual(@as(u32, 1), t.clips.live);
}

test "a bound motion drives one material parameter: per parameter, the writer started last wins" {
    var b = try bakeSource(
        \\.{ .name = "Hud", .kind = .screen, .canvas = .{ 100, 100 },
        \\  .root = .{ .name = "Root", .children = .{
        \\    .{ .name = "B", .size = .{ .w = 30, .h = 10 }, .sprite = .{ .tex = "sheet.png" }, .material = .{ "shine", .{ .width = 0.25 } } },
        \\    .{ .name = "P", .size = .{ .w = 30, .h = 10 }, .sprite = .{ .tex = "sheet.png" } },
        \\  } },
        \\  .materials = .{ .shine = .{ .shader = "sheen" } },
        \\  .clips = .{ .pulse = .{ .length = 1, .tracks = .{ .{ "B", .@"material.width", .{.{ .dur = 1, .from = 0, .to = 1, .ease = .linear }} } } } },
        \\}
    );
    defer b.deinit();
    for (b.diag.messages.items) |m| std.debug.print("{s}\n", .{m});
    // The bank outlives the tree, whose deinit releases the binds still held.
    var bank = try motion_bind.Motions.init(testing.allocator, .{ .capacity = 8 });
    defer bank.deinit(testing.allocator);
    var t = try tree.Tree.init(testing.allocator, b.model.?, "Hud", null);
    defer t.deinit();
    try t.reserveMotionBinds(4);
    const id = t.find("B").?;
    const node = t.slot(id).?;
    const width: motion_bind.Target = .{ .material_param = .{ .offset = @offsetOf(material_layout.Params(sheen), "width") } };
    const tint: motion_bind.Target = .{ .material_param = .{ .offset = @offsetOf(material_layout.Params(sheen), "tint"), .lanes = 4 } };
    const Spec = motion_bind.motion_module.motions.Spec;

    // The current value and the kind come from the node's own block; a node without a material or bytes past the block refuse.
    const source = try t.motionSource(id, tint);
    try testing.expectEqual(motion_bind.Kind.vec4, source.kind);
    try testing.expectEqual(@as(f32, 0.25), (try t.motionSource(id, width)).lanes[0]);
    try testing.expectError(error.InvalidProperty, t.motionSource(t.find("P").?, width));
    try testing.expectError(error.InvalidValue, t.motionSource(id, .{ .material_param = .{ .offset = 44, .lanes = 2 } }));

    const grow = try bank.start(Spec.tween(f32, 0, 2, .{ .duration = 1, .ease = .linear }));
    try t.bindMotion(&bank, grow, id, width);
    _ = bank.step(0.5, 0.5);
    _ = t.applyMotions();
    try testing.expectApproxEqAbs(@as(f32, 1), node_material.readTrack(&t, node, width.material_param.param())[0], 1e-5);
    // A clip on the same bytes starts later and takes the parameter; the motion is cancelled.
    const pulse = try clip.play(&t, clipNamed(&t, "pulse"), .{});
    try testing.expect(!t.motionBound(id, width));
    clip.step(&t, 0.5);
    try testing.expectApproxEqAbs(@as(f32, 0.5), node_material.readTrack(&t, node, width.material_param.param())[0], 1e-5);
    // A bind started after the clip takes it back, and a bind on another parameter leaves the width alone.
    const again = try bank.start(Spec.tween(f32, 3, 3, .{ .duration = 1 }));
    try t.bindMotion(&bank, again, id, width);
    const shade = try bank.start(Spec.tween([4]f32, .{ 0, 0, 0, 0 }, .{ 1, 1, 1, 1 }, .{ .duration = 1, .ease = .linear }));
    try t.bindMotion(&bank, shade, id, tint);
    clip.step(&t, 0.25);
    _ = bank.step(0.5, 0.5);
    _ = t.applyMotions();
    try testing.expectEqual(@as(f32, 3), node_material.readTrack(&t, node, width.material_param.param())[0]);
    try testing.expectApproxEqAbs(@as(f32, 0.5), node_material.readTrack(&t, node, tint.material_param.param())[3], 1e-5);
    _ = pulse;
    // A write from code takes the bytes it writes: the tint motion stops, the width motion goes on.
    try t.setMaterialParam(id, tint.material_param.offset, [4]f32{ 0, 1, 0, 1 });
    try testing.expect(!t.motionBound(id, tint));
    try testing.expect(t.motionBound(id, width));
    _ = bank.step(0.25, 0.25);
    _ = t.applyMotions();
    try testing.expectEqual([4]f32{ 0, 1, 0, 1 }, node_material.readTrack(&t, node, tint.material_param.param()));
}

const bind_screen =
    \\.{ .name = "Hud", .kind = .screen, .canvas = .{ 100, 100 },
    \\  .root = .{ .name = "Root", .children = .{
    \\    .{ .name = "B", .size = .{ .w = 30, .h = 10 }, .sprite = .{ .tex = "sheet.png" }, .material = .{ "shine", .{ .width = 0.25 } } },
    \\  } },
    \\  .materials = .{ .shine = .{ .shader = "sheen" } },
    \\  .clips = .{
    \\    .pulse = .{ .length = 1, .tracks = .{ .{ "B", .@"material.width", .{.{ .dur = 1, .from = 0, .to = 1, .ease = .linear }} } } },
    \\    .first = .{ .length = 0.5, .then = "second", .tracks = .{ .{ "B", .@"material.width", .{.{ .dur = 0.5, .from = 0, .to = 1, .ease = .linear }} } } },
    \\    .second = .{ .length = 1, .tracks = .{ .{ "B", .@"material.tint", .{.{ .dur = 1, .from = "#000000", .to = "#FFFFFF", .ease = .linear }} } } },
    \\  },
    \\}
;

const BindRig = struct {
    b: Baked,
    bank: motion_bind.Motions,
    t: tree.Tree,
    id: tree.Id,
    node: tree.Index,

    fn init(r: *BindRig) !void {
        r.b = try bakeSource(bind_screen);
        errdefer r.b.deinit();
        for (r.b.diag.messages.items) |m| std.debug.print("{s}\n", .{m});
        r.bank = try motion_bind.Motions.init(testing.allocator, .{ .capacity = 8 });
        errdefer r.bank.deinit(testing.allocator);
        r.t = try tree.Tree.init(testing.allocator, r.b.model.?, "Hud", null);
        try r.t.reserveMotionBinds(1);
        r.id = r.t.find("B").?;
        r.node = r.t.slot(r.id).?;
    }

    // The bank outlives the tree, whose deinit releases the binds still held.
    fn deinit(r: *BindRig) void {
        r.t.deinit();
        r.bank.deinit(testing.allocator);
        r.b.deinit();
    }

    fn read(r: *BindRig, t: *tree.Tree, target: motion_bind.Target) [4]f32 {
        _ = r;
        const p = target.material_param;
        const node = t.slot(t.find("B").?).?;
        return node_material.readTrack(t, node, p.param());
    }

    fn hold(r: *BindRig, comptime T: type, value: T) !motion_bind.Handle {
        return r.bank.start(motion_bind.motion_module.motions.Spec.tween(T, value, value, .{ .duration = 10 }));
    }
};

const bind_width: motion_bind.Target = .{ .material_param = .{ .offset = @offsetOf(material_layout.Params(sheen), "width") } };
const bind_tint: motion_bind.Target = .{ .material_param = .{ .offset = @offsetOf(material_layout.Params(sheen), "tint"), .lanes = 4 } };

test "a material bind replaces binds on overlapping bytes, and counts them against the capacity" {
    var r: BindRig = undefined;
    try r.init();
    defer r.deinit();
    // One bind fits: a vec4 on the tint, then an f32 on its second lane replaces it rather than failing.
    try r.t.bindMotion(&r.bank, try r.hold([4]f32, .{ 1, 1, 1, 1 }), r.id, bind_tint);
    const lane: motion_bind.Target = .{ .material_param = .{ .offset = bind_tint.material_param.offset + 4 } };
    try r.t.bindMotion(&r.bank, try r.hold(f32, 0.5), r.id, lane);
    try testing.expect(!r.t.motionBound(r.id, bind_tint));
    try testing.expect(r.t.motionBound(r.id, lane));
    try testing.expectEqual(@as(usize, 1), r.t.bind_len);
    _ = r.bank.step(0.1, 0.1);
    _ = r.t.applyMotions();
    try testing.expectEqual(@as(f32, 0.5), r.read(&r.t, bind_tint)[1]);
    // A parameter beside it does not overlap: the capacity of one refuses it.
    try testing.expectError(error.BindingCapacity, r.t.bindMotion(&r.bank, try r.hold(f32, 2), r.id, bind_width));
}

test "reduced motion ends material binds: an endless sheen sweep goes back to rest, a finite one completes" {
    var r: BindRig = undefined;
    try r.init();
    defer r.deinit();
    try r.t.reserveMotionBinds(2);
    const Spec = motion_bind.motion_module.motions.Spec;
    // A sheen that sweeps for ever, on the width (0.25 in the screen file), and a finite fade on the tint.
    const sweep = try r.bank.start(Spec.tween(f32, 0, 1, .{ .duration = 1, .ease = .linear, .loops = .infinite }));
    try r.t.bindMotion(&r.bank, sweep, r.id, bind_width);
    const fade = try r.bank.start(Spec.tween([4]f32, .{ 0, 0, 0, 0 }, .{ 1, 1, 1, 1 }, .{ .duration = 2, .ease = .linear }));
    try r.t.bindMotion(&r.bank, fade, r.id, bind_tint);
    _ = r.bank.step(0.5, 0.5);
    _ = r.t.applyMotions();
    try testing.expectApproxEqAbs(@as(f32, 0.5), r.read(&r.t, bind_width)[0], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0.25), r.read(&r.t, bind_tint)[3], 1e-5);
    r.t.setReducedMotion(true);
    _ = r.t.applyMotions();
    try testing.expectEqual(@as(f32, 0.25), r.read(&r.t, bind_width)[0]);
    try testing.expectEqual([4]f32{ 1, 1, 1, 1 }, r.read(&r.t, bind_tint));
    try testing.expect(!r.t.motionBound(r.id, bind_width));
    try testing.expect(!r.t.motionBound(r.id, bind_tint));
}

test "a clip stopped with restore leaves a parameter a bind took from it" {
    var r: BindRig = undefined;
    try r.init();
    defer r.deinit();
    const pulse = try clip.play(&r.t, clipNamed(&r.t, "pulse"), .{});
    clip.step(&r.t, 0.5);
    try r.t.bindMotion(&r.bank, try r.hold(f32, 3), r.id, bind_width);
    _ = r.bank.step(0.1, 0.1);
    _ = r.t.applyMotions();
    try testing.expect(clip.stop(&r.t, pulse, true));
    try testing.expectEqual(@as(f32, 3), r.read(&r.t, bind_width)[0]);
    try testing.expect(r.t.motionBound(r.id, bind_width));
}

test "a bind takes a parameter off a then chain's restore list" {
    var r: BindRig = undefined;
    try r.init();
    defer r.deinit();
    const chain = try clip.play(&r.t, clipNamed(&r.t, "first"), .{});
    // Past the first clip: the width is on the chain's restore list while the second clip plays the tint.
    clip.step(&r.t, 0.75);
    try testing.expectEqual(@as(f32, 1), r.read(&r.t, bind_width)[0]);
    try r.t.bindMotion(&r.bank, try r.hold(f32, 3), r.id, bind_width);
    _ = r.bank.step(0.1, 0.1);
    _ = r.t.applyMotions();
    // The stop restores the tint the chain still owns, and leaves the width with the bind.
    try testing.expect(clip.stop(&r.t, chain, true));
    try testing.expectEqual(@as(f32, 3), r.read(&r.t, bind_width)[0]);
    try testing.expectEqual(@as(f32, 0), r.read(&r.t, bind_tint)[3]);
}

test "over a hot reload, an adopted material bind beats the carried clip on its parameter" {
    var r: BindRig = undefined;
    try r.init();
    defer r.deinit();
    _ = try clip.play(&r.t, clipNamed(&r.t, "pulse"), .{});
    clip.step(&r.t, 0.25);
    try r.t.bindMotion(&r.bank, try r.hold(f32, 3), r.id, bind_width);
    var carried: [4]clip.Carried = undefined;
    var released: [8]clip.Released = undefined;
    const taken = clip.takeForReload(&r.t, &carried, &released);
    try testing.expectEqual(@as(usize, 1), taken.carried);
    var fresh = try tree.Tree.init(testing.allocator, r.b.model.?, "Hud", null);
    defer fresh.deinit();
    try fresh.reserveMotionBinds(1);
    // Carried without its record of what the bind took, the clip claims the width again; the adopted bind takes it back.
    var c = carried[0];
    c.released = &.{};
    try testing.expect(clip.carryTo(&fresh, c, 0));
    const b = r.t.binds[0];
    r.t.bind_len = 0;
    try testing.expect(fresh.adoptBind(b, fresh.find("B").?));
    clip.step(&fresh, 0.25);
    _ = r.bank.step(0.1, 0.1);
    _ = fresh.applyMotions();
    try testing.expectEqual(@as(f32, 3), r.read(&fresh, bind_width)[0]);
    clip.step(&fresh, 0.25);
    try testing.expectEqual(@as(f32, 3), r.read(&fresh, bind_width)[0]);
}

fn expectRejected(m: uib.Model) !void {
    const bytes = try uib.write(testing.allocator, m);
    defer testing.allocator.free(bytes);
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    try testing.expectError(error.BadUiBinary, uib.read(testing.allocator, scratch.allocator(), bytes));
}

test "the reader rejects forged material records" {
    var b = try bakeSource(good);
    defer b.deinit();
    const model = b.model.?;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    {
        var forged = model;
        const nodes = try a.dupe(uib.Node, model.nodes);
        nodes[1].material = 7;
        forged.nodes = nodes;
        try expectRejected(forged);
    }
    {
        var forged = model;
        const materials = try a.dupe(uib.Material, model.materials);
        materials[0].time = 46;
        forged.materials = materials;
        try expectRejected(forged);
    }
    // Offsets near the top of u32 must not wrap past the size check.
    for ([_]bool{ false, true }) |time| {
        var forged = model;
        const materials = try a.dupe(uib.Material, model.materials);
        if (time) materials[0].time = 0xFFFF_FFFC else materials[0].node_size = 0xFFFF_FFFC;
        forged.materials = materials;
        try expectRejected(forged);
    }
    {
        // A material on a node with nothing to draw it on, which the bake refuses.
        var forged = model;
        const nodes = try a.dupe(uib.Node, model.nodes);
        nodes[0].material = 0;
        forged.nodes = nodes;
        try expectRejected(forged);
    }
    {
        var forged = model;
        const tracks = try a.dupe(uib.Track, model.tracks);
        // Past the 48 bytes the shine shader uses.
        tracks[0].param = uib.materialParam(48, 1);
        forged.tracks = tracks;
        try expectRejected(forged);
        // Not on a word: the writer cannot tell the track's lanes, so it refuses the model (and a reader the bytes).
        tracks[0].param = uib.materialParam(62, 1);
        try testing.expectError(error.InvalidModel, uib.write(testing.allocator, forged));
    }
    {
        // A material track on a node with no material.
        var forged = model;
        const tracks = try a.dupe(uib.Track, model.tracks);
        tracks[2].node = 4;
        forged.tracks = tracks;
        try expectRejected(forged);
    }
}
