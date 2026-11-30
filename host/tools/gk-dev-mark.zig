//! `gk-dev-mark FILE`: the build-start marker of the dev profile (docs/dev-loop.md). `addGame` makes the dev game's steps depend on
//! a Run step of this tool, and that Run step re-runs whenever a directory of the game's module trees changes. Each run writes
//! `SEQUENCE NANOSECONDS` (wall clock) to FILE through a temporary file and a rename, so the watcher never reads half of it.
const std = @import("std");
const Io = std.Io;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(arena);
    if (argv.len < 2) {
        std.debug.print("usage: gk-dev-mark FILE\n", .{});
        std.process.exit(1);
    }
    const path = argv[1];
    const cwd = Io.Dir.cwd();
    var sequence: u64 = 0;
    if (cwd.readFileAlloc(io, path, arena, .limited(64))) |text| {
        var it = std.mem.tokenizeAny(u8, text, " \r\n");
        sequence = std.fmt.parseInt(u64, it.next() orelse "0", 10) catch 0;
    } else |_| {}
    if (std.fs.path.dirname(path)) |dir| try cwd.createDirPath(io, dir);
    const now: i64 = @intCast(Io.Clock.real.now(io).nanoseconds);
    const tmp = try std.fmt.allocPrint(arena, "{s}.tmp", .{path});
    const body = try std.fmt.allocPrint(arena, "{d} {d}\n", .{ sequence +| 1, now });
    try cwd.writeFile(io, .{ .sub_path = tmp, .data = body });
    try cwd.rename(tmp, cwd, path, io);
}
