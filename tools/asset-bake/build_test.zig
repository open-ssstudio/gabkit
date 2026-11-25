//! Compiled by the build with the packs and generated module that `addAssets` produced inside the Zig build cache
//! (`tests/fixtures/assets-project`): the typed ids, the generated sources and the pack must agree.

const std = @import("std");
const gk_assets = @import("gk_assets");
const ids = @import("assets");
const gk_mesh = @import("gk_mesh");

const main_file = @embedFile("main.gkpack");
const boot_file = @embedFile("boot.gkpack");
const main_bytes: [main_file.len]u8 align(gk_assets.alignment) = main_file.*;
const boot_bytes: [boot_file.len]u8 align(gk_assets.alignment) = boot_file.*;

fn packOf(which: ids.Pack) !gk_assets.Pack {
    return gk_assets.Pack.parse(switch (which) {
        .main => &main_bytes,
        .boot => &boot_bytes,
    });
}

test "every generated entry is in its pack under its id" {
    for (ids.entries) |e| {
        const pack = try packOf(e.pack);
        try pack.verify();
        try std.testing.expect(pack.find(e.id) != null);
        try std.testing.expectEqual(gk_assets.idOfPath(e.path), e.id);
    }
    try std.testing.expectEqual(@as(usize, 16), ids.entries.len);
}

test "typed ids are the path hashes and name the right kinds" {
    const main = try packOf(.main);
    const boot = try packOf(.boot);
    try std.testing.expectEqual(gk_assets.idOfPath("textures/hero.png"), ids.Texture.hero.id());
    try std.testing.expect(main.findKind(ids.Texture.hero.id(), .texture) != null);
    try std.testing.expect(main.findKind(ids.SpriteSet.hero.id(), .sprite_set) != null);
    try std.testing.expect(main.findKind(ids.Loc.ui.id(), .loc) != null);
    try std.testing.expect(boot.findKind(ids.Audio.music.id(), .audio) != null);
    try std.testing.expect(boot.findKind(ids.Raw.blob.id(), .raw) != null);
    // An id from another pack is not found here.
    try std.testing.expect(main.find(ids.Audio.click.id()) == null);
}

test "meshes are in the main pack under typed ids and parse" {
    const main = try packOf(.main);
    const cube_entry = main.findKind(ids.Mesh.cube.id(), .mesh).?;
    const cube = try gk_mesh.Mesh.parse(cube_entry.payload);
    try std.testing.expectEqual(@as(u32, 2), cube.node_count);
    try std.testing.expectEqual(@as(u32, 1), cube.mesh_count);
    try std.testing.expectEqual(@as(u32, 1), cube.image_count);
    const two = try gk_mesh.Mesh.parse(main.findKind(ids.Mesh.two_materials.id(), .mesh).?.payload);
    try std.testing.expectEqual(@as(u32, 2), two.primitive_count);
    try std.testing.expectEqual(@as(u32, 2), two.material_count);
    try std.testing.expect(main.findKind(ids.Mesh.bare.id(), .mesh) != null);
}

test "generated per-asset sources are importable" {
    try std.testing.expect(std.enums.values(ids.config_table_factions.FactionId).len > 0);
    _ = ids.config_constants_balance;
    _ = ids.loc_ui;
    _ = ids.sprite_set_hero;
}
