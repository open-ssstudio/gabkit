const std = @import("std");
const c = @import("text_native");
const api = @import("gk_ui_text_api");
const provider = @import("provider.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const synthetic_bold = 0.035;
pub const sdf_px = api.sdf_px;
pub const sdf_spread = 6;
pub const max_canvas_size = 16384;
/// Bump whenever `rasterGlyph` or the atlas placement can produce different pixels for the same key; baked glyph
/// atlases (`glyph_file.zig`) made before the bump are then stale and rasterize at runtime instead.
pub const raster_version: u32 = 1;
/// Matrix of the synthetic slant `openFtFace` applies, in 16.16.
pub const slant_xy: c.FT_Fixed = 13933;

/// Identity of everything that shapes a rasterized glyph's pixels and placement, stored in baked glyph atlases.
pub const raster_hash: u64 = blk: {
    @setEvalBranchQuota(100_000);
    const fields = [_]u64{
        raster_version,
        c.FREETYPE_MAJOR,
        c.FREETYPE_MINOR,
        c.FREETYPE_PATCH,
        sdf_px,
        sdf_spread,
        8, // atlas tile edge
        sdf_spread + 1, // SDF padding
        1, // bitmap padding
        @as(u32, @bitCast(@as(f32, synthetic_bold))),
        slant_xy,
    };
    var bytes: [fields.len * 8]u8 = undefined;
    for (fields, 0..) |field, i| std.mem.writeInt(u64, bytes[i * 8 ..][0..8], field, .little);
    break :blk std.hash.XxHash3.hash(0, &bytes);
};

const max_font_bytes = 128 << 20;
const max_fallback_attempts = 32;
const max_coverage_entries = 4096;
const max_cached_cluster = 8;
const max_chain_misses = 4096;

fn skipsSystemFallback(cp: u32) bool {
    return @import("emoji_presentation.zig").contains(cp);
}

fn coverageIgnorable(cp: u32) bool {
    return cp == 0x200c or cp == 0x200d or (cp >= 0xfe00 and cp <= 0xfe0f) or
        (cp >= 0xe0100 and cp <= 0xe01ef);
}

pub const Effects = struct {
    outline: f32 = 0,
    shadow: [2]f32 = .{ 0, 0 },
    glow: f32 = 0,
};

pub const Style = struct {
    name: []const u8,
    fonts: []const provider.File,
    size: f32,
    mode: api.GlyphMode = .sdf,
    weight: f32 = 400,
    width: f32 = 100,
    italic: bool = false,
    effects: Effects = .{},
    features: []const []const u8 = &.{},
    language: []const u8 = "",
};

/// One style's replacement inside a `FontSet`. Only `fonts` is required; a null field keeps the style's own value.
pub const FontVariant = struct {
    /// The name of a style registered before the set.
    style: []const u8,
    /// The fonts the style uses while the set is current, in fallback order.
    fonts: []const provider.File,
    /// Replaces the style's `size`.
    size: ?f32 = null,
    /// Replaces the style's `weight`.
    weight: ?f32 = null,
    /// Replaces the style's `width`.
    width: ?f32 = null,
    /// Replaces the style's OpenType `features`.
    features: ?[]const []const u8 = null,
    /// Replaces the style's `language`.
    language: ?[]const u8 = null,
};

/// A named font configuration (typically one per locale or script) that `useFontSet` makes current at run time.
/// A style not listed in `variants` keeps its own fonts.
pub const FontSet = struct {
    /// The name `useFontSet` takes.
    name: []const u8,
    variants: []const FontVariant = &.{},
    /// Appended after the chain of every style, listed or not (a global fallback list for the set).
    fallbacks: []const provider.File = &.{},
};

/// Errors of a font set switch: `error.UnknownFontSet` for a name no set has, and the engine's errors.
pub const SetError = api.Error || error{UnknownFontSet};

pub const Catalog = struct {
    styles: []const Style,
    /// Font sets registered after the styles, which `useFontSet` can switch to.
    font_sets: []const FontSet = &.{},
};

pub const Asset = struct {
    path: []const u8,
    bytes: []const u8,
};

pub const Resolved = struct {
    style: Style,
    features: []const c.hb_feature_t,
};

const FontMemory = union(enum) {
    map: Io.File.MemoryMap,
    region: []u8,
    asset: []const u8,
    unavailable,

    fn bytes(memory: FontMemory) api.Error![]const u8 {
        return switch (memory) {
            .map => |map| map.memory,
            .region => |region| region,
            .asset => |asset| asset,
            .unavailable => error.FontLoad,
        };
    }

    fn deinit(memory: *FontMemory, io: Io) void {
        switch (memory.*) {
            .map => |*map| map.destroy(io),
            .region => |region| std.heap.page_allocator.free(region),
            .asset, .unavailable => {},
        }
    }
};

const FontData = struct {
    path: []const u8,
    system: bool,
    memory: FontMemory,
    /// XxHash3 of the decompressed font bytes, computed on first use (`Fonts.contentHash`).
    content_hash: ?u64 = null,

    fn deinit(data: *FontData, a: Allocator, io: Io) void {
        data.memory.deinit(io);
        a.free(data.path);
    }
};

pub const FaceId = u32;

pub const FaceKey = struct {
    data: u32,
    index: u32,
    weight: f32,
    width: f32,
    italic: bool,
    paint_synthesis: bool,
};

const MissingGlyph = packed struct(u96) {
    data: u32,
    index: u32,
    cp: u32,

    fn slot(key: MissingGlyph) usize {
        const face = (@as(u64, key.data) << 32) | key.index;
        return @intCast(std.hash.Wyhash.hash(face, std.mem.asBytes(&key.cp)) % max_chain_misses);
    }
};

const SystemMiss = struct {
    path_hash: u64,
    index: u32,
    cp: u32,

    fn slot(key: SystemMiss) usize {
        const seed = (@as(u64, key.index) << 32) | key.cp;
        return @intCast(std.hash.Wyhash.hash(seed, std.mem.asBytes(&key.path_hash)) % max_chain_misses);
    }
};

const CoverageKey = struct {
    style: api.StyleId,
    language: c.hb_language_t,
    cps: []const u32,
    chain_only: bool = false,
    emphasis: u2 = 0,
};

const SavedCoverageKey = struct {
    style: api.StyleId,
    language: c.hb_language_t,
    cps: [max_cached_cluster]u32 = undefined,
    len: u8,
    chain_only: bool,
    emphasis: u2,

    fn init(key: CoverageKey) SavedCoverageKey {
        var saved: SavedCoverageKey = .{
            .style = key.style,
            .language = key.language,
            .len = @intCast(key.cps.len),
            .chain_only = key.chain_only,
            .emphasis = key.emphasis,
        };
        @memcpy(saved.cps[0..key.cps.len], key.cps);
        return saved;
    }

    const Context = struct {
        pub fn hash(_: @This(), key: SavedCoverageKey) u32 {
            var h = std.hash.Wyhash.init(key.style);
            h.update(std.mem.asBytes(&key.language));
            h.update(std.mem.asBytes(&key.chain_only));
            h.update(std.mem.asBytes(&key.emphasis));
            h.update(std.mem.sliceAsBytes(key.cps[0..key.len]));
            return @truncate(h.final());
        }

        pub fn eql(_: @This(), a: SavedCoverageKey, b: SavedCoverageKey, _: usize) bool {
            return a.style == b.style and a.language == b.language and a.chain_only == b.chain_only and a.emphasis == b.emphasis and
                std.mem.eql(u32, a.cps[0..a.len], b.cps[0..b.len]);
        }
    };
};

pub const Face = struct {
    key: FaceKey,
    ft: c.FT_Face,
    hb: *c.hb_font_t,
    em: f32,
    baseline: f32,
    height: f32,
    embolden: f32,
    slanted: bool,
    real_bold: bool,
    real_italic: bool,
    cap_height: f32,
    raster_size: u32 = 0,

    fn deinit(face: Face) void {
        c.hb_font_destroy(face.hb);
        _ = c.FT_Done_Face(face.ft);
    }

    /// True when the face maps `cp` to a glyph, or `cp` needs none (controls, joiners, selectors).
    pub fn covers(face: *const Face, cp: u32) bool {
        return coverageIgnorable(cp) or c.FT_Get_Char_Index(face.ft, cp) != 0;
    }

    fn missingCodepoint(face: *const Face, cps: []const u32) ?u32 {
        for (cps) |cp| {
            if (!coverageIgnorable(cp) and c.FT_Get_Char_Index(face.ft, cp) == 0) return cp;
        }
        return null;
    }

    pub fn raster(face: *Face, glyph: u32, size: u32, mode: api.GlyphMode, embolden: bool, max_edge: u16) api.Error!*const c.FT_GlyphSlotRec {
        return rasterGlyph(face.ft, &face.raster_size, face.embolden, glyph, size, mode, embolden, max_edge);
    }
};

/// Rasterize one glyph on `ft`, a face with its own size cache `raster_size`. Used by the engine's faces
/// and by the raster workers' private faces, so both produce the same pixels.
pub fn rasterGlyph(ft: c.FT_Face, raster_size: *u32, face_embolden: f32, glyph: u32, size: u32, mode: api.GlyphMode, embolden: bool, max_edge: u16) api.Error!*const c.FT_GlyphSlotRec {
    if (raster_size.* != size) {
        if (c.FT_Set_Char_Size(ft, 0, @intCast(size), 72, 72) != 0) return error.FontLoad;
        raster_size.* = size;
    }
    const flags = c.FT_LOAD_NO_BITMAP | (if (mode == .sdf) c.FT_LOAD_NO_HINTING else 0);
    if (c.FT_Load_Glyph(ft, glyph, @intCast(flags)) != 0) return error.FontLoad;
    const slot = ft.*.glyph;
    if (slot.*.format != c.FT_GLYPH_FORMAT_OUTLINE) return error.FontLoad;
    if (slot.*.outline.n_points == 0) return slot;
    const weight = if (embolden) synthetic_bold else face_embolden;
    if (weight > 0) {
        const strength: c.FT_Pos = @intFromFloat(@as(f32, @floatFromInt(size)) * weight);
        if (c.FT_Outline_Embolden(&slot.*.outline, strength) != 0) return error.FontLoad;
        if (mode == .bitmap) {
            const offset = -@divTrunc(strength, 2);
            c.FT_Outline_Translate(&slot.*.outline, offset, offset);
        }
    }
    var bounds: c.FT_BBox = undefined;
    c.FT_Outline_Get_CBox(&slot.*.outline, &bounds);
    const field_pad: i64 = if (mode == .sdf) 2 * sdf_spread else 0;
    if (@divFloor(@as(i64, bounds.xMax) + 63, 64) - @divFloor(@as(i64, bounds.xMin), 64) + field_pad > max_edge or
        @divFloor(@as(i64, bounds.yMax) + 63, 64) - @divFloor(@as(i64, bounds.yMin), 64) + field_pad > max_edge)
        return error.OutOfMemory;
    // Coverage resolves overlapping contours before the distance transform.
    if (c.FT_Render_Glyph(slot, c.FT_RENDER_MODE_NORMAL) != 0) return error.FontLoad;
    if (mode == .sdf and slot.*.bitmap.rows != 0 and slot.*.bitmap.width != 0 and
        c.FT_Render_Glyph(slot, c.FT_RENDER_MODE_SDF) != 0) return error.FontLoad;
    return slot;
}

/// FreeType's allocator table for libraries the raster workers create. FreeType only reads it.
pub var worker_memory: c.FT_MemoryRec_ = @import("native_alloc.zig").ft_memory;

/// A FreeType library with the engine's modules and SDF spread.
pub fn newLibrary(memory: *c.FT_MemoryRec_) api.Error!c.FT_Library {
    var ft: c.FT_Library = null;
    if (c.FT_New_Library(memory, &ft) != 0) return error.FontLoad;
    errdefer _ = c.FT_Done_Library(ft);
    c.FT_Add_Default_Modules(ft);
    c.FT_Set_Default_Properties(ft);
    const spread: c_uint = sdf_spread;
    if (c.FT_Property_Set(ft, "bsdf", "spread", &spread) != 0) return error.FontLoad;
    return ft;
}

const StoredVariant = struct { style: api.StyleId, resolved: Resolved };

const StoredSet = struct {
    name: []const u8,
    variants: []const StoredVariant,
    fallbacks: []const provider.File,
};

pub const Fonts = struct {
    a: Allocator,
    arena: std.heap.ArenaAllocator,
    io: Io,
    ft: c.FT_Library,
    ft_memory: *c.FT_MemoryRec_,
    root: []const u8,
    assets: []const Asset,
    fallback: provider.Provider,
    blobs: std.ArrayList(FontData) = .empty,
    faces: std.ArrayList(Face) = .empty,
    bad_faces: std.ArrayList(FaceKey) = .empty,
    /// The styles as registered, before any font set. `styles` holds what is in effect now.
    base: std.ArrayList(Resolved) = .empty,
    styles: std.ArrayList(Resolved) = .empty,
    sets: std.ArrayList(StoredSet) = .empty,
    /// Index into `sets` of the font set in effect, null for the registered styles.
    active: ?u32 = null,
    /// Backs the font lists of `styles` while a set with `fallbacks` is active.
    chains: std.heap.ArenaAllocator,
    /// `reserve` asked for the bold and italic faces too, so a switch warms them as well.
    attributed: bool = false,
    names: std.StringHashMapUnmanaged(api.StyleId) = .empty,
    coverage: std.array_hash_map.Custom(SavedCoverageKey, ?FaceId, SavedCoverageKey.Context, true) = .empty,
    coverage_victim: usize = 0,
    chain_misses: []?MissingGlyph = &.{},
    system_misses: []?SystemMiss = &.{},
    desktop_cmaps: std.AutoHashMapUnmanaged(usize, ?*c.hb_set_t) = .empty,
    defaults: []const provider.File,

    pub fn init(a: Allocator, io: Io, root: []const u8, assets: []const Asset, fallback: provider.Provider, defaults: []const provider.File) api.Error!Fonts {
        const memory = try a.create(c.FT_MemoryRec_);
        errdefer a.destroy(memory);
        memory.* = @import("native_alloc.zig").ft_memory;
        const ft = try newLibrary(memory);
        errdefer _ = c.FT_Done_Library(ft);
        return .{
            .a = a,
            .arena = .init(a),
            .chains = .init(a),
            .io = io,
            .ft = ft,
            .ft_memory = memory,
            .root = root,
            .assets = assets,
            .fallback = fallback,
            .defaults = defaults,
        };
    }

    pub fn deinit(fonts: *Fonts) void {
        for (fonts.faces.items) |face| face.deinit();
        _ = c.FT_Done_Library(fonts.ft);
        fonts.a.destroy(fonts.ft_memory);
        for (fonts.blobs.items) |*blob| blob.deinit(fonts.a, fonts.io);
        fonts.faces.deinit(fonts.a);
        fonts.bad_faces.deinit(fonts.a);
        fonts.blobs.deinit(fonts.a);
        fonts.styles.deinit(fonts.a);
        fonts.base.deinit(fonts.a);
        fonts.sets.deinit(fonts.a);
        fonts.chains.deinit();
        fonts.names.deinit(fonts.a);
        fonts.coverage.deinit(fonts.a);
        fonts.a.free(fonts.chain_misses);
        fonts.a.free(fonts.system_misses);
        var cmaps = fonts.desktop_cmaps.valueIterator();
        while (cmaps.next()) |entry| if (entry.*) |set| c.hb_set_destroy(set);
        fonts.desktop_cmaps.deinit(fonts.a);
        fonts.arena.deinit();
    }

    pub fn loadCatalog(fonts: *Fonts, zon: [:0]const u8) !void {
        var arena = std.heap.ArenaAllocator.init(fonts.a);
        defer arena.deinit();
        var diagnostics: std.zon.parse.Diagnostics = undefined;
        const catalog = try std.zon.parse.fromSlice(Catalog, .{
            .gpa = fonts.a,
            .arena = arena.allocator(),
            .source = zon,
            .diagnostics = &diagnostics,
        });
        const start = fonts.styles.items.len;
        const sets_start = fonts.sets.items.len;
        errdefer {
            for (fonts.styles.items[start..]) |entry| {
                const removed = fonts.names.remove(entry.style.name);
                std.debug.assert(removed);
            }
            fonts.styles.shrinkRetainingCapacity(start);
            fonts.base.shrinkRetainingCapacity(start);
            fonts.sets.shrinkRetainingCapacity(sets_start);
        }
        for (catalog.styles) |entry| _ = try fonts.add(entry);
        for (catalog.font_sets) |set| try fonts.addSet(set);
    }

    /// Validate `style` and copy it, with its parsed features, into `own`.
    fn makeResolved(own: Allocator, style: Style) api.Error!Resolved {
        if (style.name.len == 0 or style.fonts.len == 0 or style.language.len >= 128 or std.mem.indexOfScalar(u8, style.language, 0) != null or
            !positive(style.size) or !positive(style.weight) or !positive(style.width)) return error.UnknownStyle;
        for (style.fonts) |file| if (file.path.len == 0) return error.UnknownStyle;
        var feature_buffer: [32]c.hb_feature_t = undefined;
        if (style.features.len > feature_buffer.len) return error.UnknownStyle;
        const parsed = feature_buffer[0..style.features.len];
        for (style.features, parsed) |source, *feature| {
            if (source.len > std.math.maxInt(c_int) or c.hb_feature_from_string(source.ptr, @intCast(source.len), feature) == 0 or
                feature.start != 0 or feature.end != std.math.maxInt(c_uint)) return error.UnknownStyle;
        }
        const features = try own.dupe(c.hb_feature_t, parsed);
        var saved = style;
        const files = try own.dupe(provider.File, style.fonts);
        for (files) |*file| file.path = try own.dupe(u8, file.path);
        saved.fonts = files;
        saved.name = try own.dupe(u8, style.name);
        saved.language = try own.dupe(u8, style.language);
        const sources = try own.dupe([]const u8, style.features);
        for (sources) |*feature| feature.* = try own.dupe(u8, feature.*);
        saved.features = sources;
        return .{ .style = saved, .features = features };
    }

    pub fn add(fonts: *Fonts, style: Style) api.Error!api.StyleId {
        if (fonts.names.contains(style.name)) return error.UnknownStyle;
        const base = try makeResolved(fonts.arena.allocator(), style);
        const id: api.StyleId = @intCast(fonts.styles.items.len);
        // While a set is active a new style gets the set's fallbacks like every other.
        const current = try fonts.effective(base, null, fonts.active, fonts.chains.allocator());
        try fonts.styles.ensureUnusedCapacity(fonts.a, 1);
        try fonts.base.ensureUnusedCapacity(fonts.a, 1);
        try fonts.names.put(fonts.a, base.style.name, id);
        fonts.base.appendAssumeCapacity(base);
        fonts.styles.appendAssumeCapacity(current);
        return id;
    }

    /// Register a font set. Its variants name styles that are already registered.
    pub fn addSet(fonts: *Fonts, set: FontSet) api.Error!void {
        if (set.name.len == 0 or fonts.findSet(set.name) != null) return error.UnknownStyle;
        for (set.fallbacks) |file| if (file.path.len == 0) return error.UnknownStyle;
        const own = fonts.arena.allocator();
        const variants = try own.alloc(StoredVariant, set.variants.len);
        for (set.variants, variants, 0..) |variant, *stored, i| {
            const id = fonts.names.get(variant.style) orelse return error.UnknownStyle;
            for (variants[0..i]) |earlier| if (earlier.style == id) return error.UnknownStyle;
            var merged = fonts.base.items[id].style;
            merged.fonts = variant.fonts;
            if (variant.size) |v| merged.size = v;
            if (variant.weight) |v| merged.weight = v;
            if (variant.width) |v| merged.width = v;
            if (variant.features) |v| merged.features = v;
            if (variant.language) |v| merged.language = v;
            stored.* = .{ .style = id, .resolved = try makeResolved(own, merged) };
        }
        const fallbacks = try own.dupe(provider.File, set.fallbacks);
        for (fallbacks) |*file| file.path = try own.dupe(u8, file.path);
        const name = try own.dupe(u8, set.name);
        try fonts.sets.append(fonts.a, .{ .name = name, .variants = variants, .fallbacks = fallbacks });
    }

    /// The index of the font set called `name`, or null.
    pub fn findSet(fonts: *const Fonts, name: []const u8) ?u32 {
        for (fonts.sets.items, 0..) |set, i| if (std.mem.eql(u8, set.name, name)) return @intCast(i);
        return null;
    }

    /// The style `base` (registered as `id`, or null for one being added) as `set` configures it; the font list of a
    /// style that gains fallbacks is allocated from `arena`.
    fn effective(fonts: *const Fonts, base: Resolved, id: ?api.StyleId, set_index: ?u32, arena: Allocator) api.Error!Resolved {
        var resolved = base;
        const set = fonts.sets.items[set_index orelse return resolved];
        if (id) |style| for (set.variants) |variant| {
            if (variant.style == style) resolved = variant.resolved;
        };
        if (set.fallbacks.len == 0) return resolved;
        const chain = try arena.alloc(provider.File, resolved.style.fonts.len + set.fallbacks.len);
        @memcpy(chain[0..resolved.style.fonts.len], resolved.style.fonts);
        var n = resolved.style.fonts.len;
        for (set.fallbacks) |file| {
            const present = for (chain[0..n]) |have| {
                if (have.index == file.index and std.mem.eql(u8, have.path, file.path)) break true;
            } else false;
            if (present) continue;
            chain[n] = file;
            n += 1;
        }
        resolved.style.fonts = chain[0..n];
        return resolved;
    }

    /// Make font set `name` current, or the registered styles for null. Returns the faces no style uses any more
    /// (indexed by `FaceId`; the caller frees it with `fonts.a` and drops their cached words and glyphs), or null when
    /// `name` is already current. The fonts of every style the switch changes are opened first, so a failure leaves
    /// the old set in effect; `error.FontLoad` means none of a changed style's fonts could be opened. Allocates; layouts
    /// that used the old fonts are stale.
    pub fn useSet(fonts: *Fonts, name: ?[]const u8) SetError!?[]bool {
        const index: ?u32 = if (name) |n| fonts.findSet(n) orelse return error.UnknownFontSet else null;
        if (index == fonts.active) return null;
        var next = std.heap.ArenaAllocator.init(fonts.a);
        errdefer next.deinit();
        const count = fonts.styles.items.len;
        const current = try fonts.a.alloc(Resolved, count);
        defer fonts.a.free(current);
        for (current, fonts.base.items[0..count], 0..) |*slot, base, id| {
            slot.* = try fonts.effective(base, @intCast(id), index, next.allocator());
        }
        const stale = try fonts.a.alloc(bool, count);
        defer fonts.a.free(stale);
        for (stale, current, fonts.styles.items) |*is_stale, new, old| {
            is_stale.* = !sameFaces(old.style, new.style);
            // A style none of whose fonts open would fail every layout, so the switch is refused.
            if (is_stale.* and !try fonts.warmSpec(new.style, fonts.attributed)) return error.FontLoad;
        }
        const dead = try fonts.deadFaces(current);
        // Nothing below fails.
        @memcpy(fonts.styles.items, current);
        fonts.active = index;
        fonts.chains.deinit();
        fonts.chains = next;
        var at = fonts.coverage.count();
        while (at > 0) {
            at -= 1;
            if (stale[fonts.coverage.keys()[at].style]) fonts.coverage.swapRemoveAt(at);
        }
        return dead;
    }

    fn sameFaces(a: Style, b: Style) bool {
        if (a.weight != b.weight or a.width != b.width or a.fonts.len != b.fonts.len) return false;
        for (a.fonts, b.fonts) |x, y| if (x.index != y.index or !std.mem.eql(u8, x.path, y.path)) return false;
        return true;
    }

    /// Faces whose font file no style in `current` names. System fallback faces and the default fonts stay live.
    fn deadFaces(fonts: *Fonts, current: []const Resolved) api.Error![]bool {
        const named = try fonts.a.alloc(bool, fonts.blobs.items.len);
        defer fonts.a.free(named);
        for (named, fonts.blobs.items) |*is_named, blob| {
            is_named.* = blob.system or listed(fonts.defaults, blob.path) or for (current) |resolved| {
                if (listed(resolved.style.fonts, blob.path)) break true;
            } else false;
        }
        const dead = try fonts.a.alloc(bool, fonts.faces.items.len);
        for (dead, fonts.faces.items) |*is_dead, face| is_dead.* = !named[face.key.data];
        return dead;
    }

    fn listed(files: []const provider.File, path: []const u8) bool {
        for (files) |file| if (std.mem.eql(u8, file.path, path)) return true;
        return false;
    }

    pub fn resolveStyle(fonts: *Fonts, name: []const u8) api.Error!api.StyleId {
        if (fonts.names.get(name)) |id| return id;
        const imported = (api.gum_style.parse(name) catch return error.UnknownStyle) orelse return error.UnknownStyle;
        var files: std.ArrayList(provider.File) = .empty;
        defer files.deinit(fonts.a);
        if (!std.mem.eql(u8, imported.family, "Default")) try files.append(fonts.a, .{ .path = imported.family });
        try files.appendSlice(fonts.a, fonts.defaults);
        return fonts.add(.{
            .name = name,
            .fonts = files.items,
            .size = imported.size,
            .weight = imported.weight,
            .italic = imported.italic,
            .mode = if (imported.bitmap) .bitmap else .sdf,
            .effects = .{ .outline = imported.outline },
        });
    }

    pub fn reserve(fonts: *Fonts, attributed: bool) api.Error!void {
        fonts.attributed = fonts.attributed or attributed;
        try fonts.coverage.ensureTotalCapacity(fonts.a, max_coverage_entries);
        try fonts.reserveChainMisses();
        if (fonts.fallback.candidate(0) != null) try fonts.reserveSystemMisses();
        for (0..fonts.styles.items.len) |id| try fonts.warmStyle(@intCast(id), attributed);
    }

    /// Load every font file in a style's chain and open its face, so the first layout does neither.
    /// The read-only bytes of font blob `data`, valid until the engine is destroyed (system fonts: until dropped).
    pub fn blobBytes(fonts: *const Fonts, data: u32) ?[]const u8 {
        return fonts.blobs.items[data].memory.bytes() catch null;
    }

    /// XxHash3 of blob `data`'s decompressed bytes, hashed once and cached. Null when the blob did not load.
    pub fn contentHash(fonts: *Fonts, data: u32) ?u64 {
        const blob = &fonts.blobs.items[data];
        if (blob.content_hash) |known| return known;
        const bytes = blob.memory.bytes() catch return null;
        blob.content_hash = std.hash.XxHash3.hash(0, bytes);
        return blob.content_hash;
    }

    /// The blob for a non-system font file, loading it on first use.
    pub fn fileData(fonts: *Fonts, file: []const u8) api.Error!u32 {
        return fonts.dataFor(file, false);
    }

    /// Open (or find) the face `key` names. Used to map a baked glyph atlas's faces to live faces.
    pub fn openKey(fonts: *Fonts, key: FaceKey) api.Error!FaceId {
        const spec: Style = .{ .name = "", .fonts = &.{}, .size = 1, .weight = key.weight, .width = key.width, .italic = key.italic };
        return fonts.openFace(key.data, key.index, spec, key.paint_synthesis);
    }

    pub fn warmStyle(fonts: *Fonts, id: api.StyleId, attributed: bool) api.Error!void {
        _ = try fonts.warmSpec(fonts.styles.items[id].style, attributed);
    }

    /// Open every loadable font of `spec`. Returns false when none of them opened.
    fn warmSpec(fonts: *Fonts, spec: Style, attributed: bool) api.Error!bool {
        var opened = false;
        for (spec.fonts) |file| {
            const data = fonts.dataFor(file.path, false) catch |err| switch (err) {
                error.FontLoad => continue,
                else => return err,
            };
            opened = try fonts.warmFace(data, file.index, spec, false) or opened;
            if (attributed) {
                for (0..4) |emphasis| {
                    _ = try fonts.warmFace(data, file.index, emphasisStyle(spec, @intCast(emphasis)), true);
                }
            }
        }
        return opened;
    }

    fn warmFace(fonts: *Fonts, data: u32, index: u32, spec: Style, paint_synthesis: bool) api.Error!bool {
        _ = fonts.openFace(data, index, spec, paint_synthesis) catch |err| switch (err) {
            error.FontLoad => return false,
            else => return err,
        };
        return true;
    }

    fn loadData(fonts: *Fonts, file: []const u8, system: bool) api.Error!u32 {
        const path = if (system or std.fs.path.isAbsolute(file) or fonts.root.len == 0) file else try std.fs.path.join(fonts.a, &.{ fonts.root, file });
        defer if (path.ptr != file.ptr) fonts.a.free(path);
        try fonts.blobs.ensureUnusedCapacity(fonts.a, 1);
        const owned_key = try fonts.a.dupe(u8, file);
        var blob: FontData = .{ .path = owned_key, .system = system, .memory = .unavailable };

        var asset: ?[]const u8 = null;
        if (!system) for (fonts.assets) |entry| {
            if (std.mem.eql(u8, entry.path, file)) {
                asset = entry.bytes;
                break;
            }
        };
        blob.memory = fonts.loadMemory(path, asset) catch |err| {
            if (err == error.FontLoad) fonts.blobs.appendAssumeCapacity(blob) else fonts.a.free(owned_key);
            return err;
        };
        const id: u32 = @intCast(fonts.blobs.items.len);
        fonts.blobs.appendAssumeCapacity(blob);
        return id;
    }

    fn loadMemory(fonts: *Fonts, path: []const u8, asset: ?[]const u8) api.Error!FontMemory {
        if (asset) |bytes| {
            return if (isCompressed(bytes)) .{ .region = try decompress(bytes) } else .{ .asset = bytes };
        }
        const handle = Io.Dir.cwd().openFile(fonts.io, path, .{}) catch return error.FontLoad;
        defer handle.close(fonts.io);
        const stat = handle.stat(fonts.io) catch return error.FontLoad;
        if (stat.kind != .file or stat.size < 4 or stat.size > max_font_bytes) return error.FontLoad;
        var map = Io.File.MemoryMap.create(fonts.io, handle, .{
            .len = @intCast(stat.size),
            .protection = .{ .read = true },
            .populate = false,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.FontLoad,
        };
        if (isCompressed(map.memory)) {
            defer map.destroy(fonts.io);
            return .{ .region = try decompress(map.memory) };
        }
        return .{ .map = map };
    }

    fn dataFor(fonts: *Fonts, file: []const u8, system: bool) api.Error!u32 {
        // Avoid constructing the joined path on a warm lookup.
        for (fonts.blobs.items, 0..) |blob, i| {
            if (blob.system == system and std.mem.eql(u8, blob.path, file)) return @intCast(i);
        }
        return fonts.loadData(file, system);
    }

    pub fn open(fonts: *Fonts, file: provider.File, spec: Style, system: bool) api.Error!FaceId {
        return fonts.openFace(try fonts.dataFor(file.path, system), file.index, spec, false);
    }

    fn openFace(fonts: *Fonts, data: u32, index: u32, spec: Style, paint_synthesis: bool) api.Error!FaceId {
        const bytes = try fonts.blobs.items[data].memory.bytes();
        const key: FaceKey = .{ .data = data, .index = index, .weight = spec.weight, .width = spec.width, .italic = spec.italic, .paint_synthesis = paint_synthesis };
        for (fonts.faces.items, 0..) |face, i| {
            if (std.meta.eql(face.key, key)) return @intCast(i);
        }
        for (fonts.bad_faces.items) |bad| {
            if (std.meta.eql(bad, key)) return error.FontLoad;
        }
        try fonts.faces.ensureUnusedCapacity(fonts.a, 1);
        const face = fonts.newFace(key, bytes) catch |err| {
            if (err == error.FontLoad) try fonts.bad_faces.append(fonts.a, key);
            return err;
        };
        const id: FaceId = @intCast(fonts.faces.items.len);
        fonts.faces.appendAssumeCapacity(face);
        return id;
    }

    fn newFace(fonts: *Fonts, key: FaceKey, bytes: []const u8) api.Error!Face {
        // HarfBuzz first: a color or bitmap font is rejected before FreeType does any more work.
        const blob = c.hb_blob_create(bytes.ptr, @intCast(bytes.len), c.HB_MEMORY_MODE_READONLY, null, null) orelse return error.OutOfMemory;
        defer c.hb_blob_destroy(blob);
        const hb_face = c.hb_face_create(blob, key.index) orelse return error.OutOfMemory;
        defer c.hb_face_destroy(hb_face);
        if (c.hb_face_get_glyph_count(hb_face) == 0) return error.FontLoad;
        for ([_]*const [4]u8{ "COLR", "CBDT", "sbix", "SVG " }) |table| {
            const contents = c.hb_face_reference_table(hb_face, tag(table));
            defer c.hb_blob_destroy(contents);
            if (c.hb_blob_get_length(contents) != 0) return error.FontLoad;
        }
        const hb = c.hb_font_create(hb_face) orelse return error.OutOfMemory;
        errdefer c.hb_font_destroy(hb);
        c.hb_ot_font_set_funcs(hb);

        const opened = try openFtFace(fonts.ft, fonts.a, key, bytes, hb);
        errdefer _ = c.FT_Done_Face(opened.ft);
        const ft = opened.ft;
        if (opened.embolden > 0) c.hb_font_set_synthetic_bold(hb, opened.embolden, opened.embolden, 1);
        if (opened.slanted) c.hb_font_set_synthetic_slant(hb, 13933.0 / 65536.0);
        const em: f32 = @floatFromInt(ft.*.units_per_EM);
        var cap: c.hb_position_t = 0;
        const has_cap = c.hb_ot_metrics_get_position(hb, c.HB_OT_METRICS_TAG_CAP_HEIGHT, &cap) != 0;
        return .{
            .key = key,
            .ft = ft,
            .hb = hb,
            .em = em,
            .baseline = @as(f32, @floatFromInt(ft.*.ascender)) / em,
            .height = @as(f32, @floatFromInt(ft.*.height)) / em,
            .embolden = opened.embolden,
            .slanted = opened.slanted,
            .real_bold = opened.real_bold,
            .real_italic = opened.real_italic,
            .cap_height = if (has_cap) @as(f32, @floatFromInt(cap)) / em else 0.7,
        };
    }

    pub fn first(fonts: *Fonts, spec: Style) api.Error!FaceId {
        for (spec.fonts) |file| {
            return fonts.open(file, spec, false) catch |err| switch (err) {
                error.FontLoad => continue,
                else => return err,
            };
        }
        return error.FontLoad;
    }

    pub fn select(fonts: *Fonts, style: api.StyleId, fallback: FaceId, cps: []const u32, language: c.hb_language_t) api.Error!FaceId {
        if (fonts.faces.items[fallback].missingCodepoint(cps) == null) return fallback;
        const key: CoverageKey = .{ .style = style, .language = language, .cps = cps };
        if (try fonts.findCoverage(key)) |id| return id;
        // Keep any supported base character with its marks if no face covers the cluster.
        if (cps.len > 1 and fonts.faces.items[fallback].missingCodepoint(cps[0..1]) != null) {
            return (try fonts.findCoverage(.{
                .style = style,
                .language = language,
                .cps = cps[0..1],
                .chain_only = for (cps) |cp| {
                    if (skipsSystemFallback(cp)) break true;
                } else false,
            })) orelse fallback;
        }
        return fallback;
    }

    fn findCoverage(fonts: *Fonts, key: CoverageKey) api.Error!?FaceId {
        const saved: ?SavedCoverageKey = if (key.cps.len <= max_cached_cluster) .init(key) else null;
        if (saved) |small| {
            if (fonts.coverage.get(small)) |cached| return cached;
        }
        const spec = fonts.styles.items[key.style].style;
        const face = if (key.emphasis != 0) try fonts.searchEmphasis(spec, key) else try fonts.searchCoverage(spec, key);
        if (saved) |small| {
            if (fonts.coverage.count() < max_coverage_entries) {
                try fonts.coverage.ensureUnusedCapacity(fonts.a, 1);
            } else {
                fonts.coverage.swapRemoveAt(fonts.coverage_victim);
                fonts.coverage_victim = (fonts.coverage_victim + 1) % max_coverage_entries;
            }
            fonts.coverage.putAssumeCapacityNoClobber(small, face);
        }
        return face;
    }

    fn searchCoverage(fonts: *Fonts, spec: Style, key: CoverageKey) api.Error!?FaceId {
        for (spec.fonts) |file| {
            if (try fonts.tryCoverage(file, spec, false, key.cps, false)) |id| return id;
        }
        if (key.chain_only) return null;
        var script: c.hb_script_t = c.HB_SCRIPT_COMMON;
        for (key.cps) |cp| {
            if (skipsSystemFallback(cp)) return null;
            if (script != c.HB_SCRIPT_COMMON) continue;
            const value = c.hb_unicode_script(c.hb_unicode_funcs_get_default(), cp);
            if (value != c.HB_SCRIPT_INHERITED and value != c.HB_SCRIPT_UNKNOWN) script = value;
        }
        const lang_ptr = c.hb_language_to_string(key.language);
        const lang = if (lang_ptr != null) std.mem.span(lang_ptr) else "";
        const Ranked = struct { file: provider.File, rank: u8 };
        var best: [max_fallback_attempts]Ranked = undefined;
        var count: usize = 0;
        var n: usize = 0;
        while (fonts.fallback.candidate(n)) |candidate| : (n += 1) {
            const script_matches = if (candidate.inspect_cmap) blk: {
                if (!try fonts.desktopCovers(n, candidate.file, key.cps)) continue;
                break :blk true;
            } else provider.matchesScript(script, candidate.languages);
            const style_matches = candidate.italic == spec.italic and @abs(@as(f32, @floatFromInt(candidate.weight)) - spec.weight) < 150;
            const rank = @as(u8, @intFromBool(!script_matches)) * 8 +
                @as(u8, provider.languageRank(lang, candidate.languages)) * 2 + @intFromBool(!style_matches);
            if (count == best.len and rank >= best[count - 1].rank) continue;
            const existing: ?usize = for (best[0..count], 0..) |entry, i| {
                if (entry.file.index == candidate.file.index and std.mem.eql(u8, entry.file.path, candidate.file.path)) break i;
            } else null;
            if (existing) |i| {
                if (rank >= best[i].rank) continue;
            }
            var pos = existing orelse @min(count, best.len - 1);
            while (pos > 0 and rank < best[pos - 1].rank) : (pos -= 1) best[pos] = best[pos - 1];
            best[pos] = .{ .file = candidate.file, .rank = rank };
            if (existing == null) count = @min(count + 1, best.len);
            if (count == best.len and best[count - 1].rank == 0) break;
        }
        for (best[0..count]) |candidate| {
            if (try fonts.tryCoverage(candidate.file, spec, true, key.cps, false)) |id| return id;
        }
        return null;
    }

    fn desktopCovers(fonts: *Fonts, index: usize, file: provider.File, cps: []const u32) api.Error!bool {
        const cmap = fonts.desktop_cmaps.get(index) orelse blk: {
            try fonts.desktop_cmaps.ensureUnusedCapacity(fonts.a, 1);
            const cmap = fonts.readCmap(file) catch |err| switch (err) {
                error.FontLoad => null,
                else => return err,
            };
            fonts.desktop_cmaps.putAssumeCapacityNoClobber(index, cmap);
            break :blk cmap;
        } orelse return false;
        for (cps) |cp| if (!coverageIgnorable(cp) and c.hb_set_has(cmap, cp) == 0) return false;
        return true;
    }

    fn readCmap(fonts: *Fonts, file: provider.File) api.Error!*c.hb_set_t {
        var memory = try fonts.loadMemory(file.path, null);
        defer memory.deinit(fonts.io);
        const bytes = try memory.bytes();
        const blob = c.hb_blob_create(bytes.ptr, @intCast(bytes.len), c.HB_MEMORY_MODE_READONLY, null, null) orelse return error.OutOfMemory;
        defer c.hb_blob_destroy(blob);
        const face = c.hb_face_create(blob, file.index) orelse return error.OutOfMemory;
        defer c.hb_face_destroy(face);
        const cmap = c.hb_set_create() orelse return error.OutOfMemory;
        errdefer c.hb_set_destroy(cmap);
        c.hb_face_collect_unicodes(face, cmap);
        if (c.hb_set_allocation_successful(cmap) == 0) return error.OutOfMemory;
        return cmap;
    }

    pub fn selectEmphasis(fonts: *Fonts, style: api.StyleId, plain: FaceId, cps: []const u32, language: c.hb_language_t, bold: bool, italic: bool, allow_paint_synthesis: bool) api.Error!FaceId {
        const emphasis = @as(u2, @intFromBool(bold)) | (@as(u2, @intFromBool(italic)) << 1);
        if (emphasis == 0 or emphasisScore(fonts.faces.items[plain], emphasis) == @popCount(emphasis)) return plain;
        const real = try fonts.findCoverage(.{ .style = style, .language = language, .cps = cps, .emphasis = emphasis });
        if (real) |id| {
            if (emphasisScore(fonts.faces.items[id], emphasis) > emphasisScore(fonts.faces.items[plain], emphasis))
                return id;
        }
        const key = fonts.faces.items[plain].key;
        const face = fonts.faces.items[plain];
        if (allow_paint_synthesis and (face.embolden != 0 or face.slanted)) {
            return fonts.openFace(key.data, key.index, fonts.styles.items[style].style, true);
        }
        return plain;
    }

    fn emphasisScore(face: Face, emphasis: u2) u2 {
        return @as(u2, @intFromBool(emphasis & 1 != 0 and face.real_bold)) +
            @as(u2, @intFromBool(emphasis & 2 != 0 and face.real_italic));
    }

    fn emphasisStyle(base: Style, emphasis: u2) Style {
        var spec = base;
        if (emphasis & 1 != 0) spec.weight = @max(700, spec.weight);
        if (emphasis & 2 != 0) spec.italic = true;
        return spec;
    }

    fn searchEmphasis(fonts: *Fonts, base: Style, key: CoverageKey) api.Error!?FaceId {
        const spec = emphasisStyle(base, key.emphasis);
        var best: ?FaceId = null;
        var best_score: u2 = 0;
        for (spec.fonts) |file| {
            const id = try fonts.tryCoverage(file, spec, false, key.cps, true) orelse continue;
            const score = emphasisScore(fonts.faces.items[id], key.emphasis);
            if (score == @popCount(key.emphasis)) return id;
            if (score > best_score) {
                best = id;
                best_score = score;
            }
        }
        return best;
    }

    fn tryCoverage(fonts: *Fonts, file: provider.File, spec: Style, system: bool, cps: []const u32, paint_synthesis: bool) api.Error!?FaceId {
        const path_hash = if (system) std.hash.Wyhash.hash(0, file.path) else 0;
        if (system and fonts.system_misses.len != 0) {
            for (cps) |cp| {
                const key: SystemMiss = .{ .path_hash = path_hash, .index = file.index, .cp = cp };
                if (fonts.system_misses[key.slot()]) |cached| {
                    if (std.meta.eql(key, cached)) return null;
                }
            }
        }
        const face_count = fonts.faces.items.len;
        const blob_count = fonts.blobs.items.len;
        const data = fonts.dataFor(file.path, system) catch |err| switch (err) {
            error.FontLoad => return null,
            else => return err,
        };
        if (!system and fonts.chain_misses.len != 0) {
            for (cps) |cp| {
                const key: MissingGlyph = .{ .data = data, .index = file.index, .cp = cp };
                if (fonts.chain_misses[key.slot()]) |cached| {
                    if (cached == key) return null;
                }
            }
        }
        const id = fonts.openFace(data, file.index, spec, paint_synthesis) catch |err| switch (err) {
            error.FontLoad => return null,
            else => return err,
        };
        const missing = fonts.faces.items[id].missingCodepoint(cps) orelse return id;
        if (fonts.faces.items.len != face_count) fonts.faces.pop().?.deinit();
        if (system and fonts.blobs.items.len != blob_count) {
            var blob = fonts.blobs.pop().?;
            blob.deinit(fonts.a, fonts.io);
        }
        if (system) {
            try fonts.reserveSystemMisses();
            const key: SystemMiss = .{ .path_hash = path_hash, .index = file.index, .cp = missing };
            fonts.system_misses[key.slot()] = key;
        } else {
            try fonts.reserveChainMisses();
            const key: MissingGlyph = .{ .data = data, .index = file.index, .cp = missing };
            fonts.chain_misses[key.slot()] = key;
        }
        return null;
    }

    fn reserveChainMisses(fonts: *Fonts) api.Error!void {
        if (fonts.chain_misses.len != 0) return;
        fonts.chain_misses = try fonts.a.alloc(?MissingGlyph, max_chain_misses);
        @memset(fonts.chain_misses, null);
    }

    fn reserveSystemMisses(fonts: *Fonts) api.Error!void {
        if (fonts.system_misses.len != 0) return;
        fonts.system_misses = try fonts.a.alloc(?SystemMiss, max_chain_misses);
        @memset(fonts.system_misses, null);
    }
};

pub const FtFace = struct {
    ft: c.FT_Face,
    embolden: f32,
    slanted: bool,
    real_bold: bool,
    real_italic: bool,
};

/// Open the FreeType face for `key` over `bytes` with its variation axes and synthetic slant set.
/// `hb`, when given, receives the same variation coordinates. The raster workers call this without one.
pub fn openFtFace(lib: c.FT_Library, a: Allocator, key: FaceKey, bytes: []const u8, hb: ?*c.hb_font_t) api.Error!FtFace {
    var ft: c.FT_Face = null;
    if (key.index > std.math.maxInt(i31)) return error.FontLoad;
    if (c.FT_New_Memory_Face(lib, bytes.ptr, @intCast(bytes.len), @intCast(key.index), &ft) != 0) return error.FontLoad;
    errdefer _ = c.FT_Done_Face(ft);
    if (ft.*.face_flags & c.FT_FACE_FLAG_SCALABLE == 0 or ft.*.face_flags & (c.FT_FACE_FLAG_COLOR | c.FT_FACE_FLAG_SBIX) != 0 or
        ft.*.units_per_EM == 0 or c.FT_Select_Charmap(ft, c.FT_ENCODING_UNICODE) != 0) return error.FontLoad;

    if (ft.*.family_name != null and std.ascii.findIgnoreCase(std.mem.span(ft.*.family_name), "emoji") != null)
        return error.FontLoad;

    var has_weight = false;
    var has_italic = false;
    var mm: [*c]c.FT_MM_Var = null;
    if (c.FT_Get_MM_Var(ft, &mm) == 0) {
        if (mm == null) return error.FontLoad;
        defer _ = c.FT_Done_MM_Var(lib, mm);
        const n = mm.*.num_axis;
        if (n == 0 or mm.*.axis == null) return error.FontLoad;
        const coords = try a.alloc(c.FT_Fixed, n);
        defer a.free(coords);
        const design = try a.alloc(f32, n);
        defer a.free(design);
        for (mm.*.axis[0..n], coords, design) |axis, *coord, *value| {
            var requested = @as(f32, @floatFromInt(axis.def)) / 65536;
            switch (axis.tag) {
                tag("wght") => {
                    requested = key.weight;
                    has_weight = axis.maximum >= 600 * 65536;
                },
                tag("wdth") => requested = key.width,
                tag("ital") => if (key.italic) {
                    requested = 1;
                    has_italic = axis.maximum >= 32768;
                },
                tag("slnt") => if (key.italic) {
                    requested = -12;
                    has_italic = axis.minimum < 0;
                },
                else => {},
            }
            coord.* = @intFromFloat(@round(std.math.clamp(requested, @as(f32, @floatFromInt(axis.minimum)) / 65536, @as(f32, @floatFromInt(axis.maximum)) / 65536) * 65536));
            value.* = @as(f32, @floatFromInt(coord.*)) / 65536;
        }
        if (c.FT_Set_Var_Design_Coordinates(ft, n, coords.ptr) != 0) return error.FontLoad;
        if (hb) |font_handle| c.hb_font_set_var_coords_design(font_handle, design.ptr, n);
    }
    const real_bold = (key.weight >= 600 and has_weight) or ft.*.style_flags & c.FT_STYLE_FLAG_BOLD != 0;
    const real_italic = has_italic or ft.*.style_flags & c.FT_STYLE_FLAG_ITALIC != 0;
    const embolden: f32 = if (!key.paint_synthesis and key.weight >= 600 and !real_bold) synthetic_bold else 0;
    const slanted = !key.paint_synthesis and key.italic and !real_italic;
    if (slanted) {
        var matrix: c.FT_Matrix = .{ .xx = 65536, .xy = slant_xy, .yx = 0, .yy = 65536 };
        c.FT_Set_Transform(ft, &matrix, null);
    }
    return .{ .ft = ft, .embolden = embolden, .slanted = slanted, .real_bold = real_bold, .real_italic = real_italic };
}

pub fn positive(x: f32) bool {
    return std.math.isFinite(x) and x > 0;
}

fn tag(field: *const [4]u8) u32 {
    return std.mem.readInt(u32, field, .big);
}

fn isCompressed(bytes: []const u8) bool {
    return std.mem.startsWith(u8, bytes, "\x28\xb5\x2f\xfd");
}

fn decompress(bytes: []const u8) api.Error![]u8 {
    const size = c.ZSTD_getFrameContentSize(bytes.ptr, bytes.len);
    if (size == 0 or size > max_font_bytes) return error.FontLoad;
    const region = try std.heap.page_allocator.alloc(u8, @intCast(size));
    errdefer std.heap.page_allocator.free(region);
    const actual = c.ZSTD_decompress(region.ptr, region.len, bytes.ptr, bytes.len);
    if (actual != region.len) return error.FontLoad;
    return region;
}
