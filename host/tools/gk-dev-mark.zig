//! `gk-dev-mark KEY`: the build-start marker of the dev profile (docs/dev-loop.md "The build-start marker"). `addGame` makes every
//! step of the dev build that reads a source depend on a Run step of this tool, and that Run step re-runs whenever a directory
//! of the game's module trees changes. It does something only when the environment variable `GK_DEV_MARK` equals KEY (the watcher
//! sets it to its state directory for the nested zig it starts): then it writes the line `gk-dev-mark NANOSECONDS` (wall clock)
//! to stderr, which the Run step inherits, so the line reaches the watcher on the same pipe, and in order with, the nested
//! zig's build summaries. A build outside the watcher, or another game's marker in the same build graph, prints nothing.
const std = @import("std");
const Io = std.Io;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(arena);
    if (argv.len < 2) {
        std.debug.print("usage: gk-dev-mark KEY\n", .{});
        std.process.exit(1);
    }
    const key = init.environ_map.get("GK_DEV_MARK") orelse return;
    if (!std.mem.eql(u8, key, argv[1])) return;
    const now: i64 = @intCast(Io.Clock.real.now(init.io).nanoseconds);
    var buf: [64]u8 = undefined;
    // One write of one short line: atomic on a pipe, so it never lands inside another line.
    const line = try std.fmt.bufPrint(&buf, "gk-dev-mark {d}\n", .{now});
    try Io.File.stderr().writeStreamingAll(init.io, line);
}
