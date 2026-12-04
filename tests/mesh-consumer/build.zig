//! A project that uses GabKit and GabKit UI and bakes a glTF file: `.mesh = true` on both dependencies must resolve to one
//! GabKit instance (otherwise the build fails with "file exists in modules"). Run by `zig build test-mesh-consumer`.
const std = @import("std");
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const gabkit = b.dependency("gabkit", .{ .target = target, .optimize = optimize, .mesh = true });
    const ui = b.dependency("gabkit_ui", .{ .target = target, .optimize = optimize, .mesh = true, .renderer = false });
    const baked = @import("gabkit").addAssets(b, gabkit, .{ .source = b.path("assets"), .cache_name = "proof", .packs = &.{"main"} });
    const t = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("main.zig"), .target = target, .optimize = optimize, .imports = &.{
        .{ .name = "gk_hash", .module = gabkit.module("gk_hash") },
        .{ .name = "gk_ui", .module = ui.module("gk_ui") },
        .{ .name = "assets", .module = baked.zig_module },
    } }) });
    t.root_module.addAnonymousImport("main.gkpack", .{ .root_source_file = baked.pack(b, "main") });
    b.step("test", "t").dependOn(&b.addRunArtifact(t).step);
}
