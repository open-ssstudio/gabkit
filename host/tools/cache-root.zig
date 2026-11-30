//! Build-time helper: `cache-root DIR OUT.zig` writes `pub const path = "<absolute real path of DIR>";`. The live shader
//! reloader (`host.shader_reload`) reads it, because the configure phase of a build cannot know the cache directory.
//! An unchanged file is left alone; a new one goes through a temporary file renamed over it, so no reader sees half a file.
const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(a);
    if (args.len < 3) return error.MissingArguments;
    const cwd = std.Io.Dir.cwd();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try cwd.realPathFile(io, args[1], &buf);
    const text = try std.fmt.allocPrint(a, "pub const path = \"{f}\";\n", .{std.zig.fmtString(buf[0..n])});
    if (cwd.readFileAlloc(io, args[2], a, .limited(text.len + 1))) |old| {
        if (std.mem.eql(u8, old, text)) return;
    } else |_| {}
    const temp = try std.fmt.allocPrint(a, "{s}.tmp", .{args[2]});
    try cwd.writeFile(io, .{ .sub_path = temp, .data = text });
    try std.Io.Dir.rename(cwd, temp, cwd, args[2], io);
}
