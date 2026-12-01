//! Opens a baked asset pack (`gk-asset-bake`, docs/assets.md) through `host.assets` and hands payloads to the existing
//! loaders. The pack lives in one 16-byte-aligned allocation for as long as it is open; every payload is a slice of it,
//! so lookups and the borrowed slices allocate nothing.

const std = @import("std");
const gk_assets = @import("gk_assets");
const host_assets = @import("assets.zig");
const drawer_mod = @import("gpu/drawer.zig");
const profiler = @import("profile_timeline.zig");

pub const Error = host_assets.Error || gk_assets.Error || gk_assets.texture.Error || std.mem.Allocator.Error || error{ NotFound, WrongKind, ShortRead };

pub const Id = gk_assets.Id;

pub const Texture = struct {
    texture: drawer_mod.Texture,
    /// The filter the asset's import settings asked for.
    filter: drawer_mod.Filter,
    /// The pixels were premultiplied at bake time (blend with premultiplied alpha).
    premultiplied: bool,
    /// Size from the bake; 0 when the baker did not know it (JPEG).
    width: u16,
    height: u16,
};

pub const Pack = struct {
    allocator: std.mem.Allocator,
    bytes: []align(gk_assets.alignment) u8,
    view: gk_assets.Pack,

    /// Reads `rel_path` (relative to the `host.assets` root, e.g. `"main.gkpack"`) and validates its structure. Call
    /// `verify` as well for a content-hash check.
    pub fn open(allocator: std.mem.Allocator, rel_path: []const u8) Error!Pack {
        const zone = profiler.zone("host.assets.pack.open");
        defer zone.end();
        const len = try host_assets.size(rel_path);
        const bytes = try allocator.alignedAlloc(u8, .fromByteUnits(gk_assets.alignment), len);
        errdefer allocator.free(bytes);
        if (try host_assets.readInto(rel_path, bytes) != len) return error.ShortRead;
        return .{ .allocator = allocator, .bytes = bytes, .view = try gk_assets.Pack.parse(bytes) };
    }

    pub fn close(pack: *Pack) void {
        pack.allocator.free(pack.bytes);
        pack.* = undefined;
    }

    pub fn verify(pack: Pack) gk_assets.Error!void {
        return pack.view.verify();
    }

    /// The payload of asset `id`, which must be of `kind`.
    pub fn payload(pack: Pack, id: Id, kind: gk_assets.Kind) error{ NotFound, WrongKind }![]const u8 {
        const asset = pack.view.find(id) orelse return error.NotFound;
        if (asset.kind != kind) return error.WrongKind;
        return asset.payload;
    }

    /// Uploads a texture asset: PNG, JPEG or ASTC bytes go to `Drawer.loadImage` / `loadImageArray` with the mip
    /// request from the asset's import settings.
    pub fn loadTexture(pack: Pack, drawer: *drawer_mod.Drawer, id: Id) !Texture {
        return loadTextureFrom(pack.view, drawer, id, false);
    }

    /// Fills `out` with the image pages of sprite set `set` (PNG, or ASTC pages when `astc`) and returns the used
    /// prefix, ready for `Drawer.loadSpriteSheet`. Fails when the set has more pages than `out` holds.
    pub fn spritePages(pack: Pack, set: Id, astc: bool, out: [][]const u8) error{ NotFound, TooManyPages }![][]const u8 {
        return spritePagesFrom(pack.view, set, astc, out);
    }
};

/// A locale's baked glyph atlas (docs/text.md#baked-glyph-atlases): its pack, opened and verified, and the `GKGA` payload
/// for `Engine.loadGlyphAtlas`. The engine borrows the page pixels from the pack: close it only after
/// `engine.unloadGlyphAtlas()` and a `takeUploads` that retired the pages (`engine.glyphAtlasBorrows(pack.bytes)` is
/// false).
pub const GlyphAtlas = struct {
    pack: Pack,
    bytes: []const u8,

    pub fn close(atlas: *GlyphAtlas) void {
        atlas.pack.close();
        atlas.* = undefined;
    }
};

/// Opens `glyphs-<code>.gkpack` (the asset bake's default `.glyphs.pack`), verifies it and finds the atlas of UI bundle
/// `ui` for `code` (`glyphAtlasId`). A missing pack is `error.NotFound`: the locale simply rasterizes at runtime.
pub fn openGlyphAtlas(allocator: std.mem.Allocator, ui: Id, code: []const u8) Error!GlyphAtlas {
    var name_buf: [128]u8 = undefined;
    const name = std.fmt.bufPrint(&name_buf, "glyphs-{s}.gkpack", .{code}) catch return error.NotFound;
    var pack = try Pack.open(allocator, name);
    errdefer pack.close();
    try pack.verify();
    return .{ .pack = pack, .bytes = try pack.payload(gk_assets.glyphAtlasId(ui, code), .glyph_atlas) };
}

fn GlyphLoad(comptime EnginePtr: type) type {
    const Engine = @typeInfo(EnginePtr).pointer.child;
    return @typeInfo(@typeInfo(@TypeOf(Engine.loadGlyphAtlas)).@"fn".return_type.?).error_union.payload;
}

/// `openGlyphAtlas`, then `engine.loadGlyphAtlas` (a `*gk_ui_text.Engine`). Call it before switching the UI to the
/// locale, so the relayout hits baked glyphs. A stale or mismatched atlas still returns the open pack with a load status
/// other than `.loaded` (the engine rasterizes those glyphs; nothing is wrong, only slower): close it when unused.
pub fn loadGlyphAtlas(allocator: std.mem.Allocator, engine: anytype, ui: Id, code: []const u8) !struct { atlas: GlyphAtlas, load: GlyphLoad(@TypeOf(engine)) } {
    var atlas = try openGlyphAtlas(allocator, ui, code);
    errdefer atlas.close();
    return .{ .atlas = atlas, .load = try engine.loadGlyphAtlas(atlas.bytes) };
}

/// `loadTexture` from a parsed pack view. With `reloadable` the texture is a token `Drawer.adoptReload` can later
/// replace (docs/assets.md "Hot reload (A3)").
pub fn loadTextureFrom(view: gk_assets.Pack, drawer: *drawer_mod.Drawer, id: Id, reloadable: bool) !Texture {
    const asset = view.find(id) orelse return error.NotFound;
    if (asset.kind != .texture) return error.WrongKind;
    const parsed = try gk_assets.texture.parse(asset.payload);
    const options: drawer_mod.TextureOptions = .{ .mips = parsed.header.mips, .reloadable = reloadable };
    const texture = switch (parsed.header.format) {
        .png, .jpeg => try drawer.loadImage(parsed.image, options),
        .astc => try drawer.loadImageArray(&.{parsed.image}, options),
    };
    return .{
        .texture = texture,
        .filter = if (parsed.header.nearest) .point else .linear,
        .premultiplied = parsed.header.premultiplied,
        .width = parsed.header.width,
        .height = parsed.header.height,
    };
}

/// `Pack.spritePages` over a parsed pack view.
pub fn spritePagesFrom(view: gk_assets.Pack, set: Id, astc: bool, out: [][]const u8) error{ NotFound, TooManyPages }![][]const u8 {
    var n: usize = 0;
    while (view.findKind(gk_assets.pageId(set, @intCast(n), astc), .sprite_page)) |page| : (n += 1) {
        if (n == out.len) return error.TooManyPages;
        out[n] = page.payload;
    }
    if (n == 0) return error.NotFound;
    return out[0..n];
}
