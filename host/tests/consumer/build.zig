const std = @import("std");
const host = @import("gabkit_host");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.option(std.builtin.OptimizeMode, "optimize", "Consumer optimization") orelse .safe;
    const dep = b.dependency("gabkit_host", .{ .target = target, .optimize = optimize });
    const host_module = dep.module("gk_host");
    const game = b.createModule(.{
        .root_source_file = dep.path("example/mobile.zig"),
        .target = target,
        .optimize = optimize,
    });
    if (target.result.abi.isAndroid()) {
        const lib = host.addMobileApp(b, host_module, game);
        lib.root_module.strip = b.option(bool, "cross-strip", "Strip the Android library") orelse lib.root_module.strip;
        b.installArtifact(lib);
    } else {
        game.addImport("gk_host", host_module);
        b.installArtifact(b.addExecutable(.{ .name = "consumer", .root_module = game }));
    }
}
