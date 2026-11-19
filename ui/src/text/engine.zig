const std = @import("std");
const c = @import("text_native");
const font = @import("fonts.zig");
const shape = @import("shape.zig");
const glyph_atlas = @import("atlas.zig");
const providers = @import("provider.zig");
const Allocator = std.mem.Allocator;

pub const api = @import("gk_ui_text_api");
pub const AtlasConfig = glyph_atlas.Config;
pub const Direction = shape.Direction;
pub const Style = font.Style;
pub const FontAsset = font.Asset;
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
};

pub const Stats = struct {
    shaped_hits: usize,
    shaped_misses: usize,
    atlas_bytes: usize,
    evictions: usize,
};

const OwnedLayout = struct {
    quads: std.ArrayList(api.Glyph) = .empty,
    pins: std.ArrayList(glyph_atlas.Id) = .empty,
    free_next: ?u16 = null,
    generation: u16 = 1,
    in_use: bool = true,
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
    spec: *const font.Resolved,
    size: f32,
    primary: font.FaceId,
    hb_language: c.hb_language_t,
    max_width: f32,
    wrap: bool,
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
    breaks: std.ArrayList(u8) = .empty,
    graphemes: std.ArrayList(u8) = .empty,
    shaped: std.ArrayList(shape.Glyph) = .empty,
    parts: std.ArrayList(Part) = .empty,
    lines: std.ArrayList(Line) = .empty,
    layouts: std.ArrayList(OwnedLayout) = .empty,
    free_layout: ?u16 = null,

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
        };
    }

    pub fn deinit(engine: *Engine) void {
        for (engine.layouts.items) |*owned| {
            owned.quads.deinit(engine.a);
            owned.pins.deinit(engine.a);
        }
        engine.layouts.deinit(engine.a);
        engine.cps.deinit(engine.a);
        engine.breaks.deinit(engine.a);
        engine.graphemes.deinit(engine.a);
        engine.shaped.deinit(engine.a);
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

    pub fn styleSpec(engine: *const Engine, style: api.StyleId) ?Style {
        if (style >= engine.fonts.styles.items.len) return null;
        return engine.fonts.styles.items[style].style;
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
        };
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
        for (strings) |value| {
            const result = engine.layout(&.{
                .style = style,
                .text = value,
                .max_width = opts.max_width,
                .max_lines = opts.max_lines,
                .wrap = opts.wrap,
                .scale = opts.scale,
                .lang = opts.lang,
            }) catch |err| switch (err) {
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

    pub fn layout(engine: *Engine, req: *const api.Request) api.Error!api.Layout {
        if (req.style >= engine.fonts.styles.items.len) return error.UnknownStyle;
        if (!font.positive(req.scale) or !font.positive(req.line_height) or
            (req.max_width != null and std.math.isNan(req.max_width.?))) return error.FontLoad;
        const spec = &engine.fonts.styles.items[req.style];
        const size = spec.style.size * engine.text_scale;
        if (!font.positive(size) or size > 16384) return error.FontLoad;
        const primary = try engine.fonts.first(spec.style);
        const face = engine.fonts.faces.items[primary];
        const baseline = face.baseline * size;
        const line_height = @max(face.height, 0.01) * size * req.line_height;
        if (!font.positive(line_height)) return error.FontLoad;
        const pixel_size = if (spec.style.mode == .sdf) font.sdf_px * 64 else @max(64, @round(size * req.scale * 64));
        if (!std.math.isFinite(pixel_size) or pixel_size > (32767 * 64)) return error.OutOfMemory;

        var lang_buf: [128]u8 = undefined;
        const lang = if (req.lang.len == 0) engine.language else req.lang;
        if (lang.len >= lang_buf.len) return error.FontLoad;
        for (lang, lang_buf[0..lang.len]) |ch, *dest| dest.* = std.ascii.toLower(ch);
        lang_buf[lang.len] = 0;
        const ctx: Context = .{
            .style = req.style,
            .spec = spec,
            .size = size,
            .primary = primary,
            .hb_language = c.hb_language_from_string(&lang_buf, -1),
            .max_width = @max(0, req.max_width orelse std.math.inf(f32)),
            .wrap = req.wrap == .word and req.max_width != null,
        };

        try engine.analyze(req.text, lang_buf[0..lang.len :0], ctx);
        const truncated = req.max_lines != 0 and engine.lines.items.len > req.max_lines;
        if (truncated) {
            engine.lines.shrinkRetainingCapacity(req.max_lines);
            try engine.ellipsize(ctx, &engine.lines.items[req.max_lines - 1]);
        }

        var width: f32 = 0;
        for (engine.lines.items) |line| width = @max(width, line.w);
        const id = try engine.acquire();
        const owned = engine.ownedLayout(id).?;
        errdefer engine.recycleLayout(id, owned, false);
        const raster_to_canvas = if (spec.style.mode == .sdf) size / font.sdf_px else 1 / req.scale;
        for (engine.lines.items, 0..) |line, i| {
            const available = if (std.math.isFinite(ctx.max_width)) ctx.max_width else width;
            const inset = @max(0, available - line.w);
            var x: f32 = switch (req.halign) {
                .start => if (line.dir == .ltr) 0 else inset,
                .center => inset / 2,
                .end => if (line.dir == .ltr) inset else 0,
            };
            const y = baseline + @as(f32, @floatFromInt(i)) * line_height;
            const draw: Draw = .{
                .owned = owned,
                .mode = spec.style.mode,
                .raster_size = @intFromFloat(pixel_size),
                .raster_to_canvas = raster_to_canvas,
                .size = size,
                .y = y,
            };
            if (line.content_dir == .rtl) {
                if (line.ellipsis) |part| try engine.emitPart(draw, part, &x);
                if (line.shortened) |part| try engine.emitPart(draw, part, &x);
                var n = line.end;
                while (n > line.start) {
                    n -= 1;
                    try engine.emitPart(draw, engine.parts.items[n], &x);
                }
            } else {
                for (engine.parts.items[line.start..line.end]) |part| try engine.emitPart(draw, part, &x);
                if (line.shortened) |part| try engine.emitPart(draw, part, &x);
                if (line.ellipsis) |part| try engine.emitPart(draw, part, &x);
            }
        }
        return .{ .id = id, .metrics = .{
            .w = width,
            .h = @as(f32, @floatFromInt(engine.lines.items.len)) * line_height,
            .baseline = if (engine.lines.items.len == 0) 0 else baseline,
            .lines = @intCast(engine.lines.items.len),
            .truncated = truncated,
        } };
    }

    fn analyze(engine: *Engine, text: []const u8, language: [:0]const u8, ctx: Context) api.Error!void {
        engine.parts.clearRetainingCapacity();
        engine.lines.clearRetainingCapacity();
        engine.shaped.clearRetainingCapacity();
        engine.cps.clearRetainingCapacity();
        if (text.len == 0) return;
        if (text.len > std.math.maxInt(c_int)) return error.OutOfMemory;
        try engine.cps.ensureTotalCapacity(engine.a, text.len);
        var offset: usize = 0;
        while (offset < text.len) {
            const len = std.unicode.utf8ByteSequenceLength(text[offset]) catch 0;
            const cp = if (len != 0 and offset + len <= text.len) std.unicode.utf8Decode(text[offset..][0..len]) catch null else null;
            engine.cps.appendAssumeCapacity(cp orelse 0xfffd);
            offset += if (cp != null) len else 1;
        }

        const cps = engine.cps.items;
        try engine.breaks.resize(engine.a, cps.len);
        try engine.graphemes.resize(engine.a, cps.len);
        c.set_linebreaks_utf32(cps.ptr, cps.len, language.ptr, engine.breaks.items.ptr);
        c.set_graphemebreaks_utf32(cps.ptr, cps.len, language.ptr, engine.graphemes.items.ptr);

        var begin: usize = 0;
        while (true) {
            var end = begin;
            while (end < cps.len and !hardBreak(cps[end])) : (end += 1) {}
            try engine.paragraph(ctx, begin, end);
            if (end == cps.len) break;
            begin = end + 1;
            if (cps[end] == '\r' and begin < cps.len and cps[begin] == '\n') begin += 1;
        }
    }

    fn paragraph(engine: *Engine, ctx: Context, begin: usize, end: usize) api.Error!void {
        const cps = engine.cps.items;
        const paragraph_cps = cps[begin..end];
        const leading = firstScript(paragraph_cps);
        const strong = firstStrongDirection(paragraph_cps);
        const dir = strong orelse engine.direction;
        // A neutral numeric string follows the interface alignment while digits retain reading order.
        const content_dir: Direction = if (strong == null and dir == .rtl and hasDigits(paragraph_cps)) .ltr else dir;
        var current_script: shape.Script = leading orelse c.HB_SCRIPT_COMMON;
        const first_part = engine.parts.items.len;
        var part_start = begin;
        var part_face = ctx.primary;
        var part_script = current_script;
        var part_space = false;
        var cursor = begin;
        while (cursor < end) {
            var after = cursor + 1;
            while (after < end and engine.graphemes.items[after - 1] != c.GRAPHEMEBREAK_BREAK) : (after += 1) {}
            const cluster = cps[cursor..after];
            if (firstScript(cluster)) |scr| current_script = scr;
            const face = try engine.fonts.select(ctx.style, ctx.primary, cluster, ctx.hb_language);
            const space = cluster.len == 1 and isSpace(cluster[0]);
            if (cursor != begin and (engine.breakAfter(cursor) or part_face != face or part_script != current_script or part_space != space)) {
                try engine.parts.append(engine.a, try engine.makePart(ctx, part_face, part_script, content_dir, part_start, cursor, part_space, cps[part_start..cursor]));
                part_start = cursor;
            }
            part_face = face;
            part_script = current_script;
            part_space = space;
            cursor = after;
        }
        if (part_start < end) {
            try engine.parts.append(engine.a, try engine.makePart(ctx, part_face, part_script, content_dir, part_start, end, part_space, cps[part_start..end]));
        }
        try engine.wrap(ctx, dir, content_dir, first_part, engine.parts.items.len);
    }

    fn makePart(engine: *Engine, ctx: Context, face: font.FaceId, script: shape.Script, dir: Direction, start: usize, end: usize, space: bool, cps: []const u32) api.Error!Part {
        const props: shape.Properties = .{
            .face = face,
            .script = script,
            .dir = dir,
            .language = ctx.hb_language,
            .size_class = @intFromFloat(@round(ctx.size * 64)),
            .features = ctx.spec.features,
        };
        const result = try engine.words.get(&engine.fonts.faces.items[face], props, cps);
        const first = engine.shaped.items.len;
        try engine.shaped.appendSlice(engine.a, result.glyphs);
        return .{
            .start = start,
            .end = end,
            .glyph_begin = first,
            .glyph_end = engine.shaped.items.len,
            .width = result.width * ctx.size,
            .space = space,
            .props = props,
        };
    }

    fn breakAfter(engine: *const Engine, offset: usize) bool {
        const mark = engine.breaks.items[offset - 1];
        return mark == c.LINEBREAK_ALLOWBREAK or mark == c.LINEBREAK_MUSTBREAK;
    }

    fn wrap(engine: *Engine, ctx: Context, dir: Direction, content_dir: Direction, start: usize, end: usize) api.Error!void {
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
                if (cursor == end or engine.breakAfter(part.end)) break;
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
        const face = try engine.fonts.select(ctx.style, ctx.primary, &dots, ctx.hb_language);
        const mark = try engine.makePart(ctx, face, c.HB_SCRIPT_COMMON, line.content_dir, 0, 0, false, &dots);
        if (mark.width > ctx.max_width) {
            line.end = line.start;
            line.w = 0;
            return;
        }
        while (line.end > line.start and line.w + mark.width > ctx.max_width) {
            line.end -= 1;
            const last = engine.parts.items[line.end];
            line.w -= last.width;
            if (last.space or line.w + mark.width > ctx.max_width) continue;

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
                measure -= glyph.advance * ctx.size;
            }
            while (cut > last.start) {
                if (engine.graphemes.items[cut - 1] == c.GRAPHEMEBREAK_BREAK) {
                    const old_end = engine.shaped.items.len;
                    const part = try engine.makePart(ctx, last.props.face, last.props.script, line.content_dir, last.start, cut, false, engine.cps.items[last.start..cut]);
                    if (line.w + part.width + mark.width <= ctx.max_width) {
                        line.shortened = part;
                        line.w += part.width;
                        break;
                    }
                    engine.shaped.shrinkRetainingCapacity(old_end);
                }
                cut -= 1;
            }
        }
        while (line.end > line.start and line.shortened == null and engine.parts.items[line.end - 1].space) {
            line.end -= 1;
            line.w -= engine.parts.items[line.end].width;
        }
        line.ellipsis = mark;
        line.w = @max(0, line.w) + mark.width;
    }

    const Draw = struct {
        owned: *OwnedLayout,
        mode: api.GlyphMode,
        raster_size: u31,
        raster_to_canvas: f32,
        size: f32,
        y: f32,
    };

    fn emitPart(engine: *Engine, draw: Draw, part: Part, x: *f32) api.Error!void {
        for (engine.shaped.items[part.glyph_begin..part.glyph_end]) |shaped| {
            if (shaped.visible) {
                const key: glyph_atlas.Key = .{
                    .face = part.props.face,
                    .glyph = shaped.id,
                    .mode = @intCast(@backingInt(draw.mode)),
                    .size = draw.raster_size,
                };
                try draw.owned.quads.ensureUnusedCapacity(engine.a, 1);
                try draw.owned.pins.ensureUnusedCapacity(engine.a, 1);
                if (try engine.atlas.pin(key, &engine.fonts.faces.items[part.props.face])) |id| {
                    const entry = engine.atlas.entries.items[id];
                    const src = entry.source();
                    draw.owned.pins.appendAssumeCapacity(id);
                    draw.owned.quads.appendAssumeCapacity(.{
                        .atlas = entry.page,
                        .mode = draw.mode,
                        .src = src,
                        .dst = .{
                            .x = x.* + shaped.x_offset * draw.size + @as(f32, @floatFromInt(entry.left)) * draw.raster_to_canvas,
                            .y = draw.y - shaped.y_offset * draw.size - @as(f32, @floatFromInt(entry.top)) * draw.raster_to_canvas,
                            .w = src.w * draw.raster_to_canvas,
                            .h = src.h * draw.raster_to_canvas,
                        },
                    });
                }
            }
            x.* += shaped.advance * draw.size;
        }
    }

    fn acquire(engine: *Engine) api.Error!api.LayoutId {
        const index = if (engine.free_layout) |index| index else blk: {
            const index = std.math.cast(u16, engine.layouts.items.len) orelse return error.OutOfMemory;
            try engine.layouts.append(engine.a, .{});
            break :blk index;
        };
        const owned = &engine.layouts.items[index];
        if (engine.free_layout != null) {
            engine.free_layout = owned.free_next;
        }
        owned.quads.clearRetainingCapacity();
        owned.in_use = true;
        return @fromBackingInt(@as(u32, @bitCast(LayoutHandle{ .index = index, .generation = owned.generation })));
    }

    fn ownedLayout(engine: *const Engine, id: api.LayoutId) ?*OwnedLayout {
        const handle: LayoutHandle = @bitCast(@backingInt(id));
        if (handle.index >= engine.layouts.items.len) return null;
        const owned = &engine.layouts.items[handle.index];
        return if (owned.in_use and owned.generation == handle.generation) owned else null;
    }

    pub fn glyphs(engine: *const Engine, id: api.LayoutId) []const api.Glyph {
        const owned = engine.ownedLayout(id) orelse return &.{};
        return owned.quads.items;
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
        owned.free_next = engine.free_layout;
        const handle: LayoutHandle = @bitCast(@backingInt(id));
        engine.free_layout = handle.index;
    }

    /// Use when released quads can be discarded and no upload snapshot is needed.
    pub fn flushReleases(engine: *Engine) void {
        engine.atlas.flushReleases();
    }

    pub fn takeUploads(engine: *Engine) []const api.Upload {
        engine.flushReleases();
        return engine.atlas.takeUploads();
    }

    pub fn atlasInfo(engine: *const Engine, page: u16) api.AtlasInfo {
        return .{ .w = engine.atlas.size, .h = engine.atlas.size, .mode = engine.atlas.pages[page].mode };
    }

    pub const vtable: api.Engine.VTable = .{
        .style = VTable.style,
        .layout = VTable.layout,
        .glyphs = VTable.glyphs,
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
}
