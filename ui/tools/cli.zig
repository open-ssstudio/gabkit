const std = @import("std");
const Io = std.Io;

pub fn main(init: std.process.Init, comptime tool: []const u8, run: anytype) !void {
    var out_buf: [4096]u8 = undefined;
    var err_buf: [4096]u8 = undefined;
    var out = Io.File.stdout().writerStreaming(init.io, &out_buf);
    var err = Io.File.stderr().writerStreaming(init.io, &err_buf);
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const code = run(init, args[1..], &out.interface, &err.interface) catch |e| caught: {
        try err.interface.print("{s}: {s}\n", .{ tool, @errorName(e) });
        break :caught @as(u8, 1);
    };
    try out.interface.flush();
    try err.interface.flush();
    if (code != 0) std.process.exit(code);
}
