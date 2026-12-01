//! Runs the agent example as a child process: exit codes, failure messages and shot determinism end to end.
//! Arguments: the example executable, the host directory, a scratch directory.
const std = @import("std");

const Harness = struct {
    a: std.mem.Allocator,
    io: std.Io,
    env: *std.process.Environ.Map,
    exe: []const u8,
    root: []const u8,

    fn run(h: Harness, extra: []const []const u8) !std.process.RunResult {
        const argv = try h.a.alloc([]const u8, extra.len + 1);
        argv[0] = h.exe;
        @memcpy(argv[1..], extra);
        return std.process.run(h.a, h.io, .{
            .argv = argv,
            .environ_map = h.env,
            .timeout = .{ .duration = .{ .raw = .fromSeconds(60), .clock = .awake } },
        });
    }

    fn data(h: Harness, name: []const u8) ![]const u8 {
        return std.fmt.allocPrint(h.a, "{s}/tests/data/agent/{s}", .{ h.root, name });
    }

    fn expectExit(_: Harness, what: []const u8, result: std.process.RunResult, code: u8, needle: []const u8) !void {
        if (!std.meta.eql(result.term, std.process.Child.Term{ .exited = code }) or std.mem.indexOf(u8, result.stderr, needle) == null) {
            std.debug.print("{s}: expected exit {d} with \"{s}\", got {any}\n{s}", .{ what, code, needle, result.term, result.stderr });
            return error.UnexpectedResult;
        }
    }
};

/// Reads `{base}/frame_NNNNNN.png` (until one is missing) and `audio.wav` from two runs, checks they are byte-identical and
/// that the WAV has `sample_rate / hz` samples for each image. Returns the image count.
fn expectSameCapture(a: std.mem.Allocator, io: std.Io, comptime dir_fmt: []const u8, first: []const u8, second: []const u8, hz: u32) !u32 {
    const cwd = std.Io.Dir.cwd();
    const limit: std.Io.Limit = .limited(64 << 20);
    const one = try std.fmt.allocPrint(a, dir_fmt, .{first});
    const two = try std.fmt.allocPrint(a, dir_fmt, .{second});
    var images: u32 = 0;
    while (true) : (images += 1) {
        const name = try std.fmt.allocPrint(a, "frame_{d:0>6}.png", .{images});
        const left = cwd.readFileAlloc(io, try std.fs.path.join(a, &.{ one, name }), a, limit) catch break;
        const right = try cwd.readFileAlloc(io, try std.fs.path.join(a, &.{ two, name }), a, limit);
        if (left.len < 100 or !std.mem.eql(u8, left, right)) {
            std.debug.print("capture {s}: image {d} differs between runs\n", .{ name, images });
            return error.CaptureDiffers;
        }
        if (!std.mem.eql(u8, left[0..8], "\x89PNG\r\n\x1a\n")) return error.CaptureNotPng;
    }
    const wav_one = try cwd.readFileAlloc(io, try std.fs.path.join(a, &.{ one, "audio.wav" }), a, limit);
    const wav_two = try cwd.readFileAlloc(io, try std.fs.path.join(a, &.{ two, "audio.wav" }), a, limit);
    if (!std.mem.eql(u8, wav_one, wav_two)) return error.WavDiffers;
    if (!std.mem.eql(u8, wav_one[0..4], "RIFF") or !std.mem.eql(u8, wav_one[8..16], "WAVEfmt ")) return error.NotWav;
    const data_bytes = std.mem.readInt(u32, wav_one[40..44], .little);
    if (data_bytes + 44 != wav_one.len) return error.WavSizeWrong;
    // The samples of frame i are (i+1)*48000/hz - i*48000/hz, so n frames hold n*48000/hz in all, even when hz does not
    // divide 48000.
    if (data_bytes != images * 48000 / hz * 4) {
        std.debug.print("capture: {d} images at {d} Hz but {d} audio bytes\n", .{ images, hz, data_bytes });
        return error.WavLengthWrong;
    }
    // The beep is audible in the scripted capture and absent from the one that never beeps.
    var loud = false;
    for (std.mem.bytesAsSlice(i16, wav_one[44..])) |sample| {
        if (sample != 0) loud = true;
    }
    if (std.mem.indexOf(u8, dir_fmt, "clip") != null and !loud) return error.WavSilent;
    return images;
}

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(a);
    if (args.len != 4) return error.Usage;
    const out = args[3];
    try std.Io.Dir.cwd().createDirPath(io, out);
    try init.environ_map.put("XDG_DATA_HOME", try std.fmt.allocPrint(a, "{s}/prefs", .{out}));
    const h: Harness = .{ .a = a, .io = io, .env = init.environ_map, .exe = args[1], .root = args[2] };

    // These stop before SDL starts, so they never need a GPU.
    try h.expectExit("bad flag", try h.run(&.{"--gk-nope"}), 2, "bad agent flag --gk-nope");
    try h.expectExit("bad window", try h.run(&.{ "--gk-window", "1280x" }), 2, "bad agent flag --gk-window");
    try h.expectExit("missing script", try h.run(&.{ "--gk-script", "does-not-exist.zon" }), 2, "does-not-exist.zon: cannot read");
    try h.expectExit("future version", try h.run(&.{ "--gk-script", try h.data("bad_version.zon") }), 2, "unsupported script version");
    try h.expectExit("type error", try h.run(&.{ "--gk-script", try h.data("bad_type.zon") }), 2, "bad_type.zon:2:");

    const smoke = try std.fmt.allocPrint(a, "{s}/example/scripts/smoke.zon", .{h.root});
    const one = try std.fmt.allocPrint(a, "{s}/one", .{out});
    const first = try h.run(&.{ "--gk-script", smoke, "--gk-headless", "--gk-out", one });
    for ([_][]const u8{ "SwapchainInit", "GpuUnavailable" }) |reason| {
        if (std.mem.indexOf(u8, first.stderr, reason) != null) {
            std.debug.print("agent process tests skipped after the argument checks ({s})\n", .{reason});
            return;
        }
    }
    try h.expectExit("smoke", first, 0, "tap the button three times");

    const two = try std.fmt.allocPrint(a, "{s}/two", .{out});
    try h.expectExit("smoke again", try h.run(&.{ "--gk-script", smoke, "--gk-headless", "--gk-out", two }), 0, "");
    const other = try std.fmt.allocPrint(a, "{s}/other", .{out});
    try h.expectExit("smoke other seed", try h.run(&.{ "--gk-script", smoke, "--gk-headless", "--gk-seed", "8", "--gk-out", other }), 0, "");
    const cwd = std.Io.Dir.cwd();
    const limit: std.Io.Limit = .limited(16 << 20);
    const shot_one = try cwd.readFileAlloc(io, try std.fmt.allocPrint(a, "{s}/smoke.png", .{one}), a, limit);
    const shot_two = try cwd.readFileAlloc(io, try std.fmt.allocPrint(a, "{s}/smoke.png", .{two}), a, limit);
    const shot_other = try cwd.readFileAlloc(io, try std.fmt.allocPrint(a, "{s}/smoke.png", .{other}), a, limit);
    if (shot_one.len < 1000 or !std.mem.eql(u8, shot_one, shot_two)) return error.ShotsDiffer;
    if (std.mem.eql(u8, shot_one, shot_other)) return error.SeedIgnored;

    // `--gk-window WxH` sets the starting window, so the headless shot (the drawable's size) has that size.
    const sized = try std.fmt.allocPrint(a, "{s}/sized", .{out});
    try h.expectExit("window size", try h.run(&.{ "--gk-script", smoke, "--gk-headless", "--gk-window", "320x200", "--gk-out", sized }), 0, "");
    const shot_sized = try cwd.readFileAlloc(io, try std.fmt.allocPrint(a, "{s}/smoke.png", .{sized}), a, limit);
    // PNG signature (8 bytes), IHDR length and type (8), then big-endian width and height.
    if (shot_sized.len < 24 or std.mem.readInt(u32, shot_sized[16..20], .big) != 320 or std.mem.readInt(u32, shot_sized[20..24], .big) != 200) {
        std.debug.print("--gk-window 320x200: shot is {d}x{d}\n", .{ std.mem.readInt(u32, shot_sized[16..20], .big), std.mem.readInt(u32, shot_sized[20..24], .big) });
        return error.WindowSizeIgnored;
    }
    for ([_][]const u8{ "320x", "64x63", "16385x64", "1280" }) |bad_size| {
        try h.expectExit("window size rejected", try h.run(&.{ "--gk-window", bad_size }), 2, "bad agent flag --gk-window");
    }

    // Replaying the smoke script while recording transcribes the injected input; the recording must run again.
    const recording = try std.fmt.allocPrint(a, "{s}/recorded.zon", .{out});
    try h.expectExit("record", try h.run(&.{ "--gk-script", smoke, "--gk-headless", "--gk-record", recording, "--gk-out", two }), 0, "recorded 6 steps");
    const recorded = try cwd.readFileAlloc(io, recording, a, limit);
    for ([_][]const u8{ ".tap = .{ .path = \"Button\" }", ".tap = .{ .path = \"Field\" }", ".text = \"hello\"", ".backspace" }) |needle| {
        if (std.mem.indexOf(u8, recorded, needle) == null) {
            std.debug.print("recording lacks {s}, got: {s}\n", .{ needle, recorded });
            return error.RecordingIncomplete;
        }
    }
    // The replay must reproduce the play: three taps counted and the typed text, minus the backspace.
    try h.expectExit("replay recording", try h.run(&.{ "--gk-script", recording, "--gk-headless" }), 0, "counter 3, field \"hell\"");

    // Capture: the step and the flag write numbered PNGs and a WAV, byte-identical on a second run, and the WAV holds
    // exactly `sample_rate / hz` samples per frame (`--gk-fixed-step 30` doubles it).
    const capture = try std.fmt.allocPrint(a, "{s}/example/scripts/capture.zon", .{h.root});
    const cap_one = try std.fmt.allocPrint(a, "{s}/cap-one", .{out});
    const cap_two = try std.fmt.allocPrint(a, "{s}/cap-two", .{out});
    try h.expectExit("capture", try h.run(&.{ "--gk-script", capture, "--gk-headless", "--gk-out", cap_one }), 0, " images, ");
    try h.expectExit("capture again", try h.run(&.{ "--gk-script", capture, "--gk-headless", "--gk-out", cap_two }), 0, " images, ");
    const images = try expectSameCapture(a, io, "{s}/clip", cap_one, cap_two, 60);
    if (images < 4) return error.CaptureTooShort;
    // Other rates, each from two separate runs; 7 Hz does not divide 48000, so frames hold different sample counts.
    for ([_]u16{ 30, 7 }) |hz| {
        const hz_text = try std.fmt.allocPrint(a, "{d}", .{hz});
        const slow_one = try std.fmt.allocPrint(a, "{s}/cap-{d}-one", .{ out, hz });
        const slow_two = try std.fmt.allocPrint(a, "{s}/cap-{d}-two", .{ out, hz });
        try h.expectExit("capture at a fixed step", try h.run(&.{ "--gk-script", capture, "--gk-headless", "--gk-fixed-step", hz_text, "--gk-out", slow_one }), 0, " images, ");
        try h.expectExit("capture at a fixed step again", try h.run(&.{ "--gk-script", capture, "--gk-headless", "--gk-fixed-step", hz_text, "--gk-out", slow_two }), 0, " images, ");
        _ = try expectSameCapture(a, io, "{s}/clip", slow_one, slow_two, hz);
    }
    // `--gk-capture DIR` records the whole run from frame 0, warm-up included. The directory is under `--gk-out`, so the
    // script's own shots stay out of the source tree.
    const flag_one = try std.fmt.allocPrint(a, "{s}/flag-one", .{out});
    const flag_two = try std.fmt.allocPrint(a, "{s}/flag-two", .{out});
    try h.expectExit("capture flag", try h.run(&.{ "--gk-script", smoke, "--gk-headless", "--gk-out", flag_one, "--gk-capture", "rec" }), 0, " images, ");
    try h.expectExit("capture flag again", try h.run(&.{ "--gk-script", smoke, "--gk-headless", "--gk-out", flag_two, "--gk-capture", "rec" }), 0, " images, ");
    const flag_images = try expectSameCapture(a, io, "{s}/rec", flag_one, flag_two, 60);
    if (flag_images < 10) return error.CaptureTooShort;
    try h.expectExit("capture into a path that cannot be a directory", try h.run(&.{ "--gk-script", smoke, "--gk-headless", "--gk-capture", "/dev/null/rec" }), 2, "--gk-capture /dev/null/rec");
    try h.expectExit("capture needs a direction", try h.run(&.{ "--gk-script", try h.data("fail_capture.zon"), "--gk-headless" }), 2, "media_stop without a running capture");

    try h.expectExit("expect failure", try h.run(&.{ "--gk-script", try h.data("fail_expect.zon"), "--gk-headless" }), 2, "step 2 (expect): text of \"Counter\" is \"0\", expected \"9\"");
    try h.expectExit("timeout", try h.run(&.{ "--gk-script", try h.data("fail_timeout.zon"), "--gk-headless" }), 2, "step 1 (wait_until): timed out after 5 frames");
    try h.expectExit("shot failure", try h.run(&.{ "--gk-script", try h.data("fail_shot.zon"), "--gk-headless" }), 2, "step 2 (shot)");
    std.debug.print("agent process tests passed: exit codes, messages, identical shots for one seed\n", .{});
}
