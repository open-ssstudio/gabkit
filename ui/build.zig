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
    if (!b.isRoot()) return;

    const tests = b.step("test", "Run UI format, bake and importer tests");
    tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = ui })).step);
    const bake = tool(b, ui, "ui-bake", "tools/bake.zig");
    b.installArtifact(bake);

    const importer = tool(b, ui, "ui-import", "tools/import.zig");
    importer.root_module.addImport("gk_gum", gabkit.module("gk_gum"));
    b.installArtifact(importer);
    tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = importer.root_module })).step);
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
