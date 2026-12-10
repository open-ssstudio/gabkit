//! The asset baker as a library: `run` is what `gk-asset-bake` calls. A game that needs its own config table schemas
//! builds its own baker executable around this with `Options.tables`.
pub const lib = @import("lib.zig");
pub const run = lib.run;
pub const Options = lib.Options;
pub const Outcome = lib.Outcome;
pub const executableIdentity = lib.executableIdentity;
pub const Status = lib.Status;
pub const tables = @import("tables.zig");
pub const seal_tool = @import("seal_tool.zig");
pub const settings = @import("settings.zig");
pub const project = @import("project.zig");
pub const cache = @import("cache.zig");
pub const diag = @import("diag.zig");
pub const gen = @import("gen.zig");
pub const outputs = @import("outputs.zig");
pub const kinds = @import("kinds.zig");
/// The scene kind (docs/scene.md): `sceneDef(components)` for a baker with a game's scene component types.
pub const scene_bake = @import("scene_bake.zig");
/// The command line of `gk-asset-bake`, for a game's own baker executable.
pub const cli = @import("cli.zig");
pub const mesh_bake = kinds.mesh_bake;

test {
    const testing = @import("std").testing;
    _ = @import("lib_test.zig");
    _ = @import("anim_test.zig");
    _ = @import("vat_test.zig");
    _ = @import("fixture_gltf.zig");
    _ = @import("scene_test.zig");
    inline for (.{ lib, tables, seal_tool, settings, project, cache, diag, gen, outputs, kinds, mesh_bake, scene_bake, cli }) |m| testing.refAllDecls(m);
}
