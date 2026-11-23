//! A UI bundle baked by `gk-asset-bake` through `addAssets` (in the Zig build cache): the pack holds the `.uib` and the
//! font catalog under the generated ids, the `.uib` decodes, and the generated bindings compile against `gk_ui`.

const std = @import("std");
const ui = @import("gk_ui");
const gk_assets = @import("gk_assets");
const ids = @import("assets");

const pack_file = @embedFile("main.gkpack");
const pack_bytes: [pack_file.len]u8 align(gk_assets.alignment) = pack_file.*;

test "the ui bundle is in the pack and decodes" {
    const pack = try gk_assets.Pack.parse(&pack_bytes);
    try pack.verify();
    const bundle = pack.findKind(ids.Ui.menu.id(), .ui) orelse return error.MissingUi;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const model = try ui.uib.read(std.testing.allocator, arena_state.allocator(), bundle.payload);
    try std.testing.expect(model.documents.len > 0);
    const fonts = pack.findKind(gk_assets.subId(ids.Ui.menu.id(), "fonts"), .ui_fonts) orelse return error.MissingFonts;
    try std.testing.expect(fonts.payload.len > 0);
}

test "the generated bindings compile against gk_ui" {
    try std.testing.expect(ids.ui_menu.content_hash != 0);
    _ = ids.ui_menu.screens.List;
}
