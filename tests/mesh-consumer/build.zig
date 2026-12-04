//! A project that uses GabKit and GabKit UI and bakes a glTF file: `.mesh = true` on both dependencies must resolve to one
//! GabKit instance (otherwise the build fails with "file exists in modules"). Run by `zig build test-mesh-consumer`.
const std = @import("std");
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const gabkit = b.dependency("gabkit", .{ .target = target, .optimize = optimize, .mesh = true });
    const ui = b.dependency("gabkit_ui", .{ .target = target, .optimize = optimize, .mesh = true, .renderer = false });
    const baked = @import("gabkit").addAssets(b, gabkit, .{ .source = b.path("assets"), .cache_name = "proof", .packs = &.{"main"} });
    const impostors = @import("gabkit").addImpostors(b, gabkit, .{
        .name = "m",
        .source = b.path("assets/models"),
        .model = "m.glb",
        .pixels_per_metre = 16,
        .directions = 4,
        .atlas_width = 256,
        .sprite_frames = true,
    });
    const t = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("main.zig"), .target = target, .optimize = optimize, .imports = &.{
        .{ .name = "gk_hash", .module = gabkit.module("gk_hash") },
        .{ .name = "gk_ui", .module = ui.module("gk_ui") },
        .{ .name = "assets", .module = baked.zig_module },
        .{ .name = "impostor_m", .module = impostors.zig_module },
    } }) });
    t.root_module.addAnonymousImport("main.gkpack", .{ .root_source_file = baked.pack(b, "main") });
    t.root_module.addAnonymousImport("m-color.png", .{ .root_source_file = impostors.color });
    t.root_module.addAnonymousImport("m-normal.png", .{ .root_source_file = impostors.normal.? });
    t.root_module.addAnonymousImport("m-sprites.anim.zon", .{ .root_source_file = impostors.frames.?.path(b, "sprites.anim.zon") });
    b.step("test", "t").dependOn(&b.addRunArtifact(t).step);
}
