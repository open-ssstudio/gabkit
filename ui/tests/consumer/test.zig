const std = @import("std");
const ui = @import("gk_ui");
const native_bindings = @import("native_bindings");

test "dependent native bake emits usable typed bindings" {
    const a = std.testing.allocator;
    var project = try ui.Project.load(a, @embedFile("native.uib"));
    defer project.deinit();
    var screen = try native_bindings.screens.Native.create(project, a, .{ .pixels = .{ 320, 180 } });
    defer screen.deinit();
    _ = try native_bindings.screens.Native.nodes(&screen);
}

test "rich_names gives an icon in baked text its texture" {
    const a = std.testing.allocator;
    var project = try ui.Project.load(a, @embedFile("icons.uib"));
    defer project.deinit();
    try std.testing.expectEqual(@as(usize, 1), project.model.textures.len);
    try std.testing.expectEqualStrings("gem.png", project.model.textures[0].path);
}
