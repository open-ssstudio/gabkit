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
