const std = @import("std");
const text = @import("engine.zig");
const file = text.glyph_file;
const bake = text.glyph_bake;
const t = std.testing;

const fixture = @embedFile("testdata/v1.gkga");

/// A harvest engine over the bundled fonts: its atlas never evicts.
fn harvestEngine(a: std.mem.Allocator) !text.Engine {
    var engine = try text.Engine.init(a, t.io, .{ .atlas = bake.harvest_atlas, .raster_threads = 0 });
    errdefer engine.deinit();
    try engine.loadCatalog(text.bundled_catalog);
    return engine;
}

fn harvest(engine: *text.Engine, strings: []const []const u8, lang: []const u8) !void {
    const api = engine.apiEngine();
    const style = try api.style("body");
    for (strings) |value| {
        const layout = try api.layout(&.{ .style = style, .text = value, .lang = lang, .max_width = null });
        api.release(layout.id);
    }
    _ = api.takeUploads();
}

fn bakeStrings(a: std.mem.Allocator, strings: []const []const u8, lang: []const u8, page_size: u16) !bake.Result {
    var engine = try harvestEngine(a);
    defer engine.deinit();
    try harvest(&engine, strings, lang);
    return bake.bake(a, &engine, .{ .page_size = page_size, .locale = lang });
}

test "the v1 glyph atlas fixture parses and the writer reproduces it" {
    const view = try file.parse(fixture);
    try t.expectEqualStrings("en", view.locale);
    try t.expectEqual(@as(u16, 128), view.page_size);
    try t.expectEqual(@as(u16, 1), view.page_count);
    try t.expectEqual(@as(u32, 1), view.face_count);
    try t.expectEqual(@as(u32, 3), view.glyph_count);
    try t.expectEqualStrings("NotoSans.ttf.zst", view.face(0).path);
    try t.expect(!view.pseudo());
    const a = t.allocator;
    var faces: [1]file.Face = .{view.face(0)};
    var glyphs: [3]file.Glyph = undefined;
    for (&glyphs, 0..) |*glyph, i| glyph.* = view.glyph(@intCast(i));
    const rewritten = try file.write(a, .{
        .raster_hash = view.raster_hash,
        .style_set_hash = view.style_set_hash,
        .locale_hash = view.locale_hash,
        .page_size = view.page_size,
        .locale = view.locale,
        .faces = &faces,
        .glyphs = &glyphs,
        .pages = &.{view.page(0)},
    });
    defer a.free(rewritten);
    try t.expectEqualSlices(u8, fixture, rewritten);
}

test "a truncated glyph atlas is corrupt at every length" {
    for (0..fixture.len) |len| {
        try t.expectError(error.Corrupt, file.parse(fixture[0..len]));
    }
}

test "a corrupted glyph atlas never crashes the parser, and metadata flips are caught or harmless" {
    const a = t.allocator;
    const copy = try a.dupe(u8, fixture);
    defer a.free(copy);
    const view = try file.parse(fixture);
    var caught: usize = 0;
    for (0..copy.len) |i| {
        copy[i] ^= 0xa5;
        defer copy[i] ^= 0xa5;
        if (file.parse(copy)) |changed| {
            // A metadata flip that still parses names valid ranges only.
            for (0..changed.glyph_count) |g| _ = changed.glyph(@intCast(g));
            for (0..changed.face_count) |f| _ = changed.face(@intCast(f));
            for (0..changed.page_count) |p| _ = changed.page(@intCast(p));
        } else |_| {
            caught += 1;
        }
    }
    // Every header, face and glyph record byte outside free-valued fields is checked; pixels are covered by the
    // pack's payload hash.
    try t.expect(caught > view.pages_off / 4);
}

test "baking is deterministic and independent of the harvest order" {
    const a = t.allocator;
    const strings = [_][]const u8{ "Gabkit bakes glyphs", "日本語の文章", "Tiếng Việt", "  " };
    const reversed = [_][]const u8{ strings[3], strings[2], strings[1], strings[0] };
    var first = try bakeStrings(a, &strings, "ja", 256);
    defer first.deinit(a);
    var again = try bakeStrings(a, &strings, "ja", 256);
    defer again.deinit(a);
    var other = try bakeStrings(a, &reversed, "ja", 256);
    defer other.deinit(a);
    try t.expectEqual(bake.Problem.none, first.problem);
    try t.expectEqualSlices(u8, first.bytes.?, again.bytes.?);
    try t.expectEqualSlices(u8, first.bytes.?, other.bytes.?);
    const view = try file.parse(first.bytes.?);
    try t.expectEqual(text.raster_hash, view.raster_hash);
    try t.expectEqual(first.report.glyphs, blk: {
        var drawn: u32 = 0;
        for (0..view.glyph_count) |i| drawn += @intFromBool(!view.glyph(@intCast(i)).empty);
        break :blk drawn;
    });
    try t.expectEqual(@as(u32, 2), view.face_count);
    try t.expect(first.report.pages >= 1 and first.report.fill > 0);
}

test "an atlas that needs more pages than allowed is an overflow with the page count" {
    const a = t.allocator;
    var engine = try harvestEngine(a);
    defer engine.deinit();
    try harvest(&engine, &.{"日本語の文章は、句読点と文字の間で自然に折り返されます。"}, "ja");
    var result = try bake.bake(a, &engine, .{ .page_size = 128, .max_pages = 1, .locale = "ja" });
    defer result.deinit(a);
    try t.expectEqual(bake.Problem.overflow, result.problem);
    try t.expect(result.bytes == null and result.report.pages > 1);
    var small = try bake.bake(a, &engine, .{ .page_size = 32, .locale = "ja" });
    defer small.deinit(a);
    try t.expectEqual(bake.Problem.oversized, small.problem);
}
