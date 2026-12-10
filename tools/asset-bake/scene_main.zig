//! gk-asset-bake built with a game's scene component types: `addAssets(.., .scene_components = b.path("src/scene_types.zig"))`
//! compiles this file with that one as `scene_components` (docs/scene.md "Game components"). It links no config table
//! schemas, as a game with its own schemas builds its own baker.

const std = @import("std");
const bake = @import("gk_asset_bake");
const types = @import("scene_components");

pub const std_options: std.Options = .{ .logFn = bake.diag.logFn };

const scenes = bake.scene_bake.sceneDef(types.components);

pub fn main(init: std.process.Init) !void {
    return bake.cli.main(init, .{ .scenes = &scenes });
}
