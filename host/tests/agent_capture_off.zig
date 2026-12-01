//! Runs the agent example built without `-Dcapture` as a child process: `--gk-capture`, `--gk-record` and the media steps are
//! refused with exit 2 and a clear message, and a shot script still runs.
//! Arguments: the example executable, the host directory, a scratch directory.
const std = @import("std");

const message = "capture is not compiled into this build; -Dcapture or HostOptions.capture";

fn run(a: std.mem.Allocator, io: std.Io, env: *std.process.Environ.Map, exe: []const u8, extra: []const []const u8) !std.process.RunResult {
    const argv = try a.alloc([]const u8, extra.len + 1);
    argv[0] = exe;
    @memcpy(argv[1..], extra);
    return std.process.run(a, io, .{
        .argv = argv,
        .environ_map = env,
        .timeout = .{ .duration = .{ .raw = .fromSeconds(60), .clock = .awake } },
    });
}

fn expectExit(what: []const u8, result: std.process.RunResult, code: u8, needle: []const u8) !void {
    if (!std.meta.eql(result.term, std.process.Child.Term{ .exited = code }) or std.mem.indexOf(u8, result.stderr, needle) == null) {
        std.debug.print("{s}: expected exit {d} with \"{s}\", got {any}\n{s}", .{ what, code, needle, result.term, result.stderr });
        return error.UnexpectedResult;
    }
}

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(a);
    if (args.len != 4) return error.Usage;
    const exe = args[1];
    const root = args[2];
    const out = args[3];
    try std.Io.Dir.cwd().createDirPath(io, out);
    try init.environ_map.put("XDG_DATA_HOME", try std.fmt.allocPrint(a, "{s}/prefs", .{out}));
    const env = init.environ_map;

    // These stop before SDL starts, so they never need a GPU.
    try expectExit("--gk-capture", try run(a, io, env, exe, &.{ "--gk-capture", "clip" }), 2, "--gk-capture: " ++ message);
    try expectExit("--gk-record", try run(a, io, env, exe, &.{ "--gk-record", "r.zon" }), 2, "--gk-record: " ++ message);
    const capture = try std.fmt.allocPrint(a, "{s}/example/scripts/capture.zon", .{root});
    try expectExit("media_start", try run(a, io, env, exe, &.{ "--gk-script", capture, "--gk-headless" }), 2, "media_start: " ++ message);
    const stop = try std.fmt.allocPrint(a, "{s}/tests/data/agent/fail_capture.zon", .{root});
    try expectExit("media_stop", try run(a, io, env, exe, &.{ "--gk-script", stop, "--gk-headless" }), 2, "media_stop: " ++ message);

    // Shots are not capture: the smoke script runs and writes its PNG.
    const smoke = try std.fmt.allocPrint(a, "{s}/example/scripts/smoke.zon", .{root});
    const shots = try std.fmt.allocPrint(a, "{s}/shots", .{out});
    const result = try run(a, io, env, exe, &.{ "--gk-script", smoke, "--gk-headless", "--gk-out", shots });
    for ([_][]const u8{ "SwapchainInit", "GpuUnavailable" }) |reason| {
        if (std.mem.indexOf(u8, result.stderr, reason) != null) {
            std.debug.print("agent capture-off shot check skipped ({s})\n", .{reason});
            return;
        }
    }
    try expectExit("smoke", result, 0, "tap the button three times");
    const shot = try std.Io.Dir.cwd().readFileAlloc(io, try std.fmt.allocPrint(a, "{s}/smoke.png", .{shots}), a, .limited(16 << 20));
    if (shot.len < 1000) return error.ShotMissing;
    std.debug.print("agent capture-off tests passed: flags and media steps refused, shots work\n", .{});
}
