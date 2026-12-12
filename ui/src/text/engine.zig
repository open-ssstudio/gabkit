const std = @import("std");
const c = @import("text_native");
const font = @import("fonts.zig");
const shape = @import("shape.zig");
const glyph_atlas = @import("atlas.zig");
const providers = @import("provider.zig");
const raster_pool = @import("raster_pool.zig");
const Allocator = std.mem.Allocator;
const log = std.log.scoped(.gk_text);

pub const native_alloc = @import("native_alloc.zig");

pub const api = @import("gk_ui_text_api");
pub const rich = api.rich;
pub const rich_wire = api.rich_wire;
pub const rich_validate = @import("rich_validate.zig");
pub const AtlasConfig = glyph_atlas.Config;
pub const Direction = shape.Direction;
pub const Style = font.Style;
pub const FontAsset = font.Asset;
/// A named set of font changes that `useFontSet` makes current (docs/text.md "Font sets").
pub const FontSet = font.FontSet;
/// One style's fonts and settings inside a `FontSet`.
pub const FontVariant = font.FontVariant;
/// Errors of `useFontSet`.
pub const FontSetError = font.SetError;
pub const Effects = font.Effects;
pub const FontFile = providers.File;
pub const FallbackProvider = providers.Provider;
pub const SystemFonts = providers.SystemFonts;
pub const sdf_px = font.sdf_px;
pub const sdf_spread = font.sdf_spread;

pub const bundled_fonts: []const FontFile = &.{
    .{ .path = "NotoSans.ttf.zst" },
    .{ .path = "NotoSansJP.ttf.zst" },
};
pub const bundled_assets: []const FontAsset = &.{
    .{ .path = "NotoSans.ttf.zst", .bytes = @embedFile("bundled/NotoSans.ttf.zst") },
    .{ .path = "NotoSansJP.ttf.zst", .bytes = @embedFile("bundled/NotoSansJP.ttf.zst") },
};
/// See `fonts.raster_version`: baked glyph atlases carry this and go stale when it changes.
pub const raster_hash = font.raster_hash;
/// The most glyph atlases (`Engine.loadGlyphAtlas`) live or still retiring at once.
pub const max_glyph_atlas_sets = glyph_atlas.max_baked_sets;
pub const glyph_file = @import("glyph_file.zig");
pub const glyph_bake = @import("glyph_bake.zig");
pub const raster_version = font.raster_version;
pub const FaceId = font.FaceId;

pub const bundled_catalog = @embedFile("bundled/styles.ui.zon");

pub const Options = struct {
    atlas: AtlasConfig = .{},
    word_cache_sets: usize = 1024,
    font_root: []const u8 = "",
    assets: []const FontAsset = bundled_assets,
    fallback: FallbackProvider = .none,
    default_fonts: []const FontFile = bundled_fonts,
    interface_language: []const u8 = "en",
    interface_direction: Direction = .ltr,
    text_scale: f32 = 1,
    /// Worker threads that rasterize a layout's missing glyphs beside the engine thread. Null picks up to three,
    /// fewer on a machine with fewer cores; 0 rasterizes every glyph on the engine thread. Values above 7 are
    /// clamped to 7.
    raster_threads: ?u8 = null,
};

/// What `Engine.loadGlyphAtlas` did with a blob. Anything but `loaded` leaves every glyph to the runtime rasterizer.
pub const GlyphAtlasLoad = struct {
    /// `too_many_sets`: every set slot (`max_glyph_atlas_sets`) is live or still retiring; nothing changed.
    pub const Status = enum { loaded, stale_raster, page_size_mismatch, corrupt, unsupported_version, too_many_sets };
    status: Status,
    /// Glyph records served from the blob (records of unresolved faces excluded).
    glyphs: u32 = 0,
    /// Faces whose font content matches no font the engine's styles name; their glyphs rasterize at runtime.
    faces_unresolved: u32 = 0,
    pages: u16 = 0,
};

pub const Stats = struct {
    shaped_hits: usize,
    shaped_misses: usize,
    atlas_bytes: usize,
    evictions: usize,
    /// Successful glyph insertions past the entry budget while all resident entries were pinned.
    atlas_over_budget: usize,
    /// Successful reserved requests that used ordinary layout storage or grew layout scratch.
    reserve_misses: usize,
    /// Glyphs rasterized into the dynamic atlas (engine thread or workers), including empty results.
    rasterized: usize,
    /// Glyph pins served by a loaded baked glyph atlas (`loadGlyphAtlas`).
    baked_hits: usize,
};

const OwnedLayout = struct {
    quads: std.ArrayList(api.Glyph) = .empty,
    rich_quads: std.ArrayList(api.RichGlyph) = .empty,
    lines: std.ArrayList(api.Line) = .empty,
    links: std.ArrayList(api.LinkCell) = .empty,
    pins: std.ArrayList(glyph_atlas.Id) = .empty,
    free_next: ?u16 = null,
    generation: u16 = 1,
    in_use: bool = true,
    reserve_class: ?u16 = null,

    fn capacityBytes(owned: *const OwnedLayout) usize {
        return owned.quads.capacity * @sizeOf(api.Glyph) + owned.rich_quads.capacity * @sizeOf(api.RichGlyph) +
            owned.lines.capacity * @sizeOf(api.Line) + owned.links.capacity * @sizeOf(api.LinkCell) +
            owned.pins.capacity * @sizeOf(glyph_atlas.Id);
    }

    fn deinit(owned: *OwnedLayout, a: Allocator) void {
        owned.quads.deinit(a);
        owned.rich_quads.deinit(a);
        owned.lines.deinit(a);
        owned.links.deinit(a);
        owned.pins.deinit(a);
    }

    fn appendRich(owned: *OwnedLayout, a: Allocator, quad: api.Glyph, rich_quad: api.RichGlyph) Allocator.Error!void {
        try owned.quads.ensureUnusedCapacity(a, 1);
        try owned.rich_quads.ensureUnusedCapacity(a, 1);
        owned.quads.appendAssumeCapacity(quad);
        owned.rich_quads.appendAssumeCapacity(rich_quad);
    }
};

const LayoutHandle = packed struct(u32) {
    index: u16,
    generation: u16,
};

const Part = struct {
    start: usize,
    end: usize,
    glyph_begin: usize,
    glyph_end: usize,
    props: shape.Properties,
    mode: api.GlyphMode,
    item: ?shape.Item = null,
    icon: ?api.Icon = null,
    above: f32 = -std.math.inf(f32),
    below: f32 = -std.math.inf(f32),
    width: f32,
    space: bool,
};

const Line = struct {
    start: usize,
    end: usize,
    w: f32,
    dir: Direction,
    content_dir: Direction,
    shortened: ?Part = null,
    ellipsis: ?Part = null,
};

const Context = struct {
    style: api.StyleId,
    size: f32,
    size_factor: f32,
    line_height: f32,
    raster_size: u22,
    primary: font.FaceId,
    hb_language: c.hb_language_t,
    mode: api.GlyphMode,
    size_class: u32,
    features: []const c.hb_feature_t,
    max_width: f32,
    wrap: bool,
    direction: Direction,
};

const Paint = struct {
    attrs: api.RichStyle = .{},
    style: u32 = 0,
    size: f32,
    raster_size: u22 = 0,
    bold: bool = false,
    italic: bool = false,

    fn quad(p: Paint, cp: usize, baseline: f32) api.RichGlyph {
        return .{
            .style = p.style,
            .link = p.attrs.link,
            .fx = p.attrs.fx,
            .cluster = @intCast(cp),
            .order = @intCast(cp),
            .tint = p.attrs.tint,
            .em = p.size,
            .baseline = baseline,
        };
    }
};

const RichSpan = struct {
    paint: Paint,
    font_style: api.StyleId,
    primary: font.FaceId,
    language: c.hb_language_t,
    mode: api.GlyphMode,
    size_class: u32,
    features: []const c.hb_feature_t,
};

const Selection = struct {
    props: shape.Properties,
    mode: api.GlyphMode,
    font_style: api.StyleId,
    emphasis: u2 = 0,

    fn matches(a: Selection, b: Selection) bool {
        return a.mode == b.mode and a.props.face == b.props.face and a.props.script == b.props.script and
            a.props.language == b.props.language and a.props.size_class == b.props.size_class and
            (a.props.features.ptr == b.props.features.ptr or
                std.mem.eql(u8, std.mem.sliceAsBytes(a.props.features), std.mem.sliceAsBytes(b.props.features)));
    }

    fn styleChanged(a: Selection, b: Selection) bool {
        return a.font_style != b.font_style or a.emphasis != b.emphasis or a.mode != b.mode or
            a.props.size_class != b.props.size_class or a.props.language != b.props.language;
    }
};

pub const Engine = struct {
    a: Allocator,
    fonts: font.Fonts,
    words: shape.Cache,
    atlas: glyph_atlas.Atlas,
    language: []u8,
    direction: Direction,
    text_scale: f32,
    cps: std.ArrayList(u32) = .empty,
    cp_bytes: std.ArrayList(u32) = .empty,
    breaks: std.ArrayList(u8) = .empty,
    wrap_breaks: std.ArrayList(u8) = .empty,
    graphemes: std.ArrayList(u8) = .empty,
    rich_spans: std.ArrayList(RichSpan) = .empty,
    rich_indices: std.ArrayList(u32) = .empty,
    rich_scaled: bool = false,
    rich_nobr: bool = false,
    shaped: std.ArrayList(shape.Glyph) = .empty,
    parts: std.ArrayList(Part) = .empty,
    lines: std.ArrayList(Line) = .empty,
    layouts: std.ArrayList(OwnedLayout) = .empty,
    free_layout: ?u16 = null,
    reserve_classes: std.ArrayList(ReservedClass) = .empty,
    reserve_misses: usize = 0,
    /// The layout scratch capacities `reserveText` left (`scratchCapacities` order): what `trim` keeps.
    scratch_floor: [10]usize = @splat(0),
    raster: raster_pool.Pool,
    /// Set once a layout's first miss has had its chance to batch the layout's missing glyphs.
    ahead_tried: bool = false,
    /// Layout batches run since init (a counter for tests and tools).
    ahead_batches: usize = 0,
    /// True inside `prewarmAt`: its reserved-layout requests may still batch, because prewarm is not a frame path.
    prewarming: bool = false,
    /// Glyphs the atlas had no room for in the latest prewarm set.
    warm_skipped: usize = 0,
    ahead_active: bool = false,
    ahead: KeySink = .{},
    ahead_results: std.ArrayList(raster_pool.Ready) = .empty,
    warm: ?*Warm = null,

    const ReservedClass = struct {
        limits: LayoutClass = .{},
        head: ?u16 = null,
        first_slot: ?u16 = null,
    };

    /// The options' font paths, asset bytes and fallback provider must outlive the engine.
    pub fn init(a: Allocator, io: std.Io, options: Options) api.Error!Engine {
        if (!font.positive(options.text_scale)) return error.FontLoad;
        var faces = try font.Fonts.init(a, io, options.font_root, options.assets, options.fallback, options.default_fonts);
        errdefer faces.deinit();
        var words = try shape.Cache.init(a, options.word_cache_sets);
        errdefer words.deinit();
        var atlas = try glyph_atlas.Atlas.init(a, options.atlas);
        errdefer atlas.deinit();
        return .{
            .a = a,
            .fonts = faces,
            .words = words,
            .atlas = atlas,
            .language = try a.dupe(u8, options.interface_language),
            .direction = options.interface_direction,
            .text_scale = options.text_scale,
            .raster = .init(options.raster_threads),
        };
    }

    pub fn deinit(engine: *Engine) void {
        if (engine.warm) |job| engine.destroyWarm(job);
        engine.raster.deinit();
        engine.ahead.deinit(engine.a);
        engine.ahead_results.deinit(engine.a);
        for (engine.layouts.items) |*owned| owned.deinit(engine.a);
        engine.layouts.deinit(engine.a);
        engine.reserve_classes.deinit(engine.a);
        engine.cps.deinit(engine.a);
        engine.cp_bytes.deinit(engine.a);
        engine.breaks.deinit(engine.a);
        engine.wrap_breaks.deinit(engine.a);
        engine.graphemes.deinit(engine.a);
        engine.shaped.deinit(engine.a);
        engine.rich_spans.deinit(engine.a);
        engine.rich_indices.deinit(engine.a);
        engine.parts.deinit(engine.a);
        engine.lines.deinit(engine.a);
        engine.a.free(engine.language);
        engine.atlas.deinit();
        engine.words.deinit();
        engine.fonts.deinit();
        engine.* = undefined;
    }

    /// Set this from the host's OS content-size setting, then rebuild active layouts.
    pub fn setTextScale(engine: *Engine, scale: f32) api.Error!void {
        if (!font.positive(scale)) return error.FontLoad;
        engine.text_scale = scale;
    }

    pub fn loadCatalog(engine: *Engine, zon: [:0]const u8) !void {
        return engine.fonts.loadCatalog(zon);
    }

    pub fn addStyle(engine: *Engine, style: Style) api.Error!api.StyleId {
        return engine.fonts.add(style);
    }

    /// Register a font set for `useFontSet` (see docs/text.md "Font sets"). Its variants name styles that exist now.
    /// A catalog's `font_sets` are registered by `loadCatalog`.
    pub fn addFontSet(engine: *Engine, set: FontSet) api.Error!void {
        return engine.fonts.addSet(set);
    }

    /// Make the fonts of set `name` current for every style, or the registered fonts for null, and return whether
    /// the current set changed (false when `name` was already current, and nothing is done). Rebuild every live layout
    /// afterwards, as after
    /// `setTextScale`; the style ids a layout names stay valid. The switch opens the new fonts, ends a running async
    /// prewarm, and evicts the glyphs and shaped words of fonts no style uses any more (glyphs a layout still pins
    /// age out once it is released). It allocates; nothing allocates after it once the new text is warm. On
    /// failure the old fonts stay in effect: `error.UnknownFontSet` for a name no set has, `error.FontLoad` when none
    /// of the fonts of a style the switch changes can be opened (a misspelled path), `error.OutOfMemory`.
    pub fn useFontSet(engine: *Engine, name: ?[]const u8) FontSetError!bool {
        const index = if (name) |n| engine.fonts.findSet(n) orelse return error.UnknownFontSet else null;
        if (index == engine.fonts.active) return false;
        if (engine.warm) |job| engine.destroyWarm(job);
        const dead = (try engine.fonts.useSet(name)) orelse return false;
        defer engine.a.free(dead);
        engine.words.dropFaces(dead);
        _ = engine.atlas.dropFaces(dead);
        return true;
    }

    /// The name of the font set in effect, null for the registered fonts.
    pub fn fontSet(engine: *const Engine) ?[]const u8 {
        const active = engine.fonts.active orelse return null;
        return engine.fonts.sets.items[active].name;
    }

    pub fn styleSpec(engine: *const Engine, style: api.StyleId) ?Style {
        if (style >= engine.fonts.styles.items.len) return null;
        return engine.fonts.styles.items[style].style;
    }

    /// Serve the glyphs of a baked glyph atlas (`GKGA`, docs/formats/glyph-atlas.md) from reserved atlas pages: they
    /// are uploaded whole at the next `takeUploads`, never evicted and outside the dynamic budget. Several blobs can be
    /// live at once (one per UI bundle); a glyph two of them hold is served from the lowest set slot (which one is
    /// unspecified; the pixels are the same). To switch a
    /// bundle's locale, load the new blob, then `unloadGlyphAtlas` the old one. `bytes` is borrowed zero-copy: keep
    /// it alive and unchanged until `glyphAtlasBorrows` returns false for it (after `unloadGlyphAtlas`, once every
    /// layout that drew from it is released and two `takeUploads` ran). A layout that is never released keeps its
    /// set's slot taken; at most `max_glyph_atlas_sets` sets are live or retiring. Call after the styles are
    /// registered, so their fonts resolve the blob's faces. A stale, mismatched or corrupt blob, or one past the set
    /// limit, is not an error: it reports a status, logs one warning, changes nothing, and its glyphs rasterize at
    /// runtime exactly as without it. Only `OutOfMemory` fails, also changing nothing.
    pub fn loadGlyphAtlas(engine: *Engine, bytes: []const u8) api.Error!GlyphAtlasLoad {
        const view = glyph_file.parse(bytes) catch |err| {
            const status: GlyphAtlasLoad.Status = switch (err) {
                error.Corrupt => .corrupt,
                error.UnsupportedVersion => .unsupported_version,
            };
            log.warn("glyph atlas not loaded ({s}): glyphs rasterize at runtime", .{@tagName(status)});
            return .{ .status = status };
        };
        if (view.raster_hash != font.raster_hash) {
            log.warn("glyph atlas '{s}' not loaded: baked by another rasterizer (raster hash {x:0>16}, engine {x:0>16}); rebake it", .{ view.locale, view.raster_hash, font.raster_hash });
            return .{ .status = .stale_raster };
        }
        if (view.page_size != engine.atlas.size) {
            log.warn("glyph atlas '{s}' not loaded: page size {d}, engine atlas pages are {d}", .{ view.locale, view.page_size, engine.atlas.size });
            return .{ .status = .page_size_mismatch };
        }
        if (view.glyph_count >= glyph_atlas.max_baked_glyphs) {
            log.warn("glyph atlas '{s}' not loaded: {d} glyphs is more than an atlas set holds", .{ view.locale, view.glyph_count });
            return .{ .status = .corrupt };
        }
        if (!engine.atlas.canLoadBaked()) {
            log.warn("glyph atlas '{s}' not loaded: {d} glyph atlases are live or still pinned by layouts; unload one and release its layouts", .{ view.locale, max_glyph_atlas_sets });
            return .{ .status = .too_many_sets };
        }

        const faces = try engine.a.alloc(?font.FaceId, view.face_count);
        defer engine.a.free(faces);
        var unresolved: u32 = 0;
        for (faces, 0..) |*slot, i| {
            slot.* = try engine.resolveBakedFace(view.face(@intCast(i)));
            unresolved += @intFromBool(slot.* == null);
        }
        const served = (try engine.atlas.loadBaked(view, faces)).?;
        if (unresolved != 0) {
            log.warn("glyph atlas '{s}': {d} of {d} faces match no font of the engine (first: '{s}'); their glyphs rasterize at runtime", .{ view.locale, unresolved, view.face_count, view.face(@intCast(std.mem.indexOfScalar(?font.FaceId, faces, null).?)).path });
        }
        return .{ .status = .loaded, .glyphs = served, .faces_unresolved = unresolved, .pages = view.page_count };
    }

    /// The live face for a baked face: a font file the styles or defaults name with identical bytes. The file at the
    /// face's own path is tried first, so a blob whose fonts are where it says loads no other font; the rest are
    /// loaded and hashed in style order only while the face is still unresolved (a renamed file).
    fn resolveBakedFace(engine: *Engine, face: glyph_file.Face) api.Error!?font.FaceId {
        inline for (.{ true, false }) |same_path| {
            for (engine.fonts.styles.items) |resolved| {
                if (try engine.matchBakedFace(resolved.style.fonts, face, same_path)) |id| return id;
            }
            if (try engine.matchBakedFace(engine.fonts.defaults, face, same_path)) |id| return id;
        }
        return null;
    }

    fn matchBakedFace(engine: *Engine, files: []const FontFile, face: glyph_file.Face, same_path: bool) api.Error!?font.FaceId {
        for (files) |file| {
            if (std.mem.eql(u8, file.path, face.path) != same_path) continue;
            const data = engine.fonts.fileData(file.path) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            if (engine.fonts.contentHash(data) != face.content_hash) continue;
            return engine.fonts.openKey(.{ .data = data, .index = face.index, .weight = face.weight, .width = face.width, .italic = face.italic, .paint_synthesis = face.paint_synthesis }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => null,
            };
        }
        return null;
    }

    /// Stop serving the glyph atlas loaded from `bytes`; its glyphs rasterize at runtime again unless another live
    /// atlas holds them. Its pages stay until no layout pins them. Returns false when no live atlas came from `bytes`.
    /// Allocates nothing.
    pub fn unloadGlyphAtlas(engine: *Engine, bytes: []const u8) bool {
        return engine.atlas.unloadBaked(bytes);
    }

    /// Stop serving every loaded glyph atlas (`unloadGlyphAtlas`).
    pub fn unloadGlyphAtlases(engine: *Engine) void {
        engine.atlas.unloadAllBaked();
    }

    /// True while a glyph atlas loaded from `bytes` (live or retiring) still borrows them.
    pub fn glyphAtlasBorrows(engine: *const Engine, bytes: []const u8) bool {
        return engine.atlas.borrows(bytes);
    }

    /// True while a glyph atlas loaded from `bytes` is live (loaded and not unloaded).
    pub fn glyphAtlasLoaded(engine: *const Engine, bytes: []const u8) bool {
        return engine.atlas.serves(bytes);
    }

    pub fn apiEngine(engine: *Engine) api.Engine {
        return .{ .ptr = engine, .vtable = &vtable };
    }

    pub fn stats(engine: *const Engine) Stats {
        return .{
            .shaped_hits = engine.words.hits,
            .shaped_misses = engine.words.misses,
            .atlas_bytes = engine.atlas.bytesUsed(),
            .evictions = engine.atlas.evictions,
            .atlas_over_budget = engine.atlas.over_budget,
            .reserve_misses = engine.reserve_misses,
            .rasterized = engine.atlas.rasterized,
            .baked_hits = engine.atlas.baked_hits,
        };
    }

    pub const LayoutClass = struct {
        max_text_bytes: usize = 0,
        /// Total shaped glyphs in the input, including whitespace.
        max_glyphs: usize = 0,
        /// Maximum retained lines. Null budgets every input byte plus one line.
        max_lines: ?usize = null,
        /// Inline objects in one rich layout. Null budgets one per input byte.
        max_objects: ?usize = null,
        /// Budget two per changing node, plus a temporary slot.
        layouts: usize = 0,
        /// Set for rich requests, including requests with zero explicit styles.
        max_rich_styles: ?usize = null,
    };

    pub const TextCapacity = struct {
        /// Classes are indexed by their position in this slice. An empty slice uses the legacy fields.
        classes: []const LayoutClass = &.{},
        max_text_bytes: usize = 0,
        max_glyphs: usize = 0,
        max_lines: ?usize = null,
        max_objects: ?usize = null,
        layouts: usize = 0,
        max_rich_styles: ?usize = null,
        /// CPU atlas pages to reserve per registered raster mode.
        sdf_pages: u16 = 1,
        bitmap_pages: u16 = 1,
        /// Soft cap on resident rasterized glyph variants. Pinned entries can force growth.
        atlas_entries: u32,
    };

    /// Call after registering the styles used by the reserved layouts.
    /// Later calls can grow existing classes in place or append more classes.
    pub fn reserveText(engine: *Engine, cap: TextCapacity) (api.Error || error{InvalidReserve})!void {
        const legacy: LayoutClass = .{
            .max_text_bytes = cap.max_text_bytes,
            .max_glyphs = cap.max_glyphs,
            .max_lines = cap.max_lines,
            .max_objects = cap.max_objects,
            .layouts = cap.layouts,
            .max_rich_styles = cap.max_rich_styles,
        };
        const has_legacy = !std.meta.eql(legacy, LayoutClass{});
        if (has_legacy and cap.classes.len != 0) return error.InvalidReserve;
        const classes = if (has_legacy) (&legacy)[0..1] else cap.classes;
        const slot_limit = std.math.maxInt(u16) + 1;
        if (classes.len > slot_limit) return error.OutOfMemory;
        var new_slots: usize = 0;
        var max_bytes: usize = 0;
        var max_glyphs: usize = 0;
        var max_styles: ?usize = null;
        for (classes, 0..) |class, i| {
            if (class.max_text_bytes > std.math.maxInt(c_int) or class.layouts > slot_limit)
                return error.OutOfMemory;
            const slots = if (i < engine.reserve_classes.items.len) engine.reserve_classes.items[i].limits.layouts else 0;
            new_slots += class.layouts -| slots;
            if (new_slots > slot_limit - engine.layouts.items.len) return error.OutOfMemory;
            max_bytes = @max(max_bytes, class.max_text_bytes);
            max_glyphs = @max(max_glyphs, class.max_glyphs);
            if (class.max_rich_styles) |styles| max_styles = @max(max_styles orelse 0, styles);
        }

        const glyphs_with_ellipsis = std.math.add(usize, max_glyphs, 8) catch return error.OutOfMemory;
        const scratch_glyphs = std.math.add(usize, glyphs_with_ellipsis, max_glyphs) catch return error.OutOfMemory;
        if (max_styles) |styles| {
            const spans = std.math.add(usize, styles, 1) catch return error.OutOfMemory;
            try engine.rich_spans.ensureTotalCapacityPrecise(engine.a, spans);
        }
        if (max_styles != null or engine.rich_spans.capacity != 0) {
            const rich_bytes = @max(max_bytes, engine.cps.capacity);
            try engine.rich_indices.ensureTotalCapacityPrecise(engine.a, rich_bytes);
            try engine.wrap_breaks.ensureTotalCapacityPrecise(engine.a, rich_bytes);
        }
        inline for (.{ "cps", "breaks", "graphemes", "parts" }) |field| {
            try @field(engine, field).ensureTotalCapacityPrecise(engine.a, max_bytes);
        }
        try engine.lines.ensureTotalCapacityPrecise(engine.a, max_bytes + 1);
        try engine.cp_bytes.ensureTotalCapacityPrecise(engine.a, max_bytes + 1);
        try engine.shaped.ensureTotalCapacityPrecise(engine.a, scratch_glyphs);
        try engine.fonts.reserve(max_styles != null);
        try engine.words.reserve(max_bytes, glyphs_with_ellipsis);
        try engine.layouts.ensureUnusedCapacity(engine.a, new_slots);
        try engine.reserve_classes.ensureTotalCapacity(engine.a, classes.len);
        while (engine.reserve_classes.items.len < classes.len) engine.reserve_classes.appendAssumeCapacity(.{});
        for (classes, 0..) |class, i| try engine.reserveClass(@intCast(i), class);

        var sdf = false;
        var bitmap = false;
        for (engine.fonts.styles.items) |resolved| {
            sdf = sdf or resolved.style.mode == .sdf;
            bitmap = bitmap or resolved.style.mode == .bitmap;
        }
        try engine.atlas.reserve(cap.atlas_entries, if (sdf) cap.sdf_pages else 0, if (bitmap) cap.bitmap_pages else 0);
        engine.scratch_floor = engine.scratchCapacities();
    }

    /// Gives memory back under pressure and returns the bytes released: dynamic atlas pages with no pinned glyph
    /// (`Atlas.trim`), layout scratch grown past what `reserveText` sized, and the storage of released layouts outside
    /// the reserved classes. Reserved layouts, pinned glyphs, baked glyph atlases and the word cache stay. Call it
    /// between frames; it does nothing while a prewarm runs. The first glyph that needs an evicted page opens it again.
    pub fn trim(engine: *Engine) usize {
        if (engine.warm != null or engine.ahead_active) return 0;
        var freed = engine.atlas.trim();
        const floor = engine.scratch_floor;
        freed += trimList(engine.a, &engine.cps, floor[0]);
        freed += trimList(engine.a, &engine.breaks, floor[1]);
        freed += trimList(engine.a, &engine.wrap_breaks, floor[2]);
        freed += trimList(engine.a, &engine.graphemes, floor[3]);
        freed += trimList(engine.a, &engine.rich_spans, floor[4]);
        freed += trimList(engine.a, &engine.rich_indices, floor[5]);
        freed += trimList(engine.a, &engine.shaped, floor[6]);
        freed += trimList(engine.a, &engine.parts, floor[7]);
        freed += trimList(engine.a, &engine.lines, floor[8]);
        // `reserveText` sizes `cp_bytes` like `lines`.
        freed += trimList(engine.a, &engine.cp_bytes, floor[8]);
        freed += trimList(engine.words.a, &engine.words.scratch, floor[9]);
        for (engine.layouts.items) |*owned| {
            if (owned.in_use or owned.reserve_class != null) continue;
            freed += owned.capacityBytes();
            const keep = .{ owned.free_next, owned.generation };
            owned.deinit(engine.a);
            owned.* = .{ .free_next = keep[0], .generation = keep[1], .in_use = false };
        }
        return freed;
    }

    /// Scratch holds nothing between layouts, so it can be cut to `floor` whatever it holds now.
    fn trimList(a: Allocator, list: anytype, floor: usize) usize {
        if (list.capacity <= floor) return 0;
        const before = list.capacity;
        list.items.len = floor;
        list.shrinkAndFree(a, floor);
        list.items.len = 0;
        return (before - list.capacity) * @sizeOf(std.meta.Child(@TypeOf(list.items)));
    }

    fn reserveClass(engine: *Engine, index: u16, cap: LayoutClass) api.Error!void {
        const class = &engine.reserve_classes.items[index];
        const old = class.limits;
        const limits: LayoutClass = .{
            .max_text_bytes = @max(old.max_text_bytes, cap.max_text_bytes),
            .max_glyphs = @max(old.max_glyphs, cap.max_glyphs),
            .max_lines = @max(old.max_lines orelse 0, cap.max_lines orelse cap.max_text_bytes + 1),
            .max_objects = @max(old.max_objects orelse 0, if (cap.max_rich_styles != null) cap.max_objects orelse cap.max_text_bytes else 0),
            .max_rich_styles = if (cap.max_rich_styles) |styles| @max(old.max_rich_styles orelse 0, styles) else old.max_rich_styles,
            .layouts = @max(old.layouts, cap.layouts),
        };
        const pins = limits.max_glyphs + 8;
        const objects = limits.max_objects.?;
        const needs: LayoutNeeds = if (limits.max_rich_styles != null) blk: {
            // One quad per glyph and two decorations, plus inline objects.
            const decorated = std.math.mul(usize, pins, 3) catch return error.OutOfMemory;
            const quads = std.math.add(usize, decorated, objects) catch return error.OutOfMemory;
            const links = std.math.add(usize, limits.max_glyphs, objects) catch return error.OutOfMemory;
            break :blk .{ .lines = limits.max_lines.?, .quads = quads, .pins = pins, .rich_quads = quads, .links = links };
        } else .{ .lines = limits.max_lines.?, .quads = pins, .pins = pins };
        for (engine.layouts.items) |*owned| {
            if (owned.reserve_class == index) try needs.ensureCapacity(owned, engine.a);
        }
        class.limits = limits;
        class.limits.layouts = old.layouts;
        while (class.limits.layouts < limits.layouts) {
            var owned: OwnedLayout = .{ .in_use = false, .reserve_class = index, .free_next = class.head };
            errdefer owned.deinit(engine.a);
            try needs.ensureCapacity(&owned, engine.a);
            class.head = @intCast(engine.layouts.items.len);
            if (class.first_slot == null) class.first_slot = class.head;
            engine.layouts.appendAssumeCapacity(owned);
            class.limits.layouts += 1;
        }
    }

    pub const PrewarmOptions = struct {
        scale: f32 = 1,
        lang: []const u8 = "",
        max_width: ?f32 = null,
        max_lines: u32 = 0,
        wrap: api.Wrap = .word,
    };

    pub fn prewarm(engine: *Engine, style: api.StyleId, strings: []const []const u8) api.Error!void {
        if (try engine.prewarmAt(style, strings, .{}) != 0) return error.OutOfMemory;
    }

    /// Returns the number of strings that ran out of memory. Prewarm's own quads are never submitted for drawing.
    pub fn prewarmAt(engine: *Engine, style: api.StyleId, strings: []const []const u8, opts: PrewarmOptions) api.Error!usize {
        var failed: usize = 0;
        engine.prewarming = true;
        defer engine.prewarming = false;
        for (strings) |value| {
            const result = engine.layoutImpl(&.{
                .style = style,
                .text = value,
                .max_width = opts.max_width,
                .max_lines = opts.max_lines,
                .wrap = opts.wrap,
                .scale = opts.scale,
                .lang = opts.lang,
                .use_reserved_layout = true,
            }, false) catch |err| switch (err) {
                error.OutOfMemory => {
                    failed += 1;
                    continue;
                },
                else => return err,
            };
            engine.recycleLayout(result.id, engine.ownedLayout(result.id).?, false);
        }
        return failed;
    }

    // Glyph rasterization ahead of emission -------------------------------------------------------------------

    /// The first miss of a layout: rasterize every glyph the layout lacks on the worker threads, so emission
    /// finds them in `atlas.ready` instead of paying about 0.7 ms each in turn. Best effort: any failure, a
    /// small batch or an active prewarm leaves emission to rasterize inline.
    fn rasterAhead(engine: *Engine, comptime attributed: bool, draw: Draw) void {
        if (engine.raster.workers == 0 or engine.warm != null) return;
        engine.ahead.clear();
        engine.collectKeys(attributed, &engine.ahead, draw.size, draw.raster_size) catch return;
        const tasks = engine.ahead.tasks.items;
        if (tasks.len < raster_pool.min_batch) return;
        engine.ahead_results.resize(engine.a, tasks.len) catch return;
        @memset(engine.ahead_results.items, .{});
        engine.ahead_active = true;
        engine.ahead_batches += 1;
        engine.raster.run(tasks, engine.ahead_results.items, &engine.fonts);
        for (tasks, engine.ahead_results.items) |task, *result| {
            engine.atlas.ready.put(engine.a, task.key, result) catch return;
        }
    }

    fn endAhead(engine: *Engine) void {
        if (!engine.ahead_active) return;
        engine.ahead_active = false;
        engine.atlas.ready.clearRetainingCapacity();
        engine.ahead_results.clearRetainingCapacity();
        engine.raster.endBatch();
    }

    /// Add a task to `sink` for every visible glyph of the laid-out lines that the atlas lacks.
    fn collectKeys(engine: *Engine, comptime attributed: bool, sink: *KeySink, size: f32, raster_size: u22) api.Error!void {
        for (engine.lines.items) |line| {
            for (engine.parts.items[line.start..line.end]) |part| try engine.collectPart(attributed, sink, size, raster_size, part);
            if (line.shortened) |part| try engine.collectPart(attributed, sink, size, raster_size, part);
            if (line.ellipsis) |part| try engine.collectPart(attributed, sink, size, raster_size, part);
        }
    }

    fn collectPart(engine: *Engine, comptime attributed: bool, sink: *KeySink, size: f32, raster_size: u22, part: Part) api.Error!void {
        if (attributed and part.icon != null) return;
        const face = &engine.fonts.faces.items[part.props.face];
        const part_raster = if (part.mode == .sdf) font.sdf_px * 64 else raster_size;
        const cp_start = if (part.start == part.end) engine.cps.items.len else part.start;
        const max_edge = engine.atlas.maxEdge(part.mode) orelse return;
        for (engine.shaped.items[part.glyph_begin..part.glyph_end]) |shaped| {
            if (!shaped.visible or (sink.skip_notdef and shaped.id == 0)) continue;
            const cp = cp_start + shaped.cluster;
            const paint = if (attributed) engine.paintAt(size, cp) else {};
            const bold = if (attributed) paint.bold and !face.real_bold and face.embolden == 0 else false;
            const key = glyphKey(attributed, part, shaped.id, part_raster, paint, bold);
            if (!engine.atlas.missing(key)) continue;
            const seen = try sink.seen.getOrPut(engine.a, key);
            if (seen.found_existing) continue;
            const bytes = engine.fonts.blobBytes(face.key.data) orelse continue;
            try sink.tasks.append(engine.a, .{ .key = key, .face = face.key, .bytes = bytes, .max_edge = max_edge });
        }
    }

    // Prewarm ---------------------------------------------------------------------------------------------

    /// Characters to rasterize for a script, as the glyphs a UI in that script draws most.
    pub const PrewarmScript = enum { latin, vietnamese, cyrillic, greek, kana };

    fn scriptRanges(script: PrewarmScript) []const [2]u32 {
        return switch (script) {
            .latin => &.{ .{ 0x21, 0x7e }, .{ 0xa1, 0x17f }, .{ 0x2010, 0x2027 }, .{ 0x20ac, 0x20ac } },
            .vietnamese => &.{ .{ 0x1a0, 0x1a1 }, .{ 0x1af, 0x1b0 }, .{ 0x1ea0, 0x1ef9 } },
            .cyrillic => &.{.{ 0x400, 0x4ff }},
            .greek => &.{.{ 0x370, 0x3ff }},
            .kana => &.{ .{ 0x3001, 0x3002 }, .{ 0x300c, 0x300f }, .{ 0x3041, 0x3096 }, .{ 0x30a1, 0x30fc } },
        };
    }

    pub const PrewarmSet = struct {
        /// Styles to warm. Empty warms every registered style.
        styles: []const api.StyleId = &.{},
        /// Character sets to rasterize, in addition to `glyphs`.
        scripts: []const PrewarmScript = &.{},
        /// UTF-8 text whose distinct characters are rasterized (a string table's characters, or a kanji list).
        glyphs: []const u8 = "",
        /// BCP 47 language tag, "" = the interface language. Selects language-specific glyphs and fallback fonts.
        lang: []const u8 = "",
        /// Device pixels per canvas pixel for bitmap-mode styles. SDF glyphs do not depend on it.
        scale: f32 = 1,
    };

    pub const PrewarmState = enum { running, done };

    /// Characters analyzed per `prewarmPoll` unit and per request.
    const warm_chunk = 64;

    const Warm = struct {
        /// The engine that started the warm; checked in debug builds so a move mid-warm is caught.
        owner: *Engine,
        cps: []u32,
        styles: []api.StyleId,
        lang: []u8,
        scale: f32,
        phase: enum { collect, raster, merge } = .collect,
        style_at: usize = 0,
        cp_at: usize = 0,
        sink: KeySink = .{ .skip_notdef = true },
        results: std.ArrayList(raster_pool.Ready) = .empty,
        job: raster_pool.Job = .{},
        threaded: bool = false,
        merged: usize = 0,
    };

    /// Rasterize `set` and return when it is resident in the atlas, with the number of glyphs that could not be
    /// made resident because the atlas had no room or an allocation failed (like `prewarmAt`'s failure count;
    /// 0 when everything fit). The engine thread rasterizes beside
    /// the workers while it waits. Apply `takeUploads` before drawing.
    pub fn prewarmSet(engine: *Engine, set: PrewarmSet) api.Error!usize {
        try engine.prewarmStart(set);
        errdefer if (engine.warm) |job| engine.destroyWarm(job);
        return engine.prewarmFinish();
    }

    /// Begin warming `set` and return at once, after loading the style's font files and opening the atlas page.
    /// Continue with `prewarmPoll` once per frame, or end with `prewarmFinish`. A warm already in progress is
    /// cancelled, not finished: its unclaimed glyphs are dropped (the ones already merged stay resident). Use the engine from one thread and keep it at one address while a warm runs (checked in
    /// debug builds). Layouts that run meanwhile rasterize their own glyphs on the engine thread, because the
    /// warm owns the worker threads. A style whose fonts cannot be loaded is skipped, as in `reserve`.
    pub fn prewarmStart(engine: *Engine, set: PrewarmSet) api.Error!void {
        if (engine.warm) |running| engine.destroyWarm(running);
        engine.warm_skipped = 0;
        if (!font.positive(set.scale)) return error.FontLoad;
        if (set.lang.len >= 128) return error.FontLoad;
        const style_count = engine.fonts.styles.items.len;
        for (set.styles) |id| if (id >= style_count) return error.UnknownStyle;
        const job = try engine.a.create(Warm);
        errdefer engine.a.destroy(job);
        const styles = try engine.a.alloc(api.StyleId, if (set.styles.len != 0) set.styles.len else style_count);
        errdefer engine.a.free(styles);
        if (set.styles.len != 0) @memcpy(styles, set.styles) else for (styles, 0..) |*id, i| {
            id.* = @intCast(i);
        }
        const lang = try engine.a.dupe(u8, set.lang);
        errdefer engine.a.free(lang);
        var cps: std.ArrayList(u32) = .empty;
        errdefer cps.deinit(engine.a);
        for (set.scripts) |script| {
            for (scriptRanges(script)) |range| {
                var cp = range[0];
                while (cp <= range[1]) : (cp += 1) try cps.append(engine.a, cp);
            }
        }
        var offset: usize = 0;
        while (offset < set.glyphs.len) {
            const decoded = decodeAt(set.glyphs, offset);
            offset += decoded.len;
            if (decoded.cp > ' ') try cps.append(engine.a, decoded.cp);
        }
        std.mem.sort(u32, cps.items, {}, std.sort.asc(u32));
        var unique: usize = 0;
        for (cps.items) |cp| {
            if (unique != 0 and cps.items[unique - 1] == cp) continue;
            cps.items[unique] = cp;
            unique += 1;
        }
        cps.shrinkRetainingCapacity(unique);
        const owned_cps = try cps.toOwnedSlice(engine.a);
        errdefer engine.a.free(owned_cps);

        for (styles) |id| {
            try engine.fonts.warmStyle(id, false);
            try engine.atlas.openPage(engine.fonts.styles.items[id].style.mode);
        }
        job.* = .{ .owner = engine, .cps = owned_cps, .styles = styles, .lang = lang, .scale = set.scale };
        engine.warm_skipped = 0;
        engine.warm = job;
    }

    /// Advance the warm by one bounded step. Each call analyzes at most `max_glyphs` characters, or inserts at
    /// most `max_glyphs` rasterized glyphs, or checks the workers, so it never stalls a frame (with
    /// `raster_threads = 0` the inserting step rasterizes up to `max_glyphs` glyphs itself). Returns `.done`
    /// when nothing is left. An error ends the warm; the engine is usable again.
    pub fn prewarmPoll(engine: *Engine, max_glyphs: usize) api.Error!PrewarmState {
        const job = engine.warm orelse return .done;
        std.debug.assert(job.owner == engine);
        return engine.pollStep(job, max_glyphs) catch |err| {
            engine.destroyWarm(job);
            return err;
        };
    }

    /// Glyphs the latest prewarm set could not make resident: the atlas had no room, or an allocation failed (also
    /// what `prewarmSet` and `prewarmFinish` return).
    pub fn prewarmSkipped(engine: *const Engine) usize {
        return engine.warm_skipped;
    }

    fn pollStep(engine: *Engine, job: *Warm, max_glyphs: usize) api.Error!PrewarmState {
        const budget = @max(max_glyphs, 1);
        switch (job.phase) {
            .collect => {
                var left = budget;
                while (left != 0 and job.style_at < job.styles.len) {
                    var n: usize = @min(left, @min(warm_chunk, job.cps.len - job.cp_at));
                    if (n != 0) engine.collectChunk(job, job.cps[job.cp_at..][0..n]) catch |err| switch (err) {
                        // No usable font for this style: skip the rest of its set, like `warmStyle`.
                        error.FontLoad => n = job.cps.len - job.cp_at,
                        else => return err,
                    };
                    job.cp_at += n;
                    left -|= n;
                    if (job.cp_at >= job.cps.len) {
                        job.cp_at = 0;
                        job.style_at += 1;
                    }
                }
                if (job.style_at < job.styles.len) return .running;
                const tasks = job.sink.tasks.items;
                if (tasks.len == 0) return engine.endWarm(job);
                try job.results.resize(engine.a, tasks.len);
                @memset(job.results.items, .{});
                // Without worker threads the results stay pending and the merge rasterizes each glyph itself.
                job.threaded = engine.raster.start(&job.job, tasks, job.results.items);
                job.phase = if (job.threaded) .raster else .merge;
                return .running;
            },
            .raster => {
                if (!job.job.done()) return .running;
                job.job.join();
                job.phase = .merge;
                return .running;
            },
            .merge => {
                const tasks = job.sink.tasks.items;
                const end = @min(tasks.len, job.merged +| budget);
                for (tasks[job.merged..end], job.results.items[job.merged..end]) |task, *result| {
                    engine.atlas.insertReady(task.key, result, &engine.fonts.faces.items[task.key.face]) catch |err| switch (err) {
                        // The atlas had no room for this glyph; the rest of the set still goes in.
                        error.OutOfMemory => engine.warm_skipped += 1,
                        else => return err,
                    };
                }
                job.merged = end;
                if (job.merged < tasks.len) return .running;
                return engine.endWarm(job);
            },
        }
    }

    /// Wait for the warm in progress, if any, and make its glyphs resident; returns the skipped glyph count, like
    /// `prewarmSet` (atlas full or an allocation failed). The engine thread rasterizes beside the workers while it waits.
    pub fn prewarmFinish(engine: *Engine) api.Error!usize {
        while (engine.warm) |job| {
            if (job.phase == .raster) {
                engine.raster.assist(&job.job, &engine.fonts);
                job.job.join();
                job.phase = .merge;
            }
            _ = try engine.prewarmPoll(std.math.maxInt(usize));
        }
        return engine.warm_skipped;
    }

    fn endWarm(engine: *Engine, job: *Warm) PrewarmState {
        engine.destroyWarm(job);
        return .done;
    }

    fn destroyWarm(engine: *Engine, job: *Warm) void {
        if (job.phase == .raster) {
            // Cancel: workers stop claiming tasks after the one they are on. `tasks.len`, not maxInt, so the
            // workers' fetchAdd cannot wrap.
            job.job.next.store(job.job.tasks.len, .monotonic);
            job.job.join();
        }
        engine.raster.endBatch();
        job.sink.deinit(engine.a);
        job.results.deinit(engine.a);
        engine.a.free(job.cps);
        engine.a.free(job.styles);
        engine.a.free(job.lang);
        engine.a.destroy(job);
        engine.warm = null;
    }

    /// Shape `chunk`'s characters as separate words in the current style and queue their missing glyphs.
    fn collectChunk(engine: *Engine, job: *Warm, chunk: []const u32) api.Error!void {
        var buffer: [warm_chunk * 5]u8 = undefined;
        var len: usize = 0;
        for (chunk) |cp| {
            len += std.unicode.utf8Encode(@intCast(cp), buffer[len..]) catch continue;
            buffer[len] = ' ';
            len += 1;
        }
        const ctx = try engine.analyzeRequest(&.{
            .style = job.styles[job.style_at],
            .text = buffer[0..len],
            .max_width = null,
            .scale = job.scale,
            .lang = job.lang,
        }, null);
        try engine.collectKeys(false, &job.sink, ctx.size, ctx.raster_size);
    }

    fn analyzeRequest(engine: *Engine, req: *const api.Request, reduced_size: ?f32) api.Error!Context {
        if (req.style >= engine.fonts.styles.items.len) return error.UnknownStyle;
        if (!font.positive(req.scale) or !font.positive(req.line_height) or
            (req.max_width != null and std.math.isNan(req.max_width.?))) return error.FontLoad;
        const spec = &engine.fonts.styles.items[req.style];
        const base_size = spec.style.size * engine.text_scale;
        const size = reduced_size orelse base_size;
        if (!font.positive(size) or size > font.max_canvas_size) return error.FontLoad;
        const primary = try engine.fonts.first(spec.style);
        const face = engine.fonts.faces.items[primary];
        const line_height = @max(face.height, 0.01) * size * req.line_height;
        if (!font.positive(line_height)) return error.FontLoad;
        const raster_size = try pixelSize(spec.style.mode, size, req.scale);

        var lang_buf: [128]u8 = undefined;
        const lang = if (req.lang.len != 0) req.lang else if (spec.style.language.len != 0) spec.style.language else engine.language;
        if (lang.len >= lang_buf.len) return error.FontLoad;
        for (lang, lang_buf[0..lang.len]) |ch, *dest| dest.* = std.ascii.toLower(ch);
        lang_buf[lang.len] = 0;
        const ctx: Context = .{
            .style = req.style,
            .size = size,
            .size_factor = size / base_size,
            .line_height = req.line_height,
            .raster_size = raster_size,
            .primary = primary,
            .hb_language = c.hb_language_from_string(&lang_buf, -1),
            .mode = spec.style.mode,
            .size_class = sizeClass(spec.style.mode, size),
            .features = spec.features,
            .max_width = @max(0, req.max_width orelse std.math.inf(f32)),
            .wrap = req.wrap == .word and req.max_width != null,
            .direction = req.direction orelse engine.direction,
        };

        try engine.analyze(req, lang_buf[0..lang.len :0], ctx);
        return ctx;
    }

    /// Mark codepoint boundaries inside a shaped cluster for font-aware localization checks.
    pub fn markLigatureBoundaries(engine: *Engine, req: *const api.Request, interior: []bool) api.Error!void {
        _ = try engine.analyzeRequest(req, null);
        if (interior.len < engine.cps.items.len) return error.OutOfMemory;
        @memset(interior, false);
        for (engine.parts.items) |part| {
            if (part.icon != null or part.glyph_begin == part.glyph_end) continue;
            @memset(interior[part.start + 1 .. part.end], true);
            for (engine.shaped.items[part.glyph_begin..part.glyph_end]) |g| interior[part.start + g.cluster] = false;
        }
    }

    /// Caret stops at grapheme and shaping-cluster boundaries for a plain-text request (api.Engine.caretStops).
    pub fn caretStops(engine: *Engine, req: *const api.Request, out: []api.caret.Stop) api.Error![]const api.caret.Stop {
        if (req.rich != null or req.shrink != null or req.max_lines != 0) return error.InvalidAttributes;
        const ctx = try engine.analyzeRequest(req, null);
        const cps = engine.cps.items;
        try engine.cp_bytes.resize(engine.a, cps.len + 1);
        var offset: usize = 0;
        for (engine.cp_bytes.items[0..cps.len]) |*byte| {
            byte.* = @intCast(offset);
            offset += decodeAt(req.text, offset).len;
        }
        engine.cp_bytes.items[cps.len] = @intCast(offset);

        const face = &engine.fonts.faces.items[ctx.primary];
        const line_height = @max(face.height, 0.01) * ctx.size * req.line_height;
        const width = engine.widestLine();
        const available = if (std.math.isFinite(ctx.max_width)) ctx.max_width else width;
        var sink: CaretSink = .{ .out = out, .bytes = engine.cp_bytes.items, .top = 0, .bottom = line_height };
        if (engine.lines.items.len == 0) try sink.add(0, 0);
        var cursor: usize = 0;
        for (engine.lines.items, 0..) |line, i| {
            const parts_end = if (i + 1 < engine.lines.items.len) engine.lines.items[i + 1].start else engine.parts.items.len;
            const ltr = line.content_dir == .ltr;
            const x0 = @max(0, api.lineInset(available - line.w, line.dir, req.halign));
            sink.line = @intCast(i);
            sink.top = line_height * @as(f32, @floatFromInt(i));
            sink.bottom = sink.top + line_height;
            const region = sink.n;
            // Parts in logical order: the line's own, then the trailing whitespace that wrapping left out of its width.
            var pos = if (ltr) x0 else x0 + line.w;
            var end = cursor;
            for (engine.parts.items[line.start..parts_end], line.start..) |part, index| {
                if (index == line.start) cursor = part.start;
                const left = if (ltr) pos else pos - part.width;
                try engine.partCarets(&sink, part, left, line.content_dir, ctx.size);
                pos = if (ltr) pos + part.width else pos - part.width;
                end = part.end;
            }
            if (line.start == parts_end) {
                end = cursor;
                try sink.add(cursor, pos);
            } else if (end == cps.len or hardBreak(cps[end])) {
                try sink.add(end, pos);
            }
            std.sort.insertion(api.caret.Stop, sink.out[region..sink.n], {}, struct {
                fn less(_: void, a: api.caret.Stop, b: api.caret.Stop) bool {
                    return a.byte < b.byte;
                }
            }.less);
            cursor = end;
            if (cursor < cps.len and hardBreak(cps[cursor])) cursor += if (cps[cursor] == '\r' and cursor + 1 < cps.len and cps[cursor + 1] == '\n') 2 else 1;
        }
        return sink.out[0..sink.n];
    }

    const CaretSink = struct {
        out: []api.caret.Stop,
        bytes: []const u32,
        n: usize = 0,
        line: u32 = 0,
        top: f32,
        bottom: f32,

        fn add(sink: *CaretSink, cp: usize, x: f32) api.Error!void {
            if (sink.n == sink.out.len) return error.OutOfMemory;
            sink.out[sink.n] = .{ .byte = sink.bytes[cp], .line = sink.line, .x = x, .top = sink.top, .bottom = sink.bottom };
            sink.n += 1;
        }
    };

    /// One stop per shaped glyph group that starts on a grapheme boundary, at the group's leading edge.
    fn partCarets(engine: *const Engine, sink: *CaretSink, part: Part, left: f32, dir: Direction, size: f32) api.Error!void {
        if (part.start == part.end) return;
        const glyphs_in_part = engine.shaped.items[part.glyph_begin..part.glyph_end];
        if (glyphs_in_part.len == 0) return sink.add(part.start, if (dir == .ltr) left else left + part.width);
        const region = sink.n;
        var x = left;
        var i: usize = 0;
        while (i < glyphs_in_part.len) {
            const cluster = glyphs_in_part[i].cluster;
            var advance: f32 = 0;
            while (i < glyphs_in_part.len and glyphs_in_part[i].cluster == cluster) : (i += 1) advance += glyphs_in_part[i].advance * size;
            const cp = part.start + cluster;
            if (cp == part.start or engine.graphemes.items[cp - 1] == c.GRAPHEMEBREAK_BREAK)
                try sink.add(cp, if (dir == .ltr) x else x + advance);
            x += advance;
        }
        // Right-to-left glyphs come in visual order, so their clusters fall.
        if (dir == .rtl) std.mem.reverse(api.caret.Stop, sink.out[region..sink.n]);
    }

    fn widestLine(engine: *const Engine) f32 {
        var width: f32 = 0;
        for (engine.lines.items) |line| width = @max(width, line.w);
        return width;
    }

    pub fn layout(engine: *Engine, req: *const api.Request) api.Error!api.Layout {
        return engine.layoutImpl(req, true);
    }

    pub fn scratchCapacities(engine: *const Engine) [10]usize {
        return .{
            engine.cps.capacity,
            engine.breaks.capacity,
            engine.wrap_breaks.capacity,
            engine.graphemes.capacity,
            engine.rich_spans.capacity,
            engine.rich_indices.capacity,
            engine.shaped.capacity,
            engine.parts.capacity,
            engine.lines.capacity,
            engine.words.scratch.capacity,
        };
    }

    fn layoutImpl(engine: *Engine, req: *const api.Request, comptime track_reserve_misses: bool) api.Error!api.Layout {
        // A reserved layout promises zero Zig allocation, which a batch (key list, results) would break.
        engine.ahead_tried = (req.use_reserved_layout or req.reserve_layout != null) and !engine.prewarming;
        defer engine.endAhead();
        const scratch_before = if (track_reserve_misses and (req.use_reserved_layout or req.reserve_layout != null))
            engine.scratchCapacities()
        else
            null;
        if (req.shrink) |shrink| {
            if (req.wrap != .none or !std.math.isFinite(shrink.width) or shrink.width < 0 or
                !font.positive(shrink.min_scale) or shrink.min_scale > 1) return error.InvalidAttributes;
        }
        var ctx = try engine.analyzeRequest(req, null);
        const base_pixels = if (req.shrink != null) @as(f64, ctx.size) * req.scale else 0;
        var raster_pixels = base_pixels;
        var width: f32 = undefined;
        var truncated: bool = undefined;
        var input_glyphs: usize = 0;
        while (true) {
            input_glyphs = @max(input_glyphs, engine.shaped.items.len);
            truncated = req.max_lines != 0 and engine.lines.items.len > req.max_lines;
            if (truncated) {
                engine.lines.shrinkRetainingCapacity(req.max_lines);
                try engine.ellipsize(ctx, &engine.lines.items[req.max_lines - 1]);
            }
            width = engine.widestLine();
            const limit = req.shrink orelse break;
            if (width <= limit.width) break;
            // Bound bitmap variants in device pixels without rounding below the minimum.
            const min_pixels = @max(1, @ceil(base_pixels * limit.min_scale));
            const target = @max(min_pixels, @floor(raster_pixels * (@as(f64, limit.width) / width)));
            if (target >= raster_pixels) break;
            raster_pixels = target;
            const size: f32 = @floatCast(target / req.scale);
            if (size >= ctx.size) break;
            ctx = try engine.analyzeRequest(req, size);
        }
        const size = ctx.size;
        const face = &engine.fonts.faces.items[ctx.primary];
        const baseline = face.baseline * size;
        const line_height = @max(face.height, 0.01) * size * req.line_height;
        const needs = engine.layoutNeeds(ctx.size, req.rich != null);
        const class = engine.selectClass(req, input_glyphs, needs);
        const id = try engine.acquire(class, needs);
        const owned = engine.ownedLayout(id).?;
        errdefer engine.recycleLayout(id, owned, false);
        try needs.ensureCapacity(owned, engine.a);
        var height: f32 = 0;
        var first_baseline: f32 = 0;
        for (engine.lines.items, 0..) |line, i| {
            const available = if (std.math.isFinite(ctx.max_width)) ctx.max_width else width;
            const inset = api.lineInset(available - line.w, line.dir, req.halign);
            var x = @max(0, inset);
            var above = baseline;
            var below = line_height - baseline;
            if (req.rich != null) {
                for (engine.parts.items[line.start..line.end]) |part| {
                    above = @max(above, part.above);
                    below = @max(below, part.below);
                }
                if (line.shortened) |part| {
                    above = @max(above, part.above);
                    below = @max(below, part.below);
                }
            }
            const y = if (req.rich != null) height + above else baseline + @as(f32, @floatFromInt(i)) * line_height;
            if (i == 0) first_baseline = y;
            const top = height;
            height += above + below;
            if (!std.math.isFinite(height) or !std.math.isFinite(width)) return error.FontLoad;
            const draw: Draw = .{
                .owned = owned,
                .scale = req.scale,
                .size = size,
                .raster_size = ctx.raster_size,
                .y = y,
                .top = top,
                .bottom = height,
            };
            if (req.rich != null) {
                try engine.emitLine(true, draw, line, &x);
            } else {
                try engine.emitLine(false, draw, line, &x);
            }
            owned.lines.appendAssumeCapacity(.{
                .width = line.w,
                .inset = inset,
                .bottom = height,
                .direction = line.dir,
                .glyph_end = owned.quads.items.len,
                .link_end = owned.links.items.len,
            });
        }
        if (scratch_before) |before| {
            if (owned.reserve_class == null or !std.mem.eql(usize, &before, &engine.scratchCapacities()))
                engine.reserve_misses += 1;
        }
        return .{ .id = id, .em = size, .sdf_base = font.sdf_px, .direction = if (engine.lines.items.len != 0) engine.lines.items[0].dir else ctx.direction, .metrics = .{
            .w = width,
            .h = if (req.rich != null) height else @as(f32, @floatFromInt(engine.lines.items.len)) * line_height,
            .baseline = first_baseline,
            .lines = @intCast(engine.lines.items.len),
            .truncated = truncated,
        } };
    }

    fn analyze(engine: *Engine, req: *const api.Request, language: [:0]const u8, ctx: Context) api.Error!void {
        engine.parts.clearRetainingCapacity();
        engine.lines.clearRetainingCapacity();
        engine.shaped.clearRetainingCapacity();
        engine.cps.clearRetainingCapacity();
        engine.rich_indices.clearRetainingCapacity();
        engine.rich_scaled = false;
        engine.rich_nobr = false;
        engine.wrap_breaks.clearRetainingCapacity();
        const text = req.text;
        if (text.len == 0 and req.rich == null) return;
        if (text.len > std.math.maxInt(c_int)) return error.OutOfMemory;
        try engine.cps.ensureTotalCapacity(engine.a, text.len);
        var offset: usize = 0;
        while (offset < text.len) {
            const decoded = decodeAt(text, offset);
            engine.cps.appendAssumeCapacity(decoded.cp);
            offset += decoded.len;
        }

        const cps = engine.cps.items;
        if (req.rich) |attrs| try engine.prepareRich(ctx, attrs, req.scale);
        if (cps.len == 0) return;
        try engine.breaks.resize(engine.a, cps.len);
        try engine.graphemes.resize(engine.a, cps.len);
        c.set_linebreaks_utf32(cps.ptr, cps.len, language.ptr, engine.breaks.items.ptr);
        c.set_graphemebreaks_utf32(cps.ptr, cps.len, language.ptr, engine.graphemes.items.ptr);
        const objects = if (req.rich) |attrs| attrs.objects else &.{};
        if (objects.len != 0 or engine.rich_nobr) try engine.glueBreaks(objects);

        var begin: usize = 0;
        var remaining = objects;
        while (true) {
            var end = begin;
            while (end < cps.len and !hardBreak(cps[end])) : (end += 1) {}
            var count: usize = 0;
            while (count < remaining.len and remaining[count].cp < end) : (count += 1) {}
            if (req.rich != null) {
                try engine.paragraph(true, ctx, begin, end, remaining[0..count]);
            } else {
                try engine.paragraph(false, ctx, begin, end, &.{});
            }
            remaining = remaining[count..];
            if (end == cps.len) break;
            begin = end + 1;
            if (cps[end] == '\r' and begin < cps.len and cps[begin] == '\n') begin += 1;
        }
    }

    fn prepareRich(engine: *Engine, ctx: Context, attrs: api.Attributes, scale: f32) api.Error!void {
        const cps = engine.cps.items;
        try engine.rich_indices.resize(engine.a, cps.len);
        @memset(engine.rich_indices.items, 0);
        const span_count = std.math.add(usize, attrs.styles.len, 1) catch return error.OutOfMemory;
        try engine.rich_spans.resize(engine.a, span_count);
        engine.rich_spans.items[0] = .{
            .paint = .{ .size = ctx.size, .raster_size = ctx.raster_size },
            .font_style = ctx.style,
            .primary = ctx.primary,
            .language = ctx.hb_language,
            .mode = ctx.mode,
            .size_class = ctx.size_class,
            .features = ctx.features,
        };
        for (attrs.styles, engine.rich_spans.items[1..], 1..) |style, *span, i| {
            const id = style.font_style orelse ctx.style;
            const spec = engine.styleSpec(id) orelse return error.UnknownStyle;
            const emphasis = style.bold or style.italic or style.font_style != null;
            const size = (if (id == ctx.style) ctx.size else spec.size * engine.text_scale * ctx.size_factor) * style.size;
            if (!font.positive(size) or size > font.max_canvas_size) return error.InvalidAttributes;
            const raster_size = pixelSize(spec.mode, size, scale) catch return error.InvalidAttributes;
            engine.rich_scaled = engine.rich_scaled or size != ctx.size;
            engine.rich_nobr = engine.rich_nobr or style.nobr;
            span.* = .{
                .paint = .{
                    .attrs = style,
                    .size = size,
                    .raster_size = raster_size,
                    .style = std.math.cast(u32, i) orelse return error.OutOfMemory,
                    .bold = style.bold or (emphasis and spec.weight >= 600),
                    .italic = style.italic or (emphasis and spec.italic),
                },
                .font_style = id,
                .primary = if (id == ctx.style) ctx.primary else try engine.fonts.first(spec),
                .language = if (id == ctx.style or spec.language.len == 0) ctx.hb_language else c.hb_language_from_string(spec.language.ptr, @intCast(spec.language.len)),
                .mode = spec.mode,
                .size_class = sizeClass(spec.mode, size),
                .features = engine.fonts.styles.items[id].features,
            };
        }
        var last: u32 = 0;
        for (attrs.runs) |run| {
            if (run.cp_start < last or run.cp_end <= run.cp_start or run.cp_end > cps.len or run.style_id >= attrs.styles.len)
                return error.InvalidAttributes;
            @memset(engine.rich_indices.items[run.cp_start..run.cp_end], run.style_id + 1);
            last = run.cp_end;
        }
        last = 0;
        for (attrs.objects) |obj| {
            if (obj.cp < last or obj.cp >= cps.len or cps[obj.cp] != 0xfffc or !rich.validIcon(obj.icon)) return error.InvalidAttributes;
            last = obj.cp + 1;
        }
    }

    fn spanAt(engine: *const Engine, cp: usize) *const RichSpan {
        return &engine.rich_spans.items[engine.rich_indices.items[cp]];
    }

    fn paintAt(engine: *const Engine, base_size: f32, cp: usize) Paint {
        return if (cp < engine.rich_indices.items.len) engine.spanAt(cp).paint else .{ .size = base_size };
    }

    fn glueBreaks(engine: *Engine, objects: []const api.Object) api.Error!void {
        const cps = engine.cps.items;
        try engine.wrap_breaks.appendSlice(engine.a, engine.breaks.items);
        const breaks = engine.wrap_breaks.items;
        if (engine.rich_nobr) {
            for (1..cps.len) |cp| {
                if (engine.spanAt(cp - 1).paint.attrs.nobr and engine.spanAt(cp).paint.attrs.nobr and
                    breaks[cp - 1] == c.LINEBREAK_ALLOWBREAK)
                    breaks[cp - 1] = c.LINEBREAK_NOBREAK;
            }
        }
        for (objects) |obj| {
            const cp: usize = obj.cp;
            if (cp > 0 and !isSpace(cps[cp - 1]) and breaks[cp - 1] == c.LINEBREAK_ALLOWBREAK)
                breaks[cp - 1] = c.LINEBREAK_NOBREAK;
            if (cp + 1 < cps.len and !isSpace(cps[cp + 1]) and breaks[cp] == c.LINEBREAK_ALLOWBREAK)
                breaks[cp] = c.LINEBREAK_NOBREAK;
        }
    }

    fn select(engine: *Engine, ctx: Context, script: shape.Script, dir: Direction, at: usize, cluster: []const u32) api.Error!Selection {
        const span = if (at < engine.rich_indices.items.len) engine.spanAt(at) else null;
        const id = if (span) |s| s.font_style else ctx.style;
        const primary = if (span) |s| s.primary else ctx.primary;
        const language = if (span) |s| s.language else ctx.hb_language;
        const plain = if (cluster.len == 0) primary else try engine.fonts.select(id, primary, cluster, language);
        var face = plain;
        var emphasis: u2 = 0;
        if (span) |s| {
            if (cluster.len != 0 and (s.paint.bold or s.paint.italic)) {
                face = try engine.fonts.selectEmphasis(id, face, cluster, language, s.paint.bold, s.paint.italic, id != ctx.style);
                if (face != plain) {
                    const selected = &engine.fonts.faces.items[face];
                    emphasis = @as(u2, @intFromBool(s.paint.bold and selected.real_bold)) |
                        (@as(u2, @intFromBool(s.paint.italic and selected.real_italic)) << 1);
                }
            }
        }
        return .{
            .props = .{
                .face = face,
                .script = script,
                .dir = dir,
                .language = language,
                .size_class = if (span) |s| s.size_class else ctx.size_class,
                .features = if (span) |s| s.features else ctx.features,
            },
            .mode = if (span) |s| s.mode else ctx.mode,
            .font_style = id,
            .emphasis = emphasis,
        };
    }

    fn paragraph(engine: *Engine, comptime attributed: bool, ctx: Context, begin: usize, end: usize, objects: []const api.Object) api.Error!void {
        const cps = engine.cps.items;
        const paragraph_cps = cps[begin..end];
        const leading = firstScript(paragraph_cps);
        const strong = firstStrongDirection(paragraph_cps);
        const dir = strong orelse ctx.direction;
        // A neutral numeric string follows the interface alignment while digits retain reading order.
        const content_dir: Direction = if (strong == null and dir == .rtl and hasDigits(paragraph_cps)) .ltr else dir;
        var current_script: shape.Script = leading orelse c.HB_SCRIPT_COMMON;
        const first_part = engine.parts.items.len;
        var part_start = begin;
        const Choice = if (attributed) Selection else struct { face: font.FaceId, script: shape.Script };
        var part_selection: Choice = undefined;
        var part_space = false;
        var part_icon: if (attributed) ?api.Icon else void = if (attributed) null else {};
        var context_left = false;
        var obj_index: usize = 0;
        var cursor = begin;
        while (cursor < end) {
            var after = cursor + 1;
            var icon: ?api.Icon = null;
            const next_object = if (attributed and obj_index < objects.len) objects[obj_index].cp else end;
            if (attributed and next_object == cursor) {
                icon = objects[obj_index].icon;
                obj_index += 1;
            } else {
                while (after < next_object and engine.graphemes.items[after - 1] != c.GRAPHEMEBREAK_BREAK) : (after += 1) {}
            }
            const cluster = cps[cursor..after];
            if (firstScript(cluster)) |scr| current_script = scr;
            const chosen: Choice = if (attributed)
                try engine.select(ctx, current_script, content_dir, cursor, if (icon != null) &.{} else cluster)
            else
                .{
                    .face = try engine.fonts.select(ctx.style, ctx.primary, cluster, ctx.hb_language),
                    .script = current_script,
                };
            const space = cluster.len == 1 and isSpace(cluster[0]);
            if (cursor != begin) {
                const opportunity = engine.breakAfter(cursor);
                const different = if (attributed) !part_selection.matches(chosen) else part_selection.face != chosen.face or part_selection.script != chosen.script;
                if (opportunity or different or part_space != space or (attributed and (part_icon != null or icon != null))) {
                    if (attributed) {
                        const context_right = different and part_selection.styleChanged(chosen) and !opportunity and
                            !part_space and !space and part_icon == null and icon == null;
                        try engine.appendPart(ctx, part_selection, begin, end, part_start, cursor, part_space, part_icon, context_left or context_right);
                        context_left = context_right;
                    } else {
                        try engine.appendPlainPart(ctx, part_selection.face, part_selection.script, content_dir, part_start, cursor, part_space);
                    }
                    part_start = cursor;
                }
            }
            part_selection = chosen;
            part_space = space;
            if (attributed) part_icon = icon;
            cursor = after;
        }
        if (part_start < end) {
            if (attributed) {
                try engine.appendPart(ctx, part_selection, begin, end, part_start, end, part_space, part_icon, context_left);
            } else {
                try engine.appendPlainPart(ctx, part_selection.face, part_selection.script, content_dir, part_start, end, part_space);
            }
        }
        try engine.wrap(ctx, dir, content_dir, first_part, engine.parts.items.len);
    }

    fn appendPlainPart(engine: *Engine, ctx: Context, face: font.FaceId, script: shape.Script, dir: Direction, start: usize, end: usize, space: bool) api.Error!void {
        const props: shape.Properties = .{
            .face = face,
            .script = script,
            .dir = dir,
            .language = ctx.hb_language,
            .size_class = ctx.size_class,
            .features = ctx.features,
        };
        const part = try engine.makePart(ctx, props, ctx.mode, start, end, space, null, engine.cps.items[start..end], null);
        try engine.parts.append(engine.a, part);
    }

    fn appendPart(engine: *Engine, ctx: Context, chosen: Selection, begin: usize, paragraph_end: usize, start: usize, end: usize, space: bool, icon: ?api.Icon, contextual: bool) api.Error!void {
        const cps = engine.cps.items;
        const item: ?shape.Item = if (contextual) .{
            .paragraph = cps[begin..paragraph_end],
            .offset = start - begin,
            .style = chosen.font_style,
        } else null;
        const part = try engine.makePart(ctx, chosen.props, chosen.mode, start, end, space, icon, cps[start..end], item);
        try engine.parts.append(engine.a, part);
    }

    fn makePart(engine: *Engine, ctx: Context, props: shape.Properties, mode: api.GlyphMode, start: usize, end: usize, space: bool, icon: ?api.Icon, cps: []const u32, item: ?shape.Item) api.Error!Part {
        const result = try engine.words.get(&engine.fonts.faces.items[props.face], props, cps, item);
        const first = engine.shaped.items.len;
        try engine.shaped.appendSlice(engine.a, result.glyphs);
        var part: Part = .{
            .start = start,
            .end = end,
            .glyph_begin = first,
            .glyph_end = engine.shaped.items.len,
            .width = result.width * ctx.size,
            .space = space,
            .props = props,
            .mode = mode,
            .item = item,
            .icon = icon,
        };
        if (start == end or engine.rich_indices.items.len == 0) return part;
        const face = &engine.fonts.faces.items[props.face];
        if (icon) |obj| {
            const size = engine.paintAt(ctx.size, start).size;
            const top = iconTop(obj, face.cap_height) * size;
            part.width = obj.advance * size;
            part.above = top;
            part.below = obj.height * size - top;
            if (!std.math.isFinite(part.width) or !std.math.isFinite(obj.bearing[0] * size) or !std.math.isFinite(obj.width * size) or
                !std.math.isFinite(part.above) or !std.math.isFinite(part.below)) return error.InvalidAttributes;
        } else if (engine.rich_scaled) {
            part.width = 0;
            for (result.glyphs) |glyph| {
                const size = engine.paintAt(ctx.size, start + glyph.cluster).size;
                part.width += glyph.advance * size;
                if (size > ctx.size) {
                    const base = &engine.fonts.faces.items[ctx.primary];
                    const above = size * base.baseline;
                    const height = @max(base.height, 0.01) * size * ctx.line_height;
                    part.above = @max(part.above, above);
                    part.below = @max(part.below, height - above);
                }
            }
        }
        if (!std.math.isFinite(part.width)) return error.FontLoad;
        return part;
    }

    fn breakAfter(engine: *const Engine, offset: usize) bool {
        return isBreak(engine.breaks.items[offset - 1]);
    }

    fn wrap(engine: *Engine, ctx: Context, dir: Direction, content_dir: Direction, start: usize, end: usize) api.Error!void {
        const breaks = if (engine.wrap_breaks.items.len != 0) engine.wrap_breaks.items else engine.breaks.items;
        var line: Line = .{ .start = start, .end = start, .w = 0, .dir = dir, .content_dir = content_dir };
        var total: f32 = 0;
        var cursor = start;
        while (cursor < end) {
            const begin = cursor;
            var piece_w: f32 = 0;
            var ink_w: f32 = 0;
            var ink_end = cursor;
            while (true) {
                const part = engine.parts.items[cursor];
                piece_w += part.width;
                cursor += 1;
                if (!part.space) {
                    ink_w = piece_w;
                    ink_end = cursor;
                }
                if (cursor == end or isBreak(breaks[part.end - 1])) break;
            }
            if (ctx.wrap and line.end > line.start and ink_end != begin and total + ink_w > ctx.max_width) {
                try engine.lines.append(engine.a, line);
                line = .{ .start = begin, .end = begin, .w = 0, .dir = dir, .content_dir = content_dir };
                total = 0;
            }
            if (ink_end != begin) {
                line.end = ink_end;
                line.w = total + ink_w;
            }
            total += piece_w;
        }
        try engine.lines.append(engine.a, line);
    }

    fn ellipsize(engine: *Engine, ctx: Context, line: *Line) api.Error!void {
        const dots = [_]u32{0x2026};
        const chosen = try engine.select(ctx, c.HB_SCRIPT_COMMON, line.content_dir, engine.cps.items.len, &dots);
        const mark = try engine.makePart(ctx, chosen.props, chosen.mode, 0, 0, false, null, &dots, null);
        if (mark.width > ctx.max_width) {
            line.end = line.start;
            line.w = 0;
            return;
        }
        trim: while (line.end > line.start) {
            const last = engine.parts.items[line.end - 1];
            const prefix_width = line.w - last.width;
            if (!last.space and line.w + mark.width <= ctx.max_width) {
                if (last.item == null) break;
                const old_end = engine.shaped.items.len;
                const ending = try engine.shapeEnding(ctx, last, last.end);
                if (prefix_width + ending.width + mark.width <= ctx.max_width) {
                    line.end -= 1;
                    line.shortened = ending;
                    line.w = prefix_width + ending.width;
                    break;
                }
                engine.shaped.shrinkRetainingCapacity(old_end);
            }
            line.end -= 1;
            line.w = prefix_width;
            if (last.space or last.icon != null or line.w + mark.width > ctx.max_width) continue;

            // Estimate the longest prefix from cluster advances, then reshape it at a grapheme boundary.
            const allowed = ctx.max_width - line.w - mark.width;
            var cut = last.end - 1;
            var cluster_end = last.end;
            var measure = last.width;
            const glyphs_in_part = engine.shaped.items[last.glyph_begin..last.glyph_end];
            var n = glyphs_in_part.len;
            while (n > 0 and measure > allowed) {
                n -= 1;
                const glyph = glyphs_in_part[if (line.content_dir == .ltr) n else glyphs_in_part.len - 1 - n];
                const start = last.start + glyph.cluster;
                if (start < cluster_end) {
                    // An f_f_i ligature can still contribute f or f_f after reshaping.
                    cut = cluster_end - 1;
                    cluster_end = start;
                }
                measure -= glyph.advance * engine.paintAt(ctx.size, start).size;
            }
            while (cut > last.start) {
                if (engine.graphemes.items[cut - 1] == c.GRAPHEMEBREAK_BREAK) {
                    const old_end = engine.shaped.items.len;
                    const part = try engine.shapeEnding(ctx, last, cut);
                    if (line.w + part.width + mark.width <= ctx.max_width) {
                        line.shortened = part;
                        line.w += part.width;
                        break :trim;
                    }
                    engine.shaped.shrinkRetainingCapacity(old_end);
                }
                cut -= 1;
            }
        }
        line.ellipsis = mark;
        line.w = @max(0, line.w) + mark.width;
    }

    fn shapeEnding(engine: *Engine, ctx: Context, last: Part, cut: usize) api.Error!Part {
        const item: ?shape.Item = if (last.item) |original| .{
            .paragraph = original.paragraph[0 .. original.offset + cut - last.start],
            .offset = original.offset,
            .style = original.style,
        } else null;
        return engine.makePart(ctx, last.props, last.mode, last.start, cut, false, null, engine.cps.items[last.start..cut], item);
    }

    const Draw = struct {
        owned: *OwnedLayout,
        scale: f32,
        size: f32,
        raster_size: u22,
        y: f32,
        top: f32,
        bottom: f32,
    };

    fn emitLine(engine: *Engine, comptime attributed: bool, draw: Draw, line: Line, x: *f32) api.Error!void {
        if (line.content_dir == .rtl) {
            if (line.ellipsis) |part| try engine.emitPart(attributed, draw, part, x);
            if (line.shortened) |part| try engine.emitPart(attributed, draw, part, x);
            var n = line.end;
            while (n > line.start) {
                n -= 1;
                try engine.emitPart(attributed, draw, engine.parts.items[n], x);
            }
        } else {
            for (engine.parts.items[line.start..line.end]) |part| try engine.emitPart(attributed, draw, part, x);
            if (line.shortened) |part| try engine.emitPart(attributed, draw, part, x);
            if (line.ellipsis) |part| try engine.emitPart(attributed, draw, part, x);
        }
    }

    fn emitLink(engine: *Engine, draw: Draw, link: u16, x: f32, advance: f32) api.Error!void {
        if (link == 0 or advance <= 0) return;
        try draw.owned.links.append(engine.a, .{ .left = x, .right = x + advance, .top = draw.top, .bottom = draw.bottom, .link = link });
    }

    fn emitPart(engine: *Engine, comptime attributed: bool, draw: Draw, part: Part, x: *f32) api.Error!void {
        const face = &engine.fonts.faces.items[part.props.face];
        if (attributed) {
            if (part.icon) |icon| {
                const paint = engine.paintAt(draw.size, part.start);
                var rich_quad = paint.quad(part.start, draw.y);
                rich_quad.kind = .icon;
                rich_quad.icon = icon.id;
                rich_quad.inherit_tint = icon.inherit_tint;
                if (!icon.inherit_tint) rich_quad.tint = api.white;
                try draw.owned.appendRich(engine.a, .{
                    .atlas = 0,
                    .mode = part.mode,
                    .src = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
                    .dst = .{
                        .x = x.* + icon.bearing[0] * paint.size,
                        .y = draw.y - iconTop(icon, face.cap_height) * paint.size,
                        .w = icon.width * paint.size,
                        .h = icon.height * paint.size,
                    },
                }, rich_quad);
                const advance = icon.advance * paint.size;
                try engine.emitLink(draw, paint.attrs.link, x.*, advance);
                x.* += advance;
                return;
            }
        }
        const inverse_scale = 1 / draw.scale;
        const plain_raster_to_canvas = if (part.mode == .sdf) draw.size / font.sdf_px else inverse_scale;
        const raster_size = if (part.mode == .sdf) font.sdf_px * 64 else draw.raster_size;
        const cp_start = if (part.start == part.end) engine.cps.items.len else part.start;
        const glyphs_to_emit = engine.shaped.items[part.glyph_begin..part.glyph_end];
        if (!attributed and !part.space) {
            try draw.owned.quads.ensureUnusedCapacity(engine.a, glyphs_to_emit.len);
            try draw.owned.pins.ensureUnusedCapacity(engine.a, glyphs_to_emit.len);
        }
        for (glyphs_to_emit) |shaped| {
            const cp = cp_start + shaped.cluster;
            const paint = if (attributed) engine.paintAt(draw.size, cp) else {};
            const size = if (attributed) paint.size else draw.size;
            const advance = shaped.advance * size;
            if (shaped.visible) {
                const bold = if (attributed) paint.bold and !face.real_bold and face.embolden == 0 else false;
                const key = glyphKey(attributed, part, shaped.id, raster_size, paint, bold);
                if (attributed or part.space) {
                    try draw.owned.quads.ensureUnusedCapacity(engine.a, 1);
                    try draw.owned.pins.ensureUnusedCapacity(engine.a, 1);
                }
                if (attributed) try draw.owned.rich_quads.ensureUnusedCapacity(engine.a, 1);
                const pinned = engine.atlas.pinHit(key) orelse blk: {
                    // The first miss of a layout batches the layout's missing glyphs across worker threads.
                    if (!engine.ahead_tried and engine.atlas.missing(key)) {
                        engine.ahead_tried = true;
                        engine.rasterAhead(attributed, draw);
                    }
                    break :blk try engine.atlas.pinMiss(key, face);
                };
                if (pinned) |id| {
                    const entry = engine.atlas.placed(id);
                    const src = entry.src;
                    const raster_to_canvas = if (attributed and part.mode == .sdf) size / font.sdf_px else plain_raster_to_canvas;
                    const dst: api.Rect = .{
                        .x = x.* + shaped.x_offset * size + @as(f32, @floatFromInt(entry.left)) * raster_to_canvas,
                        .y = draw.y - shaped.y_offset * size - @as(f32, @floatFromInt(entry.top)) * raster_to_canvas,
                        .w = src.w * raster_to_canvas,
                        .h = src.h * raster_to_canvas,
                    };
                    draw.owned.pins.appendAssumeCapacity(id);
                    draw.owned.quads.appendAssumeCapacity(.{
                        .atlas = entry.page,
                        .mode = part.mode,
                        .src = src,
                        .dst = dst,
                    });
                    if (attributed) {
                        var q = paint.quad(cp, draw.y);
                        if (bold and part.mode == .sdf) q.bold = font.synthetic_bold;
                        if (paint.italic and !face.real_italic and !face.slanted) q.slant = 13933.0 / 65536.0;
                        draw.owned.rich_quads.appendAssumeCapacity(q);
                    }
                }
            }
            if (attributed) {
                try engine.emitLink(draw, paint.attrs.link, x.*, advance);
                if (advance > 0) {
                    if (paint.attrs.underline) try engine.emitRule(draw, paint, cp, part.mode, .underline, x.*, advance, 0.1);
                    if (paint.attrs.strike) try engine.emitRule(draw, paint, cp, part.mode, .strike, x.*, advance, -0.3);
                }
            }
            x.* += advance;
        }
    }

    fn emitRule(engine: *Engine, draw: Draw, paint: Paint, cp: usize, mode: api.GlyphMode, kind: api.GlyphKind, x: f32, width: f32, offset: f32) api.Error!void {
        var rich_quad = paint.quad(cp, draw.y);
        rich_quad.kind = kind;
        try draw.owned.appendRich(engine.a, .{
            .atlas = 0,
            .mode = mode,
            .src = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
            .dst = .{ .x = x, .y = draw.y + offset * paint.size, .w = width, .h = 0.05 * paint.size },
        }, rich_quad);
    }

    const LayoutNeeds = struct {
        lines: usize,
        quads: usize = 0,
        pins: usize = 0,
        rich_quads: usize = 0,
        links: usize = 0,

        fn addPart(needs: *LayoutNeeds, engine: *const Engine, size: f32, rich_text: bool, part: Part) void {
            if (part.icon != null) {
                needs.quads += 1;
                if (engine.paintAt(size, part.start).attrs.link != 0) needs.links += 1;
                return;
            }
            const part_glyphs = engine.shaped.items[part.glyph_begin..part.glyph_end];
            if (!rich_text) {
                needs.quads += part_glyphs.len;
                needs.pins += part_glyphs.len;
                return;
            }
            const start = if (part.start == part.end) engine.cps.items.len else part.start;
            for (part_glyphs) |glyph| {
                const paint = engine.paintAt(size, start + glyph.cluster);
                if (glyph.visible) {
                    needs.quads += 1;
                    needs.pins += 1;
                }
                if (glyph.advance > 0) {
                    if (paint.attrs.link != 0) needs.links += 1;
                    if (paint.attrs.underline) needs.quads += 1;
                    if (paint.attrs.strike) needs.quads += 1;
                }
            }
        }

        fn ensureCapacity(needs: LayoutNeeds, owned: *OwnedLayout, a: Allocator) Allocator.Error!void {
            try owned.lines.ensureTotalCapacityPrecise(a, needs.lines);
            try owned.quads.ensureTotalCapacityPrecise(a, needs.quads);
            try owned.pins.ensureTotalCapacityPrecise(a, needs.pins);
            try owned.rich_quads.ensureTotalCapacityPrecise(a, needs.rich_quads);
            try owned.links.ensureTotalCapacityPrecise(a, needs.links);
        }

        fn waste(needs: LayoutNeeds, owned: OwnedLayout) ?usize {
            if (owned.lines.capacity < needs.lines or owned.quads.capacity < needs.quads or
                owned.pins.capacity < needs.pins or owned.rich_quads.capacity < needs.rich_quads or
                owned.links.capacity < needs.links) return null;
            return (owned.lines.capacity - needs.lines) * @sizeOf(api.Line) +
                (owned.quads.capacity - needs.quads) * @sizeOf(api.Glyph) +
                (owned.pins.capacity - needs.pins) * @sizeOf(glyph_atlas.Id) +
                (owned.rich_quads.capacity - needs.rich_quads) * @sizeOf(api.RichGlyph) +
                (owned.links.capacity - needs.links) * @sizeOf(api.LinkCell);
        }
    };

    fn layoutNeeds(engine: *const Engine, size: f32, rich_text: bool) LayoutNeeds {
        var needs: LayoutNeeds = .{ .lines = engine.lines.items.len };
        for (engine.lines.items) |line| {
            for (engine.parts.items[line.start..line.end]) |part| needs.addPart(engine, size, rich_text, part);
            if (line.shortened) |part| needs.addPart(engine, size, rich_text, part);
            if (line.ellipsis) |part| needs.addPart(engine, size, rich_text, part);
        }
        if (rich_text) needs.rich_quads = needs.quads;
        return needs;
    }

    fn takeBest(engine: *Engine, head: *?u16, needs: LayoutNeeds, allow_growth: bool) ?u16 {
        var cursor = head;
        var best: ?*?u16 = null;
        var least: usize = std.math.maxInt(usize);
        while (cursor.*) |index| {
            const owned = &engine.layouts.items[index];
            if (needs.waste(owned.*)) |waste| {
                if (best == null or waste < least) {
                    best = cursor;
                    least = waste;
                }
                if (waste == 0) break;
            }
            cursor = &owned.free_next;
        }
        const link = best orelse if (allow_growth) head else return null;
        const index = link.* orelse return null;
        link.* = engine.layouts.items[index].free_next;
        return index;
    }

    fn selectClass(engine: *const Engine, req: *const api.Request, glyphs_count: usize, needs: LayoutNeeds) ?usize {
        const selection = req.reserve_layout orelse if (req.use_reserved_layout)
            api.ReserveLayout{ .storage_bytes = 0 }
        else
            return null;
        const classes = engine.reserve_classes.items;
        if (selection == .class) return if (selection.class < classes.len) selection.class else null;

        var largest: usize = 0;
        for (classes) |class| largest = @max(largest, class.limits.max_text_bytes);
        const hint = @min(selection.storage_bytes, largest);
        const text_bytes = @max(hint, req.text.len);
        var smallest: ?usize = null;
        var spare: ?usize = null;
        for (classes, 0..) |class, i| {
            const limits = class.limits;
            const bound = limits.max_text_bytes;
            if (bound < hint) continue;
            if (bound >= text_bytes and glyphs_count <= limits.max_glyphs and
                needs.lines <= (limits.max_lines orelse 0) and fitsAttributes(limits, req.rich))
            {
                if (smallest == null or bound < classes[smallest.?].limits.max_text_bytes) smallest = i;
            } else if (class.first_slot) |slot| {
                // Reserve grows slots in index order. The first slot has the largest capacity,
                // and checking it even when live keeps class selection independent of exhaustion.
                if ((spare == null or bound < classes[spare.?].limits.max_text_bytes) and
                    needs.waste(engine.layouts.items[slot]) != null) spare = i;
            }
        }
        return smallest orelse spare;
    }

    fn fitsAttributes(limits: LayoutClass, attrs: ?api.Attributes) bool {
        const rich_attrs = attrs orelse return true;
        return rich_attrs.styles.len <= (limits.max_rich_styles orelse return false) and
            rich_attrs.objects.len <= limits.max_objects.?;
    }

    fn acquire(engine: *Engine, class: ?usize, needs: LayoutNeeds) api.Error!api.LayoutId {
        const index = (if (class) |i| engine.takeBest(&engine.reserve_classes.items[i].head, needs, false) else null) orelse
            engine.takeBest(&engine.free_layout, needs, true) orelse blk: {
            const index = std.math.cast(u16, engine.layouts.items.len) orelse return error.OutOfMemory;
            try engine.layouts.append(engine.a, .{});
            break :blk index;
        };
        const owned = &engine.layouts.items[index];
        owned.quads.clearRetainingCapacity();
        owned.rich_quads.clearRetainingCapacity();
        owned.lines.clearRetainingCapacity();
        owned.links.clearRetainingCapacity();
        owned.in_use = true;
        return @fromBackingInt(@as(u32, @bitCast(LayoutHandle{ .index = index, .generation = owned.generation })));
    }

    fn ownedLayout(engine: *const Engine, id: api.LayoutId) ?*OwnedLayout {
        const handle: LayoutHandle = @bitCast(@backingInt(id));
        if (handle.index >= engine.layouts.items.len) return null;
        const owned = &engine.layouts.items[handle.index];
        return if (owned.in_use and owned.generation == handle.generation) owned else null;
    }

    /// Whether a live handle uses a slot from a reserved class.
    pub fn isReserved(engine: *const Engine, id: api.LayoutId) bool {
        const owned = engine.ownedLayout(id) orelse return false;
        return owned.reserve_class != null;
    }

    pub fn glyphs(engine: *const Engine, id: api.LayoutId) []const api.Glyph {
        const owned = engine.ownedLayout(id) orelse return &.{};
        return owned.quads.items;
    }

    pub fn richGlyphs(engine: *const Engine, id: api.LayoutId) []const api.RichGlyph {
        const owned = engine.ownedLayout(id) orelse return &.{};
        return owned.rich_quads.items;
    }

    pub fn release(engine: *Engine, id: api.LayoutId) void {
        const owned = engine.ownedLayout(id) orelse return;
        engine.recycleLayout(id, owned, true);
    }

    fn recycleLayout(engine: *Engine, id: api.LayoutId, owned: *OwnedLayout, defer_unpin: bool) void {
        for (owned.pins.items) |pin| {
            if (defer_unpin) engine.atlas.deferRelease(pin) else engine.atlas.release(pin);
        }
        owned.pins.clearRetainingCapacity();
        owned.in_use = false;
        owned.generation +%= 1;
        if (owned.generation == 0) owned.generation = 1;
        const head = if (owned.reserve_class) |i| &engine.reserve_classes.items[i].head else &engine.free_layout;
        owned.free_next = head.*;
        const handle: LayoutHandle = @bitCast(@backingInt(id));
        head.* = handle.index;
    }

    /// Use when released quads can be discarded and no upload snapshot is needed.
    pub fn flushReleases(engine: *Engine) void {
        engine.atlas.flushReleases();
    }

    pub fn takeUploads(engine: *Engine) []const api.Upload {
        engine.atlas.retireBaked();
        engine.flushReleases();
        return engine.atlas.takeUploads();
    }

    pub fn atlasInfo(engine: *const Engine, page: u16) api.AtlasInfo {
        return .{ .w = engine.atlas.size, .h = engine.atlas.size, .mode = engine.atlas.pageMode(page) };
    }

    pub const vtable: api.Engine.VTable = .{
        .style = VTable.style,
        .layout = VTable.layout,
        .glyphs = VTable.glyphs,
        .richGlyphs = VTable.richGlyphs,
        .lines = VTable.lines,
        .linkCells = VTable.linkCells,
        .caretStops = VTable.caretStops,
        .release = VTable.release,
        .atlasInfo = VTable.atlasInfo,
        .takeUploads = VTable.takeUploads,
    };

    const VTable = struct {
        fn cast(ptr: *anyopaque) *Engine {
            return @ptrCast(@alignCast(ptr));
        }
        fn style(ptr: *anyopaque, name: []const u8) api.Error!api.StyleId {
            return cast(ptr).fonts.resolveStyle(name);
        }
        fn layout(ptr: *anyopaque, req: *const api.Request) api.Error!api.Layout {
            return cast(ptr).layout(req);
        }
        fn glyphs(ptr: *anyopaque, id: api.LayoutId) []const api.Glyph {
            return cast(ptr).glyphs(id);
        }
        fn richGlyphs(ptr: *anyopaque, id: api.LayoutId) []const api.RichGlyph {
            return cast(ptr).richGlyphs(id);
        }
        fn lines(ptr: *anyopaque, id: api.LayoutId) []const api.Line {
            const owned = cast(ptr).ownedLayout(id) orelse return &.{};
            return owned.lines.items;
        }
        fn linkCells(ptr: *anyopaque, id: api.LayoutId) []const api.LinkCell {
            const owned = cast(ptr).ownedLayout(id) orelse return &.{};
            return owned.links.items;
        }
        fn caretStops(ptr: *anyopaque, req: *const api.Request, out: []api.caret.Stop) api.Error![]const api.caret.Stop {
            return cast(ptr).caretStops(req, out);
        }
        fn release(ptr: *anyopaque, id: api.LayoutId) void {
            cast(ptr).release(id);
        }
        fn atlasInfo(ptr: *anyopaque, page: u16) api.AtlasInfo {
            return cast(ptr).atlasInfo(page);
        }
        fn takeUploads(ptr: *anyopaque) []const api.Upload {
            return cast(ptr).takeUploads();
        }
    };
};

/// The atlas key of one shaped glyph. `raster_size` is the part's raster size (a constant for SDF parts).
fn glyphKey(comptime attributed: bool, part: Part, id: u32, raster_size: u22, paint: if (attributed) Paint else void, bold: bool) glyph_atlas.Key {
    return .{
        .face = part.props.face,
        .glyph = id,
        .mode = @intCast(@backingInt(part.mode)),
        .size = if (attributed and part.mode == .bitmap and paint.raster_size != 0) paint.raster_size else raster_size,
        .embolden = bold and part.mode == .bitmap,
    };
}

/// Missing glyphs gathered for one batch, each key once.
const KeySink = struct {
    tasks: std.ArrayList(raster_pool.Task) = .empty,
    seen: std.AutoHashMapUnmanaged(glyph_atlas.Key, void) = .empty,
    /// Prewarm skips the missing-glyph box of characters no font covers.
    skip_notdef: bool = false,

    fn clear(sink: *KeySink) void {
        sink.tasks.clearRetainingCapacity();
        sink.seen.clearRetainingCapacity();
    }

    fn deinit(sink: *KeySink, a: Allocator) void {
        sink.tasks.deinit(a);
        sink.seen.deinit(a);
    }
};

fn decodeAt(text: []const u8, offset: usize) struct { cp: u32, len: usize } {
    const len = std.unicode.utf8ByteSequenceLength(text[offset]) catch 0;
    const cp = if (len != 0 and offset + len <= text.len) std.unicode.utf8Decode(text[offset..][0..len]) catch null else null;
    return .{ .cp = cp orelse 0xfffd, .len = if (cp != null) len else 1 };
}

fn isBreak(mark: u8) bool {
    return mark == c.LINEBREAK_ALLOWBREAK or mark == c.LINEBREAK_MUSTBREAK;
}

fn sizeClass(mode: api.GlyphMode, size: f32) u32 {
    return if (mode == .bitmap) @intFromFloat(@round(size * 64)) else 0;
}

fn pixelSize(mode: api.GlyphMode, size: f32, scale: f32) api.Error!u22 {
    if (mode == .sdf) return font.sdf_px * 64;
    const px = @max(64, @round(size * scale * 64));
    if (!std.math.isFinite(px) or px > 32767 * 64) return error.OutOfMemory;
    return @intFromFloat(px);
}

fn iconTop(icon: api.Icon, cap_height: f32) f32 {
    return icon.bearing[1] + switch (icon.align_to) {
        .baseline => icon.height,
        .center => (icon.height + cap_height) / 2,
        .cap => cap_height,
    };
}

fn isSpace(cp: u32) bool {
    return switch (cp) {
        '\t', ' ', 0xa0, 0x1680, 0x2000...0x200a, 0x202f, 0x205f, 0x3000 => true,
        else => false,
    };
}

fn hardBreak(cp: u32) bool {
    return switch (cp) {
        '\r', '\n', 0x0b, 0x0c, 0x85, 0x2028, 0x2029 => true,
        else => false,
    };
}

fn firstStrongDirection(cps: []const u32) ?Direction {
    for (cps) |cp| {
        if (cp <= 0x7f) {
            if (std.ascii.isAlphabetic(@intCast(cp))) return .ltr;
            continue;
        }
        switch (c.hb_unicode_general_category(c.hb_unicode_funcs_get_default(), cp)) {
            c.HB_UNICODE_GENERAL_CATEGORY_LOWERCASE_LETTER,
            c.HB_UNICODE_GENERAL_CATEGORY_UPPERCASE_LETTER,
            c.HB_UNICODE_GENERAL_CATEGORY_TITLECASE_LETTER,
            c.HB_UNICODE_GENERAL_CATEGORY_MODIFIER_LETTER,
            c.HB_UNICODE_GENERAL_CATEGORY_OTHER_LETTER,
            c.HB_UNICODE_GENERAL_CATEGORY_LETTER_NUMBER,
            => if (shape.script(cp)) |scr| return shape.directionFor(scr),
            else => {},
        }
    }
    return null;
}

fn hasDigits(cps: []const u32) bool {
    for (cps) |cp| {
        if (c.hb_unicode_general_category(c.hb_unicode_funcs_get_default(), cp) == c.HB_UNICODE_GENERAL_CATEGORY_DECIMAL_NUMBER) return true;
    }
    return false;
}

fn firstScript(cps: []const u32) ?shape.Script {
    for (cps) |cp| {
        if (shape.script(cp)) |script| return script;
    }
    return null;
}

test {
    _ = providers;
    _ = @import("tests.zig");
    _ = @import("rich_tests.zig");
    _ = @import("glyph_tests.zig");
}
