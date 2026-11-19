const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.option(std.builtin.OptimizeMode, "optimize", "Host tool optimization") orelse .fast;
    const test_step = b.step("test", "Test host timing, batching, uploads and shader artifacts");
    const shaders = b.step("shaders", "Regenerate the committed SPIR-V and MSL");
    const cross = b.step("cross", "Build and link mobile host targets");
    if (b.isRoot()) {
        // Only the run step needs these packages. Zig resolves them from its package cache.
        const glslang = b.lazyDependency("glslang", .{});
        const spirv_cross = b.lazyDependency("spirv_cross", .{});
        if (glslang != null and spirv_cross != null) {
            const generate = b.addSystemCommand(&.{"sh"});
            generate.addFileArg(b.path("scripts/shaders.sh"));
            generate.addDirectoryArg(glslang.?.path("."));
            generate.addDirectoryArg(spirv_cross.?.path("."));
            generate.has_side_effects = true;
            shaders.dependOn(&generate.step);
        }
    }
    const release = b.lazyDependency("sdl_release", .{});
    if (release == null) return;
    const native = addHost(b, target, optimize, release.?, null);
    b.modules.put(b.allocator, b.dupe("gk_host"), native.host) catch @panic("out of memory");
    if (!b.isRoot()) return;

    const debug = modules(b, target, .debug, release.?, null);
    const tests = b.addTest(.{ .root_module = debug.host });
    test_step.dependOn(&b.addRunArtifact(tests).step);

    const scene = b.createModule(.{
        .root_source_file = b.path("tools/scene.zig"),
        .imports = &.{
            .{ .name = "gk_host", .module = native.host },
            .{ .name = "gk_ui_bmfont", .module = native.ui.module("gk_ui_bmfont") },
        },
    });
    const shot = executable(b, native, "host-shot", "tools/shot.zig");
    shot.root_module.addImport("scene", scene);
    b.installArtifact(shot);
    const shot_run = b.addRunArtifact(shot);
    shot_run.addPassthruArgs();
    b.step("shot", "Render a UI element to PNG").dependOn(&shot_run.step);

    const sdf = executable(b, native, "host-sdf-shot", "tools/sdf-shot.zig");
    b.installArtifact(sdf);
    const sdf_run = b.addRunArtifact(sdf);
    sdf_run.addPassthruArgs();
    b.step("sdf-shot", "Render an offscreen SDF glyph fixture").dependOn(&sdf_run.step);

    const example = executable(b, native, "host-example", "example/main.zig");
    example.root_module.addImport("scene", scene);
    b.installArtifact(example);
    const example_run = b.addRunArtifact(example);
    example_run.addPassthruArgs();
    b.step("example", "Run the portrait example").dependOn(&example_run.step);

    const ndk = b.graph.environ_map.get("ANDROID_NDK_HOME") orelse
        b.fmt("{s}/Android/Sdk/ndk/27.1.12297006", .{b.graph.environ_map.get("HOME") orelse "."});
    addAndroid(b, cross, release.?, ndk, "aarch64-linux-android", "arm64-v8a");
    addAndroid(b, cross, release.?, ndk, "x86_64-linux-android", "x86_64");
    addIos(b, cross, release.?);
    b.step("android-java", "Install SDL's pinned Android Java glue").dependOn(&b.addInstallDirectory(.{
        .source_dir = release.?.path("android-project/app/src/main/java"),
        .install_dir = .prefix,
        .install_subdir = "android-java",
    }).step);
}

const Modules = struct { host: *std.Build.Module, ui: *std.Build.Dependency };

fn modules(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, release: *std.Build.Dependency, ndk: ?[]const u8) Modules {
    const gabkit = b.dependency("gabkit", .{ .target = target, .optimize = optimize });
    const ui = b.dependency("gabkit_ui", .{ .target = target, .optimize = optimize, .renderer = false, .text = false });
    const is_ios = target.result.os.tag == .ios;
    const translate = b.addTranslateC(.{
        .root_source_file = b.path("src/sdl.h"),
        .target = if (is_ios) b.graph.host else target,
        .optimize = optimize,
        .link_libc = true,
    });
    translate.addIncludePath(release.path("include"));
    if (ndk) |root| {
        translate.defineCMacro("_FORTIFY_SOURCE", "0");
        const sysroot = b.fmt("{s}/toolchains/llvm/prebuilt/linux-x86_64/sysroot", .{root});
        translate.addSystemIncludePath(.{ .cwd_relative = b.fmt("{s}/usr/include/{s}-linux-android", .{ sysroot, @tagName(target.result.cpu.arch) }) });
        translate.addSystemIncludePath(.{ .cwd_relative = b.fmt("{s}/usr/include", .{sysroot}) });
    }
    const sdl_api = translate.createModule();
    sdl_api.resolved_target = target;
    const host = b.createModule(.{
        .root_source_file = b.path("root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "sdl", .module = sdl_api },
            .{ .name = "gk_ui", .module = ui.module("gk_ui") },
            .{ .name = "gk_ui_policy", .module = gabkit.module("gk_ui_policy") },
        },
    });
    host.addIncludePath(release.path("include"));
    return .{ .host = host, .ui = ui };
}

fn addHost(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, release: *std.Build.Dependency, android: ?struct { ndk: []const u8, abi: []const u8 }) Modules {
    const m = modules(b, target, optimize, release, if (android) |a| a.ndk else null);
    const sdl = b.addSystemCommand(&.{"sh"});
    sdl.addFileArg(b.path("scripts/sdl.sh"));
    sdl.addDirectoryArg(release.path("."));
    sdl.setCwd(b.path("."));
    sdl.addArg(if (android) |a| b.fmt("artifacts/sdl-{s}", .{a.abi}) else "artifacts/sdl-native");
    m.host.addObjectFile(sdl.addOutputFileArg("libSDL3.a"));
    sdl.addFileArg(b.path("scripts/sdl-3.4.20.patch"));
    if (android) |a| {
        sdl.addArgs(&.{
            b.fmt("-DCMAKE_TOOLCHAIN_FILE={s}/build/cmake/android.toolchain.cmake", .{a.ndk}),
            b.fmt("-DANDROID_ABI={s}", .{a.abi}),
            "-DANDROID_PLATFORM=android-29",
            "-DANDROID_STL=none",
        });
        for ([_][]const u8{ "android", "log", "dl", "m" }) |name| m.host.linkSystemLibrary(name, .{ .use_pkg_config = .no });
    }
    return m;
}

fn executable(b: *std.Build, m: Modules, name: []const u8, path: []const u8) *std.Build.Step.Compile {
    const app = b.createModule(.{
        .root_source_file = b.path(path),
        .target = m.host.resolved_target.?,
        .optimize = m.host.optimize.?,
        .imports = &.{
            .{ .name = "gk_host", .module = m.host },
            .{ .name = "gk_ui", .module = m.ui.module("gk_ui") },
            .{ .name = "gk_ui_bmfont", .module = m.ui.module("gk_ui_bmfont") },
        },
    });
    return b.addExecutable(.{ .name = name, .root_module = app });
}

fn addAndroid(b: *std.Build, cross: *std.Build.Step, release: *std.Build.Dependency, ndk: []const u8, triple: []const u8, abi: []const u8) void {
    const target = b.resolveTargetQuery(std.Target.Query.parse(.{ .arch_os_abi = triple }) catch unreachable);
    const m = addHost(b, target, .safe, release, .{ .ndk = ndk, .abi = abi });
    const root = mobileModule(b, m.host);
    root.addIncludePath(release.path("include"));
    root.addCSourceFile(.{ .file = b.path("src/main_callbacks.c") });
    const sysroot = b.fmt("{s}/toolchains/llvm/prebuilt/linux-x86_64/sysroot", .{ndk});
    root.addLibraryPath(.{ .cwd_relative = b.fmt("{s}/usr/lib/{s}/29", .{ sysroot, triple }) });
    root.addLibraryPath(.{ .cwd_relative = b.fmt("{s}/usr/lib/{s}", .{ sysroot, triple }) });
    const lib = b.addLibrary(.{ .name = "main", .root_module = root, .linkage = .dynamic });
    lib.link_z_max_page_size = 16 * 1024;
    const libc = b.fmt(
        "include_dir={0s}/usr/include\nsys_include_dir={0s}/usr/include/{1s}\ncrt_dir={0s}/usr/lib/{1s}/29\n" ++
            "cc_dir={0s}/usr/lib/{1s}/29\nmsvc_lib_dir=\nkernel32_lib_dir=\ndarwin_sdk_dir=\n",
        .{ sysroot, triple },
    );
    lib.setLibCFile(b.addWriteFiles().add(b.fmt("{s}.libc", .{triple}), libc));
    cross.dependOn(&b.addInstallArtifact(lib, .{ .dest_dir = .{ .override = .{ .custom = b.fmt("cross/{s}", .{abi}) } } }).step);
}

fn mobileModule(b: *std.Build, host: *std.Build.Module) *std.Build.Module {
    return b.createModule(.{
        .root_source_file = b.path("example/mobile.zig"),
        .target = host.resolved_target.?,
        .optimize = host.optimize.?,
        .imports = &.{.{ .name = "gk_host", .module = host }},
    });
}

fn addIos(b: *std.Build, cross: *std.Build.Step, release: *std.Build.Dependency) void {
    const target = b.resolveTargetQuery(.{ .cpu_arch = .aarch64, .os_tag = .ios });
    const m = modules(b, target, .safe, release, null);
    const lib = b.addLibrary(.{ .name = "main", .root_module = mobileModule(b, m.host), .linkage = .static });
    cross.dependOn(&b.addInstallArtifact(lib, .{ .dest_dir = .{ .override = .{ .custom = "cross/ios-arm64" } } }).step);
}
