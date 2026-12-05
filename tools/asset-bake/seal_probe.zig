//! Built at ReleaseSafe by `test-asset-bake`: prints the key the generated `pack_key` module returns, as hex. The scan
//! (`seal_scan.zig`) then checks that this binary does not hold that key in one piece.

const std = @import("std");
const pack_key = @import("pack_key");

pub fn main(init: std.process.Init) !void {
    var key = pack_key.key();
    defer std.crypto.secureZero(u8, &key);
    var buf: [65]u8 = undefined;
    const text = try std.fmt.bufPrint(&buf, "{x}\n", .{&key});
    try std.Io.File.stdout().writeStreamingAll(init.io, text);
}
