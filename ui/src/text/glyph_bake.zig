//! Bakes the glyphs a harvest engine rasterized into a `GKGA` blob (glyph_file.zig).
//!
//! The harvest engine is an ordinary engine whose atlas never evicts (`harvest_atlas`): lay out every string with
//! it, then `bake` reads the resident keys and empty results back from its atlas. Key match with the runtime is by
//! construction: the runtime builds the same keys from the same styles and shaping. `bake` copies each glyph's
//! pixels (made by `fonts.rasterGlyph`) into a fresh no-evict atlas in a deterministic order, face then height
//! descending, through `Atlas.placeGlyph` and `Page.write`, so padding and tiles match a runtime raster exactly.
const std = @import("std");
const api = @import("gk_ui_text_api");
const font = @import("fonts.zig");
const glyph_atlas = @import("atlas.zig");
const file = @import("glyph_file.zig");
const Engine = @import("engine.zig").Engine;
const Allocator = std.mem.Allocator;
const Key = glyph_atlas.Key;

/// Atlas settings for a harvest engine: large pages, enough of them that nothing is ever evicted.
pub const harvest_atlas: glyph_atlas.Config = .{ .page_size = 2048, .sdf_pages = 512, .bitmap_pages = 512 };

pub const Options = struct {
    page_size: u16 = 1024,
    max_pages: u16 = 16,
    locale: []const u8,
    /// The GKLC content hash of the locale blob the strings came from.
    locale_hash: u64 = 0,
    style_set_hash: u64 = 0,
    pseudo: bool = false,
};

pub const FaceReport = struct {
    face: file.Face,
    glyphs: u32 = 0,
    empty: u32 = 0,
    /// `.notdef` keys from this face: characters no bundled font covers. Never baked.
    notdef: u32 = 0,
    /// Glyphs too large for a page.
    oversized: u32 = 0,
    tiles: u64 = 0,
};

pub const Report = struct {
    glyphs: u32 = 0,
    empty: u32 = 0,
    notdef: u32 = 0,
    oversized: u32 = 0,
    /// Pages the glyphs need; more than `max_pages` is an overflow and nothing is written.
    pages: u16 = 0,
    /// Used tiles over the tiles of `pages` pages.
    fill: f32 = 0,
    bytes: usize = 0,
    /// The harvest atlas cycled its empty-result cache, so some blank glyphs were not recorded (they rasterize at
    /// runtime, which is cheap).
    empties_dropped: bool = false,
    /// Sorted like the file's face table.
    faces: []FaceReport = &.{},
};

/// Why nothing was written: `overflow` more pages than `max_pages`, `oversized` a glyph larger than a page,
/// `too_many_faces` more than 65535 font faces, `bearing_range` a glyph bearing outside i16, `too_large` a blob past
/// the format's size limits.
pub const Problem = enum { none, overflow, oversized, too_many_faces, bearing_range, too_large };

pub const Result = struct {
    /// The blob, or null when `problem` is not `.none`.
    bytes: ?[]u8,
    problem: Problem,
    report: Report,

    /// Frees the blob and report storage.
    pub fn deinit(result: *Result, a: Allocator) void {
        if (result.bytes) |bytes| a.free(bytes);
        a.free(result.report.faces);
        result.* = undefined;
    }
};

const Item = struct {
    key: Key,
    face: u16,
    rows: u16,
    /// Harvest atlas entry; null for an empty glyph.
    entry: ?glyph_atlas.Id,

    fn record(item: Item) file.Glyph {
        return .{ .glyph = item.key.glyph, .size = item.key.size, .face = item.face, .mode = @fromBackingInt(item.key.mode), .embolden = item.key.embolden };
    }

    fn placementLess(_: void, a: Item, b: Item) bool {
        if (a.face != b.face) return a.face < b.face;
        if (a.rows != b.rows) return a.rows > b.rows;
        return file.Glyph.lessThan({}, a.record(), b.record());
    }

    fn recordLess(_: void, a: Item, b: Item) bool {
        return file.Glyph.lessThan({}, a.record(), b.record());
    }
};

/// Bake everything `engine` (a harvest engine) has resident. Faces from system fallback files are never baked.
pub fn bake(a: Allocator, engine: *Engine, options: Options) (Allocator.Error || api.Error)!Result {
    std.debug.assert(options.page_size % glyph_atlas.tile == 0 and options.page_size >= glyph_atlas.tile and options.page_size <= 4096);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const s = arena.allocator();
    const harvest = &engine.atlas;

    // Face table: every live face a key uses, by stable identity.
    var face_ids: std.AutoArrayHashMapUnmanaged(font.FaceId, ?u16) = .empty;
    var keys = harvest.lookup.keyIterator();
    while (keys.next()) |key| try face_ids.put(s, key.face, null);
    for (harvest.empty_glyphs.keys()) |key| try face_ids.put(s, key.face, null);
    var faces: std.ArrayList(file.Face) = .empty;
    for (face_ids.keys()) |id| {
        const face_key = engine.fonts.faces.items[id].key;
        const blob = engine.fonts.blobs.items[face_key.data];
        if (blob.system) continue;
        const hash = engine.fonts.contentHash(face_key.data) orelse continue;
        try faces.append(s, .{
            .content_hash = hash,
            .index = face_key.index,
            .weight = face_key.weight,
            .width = face_key.width,
            .italic = face_key.italic,
            .paint_synthesis = face_key.paint_synthesis,
            .path = blob.path,
        });
    }
    // Faces of one identity at two paths (the same file twice) keep the first path, so the blob does not depend on
    // the harvest order.
    std.mem.sort(file.Face, faces.items, {}, struct {
        fn less(_: void, x: file.Face, y: file.Face) bool {
            if (file.Face.lessThan({}, x, y)) return true;
            if (file.Face.lessThan({}, y, x)) return false;
            return std.mem.lessThan(u8, x.path, y.path);
        }
    }.less);
    var unique: usize = 0;
    for (faces.items) |face| {
        if (unique > 0 and !file.Face.lessThan({}, faces.items[unique - 1], face)) continue;
        faces.items[unique] = face;
        unique += 1;
    }
    faces.shrinkRetainingCapacity(unique);
    if (faces.items.len > std.math.maxInt(u16)) return .{ .bytes = null, .problem = .too_many_faces, .report = .{} };
    for (face_ids.keys(), face_ids.values()) |id, *slot| {
        const face_key = engine.fonts.faces.items[id].key;
        if (engine.fonts.blobs.items[face_key.data].system) continue;
        const hash = engine.fonts.contentHash(face_key.data) orelse continue;
        const probe: file.Face = .{ .content_hash = hash, .index = face_key.index, .weight = face_key.weight, .width = face_key.width, .italic = face_key.italic, .paint_synthesis = face_key.paint_synthesis };
        for (faces.items, 0..) |face, i| {
            if (!file.Face.lessThan({}, face, probe) and !file.Face.lessThan({}, probe, face)) slot.* = @intCast(i);
        }
    }

    const reports = try a.alloc(FaceReport, faces.items.len);
    errdefer a.free(reports);
    for (reports, faces.items) |*report, face| report.* = .{ .face = face };
    var report: Report = .{ .faces = reports, .empties_dropped = harvest.empty_glyphs.count() >= glyph_atlas.max_empty_entries };

    // Items, deduplicated by file record (two live faces can share one identity).
    var items: std.ArrayList(Item) = .empty;
    var entries = harvest.lookup.iterator();
    while (entries.next()) |kv| {
        const face = face_ids.get(kv.key_ptr.face).? orelse continue;
        if (kv.key_ptr.glyph == 0) {
            reports[face].notdef += 1;
            continue;
        }
        try items.append(s, .{ .key = kv.key_ptr.*, .face = face, .rows = harvest.entries.items[kv.value_ptr.*].h, .entry = kv.value_ptr.* });
    }
    for (harvest.empty_glyphs.keys()) |key| {
        const face = face_ids.get(key.face).? orelse continue;
        if (key.glyph == 0) {
            reports[face].notdef += 1;
            continue;
        }
        try items.append(s, .{ .key = key, .face = face, .rows = 0, .entry = null });
    }
    std.mem.sort(Item, items.items, {}, Item.recordLess);
    unique = 0;
    for (items.items) |item| {
        if (unique > 0 and !Item.recordLess({}, items.items[unique - 1], item)) continue;
        items.items[unique] = item;
        unique += 1;
    }
    items.shrinkRetainingCapacity(unique);
    for (reports) |r| report.notdef += r.notdef;

    // Place in a fresh atlas, face then height descending.
    std.mem.sort(Item, items.items, {}, Item.placementLess);
    var fresh = try glyph_atlas.Atlas.init(s, .{ .page_size = options.page_size, .sdf_pages = 1024, .bitmap_pages = 1024 });
    const placed = try s.alloc(?glyph_atlas.Id, items.items.len);
    for (items.items, placed) |item, *slot| {
        slot.* = null;
        const id = item.entry orelse {
            reports[item.face].empty += 1;
            continue;
        };
        const entry = harvest.entries.items[id];
        const mode: api.GlyphMode = @fromBackingInt(item.key.mode);
        const pad = glyph_atlas.padding(mode);
        if (@as(u32, entry.w) + 2 * pad > options.page_size or @as(u32, entry.h) + 2 * pad > options.page_size) {
            reports[item.face].oversized += 1;
            continue;
        }
        const edge: usize = harvest.size;
        const origin = (@as(usize, entry.bin.y) * glyph_atlas.tile + pad) * edge + @as(usize, entry.bin.x) * glyph_atlas.tile + pad;
        slot.* = (try fresh.placeGlyph(item.key, .{
            .width = entry.w,
            .rows = entry.h,
            .left = entry.left,
            .top = entry.top,
            .gray_ok = true,
            .buffer = harvest.pages[entry.page].pixels[origin..].ptr,
            .stride = edge,
            .flipped = false,
        })) orelse unreachable;
        reports[item.face].glyphs += 1;
        const placed_entry = fresh.entries.items[slot.*.?];
        reports[item.face].tiles += @as(u64, placed_entry.bin.w) * placed_entry.bin.h;
    }

    // Used pages in index order become file pages 0..n.
    const page_map = try s.alloc(u16, fresh.pages.len);
    var page_count: usize = 0;
    var tiles: u64 = 0;
    for (fresh.pages, page_map) |page, *slot| {
        if (!page.used) continue;
        slot.* = @intCast(page_count);
        page_count += 1;
    }
    for (reports) |r| {
        report.glyphs += r.glyphs;
        report.empty += r.empty;
        report.oversized += r.oversized;
        tiles += r.tiles;
    }
    report.pages = @intCast(@min(page_count, std.math.maxInt(u16)));
    const page_tiles = @as(u64, options.page_size / glyph_atlas.tile) * (options.page_size / glyph_atlas.tile);
    report.fill = if (page_count == 0) 0 else @floatCast(@as(f64, @floatFromInt(tiles)) / @as(f64, @floatFromInt(page_tiles * page_count)));
    const problem: Problem = if (report.oversized != 0) .oversized else if (page_count > options.max_pages) .overflow else .none;
    if (problem != .none) return .{ .bytes = null, .problem = problem, .report = report };

    const records = try s.alloc(file.Glyph, items.items.len);
    var count: usize = 0;
    for (items.items, placed) |item, maybe| {
        var record = item.record();
        if (maybe) |id| {
            const e = fresh.entries.items[id];
            record.page = page_map[e.page];
            record.bin_x = e.bin.x;
            record.bin_y = e.bin.y;
            record.bin_w = e.bin.w;
            record.bin_h = e.bin.h;
            record.width = e.w;
            record.rows = e.h;
            record.left = std.math.cast(i16, e.left) orelse return .{ .bytes = null, .problem = .bearing_range, .report = report };
            record.top = std.math.cast(i16, e.top) orelse return .{ .bytes = null, .problem = .bearing_range, .report = report };
        } else if (item.entry == null) {
            record.empty = true;
        } else continue;
        records[count] = record;
        count += 1;
    }
    std.mem.sort(file.Glyph, records[0..count], {}, file.Glyph.lessThan);
    const pages = try s.alloc([]const u8, page_count);
    for (fresh.pages, page_map) |page, slot| {
        if (page.used) pages[slot] = page.pixels;
    }
    const bytes = file.write(a, .{
        .pseudo = options.pseudo,
        .raster_hash = font.raster_hash,
        .style_set_hash = options.style_set_hash,
        .locale_hash = options.locale_hash,
        .page_size = options.page_size,
        .locale = options.locale,
        .faces = faces.items,
        .glyphs = records[0..count],
        .pages = pages,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TooLarge => return .{ .bytes = null, .problem = .too_large, .report = report },
    };
    report.bytes = bytes.len;
    return .{ .bytes = bytes, .problem = .none, .report = report };
}
