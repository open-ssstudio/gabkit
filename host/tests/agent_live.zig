//! Drives the agent example over its live-control socket, headless: the `gk-ctl` client for the commands an agent
//! sends, a raw socket for what a client must not be able to do. Arguments: the example executable, `gk-ctl`, the host
//! directory, a scratch directory.
const std = @import("std");
const wire = @import("wire");

const Io = std.Io;

const Harness = struct {
    a: std.mem.Allocator,
    io: Io,
    env: *std.process.Environ.Map,
    example: []const u8,
    ctl: []const u8,
    out: []const u8,

    /// `gk-ctl` with the discovery directory; the reply line is the result's stdout.
    fn gk(h: Harness, args: []const []const u8) !std.process.RunResult {
        const argv = try h.a.alloc([]const u8, args.len + 3);
        argv[0] = h.ctl;
        argv[1] = "--dir";
        argv[2] = h.out;
        @memcpy(argv[3..], args);
        return std.process.run(h.a, h.io, .{ .argv = argv, .timeout = .{ .duration = .{ .raw = .fromSeconds(60), .clock = .awake } } });
    }

    /// Expects exit `code` and every needle in the reply.
    fn expect(h: Harness, args: []const []const u8, code: u8, needles: []const []const u8) !void {
        const result = try h.gk(args);
        var good = std.meta.eql(result.term, std.process.Child.Term{ .exited = code });
        for (needles) |needle| good = good and std.mem.indexOf(u8, result.stdout, needle) != null;
        if (!good) {
            std.debug.print("gk-ctl", .{});
            for (args) |arg| std.debug.print(" {s}", .{arg});
            std.debug.print(": expected exit {d} with {any}, got {any}\nstdout: {s}\nstderr: {s}\n", .{ code, needles, result.term, result.stdout, result.stderr });
            return error.UnexpectedReply;
        }
    }

    fn discovery(h: Harness) !wire.Discovery {
        var dir = try Io.Dir.cwd().openDir(h.io, try std.fmt.allocPrint(h.a, "{s}/gk-ctl", .{h.out}), .{ .iterate = true });
        defer dir.close(h.io);
        var it = dir.iterate();
        const entry = (try it.next(h.io)) orelse return error.NoDiscoveryFile;
        const text = try dir.readFileAllocOptions(h.io, entry.name, h.a, .limited(8192), .of(u8), 0);
        return wire.parseDiscovery(h.a, h.a, text);
    }

    fn discoveryFiles(h: Harness) !usize {
        var dir = Io.Dir.cwd().openDir(h.io, try std.fmt.allocPrint(h.a, "{s}/gk-ctl", .{h.out}), .{ .iterate = true }) catch return 0;
        defer dir.close(h.io);
        var it = dir.iterate();
        var n: usize = 0;
        while (try it.next(h.io)) |_| n += 1;
        return n;
    }
};

const Client = struct {
    stream: Io.net.Stream,
    reader: Io.net.Stream.Reader,
    writer: Io.net.Stream.Writer,
    io: Io,
    rbuf: []u8,
    wbuf: [1024]u8 = undefined,

    fn connect(h: Harness, port: u16) !*Client {
        const c = try h.a.create(Client);
        c.io = h.io;
        c.stream = try (Io.net.IpAddress{ .ip4 = .loopback(port) }).connect(h.io, .{ .mode = .stream });
        c.rbuf = try h.a.alloc(u8, 256 * 1024);
        c.reader = c.stream.reader(h.io, c.rbuf);
        c.writer = c.stream.writer(h.io, &c.wbuf);
        return c;
    }

    fn close(c: *Client) void {
        c.stream.close(c.io);
    }

    fn send(c: *Client, bytes: []const u8) !void {
        try c.writer.interface.writeAll(bytes);
        try c.writer.interface.flush();
    }

    /// The next reply line, or null when the server closed the connection.
    fn line(c: *Client) !?[]u8 {
        return c.reader.interface.takeDelimiter('\n') catch |failure| switch (failure) {
            error.ReadFailed => null,
            else => failure,
        };
    }

    fn expectLine(c: *Client, needle: []const u8) !void {
        const reply = (try c.line()) orelse return error.ConnectionClosed;
        if (std.mem.indexOf(u8, reply, needle) == null) {
            std.debug.print("expected {s} in reply: {s}\n", .{ needle, reply[0..@min(reply.len, 400)] });
            return error.UnexpectedReply;
        }
    }
};

fn watchdog(io: Io, child: *std.process.Child) void {
    io.sleep(.fromSeconds(180), .awake) catch return;
    std.debug.print("agent live test: timed out after 180 s\n", .{});
    child.kill(io);
    std.process.exit(1);
}

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(a);
    if (args.len != 5) return error.Usage;
    const out = args[4];
    try Io.Dir.cwd().createDirPath(io, out);
    try init.environ_map.put("XDG_DATA_HOME", try std.fmt.allocPrint(a, "{s}/prefs", .{out}));
    const h: Harness = .{ .a = a, .io = io, .env = init.environ_map, .example = args[1], .ctl = args[2], .out = out };

    // The same GPU probe as the other agent tests: without a usable driver there is nothing to drive.
    const smoke = try std.fmt.allocPrint(a, "{s}/example/scripts/smoke.zon", .{args[3]});
    const probe = try std.process.run(a, io, .{
        .argv = &.{ h.example, "--gk-script", smoke, "--gk-headless", "--gk-out", try std.fmt.allocPrint(a, "{s}/probe", .{out}) },
        .environ_map = h.env,
        .timeout = .{ .duration = .{ .raw = .fromSeconds(60), .clock = .awake } },
    });
    for ([_][]const u8{ "SwapchainInit", "GpuUnavailable" }) |reason| {
        if (std.mem.indexOf(u8, probe.stderr, reason) != null) {
            std.debug.print("agent live tests skipped ({s})\n", .{reason});
            return;
        }
    }

    // gk-ctl without a game running: no discovery file, exit 3.
    try h.expect(&.{"hello"}, 3, &.{});

    // A game that accepts and never answers: the timeout ends it with exit 3, not a hang.
    {
        var silent = try (Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
        defer silent.deinit(io);
        const silent_port = try std.fmt.allocPrint(a, "{d}", .{silent.socket.address.getPort()});
        try h.expect(&.{ "--port", silent_port, "--token", "00000000000000000000000000000000", "--timeout", "1", "hello" }, 3, &.{});
    }

    var game = try std.process.spawn(io, .{
        .argv = &.{ h.example, "--gk-listen=0", "--gk-headless", "--gk-fixed-step", "60", "--gk-out", out },
        .environ_map = h.env,
    });
    errdefer game.kill(io);
    const dog = try std.Thread.spawn(.{}, watchdog, .{ io, &game });
    dog.detach();

    try h.expect(&.{ "wait-ready", "--timeout", "60" }, 0, &.{ "\"ok\":true", "\"version\":1", "\"fixed_hz\":60" });
    try h.expect(&.{"hello"}, 0, &.{ "\"name\":\"GabKit agent example\"", "\"paused\":false" });

    // A discovery file whose token the game refuses (newest, so tried first) is skipped for the one that works.
    {
        const real = try h.discovery();
        const fake = try std.fmt.allocPrint(a, "{s}/gk-ctl/Fake-{d}.zon", .{ out, real.pid });
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = fake, .data = try std.fmt.allocPrint(a, ".{{ .version = 1, .port = {d}, .token = \"00000000000000000000000000000000\", .pid = {d}, .name = \"Fake\" }}", .{ real.port, real.pid }) });
        defer Io.Dir.cwd().deleteFile(io, fake) catch {};
        try h.expect(&.{"hello"}, 0, &.{"\"ok\":true"});
        try h.expect(&.{ "--game", "Fake", "hello" }, 3, &.{});
    }

    // A client that leaves in the middle of a long command does not block the next one.
    {
        const info = try h.discovery();
        const c = try Client.connect(h, info.port);
        try c.send(try std.fmt.allocPrint(a, "{{\"token\":\"{s}\",\"cmd\":\"wait_frames\",\"frames\":100000}}\n", .{info.token}));
        c.close();
        try h.expect(&.{"hello"}, 0, &.{"\"ok\":true"});
    }

    // A command that takes frames is waited for by its own length, not the per-reply timeout: 120 frames at 60 Hz are
    // two seconds of game time against a one second timeout.
    try h.expect(&.{ "--timeout", "1", "wait-frames", "120" }, 0, &.{"\"ok\":true"});

    // Looking.
    try h.expect(&.{ "tree", "--depth", "2" }, 0, &.{ "\"path\":\"Counter\"", "\"path\":\"Button\"", "\"truncated\":false", "\"text\":\"Tap me\"" });
    try h.expect(&.{ "tree", "Button" }, 0, &.{"\"path\":\"Button\""});
    try h.expect(&.{ "query", "Counter" }, 0, &.{ "\"text\":\"0\"", "\"visible\":true", "\"rect\":{\"x\":" });
    try h.expect(&.{ "query", "Nope" }, 2, &.{"node \\\"Nope\\\" does not exist"});
    try h.expect(&.{"commands"}, 0, &.{ "\"commands\":[\"safe_area\",\"device\",\"reduced_motion\",\"gk.freeze\",\"reset\",\"beep\"]", "\"queries\":[\"power\",\"exit\",\"gpu\",\"haptics\",\"locale\",\"gestures\",\"metrics\",\"counter\"]" });

    // Driving: three taps through the real input path, then the game's own view of it.
    for (0..3) |_| try h.expect(&.{ "tap", "Button" }, 0, &.{"\"ok\":true"});
    try h.expect(&.{ "get", "counter" }, 0, &.{"\"value\":3"});
    try h.expect(&.{ "query", "Counter" }, 0, &.{"\"text\":\"3\""});
    try h.expect(&.{ "tap", "Gone" }, 2, &.{"does not exist"});
    try h.expect(&.{ "expect", "text", "Counter", "3" }, 0, &.{"\"ok\":true"});
    try h.expect(&.{ "expect", "text", "Counter", "4" }, 2, &.{"expected"});
    try h.expect(&.{ "wait-until", "text", "Counter", "3", "--timeout-frames", "5" }, 0, &.{});
    try h.expect(&.{ "wait-until", "visible", "Gone", "--timeout-frames", "3" }, 2, &.{"timed out after 3 frames"});
    try h.expect(&.{ "text", "hi" }, 2, &.{"text input is not active"});
    try h.expect(&.{ "key", "left" }, 0, &.{});
    try h.expect(&.{"nope"}, 1, &.{});

    // Time: pause, step exactly N ticks, speed, resume.
    try h.expect(&.{"pause"}, 0, &.{"\"paused\":true"});
    try h.expect(&.{ "step", "10" }, 0, &.{ "\"ok\":true", "\"ticks\":10" });
    try h.expect(&.{ "speed", "2" }, 0, &.{"\"speed\":2"});
    try h.expect(&.{ "speed", "100" }, 2, &.{"speed must be between"});
    try h.expect(&.{"resume"}, 0, &.{"\"paused\":false"});
    try h.expect(&.{ "step", "1" }, 2, &.{"needs the game paused"});
    try h.expect(&.{ "speed", "1" }, 0, &.{});

    // Shots: to a file here, a file there.
    const png = try std.fmt.allocPrint(a, "{s}/live.png", .{out});
    try h.expect(&.{ "shot", png }, 0, &.{"\"ok\":true"});
    const cwd = Io.Dir.cwd();
    const bytes = try cwd.readFileAlloc(io, png, a, .limited(16 << 20));
    if (bytes.len < 1000 or !std.mem.startsWith(u8, bytes, "\x89PNG")) return error.BadShot;
    try h.expect(&.{ "shot", "--remote", "remote.png" }, 0, &.{"remote.png"});
    const remote = try cwd.readFileAlloc(io, try std.fmt.allocPrint(a, "{s}/remote.png", .{out}), a, .limited(16 << 20));
    if (!std.mem.eql(u8, remote[0..8], bytes[0..8])) return error.BadShot;

    // The game's own command, then a script through the same executor.
    try h.expect(&.{ "call", "reset" }, 0, &.{"\"ok\":true"});
    try h.expect(&.{ "query", "Counter" }, 0, &.{"\"text\":\"0\""});
    try h.expect(&.{ "call", "nothing" }, 2, &.{"not_found"});
    const flow = try std.fmt.allocPrint(a, "{s}/flow.zon", .{out});
    try cwd.writeFile(io, .{ .sub_path = flow, .data = ".{ .steps = .{ .{ .tap = .{ .path = \"Button\" } }, .{ .expect = .{ .text = .{ .path = \"Counter\", .equals = \"1\" } } } } }" });
    try h.expect(&.{ "run", flow }, 0, &.{ "\"ok\":true", "\"steps\":2" });
    const bad_flow = try std.fmt.allocPrint(a, "{s}/bad_flow.zon", .{out});
    try cwd.writeFile(io, .{ .sub_path = bad_flow, .data = ".{ .steps = .{ .{ .expect = .{ .text = .{ .path = \"Counter\", .equals = \"9\" } } } } }" });
    try h.expect(&.{ "run", bad_flow }, 2, &.{"step 1 (expect)"});
    try h.expect(&.{ "run", "does-not-exist.zon" }, 1, &.{});

    // Recording what a client does.
    const recording = try std.fmt.allocPrint(a, "{s}/live-record.zon", .{out});
    try h.expect(&.{ "record", "start", recording }, 0, &.{"\"fixed_step\":true"});
    try h.expect(&.{ "tap", "Button" }, 0, &.{});
    try h.expect(&.{ "record", "stop" }, 0, &.{"\"steps\":2"});
    const recorded = try cwd.readFileAlloc(io, recording, a, .limited(1 << 20));
    if (std.mem.indexOf(u8, recorded, ".tap = .{ .path = \"Button\" }") == null) return error.RecordingIncomplete;
    try h.expect(&.{ "logs", "5" }, 0, &.{"\"lines\":["});

    // The frame profiler (compiled in for Debug): recent frames, budgets and the overlay switch.
    const pprobe = try h.gk(&.{ "profile", "3" });
    if (std.mem.indexOf(u8, pprobe.stdout, "not compiled in") != null) {
        try h.expect(&.{ "expect", "frame_ms", "<", "1000" }, 2, &.{"not compiled in"});
    } else {
        try h.expect(&.{ "profile", "3" }, 0, &.{ "\"frames\":[{", "\"frame_ms\":", "\"draws\":", "\"summary\":{", "\"gpu_sync\":false" });
        try h.expect(&.{ "expect", "frame_ms", "<", "100000" }, 0, &.{"\"ok\":true"});
        try h.expect(&.{ "expect", "draws<=100", "--frames", "5", "--agg", "max" }, 0, &.{"\"ok\":true"});
        try h.expect(&.{ "expect", "frame_ms<0.000001" }, 2, &.{"budget broken: frame_ms avg"});
        try h.expect(&.{ "expect", "bogus", ">", "1" }, 2, &.{"unknown budget metric"});
        try h.expect(&.{ "profile", "show" }, 0, &.{"\"overlay\":true"});
        try h.expect(&.{ "profile", "hide" }, 0, &.{"\"overlay\":false"});
        try h.expect(&.{ "profile", "gpu-sync-on" }, 0, &.{"\"gpu_sync\":true"});
        try h.expect(&.{ "profile", "gpu-sync-off" }, 0, &.{"\"gpu_sync\":false"});
        try h.expect(&.{ "profile", "sideways" }, 1, &.{});
    }

    // What a client must not manage: a wrong token, a second client, bad lines.
    const info = try h.discovery();
    {
        const c = try Client.connect(h, info.port);
        defer c.close();
        try c.send("{\"id\":9,\"token\":\"00000000000000000000000000000000\",\"cmd\":\"hello\"}\n");
        try c.expectLine("\"error\":\"bad token\"");
        if (try c.line() != null) return error.StayedConnected;
    }
    {
        const c = try Client.connect(h, info.port);
        defer c.close();
        try c.send("{\"cmd\":\"hello\"}\n");
        try c.expectLine("token required");
        if (try c.line() != null) return error.StayedConnected;
    }
    {
        const first = try Client.connect(h, info.port);
        defer first.close();
        try first.send(try std.fmt.allocPrint(a, "{{\"id\":1,\"token\":\"{s}\",\"cmd\":\"hello\"}}\n", .{info.token}));
        try first.expectLine("\"id\":1,\"ok\":true");
        const second = try Client.connect(h, info.port);
        defer second.close();
        try second.expectLine("busy: another client is connected");
        if (try second.line() != null) return error.StayedConnected;
        // Garbage and an oversized line are answered, and the connection goes on.
        try first.send("this is not json\n");
        try first.expectLine("\"ok\":false");
        try first.send("{\"id\":2,\"cmd\":\"warp\"}\n");
        try first.expectLine("\"id\":2,\"ok\":false");
        try first.send("{\"id\":3,\"cmd\":\"tap\",\"target\":7}\n");
        try first.expectLine("\"id\":3,\"ok\":false");
        const big = try a.alloc(u8, wire.max_line + 4096);
        @memset(big, 'a');
        big[big.len - 1] = '\n';
        try first.send(big);
        try first.expectLine("line too long");
        try first.send("{\"id\":4,\"cmd\":\"hello\"}\n");
        try first.expectLine("\"id\":4,\"ok\":true");
        // Two requests in one write are answered in order.
        try first.send("{\"id\":5,\"cmd\":\"pause\"}\n{\"id\":6,\"cmd\":\"resume\"}\n");
        try first.expectLine("\"id\":5,\"ok\":true");
        try first.expectLine("\"id\":6,\"ok\":true");
    }

    // Fake safe area: the platform's metrics first, then a phone preset and a bad name (last, as it resizes the window).
    try h.expect(&.{ "get", "metrics" }, 0, &.{"\"safe_source\":\"platform\""});
    try h.expect(&.{ "call", "device", "nokia" }, 2, &.{"UnknownDevice"});
    try h.expect(&.{ "call", "device", "iphone_x" }, 0, &.{"\"ok\":true"});
    try h.expect(&.{ "get", "metrics" }, 0, &.{ "\"window\":[375,812]", "\"safe_source\":\"device\"", "\"device\":\"iphone_x\"", "\"gesture\":[0,0,0,34]" });
    try h.expect(&.{ "get", "gestures" }, 0, &.{ "\"insets\":[0,0,0,", "\"requested\":[]", "\"max_dp\":200" });
    try h.expect(&.{ "call", "reduced_motion", "value=on" }, 0, &.{"\"ok\":true"});
    try h.expect(&.{ "call", "reduced_motion", "value=system" }, 0, &.{"\"ok\":true"});
    try h.expect(&.{ "call", "safe_area", "0,10,0,5" }, 0, &.{"\"ok\":true"});
    try h.expect(&.{ "get", "metrics" }, 0, &.{ "\"safe_source\":\"safe_area\"", "\"device\":\"iphone_x\"" });

    // quit: the process ends with 0 and takes its discovery file along.
    try h.expect(&.{"quit"}, 0, &.{"\"ok\":true"});
    const term = try game.wait(io);
    if (!std.meta.eql(term, std.process.Child.Term{ .exited = 0 })) {
        std.debug.print("the game ended with {any}\n", .{term});
        return error.BadExit;
    }
    if (try h.discoveryFiles() != 0) return error.DiscoveryNotRemoved;
    std.debug.print("agent live tests passed: gk-ctl, tokens, one client, bad lines, pause and step, shots, quit\n", .{});
}
