//! Import settings: one struct per asset kind, read from `<file>.import.zon` sidecars and `folder.import.zon`
//! defaults. Every field has a default; unknown fields and unknown kinds are errors (std.zon rejects them).
//!
//! Layering, weakest first: the struct defaults, `folder.import.zon` from the asset root down to the asset's folder
//! (a nearer folder overrides a farther one field by field), then the asset's own sidecar. A layer sets only the fields
//! it names; `Partial(T)` (every field optional) is how a layer says which those are.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// `glyph_atlas` is never scanned: the bake adds one per (UI bundle, locale) when the bundle's `.glyphs` is set.
pub const AssetKind = enum { texture, sprite_set, audio, font, particles, config_table, config_constants, loc, ui, raw, mesh, glyph_atlas, scene };

pub const Astc = enum { none, @"4x4", @"5x5", @"6x6", @"8x8" };

pub const Texture = struct {
    /// Sampling filter the host should use; carried in the texture header.
    filter: enum { linear, nearest } = .linear,
    /// Ask the drawer for a mip chain at load (not combinable with `astc`).
    mips: bool = false,
    /// Bake premultiplied alpha (PNG only).
    premultiply: bool = false,
    /// Bake GPU-compressed ASTC instead of PNG (PNG sources only).
    astc: Astc = .none,
    /// Downscale so the longer side is at most this many pixels; 0 keeps the size.
    max_size: u16 = 0,
};

pub const SpriteSet = struct {
    format: enum { png, caelus, aseprite } = .png,
    /// Animation manifest inside the folder; empty uses sprite-bake's default (`sprites.anim.zon`).
    manifest: []const u8 = "",
    descriptor: []const u8 = "sheet.json",
    image: []const u8 = "",
    page_size: u16 = 2048,
    padding: u16 = 1,
    premultiply: bool = true,
    /// Fraction of source size: a decimal `"0.5"` or an exact `"1/2"`; empty uses the manifest or 1.
    scale: []const u8 = "",
    /// Pack ASTC pages instead of PNG pages.
    astc: Astc = .none,
    /// With `astc`, also pack the PNG pages for devices without ASTC.
    png_fallback: bool = false,
};

pub const Audio = struct {
    /// Stream from the pack at play time instead of decoding at load. Carried as the stream flag for the audio mixer.
    stream: bool = false,
};

pub const Font = struct {};
pub const Particles = struct {};
pub const Raw = struct {};
/// `*.scene.zon` (docs/scene.md): no settings of its own besides the common ones.
pub const Scene = struct {};

pub const Mesh = struct {
    /// Reorder triangles and vertices for the GPU: vertex cache, overdraw, vertex fetch (meshoptimizer). Off keeps the
    /// source order (vertices are still deduplicated).
    optimize: bool = true,
    /// Flat-shade the file's primitives: the pixel stage derives the facet normal, so the baker merges corners by position, UV, colour and
    /// skin alone (a faceted model needs about a fifth of the vertices) and marks the primitive `flat normals` (docs/formats/mesh.md,
    /// GKMS version 3). A primitive whose material has a normal map stays as it is, with a warning. Off keeps the source normals.
    flat: bool = false,
    /// Bake a coarser triangle list for the shadow passes (GKMS version 4, docs/formats/mesh.md "Shadow casters"): vertices with the
    /// same position (and skin weights) are merged and the mesh is simplified to about this share of its triangles (meshoptimizer).
    /// 0 is off and keeps the output unchanged; 0.25 is a good start for a crowd. An alpha-masked primitive keeps its full list.
    shadow_ratio: f32 = 0,
    /// Skeletal animation bake (docs/formats/anim3d.md), used when the glTF has skins. ozz's optimiser thins the keys: a
    /// joint's rotation, translation and scale may move by at most `anim_tolerance` meters measured at `anim_distance` meters
    /// from the joint (ozz's defaults: 1 mm at 10 cm). Off keeps every key.
    anim_optimize: bool = true,
    anim_tolerance: f32 = 1e-3,
    anim_distance: f32 = 0.1,
    /// CUBICSPLINE channels are sampled at this rate (Hz) into linear keys.
    anim_rate: u32 = 30,
    /// Names of animations baked additive: a delta against the clip's own first keys, added on top of other layers.
    anim_additive: []const []const u8 = &.{},
    /// Bake a vertex-animation texture (`GKVT`, docs/formats/vat.md) beside the mesh: the skinned positions and normals of
    /// the chosen clips sampled every frame, for GPU playback with no skinning. The glTF must have a skin. Off by default;
    /// a file with `vat = false` bakes exactly what it did before the setting existed.
    vat: bool = false,
    /// Sampling rate of the VAT clips in frames per second (1 to 240). A clip's own rate is rounded so a looping clip
    /// holds a whole number of frames and a one-shot ends exactly on its last frame.
    vat_fps: u32 = 30,
    /// Names of the clips to bake. Empty bakes every clip of the skeleton that is not additive, in the container's order.
    vat_clips: []const []const u8 = &.{},
    /// Names of the clips baked as one-shots (they hold their last frame); every other VAT clip loops.
    vat_once: []const []const u8 = &.{},
    /// The skin (index in the mesh's skin table, glTF order of first use) the VAT animates. Every primitive that skin
    /// deforms goes into the texture.
    vat_skin: u32 = 0,
    /// Largest side of the VAT texture in texels (256 to 16384). 4096 is the Vulkan-guaranteed minimum image size, so it
    /// is portable; a bake that needs more fails and says so.
    vat_max_size: u32 = 4096,
};

pub const ConfigTable = struct {
    /// The schema the table bakes against: a name registered with the baker's driver (required).
    table: []const u8 = "",
    index: enum { auto, sequential, ranges, sorted } = .auto,
    /// Asset names (stems) of the tables this one's row references point into.
    deps: []const []const u8 = &.{},
    /// When non-empty, also generate a key enum of this name (string-keyed tables only).
    keys: []const u8 = "",
};

pub const ConfigConstants = struct {
    /// f32 accessors instead of f64.
    f32: bool = false,
};

pub const Loc = struct {
    fallback: enum { source, key } = .source,
    missing: enum { warn, err } = .warn,
    pseudo: bool = false,
    length: bool = false,
};

pub const Ui = struct {
    /// Font map (`fonts.zon`) relative to the `.ui` folder; empty uses `fonts.zon` there when it exists.
    fonts: []const u8 = "",
    /// Palette JSON relative to the `.ui` folder.
    palette: []const u8 = "",
    rich_names: []const u8 = "",
    verify: bool = true,
    /// Bake a glyph atlas per locale of a `.loc` folder (`ui-glyph-bake`, docs/text.md#baked-glyph-atlases); off while
    /// `.glyphs.loc` is empty. A layer that sets `.glyphs` replaces the whole struct.
    glyphs: Glyphs = .{},
};

pub const Glyphs = struct {
    /// The `.loc` folder whose locales get an atlas, relative to the asset root; empty: no atlases.
    loc: []const u8 = "",
    /// `glyphs.zon` (extra characters, per-table styles) relative to the `.ui` folder; empty: none.
    config: []const u8 = "",
    /// Where the font files the font map names live, relative to the `.ui` folder; empty: the `.ui` folder. A name not
    /// found there resolves against GabKit's bundled fonts.
    font_root: []const u8 = "",
    /// The pack of each atlas; `{locale}` becomes the locale code.
    pack: []const u8 = "glyphs-{locale}",
    max_pages: u16 = 16,
    /// Must equal the runtime atlas page size (`Options.atlas.page_size`), or the atlas is ignored at load.
    page_size: u16 = 1024,
    /// Every locale's atlas bake fails on a character no font covers (`ui-glyph-bake --strict`) instead of warning, so a release
    /// bake exits non-zero. That includes `pseudo` and `length`; to keep dev locales lenient list the shipped ones in
    /// `strict_locales` instead.
    strict: bool = false,
    /// The locale codes whose atlas bake is strict; each must be a locale this bundle bakes (a typo is an error, not a
    /// silent lenient bake). Ignored while `strict` is true.
    strict_locales: []const []const u8 = &.{},
};

/// A virtual asset: the glyph atlas of one UI bundle for one locale. Every field is set by the scan.
pub const GlyphAtlas = struct {
    /// The UI bundle's path and the loc folder's path, from the asset root.
    ui: []const u8 = "",
    loc: []const u8 = "",
    locale: []const u8 = "",
    /// The bundle's `.rich_names`, relative to its folder.
    rich_names: []const u8 = "",
    config: []const u8 = "",
    font_root: []const u8 = "",
    max_pages: u16 = 16,
    page_size: u16 = 1024,
    /// This locale's bake is strict: an uncovered character is an error. Part of the cache key through `canonical`.
    strict: bool = false,
};

pub fn Of(comptime kind: AssetKind) type {
    return switch (kind) {
        .texture => Texture,
        .sprite_set => SpriteSet,
        .audio => Audio,
        .font => Font,
        .particles => Particles,
        .config_table => ConfigTable,
        .config_constants => ConfigConstants,
        .loc => Loc,
        .ui => Ui,
        .raw => Raw,
        .mesh => Mesh,
        .glyph_atlas => GlyphAtlas,
        .scene => Scene,
    };
}

/// Fields every asset's sidecar accepts besides its kind's own.
pub const Common = struct {
    /// The pack the asset goes into; empty uses the folder default or `main`.
    pack: []const u8 = "",
    /// Overrides the generated name (default: the file or folder name without its kind suffix).
    name: []const u8 = "",
    /// Forces the kind. Needed only for a file whose extension names none (`raw`).
    kind: enum { auto, texture, sprite_set, audio, font, particles, config_table, config_constants, loc, ui, raw, mesh, scene } = .auto,
    /// Encrypt the asset's pack entries (all the entries it produces: sprite pages, locale blobs...) with the bake's seal
    /// key (docs/assets.md "Sealing"). Not part of the asset's cache key: the cache holds unencrypted objects.
    seal: bool = false,
};

/// `S` with every field optional and null by default: a layer that sets only some fields.
pub fn Partial(comptime S: type) type {
    const info = @typeInfo(S).@"struct";
    var names: [info.field_names.len][]const u8 = undefined;
    var types: [info.field_names.len]type = undefined;
    var attrs: [info.field_names.len]std.lang.Type.Struct.FieldAttributes = undefined;
    for (info.field_names, info.field_types, 0..) |n, T, i| {
        names[i] = n;
        types[i] = ?T;
        const none: ?T = null;
        attrs[i] = .{ .default_value_ptr = &none };
    }
    return @Struct(.auto, null, &names, &types, &attrs);
}

/// The fields of `A` then of `B` (no duplicates), as one struct with the same defaults.
pub fn Concat(comptime A: type, comptime B: type) type {
    const ia = @typeInfo(A).@"struct";
    const ib = @typeInfo(B).@"struct";
    const n = ia.field_names.len + ib.field_names.len;
    var names: [n][]const u8 = undefined;
    var types: [n]type = undefined;
    var attrs: [n]std.lang.Type.Struct.FieldAttributes = undefined;
    var i: usize = 0;
    inline for (.{ ia, ib }, .{ A, B }) |info, S| {
        for (info.field_names, info.field_types, 0..) |name, T, k| {
            names[i] = name;
            types[i] = T;
            attrs[i] = .{ .default_value_ptr = info.field_attrs[k].default_value_ptr };
            _ = S;
            i += 1;
        }
    }
    return @Struct(.auto, null, &names, &types, &attrs);
}

pub fn Sidecar(comptime kind: AssetKind) type {
    return Partial(Concat(Common, Of(kind)));
}

/// The sidecar fields that are not the kind's own (`pack`, `name`, `kind`), for the kind probe.
pub const CommonProbe = Partial(Common);

pub const Defaults = struct {
    /// Default pack for assets in this folder and below.
    pack: ?[]const u8 = null,
    /// Default for `.seal` in this folder and below; a nearer folder or the asset's own sidecar overrides it.
    seal: ?bool = null,
    /// File suffixes the scan skips here and below (`".psd"`, `"notes.txt"`); no leading dot is added.
    ignore: []const []const u8 = &.{},
    texture: Partial(Texture) = .{},
    sprite_set: Partial(SpriteSet) = .{},
    audio: Partial(Audio) = .{},
    font: Partial(Font) = .{},
    particles: Partial(Particles) = .{},
    config_table: Partial(ConfigTable) = .{},
    config_constants: Partial(ConfigConstants) = .{},
    loc: Partial(Loc) = .{},
    ui: Partial(Ui) = .{},
    raw: Partial(Raw) = .{},
    mesh: Partial(Mesh) = .{},
    scene: Partial(Scene) = .{},
};

/// The running layers of folder defaults on the way down the tree.
pub const Layers = struct {
    pack: []const u8 = "",
    seal: bool = false,
    ignore: []const []const u8 = &.{},
    texture: Partial(Texture) = .{},
    sprite_set: Partial(SpriteSet) = .{},
    audio: Partial(Audio) = .{},
    font: Partial(Font) = .{},
    particles: Partial(Particles) = .{},
    config_table: Partial(ConfigTable) = .{},
    config_constants: Partial(ConfigConstants) = .{},
    loc: Partial(Loc) = .{},
    ui: Partial(Ui) = .{},
    raw: Partial(Raw) = .{},
    mesh: Partial(Mesh) = .{},
    scene: Partial(Scene) = .{},

    pub fn apply(l: Layers, a: Allocator, d: Defaults) Allocator.Error!Layers {
        var out = l;
        if (d.pack) |p| out.pack = p;
        if (d.seal) |v| out.seal = v;
        if (d.ignore.len != 0) {
            const joined = try a.alloc([]const u8, l.ignore.len + d.ignore.len);
            @memcpy(joined[0..l.ignore.len], l.ignore);
            @memcpy(joined[l.ignore.len..], d.ignore);
            out.ignore = joined;
        }
        inline for (@typeInfo(AssetKind).@"enum".field_names) |name| {
            if (comptime std.mem.eql(u8, name, "glyph_atlas")) continue;
            overlay(&@field(out, name), @field(d, name));
        }
        return out;
    }
};

pub fn overlay(base: anytype, top: @typeInfo(@TypeOf(base)).pointer.child) void {
    inline for (@typeInfo(@TypeOf(top)).@"struct".field_names) |f| {
        if (@field(top, f)) |v| @field(base, f) = v;
    }
}

/// Fills the unset fields of a layered `Partial(K)` with the defaults of `K`.
pub fn finish(comptime K: type, p: Partial(K)) K {
    var out: K = .{};
    inline for (@typeInfo(K).@"struct".field_names) |f| {
        if (@field(p, f)) |v| @field(out, f) = v;
    }
    return out;
}

/// Effective settings of one asset: its kind's struct with every layer applied.
pub const Effective = union(AssetKind) {
    texture: Texture,
    sprite_set: SpriteSet,
    audio: Audio,
    font: Font,
    particles: Particles,
    config_table: ConfigTable,
    config_constants: ConfigConstants,
    loc: Loc,
    ui: Ui,
    raw: Raw,
    mesh: Mesh,
    glyph_atlas: GlyphAtlas,
    scene: Scene,

    /// Deterministic text of the settings, for the cache key.
    pub fn canonical(e: Effective, a: Allocator) Allocator.Error![]const u8 {
        var out: std.Io.Writer.Allocating = .init(a);
        switch (e) {
            inline else => |v| std.zon.stringify.serialize(v, .{}, &out.writer) catch return error.OutOfMemory,
        }
        return out.written();
    }
};

test "Partial and layering" {
    const P = Partial(Texture);
    var base: P = .{};
    overlay(&base, P{ .astc = .@"6x6", .mips = true });
    overlay(&base, P{ .mips = false });
    const t = finish(Texture, base);
    try std.testing.expectEqual(Astc.@"6x6", t.astc);
    try std.testing.expectEqual(false, t.mips);
    try std.testing.expectEqual(@as(u16, 0), t.max_size);
}

test "sidecar type accepts common and kind fields" {
    const S = Sidecar(.audio);
    const s: S = .{ .pack = "boot", .stream = true };
    try std.testing.expectEqualStrings("boot", s.pack.?);
    try std.testing.expectEqual(@as(?bool, true), s.stream);
}
