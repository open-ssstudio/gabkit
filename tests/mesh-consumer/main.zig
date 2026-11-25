const std = @import("std");
test "gabkit and gabkit_ui with mesh = true share one gabkit instance" {
    _ = @import("gk_hash");
    _ = @import("gk_ui");
    _ = @import("assets");
    try std.testing.expect(@embedFile("main.gkpack").len > 0);
}
