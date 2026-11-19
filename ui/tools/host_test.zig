const std = @import("std");
const ui = @import("gk_ui");
const shaped = @import("gk_ui_text");
const bindings = @import("host_bindings");
const a = std.testing.allocator;

test "Zig host shapes text, adds twenty typed rows, picks and reads a node" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var diag: std.zon.parse.Diagnostics = undefined;
    const catalog = try ui.fonts.Catalog.parse(.{
        .gpa = a,
        .arena = arena.allocator(),
        .source = @embedFile("host.fonts.zon"),
        .diagnostics = &diag,
    });
    const blob = @embedFile("host.uib");
    var project = try ui.Project.loadWithCatalog(a, blob, catalog);
    defer project.deinit();
    var incomplete = catalog;
    incomplete.styles = &.{};
    try std.testing.expectError(error.UnresolvedFontStyles, ui.Project.loadWithCatalog(a, blob, incomplete));
    try std.testing.expectError(error.MissingFontAsset, catalog.createEngine(shaped, a, project, &.{}, .{}));
    var engine = try catalog.createEngine(shaped, a, project, shaped.bundled_assets, .{});
    defer engine.deinit();
    const options: ui.host.Options = .{ .pixels = .{ 240, 180 }, .engine = engine.apiEngine(), .max_nodes = 23 };
    const list = bindings.screens.List;
    const row = bindings.components.Row;
    var changed = project.model;
    const docs = try arena.allocator().dupe(ui.uib.Document, changed.documents);
    docs[0].name = "Different";
    changed.documents = docs;
    const changed_bytes = try ui.uib.write(a, changed);
    defer a.free(changed_bytes);
    try std.testing.expectError(error.StaleFontCatalog, ui.Project.loadWithCatalog(a, changed_bytes, catalog));
    var changed_project = try ui.Project.load(a, changed_bytes);
    defer changed_project.deinit();
    try std.testing.expectError(error.StaleFontCatalog, catalog.createEngine(shaped, a, changed_project, shaped.bundled_assets, .{}));
    try std.testing.expectError(error.StaleBindings, list.create(changed_project, a, options));

    const alias = bindings.components.Alias;
    var standalone = try alias.create(project, a, options);
    defer standalone.deinit();
    const alias_root = (try alias.nodes(&standalone)).@"/"();
    try alias_root.setState("tone", .loud);
    try alias_root.setState("tone", .dim);

    var screen = try list.create(project, a, options);
    defer screen.deinit();
    const nodes = try list.nodes(&screen);
    screen.setLocale("vi", false, null);
    try screen.setTextScale(&engine, 1.1);
    const title = nodes.@"/Rows/Title"();
    try title.set(.text, .{ .literal = "Danh sách" });
    try row.reserve(&screen, 20);
    try std.testing.expectError(error.ExpansionLimit, row.reserve(&screen, 21));
    const parent = nodes.@"/Rows"().id;
    var ids: [20]ui.host.Id = undefined;
    const first = try row.add(&screen, parent);
    try first.@"/"().setState("tone", .dim);
    try first.@"/"().setState("none", .show);
    ids[0] = first.@"/"().id;
    for (ids[1..]) |*id| id.* = (try row.add(&screen, parent)).@"/"().id;

    const frame = try screen.frame();
    try std.testing.expect(frame.relayout);
    var sdf = false;
    var bitmap = false;
    for (frame.uploads) |upload| switch (frame.atlases.get(upload.atlas).mode) {
        .sdf => sdf = true,
        .bitmap => bitmap = true,
    };
    try std.testing.expect(sdf and bitmap);
    const title_range = screen.commands(title.id).?;
    const first_glyph = frame.list.commands[title_range.begin].glyph;
    try std.testing.expect(first_glyph.dst.x > 55 and first_glyph.dst.x < 105);
    try std.testing.expectEqual(ids[0], try screen.hitTest(5, 25, null));
    const info = try screen.read(ids[0]);
    try std.testing.expectEqual(@as(f32, 20), info.rect.y);
    try std.testing.expectEqual(@as(f32, 20), info.measured[1]);
    try std.testing.expect(info.visible);
    const range = screen.commands(ids[0]).?;
    try std.testing.expect(range.end > range.begin);
    try std.testing.expectEqual(@as(u8, 120), frame.list.commands[range.begin].glyph.tint.a);

    try nodes.@"/Rows"().setPositionOffset(.{ 0, -20 });
    const scrolled = try screen.frame();
    try std.testing.expect(!scrolled.relayout);
    try std.testing.expect(scrolled.patched != null);
    try std.testing.expectEqual(ids[1], try screen.hitTest(5, 25, null));
    try std.testing.expectEqual(null, try screen.hitTest(5, 190, null));
    try std.testing.expectEqual(@as(f32, 0), (try screen.read(ids[0])).rect.y);
    try nodes.@"/Rows"().setPaintTransform(.{ .sx = 2, .sy = 2, .px = 0, .py = 0 });
    const scaled = try screen.frame();
    try std.testing.expect(!scaled.relayout);
    const scaled_info = try screen.read(ids[1]);
    try std.testing.expectEqual(@as(f32, 40), scaled_info.rect.h);
    try std.testing.expectEqual(@as(f32, 20), scaled_info.measured[1]);
    try std.testing.expectEqual(@as(f32, 60), scaled_info.rect.y);
    try std.testing.expectEqual(ids[1], try screen.hitTest(5, 75, null));
    try screen.removeItem(ids[0]);
    const replacement = (try row.add(&screen, parent)).@"/"();
    try std.testing.expectEqual(@as(u16, @truncate(ids[0])), @as(u16, @truncate(replacement.id)));
    try std.testing.expect(replacement.id != ids[0]);
    try std.testing.expectError(error.UnknownNode, first.@"/"().set(.visible, false));

    _ = try screen.frame();
    const title_node = screen.runtime.readNode(title.id).?;
    const title_layout = title_node.text_cache[0].?.layout.id;
    screen.setLocale("vi", true, null);
    _ = try screen.frame();
    try std.testing.expectEqual(title_layout, title_node.text_cache[0].?.layout.id);
}
