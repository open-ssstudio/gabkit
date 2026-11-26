//! Compile-only: a consumer imports the optional environment module through the dependency (`dep.module("gk_env3d")`), next to `gk_host`.
const std = @import("std");
const gpu = @import("gk_host").gpu;
const env3d = @import("gk_env3d");

pub fn main() !void {
    var fx = env3d.GroundFogEffect.init(std.heap.page_allocator);
    var rain_fx = env3d.RainEffect.init();
    const settings: env3d.GroundFog3d = .{};
    const rain: env3d.Rain3d = .{};
    const effects = [_]gpu.SceneEffect3d{ rain_fx.effect(&rain), fx.effect(&settings) };
    const wet: gpu.Wet3d = rain.wetFor(.{});
    std.debug.print("env3d: {d} effects, wet {d}, field window {d}\n", .{ effects.len, wet.intensity, env3d.field_max_stamps });
}
