//! A `.ui.zon` text node bound to a loc key renders the translation after `setLocale`, headless.
//! The catalogs are baked by gk-loc-bake from tests/fixtures/loc/src.

const std = @import("std");
const ui = @import("gk_ui");
const shaped = @import("gk_ui_text");
const loc = @import("gk_loc");
const a = std.testing.allocator;

const en_blob = @embedFile("loc_en.gkloc");
const vi_blob = @embedFile("loc_vi.gkloc");
const ja_blob = @embedFile("loc_ja.gkloc");

const Bridge = ui.LocBridge(loc.Catalog);

fn glyphCount(screen: *ui.Screen, frame: ui.Frame, name: []const u8) usize {
    const span = screen.commands(screen.runtime.find(name).?).?;
    var n: usize = 0;
    for (frame.list.commands[span.begin..span.end]) |command| {
        if (command == .glyph) n += 1;
    }
    return n;
}

fn richText(arena: std.mem.Allocator, screen: *ui.Screen, name: []const u8) ![]const u8 {
    const node = screen.runtime.readNode(screen.runtime.find(name).?).?;
    const wire = node.text_block.?.rich_wire orelse return error.NoRichWire;
    const capacity = try ui.rich_wire.capacity(wire);
    const parsed = try ui.rich_wire.decode(wire, try capacity.alloc(arena));
    return parsed.text;
}

test "a loc key renders the Vietnamese string through setLocale" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var diag: std.zon.parse.Diagnostics = undefined;
    const catalog = try ui.fonts.Catalog.parse(.{
        .gpa = a,
        .arena = arena.allocator(),
        .source = @embedFile("loc.fonts.zon"),
        .diagnostics = &diag,
    });
    var project = try ui.Project.loadWithCatalog(a, @embedFile("loc.uib"), catalog);
    defer project.deinit();
    var engine = try catalog.createEngine(shaped, a, project, shaped.bundled_assets, .{});
    defer engine.deinit();
    var screen = try project.create(a, "Loc", .{ .pixels = .{ 320, 160 }, .engine = engine.apiEngine() });
    defer screen.deinit();

    // Without a locale the key itself is shown, and the rich node falls back to its baked source.
    const bare = try screen.frame();
    try std.testing.expectEqual(@as(usize, "UI.play".len), glyphCount(&screen, bare, "Play"));
    try std.testing.expectEqualStrings("Tap Play to start", try richText(arena.allocator(), &screen, "Hint"));

    var en = try loc.Catalog.load(en_blob);
    var vi = try loc.Catalog.load(vi_blob);
    var ja = try loc.Catalog.load(ja_blob);
    // The game's names for the fixture's `<style=info>` and `<icon=gold/>`; without them those two entries are rejected.
    const names: ui.rich.Names = .{
        .styles = &.{.{ .name = "info", .value = 0 }},
        .icons = &.{.{ .name = "gold", .value = .{ .id = 0 } }},
    };
    var unnamed = try Bridge.init(a, &en, .{});
    try std.testing.expectEqual(@as(u32, 2), unnamed.rejected);
    unnamed.deinit();
    var bridge = try Bridge.init(a, &en, names);
    defer bridge.deinit();
    try std.testing.expectEqual(@as(u32, 0), bridge.rejected);

    screen.setLocale("en", false, bridge.localize());
    const english = try screen.frame();
    try std.testing.expectEqual(@as(usize, 4), glyphCount(&screen, english, "Play"));
    try std.testing.expectEqualStrings("Tap Play to start", try richText(arena.allocator(), &screen, "Hint"));

    try bridge.retarget(&vi);
    screen.setLocale("vi-VN", false, bridge.localize());
    const vietnamese = try screen.frame();
    try std.testing.expectEqual(@as(usize, 4), glyphCount(&screen, vietnamese, "Play"));
    try std.testing.expectEqualStrings("Ch\u{1a1}i", vi.textByName("UI.play"));
    try std.testing.expectEqualStrings("Ch\u{1ea1}m Ch\u{1a1}i \u{111}\u{1ec3} b\u{1eaf}t \u{111}\u{1ea7}u", try richText(arena.allocator(), &screen, "Hint"));
    // A missing translation shows the source-language text, not the key.
    try std.testing.expectEqual(@as(usize, "Settings".len), glyphCount(&screen, vietnamese, "Settings"));
    try std.testing.expect(vi.isMissing(vi.find("UI.settings").?));

    try bridge.retarget(&ja);
    screen.setLocale("ja", false, bridge.localize());
    _ = try screen.frame();
    try std.testing.expectEqualStrings("\u{30d7}\u{30ec}\u{30a4}\u{3092}\u{30bf}\u{30c3}\u{30d7}\u{3057}\u{3066}\u{958b}\u{59cb}", try richText(arena.allocator(), &screen, "Hint"));
}
