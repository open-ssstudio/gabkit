const std = @import("std");
const ui = @import("gk_ui");
const shaped = @import("gk_ui_text");
const shot_view = @import("gk_ui_shot_view");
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
    comptime std.debug.assert(@intFromEnum(row.Clip.flash) == 0 and @intFromEnum(row.Event.shown) == 0);
    try std.testing.expectEqual(@as(usize, 1), project.model.documents[project.model.documents.len - 1].clip_names.len);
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
    const rows = nodes.@"/Rows"();
    try rows.set(.ignore_safe_area, true);
    try rows.set(.ignore_safe_area, false);
    const title = nodes.@"/Rows/Title"();
    try title.set(.halign, .start);
    try title.set(.text, .{ .literal = "42" });
    const default_direction = try screen.frame();
    try std.testing.expect(default_direction.list.commands[screen.commands(title.id).?.begin].glyph.dst.x > 100);
    try title.set(.rotation, 15);
    const rotated = try screen.frame();
    try std.testing.expect(!rotated.relayout);
    try std.testing.expect(rotated.list.commands[screen.commands(title.id).?.begin].glyph.affine != null);
    try title.set(.rotation, 0);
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
    try nodes.@"/Rows"().setPaintTransform(.{ .sx = 2, .sy = 2, .pivot = .{ 0, 0 } });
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
    const cover = screen.node(screen.runtime.find("Cover").?);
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
    try cover.set(.visible, true);
    try std.testing.expectEqual(cover.id, try screen.hitTest(x, y, null));
    try std.testing.expectEqual(null, try screen.linkAt(x, y));
    const Policy = struct {
        fn accepts(ptr: *anyopaque, id: ui.host.Id) bool {
            const excluded: *const ui.host.Id = @ptrCast(@alignCast(ptr));
            return id != excluded.*;
        }
        fn exposeChildren(_: *anyopaque, _: ui.host.Id) bool {
            return true;
        }
    };
    var excluded = cover.id;
    const policy: ui.hit.Policy = .{ .ptr = &excluded, .accepts = Policy.accepts, .expose_children = Policy.exposeChildren };
    try std.testing.expectEqual(label.id, try screen.hitTest(x, y, policy));
    try std.testing.expectEqual(label.id, (try screen.linkAtWithPolicy(x, y, policy)).?.node);
    try cover.set(.visible, false);
    const uncovered = (try screen.linkAt(x, y)).?;
    try std.testing.expectEqual(label.id, uncovered.node);
    try std.testing.expectEqualStrings("details", screen.linkName(uncovered).?);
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

    locale.wire = "invalid GKRT";
    screen.setLocale("fr", false, .{ .ptr = &locale, .lookup = RichLocale.lookup, .lookupRich = RichLocale.lookupRich });
    _ = try screen.frame();
    try std.testing.expectEqualStrings("details", screen.linkName((try screen.linkAt(x, y)).?).?);

    const huge: ui.text_api.Icon = .{ .id = 0, .advance = 1e37 };
    const too_wide: ui.rich.Attributed = .{
        .text = "\u{fffc}\u{fffc}\u{fffc}",
        .attrs = .{ .objects = &.{
            .{ .cp = 0, .icon = huge },
            .{ .cp = 1, .icon = huge },
            .{ .cp = 2, .icon = huge },
        } },
        .links = &.{},
        .slots = &.{},
    };
    try label.set(.wrap, .none);
    locale.wire = try ui.rich_wire.encode(too_wide, try scratch.alloc(u8, try ui.rich_wire.encodedSize(too_wide)));
    screen.setLocale("fr", false, .{ .ptr = &locale, .lookup = RichLocale.lookup, .lookupRich = RichLocale.lookupRich });
    _ = try screen.frame();
    try std.testing.expectEqualStrings("details", screen.linkName((try screen.linkAt(x, y)).?).?);
    try label.set(.wrap, .word);
    screen.setLocale("", false, null);

    const argument = "<b>literal</b>";
    var bytes: [argument.len]u8 = argument.*;
    var args: ui.rich.Arguments = @splat(null);
    args[0] = &bytes;
    const argument_label = screen.node(screen.runtime.find("Arguments").?);
    try argument_label.setTextArgs(&args);
    args[0] = null;
    @memset(&bytes, ' ');
    screen.setCanvas(.{ 640, 240 }, null);
    try argument_label.set(.visible, true);
    const with_args = try screen.frame();
    const argument_span = screen.commands(argument_label.id).?;
    try std.testing.expectEqual(argument.len, argument_span.end - argument_span.begin);
    for (with_args.list.commands[argument_span.begin..argument_span.end]) |cmd| {
        try std.testing.expect(cmd.glyph.sdf_bold > 0);
    }
    args[0] = argument;
    const args_before = ui_counts.allocations;
    for (0..64) |_| {
        try argument_label.setTextArgs(&args);
        _ = try screen.frame();
    }
    try std.testing.expectEqual(args_before, ui_counts.allocations);
    try argument_label.set(.text, .{ .literal = "plain" });
    try std.testing.expectError(error.InvalidProperty, argument_label.setTextArgs(&args));
    try argument_label.set(.text, .{ .key = "plain" });
    try std.testing.expectError(error.InvalidProperty, argument_label.setTextArgs(&args));
    try argument_label.set(.visible, false);
    screen.setCanvas(.{ 320, 120 }, null);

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

test "rich link names follow the current link table" {
    var fixture = try RichFixture.init();
    defer fixture.deinit();
    var screen = try fixture.project.create(a, "Rich", .{ .pixels = .{ 320, 120 }, .engine = fixture.engine.apiEngine() });
    defer screen.deinit();
    const label = screen.node(screen.runtime.find("Label").?);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const cap: ui.rich.Capacity = .{ .text = 32, .runs = 2, .styles = 2, .objects = 0, .links = 2, .slots = 0, .depth = 1 };
    const buffers = try cap.alloc(arena.allocator());
    for ([_][2][]const u8{ .{ "open", "close" }, .{ "close", "open" } }) |order| {
        var builder = ui.rich.Builder.init(buffers);
        for (order) |name| {
            try builder.pushLink(name);
            try builder.text(name);
            try builder.pop();
        }
        try label.setRich(builder.result());
        _ = try screen.frame();
        const block = screen.runtime.readNode(label.id).?.text_block.?;
        for (order, 1..) |name, i| {
            const cells = fixture.engine.apiEngine().linkCells(block.id);
            const cell = for (cells) |cell| {
                if (cell.link == i) break cell;
            } else return error.MissingLink;
            const target = (try screen.linkAt(block.x + (cell.left + cell.right) / 2, block.y + (cell.top + cell.bottom) / 2)).?;
            try std.testing.expectEqual(i, target.link);
            try std.testing.expectEqualStrings(name, screen.linkName(target).?);
        }
        try std.testing.expectEqual(null, screen.linkName(.{ .node = label.id, .link = 3 }));
    }
}

const RichFixture = struct {
    project: ui.Project,
    engine: shaped.Engine,

    fn init() !RichFixture {
        var project = try ui.Project.load(a, @embedFile("rich.uib"));
        errdefer project.deinit();
        return .{ .project = project, .engine = try makeEngine() };
    }

    fn makeEngine() !shaped.Engine {
        const assets: []const shaped.FontAsset = &.{.{ .path = "fixture.ttf", .bytes = @embedFile("testdata/rich/fixture.ttf") }};
        const files: []const shaped.FontFile = &.{.{ .path = "fixture.ttf" }};
        var engine = try shaped.Engine.init(a, .failing, .{ .assets = assets, .default_fonts = files });
        errdefer engine.deinit();
        _ = try engine.addStyle(.{ .name = "body", .fonts = files, .size = 19 });
        return engine;
    }

    fn deinit(f: *RichFixture) void {
        f.engine.deinit();
        f.project.deinit();
    }
};

test "v1 blob from 392ca7a loads and renders" {
    var project = try ui.Project.load(a, @embedFile("testdata/host/legacy.uib"));
    defer project.deinit();
    var engine = try RichFixture.makeEngine();
    defer engine.deinit();
    var screen = try project.create(a, "Legacy", .{ .pixels = .{ 32, 24 }, .engine = engine.apiEngine() });
    defer screen.deinit();
    const frame = try screen.frame();
    try std.testing.expectEqual(@as(f32, 0), project.model.nodes[0].local.rotation);
    try std.testing.expectEqualStrings("v1", project.model.nodes[0].local.text.?.str.literal);
    try std.testing.expectEqual(2, frame.list.commands.len);
    for (frame.list.commands) |cmd| try std.testing.expect(cmd == .glyph);
    try std.testing.expect(frame.uploads.len != 0);
}

test "rich icon draw commands preserve colors and apply node alpha" {
    var fixture = try RichFixture.init();
    defer fixture.deinit();
    var screen = try fixture.project.create(a, "Gold", .{ .pixels = .{ 320, 120 }, .engine = fixture.engine.apiEngine() });
    defer screen.deinit();
    const frame = try screen.frame();
    for ([_][]const u8{ "Opaque", "Faded", "Inherit" }, [_]u8{ 255, 128, 255 }, 0..) |name, alpha, i| {
        const span = screen.commands(screen.runtime.find(name).?).?;
        const icon = frame.list.commands[span.begin].quad;
        const expected = if (i == 2) ui.draw.Color{ .r = 255, .g = 192, .b = 64, .a = alpha } else ui.draw.Color{ .r = 255, .g = 255, .b = 255, .a = alpha };
        try std.testing.expectEqual(expected, icon.tint);
    }
}

test "twin matches full layout and draw lists with interleaved rich writes" {
    var fixture = try RichFixture.init();
    defer fixture.deinit();
    var twin = try ui.twin.Twin.init(a, fixture.project.model, "Rich", fixture.engine.apiEngine(), .{ 320, 120 });
    defer twin.deinit();
    try twin.check();

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const cap: ui.rich.Capacity = .{ .text = 64, .runs = 4, .styles = 4, .objects = 1, .links = 1, .slots = 0, .depth = 2 };
    var short = ui.rich.Builder.init(try cap.alloc(arena.allocator()));
    try short.push(.{ .underline = true });
    try short.pushLink("go");
    try short.text("short");
    var long = ui.rich.Builder.init(try cap.alloc(arena.allocator()));
    try long.push(.{ .italic = true, .tint = .{ 255, 0, 0, 255 } });
    try long.text("a much longer rich line that wraps around");
    try long.icon(.{ .id = 0, .inherit_tint = false });

    const label = twin.incremental.find("Label").?;
    var prng = std.Random.DefaultPrng.init(7);
    const random = prng.random();
    for (0..3000) |i| {
        errdefer std.debug.print("rich twin step {d}, operation {d}, node {d}\n", .{ i, twin.last_operation, twin.last_node });
        if (i % 5 == 0) {
            const value = if (random.boolean()) short.result() else long.result();
            try twin.incremental.setRich(label, value);
            try twin.reference.setRich(label, value);
            try twin.check();
        } else {
            try twin.step(random);
        }
    }
}

test "v2 blob from c36d180 loads with shrink disabled" {
    var project = try ui.Project.load(a, @embedFile("testdata/host/legacy-v2.uib"));
    defer project.deinit();
    var labels: usize = 0;
    for (project.model.nodes) |entry| {
        try std.testing.expectEqual(@as(f32, 0), entry.local.rotation);
        if (entry.local.text) |label| {
            labels += 1;
            try std.testing.expectEqual(null, label.shrink);
        }
    }
    try std.testing.expectEqual(2, labels);
}

test "bitmap and SDF shrink reflow fit height, rich links and fill widths without warm allocations" {
    for ([_]ui.text_api.GlyphMode{ .bitmap, .sdf }) |mode| try checkShrink(mode);
}

fn checkShrink(mode: ui.text_api.GlyphMode) !void {
    const expect = std.testing.expect;
    const equal = std.testing.expectEqual;
    const approx = std.testing.expectApproxEqAbs;
    var project = try ui.Project.load(a, @embedFile("rich.uib"));
    defer project.deinit();

    var engine_counts = std.testing.FailingAllocator.init(a, .{});
    var ui_counts = std.testing.FailingAllocator.init(a, .{});
    const files: []const shaped.FontFile = &.{.{ .path = "fixture.ttf" }};
    const assets: []const shaped.FontAsset = &.{.{ .path = "fixture.ttf", .bytes = @embedFile("testdata/rich/fixture.ttf") }};
    var engine = try shaped.Engine.init(engine_counts.allocator(), .failing, .{ .assets = assets, .default_fonts = files });
    defer engine.deinit();
    const style = try engine.addStyle(.{ .name = "body", .fonts = files, .size = 19, .mode = mode });
    _ = try engine.addStyle(.{ .name = "large", .fonts = files, .size = 22, .mode = mode });
    const clamp_style = try engine.addStyle(.{ .name = "clamp", .fonts = files, .size = 38, .mode = mode });
    const face = engine.apiEngine();
    var screen = try project.create(ui_counts.allocator(), "Gold", .{ .pixels = .{ 320, 120 }, .engine = face });
    defer screen.deinit();
    const label = screen.node(screen.runtime.find("FitRow/Shrink").?);
    const spacer = screen.node(screen.runtime.find("FitRow/Spacer").?);
    const node = screen.runtime.readNode(label.id).?;
    try equal(@as(f32, 0.5), node.p.text.?.shrink.?.min_scale);
    try std.testing.expectError(error.InvalidValue, label.set(.wrap, .word));
    try std.testing.expectError(error.InvalidValue, label.set(.shrink, .{ .min_scale = 1.1 }));

    // The baked ZON fixture uses actual size markup, links and centered alignment.
    const rich = try screen.frame();
    const block = node.text_block.?;
    const line = face.lines(block.id)[0];
    try expect(block.em < 19 and line.width <= 150);
    try equal(mode, rich.list.commands[screen.commands(label.id).?.begin].glyph.mode);
    try approx(block.em * 1.25, face.richGlyphs(block.id)[0].em, 0.0001);
    try approx(line.bottom + 6, node.rect.h, 0.0001);
    const cell = face.linkCells(block.id)[0];
    const inset = (150 - line.width) / 2;
    const hit_x = block.x + inset + (cell.left + cell.right) / 2;
    const hit_y = block.y + (cell.top + cell.bottom) / 2;
    try equal(ui.hit.LinkHit{ .node = label.id, .link = 1 }, (try screen.linkAt(hit_x, hit_y)).?);
    try equal(null, try screen.linkAt(block.x + inset - 1, hit_y));

    const quiet = try screen.frame();
    try equal(block.id, node.text_block.?.id);
    try equal(0, quiet.uploads.len);

    const min_scale: f32 = 0.6;
    const minimum = try face.layout(&.{
        .style = clamp_style,
        .text = "Minimum size",
        .wrap = .none,
        .max_width = null,
        .shrink = .{ .width = 0, .min_scale = min_scale },
    });
    defer face.release(minimum.id);
    try expect(minimum.em / 38 >= min_scale);
    try equal(23, minimum.em);

    const short = "OK";
    const long = "i\nWWWWWWWWWW";
    try label.set(.text, .{ .literal = short });
    _ = try screen.frame();
    try equal(19, node.text_block.?.em);

    try label.set(.w, .{ .px = 120 });
    try label.set(.max_lines, 1);
    try label.set(.text, .{ .literal = "Short\nExtraordinarily long inventory label" });
    _ = try screen.frame();
    const truncated = node.text_block.?;
    try equal(19, truncated.em);
    try equal(1, face.lines(truncated.id).len);
    try expect(face.lines(truncated.id)[0].width <= 112);
    try label.set(.max_lines, 0);
    try label.set(.shrink, .{ .min_scale = 0.3 });
    try label.set(.text, .{ .literal = "Gold\nWWWWWWWWWWWW" });
    _ = try screen.frame();
    const plain = node.text_block.?;
    try label.set(.outline, .{ .width = 2 });
    _ = try screen.frame();
    const outlined = node.text_block.?;
    try expect(outlined.em < plain.em);
    try expect(face.lines(outlined.id)[1].width + 4 <= 112);
    try label.set(.outline, null);
    try label.set(.shrink, .{ .min_scale = 0.5 });
    try label.set(.w, .fill);

    const full = try face.layout(&.{ .style = style, .text = long, .wrap = .none, .max_width = null });
    defer face.release(full.id);
    const need = face.lines(full.id)[1].width;
    try equal(need, full.metrics.w);
    try label.set(.text, .{ .literal = long });
    _ = try screen.frame();
    const reduced = node.text_block.?;
    try equal(@floor(19 * (150 / need)), reduced.em);
    try expect(reduced.em < 19 and reduced.em > 10);
    const lines = face.lines(reduced.id);
    try equal(2, lines.len);
    try expect(lines[0].width < lines[1].width and lines[1].width <= 150);
    try approx(lines[1].bottom + 6, node.rect.h, 0.0001);
    try expect(node.rect.h < full.metrics.h + 6);

    // Changing a fixed sibling redistributes fill width and remeasures the label.
    try spacer.set(.w, .{ .px = 49 });
    _ = try screen.frame();
    try equal(@floor(19 * (117 / need)), node.text_block.?.em);
    try expect(node.text_block.?.em < reduced.em);
    try spacer.set(.w, .{ .px = 140 });
    _ = try screen.frame();
    const clamped = node.text_block.?;
    try equal(10, clamped.em);
    try expect(face.lines(clamped.id)[1].width > 26);
    try label.set(.style, "large");
    _ = try screen.frame();
    try equal(11, node.text_block.?.em);

    try label.set(.w, .{ .px = 100 });
    try label.set(.h, .{ .px = 70 });
    try label.set(.style, "body");
    _ = try screen.frame();
    const fixed = node.text_block.?;
    try expect(fixed.em < 19);
    const fixed_height = face.lines(fixed.id)[1].bottom;
    try approx(node.rect.y + 3 + (64 - fixed_height) / 2, fixed.y, 0.0001);
    try label.set(.w, .{ .fit = 0 });
    _ = try screen.frame();
    try equal(19, node.text_block.?.em);
    try approx(need + 8, node.rect.w, 0.0001);

    try label.set(.h, .{ .fit = 0 });
    try label.set(.max_w, 158);
    _ = try screen.frame();
    const capped = node.text_block.?;
    try equal(158, node.rect.w);
    try equal(reduced.em, capped.em);
    try expect(face.lines(capped.id)[1].width <= 150);
    try approx(face.lines(capped.id)[1].bottom + 6, node.rect.h, 0.0001);
    try label.set(.max_w, 250);
    _ = try screen.frame();
    try equal(19, node.text_block.?.em);
    try approx(need + 8, node.rect.w, 0.0001);
    try label.set(.text, .{ .literal = "-" });
    try label.set(.outline, .{ .width = 1 });
    _ = try screen.frame();
    try equal(19, node.text_block.?.em);
    try label.set(.outline, .{ .width = std.math.floatMax(f32) });
    _ = try screen.frame();
    try equal(10, node.text_block.?.em);
    try label.set(.outline, null);
    try label.set(.text, .{ .literal = long });
    try label.set(.max_w, null);

    try label.set(.w, .{ .px = 158 });
    try label.set(.h, .{ .fit = 0 });
    // Canvas stays 320 × 120, so an integer device em need not be an integer canvas em.
    screen.setCanvas(.{ 480, 180 }, null);
    _ = try screen.frame();
    try approx(@floor(19 * 1.5 * (150 / need)), node.text_block.?.em * 1.5, 0.0001);
    for (0..4) |i| {
        try label.set(.text, .{ .literal = if (i % 2 == 0) short else long });
        _ = try screen.frame();
    }
    const ui_bytes = ui_counts.allocated_bytes;
    const engine_bytes = engine_counts.allocated_bytes;
    const ui_allocations = ui_counts.allocations;
    const engine_allocations = engine_counts.allocations;
    for (0..64) |i| {
        try label.set(.text, .{ .literal = if (i % 2 == 0) short else long });
        const frame = try screen.frame();
        try equal(0, frame.uploads.len);
    }
    try equal(ui_bytes, ui_counts.allocated_bytes);
    try equal(engine_bytes, engine_counts.allocated_bytes);
    try equal(ui_allocations, ui_counts.allocations);
    try equal(engine_allocations, engine_counts.allocations);
    std.debug.print("Shrink {s}, 64 frames: 0 UI allocations, 0 text engine allocations, 0 glyph uploads\n", .{@tagName(mode)});

    // A stretch anchor forces the same rect after an authored width mode change.
    const stretched = screen.node(screen.runtime.find("Opaque").?);
    const stretched_node = screen.runtime.readNode(stretched.id).?;
    try stretched.set(.anchor, .stretch);
    try stretched.set(.wrap, .none);
    try stretched.set(.shrink, .{});
    try stretched.set(.text, .{ .literal = "WWWWWWWWWWWWWWWWWWWWWWW" });
    _ = try screen.frame();
    const stretched_rect = stretched_node.rect;
    try expect(stretched_node.text_block.?.em < 19);
    try stretched.set(.w, .{ .fit = 0 });
    _ = try screen.frame();
    try equal(stretched_rect, stretched_node.rect);
    try equal(19, stretched_node.text_block.?.em);

    const row = screen.node(screen.runtime.find("FitRow").?);
    try row.set(.layout, .free);
    try row.set(.w, .{ .fit = 0 });
    try spacer.set(.w, .{ .px = 158 });
    try label.set(.w, .fill);
    _ = try screen.frame();
    try equal(158, node.rect.w);
    try expect(node.text_block.?.em < 19);
    try approx(face.lines(node.text_block.?.id)[1].bottom + 6, node.rect.h, 0.0001);
    try expect((try screen.read(row.id)).rect.h >= node.rect.h);
}

test "v3 blob from 4f5455a retains text shrink and defaults rotation" {
    var project = try ui.Project.load(a, @embedFile("testdata/host/legacy-v3.uib"));
    defer project.deinit();
    try std.testing.expectEqual(@as(f32, 0), project.model.nodes[0].local.rotation);
    try std.testing.expectEqual(@as(f32, 0.5), project.model.nodes[0].local.text.?.shrink.?.min_scale);
}

test "rotated rich text transforms glyph and icon corners and picks links" {
    var fixture = try RichFixture.init();
    defer fixture.deinit();
    var screen = try fixture.project.create(a, "Rich", .{ .pixels = .{ 320, 120 }, .engine = fixture.engine.apiEngine() });
    defer screen.deinit();
    const label = screen.runtime.find("Label").?;
    try screen.node(label).set(.rotation, -90);
    const frame = try screen.frame();
    const block = screen.runtime.nodes[screen.runtime.slot(label).?].text_block.?;
    var lines = block.cursor(fixture.engine.apiEngine());
    const glyphs = fixture.engine.apiEngine().glyphs(block.id);
    const span = screen.commands(label).?;
    var icons: usize = 0;
    for (frame.list.commands[span.begin..span.end], glyphs, 0..) |cmd, glyph, i| {
        const dst = block.glyphRect(glyph, lines.offset(i, .glyph_end));
        const emitted = switch (cmd) {
            .quad => |q| blk: {
                icons += 1;
                break :blk .{ q.dst, q.affine.? };
            },
            .glyph => |g| .{ g.dst, g.affine.? },
            else => return error.UnexpectedCommand,
        };
        for ([_]f32{ 0, 1 }) |y| for ([_]f32{ 0, 1 }) |x| {
            const shear = if (cmd == .glyph) cmd.glyph.shear[if (y == 0) 0 else 1] else 0;
            const actual = emitted[1].point(emitted[0].x + x * emitted[0].w + shear, emitted[0].y + y * emitted[0].h);
            const local_x = dst.x + x * dst.w + shear;
            const local_y = dst.y + y * dst.h;
            try std.testing.expectApproxEqAbs(@as(f32, 36) - local_y, actual[0], 0.0001);
            try std.testing.expectApproxEqAbs(@as(f32, 4) + local_x, actual[1], 0.0001);
        };
    }
    try std.testing.expectEqual(@as(usize, 1), icons);

    // Move the same link into the clipping viewport by translating the rotated subtree.
    try screen.node(label).setPaintTransform(.{ .dx = 100, .dy = -50 });
    const cells = fixture.engine.apiEngine().linkCells(block.id);
    for (cells) |cell| {
        const x = block.x + (cell.left + cell.right) / 2;
        const y = block.y + (cell.top + cell.bottom) / 2;
        const hit = (try screen.linkAt(136 - y, x - 46)).?;
        try std.testing.expectEqual(label, hit.node);
        try std.testing.expectEqualStrings("details", screen.linkName(hit).?);
    }
    try std.testing.expect(cells.len != 0);
}

test "reserved text handles 1000 frames of new plain and rich values without allocation" {
    var ui_counts = std.testing.FailingAllocator.init(a, .{});
    // The engine passes this same allocator to the word cache, font tables and atlas.
    var text_counts = std.testing.FailingAllocator.init(a, .{});
    var engine = try shaped.Engine.init(text_counts.allocator(), .failing, .{
        .word_cache_sets = 2,
        .atlas = .{ .page_size = 512, .sdf_pages = 2, .bitmap_pages = 1 },
    });
    defer engine.deinit();
    _ = try engine.addStyle(.{ .name = "title", .fonts = shaped.bundled_fonts, .size = 16, .features = &.{"kern=1"} });
    _ = try engine.addStyle(.{ .name = "body", .fonts = shaped.bundled_fonts, .size = 16, .mode = .bitmap });

    var project = try ui.Project.load(a, @embedFile("host.uib"));
    defer project.deinit();
    var rich_project = try ui.Project.load(a, @embedFile("rich.uib"));
    defer rich_project.deinit();
    var screen = try project.create(ui_counts.allocator(), "List", .{ .pixels = .{ 240, 180 }, .engine = engine.apiEngine() });
    defer screen.deinit();
    var rich_screen = try rich_project.create(ui_counts.allocator(), "Rich", .{ .pixels = .{ 320, 120 }, .engine = engine.apiEngine() });
    defer rich_screen.deinit();

    const parent = screen.runtime.find("Rows").?;
    const title = screen.node(screen.runtime.find("Rows/Title").?);
    const argument_label = rich_screen.node(rich_screen.runtime.find("Arguments").?);
    try title.set(.text, .{ .literal = "0" });
    var labels: [6]ui.NodeHandle = undefined;
    try screen.reserve("Row", labels.len);
    for (&labels) |*label| label.* = screen.node(try screen.addItem(parent, "Row"));
    try labels[4].set(.wrap, .word);
    try labels[4].set(.max_lines, 1);
    try argument_label.set(.visible, true);

    const max_text_bytes = 144;
    const max_glyphs = 192;
    const wire_bytes = 512;
    const rich_cap: ui.rich.Capacity = .{ .text = max_text_bytes, .runs = 8, .styles = 8, .objects = 1, .links = 2, .slots = 1, .depth = 4 };
    try engine.reserveText(.{
        .classes = &.{
            .{ .max_text_bytes = 40, .max_glyphs = 40, .max_lines = 1, .layouts = 4 },
            .{
                .max_text_bytes = max_text_bytes,
                .max_glyphs = max_glyphs,
                .max_rich_styles = rich_cap.styles,
                .layouts = 2 * (labels.len + 2),
            },
        },
        .atlas_entries = 256,
    });
    try std.testing.expectEqual(0, engine.takeUploads().len);
    try title.reserveText(40, null);
    for (labels[0..5]) |label| try label.reserveText(wire_bytes, null);
    try labels[5].reserveText(40, null);
    try screen.reserveRichText(wire_bytes, rich_cap);
    const typed_argument: ui.host.TypedNode(&.{.text}, struct {}) = .{ .screen = &rich_screen, .id = argument_label.id };
    try typed_argument.reserveText(0, 40);
    try std.testing.expectEqual(40, rich_screen.runtime.readNode(argument_label.id).?.reserved_text.?.storage_bytes);
    try rich_screen.reserveRichText(wire_bytes, rich_cap);
    try screen.reserveCommands(800, 400);
    try rich_screen.reserveCommands(300, 240);

    try std.testing.expectEqualStrings("0", screen.runtime.readNode(title.id).?.p.text.?.str.literal);
    _ = try screen.frame();
    _ = try rich_screen.frame();
    const ui_bytes = ui_counts.allocated_bytes;
    const text_bytes = text_counts.allocated_bytes;
    const ui_calls = ui_counts.allocations;
    const text_calls = text_counts.allocations;
    const cache_misses = engine.stats().shaped_misses;

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const buffers = try rich_cap.alloc(arena.allocator());
    const warm_frames = 10;
    var saw_new_upload = false;
    var tracking_native = false;
    defer if (tracking_native) {
        _ = shaped.native_alloc.stop();
    };
    for (0..warm_frames + 1000) |i| {
        if (i == warm_frames) {
            shaped.native_alloc.start();
            tracking_native = true;
        }
        var digits_buf: [4]u8 = undefined;
        const digits = try std.fmt.bufPrint(&digits_buf, "{d:0>4}", .{if (i < warm_frames) i * 1111 else i - warm_frames + 1});
        var name: [40]u8 = "0000ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghij".*;
        @memcpy(name[0..digits.len], digits);
        var long_word: [136]u8 = @splat('x');
        @memcpy(long_word[0..digits.len], digits);
        var mixed: [80]u8 = undefined;
        var markup: [128]u8 = undefined;
        const tagged = try std.fmt.bufPrint(&markup, "<b><nobr><link=details>{s}</link></nobr></b>", .{digits});
        var diagnostics: ui.rich.Diagnostic = undefined;
        var value = try ui.rich.parse(tagged, .{}, @splat(null), buffers, &diagnostics);
        var decoration = [1]ui.text_api.RichStyle{value.attrs.styles[0]};
        decoration[0].underline = true;
        decoration[0].strike = true;
        value.attrs.styles = &decoration;

        try title.set(.text, .{ .literal = digits });
        try labels[0].set(.text, .{ .literal = &name });
        try labels[1].set(.text, .{ .literal = try std.fmt.bufPrint(&mixed, "{s} Tiếng Việt 日本語", .{digits}) });
        try labels[2].set(.text, .{ .literal = &long_word });
        try labels[3].setRich(value);
        try labels[4].set(.text, .{ .literal = try std.fmt.bufPrint(&mixed, "{s} many words that wrap on the second line\nlast", .{digits}) });
        try labels[5].set(.text, .{ .literal = digits });
        var args: ui.rich.Arguments = @splat(null);
        args[0] = &name;
        try argument_label.setTextArgs(&args);

        const frame = try screen.frame();
        if (i < warm_frames) saw_new_upload = saw_new_upload or frame.uploads.len != 0;
        if (i >= warm_frames) try std.testing.expectEqual(0, frame.uploads.len);
        const rich_range = screen.commands(labels[3].id).?;
        try std.testing.expectEqual(3 * digits.len, rich_range.end - rich_range.begin);
        const wrapped = screen.runtime.readNode(labels[4].id).?.text_cache[0].?.layout;
        try std.testing.expect(wrapped.metrics.truncated);
        _ = try rich_screen.frame();
    }
    try std.testing.expectEqual(0, engine.stats().reserve_misses);
    for ([_]ui.NodeHandle{ title, labels[2], argument_label }) |label| {
        const live = label.screen.runtime.readNode(label.id).?.text_cache[0].?.layout.id;
        try std.testing.expect(engine.isReserved(live));
    }
    const native = shaped.native_alloc.stop();
    tracking_native = false;
    try std.testing.expectEqual(0, native.calls);
    try std.testing.expectEqual(0, native.bytes);
    try screen.removeItem(labels[5].id);
    labels[5] = screen.node(try screen.addItem(parent, "Row"));
    try labels[5].set(.text, .{ .literal = "0000" });
    _ = try screen.frame();
    try std.testing.expect(saw_new_upload);
    try std.testing.expect(engine.stats().shaped_misses - cache_misses >= 1000);
    try std.testing.expectEqual(ui_calls, ui_counts.allocations);
    try std.testing.expectEqual(text_calls, text_counts.allocations);
    try std.testing.expectEqual(ui_bytes, ui_counts.allocated_bytes);
    try std.testing.expectEqual(text_bytes, text_counts.allocated_bytes);

    const fixed_label = labels[2];
    try fixed_label.reserveText(0, null);
    const over_capacity: [80]u8 = @splat('x');
    try title.set(.text, .{ .literal = &over_capacity });
    _ = try screen.frame();
    const overflow_layout = screen.runtime.readNode(title.id).?.text_cache[0].?.layout.id;
    try std.testing.expect(engine.isReserved(overflow_layout));
    const fixed_layout = screen.runtime.readNode(fixed_label.id).?.text_cache[0].?.layout.id;
    try std.testing.expect(engine.isReserved(fixed_layout));
    try std.testing.expectEqual(0, engine.stats().reserve_misses);
    try std.testing.expectEqual(text_bytes, text_counts.allocated_bytes);
    const grown = screen.commands(title.id).?;
    try std.testing.expectEqual(over_capacity.len, grown.end - grown.begin);

    const beyond_scratch: [600]u8 = @splat('x');
    try title.set(.text, .{ .literal = &beyond_scratch });
    _ = try screen.frame();
    try std.testing.expect(ui_counts.allocated_bytes > ui_bytes);
    const large_layout = screen.runtime.readNode(title.id).?.text_cache[0].?.layout.id;
    try std.testing.expect(!engine.isReserved(large_layout));
    try std.testing.expect(engine.stats().reserve_misses > 0);
    const large_range = screen.commands(title.id).?;
    try std.testing.expectEqual(beyond_scratch.len, large_range.end - large_range.begin);
}

test "default text reserve and 1600 live layouts across 32 screens stay within budget" {
    const mib = 1024 * 1024;
    var counts = std.testing.FailingAllocator.init(a, .{});
    var engine = try shaped.Engine.init(counts.allocator(), .failing, .{});
    defer engine.deinit();
    _ = try engine.addStyle(.{ .name = "title", .fonts = shaped.bundled_fonts, .size = 16, .features = &.{"kern=1"} });
    _ = try engine.addStyle(.{ .name = "body", .fonts = shaped.bundled_fonts, .size = 16, .mode = .bitmap });
    const init_bytes = counts.allocated_bytes - counts.freed_bytes;
    const init_calls = counts.allocations;
    try engine.reserveText(.{
        .max_text_bytes = 64,
        .max_glyphs = 64,
        .max_lines = 2,
        .layouts = 40,
        .atlas_entries = 513,
    });
    const doc_bytes = counts.allocated_bytes - counts.freed_bytes;
    const reserve_bytes = doc_bytes - init_bytes;
    std.debug.print("Doc reserve: {d} live bytes and {d} allocations (engine + reserve: {d} bytes and {d} allocations)\n", .{
        reserve_bytes, counts.allocations - init_calls, doc_bytes, counts.allocations,
    });
    // The default reserve uses 5.01 MiB, leaving 16.4% headroom.
    try std.testing.expect(reserve_bytes < 6 * mib);
    try std.testing.expect(counts.allocations - init_calls < 240);

    const screen_count = 32;
    const labels = [_][]const u8{
        "1:42",
        "Lv. 17",
        "Settings",
        "Play",
        "Load game",
        "New profile",
        "Accessibility",
        "Sound effects",
        "Music volume",
        "80%",
        "V-Sync",
        "Full screen",
        "Resolution",
        "1920 × 1080",
        "Reset to defaults",
        "Apply changes",
        "Cancel",
        "Continue",
        "Pause",
        "Return to main menu",
        "Chapter 3",
        "The Lost Observatory",
        "Next objective",
        "Find the eastern gate",
        "Checkpoint reached",
        "Waiting for players…",
        "3 / 8",
        "Ready",
        "Party leader",
        "Invite a friend",
        "Offline",
        "Connection restored",
        "Try again",
        "+250 XP",
        "12,480",
        "High score",
        "Time remaining",
        "Bonus ×2",
        "Attack +15%",
        "Defense −8%",
        "An Nguyễn",
        "Đi tiếp",
        "Tiếng Việt",
        "Résumé",
        "Déjà vu",
        "© Hexpion",
        "♥ 4 / 5",
        "Page 2 of 12",
        "Save and exit",
        "Hold to confirm",
    };
    const labels_per_screen = labels.len;
    const dynamic_per_screen = 2;
    try engine.reserveText(.{
        .max_text_bytes = 64,
        .max_glyphs = 64,
        .max_lines = 2,
        .max_rich_styles = 8,
        .max_objects = 2,
        .layouts = 2 * dynamic_per_screen * screen_count + 1,
        .atlas_entries = 513,
    });
    var nodes: [labels_per_screen + 1]ui.uib.Node = undefined;
    nodes[0] = .{ .end = nodes.len, .component = null, .local = .{ .name = "Root" } };
    var names: [labels_per_screen][16]u8 = undefined;
    for (nodes[1..], &names, 1..) |*node, *name, index| {
        node.* = .{
            .end = @intCast(index + 1),
            .component = null,
            .local = .{
                .name = try std.fmt.bufPrint(name, "Label{d}", .{index}),
                .text = .{ .style = if (index % 2 == 0) "body" else "title", .str = .{ .literal = labels[index - 1] } },
            },
        };
    }
    const docs = [_]ui.uib.Document{.{
        .name = "Screen",
        .kind = .screen,
        .canvas = .{ 240, 180 },
        .base = null,
        .root = 0,
        .exposes = &.{},
        .states = &.{},
        .behaviors = &.{},
    }};
    var project: ui.Project = .{
        .arena = .init(a),
        .model = .{ .nodes = &nodes, .textures = &.{}, .documents = &docs },
        .content_hash = 0,
    };
    defer project.deinit();

    var ui_counts = std.testing.FailingAllocator.init(a, .{});
    var screens: [screen_count]ui.Screen = undefined;
    var opened: usize = 0;
    defer for (screens[0..opened]) |*screen| screen.deinit();
    for (&screens) |*screen| {
        screen.* = try project.create(ui_counts.allocator(), "Screen", .{ .pixels = .{ 240, 180 }, .engine = engine.apiEngine() });
        opened += 1;
        for (nodes[1 .. dynamic_per_screen + 1]) |node| {
            try screen.node(screen.runtime.find(node.local.name).?).reserveText(64, null);
        }
        _ = try screen.frame();
        for (nodes[1..]) |node| {
            const live_node = screen.runtime.readNode(screen.runtime.find(node.local.name).?).?;
            try std.testing.expect(live_node.text_cache[0] != null);
        }
    }
    const text_bytes = counts.allocated_bytes - counts.freed_bytes;
    const ui_bytes = ui_counts.allocated_bytes - ui_counts.freed_bytes;
    std.debug.print("32 screens, 1600 live layouts: text {d} bytes / {d} allocations; UI {d} bytes / {d} allocations\n", .{
        text_bytes, counts.allocations, ui_bytes, ui_counts.allocations,
    });
    // The mixed-label fixture uses 15.81 MiB, leaving 12.2% headroom.
    try std.testing.expect(text_bytes + ui_bytes < 18 * mib);
    try std.testing.expect(counts.allocations < 6500);
}

test "hot reload carries rich text written with setRich and text arguments through a real engine" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const gold = @embedFile("testdata/rich/Gold.ui.zon");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "Rich.ui.zon", .data = @embedFile("testdata/rich/Rich.ui.zon") });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "Gold.ui.zon", .data = gold });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "gem.png", .data = @embedFile("testdata/rich/gem.png") });
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", scratch);
    var diag: std.zon.parse.Diagnostics = undefined;
    const names = try std.zon.parse.fromSlice(ui.bake.RichNames, .{
        .gpa = a,
        .arena = scratch,
        .source = @embedFile("testdata/rich/names.zon"),
        .diagnostics = &diag,
    });
    var sink: std.Io.Writer.Allocating = .init(a);
    defer sink.deinit();
    var hot = try ui.HotReload.init(a, std.testing.io, .{ .dir = dir, .rich_names = names }, &sink.writer);
    defer hot.deinit();

    const assets: []const shaped.FontAsset = &.{.{ .path = "fixture.ttf", .bytes = @embedFile("testdata/rich/fixture.ttf") }};
    const files: []const shaped.FontFile = &.{.{ .path = "fixture.ttf" }};
    var engine = try shaped.Engine.init(a, .failing, .{ .assets = assets, .default_fonts = files });
    defer engine.deinit();
    _ = try engine.addStyle(.{ .name = "body", .fonts = files, .size = 19 });
    const options: ui.host.Options = .{ .pixels = .{ 320, 120 }, .engine = engine.apiEngine() };
    var screen: ui.Screen = undefined;
    try hot.create(a, &screen, "Rich", options, null, null);
    defer screen.deinit();

    const capacity: ui.rich.Capacity = .{ .text = 64, .runs = 2, .styles = 2, .objects = 0, .links = 0, .slots = 0, .depth = 2 };
    var builder = ui.host.rich.Builder.init(try capacity.alloc(scratch));
    try builder.push(.{ .underline = true });
    try builder.text("Written");
    try builder.pop();
    const label = screen.node(screen.runtime.find("Label").?);
    // The authored label is a localized template (it has a key); setRich replaces it with a keyless wire.
    try label.setRich(builder.result());
    const argument = "<b>literal</b>";
    var args: ui.rich.Arguments = @splat(null);
    args[0] = argument;
    const arguments = screen.node(screen.runtime.find("Arguments").?);
    try arguments.set(.visible, true);
    try arguments.setTextArgs(&args);
    args[0] = null;
    const before = try screen.frame();
    const label_before = before.list.commands.len;
    const wire_before = try scratch.dupe(u8, screen.runtime.readNode(label.id).?.p.text.?.str.baked_rich.wire);

    // Any source change swaps the screens.
    const edited = try std.mem.replaceOwned(u8, scratch, gold, ".w = 96", ".w = 97");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "Gold.ui.zon", .data = edited });
    try std.testing.expectEqual(ui.reload.Outcome.reloaded, hot.check());
    try std.testing.expectEqual(@as(u32, 3), hot.report.carried);
    try std.testing.expectEqual(@as(u32, 0), hot.report.dropped);

    const now = screen.runtime.readNode(screen.runtime.find("Label").?).?;
    try std.testing.expectEqualSlices(u8, wire_before, now.p.text.?.str.baked_rich.wire);
    try std.testing.expect(now.p.text.?.str.baked_rich.key == null);
    const argument_node = screen.runtime.readNode(screen.runtime.find("Arguments").?).?;
    try std.testing.expectEqualStrings(argument, argument_node.text_args.?.table[0].?);
    const after = try screen.frame();
    try std.testing.expectEqual(label_before, after.list.commands.len);
    const span = screen.commands(screen.runtime.find("Arguments").?).?;
    try std.testing.expectEqual(argument.len, span.end - span.begin);
}

fn number(value: std.json.Value) f64 {
    return switch (value) {
        .integer => |i| @floatFromInt(i),
        .float => |x| x,
        else => unreachable,
    };
}

test "ui-shot --rects lists each named node with its path and rectangle in shot pixels" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var diag: std.zon.parse.Diagnostics = undefined;
    const catalog = try ui.fonts.Catalog.parse(.{ .gpa = a, .arena = arena.allocator(), .source = @embedFile("host.fonts.zon"), .diagnostics = &diag });
    var project = try ui.Project.loadWithCatalog(a, @embedFile("host.uib"), catalog);
    defer project.deinit();
    var engine = try catalog.createEngine(shaped, a, project, shaped.bundled_assets, .{});
    defer engine.deinit();
    var screen = try bindings.screens.List.create(project, a, .{ .pixels = .{ 480, 360 }, .engine = engine.apiEngine() });
    defer screen.deinit();
    const nodes = try bindings.screens.List.nodes(&screen);
    _ = try bindings.components.Row.add(&screen, nodes.@"/Rows"().id);
    _ = try screen.frame();

    var json: std.Io.Writer.Allocating = .init(a);
    defer json.deinit();
    try shot_view.writeRects(&json.writer, a, &screen.runtime, .{ 480, 360 });
    const parsed = try std.json.parseFromSlice(std.json.Value, a, json.written(), .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqual(@as(f64, 480), number(root.get("size").?.array.items[0]));
    const listed = root.get("nodes").?.object;
    // The root is the canvas, and the first Row is named like the item it adds.
    try std.testing.expect(listed.get("Root") == null);
    const rows = listed.get("Rows").?.array.items;
    const title = listed.get("Rows/Title").?.array.items;
    // The List canvas is 240 x 180 and the shot 480 x 360: the 20 px Title is 40 px in the shot.
    try std.testing.expectEqual(@as(f64, 2), number(root.get("scale").?));
    try std.testing.expectEqual(@as(f64, 40), number(title[3]));
    try std.testing.expect(number(title[1]) >= number(rows[1]) and number(title[0]) >= number(rows[0]));
    try std.testing.expect(listed.get("Rows/Row") != null);
}

test "ui-shot clip options: --at, the NAME@SECONDS alias and a contact sheet" {
    var o: shot_view.ClipOptions = .{};
    try o.setClip("intro");
    try o.setAt("0.5");
    try o.validate(false);
    try std.testing.expectEqualStrings("intro", o.name.?);
    try std.testing.expectEqual(@as(f32, 0.5), o.at.?);

    var alias: shot_view.ClipOptions = .{};
    try alias.setClip("intro@0.25");
    try alias.validate(false);
    try std.testing.expectEqualStrings("intro", alias.name.?);
    try std.testing.expectEqual(@as(f32, 0.25), alias.at.?);
    try std.testing.expectError(error.ClipOptionsConflict, alias.setAt("1"));

    var sheet: shot_view.ClipOptions = .{};
    try sheet.setClip("intro");
    try sheet.setFrames("6");
    try sheet.validate(false);
    try std.testing.expectError(error.ClipOptionsConflict, sheet.validate(true));
    try sheet.setAt("1");
    try std.testing.expectError(error.ClipOptionsConflict, sheet.validate(false));

    var lone: shot_view.ClipOptions = .{};
    try lone.setAt("1");
    try std.testing.expectError(error.ClipOptionsNeedClip, lone.validate(false));
    var bad: shot_view.ClipOptions = .{};
    try std.testing.expectError(error.InvalidAt, bad.setClip("x@-1"));
    try std.testing.expectError(error.InvalidAt, bad.setAt("nan"));
    try std.testing.expectError(error.InvalidFrames, bad.setFrames("0"));
    try std.testing.expectError(error.InvalidFrames, bad.setFrames("65"));
    try std.testing.expectError(error.InvalidClip, bad.setClip(""));
}

test "a contact sheet spaces its frames evenly and labels each cell" {
    try std.testing.expectEqual(@as(f32, 0), shot_view.sheetTime(2, 0, 1));
    try std.testing.expectEqual(@as(f32, 0), shot_view.sheetTime(2, 0, 5));
    try std.testing.expectEqual(@as(f32, 1), shot_view.sheetTime(2, 2, 5));
    try std.testing.expectEqual(@as(f32, 2), shot_view.sheetTime(2, 4, 5));

    const sheet = try shot_view.ContactSheet.init(6, 120, 90);
    try std.testing.expect(sheet.cols * sheet.rows >= 6);
    const pixels = try sheet.alloc(a);
    defer a.free(pixels);
    try std.testing.expectEqual(@as(usize, sheet.width * sheet.height * 4), pixels.len);
    const frame = try a.alloc(u8, 120 * 90 * 4);
    defer a.free(frame);
    @memset(frame, 200);
    var before: usize = 0;
    for (pixels) |byte| before += @intFromBool(byte == 235);
    try std.testing.expectEqual(@as(usize, 0), before);
    for (0..6) |i| sheet.put(pixels, i, frame, shot_view.sheetTime(1, i, 6));
    // A frame is copied whole, and the time under it draws some ink.
    var copied: usize = 0;
    var ink: usize = 0;
    var i: usize = 0;
    while (i < pixels.len) : (i += 4) {
        copied += @intFromBool(pixels[i] == 200 and pixels[i + 1] == 200);
        ink += @intFromBool(pixels[i] == 235);
    }
    try std.testing.expectEqual(@as(usize, 6 * 120 * 90), copied);
    try std.testing.expect(ink > 6 * 20);

    // A frame narrower than its label clips the label instead of writing outside the cell.
    const narrow = try shot_view.ContactSheet.init(2, 20, 20);
    const small = try narrow.alloc(a);
    defer a.free(small);
    const cell = try a.alloc(u8, 20 * 20 * 4);
    defer a.free(cell);
    @memset(cell, 0);
    narrow.put(small, 1, cell, 12.34);

    // A sheet past the PNG export's limit is refused, and the multiplication cannot wrap.
    try std.testing.expectError(error.SheetTooLarge, shot_view.ContactSheet.init(64, 4096, 4096));
    try std.testing.expectError(error.SheetTooLarge, shot_view.ContactSheet.init(2, 4294967295, 4294967295));
    _ = try shot_view.ContactSheet.init(1, 16000, 16000);
}
