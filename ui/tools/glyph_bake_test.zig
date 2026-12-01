//! ui-glyph-bake over the loc fixture (build.zig runs it twice): the atlases are byte-identical across runs, carry
//! their catalog's identity, and serve the fixture's strings with no runtime raster.
const std = @import("std");
const ui = @import("gk_ui");
const shaped = @import("gk_ui_text");
const loc = @import("gk_loc");
const file = shaped.glyph_file;
const t = std.testing;

const codes = [_][]const u8{ "en", "vi-VN", "ja" };
const runs = .{
    .{ @embedFile("a/en.gkga"), @embedFile("a/vi-VN.gkga"), @embedFile("a/ja.gkga") },
    .{ @embedFile("b/en.gkga"), @embedFile("b/vi-VN.gkga"), @embedFile("b/ja.gkga") },
};
const catalogs = .{ @embedFile("en.gkloc"), @embedFile("vi-VN.gkloc"), @embedFile("ja.gkloc") };

test "ui-glyph-bake writes one deterministic atlas per locale that names its catalog" {
    inline for (codes, runs[0], runs[1], catalogs) |code, first, again, gklc| {
        try t.expectEqualSlices(u8, first, again);
        const view = try file.parse(first);
        try t.expectEqualStrings(code, view.locale);
        try t.expectEqual(shaped.raster_hash, view.raster_hash);
        try t.expectEqual(loc.layout.rd64(gklc, loc.layout.h.content_hash), view.locale_hash);
        try t.expectEqual(@as(u16, 512), view.page_size);
        try t.expect(view.glyph_count > 5 and view.page_count >= 1);
        for (0..view.face_count) |i| try t.expectEqualStrings("NotoSans.ttf.zst", view.face(@intCast(i)).path);
        // The fixture's `body` style is bitmap and not baked.
        for (0..view.glyph_count) |i| try t.expectEqual(shaped.api.GlyphMode.sdf, view.glyph(@intCast(i)).mode);
    }
}

test "a font root without the fonts bakes the bundled copies and records the probed paths" {
    try t.expectEqualSlices(u8, runs[0][0], @embedFile("c/en.gkga"));
    var lines = std.mem.tokenizeScalar(u8, @embedFile("c.txt"), '\n');
    var probed = false;
    while (lines.next()) |line| {
        // A probed path the tool did not find is marked `?`; every other line is a file it read.
        const absent = line[0] == '?';
        try t.expect(std.fs.path.isAbsolute(if (absent) line[1..] else line));
        if (std.mem.endsWith(u8, line, "/testdata/NotoSans.ttf.zst")) {
            try t.expect(absent);
            probed = true;
        }
    }
    try t.expect(probed);
}

test "a UI engine serves the fixture's strings from the baked atlas" {
    const a = t.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var diag: std.zon.parse.Diagnostics = undefined;
    const catalog = try ui.fonts.Catalog.parse(.{ .gpa = a, .arena = arena.allocator(), .source = @embedFile("loc.fonts.zon"), .diagnostics = &diag });
    var project = try ui.Project.loadWithCatalog(a, @embedFile("loc.uib"), catalog);
    defer project.deinit();
    var engine = try catalog.createEngine(shaped, a, project, shaped.bundled_assets, .{ .atlas = .{ .page_size = 512 } });
    defer engine.deinit();
    const api = engine.apiEngine();
    const title = try api.style("title");
    const strings = [_][]const u8{ "Play", "Chơi", "Tap here for help" };
    const langs = [_][]const u8{ "en", "vi-VN", "en" };
    const blobs = [_][]const u8{ runs[0][0], runs[0][1], runs[0][0] };
    for (strings, langs, blobs) |value, lang, blob| {
        const load = try engine.loadGlyphAtlas(blob);
        try t.expectEqual(shaped.GlyphAtlasLoad.Status.loaded, load.status);
        try t.expectEqual(@as(u32, 0), load.faces_unresolved);
        const hits = engine.stats().baked_hits;
        const layout = try api.layout(&.{ .style = title, .text = value, .lang = lang, .max_width = null });
        api.release(layout.id);
        _ = api.takeUploads();
        try t.expect(engine.stats().baked_hits > hits);
    }
    try t.expectEqual(@as(usize, 0), engine.stats().rasterized);
}
