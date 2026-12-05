//! Opens a baked asset pack (`gk-asset-bake`, docs/assets.md) through `host.assets` and hands payloads to the existing
//! loaders. The pack lives in one 16-byte-aligned allocation for as long as it is open; every payload is a slice of it,
//! so lookups and the borrowed slices allocate nothing.

const std = @import("std");
const gk_assets = @import("gk_assets");
const host_assets = @import("assets.zig");
const drawer_mod = @import("gpu/drawer.zig");
const profiler = @import("profile_timeline.zig");

/// What the pack readers can fail with. `Sealed` means the entry is sealed and the pack is not unsealed yet, and `NotSealed` that an entry the game trusts is stored in plain text. `NoExpectedSealed` and `WrongBuffer` are mistakes in how `openKeyed` or `unseal` was called, and `AuthenticationFailed` is a wrong key or a changed file.
pub const Error = host_assets.Error || gk_assets.Error || gk_assets.texture.Error || gk_assets.seal.AuthenticationError || std.mem.Allocator.Error || error{ NotFound, WrongKind, ShortRead, Sealed, NotSealed, NoExpectedSealed, WrongBuffer };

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
    /// `verify` as well for a content-hash check. Sealed entries stay unreadable (empty payloads): open a pack with
    /// sealed entries with `openKeyed`.
    pub fn open(allocator: std.mem.Allocator, rel_path: []const u8) Error!Pack {
        const zone = profiler.zone("host.assets.pack.open");
        defer zone.end();
        const len = try host_assets.size(rel_path);
        const bytes = try allocator.alignedAlloc(u8, .fromByteUnits(gk_assets.alignment), len);
        errdefer allocator.free(bytes);
        if (try host_assets.readInto(rel_path, bytes) != len) return error.ShortRead;
        return .{ .allocator = allocator, .bytes = bytes, .view = try gk_assets.Pack.parse(bytes) };
    }

    /// `open` for a pack with sealed entries (docs/assets.md "Sealing"). `expected_sealed` is the bake's
    /// `assets.sealed.<pack>` and must not be empty (`error.NoExpectedSealed`): the pack is refused when an entry of the
    /// list is missing (`error.NotFound`) or stored in plain text (`error.NotSealed`), which is what a forged pack looks
    /// like. Then every content hash is checked and the sealed entries are decrypted where they sit in the pack's memory.
    /// Nothing is copied or allocated beyond `open`'s one buffer. `error.AuthenticationFailed` means a wrong key or a
    /// changed file; a file that carries the unsealed marker is `error.BadSealedPayload`. Wipe your copy of `key`
    /// afterwards (`std.crypto.secureZero`). `verify` is not needed again.
    pub fn openKeyed(allocator: std.mem.Allocator, rel_path: []const u8, key: *const gk_assets.Key, expected_sealed: []const Id) Error!Pack {
        if (expected_sealed.len == 0) return error.NoExpectedSealed;
        var pack = try open(allocator, rel_path);
        errdefer pack.close();
        try pack.view.expectSealed(expected_sealed);
        try pack.view.verify();
        try pack.view.unseal(pack.bytes, key);
        return pack;
    }

    pub fn close(pack: *Pack) void {
        pack.allocator.free(pack.bytes);
        pack.* = undefined;
    }

    /// Checks the content hashes. After `openKeyed` the sealed entries hold plaintext, which the hash no longer covers, so
    /// they are skipped (their tags checked them).
    pub fn verify(pack: Pack) gk_assets.Error!void {
        return pack.view.verify();
    }

    /// The payload of asset `id`, which must be of `kind`. A sealed entry of a pack that is not unsealed is
    /// `error.Sealed`, never an empty slice.
    pub fn payload(pack: Pack, id: Id, kind: gk_assets.Kind) gk_assets.ReadError![]const u8 {
        return (try pack.view.get(id, kind)).payload;
    }

    /// `payload` for an entry the bake sealed: `error.NotSealed` when it is stored in plain text (or is still locked).
    /// Use it for data a forged pack could change, such as prices and drop rates.
    pub fn payloadSealed(pack: Pack, id: Id, kind: gk_assets.Kind) (gk_assets.SealedError || error{WrongKind})![]const u8 {
        return pack.view.payloadSealed(id, kind);
    }

    /// Uploads a texture asset: PNG, JPEG or ASTC bytes go to `Drawer.loadImage` / `loadImageArray` with the mip
    /// request from the asset's import settings.
    pub fn loadTexture(pack: Pack, drawer: *drawer_mod.Drawer, id: Id) !Texture {
        return loadTextureFrom(pack.view, drawer, id, false);
    }

    /// Fills `out` with the image pages of sprite set `set` (PNG, or ASTC pages when `astc`) and returns the used
    /// prefix, ready for `Drawer.loadSpriteSheet`. Fails when the set has more pages than `out` holds.
    pub fn spritePages(pack: Pack, set: Id, astc: bool, out: [][]const u8) error{ NotFound, TooManyPages, Sealed }![][]const u8 {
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
    const name = try glyphPackName(allocator, pack, code);
    defer allocator.free(name);
    var opened = try Pack.open(allocator, name);
    errdefer opened.close();
    try opened.verify();
    return .{ .pack = opened, .bytes = try opened.payload(gk_assets.glyphAtlasId(ui, code), .glyph_atlas) };
}

/// The file name of locale `code`'s glyph pack under pattern `pack`; the caller frees it.
pub fn glyphPackName(allocator: std.mem.Allocator, pack: []const u8, code: []const u8) GlyphError![]u8 {
    const at = std.mem.indexOf(u8, pack, "{locale}") orelse return error.BadPackPattern;
    const rest = pack[at + "{locale}".len ..];
    if (std.mem.indexOf(u8, rest, "{locale}") != null) return error.BadPackPattern;
    return std.fmt.allocPrint(allocator, "{s}{s}{s}.gkpack", .{ pack[0..at], code, rest });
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

/// The glyph atlas packs a text engine borrows: one live atlas per UI bundle, each pack opened once and shared by every
/// bundle whose atlas it holds (the default `glyphs-{locale}` holds every bundle's atlas of a locale), and packs no
/// bundle uses any more until the engine stops borrowing them. Switching a bundle's locale and the per-frame `collect`
/// allocate nothing past a newly opened pack and the lists' growth.
pub const GlyphAtlases = struct {
    allocator: std.mem.Allocator,
    /// `.glyphs.pack` of the UI folders (`default_glyph_pack` unless the import settings changed it).
    pack: []const u8 = default_glyph_pack,
    /// Every open pack. One with no users is retiring: `collect` closes it once the engine borrows none of its atlases.
    packs: std.ArrayList(*Shared) = .empty,
    live: std.ArrayList(Live) = .empty,

    const Shared = struct { name: []u8, pack: Pack, users: u32 = 0 };
    const Live = struct { ui: Id, shared: *Shared, bytes: []const u8 };

    /// Load locale `code`'s atlas of bundle `ui` beside the others, then unload the bundle's previous atlas; a pack no
    /// bundle uses any more retires (`collect`). Call it before switching the UI to the locale, so the relayout hits
    /// baked glyphs. All or nothing: a missing pack is an error and a load status other than `.loaded` is returned
    /// as is; either way the previous atlas stays live and a pack opened for the call is closed. Switching a bundle to
    /// the atlas it already has changes nothing and returns `.loaded` with zero counts.
    pub fn switchTo(atlases: *GlyphAtlases, engine: anytype, ui: Id, code: []const u8) !GlyphLoad(@TypeOf(engine)) {
        const a = atlases.allocator;
        try atlases.live.ensureUnusedCapacity(a, 1);
        try atlases.packs.ensureUnusedCapacity(a, 1);
        const name = try glyphPackName(a, atlases.pack, code);
        const found = atlases.find(name);
        if (found != null) a.free(name);
        // A pack opened here takes the name; it is closed again unless the atlas loads (nothing borrows it before).
        const shared = found orelse try atlases.openShared(name);
        var keep = found != null;
        defer if (!keep) atlases.destroy(shared);
        const bytes = try shared.pack.payload(gk_assets.glyphAtlasId(ui, code), .glyph_atlas);
        const current = for (atlases.live.items, 0..) |entry, i| {
            if (entry.ui == ui) break i;
        } else null;
        if (current) |i| if (atlases.live.items[i].bytes.ptr == bytes.ptr) return .{ .status = .loaded };
        const load = try engine.loadGlyphAtlas(bytes);
        if (load.status != .loaded) return load;
        keep = true;
        if (found == null) atlases.packs.appendAssumeCapacity(shared);
        shared.users += 1;
        const entry: Live = .{ .ui = ui, .shared = shared, .bytes = bytes };
        if (current) |i| {
            release(engine, atlases.live.items[i]);
            atlases.live.items[i] = entry;
        } else atlases.live.appendAssumeCapacity(entry);
        return load;
    }

    /// Unload bundle `ui`'s atlas; a pack no bundle uses any more retires. Returns false when the bundle has none.
    pub fn unload(atlases: *GlyphAtlases, engine: anytype, ui: Id) bool {
        for (atlases.live.items, 0..) |entry, i| {
            if (entry.ui != ui) continue;
            release(engine, entry);
            _ = atlases.live.swapRemove(i);
            return true;
        }
        return false;
    }

    /// Close every pack no bundle uses whose atlases the engine no longer borrows. Call after each `takeUploads`.
    pub fn collect(atlases: *GlyphAtlases, engine: anytype) void {
        var i: usize = 0;
        while (i < atlases.packs.items.len) {
            const shared = atlases.packs.items[i];
            if (shared.users == 0 and !engine.glyphAtlasBorrows(shared.pack.bytes)) {
                atlases.destroy(shared);
                _ = atlases.packs.swapRemove(i);
            } else i += 1;
        }
    }

    /// The number of packs open: used and retiring.
    pub fn openCount(atlases: *const GlyphAtlases) usize {
        return atlases.packs.items.len;
    }

    /// Unload every atlas this loaded from `engine` and free every pack. Call it before the engine's `deinit` (declare
    /// the engine first, so `defer` runs this first); the engine must not `takeUploads` afterwards, since a retiring
    /// atlas's pages would read freed bytes.
    pub fn deinit(atlases: *GlyphAtlases, engine: anytype) void {
        for (atlases.live.items) |entry| _ = engine.unloadGlyphAtlas(entry.bytes);
        for (atlases.packs.items) |shared| atlases.destroy(shared);
        atlases.live.deinit(atlases.allocator);
        atlases.packs.deinit(atlases.allocator);
        atlases.* = undefined;
    }

    fn release(engine: anytype, entry: Live) void {
        _ = engine.unloadGlyphAtlas(entry.bytes);
        std.debug.assert(entry.shared.users > 0);
        entry.shared.users -= 1;
    }

    fn find(atlases: *const GlyphAtlases, name: []const u8) ?*Shared {
        for (atlases.packs.items) |shared| if (std.mem.eql(u8, shared.name, name)) return shared;
        return null;
    }

    /// Opens and verifies pack `name`, which the result owns from then on (freed on error too).
    fn openShared(atlases: *GlyphAtlases, name: []u8) !*Shared {
        const a = atlases.allocator;
        errdefer a.free(name);
        const shared = try a.create(Shared);
        errdefer a.destroy(shared);
        var pack = try Pack.open(a, name);
        errdefer pack.close();
        try pack.verify();
        shared.* = .{ .name = name, .pack = pack };
        return shared;
    }

    fn destroy(atlases: *GlyphAtlases, shared: *Shared) void {
        shared.pack.close();
        atlases.allocator.free(shared.name);
        atlases.allocator.destroy(shared);
    }
};

/// `loadTexture` from a parsed pack view. With `reloadable` the texture is a token `Drawer.adoptReload` can later
/// replace (docs/assets.md "Hot reload (A3)").
pub fn loadTextureFrom(view: gk_assets.Pack, drawer: *drawer_mod.Drawer, id: Id, reloadable: bool) !Texture {
    const asset = try view.get(id, .texture);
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
pub fn spritePagesFrom(view: gk_assets.Pack, set: Id, astc: bool, out: [][]const u8) error{ NotFound, TooManyPages, Sealed }![][]const u8 {
    var n: usize = 0;
    while (view.findKind(gk_assets.pageId(set, @intCast(n), astc), .sprite_page)) |page| : (n += 1) {
        if (n == out.len) return error.TooManyPages;
        if (page.locked) return error.Sealed;
        out[n] = page.payload;
    }
    if (n == 0) return error.NotFound;
    return out[0..n];
}
