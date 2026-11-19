//! Change detection in `Tree` setters: only a write that changes a value bumps the revision, so a host can set the
//! same values every frame and keep the layout and the draw list cache.

const std = @import("std");
const data = @import("data.zig");
const tree = @import("tree.zig");
const layout = @import("layout.zig");
const emit = @import("emit.zig");

const Fixture = layout.Fixture;

fn build(fx: *Fixture) !*tree.Tree {
    try fx.build(&.{
        .{ .name = "A", .base = Fixture.sprite, .vars = &.{.{ "SourceFile", data.Value{ .str = "Kit/t.png" } }} },
        .{ .name = "L", .base = Fixture.text, .vars = &.{.{ "Text", data.Value{ .str = "AB" } }} },
    });
    const t = try tree.Tree.init(std.testing.allocator, &fx.d, "S");
    errdefer t.deinit();
    try layout.layout(t, 540, 960);
    return t;
}

test "tree: setting an unchanged value keeps the revision and the cached draw list" {
    var fx = Fixture.init(std.testing.allocator);
    defer fx.deinit();
    const t = try build(&fx);
    defer t.deinit();
    var c = emit.Cache.init(std.testing.allocator);
    defer c.deinit();
    _ = try c.get(t);

    const a = t.find("A").?;
    const l = t.find("L").?;
    const rev = t.rev;
    try t.set(a, "Visible", .{ .boolean = true });
    try t.set(a, "X", .{ .float = a.p.x });
    try t.set(a, "SourceFile", .{ .str = "Kit/t.png" });
    var buf = "AB".*; // a host buffer, not the baked string
    try t.setString(l, "Text", &buf);
    try t.setEnabled(a, true);
    try std.testing.expectEqual(rev, t.rev);
    try std.testing.expect(t.isLaidOut());
    try std.testing.expect(!(try c.get(t)).changed);

    try t.set(a, "Visible", .{ .boolean = false });
    try std.testing.expect(t.rev != rev);
}

test "tree: host text is copied, and its storage is reused while it fits" {
    var fx = Fixture.init(std.testing.allocator);
    defer fx.deinit();
    const t = try build(&fx);
    defer t.deinit();
    const l = t.find("L").?;

    var buf = "ABAB".*;
    try t.setString(l, "Text", &buf);
    buf = "ZZZZ".*; // the caller's buffer is read during the call only
    try std.testing.expectEqualStrings("ABAB", l.p.text);
    const storage = l.text_buf.ptr;
    try t.setString(l, "Text", "BA");
    try t.setString(l, "Text", "AAB");
    try std.testing.expectEqualStrings("AAB", l.p.text);
    try std.testing.expectEqual(storage, l.text_buf.ptr);
}

test "tree: revisions of two trees never collide" {
    var fx = Fixture.init(std.testing.allocator);
    defer fx.deinit();
    const t1 = try build(&fx);
    defer t1.deinit();
    const t2 = try tree.Tree.init(std.testing.allocator, &fx.d, "S");
    defer t2.deinit();
    try std.testing.expect(t1.rev >> 32 != t2.rev >> 32);
    const before = t1.rev;
    t1.touch();
    try std.testing.expectEqual(before + 1, t1.rev);
}

test "tree: a derived component gets its base's instances first, and its states can reach them" {
    const D = struct {
        const no_vars = [_]data.Var{};
        const base_insts = [_]data.Instance{ .{ .name = "Bottom", .base = 0 }, .{ .name = "Face", .base = 0 } };
        // the derived file lists `Face` again (DefinedByBase style) and adds `Price`
        const derived_insts = [_]data.Instance{ .{ .name = "Face", .base = 0 }, .{ .name = "Price", .base = 0 } };
        const derived_vars = [_]data.Var{.{ .inst = "Bottom", .name = "Parent", .prop = null, .value = .{ .str = "Face" } }};
        const screen_insts = [_]data.Instance{.{ .name = "P", .base = 2 }};
        const elements = [_]data.Element{
            .{ .name = "Container", .kind = .container, .default = .{ .vars = &no_vars } },
            .{ .name = "Button", .kind = .component, .base = 0, .default = .{ .vars = &no_vars }, .instances = &base_insts },
            .{ .name = "PricedButton", .kind = .component, .base = 1, .default = .{ .vars = &derived_vars }, .instances = &derived_insts },
            .{ .name = "S", .kind = .screen, .default = .{ .vars = &no_vars }, .instances = &screen_insts },
        };
    };
    const d: data.Data = .{ .elements = &D.elements };
    const t = try tree.Tree.init(std.testing.allocator, &d, "S");
    defer t.deinit();
    const p = t.find("P").?;
    try std.testing.expectEqual(@as(usize, 3), p.insts.len);
    try std.testing.expectEqualStrings("Bottom", p.insts[0].name);
    try std.testing.expectEqualStrings("Face", p.insts[1].name);
    try std.testing.expectEqualStrings("Price", p.insts[2].name);
    // the derived default state re-parented the inherited Bottom under Face
    try std.testing.expectEqual(t.find("P.Face").?, t.find("P.Bottom").?.parent.?);
}

/// The fixture plus a 3x raster page of its font (`Font30Test`, every metric three times the regular one's).
fn addScaledFont(fx: *Fixture) !void {
    const a = fx.arena.allocator();
    fx.d.textures = try a.dupe(data.Texture, &[_]data.Texture{
        fx.d.textures[0], fx.d.textures[1], fx.d.textures[2], .{ .path = "FontCache/Font30Test_0.png", .w = 192, .h = 192 },
    });
    var chars: std.ArrayList(data.Char) = .empty;
    try chars.append(a, .{ .id = ' ', .x = 0, .y = 0, .w = 0, .h = 0, .xoffset = 0, .yoffset = 0, .xadvance = 18, .page = 0 });
    var c: u32 = 'A';
    while (c <= 'Z') : (c += 1) {
        try chars.append(a, .{ .id = c, .x = @intCast((c - 'A') * 6), .y = 0, .w = 15, .h = 24, .xoffset = 0, .yoffset = 6, .xadvance = 18, .page = 0 });
    }
    fx.d.fonts = try a.dupe(data.Font, &[_]data.Font{
        fx.d.fonts[0],
        .{ .name = "FontCache/Font30Test.fnt", .line_height = 36, .base = 30, .outline = 0, .pages = &.{3}, .chars = chars.items },
    });
}

test "text scale: the raster page is FontSize * max(1, FontScale * k), the regular page when it is missing" {
    var fx = Fixture.init(std.testing.allocator);
    defer fx.deinit();
    try fx.build(&.{.{ .name = "L", .base = Fixture.text, .vars = &.{.{ "Text", data.Value{ .str = "AB" } }} }});
    try addScaledFont(&fx);
    const t2 = try tree.Tree.init(std.testing.allocator, &fx.d, "S");
    defer t2.deinit();
    const l = t2.find("L").?;
    var buf: [256]u8 = undefined;
    const regular = try t2.fontFor(l, &buf);
    try std.testing.expectEqualStrings("FontCache/Font10Test.fnt", regular.name);

    // off: the regular page
    try std.testing.expectEqual(regular, t2.rasterFor(l, regular).font);
    t2.setTextScale(3);
    const r3 = t2.rasterFor(l, regular);
    try std.testing.expectEqualStrings("FontCache/Font30Test.fnt", r3.font.name);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0 / 3.0), r3.comp, 1e-6);
    // FontScale 2 asks for size 60, which the bake lacks: Gum keeps the regular font, so does the runtime
    try t2.set(l, "FontScale", .{ .float = 2 });
    const r6 = t2.rasterFor(l, regular);
    try std.testing.expectEqual(regular, r6.font);
    try std.testing.expectEqual(@as(f32, 1), r6.comp);
    // a scale under 1 never rasterizes below the drawn size: raster = FontSize, the regular page, no compensation
    try t2.set(l, "FontScale", .{ .float = 1 });
    t2.setTextScale(0.5);
    const rh = t2.rasterFor(l, regular);
    try std.testing.expectEqual(regular, rh.font);
    try std.testing.expectEqual(@as(f32, 1), rh.comp);
    // a custom font file is never oversampled
    t2.setTextScale(3);
    try t2.set(l, "UseCustomFont", .{ .boolean = true });
    try std.testing.expectEqual(regular, t2.rasterFor(l, regular).font);
}

/// Adds pages of the test font at the given sizes (names only: they share the 3x page's glyphs).
fn addFontSizes(fx: *Fixture, sizes: []const u32) !void {
    const a = fx.arena.allocator();
    var fonts: std.ArrayList(data.Font) = .empty;
    try fonts.appendSlice(a, fx.d.fonts);
    for (sizes) |size| {
        var f = fx.d.fonts[1];
        f.name = try std.fmt.allocPrint(a, "FontCache/Font{d}Test.fnt", .{size});
        try fonts.append(a, f);
    }
    fx.d.fonts = fonts.items;
}

test "text scale: nearest baked page at or above the raster size, compensated by the page size" {
    var fx = Fixture.init(std.testing.allocator);
    defer fx.deinit();
    try fx.build(&.{.{ .name = "L", .base = Fixture.text, .vars = &.{.{ "Text", data.Value{ .str = "AB" } }} }});
    try addScaledFont(&fx); // Font10, Font30
    try addFontSizes(&fx, &.{ 54, 27 }); // unsorted on purpose
    const t = try tree.Tree.init(std.testing.allocator, &fx.d, "S");
    defer t.deinit();
    const l = t.find("L").?;
    var buf: [256]u8 = undefined;
    const regular = try t.fontFor(l, &buf);
    t.setTextScale(8.0 / 3.0);
    // FontSize 10 * 8/3 = 26.67: no exact page, the smallest at or above is 27
    var r = t.rasterFor(l, regular);
    try std.testing.expectEqualStrings("FontCache/Font27Test.fnt", r.font.name);
    try std.testing.expectApproxEqAbs(@as(f32, 10.0 / 27.0), r.comp, 1e-6);
    // an exact page still wins: k = 3 asks for Font30
    t.setTextScale(3);
    r = t.rasterFor(l, regular);
    try std.testing.expectEqualStrings("FontCache/Font30Test.fnt", r.font.name);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0 / 3.0), r.comp, 1e-6);
    // raster 30.0001 (f32 noise above a baked size) still takes that size, not the next
    t.setTextScale(3.00001);
    try std.testing.expectEqualStrings("FontCache/Font30Test.fnt", t.rasterFor(l, regular).font.name);
    // raster 41 skips 30 and picks 54
    t.setTextScale(4.1);
    r = t.rasterFor(l, regular);
    try std.testing.expectEqualStrings("FontCache/Font54Test.fnt", r.font.name);
    try std.testing.expectApproxEqAbs(@as(f32, 10.0 / 54.0), r.comp, 1e-6);
    // above the largest page: the regular font
    t.setTextScale(5.5);
    r = t.rasterFor(l, regular);
    try std.testing.expectEqual(regular, r.font);
    try std.testing.expectEqual(@as(f32, 1), r.comp);
    // a different variant (bold) has no pages: the regular font, not another variant's page
    t.setTextScale(3);
    try t.set(l, "IsBold", .{ .boolean = true });
    r = t.rasterFor(l, regular);
    try std.testing.expectEqual(regular, r.font);
    try std.testing.expectEqual(@as(f32, 1), r.comp);
}

test "text scale: setters keep the revision when the value is unchanged" {
    var fx = Fixture.init(std.testing.allocator);
    defer fx.deinit();
    const t = try build(&fx);
    defer t.deinit();
    const rev = t.rev;
    t.setTextScale(1);
    t.setZoom(1);
    try std.testing.expectEqual(rev, t.rev);
    t.setTextScale(3);
    try std.testing.expectEqual(rev + 1, t.rev);
    t.setTextScale(3);
    try std.testing.expectEqual(rev + 1, t.rev);
    t.setZoom(8.0 / 3.0);
    try std.testing.expectEqual(rev + 2, t.rev);
    t.setZoom(8.0 / 3.0);
    try std.testing.expectEqual(rev + 2, t.rev);
    try std.testing.expect(!t.isLaidOut());
    try layout.layout(t, 540, 960);
    try std.testing.expect(t.isLaidOut());
}

test "text scale: glyphs come from the raster page at the compensation scale, layout is unchanged" {
    var fx = Fixture.init(std.testing.allocator);
    defer fx.deinit();
    try fx.build(&.{
        .{ .name = "L", .base = Fixture.text, .vars = &.{ .{ "Text", data.Value{ .str = "AB" } }, .{ "HorizontalAlignment", data.Value{ .int = 1 } } } },
    });
    try addScaledFont(&fx);
    const t = try tree.Tree.init(std.testing.allocator, &fx.d, "S");
    defer t.deinit();
    try layout.layout(t, 540, 960);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const plain = try emit.emit(t, arena.allocator());
    const l = t.find("L").?;
    const w0 = l.w;
    const h0 = l.h;

    t.setTextScale(3);
    t.setZoom(3);
    try layout.layout(t, 540, 960);
    try std.testing.expectEqual(w0, l.w);
    try std.testing.expectEqual(h0, l.h);
    const scaled = try emit.emit(t, arena.allocator());
    try std.testing.expectEqual(plain.commands.len, scaled.commands.len);
    for (plain.commands, scaled.commands) |a, b| {
        try std.testing.expectEqualStrings("FontCache/Font10Test_0.png", plain.textures[a.quad.texture]);
        try std.testing.expectEqualStrings("FontCache/Font30Test_0.png", scaled.textures[b.quad.texture]);
        try std.testing.expectEqual(@as(f32, 1), a.quad.glyph_scale);
        // 15x24 source pixels drawn at 1/3: the regular glyph's size
        try std.testing.expectApproxEqAbs(@as(f32, 5), b.quad.dst.w, 1e-4);
        try std.testing.expectApproxEqAbs(@as(f32, 8), b.quad.dst.h, 1e-4);
        try std.testing.expectApproxEqAbs(@as(f32, 1.0 / 3.0), b.quad.glyph_scale, 1e-6);
    }
    // the same glyphs of the same line, within a screen pixel at zoom 3 (1/3 canvas pixel)
    for (plain.commands, scaled.commands) |a, b| {
        try std.testing.expect(@abs(a.quad.dst.x - b.quad.dst.x) <= 0.5 + 1e-3);
        try std.testing.expect(@abs(a.quad.dst.y - b.quad.dst.y) <= 0.5 + 1e-3);
    }
}

test "tree: a same-length text change touches, and font names are interned" {
    var fx = Fixture.init(std.testing.allocator);
    defer fx.deinit();
    const t = try build(&fx);
    defer t.deinit();
    const l = t.find("L").?;
    try t.setString(l, "Text", "12");
    var rev = t.rev;
    try t.setString(l, "Text", "13");
    try std.testing.expect(t.rev != rev);
    try std.testing.expectEqualStrings("13", l.p.text);
    // fonts are interned: toggling between two names allocates each once
    try t.setString(l, "Font", "A.ttf");
    const first = l.p.font.ptr;
    try t.setString(l, "Font", "B.ttf");
    try t.setString(l, "Font", "A.ttf");
    try std.testing.expectEqual(first, l.p.font.ptr);
    rev = t.rev;
    try t.setString(l, "Font", "A.ttf");
    try std.testing.expectEqual(rev, t.rev);
}
