//! Baked glyph atlas v1 (`GKGA`): one locale's pre-rasterized glyphs and their atlas pages, read in place.
//! The format is documented in docs/formats/glyph-atlas.md. Readers never cast the bytes to a struct, so the blob
//! needs no particular alignment; page slices borrow the blob (zero copy).
const std = @import("std");
const api = @import("gk_ui_text_api");
const glyph_atlas = @import("atlas.zig");

pub const magic = "GKGA".*;
pub const version: u16 = 1;
pub const header_size = 64;
pub const face_size = 32;
pub const glyph_size = 32;
pub const page_align = 16;

pub const Flags = struct {
    /// Baked from a pseudo-locale catalog.
    pub const pseudo: u16 = 1;
    pub const known: u16 = 1;
};

pub const GlyphFlags = struct {
    pub const embolden: u8 = 1;
    /// The glyph rasterized to nothing (a blank outline); it has no page rectangle.
    pub const empty: u8 = 2;
    pub const known: u8 = 3;
};

/// Header field offsets.
pub const h = struct {
    pub const magic = 0;
    pub const version = 4;
    pub const flags = 6;
    pub const raster_hash = 8;
    pub const style_set_hash = 16;
    pub const locale_hash = 24;
    pub const page_size = 32;
    pub const page_count = 34;
    pub const face_count = 36;
    pub const glyph_count = 40;
    pub const faces_off = 44;
    pub const glyphs_off = 48;
    pub const pages_off = 52;
    pub const locale_off = 56;
    pub const reserved = 60;
};

/// Face record field offsets.
pub const f = struct {
    pub const content_hash = 0;
    pub const index = 8;
    pub const weight = 12;
    pub const width = 16;
    pub const italic = 20;
    pub const paint_synthesis = 21;
    pub const path_len = 22;
    pub const path_off = 24;
    pub const reserved = 28;
};

/// Glyph record field offsets.
pub const g = struct {
    pub const glyph = 0;
    pub const size = 4;
    pub const face = 8;
    pub const mode = 10;
    pub const flags = 11;
    pub const page = 12;
    pub const bin_x = 14;
    pub const bin_y = 16;
    pub const bin_w = 18;
    pub const bin_h = 20;
    pub const width = 22;
    pub const rows = 24;
    pub const left = 26;
    pub const top = 28;
    pub const reserved = 30;
};

pub const Face = struct {
    /// XxHash3-64 (seed 0) of the decompressed font file.
    content_hash: u64,
    index: u32,
    weight: f32,
    width: f32,
    italic: bool,
    paint_synthesis: bool,
    /// The font path at bake time, for diagnostics only.
    path: []const u8 = "",

    fn order(a: Face, b: Face) std.math.Order {
        inline for (.{ "content_hash", "index" }) |field| {
            const o = std.math.order(@field(a, field), @field(b, field));
            if (o != .eq) return o;
        }
        inline for (.{ "weight", "width" }) |field| {
            const o = std.math.order(@as(u32, @bitCast(@field(a, field))), @as(u32, @bitCast(@field(b, field))));
            if (o != .eq) return o;
        }
        const o = std.math.order(@intFromBool(a.italic), @intFromBool(b.italic));
        if (o != .eq) return o;
        return std.math.order(@intFromBool(a.paint_synthesis), @intFromBool(b.paint_synthesis));
    }

    pub fn lessThan(_: void, a: Face, b: Face) bool {
        return order(a, b) == .lt;
    }
};

pub const Glyph = struct {
    glyph: u32,
    /// Raster size in 26.6 (`sdf_px * 64` for SDF).
    size: u32,
    face: u16,
    mode: api.GlyphMode,
    embolden: bool = false,
    empty: bool = false,
    page: u16 = 0,
    /// Page rectangle in 8 x 8 texel tiles, padding included.
    bin_x: u16 = 0,
    bin_y: u16 = 0,
    bin_w: u16 = 0,
    bin_h: u16 = 0,
    /// Glyph bitmap size and bearing, as `atlas.Entry` holds them.
    width: u16 = 0,
    rows: u16 = 0,
    left: i16 = 0,
    top: i16 = 0,

    fn sortKey(glyph: Glyph) u128 {
        return (@as(u128, glyph.face) << 96) | (@as(u128, @backingInt(glyph.mode)) << 88) | (@as(u128, glyph.size) << 40) |
            (@as(u128, @intFromBool(glyph.embolden)) << 32) | glyph.glyph;
    }

    pub fn lessThan(_: void, a: Glyph, b: Glyph) bool {
        return a.sortKey() < b.sortKey();
    }
};

pub const Error = error{ Corrupt, UnsupportedVersion };

/// A validated blob. Every accessor reads in place.
pub const View = struct {
    bytes: []const u8,
    flags: u16,
    raster_hash: u64,
    style_set_hash: u64,
    locale_hash: u64,
    page_size: u16,
    page_count: u16,
    face_count: u32,
    glyph_count: u32,
    faces_off: u32,
    glyphs_off: u32,
    pages_off: u32,
    locale: []const u8,

    pub fn pseudo(view: View) bool {
        return view.flags & Flags.pseudo != 0;
    }

    pub fn face(view: View, i: u32) Face {
        const r = view.bytes[view.faces_off + i * face_size ..][0..face_size];
        const path_off = rd32(r, f.path_off);
        return .{
            .content_hash = rd64(r, f.content_hash),
            .index = rd32(r, f.index),
            .weight = @bitCast(rd32(r, f.weight)),
            .width = @bitCast(rd32(r, f.width)),
            .italic = r[f.italic] != 0,
            .paint_synthesis = r[f.paint_synthesis] != 0,
            .path = view.bytes[path_off..][0..rd16(r, f.path_len)],
        };
    }

    pub fn glyph(view: View, i: u32) Glyph {
        const r = view.bytes[view.glyphs_off + i * glyph_size ..][0..glyph_size];
        return .{
            .glyph = rd32(r, g.glyph),
            .size = rd32(r, g.size),
            .face = rd16(r, g.face),
            .mode = @fromBackingInt(r[g.mode]),
            .embolden = r[g.flags] & GlyphFlags.embolden != 0,
            .empty = r[g.flags] & GlyphFlags.empty != 0,
            .page = rd16(r, g.page),
            .bin_x = rd16(r, g.bin_x),
            .bin_y = rd16(r, g.bin_y),
            .bin_w = rd16(r, g.bin_w),
            .bin_h = rd16(r, g.bin_h),
            .width = rd16(r, g.width),
            .rows = rd16(r, g.rows),
            .left = @bitCast(rd16(r, g.left)),
            .top = @bitCast(rd16(r, g.top)),
        };
    }

    /// Page `i`: `page_size * page_size` R8 texels, row-major, borrowed from the blob.
    pub fn page(view: View, i: u16) []const u8 {
        const area = @as(usize, view.page_size) * view.page_size;
        return view.bytes[view.pages_off + @as(usize, i) * area ..][0..area];
    }

    /// The mode of page `i`: the mode of its glyphs (validated to agree), SDF for a page with none.
    pub fn pageMode(view: View, i: u16) api.GlyphMode {
        for (0..view.glyph_count) |n| {
            const r = view.bytes[view.glyphs_off + n * glyph_size ..][0..glyph_size];
            if (r[g.flags] & GlyphFlags.empty == 0 and rd16(r, g.page) == i) return @fromBackingInt(r[g.mode]);
        }
        return .sdf;
    }
};

/// Validate every field once: magic, version, flags, sizes, offsets, string ranges, glyph order, rectangles and
/// page modes. A corrupt or truncated blob is an error, never undefined behaviour. The raster hash and page size are
/// left to the loader, which reports them as their own statuses.
pub fn parse(bytes: []const u8) Error!View {
    if (bytes.len < header_size) return error.Corrupt;
    if (!std.mem.eql(u8, bytes[0..4], &magic)) return error.Corrupt;
    if (rd16(bytes, h.version) != version) return error.UnsupportedVersion;
    const flags = rd16(bytes, h.flags);
    if (flags & ~Flags.known != 0 or rd32(bytes, h.reserved) != 0) return error.Corrupt;
    const page_size = rd16(bytes, h.page_size);
    if (page_size < 8 or page_size % 8 != 0 or page_size > 4096) return error.Corrupt;
    const page_count = rd16(bytes, h.page_count);
    const face_count = rd32(bytes, h.face_count);
    const glyph_count = rd32(bytes, h.glyph_count);
    const faces_off = rd32(bytes, h.faces_off);
    const glyphs_off = rd32(bytes, h.glyphs_off);
    const pages_off = rd32(bytes, h.pages_off);
    const locale_off = rd32(bytes, h.locale_off);
    if (face_count > std.math.maxInt(u16) + 1) return error.Corrupt;
    if (faces_off != header_size) return error.Corrupt;
    const faces_end = @as(u64, faces_off) + @as(u64, face_count) * face_size;
    if (glyphs_off != faces_end) return error.Corrupt;
    const strings_start = @as(u64, glyphs_off) + @as(u64, glyph_count) * glyph_size;
    if (pages_off % page_align != 0 or pages_off < strings_start) return error.Corrupt;
    const area = @as(u64, page_size) * page_size;
    if (@as(u64, pages_off) + area * page_count != bytes.len) return error.Corrupt;
    // Strings: the locale code (u16 length + bytes), then the face paths, before the pages.
    if (locale_off < strings_start or @as(u64, locale_off) + 2 > pages_off) return error.Corrupt;
    const locale_len = rd16(bytes, locale_off);
    if (@as(u64, locale_off) + 2 + locale_len > pages_off) return error.Corrupt;
    const view: View = .{
        .bytes = bytes,
        .flags = flags,
        .raster_hash = rd64(bytes, h.raster_hash),
        .style_set_hash = rd64(bytes, h.style_set_hash),
        .locale_hash = rd64(bytes, h.locale_hash),
        .page_size = page_size,
        .page_count = page_count,
        .face_count = face_count,
        .glyph_count = glyph_count,
        .faces_off = faces_off,
        .glyphs_off = glyphs_off,
        .pages_off = pages_off,
        .locale = bytes[locale_off + 2 ..][0..locale_len],
    };
    for (0..face_count) |i| {
        const r = bytes[faces_off + i * face_size ..][0..face_size];
        if (r[f.italic] > 1 or r[f.paint_synthesis] > 1 or rd32(r, f.reserved) != 0) return error.Corrupt;
        const path_off = rd32(r, f.path_off);
        if (path_off < strings_start or @as(u64, path_off) + rd16(r, f.path_len) > pages_off) return error.Corrupt;
        for ([_]usize{ f.weight, f.width }) |field| {
            const value: f32 = @bitCast(rd32(r, field));
            if (!std.math.isFinite(value) or value <= 0) return error.Corrupt;
        }
        if (i > 0 and Face.order(view.face(@intCast(i - 1)), view.face(@intCast(i))) != .lt) return error.Corrupt;
    }
    // Page modes, two bits per page: bit 0 seen, bit 1 SDF. Pages fit in u16, so a fixed table suffices.
    var modes: [65536 / 4]u8 = undefined;
    @memset(modes[0 .. (@as(usize, page_count) + 3) / 4], 0);
    const edge_tiles = page_size / glyph_atlas.tile;
    var previous: ?u128 = null;
    for (0..glyph_count) |i| {
        const r = bytes[glyphs_off + i * glyph_size ..][0..glyph_size];
        const glyph_flags = r[g.flags];
        if (r[g.mode] > 1 or glyph_flags & ~GlyphFlags.known != 0 or rd16(r, g.reserved) != 0) return error.Corrupt;
        const parsed = view.glyph(@intCast(i));
        if (parsed.face >= face_count or parsed.size >= 1 << 22) return error.Corrupt;
        const key = parsed.sortKey();
        if (previous) |p| if (p >= key) return error.Corrupt;
        previous = key;
        if (parsed.empty) {
            if (parsed.page != 0 or parsed.bin_x != 0 or parsed.bin_y != 0 or parsed.bin_w != 0 or parsed.bin_h != 0 or
                parsed.width != 0 or parsed.rows != 0 or parsed.left != 0 or parsed.top != 0) return error.Corrupt;
            continue;
        }
        if (parsed.page >= page_count or parsed.width == 0 or parsed.rows == 0 or parsed.bin_w == 0 or parsed.bin_h == 0) return error.Corrupt;
        if (@as(u32, parsed.bin_x) + parsed.bin_w > edge_tiles or @as(u32, parsed.bin_y) + parsed.bin_h > edge_tiles) return error.Corrupt;
        const pad: u32 = glyph_atlas.padding(parsed.mode);
        if (@as(u32, parsed.width) + 2 * pad > @as(u32, parsed.bin_w) * glyph_atlas.tile or
            @as(u32, parsed.rows) + 2 * pad > @as(u32, parsed.bin_h) * glyph_atlas.tile) return error.Corrupt;
        const slot = &modes[parsed.page / 4];
        const shift: u3 = @intCast((parsed.page % 4) * 2);
        const bits: u8 = 1 | (@as(u8, @backingInt(parsed.mode)) << 1);
        const seen = (slot.* >> shift) & 3;
        if (seen != 0 and seen != bits) return error.Corrupt;
        slot.* |= bits << shift;
    }
    return view;
}

pub const Input = struct {
    pseudo: bool = false,
    raster_hash: u64,
    style_set_hash: u64,
    locale_hash: u64,
    page_size: u16,
    locale: []const u8,
    /// Sorted by `Face.lessThan`, no duplicates.
    faces: []const Face,
    /// Sorted by `Glyph.lessThan`, no duplicates.
    glyphs: []const Glyph,
    /// Each `page_size * page_size` bytes.
    pages: []const []const u8,
};

/// Serialize `input`. Equal inputs give identical bytes.
pub fn write(a: std.mem.Allocator, input: Input) (std.mem.Allocator.Error || error{TooLarge})![]u8 {
    std.debug.assert(input.page_size % 8 == 0 and input.page_size >= 8 and input.page_size <= 4096);
    if (input.faces.len > std.math.maxInt(u16) + 1 or input.pages.len > std.math.maxInt(u16) or input.locale.len > std.math.maxInt(u16))
        return error.TooLarge;
    const area = @as(usize, input.page_size) * input.page_size;
    const glyphs_off = header_size + input.faces.len * face_size;
    const strings_start = glyphs_off + input.glyphs.len * glyph_size;
    var strings_len: usize = 2 + input.locale.len;
    for (input.faces) |face| {
        if (face.path.len > std.math.maxInt(u16)) return error.TooLarge;
        strings_len += face.path.len;
    }
    const pages_off = std.mem.alignForward(usize, strings_start + strings_len, page_align);
    const total = pages_off + area * input.pages.len;
    if (total > std.math.maxInt(u32) + @as(usize, area * input.pages.len) or pages_off > std.math.maxInt(u32)) return error.TooLarge;
    const out = try a.alloc(u8, total);
    @memset(out, 0);
    @memcpy(out[0..4], &magic);
    wr16(out, h.version, version);
    wr16(out, h.flags, if (input.pseudo) Flags.pseudo else 0);
    wr64(out, h.raster_hash, input.raster_hash);
    wr64(out, h.style_set_hash, input.style_set_hash);
    wr64(out, h.locale_hash, input.locale_hash);
    wr16(out, h.page_size, input.page_size);
    wr16(out, h.page_count, @intCast(input.pages.len));
    wr32(out, h.face_count, @intCast(input.faces.len));
    wr32(out, h.glyph_count, @intCast(input.glyphs.len));
    wr32(out, h.faces_off, header_size);
    wr32(out, h.glyphs_off, @intCast(glyphs_off));
    wr32(out, h.pages_off, @intCast(pages_off));
    wr32(out, h.locale_off, @intCast(strings_start));
    var at = strings_start;
    wr16(out, at, @intCast(input.locale.len));
    @memcpy(out[at + 2 ..][0..input.locale.len], input.locale);
    at += 2 + input.locale.len;
    for (input.faces, 0..) |face, i| {
        std.debug.assert(i == 0 or Face.order(input.faces[i - 1], face) == .lt);
        const r = out[header_size + i * face_size ..][0..face_size];
        wr64(r, f.content_hash, face.content_hash);
        wr32(r, f.index, face.index);
        wr32(r, f.weight, @bitCast(face.weight));
        wr32(r, f.width, @bitCast(face.width));
        r[f.italic] = @intFromBool(face.italic);
        r[f.paint_synthesis] = @intFromBool(face.paint_synthesis);
        wr16(r, f.path_len, @intCast(face.path.len));
        wr32(r, f.path_off, @intCast(at));
        @memcpy(out[at..][0..face.path.len], face.path);
        at += face.path.len;
    }
    for (input.glyphs, 0..) |glyph, i| {
        std.debug.assert(i == 0 or Glyph.lessThan({}, input.glyphs[i - 1], glyph));
        const r = out[glyphs_off + i * glyph_size ..][0..glyph_size];
        wr32(r, g.glyph, glyph.glyph);
        wr32(r, g.size, glyph.size);
        wr16(r, g.face, glyph.face);
        r[g.mode] = @backingInt(glyph.mode);
        r[g.flags] = (if (glyph.embolden) GlyphFlags.embolden else 0) | (if (glyph.empty) GlyphFlags.empty else 0);
        wr16(r, g.page, glyph.page);
        wr16(r, g.bin_x, glyph.bin_x);
        wr16(r, g.bin_y, glyph.bin_y);
        wr16(r, g.bin_w, glyph.bin_w);
        wr16(r, g.bin_h, glyph.bin_h);
        wr16(r, g.width, glyph.width);
        wr16(r, g.rows, glyph.rows);
        wr16(r, g.left, @bitCast(glyph.left));
        wr16(r, g.top, @bitCast(glyph.top));
    }
    for (input.pages, 0..) |pixels, i| {
        std.debug.assert(pixels.len == area);
        @memcpy(out[pages_off + i * area ..][0..area], pixels);
    }
    return out;
}

fn rd16(bytes: []const u8, off: usize) u16 {
    return std.mem.readInt(u16, bytes[off..][0..2], .little);
}
fn rd32(bytes: []const u8, off: usize) u32 {
    return std.mem.readInt(u32, bytes[off..][0..4], .little);
}
fn rd64(bytes: []const u8, off: usize) u64 {
    return std.mem.readInt(u64, bytes[off..][0..8], .little);
}
fn wr16(bytes: []u8, off: usize, v: u16) void {
    std.mem.writeInt(u16, bytes[off..][0..2], v, .little);
}
fn wr32(bytes: []u8, off: usize, v: u32) void {
    std.mem.writeInt(u32, bytes[off..][0..4], v, .little);
}
fn wr64(bytes: []u8, off: usize, v: u64) void {
    std.mem.writeInt(u64, bytes[off..][0..8], v, .little);
}
