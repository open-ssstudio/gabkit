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
