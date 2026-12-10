//! gk-asset-bake: the stock executable (usage in `cli.zig`).
//!
//! It links GabKit's demo config schemas (`tools/bake/demo_schema.zig`) and the built-in scene components only. A game
//! with its own table schemas builds its own executable around `root.zig` and passes its `TableDef`s (docs/assets.md); a
//! game with scene components passes its types file to `addAssets`, which builds `scene_main.zig` with it.

const std = @import("std");
const bake = @import("root.zig");
const demo = @import("demo_schema");

pub const std_options: std.Options = .{ .logFn = bake.diag.logFn };

const table_defs = [_]bake.tables.TableDef{
    bake.tables.tableDef(demo.Faction),
    bake.tables.tableDef(demo.Skill),
    bake.tables.tableDef(demo.Unit),
};

pub fn main(init: std.process.Init) !void {
    return bake.cli.main(init, .{ .tables = &table_defs });
}
