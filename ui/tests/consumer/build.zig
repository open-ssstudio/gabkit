const std = @import("std");
const ui = @import("gabkit_ui");

pub fn build(b: *std.Build) void {
    const dep = b.dependency("gabkit_ui", .{});
    const native = ui.addUiBake(b, dep, .{
        .project = b.path("native"),
        .out_name = "native.uib",
    });

    const icons = ui.addUiBake(b, dep, .{
        .project = b.path("icons"),
        .out_name = "icons.uib",
        .rich_names = b.path("icons/names.zon"),
    });

    const tests = b.createModule(.{
        .root_source_file = b.path("test.zig"),
        .target = b.graph.host,
        .imports = &.{.{ .name = "gk_ui", .module = dep.module("gk_ui") }},
    });
    tests.addImport("native_bindings", native.bindings);
    tests.addAnonymousImport("native.uib", .{ .root_source_file = native.uib });
    tests.addAnonymousImport("icons.uib", .{ .root_source_file = icons.uib });
    b.step("test", "Bake and load the native fixture project").dependOn(&b.addRunArtifact(b.addTest(.{
        .root_module = tests,
    })).step);
}
