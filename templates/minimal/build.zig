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
        // Two fixed profiles and the dev-loop steps `dev`, `dev-build`, `release`, `gk-ctl`, `gk-ctl-bin`, `gk-prof` (docs/dev-loop.md);
        // `-Doptimize` above only sizes the Android builds. The default step installs the release profile.
        const game = host.addGame(b, .{ .name = "minimal", .target = target, .create_game = desktopGame });
        b.installArtifact(game.release);
        // The game reads hello.txt beside its binary: one copy per profile (`.bin` for release, `game.dev_bin` for dev).
        const release_asset = b.addInstallBinFile(b.path("assets/hello.txt"), "hello.txt");
        b.getInstallStep().dependOn(&release_asset.step);
        game.release_step.dependOn(&release_asset.step);
        const dev_asset = b.addInstallFileWithDir(b.path("assets/hello.txt"), game.dev_bin, "hello.txt");
        dev_asset.step.dependOn(game.marker); // it reads a file the edits change: the marker stamps first
        game.dev_build.dependOn(&dev_asset.step);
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
            .version_name = "0.1.0",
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

fn desktopGame(b: *std.Build, dep: *std.Build.Dependency, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Module {
    const game = gameModule(b, target, optimize, dep.module("gk_host"));
    game.addImport("build_options", build_options);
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
