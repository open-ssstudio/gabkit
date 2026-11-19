const std = @import("std");
const ui = @import("gk_ui");
const bindings = @import("bindings");
const native_bindings = @import("native_bindings");

test "dependent Gum bake emits two typed screens and a matching font sidecar" {
    const a = std.testing.allocator;
    var project = try ui.Project.load(a, @embedFile("fixture.uib"));
    defer project.deinit();
    try std.testing.expectEqual(1, project.model.textures.len);
    try std.testing.expectEqualStrings("art/pixel.png", project.model.textures[0].path);
    var first = try bindings.screens.First.create(project, a, .{ .pixels = .{ 320, 180 } });
    defer first.deinit();
    var second = try bindings.screens.Second.create(project, a, .{ .pixels = .{ 320, 180 } });
    defer second.deinit();
    _ = try bindings.screens.First.nodes(&first);
    _ = try bindings.screens.Second.nodes(&second);
    try std.testing.expectError(error.WrongDocument, bindings.screens.First.nodes(&second));
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const catalog = try ui.fonts.Catalog.parse(.{
        .gpa = a,
        .arena = arena.allocator(),
        .source = @embedFile("fixture.fonts.zon"),
        .diagnostics = &diagnostics,
    });
    try std.testing.expectEqual(bindings.content_hash, catalog.binding_hash);
    try catalog.validate(a, project);
    _ = @embedFile("import-report.txt");
}

test "dependent native bake emits usable typed bindings" {
    const a = std.testing.allocator;
    var project = try ui.Project.load(a, @embedFile("native.uib"));
    defer project.deinit();
    var screen = try native_bindings.screens.Native.create(project, a, .{ .pixels = .{ 320, 180 } });
    defer screen.deinit();
    _ = try native_bindings.screens.Native.nodes(&screen);
}
