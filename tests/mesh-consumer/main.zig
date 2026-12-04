const std = @import("std");
test "gabkit and gabkit_ui with mesh = true share one gabkit instance" {
    _ = @import("gk_hash");
    _ = @import("gk_ui");
    _ = @import("assets");
    try std.testing.expect(@embedFile("main.gkpack").len > 0);
}

test "the impostor build helper bakes the model and types its manifest" {
    const set = @import("impostor_m");
    try std.testing.expectEqual(@as(u32, 1), set.layout.version);
    try std.testing.expectEqual(@as(u32, 4), set.layout.directions);
    try std.testing.expect(set.layout.clips.len >= 1);
    try std.testing.expectEqual(@as(u8, 0), @intFromEnum(@as(set.Clip, @enumFromInt(0))));
    try std.testing.expect(@embedFile("m-color.png").len > 100);
    try std.testing.expect(@embedFile("m-normal.png").len > 100);
    try std.testing.expect(std.mem.indexOf(u8, @embedFile("m-sprites.anim.zon"), "_d000") != null);
}
