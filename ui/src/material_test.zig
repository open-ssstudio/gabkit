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
const material_layout = @import("material_layout.zig");
const node_material = @import("node_material.zig");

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

const Baked = struct {
    arena: std.heap.ArenaAllocator,
    diag: zon.Diagnostics,
    model: ?uib.Model,

    fn deinit(b: *Baked) void {
        b.arena.deinit();
    }
};

fn bakeSource(source: [:0]const u8) !Baked {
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
    const inputs = try out.arena.allocator().alloc(bake.Input, 1);
    inputs[0] = .{ .path = "Hud.ui.zon", .document = zon.parse(gpa, "Hud.ui.zon", source, &out.diag) catch |err| switch (err) {
        error.ParseZon => return out,
        else => return err,
    } };
    out.model = bake.buildWithMaterials(gpa, &out.diag, io, tmp.dir, inputs, palette, .{}, null, &.{sheen}) catch |err| switch (err) {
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
        .{ ".{ .name = \"N\", .material = \"shine\" }", "a material draws a sprite: the node needs .sprite" },
        .{ ".{ .name = \"N\", .sprite = .{ .tex = \"sheet.png\" }, .material = \"gone\" }", "no material 'gone'" },
        .{ ".{ .name = \"N\", .sprite = .{ .tex = \"sheet.png\" }, .tile = .{}, .material = \"shine\" }", "a filled or tiled sprite cannot draw with a material" },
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
    {
        var forged = model;
        const tracks = try a.dupe(uib.Track, model.tracks);
        tracks[0].param = uib.materialParam(62, 1);
        forged.tracks = tracks;
        try expectRejected(forged);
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
