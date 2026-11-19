const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const gabkit = b.dependency("gabkit", .{ .target = target, .optimize = optimize });
    const ui = b.addModule("gk_ui", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "gk_hash", .module = gabkit.module("gk_hash") }},
    });
    // U2 runtime and interim BMFont adapter.
    const bmfont = addBmfont(b, ui, gabkit.module("gk_gum"), true);
    // U2 optional raylib backend.
    const renderer = if (b.option(bool, "renderer", "Build the raylib backend and ui-shot") orelse false)
        addRenderer(b, ui)
    else
        null;
    if (!b.isRoot()) return;

    const tests = b.step("test", "Run UI format, bake, runtime and importer tests");
    tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = ui })).step);
    tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = bmfont })).step);
    const bake = tool(b, ui, "ui-bake", "tools/bake.zig");
    b.installArtifact(bake);

    const importer = tool(b, ui, "ui-import", "tools/import.zig");
    importer.root_module.addImport("gk_gum", gabkit.module("gk_gum"));
    b.installArtifact(importer);
    tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = importer.root_module })).step);

    // U2 runtime tools. Benchmarks share a fixed ReleaseFast build.
    const fast_gabkit = b.dependency("gabkit", .{ .target = target, .optimize = .ReleaseFast });
    const fast_ui = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = .ReleaseFast,
        .imports = &.{.{ .name = "gk_hash", .module = fast_gabkit.module("gk_hash") }},
    });
    const bench = tool(b, fast_ui, "ui-bench", "tools/bench.zig");
    bench.root_module.addImport("gk_ui_bmfont", addBmfont(b, fast_ui, fast_gabkit.module("gk_gum"), false));
    b.installArtifact(bench);
    const bench_run = b.addRunArtifact(bench);
    bench_run.addPassthruArgs();
    b.step("bench", "Run the UI benchmark or twin check").dependOn(&bench_run.step);

    if (renderer) |render| {
        const shot = tool(b, ui, "ui-shot", "tools/shot.zig");
        shot.root_module.addImport("gk_ui_raylib", render);
        shot.root_module.addImport("gk_ui_bmfont", bmfont);
        b.installArtifact(shot);
        const run = b.addRunArtifact(shot);
        run.addPassthruArgs();
        b.step("shot", "Render a UI element to PNG").dependOn(&run.step);
    }
}

fn tool(b: *std.Build, ui: *std.Build.Module, name: []const u8, path: []const u8) *std.Build.Step.Compile {
    return b.addExecutable(.{
        .name = name,
        .root_module = b.createModule(.{
            .root_source_file = b.path(path),
            .target = ui.resolved_target.?,
            .optimize = ui.optimize.?,
            .imports = &.{.{ .name = "gk_ui", .module = ui }},
        }),
    });
}

fn addBmfont(b: *std.Build, ui: *std.Build.Module, gum: *std.Build.Module, publish: bool) *std.Build.Module {
    const options: std.Build.Module.CreateOptions = .{
        .root_source_file = b.path("src/text_bmfont.zig"),
        .target = ui.resolved_target.?,
        .optimize = ui.optimize.?,
    };
    const bmfont = if (publish) b.addModule("gk_ui_bmfont", options) else b.createModule(options);
    bmfont.addImport("gk_ui", ui);
    bmfont.addImport("gk_gum", gum);
    return bmfont;
}

fn addRenderer(b: *std.Build, ui: *std.Build.Module) ?*std.Build.Module {
    const raylib = b.lazyDependency("raylib", .{
        .target = ui.resolved_target.?,
        .optimize = ui.optimize.?,
        .raudio = false,
        .rmodels = false,
        .linux_display_backend = .Wayland,
    }) orelse return null;
    const translate = b.addTranslateC(.{
        .root_source_file = b.path("render/c.h"),
        .target = ui.resolved_target.?,
        .optimize = ui.optimize.?,
    });
    translate.addIncludePath(raylib.path("src"));
    const lib = raylib.artifact("raylib");
    if (ui.resolved_target.?.result.os.tag == .linux) {
        const gl_link = b.addSystemCommand(&.{
            "sh", "-c",
            \\mkdir -p artifacts/syslibs
            \\for d in /usr/lib64 /usr/lib/x86_64-linux-gnu /usr/lib /lib64; do
            \\  [ -e "$d/libGL.so" ] && exit 0
            \\done
            \\for d in /usr/lib64 /usr/lib/x86_64-linux-gnu /usr/lib /lib64; do
            \\  [ -e "$d/libGL.so.1" ] && ln -sf "$d/libGL.so.1" artifacts/syslibs/libGL.so && exit 0
            \\done
            \\exit 0
        });
        gl_link.setCwd(b.path("."));
        lib.step.dependOn(&gl_link.step);
        lib.root_module.addLibraryPath(b.path("artifacts/syslibs"));
    }
    const c = translate.createModule();
    c.linkLibrary(lib);
    if (ui.resolved_target.?.result.os.tag == .linux) c.addLibraryPath(b.path("artifacts/syslibs"));
    return b.addModule("gk_ui_raylib", .{
        .root_source_file = b.path("render/renderer.zig"),
        .target = ui.resolved_target.?,
        .optimize = ui.optimize.?,
        .imports = &.{ .{ .name = "gk_ui", .module = ui }, .{ .name = "rl", .module = c } },
    });
}
