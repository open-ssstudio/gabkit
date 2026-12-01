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

/// Bytes whose value the parser cannot check on its own (any value, or any finite positive float, is valid): the
/// header hashes, a face's content hash, index, weight and width, a glyph's id and size (checked only by sort order)
/// and its bearing. The pack's payload hash covers them, and the strings and pixels.
fn freeValued(view: file.View, at: usize) bool {
    if (at < file.header_size) return at >= file.h.raster_hash and at < file.h.page_size;
    if (at < view.glyphs_off) return (at - view.faces_off) % file.face_size < file.f.italic;
    const field = (at - view.glyphs_off) % file.glyph_size;
    const record = view.glyph(@intCast((at - view.glyphs_off) / file.glyph_size));
    return field < file.g.face or (!record.empty and field >= file.g.left and field < file.g.reserved);
}

test "a corrupted glyph atlas never crashes the parser, and every checked metadata byte is caught" {
    const a = t.allocator;
    const copy = try a.dupe(u8, fixture);
    defer a.free(copy);
    const view = try file.parse(fixture);
    const records_end = view.glyphs_off + view.glyph_count * file.glyph_size;
    for (0..copy.len) |i| {
        copy[i] ^= 0xa5;
        defer copy[i] ^= 0xa5;
        if (file.parse(copy)) |changed| {
            // A flip that still parses names valid ranges only.
            for (0..changed.glyph_count) |g| _ = changed.glyph(@intCast(g));
            for (0..changed.face_count) |f| _ = changed.face(@intCast(f));
            for (0..changed.page_count) |p| _ = changed.page(@intCast(p));
            if (i < records_end and !freeValued(view, i)) {
                std.debug.print("byte {d} flipped and still parses\n", .{i});
                return error.TestUnexpectedResult;
            }
        } else |_| {}
    }
}

test "every corrupted glyph atlas that still parses loads and draws inside its pages" {
    const a = t.allocator;
    const copy = try a.dupe(u8, fixture);
    defer a.free(copy);
    const view = try file.parse(fixture);
    // Small pages, as the fixture's: enough of them that the runtime path never runs out.
    var engine = try text.Engine.init(a, t.io, .{ .atlas = .{ .page_size = view.page_size, .sdf_pages = 32 }, .raster_threads = 0 });
    defer engine.deinit();
    try engine.loadCatalog(text.bundled_catalog);
    const api = engine.apiEngine();
    const body = try api.style("body");
    var loaded: usize = 0;
    // Pixels are opaque to the loader; flip every metadata and string byte.
    for (0..view.pages_off) |i| {
        copy[i] ^= 0xa5;
        defer copy[i] ^= 0xa5;
        const load = try engine.loadGlyphAtlas(copy);
        loaded += @intFromBool(load.status == .loaded);
        const layout = try api.layout(&.{ .style = body, .text = "Gabkit 09", .max_width = null });
        for (engine.glyphs(layout.id)) |quad| {
            const info = engine.atlasInfo(quad.atlas);
            try t.expect(quad.src.x >= 0 and quad.src.y >= 0);
            try t.expect(quad.src.x + quad.src.w <= @as(f32, @floatFromInt(info.w)) and quad.src.y + quad.src.h <= @as(f32, @floatFromInt(info.h)));
        }
        api.release(layout.id);
        if (load.status == .loaded) try t.expect(engine.unloadGlyphAtlas(copy));
        _ = engine.takeUploads();
        _ = engine.takeUploads();
        try t.expect(!engine.glyphAtlasBorrows(copy));
    }
    try t.expect(loaded > 0);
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

// --- runtime: baked sets ------------------------------------------------------------------------------------------

const Sample = struct { style: []const u8, text: []const u8, lang: []const u8 };

const samples = [_]Sample{
    .{ .style = "body", .text = "Gabkit bakes glyphs, 0123456789!", .lang = "en" },
    .{ .style = "body", .text = "Tiếng Việt có dấu", .lang = "vi" },
    .{ .style = "body", .text = "日本語の文章　全角", .lang = "ja" },
    .{ .style = "body-bitmap", .text = "Bitmap text Agé", .lang = "en" },
};

fn bakeSamples(a: std.mem.Allocator, list: []const Sample, page_size: u16) ![]u8 {
    var engine = try harvestEngine(a);
    defer engine.deinit();
    const api = engine.apiEngine();
    for (list) |sample| {
        const layout = try api.layout(&.{ .style = try api.style(sample.style), .text = sample.text, .lang = sample.lang, .max_width = null });
        api.release(layout.id);
    }
    _ = api.takeUploads();
    const result = try bake.bake(a, &engine, .{ .page_size = page_size, .locale = "test" });
    defer a.free(result.report.faces);
    try t.expectEqual(bake.Problem.none, result.problem);
    return result.bytes.?;
}

fn runtimeEngine(a: std.mem.Allocator) !text.Engine {
    var engine = try text.Engine.init(a, t.io, .{ .raster_threads = 0 });
    errdefer engine.deinit();
    try engine.loadCatalog(text.bundled_catalog);
    return engine;
}

/// The host's copy of the atlas pages, built from `takeUploads` alone.
const Shadow = struct {
    pages: std.AutoHashMapUnmanaged(u16, []u8) = .empty,

    fn deinit(shadow: *Shadow, a: std.mem.Allocator) void {
        var it = shadow.pages.valueIterator();
        while (it.next()) |page| a.free(page.*);
        shadow.pages.deinit(a);
    }

    fn take(shadow: *Shadow, a: std.mem.Allocator, engine: *text.Engine) !void {
        for (engine.takeUploads()) |upload| {
            const info = engine.atlasInfo(upload.atlas);
            const got = try shadow.pages.getOrPut(a, upload.atlas);
            if (!got.found_existing) {
                got.value_ptr.* = try a.alloc(u8, info.w * info.h);
                @memset(got.value_ptr.*, 0);
            }
            for (0..upload.h) |row| {
                @memcpy(got.value_ptr.*[(upload.y + row) * info.w + upload.x ..][0..upload.w], upload.pixels[row * upload.w ..][0..upload.w]);
            }
        }
    }

    fn texel(shadow: *const Shadow, engine: *const text.Engine, page: u16, x: usize, y: usize) u8 {
        return shadow.pages.get(page).?[y * engine.atlasInfo(page).w + x];
    }
};

/// Lays out the samples on `engine`, keeping the layouts pinned.
fn layoutAll(engine: *text.Engine, ids: []text.api.LayoutId) !void {
    const api = engine.apiEngine();
    for (samples, ids) |sample, *id| {
        id.* = (try api.layout(&.{ .style = try api.style(sample.style), .text = sample.text, .lang = sample.lang, .max_width = null })).id;
    }
}

fn releaseAll(engine: *text.Engine, ids: []const text.api.LayoutId) void {
    for (ids) |id| engine.release(id);
}

/// Every glyph quad of `got` draws the same texels at the same place as `want`.
fn expectSameDrawing(got: *text.Engine, got_shadow: *const Shadow, got_ids: []const text.api.LayoutId, want: *text.Engine, want_shadow: *const Shadow, want_ids: []const text.api.LayoutId) !void {
    var quads: usize = 0;
    for (got_ids, want_ids) |got_id, want_id| {
        const a = got.glyphs(got_id);
        const b = want.glyphs(want_id);
        try t.expectEqual(b.len, a.len);
        for (a, b) |x, y| {
            try t.expectEqual(y.mode, x.mode);
            try t.expectEqual(y.dst, x.dst);
            try t.expectEqual(y.src.w, x.src.w);
            try t.expectEqual(y.src.h, x.src.h);
            try t.expectEqual(want.atlasInfo(y.atlas).mode, got.atlasInfo(x.atlas).mode);
            // One texel of border on each side: the padding must match too, or bilinear and SDF sampling differ.
            const w: usize = @intFromFloat(x.src.w + 2);
            const h: usize = @intFromFloat(x.src.h + 2);
            const ax: usize = @intFromFloat(x.src.x - 1);
            const ay: usize = @intFromFloat(x.src.y - 1);
            const bx: usize = @intFromFloat(y.src.x - 1);
            const by: usize = @intFromFloat(y.src.y - 1);
            for (0..h) |row| for (0..w) |col| {
                try t.expectEqual(want_shadow.texel(want, y.atlas, bx + col, by + row), got_shadow.texel(got, x.atlas, ax + col, ay + row));
            };
            quads += 1;
        }
    }
    try t.expect(quads > 40);
}

/// Loads `blob` (or nothing) into a fresh engine and checks it draws the samples exactly like an engine with no blob.
/// Returns the load result and the stats after drawing.
fn drawAgainstReference(a: std.mem.Allocator, blob: ?[]const u8) !struct { text.GlyphAtlasLoad, text.Stats } {
    var reference = try runtimeEngine(a);
    defer reference.deinit();
    var engine = try runtimeEngine(a);
    defer engine.deinit();
    const load: text.GlyphAtlasLoad = if (blob) |bytes| try engine.loadGlyphAtlas(bytes) else .{ .status = .loaded };
    var want_ids: [samples.len]text.api.LayoutId = undefined;
    var got_ids: [samples.len]text.api.LayoutId = undefined;
    try layoutAll(&reference, &want_ids);
    try layoutAll(&engine, &got_ids);
    var want_shadow: Shadow = .{};
    defer want_shadow.deinit(a);
    var got_shadow: Shadow = .{};
    defer got_shadow.deinit(a);
    try want_shadow.take(a, &reference);
    try got_shadow.take(a, &engine);
    try expectSameDrawing(&engine, &got_shadow, &got_ids, &reference, &want_shadow, &want_ids);
    const stats = engine.stats();
    releaseAll(&reference, &want_ids);
    releaseAll(&engine, &got_ids);
    _ = reference.takeUploads();
    _ = engine.takeUploads();
    if (blob) |bytes| try t.expectEqual(load.status == .loaded, engine.glyphAtlasBorrows(bytes));
    return .{ load, stats };
}

test "a baked atlas serves every glyph with no raster, and draws exactly what the runtime rasterizer draws" {
    const a = t.allocator;
    const blob = try bakeSamples(a, &samples, 1024);
    defer a.free(blob);
    const load, const stats = try drawAgainstReference(a, blob);
    try t.expectEqual(text.GlyphAtlasLoad.Status.loaded, load.status);
    try t.expectEqual(@as(u32, 0), load.faces_unresolved);
    try t.expect(load.glyphs > 40 and load.pages >= 2);
    try t.expectEqual(@as(usize, 0), stats.rasterized);
    try t.expect(stats.baked_hits > 40);
}

test "a stale, mismatched or corrupt atlas falls back to runtime raster with identical output" {
    const a = t.allocator;
    const blob = try bakeSamples(a, &samples, 1024);
    defer a.free(blob);
    const copy = try a.dupe(u8, blob);
    defer a.free(copy);
    const view = try file.parse(blob);

    // Another rasterizer.
    copy[8] ^= 1;
    {
        const load, const stats = try drawAgainstReference(a, copy);
        try t.expectEqual(text.GlyphAtlasLoad.Status.stale_raster, load.status);
        try t.expectEqual(@as(usize, 0), stats.baked_hits);
        try t.expect(stats.rasterized > 40);
    }
    copy[8] ^= 1;

    // Another version.
    copy[4] = 2;
    try t.expectEqual(text.GlyphAtlasLoad.Status.unsupported_version, (try drawAgainstReference(a, copy))[0].status);
    copy[4] = 1;

    // Truncated.
    try t.expectEqual(text.GlyphAtlasLoad.Status.corrupt, (try drawAgainstReference(a, copy[0 .. copy.len - 1]))[0].status);

    // The last face's font changed (bumping its hash keeps the face table sorted): only its glyphs rasterize.
    const last = view.faces_off + (view.face_count - 1) * file.face_size;
    const hash = std.mem.readInt(u64, copy[last..][0..8], .little);
    std.mem.writeInt(u64, copy[last..][0..8], hash + 1, .little);
    {
        const load, const stats = try drawAgainstReference(a, copy);
        try t.expectEqual(text.GlyphAtlasLoad.Status.loaded, load.status);
        try t.expectEqual(@as(u32, 1), load.faces_unresolved);
        try t.expect(stats.rasterized > 0 and stats.baked_hits > 0);
    }

    // Baked for another page size.
    const small = try bakeSamples(a, &samples, 512);
    defer a.free(small);
    const load, const stats = try drawAgainstReference(a, small);
    try t.expectEqual(text.GlyphAtlasLoad.Status.page_size_mismatch, load.status);
    try t.expectEqual(@as(usize, 0), stats.baked_hits);
}

test "switching glyph atlases retires the old set once nothing pins it, then reuses its pages" {
    const a = t.allocator;
    const latin = try bakeSamples(a, samples[0..1], 1024);
    defer a.free(latin);
    const japanese = try bakeSamples(a, samples[2..3], 1024);
    defer a.free(japanese);
    var engine = try runtimeEngine(a);
    defer engine.deinit();
    const api = engine.apiEngine();
    const body = try api.style("body");

    try t.expectEqual(text.GlyphAtlasLoad.Status.loaded, (try engine.loadGlyphAtlas(latin)).status);
    const first = try api.layout(&.{ .style = body, .text = samples[0].text, .max_width = null });
    const uploads = engine.takeUploads();
    try t.expectEqual(@as(usize, 1), uploads.len);
    const latin_page = uploads[0].atlas;
    try t.expect(latin_page >= engine.atlas.pages.len);
    try t.expectEqual(@as(usize, 1024 * 1024), uploads[0].pixels.len);
    try t.expectEqual(@as(usize, 0), engine.stats().rasterized);

    // Switch while a layout still draws from the Latin set: load the new blob, then unload the old one.
    try t.expectEqual(text.GlyphAtlasLoad.Status.loaded, (try engine.loadGlyphAtlas(japanese)).status);
    try t.expect(engine.unloadGlyphAtlas(latin));
    try t.expect(!engine.unloadGlyphAtlas(latin));
    try t.expect(!engine.glyphAtlasLoaded(latin) and engine.glyphAtlasLoaded(japanese));
    _ = engine.takeUploads();
    try t.expect(engine.glyphAtlasBorrows(latin));
    for (engine.glyphs(first.id)) |quad| try t.expectEqual(latin_page, quad.atlas);
    // The Latin glyphs are no longer served: a new layout rasterizes them.
    const again = try api.layout(&.{ .style = body, .text = samples[0].text, .max_width = null });
    try t.expect(engine.stats().rasterized > 0);
    for (engine.glyphs(again.id)) |quad| try t.expect(quad.atlas < engine.atlas.pages.len);
    api.release(again.id);
    const hits = engine.stats().baked_hits;
    const jp = try api.layout(&.{ .style = body, .text = samples[2].text, .lang = "ja", .max_width = null });
    try t.expect(engine.stats().baked_hits > hits);
    api.release(jp.id);

    // A release queued this frame keeps the pages through the next take; the one after retires them.
    api.release(first.id);
    _ = engine.takeUploads();
    try t.expect(engine.glyphAtlasBorrows(latin));
    _ = engine.takeUploads();
    try t.expect(!engine.glyphAtlasBorrows(latin));
    try t.expect(engine.glyphAtlasBorrows(japanese));

    // The freed page id goes to the next set, uploaded whole again.
    try t.expectEqual(text.GlyphAtlasLoad.Status.loaded, (try engine.loadGlyphAtlas(latin)).status);
    const reload = engine.takeUploads();
    try t.expectEqual(@as(usize, 1), reload.len);
    try t.expectEqual(latin_page, reload[0].atlas);
    try t.expect(engine.unloadGlyphAtlas(japanese));
    _ = engine.takeUploads();
    try t.expect(!engine.glyphAtlasBorrows(japanese));
    engine.unloadGlyphAtlases();
    _ = engine.takeUploads();
    try t.expect(!engine.glyphAtlasBorrows(latin));
}

fn sizedEngine(a: std.mem.Allocator, page_size: u16) !text.Engine {
    var engine = try text.Engine.init(a, t.io, .{ .atlas = .{ .page_size = page_size }, .raster_threads = 0 });
    errdefer engine.deinit();
    try engine.loadCatalog(text.bundled_catalog);
    return engine;
}

fn layoutCounts(engine: *text.Engine, sample: Sample) !struct { rasterized: usize, baked: usize } {
    const api = engine.apiEngine();
    const before = engine.stats();
    const layout = try api.layout(&.{ .style = try api.style(sample.style), .text = sample.text, .lang = sample.lang, .max_width = null });
    api.release(layout.id);
    _ = engine.takeUploads();
    const after = engine.stats();
    return .{ .rasterized = after.rasterized - before.rasterized, .baked = after.baked_hits - before.baked_hits };
}

test "two UI bundles' atlases are live at once, and unloading one keeps serving what the other holds" {
    const a = t.allocator;
    // The HUD bundle shares Latin letters with the menu bundle.
    const menu = try bakeSamples(a, samples[0..1], 256);
    defer a.free(menu);
    const hud = try bakeSamples(a, samples[1..3], 256);
    defer a.free(hud);
    var engine = try sizedEngine(a, 256);
    defer engine.deinit();
    try t.expectEqual(text.GlyphAtlasLoad.Status.loaded, (try engine.loadGlyphAtlas(menu)).status);
    try t.expectEqual(text.GlyphAtlasLoad.Status.loaded, (try engine.loadGlyphAtlas(hud)).status);
    for (samples[0..3]) |sample| {
        const counts = try layoutCounts(&engine, sample);
        try t.expectEqual(@as(usize, 0), counts.rasterized);
        try t.expect(counts.baked > 0);
    }
    try t.expect(engine.unloadGlyphAtlas(menu));
    // Letters only the menu held rasterize again; the HUD's strings, shared letters included, still do not.
    try t.expect((try layoutCounts(&engine, samples[0])).rasterized > 0);
    for (samples[1..3]) |sample| try t.expectEqual(@as(usize, 0), (try layoutCounts(&engine, sample)).rasterized);
    _ = engine.takeUploads();
    try t.expect(!engine.glyphAtlasBorrows(menu) and engine.glyphAtlasBorrows(hud));
}

test "a load past the set limit changes nothing, and a layout that is never released keeps its set's slot" {
    const a = t.allocator;
    const blob = try bakeSamples(a, samples[0..1], 256);
    defer a.free(blob);
    var copies: [text.max_glyph_atlas_sets + 1][]u8 = undefined;
    for (&copies) |*copy| copy.* = try a.dupe(u8, blob);
    defer for (copies) |copy| a.free(copy);
    var engine = try sizedEngine(a, 256);
    defer engine.deinit();
    const api = engine.apiEngine();
    for (copies[0..text.max_glyph_atlas_sets]) |copy| {
        try t.expectEqual(text.GlyphAtlasLoad.Status.loaded, (try engine.loadGlyphAtlas(copy)).status);
    }
    const extra = copies[text.max_glyph_atlas_sets];
    const kept = try api.layout(&.{ .style = try api.style("body"), .text = samples[0].text, .max_width = null });
    _ = engine.takeUploads();
    try t.expectEqual(text.GlyphAtlasLoad.Status.too_many_sets, (try engine.loadGlyphAtlas(extra)).status);
    for (copies[0..text.max_glyph_atlas_sets]) |copy| try t.expect(engine.glyphAtlasLoaded(copy));
    try t.expect(!engine.glyphAtlasBorrows(extra));
    try t.expectEqual(@as(usize, 0), (try layoutCounts(&engine, samples[0])).rasterized);

    // The kept layout drew from the first copy: unloaded, that set still holds its slot.
    try t.expect(engine.unloadGlyphAtlas(copies[0]));
    _ = engine.takeUploads();
    _ = engine.takeUploads();
    try t.expect(engine.glyphAtlasBorrows(copies[0]));
    try t.expectEqual(text.GlyphAtlasLoad.Status.too_many_sets, (try engine.loadGlyphAtlas(extra)).status);
    api.release(kept.id);
    _ = engine.takeUploads();
    _ = engine.takeUploads();
    try t.expect(!engine.glyphAtlasBorrows(copies[0]));
    try t.expectEqual(text.GlyphAtlasLoad.Status.loaded, (try engine.loadGlyphAtlas(extra)).status);
}

/// `blob` with every glyph turned to bitmap mode (pixels unchanged): a blob whose page is a bitmap page.
fn asBitmap(a: std.mem.Allocator, blob: []const u8) ![]u8 {
    const view = try file.parse(blob);
    const faces = try a.alloc(file.Face, view.face_count);
    defer a.free(faces);
    for (faces, 0..) |*face, i| face.* = view.face(@intCast(i));
    const glyphs = try a.alloc(file.Glyph, view.glyph_count);
    defer a.free(glyphs);
    for (glyphs, 0..) |*glyph, i| {
        glyph.* = view.glyph(@intCast(i));
        glyph.mode = .bitmap;
    }
    const pages = try a.alloc([]const u8, view.page_count);
    defer a.free(pages);
    for (pages, 0..) |*page, i| page.* = view.page(@intCast(i));
    return file.write(a, .{ .raster_hash = view.raster_hash, .style_set_hash = view.style_set_hash, .locale_hash = view.locale_hash, .page_size = view.page_size, .locale = view.locale, .faces = faces, .glyphs = glyphs, .pages = pages });
}

fn uploadedPages(engine: *text.Engine, out: []u16) []u16 {
    const uploads = engine.takeUploads();
    for (uploads, out[0..uploads.len]) |upload, *id| id.* = upload.atlas;
    return out[0..uploads.len];
}

test "a freed baked page id is reused only for a page of its mode" {
    const a = t.allocator;
    const sdf = try bakeSamples(a, samples[0..1], 256);
    defer a.free(sdf);
    const bitmap = try asBitmap(a, sdf);
    defer a.free(bitmap);
    var engine = try sizedEngine(a, 256);
    defer engine.deinit();
    var buf: [3][16]u16 = undefined;

    try t.expectEqual(text.GlyphAtlasLoad.Status.loaded, (try engine.loadGlyphAtlas(sdf)).status);
    const sdf_pages = uploadedPages(&engine, &buf[0]);
    try t.expect(sdf_pages.len >= 1);
    for (sdf_pages) |id| try t.expectEqual(text.api.GlyphMode.sdf, engine.atlasInfo(id).mode);
    try t.expect(engine.unloadGlyphAtlas(sdf));
    _ = engine.takeUploads();
    try t.expect(!engine.glyphAtlasBorrows(sdf));

    // The freed SDF ids are not lent to bitmap pages.
    try t.expectEqual(text.GlyphAtlasLoad.Status.loaded, (try engine.loadGlyphAtlas(bitmap)).status);
    const bitmap_pages = uploadedPages(&engine, &buf[1]);
    try t.expectEqual(sdf_pages.len, bitmap_pages.len);
    for (bitmap_pages) |id| {
        try t.expectEqual(text.api.GlyphMode.bitmap, engine.atlasInfo(id).mode);
        try t.expect(std.mem.indexOfScalar(u16, sdf_pages, id) == null);
    }
    for (sdf_pages) |id| try t.expectEqual(text.api.GlyphMode.sdf, engine.atlasInfo(id).mode);

    // They are still free for SDF pages.
    try t.expectEqual(text.GlyphAtlasLoad.Status.loaded, (try engine.loadGlyphAtlas(sdf)).status);
    try t.expectEqualSlices(u16, sdf_pages, uploadedPages(&engine, &buf[2]));
}

fn fontLoaded(engine: *const text.Engine, path: []const u8) bool {
    for (engine.fonts.blobs.items) |blob| {
        if (std.mem.eql(u8, blob.path, path)) return true;
    }
    return false;
}

test "loading an atlas opens only the fonts its faces name" {
    const a = t.allocator;
    const latin = try bakeSamples(a, samples[0..1], 1024);
    defer a.free(latin);
    for (0..(try file.parse(latin)).face_count) |i| try t.expectEqualStrings("NotoSans.ttf.zst", (try file.parse(latin)).face(@intCast(i)).path);
    var engine = try runtimeEngine(a);
    defer engine.deinit();
    try t.expect(!fontLoaded(&engine, "NotoSansJP.ttf.zst"));
    const load = try engine.loadGlyphAtlas(latin);
    try t.expectEqual(text.GlyphAtlasLoad.Status.loaded, load.status);
    try t.expectEqual(@as(u32, 0), load.faces_unresolved);
    try t.expect(fontLoaded(&engine, "NotoSans.ttf.zst"));
    try t.expect(!fontLoaded(&engine, "NotoSansJP.ttf.zst"));
}

test "a frame drawn from a baked atlas allocates nothing" {
    const blob = try bakeSamples(t.allocator, &samples, 1024);
    defer t.allocator.free(blob);
    var counting = t.FailingAllocator.init(t.allocator, .{});
    var engine = try runtimeEngine(counting.allocator());
    defer engine.deinit();
    _ = try engine.loadGlyphAtlas(blob);
    var ids: [samples.len]text.api.LayoutId = undefined;
    try layoutAll(&engine, &ids);
    releaseAll(&engine, &ids);
    _ = engine.takeUploads();
    const before = counting.allocations;
    for (0..3) |_| {
        try layoutAll(&engine, &ids);
        releaseAll(&engine, &ids);
        try t.expectEqual(@as(usize, 0), engine.takeUploads().len);
    }
    try t.expectEqual(before, counting.allocations);
    try t.expectEqual(@as(usize, 0), engine.stats().rasterized);
}
