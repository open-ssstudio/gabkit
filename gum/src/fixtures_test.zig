//! Layout and draw-list fixtures: one small tree per Gum rule (expected values worked out from the Gum source, see
//! layout.zig / emit.zig). The data comes from `layout.Fixture`.

const std = @import("std");
const data = @import("data.zig");
const tree = @import("tree.zig");
const layout = @import("layout.zig");
const emit = @import("emit.zig");
const draw = @import("draw.zig");

const Fixture = layout.Fixture;
const Spec = Fixture.Spec;
const Tree = tree.Tree;

fn vf(v: f32) data.Value {
    return .{ .float = v };
}
fn vi(v: i32) data.Value {
    return .{ .int = v };
}
fn vs(v: []const u8) data.Value {
    return .{ .str = v };
}
fn vb(v: bool) data.Value {
    return .{ .boolean = v };
}

fn run(fx: *Fixture, specs: []const Spec) !*Tree {
    try fx.build(specs);
    const t = try Tree.init(std.testing.allocator, &fx.d, "S");
    errdefer t.deinit();
    try layout.layout(t, 540, 960);
    return t;
}

fn expectSize(t: *Tree, name: []const u8, w: f32, h: f32) !void {
    const n = t.find(name).?;
    try std.testing.expectApproxEqAbs(w, n.w, 0.001);
    try std.testing.expectApproxEqAbs(h, n.h, 0.001);
}

test "text auto-size uses BMFont metrics and line height multiplier" {
    var fx = Fixture.init(std.testing.allocator);
    defer fx.deinit();
    const t = try run(&fx, &.{
        // "AB": advance 6 + (width 5 + xoffset 0) = 11 wide, one line of height 12
        .{ .name = "T1", .base = Fixture.text, .vars = &.{ .{ "Text", vs("AB") }, .{ "WidthUnits", vi(4) }, .{ "HeightUnits", vi(4) }, .{ "Width", vf(0) }, .{ "Height", vf(0) } } },
        // multiplier 0.5: (int)(12 * 0.5 + 0.5) = 6
        .{ .name = "T2", .base = Fixture.text, .vars = &.{ .{ "Text", vs("AB") }, .{ "WidthUnits", vi(4) }, .{ "HeightUnits", vi(4) }, .{ "Width", vf(2) }, .{ "Height", vf(0) }, .{ "LineHeightMultiplier", vf(0.5) } } },
    });
    defer t.deinit();
    try expectSize(t, "T1", 11, 12);
    try expectSize(t, "T2", 13, 6);
}

test "text wraps at the node width and the height follows the line count" {
    var fx = Fixture.init(std.testing.allocator);
    defer fx.deinit();
    const t = try run(&fx, &.{
        // each word is 17 wide; the second does not fit in 20
        .{ .name = "W", .base = Fixture.text, .vars = &.{ .{ "Text", vs("AAA AAA") }, .{ "Width", vf(20) }, .{ "HeightUnits", vi(4) }, .{ "Height", vf(0) } } },
        .{ .name = "Wide", .base = Fixture.text, .vars = &.{ .{ "Text", vs("AAA AAA") }, .{ "Width", vf(200) }, .{ "HeightUnits", vi(4) }, .{ "Height", vf(0) } } },
    });
    defer t.deinit();
    try expectSize(t, "W", 20, 24);
    try expectSize(t, "Wide", 200, 12);
}

test "sprite and nine slice sizes from texture, aspect ratio and custom rectangles" {
    var fx = Fixture.init(std.testing.allocator);
    defer fx.deinit();
    const t = try run(&fx, &.{
        .{ .name = "Whole", .base = Fixture.sprite, .vars = &.{.{ "SourceFile", vs("Kit/t.png") }} },
        .{ .name = "Half", .base = Fixture.sprite, .vars = &.{ .{ "SourceFile", vs("Kit/t.png") }, .{ "Width", vf(50) }, .{ "Height", vf(50) } } },
        .{ .name = "Aspect", .base = Fixture.sprite, .vars = &.{ .{ "SourceFile", vs("Kit/t.png") }, .{ "HeightUnits", vi(0) }, .{ "Height", vf(16) }, .{ "WidthUnits", vi(6) }, .{ "Width", vf(100) } } },
        .{ .name = "AspectH", .base = Fixture.sprite, .vars = &.{ .{ "SourceFile", vs("Kit/t.png") }, .{ "WidthUnits", vi(0) }, .{ "Width", vf(128) }, .{ "HeightUnits", vi(6) }, .{ "Height", vf(100) } } },
        .{ .name = "Custom", .base = Fixture.sprite, .vars = &.{ .{ "SourceFile", vs("Kit/t.png") }, .{ "TextureAddress", vi(1) }, .{ "TextureLeft", vi(4) }, .{ "TextureTop", vi(2) }, .{ "TextureWidth", vi(16) }, .{ "TextureHeight", vi(8) } } },
        .{ .name = "NoTexture", .base = Fixture.sprite },
    });
    defer t.deinit();
    try expectSize(t, "Whole", 64, 32);
    try expectSize(t, "Half", 32, 16);
    try expectSize(t, "Aspect", 32, 16);
    try expectSize(t, "AspectH", 128, 64);
    try expectSize(t, "Custom", 16, 8);
    try expectSize(t, "NoTexture", 64, 64);
}

test "relative to max of parent or children" {
    var fx = Fixture.init(std.testing.allocator);
    defer fx.deinit();
    const t = try run(&fx, &.{
        .{ .name = "Big", .vars = &.{ .{ "WidthUnits", vi(10) }, .{ "Width", vf(0) }, .{ "Height", vf(10) } } },
        .{ .name = "Wide", .parent = "Big", .vars = &.{ .{ "Width", vf(700) }, .{ "Height", vf(10) } } },
        .{ .name = "Small", .vars = &.{ .{ "WidthUnits", vi(10) }, .{ "Width", vf(0) }, .{ "Y", vf(20) }, .{ "Height", vf(10) } } },
        .{ .name = "Narrow", .parent = "Small", .vars = &.{ .{ "Width", vf(100) }, .{ "Height", vf(10) } } },
    });
    defer t.deinit();
    try expectSize(t, "Big", 700, 10);
    try expectSize(t, "Small", 540, 10);
}

test "relative to children ignores children that depend on the parent" {
    var fx = Fixture.init(std.testing.allocator);
    defer fx.deinit();
    const t = try run(&fx, &.{
        .{ .name = "Box", .vars = &.{ .{ "WidthUnits", vi(4) }, .{ "Width", vf(10) }, .{ "HeightUnits", vi(4) }, .{ "Height", vf(0) } } },
        .{ .name = "Fixed", .parent = "Box", .vars = &.{ .{ "X", vf(5) }, .{ "Width", vf(30) }, .{ "Height", vf(20) } } },
        .{ .name = "Fill", .parent = "Box", .vars = &.{ .{ "WidthUnits", vi(1) }, .{ "Width", vf(100) }, .{ "HeightUnits", vi(1) }, .{ "Height", vf(100) } } },
    });
    defer t.deinit();
    // width: 5 + 30 + 10 padding; the percentage child is sized afterwards from the result
    try expectSize(t, "Box", 45, 20);
    try expectSize(t, "Fill", 45, 20);
}

test "stack: middle units on the first child replace the stack offset, later children are forced to pixels" {
    var fx = Fixture.init(std.testing.allocator);
    defer fx.deinit();
    const t = try run(&fx, &.{
        .{ .name = "Col", .vars = &.{ .{ "ChildrenLayout", vi(1) }, .{ "StackSpacing", vf(3) }, .{ "Width", vf(100) }, .{ "Height", vf(100) } } },
        .{ .name = "A", .parent = "Col", .vars = &.{ .{ "Width", vf(10) }, .{ "Height", vf(10) }, .{ "XUnits", vi(6) }, .{ "XOrigin", vi(1) } } },
        .{ .name = "B", .parent = "Col", .vars = &.{ .{ "Width", vf(10) }, .{ "Height", vf(10) }, .{ "XUnits", vi(6) }, .{ "XOrigin", vi(1) } } },
    });
    defer t.deinit();
    const a = t.find("A").?;
    const b = t.find("B").?;
    try std.testing.expectEqual(@as(f32, 45), a.x);
    try std.testing.expectEqual(@as(f32, 0), a.y);
    try std.testing.expectEqual(@as(f32, 13), b.y);
    try std.testing.expectEqual(@as(f32, 45), b.x);
}

test "visibility hides a subtree and IgnoredByParentSize skips a child" {
    var fx = Fixture.init(std.testing.allocator);
    defer fx.deinit();
    const t = try run(&fx, &.{
        .{ .name = "Box", .vars = &.{ .{ "WidthUnits", vi(4) }, .{ "Width", vf(0) }, .{ "Height", vf(10) } } },
        .{ .name = "In", .parent = "Box", .vars = &.{ .{ "Width", vf(20) }, .{ "Height", vf(10) } } },
        .{ .name = "Ignored", .parent = "Box", .vars = &.{ .{ "Width", vf(500) }, .{ "Height", vf(10) }, .{ "IgnoredByParentSize", vb(true) } } },
        .{ .name = "Gone", .parent = "Box", .vars = &.{ .{ "Width", vf(900) }, .{ "Height", vf(10) }, .{ "Visible", vb(false) } } },
    });
    defer t.deinit();
    try expectSize(t, "Box", 20, 10);
}

fn cmds(t: *Tree, arena: std.mem.Allocator) !draw.CommandList {
    return emit.emit(t, arena);
}

test "emit: sprite source rectangles, clipping, visibility and tint" {
    var fx = Fixture.init(std.testing.allocator);
    defer fx.deinit();
    const t = try run(&fx, &.{
        .{ .name = "Clip", .vars = &.{ .{ "ClipsChildren", vb(true) }, .{ "X", vf(10) }, .{ "Y", vf(20) }, .{ "Width", vf(50) }, .{ "Height", vf(40) } } },
        .{ .name = "Custom", .parent = "Clip", .base = Fixture.sprite, .vars = &.{ .{ "SourceFile", vs("Kit/t.png") }, .{ "TextureAddress", vi(1) }, .{ "TextureLeft", vi(4) }, .{ "TextureTop", vi(2) }, .{ "TextureWidth", vi(16) }, .{ "TextureHeight", vi(8) }, .{ "X", vf(5) }, .{ "Red", vi(10) }, .{ "Alpha", vi(200) } } },
        .{ .name = "Hidden", .parent = "Clip", .base = Fixture.sprite, .vars = &.{ .{ "SourceFile", vs("Kit/t.png") }, .{ "Visible", vb(false) } } },
        .{ .name = "Whole", .base = Fixture.sprite, .vars = &.{ .{ "SourceFile", vs("Kit/n.png") }, .{ "Y", vf(100) } } },
    });
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const l = try cmds(t, arena.allocator());
    try std.testing.expectEqual(@as(usize, 4), l.commands.len);
    try std.testing.expectEqual(draw.Rect{ .x = 10, .y = 20, .w = 50, .h = 40 }, l.commands[0].scissor_push);
    const q = l.commands[1].quad;
    try std.testing.expectEqual(draw.Rect{ .x = 4, .y = 2, .w = 16, .h = 8 }, q.src);
    try std.testing.expectEqual(draw.Rect{ .x = 15, .y = 20, .w = 16, .h = 8 }, q.dst);
    try std.testing.expectEqual(draw.Color{ .r = 10, .g = 255, .b = 255, .a = 200 }, q.tint);
    try std.testing.expect(l.commands[2] == .scissor_pop);
    const q2 = l.commands[3].quad;
    try std.testing.expectEqualStrings("Kit/t.png", l.textures[q.texture]);
    try std.testing.expectEqualStrings("Kit/n.png", l.textures[q2.texture]);
    try std.testing.expectEqual(draw.Rect{ .x = 0, .y = 0, .w = 48, .h = 48 }, q2.src);
    // command ranges: a clipping node owns its push and pop, a hidden node is empty, siblings tile the list
    const clip = t.find("Clip").?;
    try std.testing.expectEqual(@as(u32, 0), clip.cmd_begin);
    try std.testing.expectEqual(@as(u32, 3), clip.cmd_end);
    const hidden = t.find("Hidden").?;
    try std.testing.expectEqual(hidden.cmd_begin, hidden.cmd_end);
    const whole = t.find("Whole").?;
    try std.testing.expectEqual(@as(u32, 3), whole.cmd_begin);
    try std.testing.expectEqual(@as(u32, 4), whole.cmd_end);
    try std.testing.expectEqual(@as(u32, 4), t.root.cmd_end);
}

test "emit: nine slice border, border scale and center-only frame" {
    var fx = Fixture.init(std.testing.allocator);
    defer fx.deinit();
    const t = try run(&fx, &.{
        .{ .name = "Auto", .base = Fixture.nine_slice, .vars = &.{ .{ "SourceFile", vs("Kit/n.png") }, .{ "BorderScale", vf(0.5) }, .{ "Width", vf(100) }, .{ "Height", vf(40) } } },
        .{ .name = "Custom", .base = Fixture.nine_slice, .vars = &.{ .{ "SourceFile", vs("Kit/n.png") }, .{ "CustomFrameTextureCoordinateWidth", vf(12) }, .{ "Width", vf(100) }, .{ "Height", vf(40) }, .{ "Y", vf(50) } } },
        .{ .name = "Center", .base = Fixture.nine_slice, .vars = &.{ .{ "SourceFile", vs("Kit/n.png") }, .{ "CustomFrameTextureCoordinateWidth", vf(0) }, .{ "Width", vf(100) }, .{ "Height", vf(40) }, .{ "Y", vf(100) } } },
    });
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const l = try cmds(t, arena.allocator());
    try std.testing.expectEqual(@as(usize, 3), l.commands.len);
    // no custom frame width: (48 + 1) / 3 = 16 texels, drawn at half size
    try std.testing.expectEqual(@as(f32, 16), l.commands[0].nine_slice.border);
    try std.testing.expectEqual(@as(f32, 8), l.commands[0].nine_slice.dst_border);
    try std.testing.expectEqual(@as(f32, 12), l.commands[1].nine_slice.border);
    try std.testing.expectEqual(@as(f32, 12), l.commands[1].nine_slice.dst_border);
    // CustomFrameTextureCoordinateWidth <= 0 draws the whole texture as one quad
    try std.testing.expect(l.commands[2] == .quad);
}

test "emit: glyph quads follow the BMFont offsets and pixel snapping" {
    var fx = Fixture.init(std.testing.allocator);
    defer fx.deinit();
    const t = try run(&fx, &.{
        .{ .name = "T", .base = Fixture.text, .vars = &.{ .{ "Text", vs("AB C") }, .{ "X", vf(10.4) }, .{ "Y", vf(20.6) }, .{ "WidthUnits", vi(4) }, .{ "Width", vf(0) }, .{ "HeightUnits", vi(4) }, .{ "Height", vf(0) }, .{ "Green", vi(30) } } },
    });
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const l = try cmds(t, arena.allocator());
    // A, B and C are drawn; the spaces are not
    try std.testing.expectEqual(@as(usize, 3), l.commands.len);
    const a = l.commands[0].quad;
    try std.testing.expectEqual(draw.Rect{ .x = 0, .y = 0, .w = 5, .h = 8 }, a.src);
    // x: origin 10.4 rounds to 10; y: origin 20.6 rounds to 21 plus yoffset 2
    try std.testing.expectEqual(@as(f32, 10), a.dst.x);
    try std.testing.expectEqual(@as(f32, 23), a.dst.y);
    try std.testing.expectEqual(@as(u8, 30), a.tint.g);
    try std.testing.expectEqual(@as(f32, 16), l.commands[1].quad.dst.x);
    try std.testing.expectEqual(@as(f32, 10 + 18), l.commands[2].quad.dst.x);
}

test "text alignment inside a fixed box" {
    var fx = Fixture.init(std.testing.allocator);
    defer fx.deinit();
    const t = try run(&fx, &.{
        .{ .name = "R", .base = Fixture.text, .vars = &.{ .{ "Text", vs("A") }, .{ "Width", vf(100) }, .{ "Height", vf(40) }, .{ "HorizontalAlignment", vi(2) }, .{ "VerticalAlignment", vi(1) } } },
    });
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const l = try cmds(t, arena.allocator());
    try std.testing.expectEqual(@as(usize, 1), l.commands.len);
    const q = l.commands[0].quad;
    // block is 5 x 12: right aligned at 95, centered at (40 - 12) / 2 = 14, glyph yoffset 2
    try std.testing.expectEqual(@as(f32, 95), q.dst.x);
    try std.testing.expectEqual(@as(f32, 16), q.dst.y);
}

/// Runs read -> instantiate -> layout -> emit on baked bytes; every failure must be an error, never a panic.
fn exercise(bytes: []const u8) void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const d = data.read(arena_state.allocator(), bytes) catch return;
    for (d.elements) |el| {
        if (el.kind != .screen and el.kind != .component) continue;
        const t = Tree.init(std.testing.allocator, &d, el.name) catch continue;
        defer t.deinit();
        layout.layout(t, d.canvas_w, d.canvas_h) catch continue;
        var out = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer out.deinit();
        _ = emit.emit(t, out.allocator()) catch continue;
    }
}

test "mutated bakes never panic" {
    var fx = Fixture.init(std.testing.allocator);
    defer fx.deinit();
    try fx.build(&.{
        .{ .name = "Box", .vars = &.{ .{ "ClipsChildren", vb(true) }, .{ "ChildrenLayout", vi(1) } } },
        .{ .name = "T", .parent = "Box", .base = Fixture.text, .vars = &.{ .{ "Text", vs("AB AB AB") }, .{ "Width", vf(20) }, .{ "WidthUnits", vi(0) }, .{ "HeightUnits", vi(4) } } },
        .{ .name = "Sp", .parent = "Box", .base = Fixture.sprite, .vars = &.{ .{ "SourceFile", vs("Kit/t.png") }, .{ "TextureAddress", vi(2) }, .{ "TextureWidthScale", vf(2) }, .{ "TextureHeightScale", vf(2) } } },
        .{ .name = "N", .base = Fixture.nine_slice, .vars = &.{ .{ "SourceFile", vs("Kit/n.png") }, .{ "Y", vf(200) } } },
    });
    const bytes = try data.write(std.testing.allocator, &fx.d);
    defer std.testing.allocator.free(bytes);
    exercise(bytes);

    var prng = std.Random.DefaultPrng.init(0x6b756d);
    const rnd = prng.random();
    const copy = try std.testing.allocator.dupe(u8, bytes);
    defer std.testing.allocator.free(copy);
    for (0..3000) |_| {
        @memcpy(copy, bytes);
        for (0..1 + rnd.uintLessThan(usize, 3)) |_| copy[rnd.uintLessThan(usize, copy.len)] = rnd.int(u8);
        exercise(copy);
    }
    // truncations
    for (0..bytes.len) |n| if (n % 7 == 0) exercise(bytes[0..n]);
}

test "degenerate texture scales and sizes never panic in emit" {
    const scales = [_]f32{ 0, 1e-30, -1, std.math.inf(f32), -std.math.inf(f32), std.math.nan(f32), 1e30 };
    for (scales) |sc| {
        var fx = Fixture.init(std.testing.allocator);
        defer fx.deinit();
        const t = try run(&fx, &.{
            .{ .name = "Sp", .base = Fixture.sprite, .vars = &.{ .{ "SourceFile", vs("Kit/t.png") }, .{ "TextureAddress", vi(2) }, .{ "TextureWidthScale", vf(sc) }, .{ "TextureHeightScale", vf(sc) } } },
            .{ .name = "N", .base = Fixture.nine_slice, .vars = &.{ .{ "SourceFile", vs("Kit/n.png") }, .{ "TextureAddress", vi(2) }, .{ "TextureWidthScale", vf(sc) }, .{ "TextureHeightScale", vf(sc) }, .{ "Width", vf(sc) } } },
            .{ .name = "T", .base = Fixture.text, .vars = &.{ .{ "FontScale", vf(sc) }, .{ "LineHeightMultiplier", vf(sc) }, .{ "Width", vf(sc) } } },
        });
        defer t.deinit();
        var out = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer out.deinit();
        _ = try emit.emit(t, out.allocator());
    }
}

// ── draw list cache ──────────────────────────────────────────────────────────────────────────

test "cache: reuses the list until the tree changes, re-emits after a change and a new layout" {
    var fx = Fixture.init(std.testing.allocator);
    defer fx.deinit();
    const t = try run(&fx, &.{
        .{ .name = "A", .base = Fixture.sprite, .vars = &.{.{ "SourceFile", vs("Kit/t.png") }} },
        .{ .name = "L", .base = Fixture.text, .vars = &.{.{ "Text", vs("AB") }} },
    });
    defer t.deinit();
    var c = emit.Cache.init(std.testing.allocator);
    defer c.deinit();

    const f1 = try c.get(t);
    try std.testing.expect(f1.changed);
    try std.testing.expectEqual(@as(usize, 3), f1.list.commands.len); // sprite + 2 glyphs
    const f2 = try c.get(t);
    try std.testing.expect(!f2.changed);
    try std.testing.expectEqual(f1.list.commands.ptr, f2.list.commands.ptr);
    try std.testing.expectEqual(@as(u64, 1), c.rebuilds);

    // laying out again with nothing changed keeps the list
    try layout.layout(t, 540, 960);
    try std.testing.expect(!(try c.get(t)).changed);
    try std.testing.expect(!try layout.ensure(t, 540, 960));

    // a variable write invalidates; the new list reflects it
    try t.set(t.find("A").?, "Visible", vb(false));
    try std.testing.expect(!t.isLaidOut());
    try std.testing.expect(try layout.ensure(t, 540, 960));
    const f3 = try c.get(t);
    try std.testing.expect(f3.changed);
    try std.testing.expectEqual(@as(usize, 2), f3.list.commands.len);

    // the same edit through emit() gives the same commands
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const fresh = try emit.emit(t, arena.allocator());
    try std.testing.expectEqualSlices(draw.Command, fresh.commands, f3.list.commands);

    // a direct Node.p write needs touch()
    t.find("A").?.p.visible = true;
    t.touch();
    _ = try layout.ensure(t, 540, 960);
    try std.testing.expectEqual(@as(usize, 3), (try c.get(t)).list.commands.len);

    // a canvas resize re-emits
    _ = try layout.ensure(t, 720, 1600);
    try std.testing.expect((try c.get(t)).changed);
    try std.testing.expectEqual(@as(u64, 4), c.rebuilds);
}

test "cache: one cache following two trees re-emits on each switch" {
    var fx = Fixture.init(std.testing.allocator);
    defer fx.deinit();
    const a = try run(&fx, &.{.{ .name = "A", .base = Fixture.sprite, .vars = &.{.{ "SourceFile", vs("Kit/t.png") }} }});
    defer a.deinit();
    const b = try Tree.init(std.testing.allocator, &fx.d, "S");
    defer b.deinit();
    try b.set(b.find("A").?, "X", vf(40));
    try layout.layout(b, 540, 960);
    var c = emit.Cache.init(std.testing.allocator);
    defer c.deinit();
    const fa = try c.get(a);
    try std.testing.expectEqual(@as(f32, 0), fa.list.commands[0].quad.dst.x);
    const fb = try c.get(b);
    try std.testing.expect(fb.changed);
    try std.testing.expectEqual(@as(f32, 40), fb.list.commands[0].quad.dst.x);
    try std.testing.expect((try c.get(a)).changed);
}

// ── baker: newer standard variables, stale instance references ──────────────────────────────────

const project = @import("project.zig");
const bake = @import("bake.zig");

/// Standards as Gum 2026.11 writes them (ShaderParameters, SourceShaderFile, ColorOperation at their defaults).
fn putStandards(ms: *project.MemSource) !void {
    try ms.put("Standards/Container.gutx",
        \\<StandardElementSave xmlns:xsi="x"><Name>Container</Name><State><Name>Default</Name>
        \\<Variable Type="float" Name="Width" SetsValue="true"><Value xsi:type="xsd:float">150</Value></Variable>
        \\<Variable Type="string" Name="ShaderParameters" SetsValue="true"><Value xsi:type="xsd:string"></Value></Variable>
        \\<Variable IsFile="true" Type="string" Name="SourceShaderFile" SetsValue="true"><Value xsi:type="xsd:string"></Value></Variable>
        \\</State></StandardElementSave>
    );
    try ms.put("Standards/Text.gutx", "<StandardElementSave><Name>Text</Name><State><Name>Default</Name></State></StandardElementSave>");
    try ms.put("Standards/Sprite.gutx",
        \\<StandardElementSave xmlns:xsi="x"><Name>Sprite</Name><State><Name>Default</Name>
        \\<Variable Type="ColorOperation" Name="ColorOperation" SetsValue="true"><Value xsi:type="xsd:int">3</Value></Variable>
        \\</State></StandardElementSave>
    );
    try ms.put("Standards/NineSlice.gutx",
        \\<StandardElementSave xmlns:xsi="x"><Name>NineSlice</Name><State><Name>Default</Name>
        \\<Variable Type="ColorOperation" Name="ColorOperation" SetsValue="true"><Value xsi:type="xsd:int">3</Value></Variable>
        \\</State></StandardElementSave>
    );
}

/// One screen `S` whose instances are listed in `insts` (`<Instance .../>` markup) with the state variables `vars`.
fn bakeScreen(arena: std.mem.Allocator, ms: *project.MemSource, diag: *project.Diag, insts: []const u8, vars: []const u8) !data.Data {
    try putStandards(ms);
    try ms.put("P.gumx", "<ProjectSave><ScreenReference Name=\"S\"/></ProjectSave>");
    const body = try std.fmt.allocPrint(arena,
        \\<ScreenSave xmlns:xsi="x"><Name>S</Name><State><Name>Default</Name>{s}</State>{s}</ScreenSave>
    , .{ vars, insts });
    try ms.put("Screens/S.gusx", body);
    return bake.bake(arena, ms.source(), diag, "P.gumx", &.{});
}

fn anyContains(msgs: []const []const u8, needle: []const u8) bool {
    for (msgs) |m| if (std.mem.indexOf(u8, m, needle) != null) return true;
    return false;
}

test "baker accepts newer standard variables at their default and drops them" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var ms: project.MemSource = .{ .gpa = std.testing.allocator };
    defer ms.deinit();
    var diag: project.Diag = .{ .arena = a };
    const d = try bakeScreen(a, &ms, &diag, "<Instance Name=\"B\" BaseType=\"Container\"/><Instance Name=\"Sp\" BaseType=\"Sprite\"/>", "");
    try std.testing.expect(!diag.failed());
    try std.testing.expectEqual(@as(usize, 0), diag.warnings.items.len);
    const container = d.elements[d.findElement("Container").?];
    try std.testing.expectEqual(@as(usize, 1), container.default.vars.len); // only Width remains
    try std.testing.expectEqualStrings("Width", container.default.vars[0].name);
    try std.testing.expectEqual(@as(usize, 0), d.elements[d.findElement("Sprite").?].default.vars.len);
    // what the baker emits must survive the reader's validation and instantiate
    const bytes = try data.write(std.testing.allocator, &d);
    defer std.testing.allocator.free(bytes);
    const back = try data.read(a, bytes);
    const t = try Tree.init(std.testing.allocator, &back, "S");
    t.deinit();
}

test "baker rejects newer standard variables at a non-default value" {
    const cases = [_][]const u8{
        "<Variable Name=\"Sp.ColorOperation\" SetsValue=\"true\"><Value xsi:type=\"xsd:int\">1</Value></Variable>",
        "<Variable Name=\"B.ShaderParameters\" SetsValue=\"true\"><Value xsi:type=\"xsd:string\">a=1</Value></Variable>",
        "<Variable Name=\"B.SourceShaderFile\" SetsValue=\"true\"><Value xsi:type=\"xsd:string\">fx.fx</Value></Variable>",
    };
    const names = [_][]const u8{ "ColorOperation", "ShaderParameters", "SourceShaderFile" };
    for (cases, names) |vars, name| {
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        var ms: project.MemSource = .{ .gpa = std.testing.allocator };
        defer ms.deinit();
        var diag: project.Diag = .{ .arena = a };
        try std.testing.expectError(error.LoadFailed, bakeScreen(a, &ms, &diag, "<Instance Name=\"B\" BaseType=\"Container\"/><Instance Name=\"Sp\" BaseType=\"Sprite\"/>", vars));
        try std.testing.expect(anyContains(diag.msgs.items, name));
    }
}

test "baker skips state variables of missing instances with a warning" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var ms: project.MemSource = .{ .gpa = std.testing.allocator };
    defer ms.deinit();
    var diag: project.Diag = .{ .arena = a };
    // Gum's SetPropertyCore finds no child named Gone / Star0 and skips the variable; Width on B stays.
    const vars =
        \\<Variable Name="Gone.Visible" SetsValue="true"><Value xsi:type="xsd:boolean">false</Value></Variable>
        \\<Variable Name="B.Gone.Text" SetsValue="true"><Value xsi:type="xsd:string">x</Value></Variable>
        \\<Variable Name="B.Width" SetsValue="true"><Value xsi:type="xsd:float">20</Value></Variable>
    ;
    const d = try bakeScreen(a, &ms, &diag, "<Instance Name=\"B\" BaseType=\"Container\"/>", vars);
    try std.testing.expect(!diag.failed());
    try std.testing.expectEqual(@as(usize, 2), diag.warnings.items.len);
    try std.testing.expect(anyContains(diag.warnings.items, "unknown instance 'Gone'"));
    const s = d.elements[d.findElement("S").?];
    try std.testing.expectEqual(@as(usize, 1), s.default.vars.len);
    try std.testing.expectEqualStrings("Width", s.default.vars[0].name);
    const bytes = try data.write(std.testing.allocator, &d);
    defer std.testing.allocator.free(bytes);
    const back = try data.read(a, bytes);
    const t = try Tree.init(std.testing.allocator, &back, "S");
    defer t.deinit();
    try layout.layout(t, 100, 100);
    try expectSize(t, "B", 20, 0);
}

test "baker adds the raster sizes of a text scale for the pages that exist" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var ms: project.MemSource = .{ .gpa = std.testing.allocator };
    defer ms.deinit();
    const png = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x00\x40\x00\x00\x00\x40rest";
    const fnt =
        \\info face="T" size=10 outline=0
        \\common lineHeight=12 base=9 scaleW=64 scaleH=64 pages=1 packed=0
        \\page id=0 file="{s}_0.png"
        \\chars count=1
        \\char id=65 x=0 y=0 width=5 height=8 xoffset=0 yoffset=1 xadvance=6 page=0 chnl=15
    ;
    // sizes 10 (regular), 30 (k = 3), 20 (k = 2) exist; 40 (FontScale 2 * k = 2) and 60 (FontScale 2 * k = 3) do not
    for ([_][]const u8{ "Font10Test", "Font20Test", "Font27Test", "Font30Test" }) |name| {
        try ms.put(try std.fmt.allocPrint(a, "FontCache/{s}.fnt", .{name}), try std.fmt.allocPrint(a, fnt, .{name}));
        try ms.put(try std.fmt.allocPrint(a, "FontCache/{s}_0.png", .{name}), png);
    }
    const vars =
        \\<Variable Name="T.Font" SetsValue="true"><Value xsi:type="xsd:string">Test</Value></Variable>
        \\<Variable Name="T.FontSize" SetsValue="true"><Value xsi:type="xsd:int">10</Value></Variable>
        \\<Variable Name="T.FontScale" SetsValue="true"><Value xsi:type="xsd:float">2</Value></Variable>
    ;
    const insts = "<Instance Name=\"T\" BaseType=\"Text\"/>";
    var diag: project.Diag = .{ .arena = a };
    try putStandards(&ms);
    try ms.put("P.gumx", "<ProjectSave><ScreenReference Name=\"S\"/></ProjectSave>");
    try ms.put("Screens/S.gusx", try std.fmt.allocPrint(a,
        \\<ScreenSave xmlns:xsi="x"><Name>S</Name><State><Name>Default</Name>{s}</State>{s}</ScreenSave>
    , .{ vars, insts }));

    const plain = try bake.bakeWith(a, ms.source(), &diag, "P.gumx", .{});
    try std.testing.expect(!diag.failed());
    try std.testing.expectEqual(@as(usize, 1), plain.fonts.len);
    const scaled = try bake.bakeWith(a, ms.source(), &diag, "P.gumx", .{ .text_scales = &.{ 2, 3 } });
    try std.testing.expect(!diag.failed());
    // 10 plus the 20 (1 * 2) and 30 (1 * 3) pages that exist; 40 and 60 are absent and skipped
    try std.testing.expectEqual(@as(usize, 3), scaled.fonts.len);
    try std.testing.expect(scaled.findFont("FontCache/Font20Test.fnt") != null);
    try std.testing.expect(scaled.findFont("FontCache/Font30Test.fnt") != null);
    // k = 1.3333: FontScale 2 asks for 26.67, which has no exact page; the whole-number page 27 is baked
    const frac = try bake.bakeWith(a, ms.source(), &diag, "P.gumx", .{ .text_scales = &.{1.3333} });
    try std.testing.expect(!diag.failed());
    try std.testing.expectEqual(@as(usize, 2), frac.fonts.len);
    try std.testing.expect(frac.findFont("FontCache/Font27Test.fnt") != null);
    // --texture: a PNG no variable names joins the table; a missing one fails the bake
    try ms.put("Extra/x.png", png);
    const extra = try bake.bakeWith(a, ms.source(), &diag, "P.gumx", .{ .textures = &.{"Extra/x.png"} });
    try std.testing.expect(!diag.failed());
    var found = false;
    for (extra.textures) |tx| found = found or std.mem.eql(u8, tx.path, "Extra/x.png");
    try std.testing.expect(found);
    const opts: bake.Options = .{ .roots = &.{"S"}, .text_scales = &.{2}, .textures = &.{"Extra/x.png"} };
    var deps: bake.Dependencies = .{ .upstream = ms.source(), .arena = a };
    _ = try bake.bakeWith(a, deps.source(), &diag, "P.gumx", opts);
    const paths = [_][]const u8{
        "Extra/x.png",
        "FontCache/Font10Test.fnt",
        "FontCache/Font10Test_0.png",
        "FontCache/Font20Test.fnt",
        "FontCache/Font20Test_0.png",
        "P.gumx",
        "Screens/S.gusx",
        "Standards/Container.gutx",
        "Standards/NineSlice.gutx",
        "Standards/Sprite.gutx",
        "Standards/Text.gutx",
    };
    var lock: std.Io.Writer.Allocating = .init(a);
    try deps.write(&lock.writer, opts);
    var lines = std.mem.splitScalar(u8, lock.written(), '\n');
    try std.testing.expectEqualStrings("# gum-bake --root \"S\" --text-scale 2 --texture \"Extra/x.png\"", lines.next().?);
    for (paths) |path| {
        const input = try ms.source().read(a, path);
        const expected = try std.fmt.allocPrint(a, "{x:0>16}  {s}", .{ @import("gk_hash").XxHash3.hash(0, input), path });
        try std.testing.expectEqualStrings(expected, lines.next().?);
    }
    try std.testing.expectEqualStrings("", lines.rest());

    try ms.put("Extra/x.png", png[0 .. png.len - 1] ++ "T");
    var modified: bake.Dependencies = .{ .upstream = ms.source(), .arena = a };
    _ = try bake.bakeWith(a, modified.source(), &diag, "P.gumx", opts);
    var updated: std.Io.Writer.Allocating = .init(a);
    try modified.write(&updated.writer, opts);
    var old_lines = std.mem.splitScalar(u8, lock.written(), '\n');
    var new_lines = std.mem.splitScalar(u8, updated.written(), '\n');
    try std.testing.expectEqualStrings(old_lines.next().?, new_lines.next().?);
    try std.testing.expect(!std.mem.eql(u8, old_lines.next().?, new_lines.next().?));
    try std.testing.expectEqualStrings(old_lines.rest(), new_lines.rest());

    try std.testing.expectError(error.LoadFailed, bake.bakeWith(a, ms.source(), &diag, "P.gumx", .{ .textures = &.{"Extra/none.png"} }));
}

test "baker ignores Wrap on text and containers but not on sprites" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    {
        var ms: project.MemSource = .{ .gpa = std.testing.allocator };
        defer ms.deinit();
        var diag: project.Diag = .{ .arena = a };
        const vars = "<Variable Name=\"T.Wrap\" SetsValue=\"true\"><Value xsi:type=\"xsd:boolean\">true</Value></Variable>";
        _ = try bakeScreen(a, &ms, &diag, "<Instance Name=\"T\" BaseType=\"Text\"/>", vars);
        try std.testing.expect(!diag.failed());
    }
    {
        var ms: project.MemSource = .{ .gpa = std.testing.allocator };
        defer ms.deinit();
        var diag: project.Diag = .{ .arena = a };
        const vars = "<Variable Name=\"Sp.Wrap\" SetsValue=\"true\"><Value xsi:type=\"xsd:boolean\">true</Value></Variable>";
        try std.testing.expectError(error.LoadFailed, bakeScreen(a, &ms, &diag, "<Instance Name=\"Sp\" BaseType=\"Sprite\"/>", vars));
    }
}

test "loader keeps a screen's instances when loading nested components grows the element list" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var ms: project.MemSource = .{ .gpa = std.testing.allocator };
    defer ms.deinit();
    var diag: project.Diag = .{ .arena = a };
    try putStandards(&ms);
    var gumx: std.ArrayList(u8) = .empty;
    try gumx.appendSlice(a, "<ProjectSave><ScreenReference Name=\"S\"/>");
    var insts: std.ArrayList(u8) = .empty;
    for (0..40) |i| {
        try gumx.print(a, "<ComponentReference Name=\"C{d}\"/>", .{i});
        try insts.print(a, "<Instance Name=\"I{d}\" BaseType=\"C{d}\"/>", .{ i, i });
        try ms.put(try std.fmt.allocPrint(a, "Components/C{d}.gucx", .{i}), try std.fmt.allocPrint(a,
            \\<ComponentSave><Name>C{d}</Name><BaseType>Container</BaseType><State><Name>Default</Name></State>
            \\<Instance Name="In" BaseType="Container"/></ComponentSave>
        , .{i}));
    }
    try gumx.appendSlice(a, "</ProjectSave>");
    try ms.put("P.gumx", gumx.items);
    try ms.put("Screens/S.gusx", try std.fmt.allocPrint(a, "<ScreenSave><Name>S</Name><State><Name>Default</Name></State>{s}</ScreenSave>", .{insts.items}));
    const d = try bake.bake(a, ms.source(), &diag, "P.gumx", &.{});
    try std.testing.expectEqual(@as(usize, 40), d.elements[d.findElement("S").?].instances.len);
    try std.testing.expectEqual(@as(usize, 1), d.elements[d.findElement("C39").?].instances.len);
}

test "baker keeps state variables that target an instance inherited from the base component" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var ms: project.MemSource = .{ .gpa = std.testing.allocator };
    defer ms.deinit();
    var diag: project.Diag = .{ .arena = a };
    try putStandards(&ms);
    try ms.put("P.gumx", "<ProjectSave><ScreenReference Name=\"S\"/><ComponentReference Name=\"Base\"/><ComponentReference Name=\"Derived\"/></ProjectSave>");
    try ms.put("Components/Base.gucx",
        \\<ComponentSave><Name>Base</Name><BaseType>Container</BaseType><State><Name>Default</Name></State>
        \\<Instance Name="Bottom" BaseType="Container"/></ComponentSave>
    );
    // Derived does not list Bottom again; its state still hides it and re-parents it under its own Face.
    try ms.put("Components/Derived.gucx",
        \\<ComponentSave xmlns:xsi="x"><Name>Derived</Name><BaseType>Base</BaseType><State><Name>Default</Name>
        \\<Variable Name="Bottom.Visible" SetsValue="true"><Value xsi:type="xsd:boolean">false</Value></Variable>
        \\<Variable Type="string" Name="Bottom.Parent" SetsValue="true"><Value xsi:type="xsd:string">Face</Value></Variable>
        \\</State><Instance Name="Face" BaseType="Container"/></ComponentSave>
    );
    try ms.put("Screens/S.gusx", "<ScreenSave><Name>S</Name><State><Name>Default</Name></State><Instance Name=\"D\" BaseType=\"Derived\"/></ScreenSave>");
    const d = try bake.bake(a, ms.source(), &diag, "P.gumx", &.{});
    try std.testing.expect(!diag.failed());
    try std.testing.expectEqual(@as(usize, 0), diag.warnings.items.len);
    const t = try Tree.init(std.testing.allocator, &d, "S");
    defer t.deinit();
    const bottom = t.find("D.Bottom").?;
    try std.testing.expect(!bottom.p.visible);
    try std.testing.expectEqual(t.find("D.Face").?, bottom.parent.?);
}

test "paint transform patches the node and subtree without laying out" {
    var fx = Fixture.init(std.testing.allocator);
    defer fx.deinit();
    const t = try run(&fx, &.{
        .{ .name = "Clip", .vars = &.{ .{ "ClipsChildren", vb(true) }, .{ "X", vf(10) }, .{ "Y", vf(20) }, .{ "Width", vf(40) }, .{ "Height", vf(30) } } },
        .{ .name = "Sprite", .parent = "Clip", .base = Fixture.sprite, .vars = &.{ .{ "SourceFile", vs("Kit/t.png") }, .{ "X", vf(4) }, .{ "Y", vf(6) }, .{ "WidthUnits", vi(0) }, .{ "HeightUnits", vi(0) }, .{ "Width", vf(8) }, .{ "Height", vf(4) } } },
        .{ .name = "Glyph", .parent = "Clip", .base = Fixture.text, .vars = &.{ .{ "Text", vs("A") }, .{ "Width", vf(30) }, .{ "Height", vf(20) } } },
        .{ .name = "Slice", .parent = "Clip", .base = Fixture.nine_slice, .vars = &.{ .{ "SourceFile", vs("Kit/n.png") }, .{ "Width", vf(20) }, .{ "Height", vf(16) } } },
    });
    defer t.deinit();
    var cache = emit.Cache.init(std.testing.allocator);
    defer cache.deinit();
    const first = try cache.get(t);
    const clip = t.find("Clip").?;
    const sprite = t.find("Sprite").?;
    const glyph = t.find("Glyph").?;
    const slice = t.find("Slice").?;
    const before_sprite = first.list.commands[sprite.cmd_begin].quad;
    const before_glyph = first.list.commands[glyph.cmd_begin].quad;
    const before_slice = first.list.commands[slice.cmd_begin].nine_slice;
    const begin = clip.cmd_begin;
    const end = clip.cmd_end;
    const rev = t.rev;
    try t.setPaintTransform(clip, .{});
    try std.testing.expectError(error.InvalidArgument, t.setPaintTransform(clip, .{ .sy = 0 }));
    try std.testing.expectError(error.InvalidArgument, t.setPaintTransform(clip, .{ .sx = -1 }));
    try std.testing.expectError(error.InvalidArgument, t.setPaintTransform(clip, .{ .px = std.math.inf(f32) }));
    try std.testing.expectError(error.InvalidArgument, t.setPaintTransform(clip, .{ .dy = std.math.nan(f32) }));
    try std.testing.expectEqual(rev, t.rev);
    try std.testing.expect(!(try cache.get(t)).changed);

    try t.setPaintTransform(clip, .{ .sx = 2, .sy = 2, .dx = 3, .dy = -2 });
    try std.testing.expect(!(try layout.ensure(t, 540, 960)));
    const centered = try cache.get(t);
    try std.testing.expectEqual(emit.Cache.Span{ .begin = begin, .end = end - 1 }, centered.patched.?);
    try std.testing.expectEqual(draw.Rect{ .x = -7, .y = 3, .w = 80, .h = 60 }, centered.list.commands[begin].scissor_push);
    try std.testing.expectEqual(draw.Rect{ .x = 1, .y = 15, .w = 16, .h = 8 }, centered.list.commands[sprite.cmd_begin].quad.dst);
    try std.testing.expectEqual(draw.Rect{ .x = before_glyph.dst.x * 2 - 27, .y = before_glyph.dst.y * 2 - 37, .w = 10, .h = 16 }, centered.list.commands[glyph.cmd_begin].quad.dst);
    try std.testing.expectEqual(@as(f32, 2), centered.list.commands[glyph.cmd_begin].quad.glyph_scale);
    try std.testing.expectEqual(before_slice.dst_border * 2, centered.list.commands[slice.cmd_begin].nine_slice.dst_border);

    try t.setPaintTransform(sprite, .{ .sx = 3, .sy = 0.5, .px = 1, .py = 0, .dx = 2 });
    try t.setPaintTransform(glyph, .{ .sx = 1.5, .sy = 0.5, .px = 0, .py = 0 });
    try t.setPaintTransform(slice, .{ .sx = 0.5, .sy = 1.5, .px = 0, .py = 1 });
    const nested = try cache.get(t);
    try std.testing.expectEqual(draw.Rect{ .x = -27, .y = 15, .w = 48, .h = 4 }, nested.list.commands[sprite.cmd_begin].quad.dst);
    try std.testing.expectEqual(@as(f32, 15), nested.list.commands[glyph.cmd_begin].quad.dst.w);
    try std.testing.expectEqual(@as(f32, 8), nested.list.commands[glyph.cmd_begin].quad.dst.h);
    try std.testing.expectEqual(@as(f32, 1), nested.list.commands[glyph.cmd_begin].quad.glyph_scale);
    try std.testing.expectEqual(before_slice.dst_border, nested.list.commands[slice.cmd_begin].nine_slice.dst_border);
    try std.testing.expectEqual(begin, clip.cmd_begin);
    try std.testing.expectEqual(end, clip.cmd_end);
    try std.testing.expectEqual(before_sprite.dst.x, layout.absolutePos(sprite).x);
    try std.testing.expectEqual(before_sprite.dst.w, sprite.w);

    try t.setPaintTransform(clip, .{});
    try t.setPaintTransform(slice, .{});
    try t.setPaintTransform(glyph, .{});
    try t.setPaintTransform(sprite, .{ .sx = 0x1p60, .px = 0 });
    const large = try cache.get(t);
    try std.testing.expectEqual(before_sprite.dst.x, large.list.commands[sprite.cmd_begin].quad.dst.x);
    try std.testing.expectEqual(before_sprite.dst.w * 0x1p60, large.list.commands[sprite.cmd_begin].quad.dst.w);
    try t.setPaintTransform(sprite, .{});
    const reset = try cache.get(t);
    try std.testing.expectEqual(before_sprite, reset.list.commands[sprite.cmd_begin].quad);
    try std.testing.expectEqual(before_glyph, reset.list.commands[glyph.cmd_begin].quad);
    try std.testing.expectEqual(before_slice, reset.list.commands[slice.cmd_begin].nine_slice);
}
