//! The 2D post, lights and shadow2d measurement APK (GKIT-115.33, tools/perf2d.zig): `zig build` here installs `dev.gabkit.devrun.apk`
//! (an application id the test phone already has), the timing build: Fast, frame profiler on (per-pass GPU timing), agent control off, arm64 only.
const std = @import("std");
const host = @import("gabkit_host");
const app_id = "dev.gabkit.devrun";
const Identity = @FieldType(host.AndroidApkOptions, "identity");
const icons: @FieldType(Identity, "icons") = &.{
    .{ .density = .mdpi, .path = "icons/mdpi.png" },
    .{ .density = .hdpi, .path = "icons/hdpi.png" },
    .{ .density = .xhdpi, .path = "icons/xhdpi.png" },
    .{ .density = .xxhdpi, .path = "icons/xxhdpi.png" },
    .{ .density = .xxxhdpi, .path = "icons/xxxhdpi.png" },
};

pub fn build(b: *std.Build) void {
    const dep = b.dependency("gabkit_host", .{ .target = b.graph.host, .optimize = .fast });
    const apk = host.addAndroidApk(b, dep, .{
        .optimize = .fast,
        .host = .{ .profiler = true },
        .abis = &.{.arm64_v8a},
        .create_game = game,
        .symbols_dir = "perf2d-symbols",
        .identity = .{
            .application_id = app_id,
            .label = "GabKit Device Run",
            .version_code = 1,
            .version_name = "1.0",
            .orientation = .portrait,
            .icons = icons,
        },
    });
    b.getInstallStep().dependOn(&b.addInstallFile(apk, app_id ++ ".apk").step);
}

fn game(
    b: *std.Build,
    dep: *std.Build.Dependency,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    modules: host.AndroidApkModules,
) *std.Build.Module {
    return b.createModule(.{
        .root_source_file = dep.path("tools/perf2d.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "gk_host", .module = modules.gk_host }},
    });
}
