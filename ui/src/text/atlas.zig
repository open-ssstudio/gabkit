const std = @import("std");
const api = @import("gk_ui_text_api");
const c = @import("text_native");
const font = @import("fonts.zig");
const Allocator = std.mem.Allocator;

pub const tile = 8;
const max_page_size = 4096;
const pinned_age = std.math.maxInt(u64);
pub const max_empty_entries = 1024;
pub fn padding(mode: api.GlyphMode) u16 {
    return if (mode == .sdf) font.sdf_spread + 1 else 1;
}

pub const Config = struct {
    page_size: u16 = 1024,
    sdf_pages: u16 = 4,
    bitmap_pages: u16 = 2,
};

pub const Key = packed struct(u96) {
    face: font.FaceId,
    glyph: u32,
    size: u22,
    embolden: bool = false,
    reserved: u8 = 0,
    mode: u1,
};

pub const Id = u32;

/// A glyph rasterized ahead of its first use, on a worker thread. The engine thread copies it into a page.
pub const Ready = struct {
    /// `pending`: the worker did not produce it, so the atlas rasterizes it on the engine's own face.
    state: enum { pending, bitmap, empty, failed } = .pending,
    err: api.Error = error.FontLoad,
    width: u32 = 0,
    rows: u32 = 0,
    left: i32 = 0,
    top: i32 = 0,
    gray_ok: bool = false,
    /// `rows` rows of `width` bytes, top row first.
    pixels: []const u8 = &.{},
};

/// The rasterized glyph `pin` places: from a face or from a `Ready` result.
pub const Glyph = struct {
    width: u32,
    rows: u32,
    left: i32,
    top: i32,
    gray_ok: bool,
    buffer: ?[*]const u8,
    stride: usize,
    /// FreeType bitmaps with a negative pitch store the bottom row first.
    flipped: bool,
};

const Rect = struct { x: u16, y: u16, w: u16, h: u16 };
const Placement = struct { page: u16, bin: Rect };

fn overlaps(a: Rect, b: Rect) bool {
    return a.x < b.x + b.w and b.x < a.x + a.w and a.y < b.y + b.h and b.y < a.y + a.h;
}

pub const Entry = struct {
    key: Key,
    last_used: u64,
    refs: usize = 1,
    pending_refs: usize = 0,
    next_pending: ?Id = null,
    page: u16,
    bin: Rect,
    w: u16,
    h: u16,
    left: i32,
    top: i32,
    next_free: ?Id = null,
    active: bool = true,

    pub fn source(entry: Entry) api.Rect {
        const pad = padding(@fromBackingInt(@intCast(entry.key.mode)));
        return .{
            .x = @floatFromInt(@as(u32, entry.bin.x) * tile + pad),
            .y = @floatFromInt(@as(u32, entry.bin.y) * tile + pad),
            .w = @floatFromInt(entry.w),
            .h = @floatFromInt(entry.h),
        };
    }
};

const Page = struct {
    mode: api.GlyphMode,
    used: bool = false,
    pixels: []u8 = &.{},
    snapshot: []u8 = &.{},
    owners: []u32 = &.{},
    dirty_top: u16,
    dirty_end: u16 = 0,

    fn init(page: *Page, a: Allocator, edge: u16) api.Error!void {
        const area = @as(usize, edge) * edge;
        const pixels = try a.alloc(u8, area);
        errdefer a.free(pixels);
        const snapshot = try a.alloc(u8, area);
        errdefer a.free(snapshot);
        const owners = try a.alloc(u32, area / (tile * tile));
        @memset(pixels, 0);
        @memset(owners, 0);
        page.pixels = pixels;
        page.snapshot = snapshot;
        page.owners = owners;
        page.dirty_top = 0;
        page.dirty_end = edge;
    }

    fn deinit(page: *Page, a: Allocator) void {
        a.free(page.pixels);
        a.free(page.snapshot);
        a.free(page.owners);
    }

    fn find(owners: []const u32, edge: u16, width: u16, height: u16, excluded: u32) ?Rect {
        for (0..edge - height + 1) |y| {
            var x: usize = 0;
            candidate: while (x + width <= edge) {
                for (y..y + height) |row| {
                    const base = row * edge + x;
                    for (owners[base .. base + width], 0..) |owner, dx| {
                        if (owner != 0 and owner != excluded) {
                            x += dx + 1;
                            continue :candidate;
                        }
                    }
                }
                return .{ .x = @intCast(x), .y = @intCast(y), .w = width, .h = height };
            }
        }
        return null;
    }

    fn mark(owners: []u32, edge: usize, bin: Rect, owner: u32) void {
        for (bin.y..@as(usize, bin.y) + bin.h) |y| {
            const start = y * edge + bin.x;
            @memset(owners[start .. start + bin.w], owner);
        }
    }

    fn write(page: *Page, edge: usize, bin: Rect, bitmap: Glyph) void {
        const pad = padding(page.mode);
        const stride = bitmap.stride;
        const x = @as(usize, bin.x) * tile;
        const y = @as(usize, bin.y) * tile;
        const w = @as(usize, bin.w) * tile;
        const h = @as(usize, bin.h) * tile;
        for (y..y + h) |row| @memset(page.pixels[row * edge + x ..][0..w], 0);
        for (0..bitmap.rows) |row| {
            const src = if (!bitmap.flipped) row else bitmap.rows - row - 1;
            const dst = (y + pad + row) * edge + x + pad;
            @memcpy(page.pixels[dst..][0..bitmap.width], bitmap.buffer.?[src * stride ..][0..bitmap.width]);
        }
        page.dirty_top = @min(page.dirty_top, @as(u16, @intCast(y)));
        page.dirty_end = @max(page.dirty_end, @as(u16, @intCast(y + h)));
    }
};

pub const Atlas = struct {
    a: Allocator,
    pages: []Page,
    uploads: []api.Upload,
    size: u16,
    entries: std.ArrayList(Entry) = .empty,
    lookup: std.AutoHashMapUnmanaged(Key, Id) = .empty,
    empty_glyphs: std.array_hash_map.Auto(Key, void) = .empty,
    empty_victim: usize = 0,
    free: ?Id = null,
    pending: ?Id = null,
    tick: u64 = 0,
    ages: []u64 = &.{},
    evictions: usize = 0,
    over_budget: usize = 0,
    /// Pins served by the loaded baked set.
    baked_hits: usize = 0,
    /// Glyph rasters consumed: on the engine thread or from a worker, including empty and failed results.
    rasterized: usize = 0,
    entry_limit: ?usize = null,
    /// Glyphs rasterized ahead of this layout's emission; consumed by `pin`. Entries point into worker results.
    ready: std.AutoHashMapUnmanaged(Key, *const Ready) = .empty,

    pub fn init(a: Allocator, config: Config) api.Error!Atlas {
        const count = @as(usize, config.sdf_pages) + config.bitmap_pages;
        if (config.page_size < tile or config.page_size % tile != 0 or config.page_size > max_page_size or
            count == 0 or count > std.math.maxInt(u16) + 1) return error.FontLoad;
        const pages = try a.alloc(Page, count);
        errdefer a.free(pages);
        const uploads = try a.alloc(api.Upload, count);
        for (pages, 0..) |*page, i| {
            page.* = .{ .mode = if (i < config.sdf_pages) .sdf else .bitmap, .dirty_top = config.page_size };
        }
        return .{ .a = a, .pages = pages, .uploads = uploads, .size = config.page_size };
    }

    pub fn deinit(atlas: *Atlas) void {
        for (atlas.pages) |*page| page.deinit(atlas.a);
        atlas.a.free(atlas.pages);
        atlas.a.free(atlas.uploads);
        atlas.a.free(atlas.ages);
        atlas.entries.deinit(atlas.a);
        atlas.lookup.deinit(atlas.a);
        atlas.empty_glyphs.deinit(atlas.a);
        atlas.ready.deinit(atlas.a);
    }

    /// True when `pin` would rasterize `key`: it is neither resident nor known to be empty.
    pub fn missing(atlas: *const Atlas, key: Key) bool {
        return !atlas.lookup.contains(key) and !atlas.empty_glyphs.contains(key);
    }

    /// The largest glyph edge a page of `mode` holds, or null when the atlas has no such page.
    pub fn maxEdge(atlas: *const Atlas, mode: api.GlyphMode) ?u16 {
        const pad = padding(mode);
        if (atlas.size <= 2 * pad or (mode == .sdf and atlas.pages[0].mode != .sdf) or
            (mode == .bitmap and atlas.pages[atlas.pages.len - 1].mode != .bitmap)) return null;
        return atlas.size - 2 * pad;
    }

    /// Open the first page of `mode` now, so the first glyph does not allocate it.
    pub fn openPage(atlas: *Atlas, mode: api.GlyphMode) api.Error!void {
        for (atlas.pages) |*page| {
            if (page.mode != mode) continue;
            if (page.pixels.len == 0) try page.init(atlas.a, atlas.size);
            return;
        }
    }

    pub fn bytesUsed(atlas: *const Atlas) usize {
        var used: usize = 0;
        for (atlas.pages) |page| used += page.pixels.len;
        return used;
    }

    pub fn reserve(atlas: *Atlas, entries: u32, sdf_pages: u16, bitmap_pages: u16) api.Error!void {
        const edge: usize = atlas.size / tile;
        // At most one entry fits per tile. The hash map rounds to a power of two in a u32.
        const slots = @max(atlas.entry_limit orelse atlas.entries.items.len, @min(entries, @as(u64, edge * edge) * atlas.pages.len));
        const max_hash_entries = ((@as(u64, 1) << 31) * std.hash_map.default_max_load_percentage - 1) / 100;
        if (slots > max_hash_entries) return error.OutOfMemory;
        try atlas.entries.ensureTotalCapacityPrecise(atlas.a, @intCast(slots));
        try atlas.lookup.ensureTotalCapacity(atlas.a, @intCast(slots));
        try atlas.empty_glyphs.ensureTotalCapacity(atlas.a, max_empty_entries);
        if (atlas.ages.len == 0) atlas.ages = try atlas.a.alloc(u64, edge * edge);
        var remaining = [2]u16{ bitmap_pages, sdf_pages };
        for (atlas.pages) |*page| {
            const mode = @backingInt(page.mode);
            if (remaining[mode] == 0) continue;
            remaining[mode] -= 1;
            if (page.pixels.len == 0) try page.init(atlas.a, atlas.size);
        }
        atlas.entry_limit = @intCast(slots);
    }

    /// Pin a resident glyph, or return null when it is not resident (rasterize it with `pinMiss`).
    pub fn pinHit(atlas: *Atlas, key: Key) ?Id {
        atlas.tick += 1;
        const id = atlas.lookup.get(key) orelse return null;
        const entry = &atlas.entries.items[id];
        entry.refs += 1;
        entry.last_used = atlas.tick;
        return id;
    }

    pub fn pin(atlas: *Atlas, key: Key, face: *font.Face) api.Error!?Id {
        return atlas.pinHit(key) orelse atlas.pinMiss(key, face);
    }

    /// Rasterize a glyph that `pinHit` did not find: from `ready` when a worker produced it, else on `face`.
    pub fn pinMiss(atlas: *Atlas, key: Key, face: *font.Face) api.Error!?Id {
        if (atlas.empty_glyphs.contains(key)) return null;
        if (atlas.ready.get(key)) |ready| {
            if (try atlas.fromReady(key, ready)) |found| return atlas.placeGlyph(key, found);
            if (ready.state != .pending) return null;
        }
        return atlas.rasterOnFace(key, face);
    }

    /// Insert a worker's result as an unpinned resident glyph (prewarm). A pending result is rasterized on `face`.
    pub fn insertReady(atlas: *Atlas, key: Key, ready: *const Ready, face: *font.Face) api.Error!void {
        atlas.tick += 1;
        if (atlas.lookup.contains(key) or atlas.empty_glyphs.contains(key)) return;
        const id = blk: {
            if (try atlas.fromReady(key, ready)) |found| break :blk try atlas.placeGlyph(key, found);
            if (ready.state != .pending) return;
            break :blk try atlas.rasterOnFace(key, face);
        };
        if (id) |pinned| atlas.release(pinned);
    }

    fn rasterOnFace(atlas: *Atlas, key: Key, face: *font.Face) api.Error!?Id {
        atlas.rasterized += 1;
        const mode: api.GlyphMode = @fromBackingInt(@intCast(key.mode));
        const max_edge = atlas.maxEdge(mode) orelse return error.OutOfMemory;
        const slot = face.raster(key.glyph, key.size, mode, key.embolden, max_edge) catch |err| switch (err) {
            error.FontLoad => return atlas.rememberEmpty(key),
            else => return err,
        };
        const bitmap = slot.bitmap;
        return atlas.placeGlyph(key, .{
            .width = bitmap.width,
            .rows = bitmap.rows,
            .left = slot.bitmap_left,
            .top = slot.bitmap_top,
            .gray_ok = bitmap.pixel_mode == c.FT_PIXEL_MODE_GRAY and bitmap.num_grays == if (mode == .sdf) @as(c_ushort, 255) else 256,
            .buffer = bitmap.buffer,
            .stride = @abs(bitmap.pitch),
            .flipped = bitmap.pitch < 0,
        });
    }

    /// The glyph for a finished worker result. Null for a pending result, and for a failed or empty one
    /// that the caller turns into a remembered empty glyph or an error.
    fn fromReady(atlas: *Atlas, key: Key, ready: *const Ready) api.Error!?Glyph {
        if (ready.state != .pending) atlas.rasterized += 1;
        switch (ready.state) {
            .pending => return null,
            .empty => {
                _ = try atlas.rememberEmpty(key);
                return null;
            },
            .failed => {
                if (ready.err == error.FontLoad) {
                    _ = try atlas.rememberEmpty(key);
                    return null;
                }
                return ready.err;
            },
            .bitmap => return .{
                .width = ready.width,
                .rows = ready.rows,
                .left = ready.left,
                .top = ready.top,
                .gray_ok = ready.gray_ok,
                .buffer = ready.pixels.ptr,
                .stride = ready.width,
                .flipped = false,
            },
        }
    }

    pub fn placeGlyph(atlas: *Atlas, key: Key, bitmap: Glyph) api.Error!?Id {
        const mode: api.GlyphMode = @fromBackingInt(@intCast(key.mode));
        const pad = padding(mode);
        if (bitmap.width == 0 or bitmap.rows == 0 or bitmap.buffer == null) return atlas.rememberEmpty(key);
        if (@as(u64, bitmap.width) + @as(u32, 2) * pad > atlas.size or @as(u64, bitmap.rows) + @as(u32, 2) * pad > atlas.size)
            return error.OutOfMemory;
        if (!bitmap.gray_ok) return atlas.rememberEmpty(key);
        const w: u16 = @intCast(std.math.divCeil(u32, bitmap.width + 2 * pad, tile) catch unreachable);
        const h: u16 = @intCast(std.math.divCeil(u32, bitmap.rows + 2 * pad, tile) catch unreachable);
        const at_budget = if (atlas.entry_limit) |limit| atlas.lookup.count() >= limit else false;
        const victim = if (at_budget) atlas.oldestUnpinned() else null;
        const grow_past_budget = at_budget and victim == null;
        if (victim == null) {
            // Reserve metadata before modifying page ownership.
            try atlas.lookup.ensureUnusedCapacity(atlas.a, 1);
            if (atlas.free == null) try atlas.entries.ensureUnusedCapacity(atlas.a, 1);
        }
        // Treat the LRU entry as empty during search, then evict it only if the glyph fits.
        const excluded = if (victim) |id| id + 1 else 0;
        const placement = (try atlas.place(mode, w, h, atlas.entry_limit == null or grow_past_budget, excluded)) orelse
            (try atlas.reclaim(mode, w, h, excluded)) orelse
            (try atlas.place(mode, w, h, true, excluded)) orelse return error.OutOfMemory;
        if (victim) |id| {
            if (atlas.entries.items[id].active) atlas.evict(id);
        }
        const id = atlas.free orelse @as(Id, @intCast(atlas.entries.items.len));
        if (atlas.free) |free| {
            atlas.free = atlas.entries.items[free].next_free;
        } else {
            atlas.entries.appendAssumeCapacity(undefined);
        }
        const page = &atlas.pages[placement.page];
        page.used = true;
        Page.mark(page.owners, atlas.size / tile, placement.bin, id + 1);
        page.write(atlas.size, placement.bin, bitmap);
        atlas.entries.items[id] = .{
            .key = key,
            .last_used = atlas.tick,
            .page = placement.page,
            .bin = placement.bin,
            .w = @intCast(bitmap.width),
            .h = @intCast(bitmap.rows),
            .left = bitmap.left,
            .top = bitmap.top,
        };
        atlas.lookup.putAssumeCapacityNoClobber(key, id);
        if (grow_past_budget) atlas.over_budget += 1;
        return id;
    }

    fn rememberEmpty(atlas: *Atlas, key: Key) api.Error!?Id {
        if (atlas.empty_glyphs.count() < max_empty_entries) {
            try atlas.empty_glyphs.ensureUnusedCapacity(atlas.a, 1);
        } else {
            atlas.empty_glyphs.swapRemoveAt(atlas.empty_victim);
            atlas.empty_victim = (atlas.empty_victim + 1) % max_empty_entries;
        }
        atlas.empty_glyphs.putAssumeCapacityNoClobber(key, {});
        return null;
    }

    fn place(atlas: *Atlas, mode: api.GlyphMode, w: u16, h: u16, open: bool, excluded: u32) api.Error!?Placement {
        var unopened: ?u16 = null;
        for (atlas.pages, 0..) |*page, i| {
            if (page.mode != mode) continue;
            if (page.pixels.len == 0) {
                if (unopened == null) unopened = @intCast(i);
            } else if (Page.find(page.owners, atlas.size / tile, w, h, excluded)) |bin| {
                return .{ .page = @intCast(i), .bin = bin };
            }
        }
        if (if (open) unopened else null) |i| {
            try atlas.pages[i].init(atlas.a, atlas.size);
            return .{ .page = i, .bin = .{ .x = 0, .y = 0, .w = w, .h = h } };
        }
        return null;
    }

    fn reclaim(atlas: *Atlas, mode: api.GlyphMode, w: u16, h: u16, excluded: u32) api.Error!?Placement {
        const edge: usize = atlas.size / tile;
        if (atlas.ages.len == 0) atlas.ages = try atlas.a.alloc(u64, edge * edge);
        var best: ?Placement = null;
        var newest: u64 = pinned_age;
        for (atlas.pages, 0..) |page, i| {
            if (page.mode != mode or page.owners.len == 0) continue;
            for (page.owners, atlas.ages) |owner, *age| {
                age.* = if (owner == 0 or owner == excluded) 0 else blk: {
                    const entry = &atlas.entries.items[owner - 1];
                    break :blk if (entry.refs == 0) entry.last_used else pinned_age;
                };
            }
            // Two sliding maxima score every rectangle by its newest overlapping glyph in linear time.
            for (0..edge) |y| windowMax(atlas.ages[y * edge ..], 1, edge, w);
            for (0..edge - w + 1) |x| windowMax(atlas.ages[x..], edge, edge, h);
            for (0..edge - h + 1) |y| {
                for (0..edge - w + 1) |x| {
                    const age = atlas.ages[y * edge + x];
                    if (age >= newest) continue;
                    newest = age;
                    best = .{ .page = @intCast(i), .bin = .{ .x = @intCast(x), .y = @intCast(y), .w = w, .h = h } };
                }
            }
        }
        const placement = best orelse return null;
        for (atlas.entries.items, 0..) |entry, i| {
            if (entry.active and entry.page == placement.page and overlaps(entry.bin, placement.bin)) {
                std.debug.assert(entry.refs == 0);
                atlas.evict(@intCast(i));
            }
        }
        return placement;
    }

    fn windowMax(ages: []u64, stride: usize, count: usize, width: usize) void {
        var queue: [max_page_size / tile]struct { index: usize, age: u64 } = undefined;
        var head: usize = 0;
        var tail: usize = 0;
        for (0..count) |i| {
            const age = ages[i * stride];
            if (head < tail and queue[head].index + width == i) head += 1;
            while (head < tail and queue[tail - 1].age <= age) tail -= 1;
            queue[tail] = .{ .index = i, .age = age };
            tail += 1;
            if (i + 1 >= width) ages[(i + 1 - width) * stride] = queue[head].age;
        }
    }

    fn oldestUnpinned(atlas: *const Atlas) ?Id {
        var victim: ?Id = null;
        var oldest: u64 = pinned_age;
        for (atlas.entries.items, 0..) |entry, i| {
            if (entry.active and entry.refs == 0 and entry.last_used < oldest) {
                oldest = entry.last_used;
                victim = @intCast(i);
            }
        }
        return victim;
    }

    fn evict(atlas: *Atlas, id: Id) void {
        const entry = &atlas.entries.items[id];
        const removed = atlas.lookup.remove(entry.key);
        std.debug.assert(removed);
        Page.mark(atlas.pages[entry.page].owners, atlas.size / tile, entry.bin, 0);
        entry.active = false;
        entry.next_free = atlas.free;
        atlas.free = id;
        atlas.evictions += 1;
    }

    pub fn release(atlas: *Atlas, id: Id) void {
        const entry = &atlas.entries.items[id];
        std.debug.assert(entry.active and entry.refs > 0);
        entry.refs -= 1;
    }

    pub fn deferRelease(atlas: *Atlas, id: Id) void {
        const entry = &atlas.entries.items[id];
        std.debug.assert(entry.active and entry.pending_refs < entry.refs);
        if (entry.pending_refs == 0) {
            entry.next_pending = atlas.pending;
            atlas.pending = id;
        }
        entry.pending_refs += 1;
    }

    pub fn flushReleases(atlas: *Atlas) void {
        while (atlas.pending) |id| {
            const entry = &atlas.entries.items[id];
            atlas.pending = entry.next_pending;
            entry.refs -= entry.pending_refs;
            entry.pending_refs = 0;
            entry.next_pending = null;
        }
    }

    pub fn takeUploads(atlas: *Atlas) []const api.Upload {
        var count: usize = 0;
        const w: usize = atlas.size;
        for (atlas.pages, 0..) |*page, i| {
            if (!page.used or page.dirty_top >= page.dirty_end) continue;
            const offset = @as(usize, page.dirty_top) * w;
            const h = page.dirty_end - page.dirty_top;
            const snapshot = page.snapshot[0 .. h * w];
            @memcpy(snapshot, page.pixels[offset..][0..snapshot.len]);
            atlas.uploads[count] = .{
                .atlas = @intCast(i),
                .x = 0,
                .y = page.dirty_top,
                .w = atlas.size,
                .h = h,
                .pixels = snapshot,
            };
            count += 1;
            page.dirty_top = atlas.size;
            page.dirty_end = 0;
        }
        return atlas.uploads[0..count];
    }
};
