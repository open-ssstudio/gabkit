//! Compile-only: a consumer imports the optional environment module through the dependency (`dep.module("gk_env3d")`), next to `gk_host`.
const std = @import("std");
const gpu = @import("gk_host").gpu;
const env3d = @import("gk_env3d");

pub fn main() !void {
    var fx = env3d.GroundFogEffect.init(std.heap.page_allocator);
    const settings: env3d.GroundFog3d = .{};
    const effects = [_]gpu.SceneEffect3d{fx.effect(&settings)};
    std.debug.print("env3d: {d} effect, field window {d}\n", .{ effects.len, env3d.field_max_stamps });
}
