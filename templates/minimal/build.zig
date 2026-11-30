const std = @import("std");
const host = @import("gabkit_host");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.option(std.builtin.OptimizeMode, "optimize", "Optimization mode") orelse .safe;
    const dep = b.dependency("gabkit_host", .{ .target = target, .optimize = optimize });
    const host_module = dep.module("gk_host");

    const game = gameModule(b, target, optimize, host_module);
    if (target.result.abi.isAndroid()) {
        b.installArtifact(host.addMobileApp(b, host_module, game));
    } else {
        const exe = b.addExecutable(.{ .name = "minimal", .root_module = game });
        if (target.result.os.tag == .linux) {
            exe.use_lld = true;
            exe.use_llvm = true;
        }
        b.installArtifact(exe);
        b.installBinFile("assets/hello.txt", "hello.txt");
        const run = b.addRunArtifact(exe);
        run.step.dependOn(b.getInstallStep());
        b.step("run", "Run the game").dependOn(&run.step);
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

fn apkGame(
    b: *std.Build,
    _: *std.Build.Dependency,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    modules: host.AndroidApkModules,
) *std.Build.Module {
    return gameModule(b, target, optimize, modules.gk_host);
}
