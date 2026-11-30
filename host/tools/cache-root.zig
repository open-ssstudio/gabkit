//! Build-time helper: `cache-root DIR OUT.zig` writes `pub const path = "<absolute real path of DIR>";`. The live shader
//! reloader (`host.shader_reload`) reads it, because the configure phase of a build cannot know the cache directory.
const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(a);
    if (args.len < 3) return error.MissingArguments;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try std.Io.Dir.cwd().realPathFile(io, args[1], &buf);
    const text = try std.fmt.allocPrint(a, "pub const path = \"{f}\";\n", .{std.zig.fmtString(buf[0..n])});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = args[2], .data = text });
}
