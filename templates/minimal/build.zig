const std = @import("std");
const host = @import("gabkit_host");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.option(std.builtin.OptimizeMode, "optimize", "Optimization mode") orelse .safe;
    const dep = b.dependency("gabkit_host", .{ .target = target, .optimize = optimize });
    const host_module = dep.module("gk_host");
    // `addGame` calls `create_game` once per profile, so options are declared here and reach `desktopGame` through a file-level var.
    const options = b.addOptions();
    options.addOption(bool, "cheats", b.option(bool, "cheats", "Compile the debug cheats (an example option)") orelse false);
    build_options = options.createModule();

    if (target.result.abi.isAndroid()) {
        b.installArtifact(host.addMobileApp(b, host_module, gameModule(b, target, optimize, host_module)));
    } else {
        // Two fixed profiles and the dev-loop steps `dev`, `dev-build`, `check`, `release`, `gk-ctl`, `gk-ctl-bin`, `gk-prof`, `gk-prof-bin`
        // (docs/dev-loop.md); `-Doptimize` above only sizes the Android builds.
        const game = host.addGame(b, .{ .name = "minimal", .target = target, .create_game = desktopGame });
        // The baked pack goes beside each profile (`zig-out/assets`, `zig-out/dev/assets`), where the game's asset root `../assets` finds it.
        game.installAssets(b, desktop_assets.?);
        b.getInstallStep().dependOn(game.release_step); // the default step installs the release profile and its assets
        const run = b.addRunArtifact(game.release);
        run.step.dependOn(b.getInstallStep());
        run.addPassthruArgs();
        b.step("run", "Run the release build (zig build run -- <game arguments>)").dependOn(&run.step);
    }

    const apk = host.addAndroidApk(b, dep, .{
        .optimize = optimize,
        .native_step = b.step("apk-modules", "Build the native libraries for both ABIs without packaging"),
        .create_game = apkGame,
        .assets = b.path("assets"),
        .identity = .{
            .application_id = "dev.gabkit.minimal",
            .label = "GabKit Minimal",
            .version_code = 1,
            .version_name = "0.3.0-rc.2",
            .icons = &.{.{ .density = .xxxhdpi, .path = "icons/icon.png" }},
        },
    });
    b.step("apk", "Build the signed debug APK").dependOn(&b.addInstallFile(apk, "minimal.apk").step);
}

fn gameModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, host_module: *std.Build.Module) *std.Build.Module {
    return b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "gk_host", .module = host_module }},
    });
}

/// Set in `build()` before `addGame`; the game reads it as `@import("build_options")`.
var build_options: *std.Build.Module = undefined;

var desktop_assets: ?host.gabkit_build.BakedAssets = null;

fn desktopGame(b: *std.Build, dep: *std.Build.Dependency, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Module {
    const game = gameModule(b, target, optimize, dep.module("gk_host"));
    game.addImport("build_options", build_options);
    // Called once per profile: the second call shares the first one's bake and gets a typed-id module over this profile's own core.
    const core = dep.builder.dependency("gabkit", .{ .target = target, .optimize = optimize });
    const baked = host.gabkit_build.addAssets(b, core, .{ .source = b.path("assets"), .packs = &.{"main"} });
    game.addImport("assets", baked.zig_module);
    desktop_assets = baked;
    return game;
}

fn apkGame(
    b: *std.Build,
    _: *std.Build.Dependency,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    modules: host.AndroidApkModules,
) *std.Build.Module {
    return gameModule(b, target, optimize, modules.gk_host);
}
