const std = @import("std");
const host = @import("gabkit_host");
const app_id = "dev.gabkit.consumer";
const stress_id = "dev.gabkit.textstress";
const Identity = @FieldType(host.AndroidApkOptions, "identity");
const icons: @FieldType(Identity, "icons") = &.{
    .{ .density = .mdpi, .path = "icons/mdpi.png" },
    .{ .density = .hdpi, .path = "icons/hdpi.png" },
    .{ .density = .xhdpi, .path = "icons/xhdpi.png" },
    .{ .density = .xxhdpi, .path = "icons/xxhdpi.png" },
    .{ .density = .xxxhdpi, .path = "icons/xxxhdpi.png" },
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.option(std.builtin.OptimizeMode, "optimize", "Consumer optimization") orelse .safe;
    const dep = b.dependency("gabkit_host", .{ .target = target, .optimize = optimize });
    const host_module = dep.module("gk_host");
    const ui = host_module.import_table.get("gk_ui").?;
    const text = host_module.import_table.get("gk_ui_text").?;
    if (ui.import_table.get("gk_ui_text_api").? != text.import_table.get("gk_ui_text_api").?)
        @panic("gk_ui and gk_ui_text must share the consumer's text API module");
    const game = mobileGame(b, dep, target, optimize);
    if (target.result.abi.isAndroid()) {
        const lib = host.addMobileApp(b, host_module, game);
        lib.root_module.strip = b.option(bool, "cross-strip", "Strip the Android library") orelse lib.root_module.strip;
        b.installArtifact(lib);
    } else {
        b.installBinFile("assets/fixture/message.txt", "fixture/message.txt");
        game.addImport("gk_host", host_module);
        game.omit_frame_pointer = false;
        const exe = b.addExecutable(.{ .name = "consumer", .root_module = game });
        if (target.result.os.tag == .linux) {
            exe.build_id = .sha1;
            exe.use_lld = true;
            exe.use_llvm = true;
        }
        b.installArtifact(exe);
    }

    const apk = host.addAndroidApk(b, dep, .{
        .optimize = optimize,
        .native_step = b.step("apk-modules", "Build the APK game for both ABIs without packaging"),
        .create_game = apkGame,
        .assets = b.path("assets"),
        .identity = .{
            .application_id = app_id,
            .label = "GabKit Consumer",
            .version_code = 1,
            .version_name = "1.0",
            .icons = icons,
        },
    });
    b.step("apk", "Build and install the signed consumer APK").dependOn(
        &b.addInstallFile(apk, app_id ++ ".apk").step,
    );

    const stress_apk = host.addAndroidApk(b, dep, .{
        .optimize = .fast,
        .create_game = stressGame,
        .assets = b.path("text-stress-assets"),
        .symbols_dir = "text-stress-symbols",
        .identity = .{
            .application_id = stress_id,
            .label = "GabKit Text Stress",
            .version_code = 1,
            .version_name = "1.0",
            .orientation = .portrait,
            .icons = icons,
        },
    });
    b.step("text-stress-apk", "Build and install the signed Android text stress APK").dependOn(
        &b.addInstallFile(stress_apk, stress_id ++ ".apk").step,
    );

    const smoke = host.addAndroidSmoke(b, dep, .{
        .apk = apk,
        .app_id = app_id,
        .expect_logs = &.{ "GabKit first frame submitted", "GabKit asset (23 bytes): GabKit asset round trip" },
        .lifecycle_logs = .{
            .background = "GabKit lifecycle .background",
            .foreground = "GabKit lifecycle .foreground",
            .resumed = "GabKit resumed frame submitted",
        },
        .artifacts = dep.path("artifacts"),
    });
    b.step("android-smoke", "Install and exercise the APK in an isolated Android emulator").dependOn(smoke);
}

fn mobileGame(b: *std.Build, dep: *std.Build.Dependency, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Module {
    return b.createModule(.{
        .root_source_file = dep.path("example/mobile.zig"),
        .target = target,
        .optimize = optimize,
    });
}

fn apkGame(
    b: *std.Build,
    dep: *std.Build.Dependency,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    modules: host.AndroidApkModules,
) *std.Build.Module {
    const example = mobileGame(b, dep, target, optimize);
    example.addImport("gk_host", modules.gk_host);
    example.omit_frame_pointer = false;
    const abi_dep = b.dependency("gabkit_host", .{ .target = target, .optimize = optimize });
    return b.createModule(.{
        .root_source_file = b.addWriteFiles().add("apk_game.zig",
            \\const example = @import("example");
            \\pub const panic = example.panic;
            \\comptime {
            \\    _ = example;
            \\    _ = @import("host_from_dependency").sdl.SDL_Log;
            \\}
        ),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "example", .module = example },
            .{ .name = "host_from_dependency", .module = abi_dep.module("gk_host") },
        },
    });
}

fn stressGame(
    b: *std.Build,
    dep: *std.Build.Dependency,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    _: host.AndroidApkModules,
) *std.Build.Module {
    const core = dep.builder.dependency("gabkit", .{ .target = target, .optimize = optimize });
    return b.createModule(.{
        .root_source_file = dep.path("tools/text-stress-android.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "gk_rng", .module = core.module("gk_rng") }},
    });
}
