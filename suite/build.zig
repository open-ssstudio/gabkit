//! The full suite as one build graph with one cache (AGENTS.md "Build and verify").
//!
//! Each package (the core in `..`, `../ui`, `../host`) is instantiated here with `.suite = true`, which makes it define its
//! root-only steps although it is a dependency. Their `test` steps are then ordinary steps of this one graph, so a shared tool
//! (the bakers, the text engine, the host tools) compiles once and every test runs in parallel. Run `zig build test-all` and
//! `zig build cross` from this directory; each package keeps its own `zig build test` for single-package work.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // The bakers run only on small fixtures here: build their Zig code with Zig's own backend (build.zig `tool_optimize`).
    @import("gabkit").tool_optimize = b.option(std.builtin.OptimizeMode, "tool-optimize", "Optimize mode of the bakers' Zig code (default Debug)") orelse .Debug;

    const kit = b.dependency("gabkit", .{ .target = target, .optimize = optimize, .suite = true, .mesh = true, .anim3d = true });
    const ui = b.dependency("gabkit_ui", .{ .target = target, .optimize = optimize, .suite = true, .mesh = true });
    const host = b.dependency("gabkit_host", .{ .target = target, .suite = true });

    const test_all = b.step("test-all", "Run every package's tests: core (modules, bakers, abi, 3d), ui (format, bake, runtime, text, assets) and host");
    test_all.dependOn(step(kit, "test"));
    test_all.dependOn(step(ui, "test"));
    test_all.dependOn(step(host, "test"));
    // The Android Gradle checks exist only where a JDK is installed.
    if (host.builder.top_level_steps.get("test-android-gradle")) |gradle| test_all.dependOn(&gradle.step);

    // Compile checks for the devices: Android arm64 and x86_64, iOS, and the compile-only Debug hosts (Debug libraries; nothing
    // consumes the output).
    const cross = b.step("cross", "Compile-check GabKit, the text engine and the SDL host for Android and iOS");
    cross.dependOn(step(kit, "cross"));
    cross.dependOn(step(ui, "cross"));
    cross.dependOn(step(host, "cross"));
}

fn step(dep: *std.Build.Dependency, name: []const u8) *std.Build.Step {
    const top = dep.builder.top_level_steps.get(name) orelse std.debug.panic("package {s} has no step {s}", .{ dep.builder.dep_prefix, name });
    return &top.step;
}
