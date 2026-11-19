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

pub fn outputPath(a: std.mem.Allocator, io: Io, cwd: Io.Dir, path: []const u8) (std.mem.Allocator.Error || Io.Dir.RealPathFileAllocError)![]const u8 {
    return cwd.realPathFileAlloc(io, path, a) catch |err| switch (err) {
        error.FileNotFound => {
            const parent = std.fs.path.dirname(path) orelse ".";
            const actual = try outputPath(a, io, cwd, parent);
            return std.fs.path.resolveAlloc(a, &.{ actual, std.fs.path.basename(path) });
        },
        else => return err,
    };
}
