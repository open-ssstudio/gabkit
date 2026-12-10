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

/// The text a node shows once its template's slots take the arguments set with `setTextArgs`.
fn shown(arena: std.mem.Allocator, screen: *ui.Screen, name: []const u8) ![]const u8 {
    const node = screen.runtime.readNode(screen.runtime.find(name).?).?;
    const wire = node.text_block.?.rich_wire orelse return error.NoRichWire;
    var capacity = try ui.rich_wire.capacity(wire);
    const parsed = try ui.rich_wire.decode(wire, try capacity.alloc(arena));
    const table = &node.text_args.?.table;
    capacity.text = parsed.text.len;
    for (parsed.slots) |slot| capacity.text += if (table[slot.index]) |arg| arg.len else 0;
    return (try ui.rich.substitute(parsed, table.*, try capacity.alloc(arena))).text;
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

test "a {0:P} value is formatted for the active locale and shown through setTextArgs" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    var screen = try env.screen();
    defer screen.deinit();
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const bonus = screen.runtime.find("Bonus").?;

    // A template written in the .ui.zon with specifiers, filled with plain strings, inserts them as they are.
    var plain: [10]?[]const u8 = @splat(null);
    plain[0] = "25%";
    plain[1] = "1";
    plain[2] = "2";
    try screen.runtime.setTextArgs(bonus, &plain);
    _ = try screen.frame();
    try std.testing.expectEqualStrings("Bonus 25% on 1 gold (rank 2)", try shown(scratch.allocator(), &screen, "Bonus"));

    // German: a catalog built here with the fixture's schema for this one key, and German symbols.
    const de_blob = try loc.Builder.build(scratch.allocator(), .{
        .locale = "de-DE",
        .source_locale = "en",
        .numbers = .{ .decimal = ",", .group = ".", .percent = "{} %" },
        .tables = &.{.{ .name = "Combat", .entries = &.{.{ .key = "bonus", .markup = "Bonus {0:P} bei {1:N1} Gold (Rang {2:D3})" }} }},
    });
    var en = try loc.Catalog.load(en_blob);
    var vi = try loc.Catalog.load(vi_blob);
    var de = try loc.Catalog.load(de_blob);
    var bridge = try Bridge.init(a, &en, "en", false, names);
    defer bridge.deinit();
    try bridge.attach(&screen);

    // The game formats typed values with the active catalog (what the generated text_args does) and hands over strings.
    var out: loc.TextArgs = undefined;
    var buf: [64]u8 = undefined;
    const expected = [_]struct { catalog: *loc.Catalog, tag: []const u8, text: []const u8 }{
        .{ .catalog = &en, .tag = "en", .text = "Bonus 25.5% on 12,345.6 gold (rank 007)" },
        .{ .catalog = &vi, .tag = "vi-VN", .text = "Th\u{1b0}\u{1edf}ng 25,5% cho 12.345,6 v\u{e0}ng (h\u{1ea1}ng 007)" },
        .{ .catalog = &de, .tag = "de-DE", .text = "Bonus 25,5 % bei 12.345,6 Gold (Rang 007)" },
    };
    for (expected) |e| {
        try bridge.switchTo(e.catalog, e.tag, false);
        const id = e.catalog.find("Combat.bonus").?;
        try e.catalog.textArgs(id, &.{ .{ .float = 0.255 }, .{ .float = 12345.6 }, .{ .int = 7 } }, &out, &buf);
        try screen.runtime.setTextArgs(bonus, &out);
        _ = try screen.frame();
        try std.testing.expectEqualStrings(e.text, try shown(scratch.allocator(), &screen, "Bonus"));
    }
}

/// Forwards to a real engine and counts the layouts the screens ask for.
const CountingEngine = struct {
    inner: ui.text_api.Engine,
    layouts: usize = 0,

    const api = ui.text_api;
    const vtable: api.Engine.VTable = .{
        .style = style,
        .layout = layout,
        .glyphs = glyphs,
        .richGlyphs = richGlyphs,
        .lines = lines,
        .linkCells = linkCells,
        .caretStops = caretStops,
        .release = release,
        .atlasInfo = atlasInfo,
        .takeUploads = takeUploads,
    };

    fn cast(ptr: *anyopaque) *CountingEngine {
        return @ptrCast(@alignCast(ptr));
    }
    fn engine(self: *CountingEngine) api.Engine {
        return .{ .ptr = self, .vtable = &vtable };
    }
    fn style(ptr: *anyopaque, name: []const u8) api.Error!api.StyleId {
        return cast(ptr).inner.style(name);
    }
    fn layout(ptr: *anyopaque, req: *const api.Request) api.Error!api.Layout {
        cast(ptr).layouts += 1;
        return cast(ptr).inner.layout(req);
    }
    fn glyphs(ptr: *anyopaque, id: api.LayoutId) []const api.Glyph {
        return cast(ptr).inner.glyphs(id);
    }
    fn richGlyphs(ptr: *anyopaque, id: api.LayoutId) []const api.RichGlyph {
        return cast(ptr).inner.richGlyphs(id);
    }
    fn lines(ptr: *anyopaque, id: api.LayoutId) []const api.Line {
        return cast(ptr).inner.lines(id);
    }
    fn linkCells(ptr: *anyopaque, id: api.LayoutId) []const api.LinkCell {
        return cast(ptr).inner.linkCells(id);
    }
    fn caretStops(ptr: *anyopaque, req: *const api.Request, out: []api.caret.Stop) api.Error![]const api.caret.Stop {
        return cast(ptr).inner.caretStops(req, out);
    }
    fn release(ptr: *anyopaque, id: api.LayoutId) void {
        cast(ptr).inner.release(id);
    }
    fn atlasInfo(ptr: *anyopaque, page: u16) api.AtlasInfo {
        return cast(ptr).inner.atlasInfo(page);
    }
    fn takeUploads(ptr: *anyopaque) []const api.Upload {
        return cast(ptr).inner.takeUploads();
    }
};

const japanese_title: shaped.FontSet = .{
    .name = "ja",
    .variants = &.{.{ .style = "title", .fonts = &.{.{ .path = "NotoSansJP.ttf.zst" }}, .size = 32 }},
};

test "a font set and a locale switch relayout every text once and keep the nodes' styles" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    try env.engine.addFontSet(japanese_title);
    var counting: CountingEngine = .{ .inner = env.engine.apiEngine() };
    var screen = try env.project.create(a, "Loc", .{ .pixels = .{ 320, 160 }, .engine = counting.engine() });
    defer screen.deinit();
    var en = try loc.Catalog.load(en_blob);
    var ja = try loc.Catalog.load(ja_blob);
    var bridge = try Bridge.init(a, &en, "en", false, names);
    defer bridge.deinit();
    try bridge.attach(&screen);
    _ = try screen.frame();
    const laid_out = counting.layouts;
    try std.testing.expect(laid_out >= 5);
    const play = screen.runtime.find("Play").?;
    const style = screen.runtime.readNode(play).?.style.?;
    try std.testing.expectEqual(@as(f32, 16), screen.runtime.readNode(play).?.text_block.?.em);

    // The font set first, then the locale: two invalidations, one layout per text.
    try std.testing.expect(try env.engine.useFontSet("ja"));
    screen.refreshText();
    try bridge.switchTo(&ja, "ja", false);
    try std.testing.expectEqual(laid_out, counting.layouts);
    _ = try screen.frame();
    try std.testing.expectEqual(2 * laid_out, counting.layouts);
    try std.testing.expectEqual(style, screen.runtime.readNode(play).?.style.?);
    try std.testing.expectEqual(@as(f32, 32), screen.runtime.readNode(play).?.text_block.?.em);
    _ = try screen.frame();
    try std.testing.expectEqual(2 * laid_out, counting.layouts);
}

test "Screen.useFontSet refreshes its text, also for a set already in effect, and rejects a foreign engine" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    try env.engine.addFontSet(japanese_title);
    var screen = try env.screen();
    defer screen.deinit();
    _ = try screen.frame();
    const play = screen.runtime.find("Play").?;
    try std.testing.expectEqual(@as(f32, 16), screen.runtime.readNode(play).?.text_block.?.em);

    try screen.useFontSet(&env.engine, "ja");
    _ = try screen.frame();
    try std.testing.expectEqual(@as(f32, 32), screen.runtime.readNode(play).?.text_block.?.em);
    try std.testing.expectError(error.UnknownFontSet, screen.useFontSet(&env.engine, "th"));
    // Already in effect on the engine (another screen switched it): this screen still refreshes.
    try std.testing.expect(screen.runtime.readNode(play).?.text_block != null);
    try screen.useFontSet(&env.engine, "ja");
    try std.testing.expect(screen.runtime.readNode(play).?.text_block == null);
    try screen.useFontSet(&env.engine, null);
    _ = try screen.frame();
    try std.testing.expectEqual(@as(f32, 16), screen.runtime.readNode(play).?.text_block.?.em);

    var other = try shaped.Engine.init(a, std.testing.io, .{});
    defer other.deinit();
    try std.testing.expectError(error.FontLoad, screen.useFontSet(&other, null));
}

test "a plural key shows the form its count selects, through setTextArgsForm" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    var screen = try env.screen();
    defer screen.deinit();
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const apples = screen.runtime.find("Apples").?;

    // One key in two languages, built here: English has one and other, Russian also few and many.
    const en_rules: loc.plural.Rules = .{ .one = "i = 1 and v = 0" };
    const ru_rules: loc.plural.Rules = .{
        .one = "v = 0 and i % 10 = 1 and i % 100 != 11",
        .few = "v = 0 and i % 10 = 2..4 and i % 100 != 12..14",
        .many = "v = 0 and i % 10 = 0 or v = 0 and i % 10 = 5..9 or v = 0 and i % 100 = 11..14",
    };
    const en_blob_p = try loc.Builder.build(scratch.allocator(), .{ .locale = "en", .source_locale = "en", .plural_rules = en_rules, .tables = &.{.{ .name = "Shop", .entries = &.{
        .{ .key = "apples", .markup = "{0} apples", .plural = .{ .forms = &.{
            .{ .category = .one, .markup = "One <b>apple</b>" },
            .{ .category = .other, .markup = "{0} apples" },
        } } },
    } }} });
    const ru_blob_p = try loc.Builder.build(scratch.allocator(), .{ .locale = "ru", .source_locale = "en", .plural_rules = ru_rules, .tables = &.{.{ .name = "Shop", .entries = &.{
        .{ .key = "apples", .markup = "{0} яблока*", .plural = .{ .forms = &.{
            .{ .category = .one, .markup = "{0} яблоко" },
            .{ .category = .few, .markup = "{0} яблока" },
            .{ .category = .many, .markup = "{0} яблок" },
            .{ .category = .other, .markup = "{0} яблока*" },
        } } },
    } }} });
    var en = try loc.Catalog.load(en_blob_p);
    var ru = try loc.Catalog.load(ru_blob_p);
    var bridge = try Bridge.init(a, &en, "en", false, names);
    defer bridge.deinit();
    try std.testing.expectEqual(@as(u32, 0), bridge.rejected());
    try bridge.attach(&screen);

    var out: loc.TextArgs = undefined;
    var buf: [64]u8 = undefined;
    const cases = [_]struct { catalog: *loc.Catalog, tag: []const u8, count: i64, text: []const u8 }{
        .{ .catalog = &en, .tag = "en", .count = 1, .text = "One apple" },
        .{ .catalog = &en, .tag = "en", .count = 5, .text = "5 apples" },
        .{ .catalog = &ru, .tag = "ru", .count = 21, .text = "21 яблоко" },
        .{ .catalog = &ru, .tag = "ru", .count = 3, .text = "3 яблока" },
        .{ .catalog = &ru, .tag = "ru", .count = 11, .text = "11 яблок" },
    };
    for (cases) |c| {
        try bridge.switchTo(c.catalog, c.tag, false);
        const id = c.catalog.find("Shop.apples").?;
        try c.catalog.textArgs(id, &.{.{ .int = c.count }}, &out, &buf);
        try screen.runtime.setTextArgsForm(apples, &out, @intFromEnum(c.catalog.category(id, .{ .int = c.count })));
        _ = try screen.frame();
        try std.testing.expectEqualStrings(c.text, try shown(scratch.allocator(), &screen, "Apples"));
    }
    // With no form the text shows `other`, and a form the language does not have does too.
    try bridge.switchTo(&en, "en", false);
    try screen.runtime.setTextArgs(apples, &out);
    _ = try screen.frame();
    try std.testing.expectEqualStrings("11 apples", try shown(scratch.allocator(), &screen, "Apples"));
    try screen.runtime.setTextArgsForm(apples, &out, @intFromEnum(loc.Category.few));
    _ = try screen.frame();
    try std.testing.expectEqualStrings("11 apples", try shown(scratch.allocator(), &screen, "Apples"));
    try std.testing.expectError(error.InvalidValue, screen.runtime.setTextArgsForm(apples, &out, 6));
}

test "a reused list item does not keep the plural form of its last use" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    var screen = try env.screen();
    defer screen.deinit();
    const parent: ui.tree.Id = 0; // the screen root
    var out: loc.TextArgs = @splat(null);
    out[0] = "3";
    const first = try screen.addItem(parent, "Item");
    try screen.runtime.setTextArgsForm(first, &out, @intFromEnum(loc.Category.few));
    try std.testing.expectEqual(@as(u8, 3), screen.runtime.readNode(first).?.text_args.?.form);
    try screen.removeItem(first);
    // One item in the pool, so the next one takes the same nodes.
    const second = try screen.addItem(parent, "Item");
    try std.testing.expectEqual(ui.tree.default_text_form, screen.runtime.readNode(second).?.text_args.?.form);
    try std.testing.expect(screen.runtime.readNode(second).?.text_args.?.table[0] == null);
}
