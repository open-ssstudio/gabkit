//! A game that bakes an impostor set in its build (`addImpostors`, which needs `.mesh = true` on gabkit) and draws it through the host's `gk_impostor`.
//! The host holds its own GabKit instance (no `.mesh`), so the game has two: the generated module must take the manifest type from the runtime module,
//! or the build fails with "file exists in modules". Run by `zig build test-impostor-consumer`.
const std = @import("std");
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const gabkit = b.dependency("gabkit", .{ .target = target, .optimize = optimize, .mesh = true });
    const host = b.dependency("gabkit_host", .{ .target = target, .optimize = optimize });
    const set = @import("gabkit").addImpostors(b, gabkit, .{
        .name = "m",
        .source = b.path("assets"),
        .model = "m.glb",
        .runtime = host.module("gk_impostor"),
        .pixels_per_metre = 16,
        .directions = 4,
        .atlas_width = 256,
        .sprite_frames = true,
    });
    const t = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("main.zig"), .target = target, .optimize = optimize, .imports = &.{
        .{ .name = "impostor_m", .module = set.zig_module },
        .{ .name = "gk_impostor", .module = host.module("gk_impostor") },
    } }) });
    t.root_module.addAnonymousImport("m-color.png", .{ .root_source_file = set.color });
    t.root_module.addAnonymousImport("m-normal.png", .{ .root_source_file = set.normal.? });
    t.root_module.addAnonymousImport("m-sprites.anim.zon", .{ .root_source_file = set.frames.?.path(b, "sprites.anim.zon") });
    b.step("test", "t").dependOn(&b.addRunArtifact(t).step);
}
