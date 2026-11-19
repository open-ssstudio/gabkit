const std = @import("std");
const ui = @import("gabkit_ui");

pub fn build(b: *std.Build) void {
    const dep = b.dependency("gabkit_ui", .{});
    const gum = ui.addUiBake(b, dep, .{
        .project = b.path("project"),
        .gumx = "game/Gum/Fixture.gumx",
        .out_name = "fixture.uib",
        .fonts = b.path("fonts.zon"),
    });
    const native = ui.addUiBake(b, dep, .{
        .project = b.path("native"),
        .out_name = "native.uib",
    });

    const tests = b.createModule(.{
        .root_source_file = b.path("test.zig"),
        .target = b.graph.host,
        .imports = &.{.{ .name = "gk_ui", .module = dep.module("gk_ui") }},
    });
    tests.addImport("bindings", gum.bindings);
    tests.addImport("native_bindings", native.bindings);
    tests.addAnonymousImport("fixture.uib", .{ .root_source_file = gum.uib });
    tests.addAnonymousImport("fixture.fonts.zon", .{ .root_source_file = gum.font_sidecar.? });
    tests.addAnonymousImport("import-report.txt", .{ .root_source_file = gum.import_report.? });
    tests.addAnonymousImport("native.uib", .{ .root_source_file = native.uib });
    b.step("test", "Bake and load the native and Gum fixture projects").dependOn(&b.addRunArtifact(b.addTest(.{
        .root_module = tests,
    })).step);
}
