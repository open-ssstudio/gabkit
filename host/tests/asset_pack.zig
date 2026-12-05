const std = @import("std");
const builtin = @import("builtin");
const gk_assets = @import("gk_assets");
const host = @import("../root.zig");

test "a baked pack opens through host.assets and serves payloads without allocating" {
    if (builtin.abi.isAndroid()) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const set = gk_assets.idOfPath("sprites/hero.sprites");
    const header: gk_assets.texture.Header = .{ .format = .png, .nearest = true, .width = 4, .height = 4 };
    const texture_payload = header.bytes() ++ "PNGBYTES".*;
    const bytes = try gk_assets.build(a, &.{
        .{ .id = set, .kind = .sprite_set, .payload = "blob" },
        .{ .id = gk_assets.pageId(set, 0, false), .kind = .sprite_page, .payload = "page0" },
        .{ .id = gk_assets.pageId(set, 1, false), .kind = .sprite_page, .payload = "page1" },
        .{ .id = gk_assets.idOfPath("textures/hero.png"), .kind = .texture, .payload = &texture_payload },
    });
    defer a.free(bytes);
    try tmp.dir.writeFile(io, .{ .sub_path = "main.gkpack", .data = bytes });
    try tmp.dir.writeFile(io, .{ .sub_path = "bad.gkpack", .data = bytes[0 .. bytes.len - 3] });

    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    try host.assets.init(root);
    defer host.assets.deinit();

    var pack = try host.asset_pack.Pack.open(a, "main.gkpack");
    defer pack.close();
    try pack.verify();
    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(pack.bytes.ptr) % gk_assets.alignment);
    try std.testing.expectEqualStrings("blob", try pack.payload(set, .sprite_set));
    try std.testing.expectError(error.WrongKind, pack.payload(set, .texture));
    try std.testing.expectError(error.NotFound, pack.payload(1234, .texture));

    var pages: [4][]const u8 = undefined;
    const got = try pack.spritePages(set, false, &pages);
    try std.testing.expectEqual(@as(usize, 2), got.len);
    try std.testing.expectEqualStrings("page1", got[1]);
    try std.testing.expectError(error.TooManyPages, pack.spritePages(set, false, pages[0..1]));
    try std.testing.expectError(error.NotFound, pack.spritePages(set, true, &pages));

    try std.testing.expectError(error.BadSize, host.asset_pack.Pack.open(a, "bad.gkpack"));
    try std.testing.expectError(error.NotFound, host.asset_pack.Pack.open(a, "missing.gkpack"));
}

/// The text engine's glyph-atlas borrowing as the host helpers see it: a load borrows the blob until an unload and
/// the next take.
const FakeEngine = struct {
    const Load = struct { status: enum { loaded, stale_raster } };
    loaded: [4][]const u8 = undefined,
    states: [4]enum { free, live, retiring } = @splat(.free),
    stale: bool = false,

    pub fn loadGlyphAtlas(f: *FakeEngine, blob: []const u8) error{OutOfMemory}!Load {
        if (f.stale) return .{ .status = .stale_raster };
        const slot = std.mem.indexOfScalar(@TypeOf(f.states[0]), &f.states, .free).?;
        f.loaded[slot] = blob;
        f.states[slot] = .live;
        return .{ .status = .loaded };
    }

    pub fn unloadGlyphAtlas(f: *FakeEngine, blob: []const u8) bool {
        for (&f.states, f.loaded) |*state, bytes| {
            if (state.* == .live and bytes.ptr == blob.ptr) {
                state.* = .retiring;
                return true;
            }
        }
        return false;
    }

    pub fn glyphAtlasBorrows(f: *const FakeEngine, bytes: []const u8) bool {
        for (f.states, f.loaded) |state, blob| {
            if (state != .free and @intFromPtr(blob.ptr) >= @intFromPtr(bytes.ptr) and @intFromPtr(blob.ptr) < @intFromPtr(bytes.ptr) + bytes.len) return true;
        }
        return false;
    }

    fn takeUploads(f: *FakeEngine) void {
        for (&f.states) |*state| if (state.* == .retiring) {
            state.* = .free;
        };
    }

    fn used(f: *const FakeEngine) usize {
        var n: usize = 0;
        for (f.states) |state| n += @intFromBool(state != .free);
        return n;
    }

    fn serving(f: *const FakeEngine, payload: []const u8) bool {
        for (f.states, f.loaded) |state, blob| if (state == .live and std.mem.eql(u8, blob, payload)) return true;
        return false;
    }
};

fn writeGlyphPacks(io: std.Io, dir: std.Io.Dir, a: std.mem.Allocator, uis: []const gk_assets.Id, codes: []const []const u8) !void {
    for (codes) |code| {
        var entries: [2]gk_assets.NewEntry = undefined;
        for (uis, 0..) |ui, n| entries[n] = .{ .id = gk_assets.glyphAtlasId(ui, code), .kind = .glyph_atlas, .payload = try std.fmt.allocPrint(a, "GKGA-{d}-{s}", .{ n, code }) };
        defer for (entries[0..uis.len]) |entry| a.free(entry.payload);
        const bytes = try gk_assets.build(a, entries[0..uis.len]);
        defer a.free(bytes);
        const name = try std.fmt.allocPrint(a, "glyphs-{s}.gkpack", .{code});
        defer a.free(name);
        try dir.writeFile(io, .{ .sub_path = name, .data = bytes });
    }
}

test "a glyph atlas pack opens by locale, hands its payload zero-copy, and refuses to close while borrowed" {
    if (builtin.abi.isAndroid()) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ui = gk_assets.idOfPath("ui/menu.ui");
    try writeGlyphPacks(io, tmp.dir, a, &.{ui}, &.{"ja"});
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    try host.assets.init(root);
    defer host.assets.deinit();

    const asset_pack = host.asset_pack;
    var engine: FakeEngine = .{};
    var got = try asset_pack.loadGlyphAtlas(a, &engine, asset_pack.default_glyph_pack, ui, "ja");
    try std.testing.expect(got.load.status == .loaded);
    try std.testing.expectEqualStrings("GKGA-0-ja", got.atlas.bytes);
    try std.testing.expect(engine.loaded[0].ptr == got.atlas.bytes.ptr);
    // Closing before the engine lets go is refused, and the pack stays intact.
    try std.testing.expect(!got.atlas.close(&engine));
    try std.testing.expect(engine.unloadGlyphAtlas(got.atlas.bytes));
    try std.testing.expect(!got.atlas.close(&engine));
    try std.testing.expectEqualStrings("GKGA-0-ja", got.atlas.bytes);
    engine.takeUploads();
    try std.testing.expect(got.atlas.close(&engine));

    try std.testing.expectError(error.NotFound, asset_pack.openGlyphAtlas(a, asset_pack.default_glyph_pack, ui, "en"));
    try std.testing.expectError(error.NotFound, asset_pack.openGlyphAtlas(a, asset_pack.default_glyph_pack, gk_assets.idOfPath("ui/other.ui"), "ja"));
    try std.testing.expectError(error.BadPackPattern, asset_pack.openGlyphAtlas(a, "glyphs", ui, "ja"));
    try std.testing.expectError(error.BadPackPattern, asset_pack.openGlyphAtlas(a, "{locale}-{locale}", ui, "ja"));
    // A code past the asset path limit is an error of its own, never a buffer overflow or a missing pack.
    const long: [300]u8 = @splat('x');
    try std.testing.expectError(error.TooLarge, asset_pack.openGlyphAtlas(a, "{locale}", ui, &long));
    var custom = try asset_pack.openGlyphAtlas(a, "glyphs-{locale}", ui, "ja");
    try std.testing.expect(custom.close(&engine));
}

test "GlyphAtlases shares a locale pack between bundles and closes it once none uses it and the engine lets go" {
    if (builtin.abi.isAndroid()) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const menu = gk_assets.idOfPath("ui/menu.ui");
    const hud = gk_assets.idOfPath("ui/hud.ui");
    try writeGlyphPacks(io, tmp.dir, a, &.{ menu, hud }, &.{ "en", "ja" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    try host.assets.init(root);
    defer host.assets.deinit();

    // The engine first, so the deferred deinit of the atlases runs before it.
    var engine: FakeEngine = .{};
    var atlases: host.asset_pack.GlyphAtlases = .{ .allocator = a };
    defer atlases.deinit(&engine);
    try std.testing.expect((try atlases.switchTo(&engine, menu, "en")).status == .loaded);
    try std.testing.expect((try atlases.switchTo(&engine, hud, "en")).status == .loaded);
    try std.testing.expect(engine.serving("GKGA-0-en") and engine.serving("GKGA-1-en"));
    // Both bundles' atlases come from one open pack.
    try std.testing.expectEqual(@as(usize, 1), atlases.openCount());
    // The atlas a bundle already has: nothing changes.
    try std.testing.expect((try atlases.switchTo(&engine, menu, "en")).status == .loaded);
    try std.testing.expectEqual(@as(usize, 2), engine.used());
    try std.testing.expect(engine.serving("GKGA-0-en"));

    // The menu switches to ja: the en pack stays, the hud still uses it.
    try std.testing.expect((try atlases.switchTo(&engine, menu, "ja")).status == .loaded);
    try std.testing.expect(engine.serving("GKGA-0-ja") and !engine.serving("GKGA-0-en") and engine.serving("GKGA-1-en"));
    try std.testing.expectEqual(@as(usize, 2), atlases.openCount());
    engine.takeUploads();
    atlases.collect(&engine);
    try std.testing.expectEqual(@as(usize, 2), atlases.openCount());
    // The hud follows: the en pack retires once, and closes only after a take retires its last atlas.
    try std.testing.expect((try atlases.switchTo(&engine, hud, "ja")).status == .loaded);
    try std.testing.expect(engine.serving("GKGA-1-ja") and !engine.serving("GKGA-1-en"));
    atlases.collect(&engine);
    try std.testing.expectEqual(@as(usize, 2), atlases.openCount());
    engine.takeUploads();
    atlases.collect(&engine);
    try std.testing.expectEqual(@as(usize, 1), atlases.openCount());

    // All or nothing: a missing pack or a stale atlas leaves the live ones in place, and opens nothing.
    try std.testing.expectError(error.NotFound, atlases.switchTo(&engine, menu, "vi"));
    engine.stale = true;
    try std.testing.expect((try atlases.switchTo(&engine, hud, "en")).status == .stale_raster);
    engine.stale = false;
    try std.testing.expect(engine.serving("GKGA-0-ja") and engine.serving("GKGA-1-ja"));
    try std.testing.expectEqual(@as(usize, 1), atlases.openCount());

    try std.testing.expect(atlases.unload(&engine, hud));
    try std.testing.expect(!atlases.unload(&engine, hud));
    atlases.collect(&engine);
    try std.testing.expectEqual(@as(usize, 1), atlases.openCount());
    try std.testing.expect(atlases.unload(&engine, menu));
    atlases.collect(&engine);
    try std.testing.expectEqual(@as(usize, 1), atlases.openCount());
    engine.takeUploads();
    atlases.collect(&engine);
    try std.testing.expectEqual(@as(usize, 0), atlases.openCount());

    // deinit unloads what it loaded and frees its packs, borrowed or not (the engine takes no uploads after it).
    var other: host.asset_pack.GlyphAtlases = .{ .allocator = a };
    _ = try other.switchTo(&engine, menu, "en");
    try std.testing.expect(engine.serving("GKGA-0-en"));
    other.deinit(&engine);
    try std.testing.expect(!engine.serving("GKGA-0-en"));
}

test "openKeyed verifies, unseals in place and reads the exact bytes; open leaves sealed entries locked" {
    if (builtin.abi.isAndroid()) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const key: gk_assets.Key = @splat(0x33);
    const prices = gk_assets.idOfPath("economy/prices.table.json");
    const note = gk_assets.idOfPath("note.raw");
    const bytes = try gk_assets.buildSealed(a, &.{
        .{ .id = prices, .kind = .config_table, .payload = "PRICES-MARKER sword=100", .seal = true },
        .{ .id = note, .kind = .raw, .payload = "plain" },
    }, &key);
    defer a.free(bytes);
    try tmp.dir.writeFile(io, .{ .sub_path = "sealed.gkpack", .data = bytes });

    // The forgery: the sealed bit cleared, plain text written, both hashes redone. No key needed.
    const forged = try a.dupe(u8, bytes);
    defer a.free(forged);
    const index: usize = if (std.mem.readInt(u64, forged[gk_assets.header_size..][0..8], .little) == prices) 0 else 1;
    const row = gk_assets.header_size + index * gk_assets.entry_size;
    const offset = std.mem.readInt(u64, forged[row + 8 ..][0..8], .little);
    const size = std.mem.readInt(u64, forged[row + 16 ..][0..8], .little);
    @memset(forged[offset..][0..size], 0);
    @memcpy(forged[offset..][0..11], "FORGED-LIES");
    std.mem.writeInt(u16, forged[row + 34 ..][0..2], 0, .little);
    std.mem.writeInt(u64, forged[row + 24 ..][0..8], gk_assets.contentHash(forged[offset..][0..size]), .little);
    std.mem.writeInt(u64, forged[24..32], std.hash.XxHash3.hash(0, forged[gk_assets.header_size..][0 .. 2 * gk_assets.entry_size]), .little);
    try tmp.dir.writeFile(io, .{ .sub_path = "forged.gkpack", .data = forged });

    // The marker forgery: plain text behind the unsealed marker, the sealed bit left set, both hashes redone.
    const marked = try a.dupe(u8, bytes);
    defer a.free(marked);
    @memset(marked[offset..][0..size], 0);
    @memcpy(marked[offset + 40 ..][0..8], "UNSEALED");
    @memcpy(marked[offset + 48 ..][0..11], "FORGED-LIES");
    std.mem.writeInt(u64, marked[row + 24 ..][0..8], gk_assets.contentHash(marked[offset..][0..size]), .little);
    std.mem.writeInt(u64, marked[24..32], std.hash.XxHash3.hash(0, marked[gk_assets.header_size..][0 .. 2 * gk_assets.entry_size]), .little);
    try tmp.dir.writeFile(io, .{ .sub_path = "marked.gkpack", .data = marked });

    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    try host.assets.init(root);
    defer host.assets.deinit();

    var closed = try host.asset_pack.Pack.open(a, "sealed.gkpack");
    defer closed.close();
    try std.testing.expectError(error.Sealed, closed.payload(prices, .config_table));
    try std.testing.expectEqualStrings("plain", try closed.payload(note, .raw));

    var pack = try host.asset_pack.Pack.openKeyed(a, "sealed.gkpack", &key, &.{prices});
    defer pack.close();
    try pack.verify();
    try std.testing.expectEqualStrings("PRICES-MARKER sword=100", try pack.payload(prices, .config_table));
    try std.testing.expectEqualStrings("PRICES-MARKER sword=100", try pack.payloadSealed(prices, .config_table));
    try std.testing.expectEqualStrings("plain", try pack.payload(note, .raw));
    try std.testing.expectError(error.NotSealed, pack.payloadSealed(note, .raw));

    const wrong: gk_assets.Key = @splat(0x34);
    try std.testing.expectError(error.AuthenticationFailed, host.asset_pack.Pack.openKeyed(a, "sealed.gkpack", &wrong, &.{prices}));
    // The forged pack parses and verifies, and only the expected-sealed list catches it.
    var plain_open = try host.asset_pack.Pack.open(a, "forged.gkpack");
    defer plain_open.close();
    try plain_open.verify();
    try std.testing.expectError(error.NotSealed, host.asset_pack.Pack.openKeyed(a, "forged.gkpack", &key, &.{prices}));
    // A file that carries the unsealed marker is refused by every way in.
    try std.testing.expectError(error.BadSealedPayload, host.asset_pack.Pack.open(a, "marked.gkpack"));
    try std.testing.expectError(error.BadSealedPayload, host.asset_pack.Pack.openKeyed(a, "marked.gkpack", &key, &.{prices}));
    // The safe path is the only easy one: an empty list is an error, and so is an id the pack lacks.
    try std.testing.expectError(error.NoExpectedSealed, host.asset_pack.Pack.openKeyed(a, "sealed.gkpack", &key, &.{}));
    try std.testing.expectError(error.NotFound, host.asset_pack.Pack.openKeyed(a, "sealed.gkpack", &key, &.{ prices, 12345 }));
}
