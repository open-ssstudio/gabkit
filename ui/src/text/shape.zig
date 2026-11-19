const std = @import("std");
const c = @import("text_native");
const api = @import("gk_ui_text_api");
const fonts = @import("fonts.zig");
const Allocator = std.mem.Allocator;

pub const Glyph = struct {
    id: u32,
    cluster: u32,
    advance: f32,
    x_offset: f32,
    y_offset: f32,
    visible: bool,
};

pub const Run = struct {
    glyphs: []const Glyph,
    width: f32,
};

pub const Script = c.hb_script_t;
pub const Direction = @import("gk_ui_text_api").Direction;

fn hbDirection(direction: Direction) c.hb_direction_t {
    return switch (direction) {
        .ltr => c.HB_DIRECTION_LTR,
        .rtl => c.HB_DIRECTION_RTL,
    };
}

pub fn script(cp: u32) ?Script {
    if (cp <= 0x7f) return if (std.ascii.isAlphabetic(@intCast(cp))) c.HB_SCRIPT_LATIN else null;
    const value = c.hb_unicode_script(c.hb_unicode_funcs_get_default(), cp);
    return switch (value) {
        c.HB_SCRIPT_COMMON, c.HB_SCRIPT_INHERITED, c.HB_SCRIPT_UNKNOWN => null,
        else => value,
    };
}

pub fn directionFor(value: Script) Direction {
    return if (c.hb_script_get_horizontal_direction(value) == c.HB_DIRECTION_RTL) .rtl else .ltr;
}

pub const Properties = struct {
    face: fonts.FaceId,
    script: Script,
    dir: Direction,
    language: c.hb_language_t,
    size_class: u32,
    features: []const c.hb_feature_t,
};

pub const Item = struct {
    paragraph: []const u32,
    offset: usize,
    style: api.StyleId,
};

// Keep exactly the surrounding codepoints HarfBuzz copies into its context buffers.
const ContextKey = struct {
    style: api.StyleId,
    before: [5]u32 = @splat(std.math.maxInt(u32)),
    after: [5]u32 = @splat(std.math.maxInt(u32)),

    fn init(item: Item, len: usize) ContextKey {
        var key: ContextKey = .{ .style = item.style };
        const before = item.paragraph[item.offset -| key.before.len..item.offset];
        const end = item.offset + len;
        const after = item.paragraph[end..@min(item.paragraph.len, end + key.after.len)];
        @memcpy(key.before[0..before.len], before);
        @memcpy(key.after[0..after.len], after);
        return key;
    }
};

const Entry = struct {
    valid: bool = false,
    face: fonts.FaceId = 0,
    script: Script = 0,
    dir: Direction = .ltr,
    lang: c.hb_language_t = null,
    size_class: u32 = 0,
    cps: std.ArrayList(u32) = .empty,
    features: std.ArrayList(c.hb_feature_t) = .empty,
    glyphs: std.ArrayList(Glyph) = .empty,
    width: f32 = 0,
    context: ?ContextKey = null,

    fn matches(entry: *const Entry, props: Properties, cps: []const u32, context: ?ContextKey) bool {
        return entry.valid and entry.face == props.face and entry.script == props.script and
            entry.dir == props.dir and entry.lang == props.language and entry.size_class == props.size_class and
            std.mem.eql(u32, entry.cps.items, cps) and std.meta.eql(entry.context, context) and
            std.mem.eql(u8, std.mem.sliceAsBytes(entry.features.items), std.mem.sliceAsBytes(props.features));
    }
};

const ways = 4;
const max_cached_codepoints = 128;
const max_cached_glyphs = 256;
const max_cached_features = 32;

pub const Cache = struct {
    a: Allocator,
    buffer: *c.hb_buffer_t,
    entries: []Entry,
    next: []u8,
    scratch: Entry = .{},
    hits: usize = 0,
    misses: usize = 0,

    pub fn init(a: Allocator, sets: usize) api.Error!Cache {
        if (sets == 0 or sets > 65536) return error.FontLoad;
        const entries = try a.alloc(Entry, sets * ways);
        errdefer a.free(entries);
        const next = try a.alloc(u8, sets);
        errdefer a.free(next);
        @memset(entries, .{});
        @memset(next, 0);
        const buffer = c.hb_buffer_create() orelse return error.OutOfMemory;
        errdefer c.hb_buffer_destroy(buffer);
        if (c.hb_buffer_allocation_successful(buffer) == 0) return error.OutOfMemory;
        return .{ .a = a, .buffer = buffer, .entries = entries, .next = next };
    }

    pub fn deinit(cache: *Cache) void {
        for (cache.entries) |*entry| cache.free(entry);
        cache.free(&cache.scratch);
        cache.a.free(cache.entries);
        cache.a.free(cache.next);
        c.hb_buffer_destroy(cache.buffer);
    }

    fn free(cache: *const Cache, entry: *Entry) void {
        entry.cps.deinit(cache.a);
        entry.features.deinit(cache.a);
        entry.glyphs.deinit(cache.a);
    }

    pub fn reserve(cache: *Cache, max_bytes: usize, max_glyphs: usize, max_features: usize) api.Error!void {
        const buffer_size = std.math.cast(c_uint, @max(max_bytes, max_glyphs)) orelse return error.OutOfMemory;
        if (c.hb_buffer_pre_allocate(cache.buffer, buffer_size) == 0) return error.OutOfMemory;
        try cache.scratch.glyphs.ensureTotalCapacityPrecise(cache.a, max_glyphs);
        for (cache.entries) |*entry| {
            try entry.cps.ensureTotalCapacityPrecise(cache.a, @min(max_bytes, max_cached_codepoints));
            try entry.features.ensureTotalCapacityPrecise(cache.a, @min(max_features, max_cached_features));
            try entry.glyphs.ensureTotalCapacityPrecise(cache.a, @min(max_glyphs, max_cached_glyphs));
        }
    }

    pub fn get(cache: *Cache, face: *const fonts.Face, props: Properties, cps: []const u32, item: ?Item) api.Error!Run {
        const context = if (item) |it| ContextKey.init(it, cps.len) else null;
        const can_cache = cps.len <= max_cached_codepoints and props.features.len <= max_cached_features;
        var destination = &cache.scratch;
        var cached_destination: ?*Entry = null;
        if (can_cache) {
            const Header = extern struct { language: usize, script: u32, size_and_direction: u32 };
            const header: Header = .{
                .language = @intFromPtr(props.language),
                .script = props.script,
                .size_and_direction = props.size_class << 1 | @backingInt(props.dir),
            };
            var hash = std.hash.Wyhash.init(props.face);
            hash.update(std.mem.asBytes(&header));
            if (props.features.len != 0) hash.update(std.mem.sliceAsBytes(props.features));
            hash.update(std.mem.sliceAsBytes(cps));
            if (context) |key| hash.update(std.mem.asBytes(&key));
            const set: usize = @intCast(hash.final() % cache.next.len);
            const entries = cache.entries[set * ways ..][0..ways];
            for (entries) |*entry| {
                if (entry.matches(props, cps, context)) {
                    cache.hits += 1;
                    return .{ .glyphs = entry.glyphs.items, .width = entry.width };
                }
            }
            cached_destination = &entries[cache.next[set]];
            cache.next[set] = (cache.next[set] + 1) % ways;
        }
        cache.misses += 1;

        c.hb_buffer_clear_contents(cache.buffer);
        c.hb_buffer_set_direction(cache.buffer, hbDirection(props.dir));
        c.hb_buffer_set_script(cache.buffer, props.script);
        c.hb_buffer_set_language(cache.buffer, props.language);
        const offset: u32 = if (item) |it| @intCast(it.offset) else 0;
        if (cps.len != 0) {
            const paragraph = if (item) |it| it.paragraph else cps;
            c.hb_buffer_add_utf32(cache.buffer, paragraph.ptr, @intCast(paragraph.len), offset, @intCast(cps.len));
            c.hb_shape(face.hb, cache.buffer, props.features.ptr, @intCast(props.features.len));
        }
        if (c.hb_buffer_allocation_successful(cache.buffer) == 0) return error.OutOfMemory;
        const count = c.hb_buffer_get_length(cache.buffer);
        if (count <= max_cached_glyphs) {
            if (cached_destination) |entry| {
                entry.valid = false;
                entry.face = props.face;
                entry.script = props.script;
                entry.dir = props.dir;
                entry.lang = props.language;
                entry.size_class = props.size_class;
                entry.context = context;
                try entry.cps.resize(cache.a, cps.len);
                @memcpy(entry.cps.items, cps);
                try entry.features.resize(cache.a, props.features.len);
                @memcpy(entry.features.items, props.features);
                destination = entry;
            }
        }

        try destination.glyphs.resize(cache.a, count);
        if (count == 0) {
            destination.width = 0;
            destination.valid = destination != &cache.scratch;
            return .{ .glyphs = &.{}, .width = 0 };
        }
        const infos = c.hb_buffer_get_glyph_infos(cache.buffer, null);
        const positions = c.hb_buffer_get_glyph_positions(cache.buffer, null);
        if (infos == null or positions == null) return error.OutOfMemory;
        var width: f32 = 0;
        const inverse_em = 1 / face.em;
        for (infos[0..count], positions[0..count], destination.glyphs.items) |info, pos, *glyph| {
            var extent: c.hb_glyph_extents_t = undefined;
            const extent_known = c.hb_font_get_glyph_extents(face.hb, info.codepoint, &extent) != 0;
            const advance = @as(f32, @floatFromInt(pos.x_advance)) * inverse_em;
            glyph.* = .{
                .id = info.codepoint,
                .cluster = info.cluster - offset,
                .advance = advance,
                .x_offset = @as(f32, @floatFromInt(pos.x_offset)) * inverse_em,
                .y_offset = @as(f32, @floatFromInt(pos.y_offset)) * inverse_em,
                .visible = !extent_known or (extent.width != 0 and extent.height != 0),
            };
            width += advance;
        }
        destination.width = width;
        destination.valid = destination != &cache.scratch;
        return .{ .glyphs = destination.glyphs.items, .width = width };
    }
};
