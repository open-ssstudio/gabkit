const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const gabkit = b.dependency("gabkit", .{ .target = target, .optimize = optimize });

    // ── core (owned by the gum-core work unit) ──────────────────────────────────────────────
    const core = b.addModule("gk_gum", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    core.addImport("gk_foundation", gabkit.module("gk_foundation"));
    core.addImport("gk_hash", gabkit.module("gk_hash"));
    core.addImport("gk_ui_policy", gabkit.module("gk_ui_policy"));
    // `-Dgum-project=PATH/Project.gumx` turns on the whole-project bake and layout test (src/project_test.zig).
    const gum_project = b.option([]const u8, "gum-project", "Gum project (.gumx) the core tests bake and lay out");
    const core_options = b.addOptions();
    core_options.addOption(?[]const u8, "gum_project", gum_project);
    core.addImport("gk_gum_options", core_options.createModule());

    const test_all = b.step("test", "Run all gum tests");
    const core_test = b.addRunArtifact(b.addTest(.{ .root_module = core }));
    const test_core = b.step("test-core", "Run gum core tests");
    test_core.dependOn(&core_test.step);
    test_all.dependOn(&core_test.step);

    const bake = b.addExecutable(.{
        .name = "gum-bake",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/bake.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "gk_gum", .module = core }},
        }),
    });
    b.installArtifact(bake);
    const bake_run = b.addRunArtifact(bake);
    bake_run.addPassthruArgs();
    b.step("bake", "Run gum-bake").dependOn(&bake_run.step);
    // Always ReleaseFast: the numbers only mean something optimized, and the shared -Doptimize stays untouched.
    const fast_gabkit = b.dependency("gabkit", .{ .target = target, .optimize = .ReleaseFast });
    const bench_core = b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = .ReleaseFast });
    bench_core.addImport("gk_foundation", fast_gabkit.module("gk_foundation"));
    bench_core.addImport("gk_hash", fast_gabkit.module("gk_hash"));
    bench_core.addImport("gk_ui_policy", fast_gabkit.module("gk_ui_policy"));
    bench_core.addImport("gk_gum_options", core_options.createModule());
    const bench = b.addExecutable(.{
        .name = "gum-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/bench.zig"),
            .target = target,
            .optimize = .ReleaseFast,
            .imports = &.{.{ .name = "gk_gum", .module = bench_core }},
        }),
    });
    const bench_run = b.addRunArtifact(bench);
    bench_run.addPassthruArgs();
    b.step("bench", "Run gum-bench: per-change layout and emit cost (always ReleaseFast)").dependOn(&bench_run.step);

    const bake_test = b.addRunArtifact(b.addTest(.{ .root_module = bake.root_module }));
    test_core.dependOn(&bake_test.step);
    test_all.dependOn(&bake_test.step);

    // ── raylib renderer (owned by the gum-render work unit) ─────────────────────────────────
    // raylib 6.2's own build.zig supports Zig 0.17, so it is used as a package (`.platform = .glfw`, Wayland backend, X11 headers are not installed;
    // raylib 5.5's manifest does not parse on 0.17). The C API comes from `addTranslateC` on raylib.h.
    if (!(b.option(bool, "renderer", "Build the raylib renderer and its tools") orelse b.isRoot())) return;
    const raylib_dep = b.lazyDependency("raylib", .{
        .target = target,
        .optimize = optimize,
        .raudio = false,
        .rmodels = false,
        .linux_display_backend = .Wayland,
    }) orelse return;
    const rl_translate = b.addTranslateC(.{
        .root_source_file = b.path("render/c.h"),
        .target = target,
        .optimize = optimize,
    });
    rl_translate.addIncludePath(raylib_dep.path("src"));
    const raylib_lib = raylib_dep.artifact("raylib");
    // Distros without the GL dev package ship only libGL.so.1; raylib links `-lGL`, so provide a local symlink dir
    // (artifacts/syslibs, git-ignored) when the real libGL.so is missing. GLFW dlopens GL/EGL at run time anyway.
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
    const rl_c = rl_translate.createModule();
    rl_c.linkLibrary(raylib_lib);
    rl_c.addLibraryPath(b.path("artifacts/syslibs"));

    const render = b.addModule("gk_gum_raylib", .{
        .root_source_file = b.path("render/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "gk_gum", .module = core },
            .{ .name = "rl", .module = rl_c },
        },
    });

    const render_test = b.addRunArtifact(b.addTest(.{ .root_module = render }));
    b.step("test-render", "Run raylib renderer tests (opens a hidden GL window)").dependOn(&render_test.step);
    test_all.dependOn(&render_test.step);

    // `-Dgum-project=PATH/Resss02.gumx`: bake, render every screen and diff against tests/ref (render/conformance_test.zig).
    // resss02's Gum project was removed in U4b; the option takes one from resss02 history (tests/README.md).
    const conformance = b.addRunArtifact(b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("render/conformance_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "gk_gum", .module = core },
                .{ .name = "gk_gum_raylib", .module = render },
                .{ .name = "gk_gum_options", .module = core.import_table.get("gk_gum_options").? },
            },
        }),
    }));
    conformance.setCwd(b.path("."));
    conformance.has_side_effects = true; // reads references, the project and textures at run time: never cache
    b.step("test-gum", "Render the resss02 screens and diff them against Gum's references (needs -Dgum-project: resss02's project is from its history)").dependOn(&conformance.step);
    test_all.dependOn(&conformance.step);

    const shot = b.addExecutable(.{
        .name = "gum-shot",
        .root_module = b.createModule(.{
            .root_source_file = b.path("render/shot.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "gk_gum_raylib", .module = render }},
        }),
    });
    b.installArtifact(shot);
    const shot_run = b.addRunArtifact(shot);
    shot_run.addPassthruArgs();
    b.step("shot", "Run gum-shot").dependOn(&shot_run.step);

    const diff = b.addExecutable(.{
        .name = "gum-diff",
        .root_module = b.createModule(.{
            .root_source_file = b.path("render/diff_main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "gk_gum_raylib", .module = render }},
        }),
    });
    b.installArtifact(diff);
    const diff_run = b.addRunArtifact(diff);
    diff_run.addPassthruArgs();
    b.step("diff", "Run gum-diff").dependOn(&diff_run.step);
}
