const std = @import("std");

const GpuMode = enum { auto, finish, query };

const android_triple = "aarch64-linux-android";

pub fn build(b: *std.Build) void {
    const optimize = b.option(std.builtin.Optimize, "optimize", "Optimize mode (default fast: this is a benchmark)") orelse .fast;
    const host_target = b.standardTargetOptions(.{});
    const gpu_mode = b.option(GpuMode, "gpu", "GPU timing: auto (timer query if present, else glFinish), finish, query (default auto)") orelse .auto;
    const android_api = b.option(u32, "android-api", "Android API level of the NDK sysroot to link against (default 29)") orelse 29;
    const home = b.graph.environ_map.get("HOME") orelse ".";
    const sdk = b.option([]const u8, "sdk", "Android SDK root (default $ANDROID_HOME, else ~/Android/Sdk)") orelse
        b.graph.environ_map.get("ANDROID_HOME") orelse b.fmt("{s}/Android/Sdk", .{home});
    const ndk = b.option([]const u8, "ndk", "Android NDK root (default $ANDROID_NDK_HOME, else <sdk>/ndk/27.1.12297006)") orelse
        b.graph.environ_map.get("ANDROID_NDK_HOME") orelse b.fmt("{s}/ndk/27.1.12297006", .{sdk});
    const version_code = b.option(u32, "version-code", "APK versionCode (default 1); versionName is bench-<code>") orelse 1;
    const content = b.option([]const u8, "snkrx-content", "snkrx Content dir: desktop reads art from it, the APK copies it (default ~/ws/snkrx-inspr/src/Snapback.Desktop/Content)") orelse
        b.fmt("{s}/ws/snkrx-inspr/src/Snapback.Desktop/Content", .{home});
    const build_tools = b.option([]const u8, "build-tools", "Android build-tools version (default 35.0.0)") orelse "35.0.0";

    const bench_options = b.addOptions();
    bench_options.addOption([]const u8, "gpu_mode", @tagName(gpu_mode));
    bench_options.addOption([]const u8, "content_dir", content);

    // ── desktop: same code on Linux (raylib GLFW, Wayland backend, as gum does) ──────────
    const raylib_dep = b.dependency("raylib", .{
        .target = host_target,
        .optimize = optimize,
        .raudio = false,
        .rmodels = false,
        .linux_display_backend = .Wayland,
        .config = "-DSUPPORT_FILEFORMAT_JPG=1", // arena_mossbank.jpg; raylib builds without JPG by default
    });
    const desktop = b.addExecutable(.{
        .name = "rbench",
        .root_module = appModule(b, host_target, optimize, bench_options, raylib_dep, null),
    });
    b.installArtifact(desktop);
    const run = b.addRunArtifact(desktop);
    run.has_side_effects = true;
    b.step("run", "Run the benchmark on the desktop (GLFW)").dependOn(&run.step);

    // ── android: NativeActivity shared library, then aapt2 + zipalign + apksigner ────────
    const sysroot = b.fmt("{s}/toolchains/llvm/prebuilt/linux-x86_64/sysroot", .{ndk});
    const android_target = b.resolveTargetQuery(std.Target.Query.parse(.{ .arch_os_abi = android_triple }) catch unreachable);
    const android_info: AndroidInfo = .{ .ndk = ndk, .sysroot = sysroot, .api = android_api };
    const lib = b.addLibrary(.{
        .linkage = .dynamic,
        .name = "rbench",
        .root_module = appModule(b, android_target, optimize, bench_options, raylib_dep, android_info),
    });
    // Link bionic through a libc file pointing at the NDK sysroot at the chosen API (same approach as gabkit's `cross`).
    const libc_text = b.fmt(
        "include_dir={0s}/usr/include\nsys_include_dir={0s}/usr/include/{1s}\ncrt_dir={0s}/usr/lib/{1s}/{2d}\n" ++
            "cc_dir={0s}/usr/lib/{1s}/{2d}\nmsvc_lib_dir=\nkernel32_lib_dir=\ndarwin_sdk_dir=\n",
        .{ sysroot, android_triple, android_api },
    );
    lib.setLibCFile(b.addWriteFiles().add("aarch64-linux-android.libc", libc_text));
    const install_lib = b.addInstallArtifact(lib, .{ .dest_dir = .{ .override = .{ .custom = "android/arm64-v8a" } } });
    b.step("android-lib", "Build librbench.so for arm64-v8a").dependOn(&install_lib.step);

    const apk_path = "artifacts/rbench.apk"; // relative to the package root: every script step runs with cwd there
    const pkg = b.addSystemCommand(&.{"sh"});
    pkg.addFileArg(b.path("scripts/package-apk.sh"));
    pkg.addFileArg(lib.getEmittedBin());
    pkg.addArgs(&.{ sdk, build_tools, "35" });
    pkg.addArgs(&.{ "artifacts", "android", apk_path, b.fmt("{d}", .{version_code}), content });
    pkg.setCwd(b.path("."));
    pkg.has_side_effects = true;
    pkg.step.dependOn(&install_lib.step);
    b.step("apk", "Build the signed, zipaligned APK (artifacts/rbench.apk)").dependOn(&pkg.step);

    const install = b.addSystemCommand(&.{ "adb", "install", "-r", apk_path });
    install.setCwd(b.path("."));
    install.has_side_effects = true;
    install.step.dependOn(&pkg.step);
    const launch = b.addSystemCommand(&.{ "adb", "shell", "am", "start", "-n", "com.ssstudio.resss02/android.app.NativeActivity" });
    launch.has_side_effects = true;
    launch.step.dependOn(&install.step);
    b.step("install-apk", "adb install -r the APK and launch it").dependOn(&launch.step);
}

const AndroidInfo = struct { ndk: []const u8, sysroot: []const u8, api: u32 };

fn appModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
    bench_options: *std.Build.Step.Options,
    raylib_dep: *std.Build.Dependency,
    android: ?AndroidInfo,
) *std.Build.Module {
    const translate = b.addTranslateC(.{
        .root_source_file = b.path("src/c.h"),
        .target = target,
        .optimize = optimize,
    });
    translate.addIncludePath(raylib_dep.path("src"));

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const rl_c = translate.createModule();
    mod.addImport("rl", rl_c);
    mod.addImport("bench_options", bench_options.createModule());

    if (android) |a| {
        // raylib 6.2's own Android path writes a libc file that Zig 0.17 rejects (missing darwin_sdk_dir) and pins API 24,
        // so its C sources are compiled straight into this module instead; the flags mirror its build.zig.
        const src = raylib_dep.path("src");
        mod.addIncludePath(src);
        mod.addIncludePath(raylib_dep.path("src/platforms"));
        for ([_][]const u8{ "PLATFORM_ANDROID", "GRAPHICS_API_OPENGL_ES2", "_GNU_SOURCE" }) |m| mod.addCMacro(m, "");
        mod.addCMacro("SUPPORT_MODULE_RSHAPES", "1");
        mod.addCMacro("SUPPORT_MODULE_RTEXTURES", "1");
        mod.addCMacro("SUPPORT_MODULE_RTEXT", "1");
        mod.addCMacro("SUPPORT_MODULE_RMODELS", "0");
        mod.addCMacro("SUPPORT_MODULE_RAUDIO", "0");
        mod.addCSourceFiles(.{
            .root = src,
            .files = &.{ "rcore.c", "rshapes.c", "rtextures.c", "rtext.c" },
            // raylib expects the linker to --wrap=fopen so its APK-asset reader (__wrap_fopen) sees every fopen; redirect at compile time instead.
            .flags = &.{ "-std=c99", "-fno-sanitize=undefined", "-Dfopen=__wrap_fopen", "-DSUPPORT_FILEFORMAT_JPG=1" },
        });
        const lib_dir = b.fmt("{s}/usr/lib/{s}/{d}", .{ a.sysroot, android_triple, a.api });
        mod.addLibraryPath(.{ .cwd_relative = lib_dir });
        mod.linkSystemLibrary("EGL", .{});
        mod.linkSystemLibrary("GLESv2", .{});
        mod.linkSystemLibrary("log", .{});
        mod.linkSystemLibrary("android", .{});
        // raylib's Android platform defines android_main() but expects the app to compile the NDK glue.
        const glue_dir = b.fmt("{s}/sources/android/native_app_glue", .{a.ndk});
        mod.addIncludePath(.{ .cwd_relative = glue_dir });
        mod.addCSourceFile(.{
            .file = .{ .cwd_relative = b.fmt("{s}/android_native_app_glue.c", .{glue_dir}) },
            .flags = &.{"-fno-sanitize=undefined"},
        });
    } else {
        const raylib_lib = raylib_dep.artifact("raylib");
        mod.linkLibrary(raylib_lib);
        // Distros without the GL dev package ship only libGL.so.1; raylib links `-lGL`, so provide a local
        // symlink dir (artifacts/syslibs, git-ignored) when the real libGL.so is missing. Same trick as gum.
        const gl_link = b.addSystemCommand(&.{
            "sh", "-c",
            \\mkdir -p artifacts/syslibs
            \\for d in /usr/lib64 /usr/lib/x86_64-linux-gnu /usr/lib /lib64; do
            \\  [ -e $d/libGL.so ] && exit 0
            \\done
            \\for d in /usr/lib64 /usr/lib/x86_64-linux-gnu /usr/lib /lib64; do
            \\  [ -e $d/libGL.so.1 ] && ln -sf $d/libGL.so.1 artifacts/syslibs/libGL.so && exit 0
            \\done
            \\exit 0
        });
        gl_link.setCwd(b.path("."));
        raylib_lib.step.dependOn(&gl_link.step);
        raylib_lib.root_module.addLibraryPath(b.path("artifacts/syslibs"));
        mod.addLibraryPath(b.path("artifacts/syslibs"));
        mod.linkSystemLibrary("GL", .{});
    }
    return mod;
}
