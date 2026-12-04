const std = @import("std");
const set = @import("impostor_m");
const impostor = @import("gk_impostor");

test "the generated module and gk_impostor share one Layout type" {
    try std.testing.expect(@TypeOf(set.layout) == impostor.Layout);
    // So the manifest goes straight into the runtime's atlas, with no conversion.
    const atlas: impostor.Atlas = .{ .layout = set.layout, .images = &.{} };
    try std.testing.expectEqual(@as(u32, 4), atlas.layout.directions);
    try std.testing.expectEqual(@as(u32, 1), atlas.layout.version);
}

test "the build helper's files" {
    try std.testing.expect(set.layout.clips.len >= 1);
    try std.testing.expectEqual(@as(u8, 0), @intFromEnum(@as(set.Clip, @enumFromInt(0))));
    try std.testing.expect(@embedFile("m-color.png").len > 100);
    try std.testing.expect(@embedFile("m-normal.png").len > 100);
    try std.testing.expect(std.mem.indexOf(u8, @embedFile("m-sprites.anim.zon"), "_d000") != null);
}
