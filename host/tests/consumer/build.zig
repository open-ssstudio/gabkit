const std = @import("std");
const host = @import("gabkit_host");
const app_id = "dev.gabkit.consumer";

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.option(std.builtin.OptimizeMode, "optimize", "Consumer optimization") orelse .safe;
    const dep = b.dependency("gabkit_host", .{ .target = target, .optimize = optimize });
    const host_module = dep.module("gk_host");
    const game = mobileGame(b, dep, target, optimize);
    if (target.result.abi.isAndroid()) {
        const lib = host.addMobileApp(b, host_module, game);
        lib.root_module.strip = b.option(bool, "cross-strip", "Strip the Android library") orelse lib.root_module.strip;
        b.installArtifact(lib);
    } else {
        game.addImport("gk_host", host_module);
        b.installArtifact(b.addExecutable(.{ .name = "consumer", .root_module = game }));
    }

    const apk = host.addAndroidApk(b, dep, .{
        .optimize = optimize,
        .create_game = mobileGame,
        .identity = .{
            .application_id = app_id,
            .label = "GabKit Consumer",
            .version_code = 1,
            .version_name = "1.0",
            .icons = &.{
                .{ .density = .mdpi, .path = "icons/mdpi.png" },
                .{ .density = .hdpi, .path = "icons/hdpi.png" },
                .{ .density = .xhdpi, .path = "icons/xhdpi.png" },
                .{ .density = .xxhdpi, .path = "icons/xxhdpi.png" },
                .{ .density = .xxxhdpi, .path = "icons/xxxhdpi.png" },
            },
        },
    });
    b.step("apk", "Build and install the signed consumer APK").dependOn(
        &b.addInstallFile(apk, app_id ++ ".apk").step,
    );

    const smoke = b.addSystemCommand(&.{"python3"});
    smoke.addFileArg(dep.path("scripts/android-smoke.py"));
    smoke.addFileArg(apk);
    smoke.addArg(app_id);
    smoke.addDirectoryArg2(.cache_root, .{ .make_absolute = true });
    smoke.addDirectoryArg2(dep.path("artifacts"), .{ .make_absolute = true });
    smoke.has_side_effects = true;
    b.step("android-smoke", "Install and exercise the consumer in an isolated Android emulator").dependOn(&smoke.step);
}

fn mobileGame(b: *std.Build, dep: *std.Build.Dependency, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Module {
    return b.createModule(.{
        .root_source_file = dep.path("example/mobile.zig"),
        .target = target,
        .optimize = optimize,
    });
}
