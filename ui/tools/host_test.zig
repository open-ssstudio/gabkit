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
    var engine = try catalog.createEngine(shaped, a, project, shaped.bundled_assets, .{ .interface_direction = .rtl });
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
    const title = nodes.@"/Rows/Title"();
    try title.set(.halign, .start);
    try title.set(.text, .{ .literal = "42" });
    const default_direction = try screen.frame();
    try std.testing.expect(default_direction.list.commands[screen.commands(title.id).?.begin].glyph.dst.x > 100);
    try title.set(.halign, .center);
    screen.setLocale("vi", false, null);
    try screen.setTextScale(&engine, 1.1);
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
    try std.testing.expect(scrolled.changed);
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
    try std.testing.expectEqual(@as(u32, @truncate(ids[0])), @as(u32, @truncate(replacement.id)));
    try std.testing.expect(replacement.id != ids[0]);
    try std.testing.expectError(error.UnknownNode, first.@"/"().set(.visible, false));

    try title.set(.text, .{ .literal = "42" });
    try title.set(.halign, .start);
    for ([_]ui.text_api.Wrap{ .word, .none }) |wrap| {
        try title.set(.wrap, wrap);
        screen.setLocale("vi", false, null);
        const ltr = try screen.frame();
        const left_x = ltr.list.commands[screen.commands(title.id).?.begin].glyph.dst.x;
        screen.setLocale("vi", true, null);
        const rtl = try screen.frame();
        const right_x = rtl.list.commands[screen.commands(title.id).?.begin].glyph.dst.x;
        try std.testing.expect(right_x - left_x > 100);

        try title.set(.text, .{ .literal = "Left" });
        const strong = try screen.frame();
        const strong_x = strong.list.commands[screen.commands(title.id).?.begin].glyph.dst.x;
        try std.testing.expectApproxEqAbs(left_x, strong_x, 6);
        try title.set(.text, .{ .literal = "42" });
    }
    try title.set(.text, .{ .literal = "42\nLeft" });
    const mixed = try screen.frame();
    const span = screen.commands(title.id).?;
    try std.testing.expect(mixed.list.commands[span.begin].glyph.dst.x > 100);
    try std.testing.expect(mixed.list.commands[span.begin + 2].glyph.dst.x < 10);
    try nodes.@"/Rows"().setPaintTransform(.{});
    try nodes.@"/Rows"().setPositionOffset(.{ 0, 0 });
    screen.setLocale("vi", false, null);
    try title.set(.wrap, .word);
    try title.set(.w, .{ .px = 100 });
    const word = "WWWWWWWWWWWWWWWWWWWW";
    try title.setRich(.{
        .text = word ++ " i",
        .attrs = .{
            .runs = &.{.{ .cp_start = 0, .cp_end = word.len, .style_id = 0 }},
            .styles = &.{.{ .link = 1 }},
        },
        .links = &.{"word"},
        .slots = &.{},
    });

    const title_node = screen.runtime.readNode(title.id).?;
    const face = engine.apiEngine();
    for ([_]ui.text_api.HAlign{ .center, .end }) |alignment| {
        try title.set(.halign, alignment);
        const wrapped = try screen.frame();
        const block = title_node.text_block.?;
        const lines = face.lines(block.id);
        try std.testing.expectEqual(2, lines.len);
        try std.testing.expect(lines[0].width > 100 and lines[1].width < 100);
        const divisor: f32 = if (alignment == .center) 2 else 1;
        try std.testing.expectApproxEqAbs((100 - lines[0].width) / divisor, lines[0].inset, 0.001);
        try std.testing.expectApproxEqAbs((100 - lines[1].width) / divisor, lines[1].inset, 0.001);
        const quads = face.glyphs(block.id);
        const commands = wrapped.list.commands[screen.commands(title.id).?.begin..];
        try std.testing.expectEqual(@floor(block.x + lines[0].inset + quads[0].dst.x + 0.5), commands[0].glyph.dst.x);
        try std.testing.expectEqual(@floor(block.x + quads[lines[0].glyph_end].dst.x + 0.5), commands[lines[0].glyph_end].glyph.dst.x);
        const last_cell = face.linkCells(block.id)[lines[0].link_end - 1];
        const last_x = block.x + lines[0].inset + last_cell.right;
        const y = block.y + (last_cell.top + last_cell.bottom) / 2;
        try std.testing.expectEqual(ui.hit.LinkHit{ .node = title.id, .link = 1 }, (try screen.linkAt(last_x - 1, y)).?);
        try std.testing.expectEqual(null, try screen.linkAt(last_x + 1, y));
    }
}

const RichLocale = struct {
    wire: []const u8,

    fn lookup(_: *anyopaque, key: []const u8) []const u8 {
        return key;
    }

    fn lookupRich(ptr: *anyopaque, key: []const u8) ?[]const u8 {
        const locale: *const RichLocale = @ptrCast(@alignCast(ptr));
        return if (std.mem.eql(u8, key, "label")) locale.wire else null;
    }
};

test "baked and localized rich labels, link hit cells, and allocation-free runtime changes" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    var project = try ui.Project.load(a, @embedFile("rich.uib"));
    defer project.deinit();
    var engine_counts = std.testing.FailingAllocator.init(a, .{});
    var ui_counts = std.testing.FailingAllocator.init(a, .{});
    const assets: []const shaped.FontAsset = &.{.{ .path = "fixture.ttf", .bytes = @embedFile("testdata/rich/fixture.ttf") }};
    const files: []const shaped.FontFile = &.{.{ .path = "fixture.ttf" }};
    var engine = try shaped.Engine.init(engine_counts.allocator(), .failing, .{ .assets = assets, .default_fonts = files });
    defer engine.deinit();
    _ = try engine.addStyle(.{ .name = "body", .fonts = files, .size = 19 });
    var screen = try project.create(ui_counts.allocator(), "Rich", .{
        .pixels = .{ 320, 120 },
        .engine = engine.apiEngine(),
    });
    defer screen.deinit();
    const label = screen.node(screen.runtime.find("Label").?);
    const first = try screen.frame();
    var bold = false;
    var italic = false;
    var mint = false;
    var icon = false;
    for (first.list.commands) |command| switch (command) {
        .glyph => |g| {
            bold = bold or g.sdf_bold > 0;
            italic = italic or g.shear[0] != g.shear[1];
            mint = mint or (g.tint.r == 0x84 and g.tint.g == 0xde and g.tint.b == 0xbb);
        },
        .quad => |q| {
            icon = true;
            try std.testing.expectEqualStrings("gem.png", first.list.textures[q.texture].path);
        },
        else => {},
    };
    try std.testing.expect(bold and italic and mint and icon);
    const node = screen.runtime.readNode(label.id).?;
    const block = node.text_block.?;
    const cell = engine.apiEngine().linkCells(block.id)[0];
    const x = block.x + (cell.left + cell.right) / 2;
    const y = block.y + (cell.top + cell.bottom) / 2;
    try std.testing.expectEqual(ui.hit.LinkHit{ .node = label.id, .link = 1 }, (try screen.linkAt(x, y)).?);
    try std.testing.expectEqual(null, try screen.linkAt(0, 0));
    try label.setPositionOffset(.{ 0, -70 });
    try std.testing.expectEqual(null, try screen.linkAt(x, y - 70));
    try label.setPositionOffset(.{ 0, 0 });

    const names: ui.rich.Names = .{ .icons = &.{.{ .name = "gem", .value = .{ .id = 0 } }} };
    var diagnostics: ui.zon.Diagnostics = .{ .arena = scratch };
    const source_doc = try ui.zon.parse(a, "Rich.ui.zon", @embedFile("testdata/rich/Rich.ui.zon"), &diagnostics);
    const source = source_doc.root.children[0].text.?.str.rich_key.source;
    const bad = try shaped.rich_validate.importWire(scratch, source, "Une traduction", names, null);
    try std.testing.expect(bad.wire == null and bad.issues.len == 2);
    const translation = try shaped.rich_validate.importWire(scratch, source, "<icon=gem/> <link=details>Détails</link>", names, null);
    try std.testing.expectEqual(0, translation.issues.len);
    var locale: RichLocale = .{ .wire = translation.wire.? };
    screen.setLocale("fr", false, .{ .ptr = &locale, .lookup = RichLocale.lookup, .lookupRich = RichLocale.lookupRich });
    const localized = try screen.frame();
    try std.testing.expect(localized.list.commands.len < 14);
    const localized_block = node.text_block.?;
    const localized_link = engine.apiEngine().linkCells(localized_block.id)[0];
    try std.testing.expectEqual(ui.hit.LinkHit{ .node = label.id, .link = 1 }, (try screen.linkAt(
        localized_block.x + (localized_link.left + localized_link.right) / 2,
        localized_block.y + (localized_link.top + localized_link.bottom) / 2,
    )).?);

    const args: ui.rich.Arguments = .{ "<b>literal</b>", null, null, null, null, null, null, null, null, null };
    const argument_label = screen.node(screen.runtime.find("Arguments").?);
    try argument_label.setTextArgs(&args);
    try argument_label.set(.visible, true);
    const with_args = try screen.frame();
    const argument_span = screen.commands(argument_label.id).?;
    try std.testing.expectEqual(args[0].?.len, argument_span.end - argument_span.begin);
    for (with_args.list.commands[argument_span.begin..argument_span.end]) |cmd| {
        try std.testing.expect(cmd.glyph.sdf_bold > 0);
    }
    try argument_label.set(.visible, false);

    const capacity: ui.rich.Capacity = .{ .text = 64, .runs = 3, .styles = 3, .objects = 0, .links = 1, .slots = 1, .depth = 2 };
    var builder = ui.host.rich.Builder.init(try capacity.alloc(scratch));
    try builder.push(.{ .underline = true });
    try builder.pushLink("details");
    try builder.argument(0, args[0]);
    try builder.pop();
    try builder.pop();
    const normal = builder.result();

    builder = ui.host.rich.Builder.init(try capacity.alloc(scratch));
    try builder.push(.{ .underline = true, .tint = .{ 255, 192, 64, 255 } });
    try builder.pushLink("details");
    try builder.text("See ");
    try builder.argument(0, args[0]);
    const highlight = builder.result();
    try label.setTextArgs(&args);
    for (0..2) |_| for ([_]ui.rich.Attributed{ normal, highlight }) |value| {
        try label.setRich(value);
        _ = try screen.frame();
    };
    const ui_before = ui_counts.allocations;
    const engine_before = engine_counts.allocations;
    const ui_bytes = ui_counts.allocated_bytes;
    const engine_bytes = engine_counts.allocated_bytes;
    for (0..64) |i| {
        const selected = i % 2 != 0;
        try label.setRich(if (selected) highlight else normal);
        const frame = try screen.frame();
        try std.testing.expectEqual(0, frame.uploads.len);
        const span = screen.commands(label.id).?;
        const commands = frame.list.commands[span.begin..span.end];
        var glyph_count: usize = 0;
        var underlined = false;
        for (commands) |cmd| switch (cmd) {
            .glyph => |g| {
                glyph_count += 1;
                try std.testing.expectEqual(@as(u8, if (selected) 192 else 255), g.tint.g);
            },
            .solid => underlined = true,
            else => {},
        };
        // The angle brackets survive argument substitution, so the label has at least fourteen visible glyphs.
        try std.testing.expect(glyph_count >= 14 and underlined);
    }
    try std.testing.expectEqual(ui_before, ui_counts.allocations);
    try std.testing.expectEqual(engine_before, engine_counts.allocations);
    try std.testing.expectEqual(ui_bytes, ui_counts.allocated_bytes);
    try std.testing.expectEqual(engine_bytes, engine_counts.allocated_bytes);
    std.debug.print("Rich UI, 64 frames: 0 UI allocations, 0 text engine allocations, 0 glyph uploads\n", .{});
}

test "Gum names resolve the same attributes in the font map and text engine" {
    const map: ui.fonts.Map = .{ .families = &.{.{ .name = "Default", .file = "NotoSans.ttf.zst" }} };
    var engine = try shaped.Engine.init(a, .failing, .{});
    defer engine.deinit();
    for ([_][]const u8{
        "gum:Default:52:o2:bold:italic",
        "gum:Default:24:o0:regular:upright",
        "gum:Default:12.5:o0:regular:upright:noSmooth",
    }) |name| {
        const mapped = try map.resolve(a, name);
        defer a.free(mapped.files);
        const style = engine.styleSpec(try engine.apiEngine().style(name)).?;
        try std.testing.expectEqualStrings("Default", ui.fonts.familyName(name));
        try std.testing.expectEqual(mapped.size, style.size);
        try std.testing.expectEqual(mapped.weight, style.weight);
        try std.testing.expectEqual(mapped.italic, style.italic);
        try std.testing.expectEqual(mapped.mode, style.mode);
    }
    for ([_][]const u8{
        "gum:noSmooth",
        "gum:Default:12:oX:regular:upright",
        "gum:Default:0:o1:regular:upright",
        "gum:Default:12:o1:normal:upright",
    }) |name| {
        try std.testing.expectError(error.UnknownFontFamily, map.resolve(a, name));
        try std.testing.expectError(error.UnknownStyle, engine.apiEngine().style(name));
    }
}
