//! UI hot reload end to end: runs the reload example headless on a temporary copy of its sources, edits the source
//! once the first shot exists, and checks the script saw the new text, kept its tap count, and shot a different frame.
//! Arguments: the example executable, the host directory, a scratch directory.
const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(a);
    if (args.len != 4) return error.Usage;
    const exe, const root, const scratch = .{ args[1], args[2], args[3] };
    const cwd = std.Io.Dir.cwd();
    const limit: std.Io.Limit = .limited(16 << 20);

    // Without a GPU the example stops at start-up: skip, as the agent process tests do.
    const probe = try std.process.run(a, io, .{
        .argv = &.{ exe, "--gk-script", try std.fmt.allocPrint(a, "{s}/example/scripts/reload-probe.zon", .{root}), "--gk-headless" },
        .environ_map = init.environ_map,
    });
    for ([_][]const u8{ "SwapchainInit", "GpuUnavailable" }) |reason| {
        if (std.mem.indexOf(u8, probe.stderr, reason) != null) {
            std.debug.print("ui reload test skipped ({s})\n", .{reason});
            return;
        }
    }

    cwd.deleteTree(io, scratch) catch {};
    const ui_dir = try std.fmt.allocPrint(a, "{s}/ui", .{scratch});
    const out = try std.fmt.allocPrint(a, "{s}/out", .{scratch});
    try cwd.createDirPath(io, ui_dir);
    try cwd.createDirPath(io, out);
    try init.environ_map.put("XDG_DATA_HOME", try std.fmt.allocPrint(a, "{s}/prefs", .{scratch}));

    const source_path = try std.fmt.allocPrint(a, "{s}/Reload.ui.zon", .{ui_dir});
    const original = try cwd.readFileAlloc(io, try std.fmt.allocPrint(a, "{s}/example/ui/Reload.ui.zon", .{root}), a, limit);
    try cwd.writeFile(io, .{ .sub_path = source_path, .data = original });

    const script = try std.fmt.allocPrint(a, "{s}/example/scripts/reload.zon", .{root});
    var child = try std.process.spawn(io, .{
        .argv = &.{ exe, ui_dir, "--gk-script", script, "--gk-headless", "--gk-out", out },
        .environ_map = init.environ_map,
    });
    errdefer child.kill(io);

    // The first shot exists once the game started, loaded the sources, and tapped twice (it is the ready marker): edit now.
    const before = try std.fmt.allocPrint(a, "{s}/before.png", .{out});
    var waited: u32 = 0;
    while (true) : (waited += 1) {
        if (cwd.statFile(io, before, .{})) |_| break else |_| {}
        if (waited > 600) return error.NoFirstShot;
        try io.sleep(.fromMilliseconds(50), .awake);
    }
    const marker = "\"Hello\"";
    const at = std.mem.indexOf(u8, original, marker) orelse return error.FixtureChanged;
    const edited = try std.mem.concat(a, u8, &.{ original[0..at], "\"Reloaded\"", original[at + marker.len ..] });
    try cwd.writeFile(io, .{ .sub_path = source_path, .data = edited });

    // The script waits on the new text for far longer than this deadline, so the wall clock decides, not the frame
    // count: no reload within 60 s kills the child and fails the test.
    const after = try std.fmt.allocPrint(a, "{s}/after.png", .{out});
    waited = 0;
    while (true) : (waited += 1) {
        if (cwd.statFile(io, after, .{})) |_| break else |_| {}
        if (waited > 1200) return error.NoReload;
        try io.sleep(.fromMilliseconds(50), .awake);
    }
    const term = try child.wait(io);
    if (!std.meta.eql(term, std.process.Child.Term{ .exited = 0 })) {
        std.debug.print("reload example ended with {any}\n", .{term});
        return error.ScriptFailed;
    }
    const shot_before = try cwd.readFileAlloc(io, before, a, limit);
    const shot_after = try cwd.readFileAlloc(io, try std.fmt.allocPrint(a, "{s}/after.png", .{out}), a, limit);
    if (shot_before.len < 1000 or std.mem.eql(u8, shot_before, shot_after)) return error.ShotUnchanged;
    std.debug.print("ui reload test passed: edit applied, tap count kept, shot changed\n", .{});
}
