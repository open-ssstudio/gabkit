const std = @import("std");
const api = @import("gk_ui_text_api");
const c = @import("text_native");
const font = @import("fonts.zig");
const glyph_file = @import("glyph_file.zig");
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

/// Ids with this bit set name a glyph of a baked set (`loadBaked`): bits 24..30 the set, bits 0..23 the glyph record.
pub const baked_bit: Id = 1 << 31;
const baked_set_shift = 24;
const baked_index_mask: Id = (1 << baked_set_shift) - 1;
/// The record index that marks an empty baked glyph in the map; never pinned.
const baked_empty: Id = baked_index_mask;
/// The most glyph records a baked set holds.
pub const max_baked_glyphs = baked_empty;
/// Live sets (one per loaded blob) plus sets still retiring (pinned by layouts made before an unload). A layout that
/// is never released keeps its set retiring, and its slot taken, for as long as it lives.
pub const max_baked_sets = 16;
comptime {
    std.debug.assert(max_baked_sets <= 1 << (31 - baked_set_shift));
}

/// A placed glyph as a quad needs it: the page, the source rectangle and the bearing.
pub const Placed = struct { page: u16, src: api.Rect, left: i32, top: i32 };

const BakedGlyph = struct {
    page: u16,
    bin_x: u16,
    bin_y: u16,
    w: u16,
    h: u16,
    left: i16,
    top: i16,
    mode: api.GlyphMode,
    /// False when the record's face resolved to no face of the engine: it is never served.
    served: bool,
    /// A blank outline: mapped so the key is known, never pinned.
    empty: bool,
    key: Key,
};

/// One loaded glyph atlas. Its pixels and records are borrowed from the blob, which must stay alive until the set
/// retires (`borrows`).
const BakedSet = struct {
    state: enum { free, live, retiring } = .free,
    glyphs: []BakedGlyph = &.{},
    /// Atlas page id of each page of the blob.
    pages: []u16 = &.{},
    /// Layout pins on this set's glyphs, and pins whose release is queued until the next `flushReleases`.
    pins: usize = 0,
    pending: usize = 0,
    bytes: []const u8 = &.{},
};

/// An atlas page id past the dynamic pages, lent to a baked set's page.
const BakedPage = struct {
    set: ?u8 = null,
    mode: api.GlyphMode = .sdf,
    pixels: []const u8 = &.{},
    /// Uploaded whole at the next `takeUploads`.
    upload: bool = false,
};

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
    /// The live baked sets' glyphs by runtime key; a key two sets hold maps to the lower slot (the pixels are
    /// identical). Never evicted and outside `entry_limit`.
    baked: std.AutoHashMapUnmanaged(Key, Id) = .empty,
    sets: [max_baked_sets]BakedSet = @splat(.{}),
    /// Page ids `pages.len + i`.
    baked_pages: std.ArrayList(BakedPage) = .empty,
    /// The upload array a load replaced; freed at the next `takeUploads`, so a taken slice stays valid until then.
    old_uploads: []api.Upload = &.{},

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
        atlas.baked.deinit(atlas.a);
        for (&atlas.sets) |*set| atlas.freeSet(set);
        atlas.baked_pages.deinit(atlas.a);
        atlas.a.free(atlas.old_uploads);
    }

    /// True when `pin` would rasterize `key`: it is neither resident nor known to be empty.
    pub fn missing(atlas: *const Atlas, key: Key) bool {
        return !atlas.lookup.contains(key) and !atlas.empty_glyphs.contains(key) and !atlas.baked.contains(key);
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

    /// Frees the pixel, snapshot and ownership memory of every dynamic page that holds no pinned glyph, and the
    /// reclaim scratch, and returns the bytes released. The page's resident glyphs are evicted: a later pin rasterizes
    /// them again and opens the page afresh, which uploads it whole. A page with any pinned glyph stays as it is, and so
    /// do baked sets. For a low-memory trim, between frames: the host keeps its GPU texture.
    pub fn trim(atlas: *Atlas) usize {
        var freed: usize = 0;
        for (atlas.pages, 0..) |*page, i| {
            if (page.pixels.len == 0) continue;
            var pinned = false;
            for (atlas.entries.items) |entry| {
                if (entry.active and entry.page == i and entry.refs != 0) {
                    pinned = true;
                    break;
                }
            }
            if (pinned) continue;
            for (atlas.entries.items, 0..) |entry, id| {
                if (entry.active and entry.page == i) atlas.evict(@intCast(id));
            }
            freed += page.pixels.len + page.snapshot.len + page.owners.len * @sizeOf(u32);
            page.deinit(atlas.a);
            page.pixels = &.{};
            page.snapshot = &.{};
            page.owners = &.{};
            page.used = false;
            page.dirty_top = atlas.size;
            page.dirty_end = 0;
        }
        freed += atlas.ages.len * @sizeOf(u64);
        atlas.a.free(atlas.ages);
        atlas.ages = &.{};
        return freed;
    }

    /// Evict the dynamic glyphs of the faces `dead` marks (indexed by face id; faces past its end stay), and forget
    /// their empty glyphs. A glyph a layout still pins stays until that layout is released and it ages out. Baked
    /// sets are not touched. Returns the number of glyphs evicted. Allocates nothing.
    pub fn dropFaces(atlas: *Atlas, dead: []const bool) usize {
        var dropped: usize = 0;
        for (atlas.entries.items, 0..) |entry, id| {
            if (entry.active and entry.refs == 0 and entry.key.face < dead.len and dead[entry.key.face]) {
                atlas.evict(@intCast(id));
                dropped += 1;
            }
        }
        var at = atlas.empty_glyphs.count();
        while (at > 0) {
            at -= 1;
            const face = atlas.empty_glyphs.keys()[at].face;
            if (face < dead.len and dead[face]) atlas.empty_glyphs.swapRemoveAt(at);
        }
        return dropped;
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
        const id = atlas.lookup.get(key) orelse return if (atlas.baked.count() == 0) null else atlas.pinBaked(key);
        const entry = &atlas.entries.items[id];
        entry.refs += 1;
        entry.last_used = atlas.tick;
        return id;
    }

    fn pinBaked(atlas: *Atlas, key: Key) ?Id {
        const id = atlas.baked.get(key) orelse return null;
        if (id & baked_index_mask == baked_empty) return null;
        atlas.sets[setOf(id)].pins += 1;
        atlas.baked_hits += 1;
        return id;
    }

    fn setOf(id: Id) u8 {
        return @intCast((id >> baked_set_shift) & 0x7f);
    }

    /// The page, source rectangle and bearing of a pinned glyph, resident or baked.
    pub fn placed(atlas: *const Atlas, id: Id) Placed {
        if (id & baked_bit == 0) {
            const entry = &atlas.entries.items[id];
            return .{ .page = entry.page, .src = entry.source(), .left = entry.left, .top = entry.top };
        }
        const glyph = atlas.sets[setOf(id)].glyphs[id & baked_index_mask];
        const pad = padding(glyph.mode);
        return .{
            .page = glyph.page,
            .src = .{
                .x = @floatFromInt(@as(u32, glyph.bin_x) * tile + pad),
                .y = @floatFromInt(@as(u32, glyph.bin_y) * tile + pad),
                .w = @floatFromInt(glyph.w),
                .h = @floatFromInt(glyph.h),
            },
            .left = glyph.left,
            .top = glyph.top,
        };
    }

    /// The mode of atlas page `page`, dynamic or baked.
    pub fn pageMode(atlas: *const Atlas, page: u16) api.GlyphMode {
        if (page < atlas.pages.len) return atlas.pages[page].mode;
        return atlas.baked_pages.items[page - atlas.pages.len].mode;
    }

    /// True when a set slot is free for `loadBaked`.
    pub fn canLoadBaked(atlas: *const Atlas) bool {
        for (atlas.sets) |set| if (set.state == .free) return true;
        return false;
    }

    /// Add `view` as a live baked set beside the ones already live. `faces` maps each of the blob's faces to a live
    /// face, or null when no font of the engine matches it (its glyphs then rasterize at runtime). The caller has
    /// checked the raster hash and page size. Returns the number of glyphs the set serves, or null when every set slot
    /// is taken (`canLoadBaked`). Nothing changes when it returns null or fails.
    pub fn loadBaked(atlas: *Atlas, view: glyph_file.View, faces: []const ?font.FaceId) api.Error!?u32 {
        std.debug.assert(view.page_size == atlas.size and view.glyph_count < max_baked_glyphs and faces.len == view.face_count);
        const slot: u8 = for (atlas.sets, 0..) |set, i| {
            if (set.state == .free) break @intCast(i);
        } else return null;
        // A freed page id is reused only for a page of its mode: the host sized its texture for that mode.
        var free_pages = [2]usize{ 0, 0 };
        for (atlas.baked_pages.items) |page| {
            if (page.set == null) free_pages[@backingInt(page.mode)] += 1;
        }
        var need = [2]usize{ 0, 0 };
        for (0..view.page_count) |i| need[@backingInt(view.pageMode(@intCast(i)))] += 1;
        const grow = (need[0] -| free_pages[0]) + (need[1] -| free_pages[1]);
        const page_ids = atlas.pages.len + atlas.baked_pages.items.len + grow;
        if (page_ids > std.math.maxInt(u16) + 1) return error.OutOfMemory;
        var served: u32 = 0;
        for (0..view.glyph_count) |i| served += @intFromBool(faces[view.glyph(@intCast(i)).face] != null);

        const glyphs = try atlas.a.alloc(BakedGlyph, view.glyph_count);
        errdefer atlas.a.free(glyphs);
        const pages = try atlas.a.alloc(u16, view.page_count);
        errdefer atlas.a.free(pages);
        try atlas.baked_pages.ensureUnusedCapacity(atlas.a, grow);
        try atlas.baked.ensureUnusedCapacity(atlas.a, served);
        if (page_ids > atlas.uploads.len) {
            const uploads = try atlas.a.alloc(api.Upload, page_ids);
            // The array the last `takeUploads` returned stays valid until the next take; a newer one was never
            // returned and can go now.
            if (atlas.old_uploads.len == 0) atlas.old_uploads = atlas.uploads else atlas.a.free(atlas.uploads);
            atlas.uploads = uploads;
        }

        // Nothing fails from here on.
        for (pages, 0..) |*id, i| {
            const mode = view.pageMode(@intCast(i));
            const free = for (atlas.baked_pages.items, 0..) |page, at| {
                if (page.set == null and page.mode == mode) break at;
            } else blk: {
                atlas.baked_pages.appendAssumeCapacity(.{});
                break :blk atlas.baked_pages.items.len - 1;
            };
            atlas.baked_pages.items[free] = .{ .set = slot, .mode = mode, .pixels = view.page(@intCast(i)), .upload = true };
            id.* = @intCast(atlas.pages.len + free);
        }
        for (glyphs, 0..) |*out, i| {
            const record = view.glyph(@intCast(i));
            const face = faces[record.face];
            out.* = .{
                .page = if (record.empty) 0 else pages[record.page],
                .bin_x = record.bin_x,
                .bin_y = record.bin_y,
                .w = record.width,
                .h = record.rows,
                .left = record.left,
                .top = record.top,
                .mode = record.mode,
                .served = face != null,
                .empty = record.empty,
                .key = .{ .face = face orelse 0, .glyph = record.glyph, .size = @intCast(record.size), .embolden = record.embolden, .mode = @intCast(@backingInt(record.mode)) },
            };
        }
        atlas.sets[slot] = .{ .state = .live, .glyphs = glyphs, .pages = pages, .bytes = view.bytes };
        atlas.serveSet(slot);
        return served;
    }

    /// Map the served glyphs of set `slot` that no lower live set already maps. Capacity is reserved.
    fn serveSet(atlas: *Atlas, slot: u8) void {
        for (atlas.sets[slot].glyphs, 0..) |glyph, i| {
            if (!glyph.served) continue;
            const got = atlas.baked.getOrPutAssumeCapacity(glyph.key);
            if (got.found_existing and setOf(got.value_ptr.*) < slot) continue;
            const index: Id = if (glyph.empty) baked_empty else @intCast(i);
            got.value_ptr.* = baked_bit | (@as(Id, slot) << baked_set_shift) | index;
        }
    }

    /// Stop serving the live baked sets loaded from `bytes` (any that overlap it); their glyphs rasterize at runtime
    /// unless another live set holds them. Their pages stay valid for layouts that pinned them and retire at the first
    /// `takeUploads` that finds no pin on the set. Returns whether a set was unloaded. Allocates nothing.
    pub fn unloadBaked(atlas: *Atlas, bytes: []const u8) bool {
        var any = false;
        for (&atlas.sets) |*set| {
            if (set.state != .live or !overlapsBytes(set.bytes, bytes)) continue;
            set.state = .retiring;
            any = true;
        }
        if (!any) return false;
        // Rebuild from the sets still live: their entries fit the capacity the bigger map had.
        atlas.baked.clearRetainingCapacity();
        for (atlas.sets, 0..) |set, slot| {
            if (set.state == .live) atlas.serveSet(@intCast(slot));
        }
        return true;
    }

    /// Stop serving every live baked set (`unloadBaked`).
    pub fn unloadAllBaked(atlas: *Atlas) void {
        for (&atlas.sets) |*set| {
            if (set.state == .live) set.state = .retiring;
        }
        atlas.baked.clearRetainingCapacity();
    }

    /// Free every retiring set nothing pins. Call before `flushReleases`, so a release queued this frame keeps its
    /// pages until the next take (the host may still draw those quads).
    pub fn retireBaked(atlas: *Atlas) void {
        for (&atlas.sets, 0..) |*set, i| {
            if (set.state != .retiring or set.pins != 0) continue;
            for (atlas.baked_pages.items) |*page| {
                // The id keeps its mode: the host's texture for it was sized for that mode.
                if (page.set == @as(u8, @intCast(i))) page.* = .{ .mode = page.mode };
            }
            atlas.freeSet(set);
        }
    }

    fn freeSet(atlas: *Atlas, set: *BakedSet) void {
        atlas.a.free(set.glyphs);
        atlas.a.free(set.pages);
        set.* = .{};
    }

    /// True while a baked set (live or retiring) still borrows memory inside `bytes`.
    pub fn borrows(atlas: *const Atlas, bytes: []const u8) bool {
        for (atlas.sets) |set| {
            if (set.state != .free and overlapsBytes(set.bytes, bytes)) return true;
        }
        return false;
    }

    /// True while a live baked set was loaded from (memory overlapping) `bytes`.
    pub fn serves(atlas: *const Atlas, bytes: []const u8) bool {
        for (atlas.sets) |set| {
            if (set.state == .live and overlapsBytes(set.bytes, bytes)) return true;
        }
        return false;
    }

    fn overlapsBytes(a: []const u8, b: []const u8) bool {
        const x = @intFromPtr(a.ptr);
        const y = @intFromPtr(b.ptr);
        return x < y + b.len and y < x + a.len;
    }

    pub fn pin(atlas: *Atlas, key: Key, face: *font.Face) api.Error!?Id {
        return atlas.pinHit(key) orelse atlas.pinMiss(key, face);
    }

    /// Rasterize a glyph that `pinHit` did not find: from `ready` when a worker produced it, else on `face`.
    pub fn pinMiss(atlas: *Atlas, key: Key, face: *font.Face) api.Error!?Id {
        if (atlas.empty_glyphs.contains(key)) return null;
        if (atlas.baked.get(key)) |id| {
            // Only an empty baked glyph reaches here: `pinHit` pins the others.
            std.debug.assert(id & baked_index_mask == baked_empty);
            atlas.baked_hits += 1;
            return null;
        }
        if (atlas.ready.get(key)) |ready| {
            if (try atlas.fromReady(key, ready)) |found| return atlas.placeGlyph(key, found);
            if (ready.state != .pending) return null;
        }
        return atlas.rasterOnFace(key, face);
    }

    /// Insert a worker's result as an unpinned resident glyph (prewarm). A pending result is rasterized on `face`.
    pub fn insertReady(atlas: *Atlas, key: Key, ready: *const Ready, face: *font.Face) api.Error!void {
        atlas.tick += 1;
        if (!atlas.missing(key)) return;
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
        if (id & baked_bit != 0) {
            const set = &atlas.sets[setOf(id)];
            std.debug.assert(set.pins > set.pending);
            set.pins -= 1;
            return;
        }
        const entry = &atlas.entries.items[id];
        std.debug.assert(entry.active and entry.refs > 0);
        entry.refs -= 1;
    }

    pub fn deferRelease(atlas: *Atlas, id: Id) void {
        if (id & baked_bit != 0) {
            const set = &atlas.sets[setOf(id)];
            std.debug.assert(set.pending < set.pins);
            set.pending += 1;
            return;
        }
        const entry = &atlas.entries.items[id];
        std.debug.assert(entry.active and entry.pending_refs < entry.refs);
        if (entry.pending_refs == 0) {
            entry.next_pending = atlas.pending;
            atlas.pending = id;
        }
        entry.pending_refs += 1;
    }

    pub fn flushReleases(atlas: *Atlas) void {
        for (&atlas.sets) |*set| {
            set.pins -= set.pending;
            set.pending = 0;
        }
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
        for (atlas.baked_pages.items, atlas.pages.len..) |*page, i| {
            if (!page.upload) continue;
            page.upload = false;
            atlas.uploads[count] = .{ .atlas = @intCast(i), .x = 0, .y = 0, .w = atlas.size, .h = atlas.size, .pixels = page.pixels };
            count += 1;
        }
        atlas.a.free(atlas.old_uploads);
        atlas.old_uploads = &.{};
        return atlas.uploads[0..count];
    }
};
