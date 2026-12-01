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

/// The asset bake's default `.glyphs.pack`: one pack per locale, `{locale}` replaced by its code.
pub const default_glyph_pack = "glyphs-{locale}";

pub const GlyphError = Error || error{BadPackPattern};

/// A locale's baked glyph atlas (docs/text.md#baked-glyph-atlases): its pack, opened and verified, and the `GKGA` payload
/// for `Engine.loadGlyphAtlas`. The engine borrows the payload from the first `takeUploads` after the load until its
/// set retires, so the pack outlives the load: `close` refuses while the engine borrows it. `GlyphAtlases` does that
/// bookkeeping.
pub const GlyphAtlas = struct {
    pack: Pack,
    bytes: []const u8,

    /// Frees the pack unless `engine` (a `*gk_ui_text.Engine`) still borrows it, which is from its load until
    /// `engine.unloadGlyphAtlas(bytes)` and the `takeUploads` that retire the set (at least two, and never while a
    /// layout drawn from it is alive). Returns whether it closed; when it did not, the atlas is unchanged.
    pub fn close(atlas: *GlyphAtlas, engine: anytype) bool {
        if (engine.glyphAtlasBorrows(atlas.pack.bytes)) return false;
        atlas.pack.close();
        atlas.* = undefined;
        return true;
    }
};

/// Opens the pack `pack` names (`.glyphs.pack` of the UI folder, `{locale}` replaced by `code`, plus `.gkpack`),
/// verifies it and finds the atlas of UI bundle `ui` for `code` (`glyphAtlasId`). A missing pack is `error.NotFound`:
/// the locale simply rasterizes at runtime. A pattern without exactly one `{locale}` is `error.BadPackPattern`.
pub fn openGlyphAtlas(allocator: std.mem.Allocator, pack: []const u8, ui: Id, code: []const u8) GlyphError!GlyphAtlas {
    const at = std.mem.indexOf(u8, pack, "{locale}") orelse return error.BadPackPattern;
    const rest = pack[at + "{locale}".len ..];
    if (std.mem.indexOf(u8, rest, "{locale}") != null) return error.BadPackPattern;
    const name = try std.fmt.allocPrint(allocator, "{s}{s}{s}.gkpack", .{ pack[0..at], code, rest });
    defer allocator.free(name);
    var opened = try Pack.open(allocator, name);
    errdefer opened.close();
    try opened.verify();
    return .{ .pack = opened, .bytes = try opened.payload(gk_assets.glyphAtlasId(ui, code), .glyph_atlas) };
}

fn GlyphLoad(comptime EnginePtr: type) type {
    const Engine = @typeInfo(EnginePtr).pointer.child;
    return @typeInfo(@typeInfo(@TypeOf(Engine.loadGlyphAtlas)).@"fn".return_type.?).error_union.payload;
}

/// `openGlyphAtlas`, then `engine.loadGlyphAtlas` (a `*gk_ui_text.Engine`). A stale or mismatched atlas still returns
/// the open pack with a load status other than `.loaded` (the engine rasterizes those glyphs; nothing is wrong, only
/// slower). Either way close the atlas only through `GlyphAtlas.close`; `GlyphAtlases` keeps it for you.
pub fn loadGlyphAtlas(allocator: std.mem.Allocator, engine: anytype, pack: []const u8, ui: Id, code: []const u8) !struct { atlas: GlyphAtlas, load: GlyphLoad(@TypeOf(engine)) } {
    var atlas = try openGlyphAtlas(allocator, pack, ui, code);
    errdefer atlas.pack.close();
    return .{ .atlas = atlas, .load = try engine.loadGlyphAtlas(atlas.bytes) };
}

/// The glyph atlas packs a text engine borrows: one live atlas per UI bundle, and the packs of replaced atlases until
/// the engine stops borrowing them. Switching a bundle's locale and the per-frame `collect` allocate nothing past the
/// pack itself and the lists' growth.
pub const GlyphAtlases = struct {
    allocator: std.mem.Allocator,
    /// `.glyphs.pack` of the UI folders (`default_glyph_pack` unless the import settings changed it).
    pack: []const u8 = default_glyph_pack,
    live: std.ArrayList(Live) = .empty,
    retiring: std.ArrayList(GlyphAtlas) = .empty,

    const Live = struct { ui: Id, atlas: GlyphAtlas };

    /// Load locale `code`'s atlas of bundle `ui` beside the others, then unload the bundle's previous atlas, whose
    /// pack retires (`collect`). Call it before switching the UI to the locale, so the relayout hits baked glyphs.
    /// All or nothing: a missing pack is an error and a load status other than `.loaded` is returned as is; either
    /// way the previous atlas stays live and the new pack is closed.
    pub fn switchTo(atlases: *GlyphAtlases, engine: anytype, ui: Id, code: []const u8) !GlyphLoad(@TypeOf(engine)) {
        try atlases.live.ensureUnusedCapacity(atlases.allocator, 1);
        try atlases.retiring.ensureUnusedCapacity(atlases.allocator, 1);
        var got = try loadGlyphAtlas(atlases.allocator, engine, atlases.pack, ui, code);
        if (got.load.status != .loaded) {
            // An atlas that did not load is not borrowed.
            const closed = got.atlas.close(engine);
            std.debug.assert(closed);
            return got.load;
        }
        for (atlases.live.items) |*entry| {
            if (entry.ui != ui) continue;
            _ = engine.unloadGlyphAtlas(entry.atlas.bytes);
            atlases.retiring.appendAssumeCapacity(entry.atlas);
            entry.atlas = got.atlas;
            return got.load;
        }
        atlases.live.appendAssumeCapacity(.{ .ui = ui, .atlas = got.atlas });
        return got.load;
    }

    /// Unload bundle `ui`'s atlas; its pack retires. Returns false when the bundle has none.
    pub fn unload(atlases: *GlyphAtlases, engine: anytype, ui: Id) !bool {
        for (atlases.live.items, 0..) |entry, i| {
            if (entry.ui != ui) continue;
            try atlases.retiring.ensureUnusedCapacity(atlases.allocator, 1);
            _ = engine.unloadGlyphAtlas(entry.atlas.bytes);
            atlases.retiring.appendAssumeCapacity(atlases.live.swapRemove(i).atlas);
            return true;
        }
        return false;
    }

    /// Close every retiring pack the engine no longer borrows. Call after each `takeUploads`.
    pub fn collect(atlases: *GlyphAtlases, engine: anytype) void {
        var i: usize = 0;
        while (i < atlases.retiring.items.len) {
            if (atlases.retiring.items[i].close(engine)) {
                _ = atlases.retiring.swapRemove(i);
            } else i += 1;
        }
    }

    /// The number of packs still open: live and retiring.
    pub fn openCount(atlases: *const GlyphAtlases) usize {
        return atlases.live.items.len + atlases.retiring.items.len;
    }

    /// Free every pack. The engine must no longer borrow any: call it after the engine's `deinit` (which drops every
    /// set at once), or after `unload` of each bundle and `collect` left nothing retiring.
    pub fn deinit(atlases: *GlyphAtlases) void {
        for (atlases.live.items) |*entry| entry.atlas.pack.close();
        for (atlases.retiring.items) |*atlas| atlas.pack.close();
        atlases.live.deinit(atlases.allocator);
        atlases.retiring.deinit(atlases.allocator);
        atlases.* = undefined;
    }
};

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
