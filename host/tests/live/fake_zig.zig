//! Stands in for `zig build STEP --watch ... --prefix PREFIX` under the gk-dev watcher in `tests/live_restart.zig`: the
//! first build installs `LIVE_V1` as `PREFIX/LIVE_BIN`; once the file `LIVE_TRIGGER` exists the second installs
//! `LIVE_V2`. Each build prints the watcher's build-start marker and a build summary on stderr, then it waits to be killed.
const std = @import("std");
const Io = std.Io;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(arena);
    var prefix: ?[]const u8 = null;
    for (argv, 0..) |arg, i| {
        if (std.mem.eql(u8, arg, "--prefix") and i + 1 < argv.len) prefix = argv[i + 1];
    }
    const env = init.environ_map;
    const bin = try std.fs.path.join(arena, &.{ prefix orelse return error.NoPrefix, env.get("LIVE_BIN").? });
    try build(io, arena, env.get("LIVE_V1").?, bin);
    const trigger = env.get("LIVE_TRIGGER").?;
    while (true) {
        Io.Dir.cwd().access(io, trigger, .{}) catch {
            try io.sleep(.fromMilliseconds(10), .awake);
            continue;
        };
        break;
    }
    try build(io, arena, env.get("LIVE_V2").?, bin);
    while (true) try io.sleep(.fromSeconds(1), .awake);
}

fn build(io: Io, arena: std.mem.Allocator, src: []const u8, bin: []const u8) !void {
    const stderr = Io.File.stderr();
    try stderr.writeStreamingAll(io, try std.fmt.allocPrint(arena, "gk-dev-mark {d}\n", .{Io.Clock.real.now(io).nanoseconds}));
    const cwd = Io.Dir.cwd();
    if (std.fs.path.dirname(bin)) |dir| try cwd.createDirPath(io, dir);
    const tmp = try std.fmt.allocPrint(arena, "{s}.tmp", .{bin});
    try cwd.copyFile(src, cwd, tmp, io, .{});
    try cwd.rename(tmp, cwd, bin, io);
    try stderr.writeStreamingAll(io, "Build Summary: 1/1 steps succeeded\n");
}
