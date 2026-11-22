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

const names: ui.rich.Names = .{
    // The game's names for the fixture's `<style=info>` and `<icon=gold/>`; without them those two entries are rejected.
    .styles = &.{.{ .name = "info", .value = 0 }},
    .icons = &.{.{ .name = "gold", .value = .{ .id = 0 } }},
};

/// A project and a text engine for the fixture. Initialised in place: screens point into it.
const Env = struct {
    arena: std.heap.ArenaAllocator,
    project: ui.Project,
    engine: shaped.Engine,

    fn init(env: *Env) !void {
        env.arena = std.heap.ArenaAllocator.init(a);
        errdefer env.arena.deinit();
        var diag: std.zon.parse.Diagnostics = undefined;
        const catalog = try ui.fonts.Catalog.parse(.{
            .gpa = a,
            .arena = env.arena.allocator(),
            .source = @embedFile("loc.fonts.zon"),
            .diagnostics = &diag,
        });
        env.project = try ui.Project.loadWithCatalog(a, @embedFile("loc.uib"), catalog);
        errdefer env.project.deinit();
        env.engine = try catalog.createEngine(shaped, a, env.project, shaped.bundled_assets, .{});
    }

    fn deinit(env: *Env) void {
        env.engine.deinit();
        env.project.deinit();
        env.arena.deinit();
    }

    fn screen(env: *Env) !ui.Screen {
        return env.project.create(a, "Loc", .{ .pixels = .{ 320, 160 }, .engine = env.engine.apiEngine() });
    }
};

/// The name of the link under the first x along the Help node's row that hits one.
fn tapHelpLink(screen: *ui.Screen) !?[]const u8 {
    var x: f32 = 16;
    while (x < 300) : (x += 3) {
        if (try screen.linkAt(x, 136)) |target| return screen.linkName(target);
    }
    return null;
}

test "a loc key renders the Vietnamese string through attach and switchTo" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    var screen = try env.screen();
    defer screen.deinit();
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();

    // Without a locale the key itself is shown, and the rich node falls back to its baked source.
    const bare = try screen.frame();
    try std.testing.expectEqual(@as(usize, "UI.play".len), glyphCount(&screen, bare, "Play"));
    try std.testing.expectEqualStrings("Tap Play to start", try richText(scratch.allocator(), &screen, "Hint"));

    var en = try loc.Catalog.load(en_blob);
    var vi = try loc.Catalog.load(vi_blob);
    var ja = try loc.Catalog.load(ja_blob);
    var unnamed = try Bridge.init(a, &en, "en", false, .{});
    try std.testing.expectEqual(@as(u32, 2), unnamed.rejected());
    unnamed.deinit();
    var bridge = try Bridge.init(a, &en, "en", false, names);
    defer bridge.deinit();
    try std.testing.expectEqual(@as(u32, 0), bridge.rejected());
    try bridge.attach(&screen);

    const english = try screen.frame();
    try std.testing.expectEqual(@as(usize, 4), glyphCount(&screen, english, "Play"));
    try std.testing.expectEqualStrings("Tap Play to start", try richText(scratch.allocator(), &screen, "Hint"));

    try bridge.switchTo(&vi, "vi-VN", false);
    const vietnamese = try screen.frame();
    try std.testing.expectEqual(@as(usize, 4), glyphCount(&screen, vietnamese, "Play"));
    try std.testing.expectEqualStrings("Ch\u{1a1}i", vi.textByName("UI.play"));
    try std.testing.expectEqualStrings("Ch\u{1ea1}m Ch\u{1a1}i \u{111}\u{1ec3} b\u{1eaf}t \u{111}\u{1ea7}u", try richText(scratch.allocator(), &screen, "Hint"));
    // A missing translation shows the source-language text, not the key.
    try std.testing.expectEqual(@as(usize, "Settings".len), glyphCount(&screen, vietnamese, "Settings"));
    try std.testing.expect(vi.isMissing(vi.find("UI.settings").?));

    try bridge.switchTo(&ja, "ja", false);
    _ = try screen.frame();
    try std.testing.expectEqualStrings("\u{30d7}\u{30ec}\u{30a4}\u{3092}\u{30bf}\u{30c3}\u{30d7}\u{3057}\u{3066}\u{958b}\u{59cb}", try richText(scratch.allocator(), &screen, "Hint"));
}

test "two screens follow a switch and a link tap on the second still resolves" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    var first = try env.screen();
    defer first.deinit();
    var second = try env.screen();
    defer second.deinit();
    var en = try loc.Catalog.load(en_blob);
    var vi = try loc.Catalog.load(vi_blob);
    var bridge = try Bridge.init(a, &en, "en", false, names);
    defer bridge.deinit();
    try bridge.attach(&first);
    try bridge.attach(&second);
    _ = try first.frame();
    _ = try second.frame();
    try std.testing.expectEqualStrings("help", (try tapHelpLink(&second)).?);

    // The old state (and the wires both screens cached) is freed during the switch; the testing allocator poisons it.
    try bridge.switchTo(&vi, "vi-VN", false);
    _ = try first.frame();
    _ = try second.frame();
    try std.testing.expectEqualStrings("help", (try tapHelpLink(&second)).?);
    try std.testing.expectEqualStrings("help", (try tapHelpLink(&first)).?);
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    try std.testing.expectEqualStrings("Nh\u{1ea5}n v\u{e0}o \u{111}\u{e2}y \u{111}\u{1ec3} xem tr\u{1ee3} gi\u{fa}p", try richText(scratch.allocator(), &second, "Help"));
}

test "a switch that runs out of memory leaves the old language working" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    var screen = try env.screen();
    defer screen.deinit();
    var en = try loc.Catalog.load(en_blob);
    var vi = try loc.Catalog.load(vi_blob);
    var failing = std.testing.FailingAllocator.init(a, .{});
    var bridge = try Bridge.init(failing.allocator(), &en, "en", false, names);
    defer bridge.deinit();
    try bridge.attach(&screen);
    _ = try screen.frame();
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();

    // Fail the n-th allocation of the switch for n = 0, 1, ...; every failure must leave English intact.
    var failures: usize = 0;
    while (true) : (failures += 1) {
        failing.fail_index = failing.alloc_index + failures;
        bridge.switchTo(&vi, "vi-VN", false) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqualStrings("en", bridge.language());
            _ = try screen.frame();
            try std.testing.expectEqualStrings("Tap Play to start", try richText(scratch.allocator(), &screen, "Hint"));
            try std.testing.expectEqualStrings("help", (try tapHelpLink(&screen)).?);
            continue;
        };
        break;
    }
    try std.testing.expect(failures > 0);
    failing.fail_index = std.math.maxInt(usize);
    try std.testing.expectEqualStrings("vi-VN", bridge.language());
    _ = try screen.frame();
    try std.testing.expectEqualStrings("Ch\u{1ea1}m Ch\u{1a1}i \u{111}\u{1ec3} b\u{1eaf}t \u{111}\u{1ea7}u", try richText(scratch.allocator(), &screen, "Hint"));
}

test "a detached screen shows keys and baked sources, and later switches leave it alone" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    var kept = try env.screen();
    defer kept.deinit();
    var dropped = try env.screen();
    defer dropped.deinit();
    var en = try loc.Catalog.load(en_blob);
    var vi = try loc.Catalog.load(vi_blob);
    var bridge = try Bridge.init(a, &en, "en", false, names);
    defer bridge.deinit();
    try bridge.attach(&kept);
    try bridge.attach(&dropped);
    _ = try dropped.frame();
    try std.testing.expect(dropped.localizer != null);
    bridge.detach(&dropped);
    try std.testing.expect(dropped.localizer == null);
    bridge.detach(&dropped); // detaching twice is harmless
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const frame = try dropped.frame();
    try std.testing.expectEqual(@as(usize, "UI.play".len), glyphCount(&dropped, frame, "Play"));
    try std.testing.expectEqualStrings("Tap Play to start", try richText(scratch.allocator(), &dropped, "Hint"));

    try bridge.switchTo(&vi, "vi-VN", false);
    const after = try dropped.frame();
    try std.testing.expectEqual(@as(usize, "UI.play".len), glyphCount(&dropped, after, "Play"));
    _ = try kept.frame();
    try std.testing.expectEqualStrings("Ch\u{1ea1}m Ch\u{1a1}i \u{111}\u{1ec3} b\u{1eaf}t \u{111}\u{1ea7}u", try richText(scratch.allocator(), &kept, "Hint"));
}
