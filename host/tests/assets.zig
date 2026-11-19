const std = @import("std");
const builtin = @import("builtin");
const assets = @import("../root.zig").assets;

test "desktop packaged assets resolve a fixture and validate paths and capacity" {
    if (builtin.abi.isAndroid()) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    const root = try std.Io.Dir.cwd().realPathFileAlloc(io, "tests/consumer/assets", a);
    defer a.free(root);
    try assets.init(root);
    defer assets.deinit();

    const path = "fixture/message.txt";
    const expected = @embedFile("consumer/assets/fixture/message.txt");
    try std.testing.expect(assets.exists(path));
    try std.testing.expectEqual(expected.len, try assets.size(path));
    var buf: [expected.len + 1]u8 = @splat(0xff);
    try std.testing.expectEqual(expected.len, try assets.readInto(path, &buf));
    try std.testing.expectEqualSlices(u8, expected, buf[0..expected.len]);
    try std.testing.expectEqual(0xff, buf[expected.len]);
    try std.testing.expectError(error.TooLarge, assets.readInto(path, buf[0 .. expected.len - 1]));
    const bytes = try assets.read(a, path);
    defer a.free(bytes);
    try std.testing.expectEqualSlices(u8, expected, bytes);

    try std.testing.expect(!assets.exists("missing"));
    try std.testing.expectError(error.NotFound, assets.size("fixture"));
    try std.testing.expectError(error.NotFound, assets.readInto("missing", &buf));
    for ([_][]const u8{ "", "/etc/passwd", "../assets/fixture/message.txt", "fixture/../fixture/message.txt", "C:/file", "fixture\\message.txt", "fixture/\x00" }) |invalid| {
        try std.testing.expectError(error.InvalidPath, assets.readInto(invalid, &buf));
    }
}
