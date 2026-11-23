//! Streamed Ogg music through the host mixer.
//!
//!   zig build audio-demo -- [FILE.ogg] [--seconds N] [--loop-start FRAME]   play FILE (default: the test tones) on the default device
//!   zig build audio-demo -- --check                    headless: SDL's dummy driver, asserts the streams advanced
//!   zig build audio-demo -- --bench [FILE.ogg] [--loop-start FRAME]   mixer cost per 1,024-frame chunk with a stream playing
const std = @import("std");
const host = @import("gk_host");
const fixtures = @import("audio_fixtures");
const audio = host.audio;
const sdl = host.sdl;

const Mode = enum { play, check, bench };

pub fn main(init: std.process.Init) !void {
    defer sdl.SDL_Quit();
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var mode: Mode = .play;
    var file: ?[:0]const u8 = null;
    var seconds: f32 = 8;
    var loop_start: u32 = 0;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--check")) {
            mode = .check;
        } else if (std.mem.eql(u8, args[i], "--bench")) {
            mode = .bench;
        } else if (std.mem.eql(u8, args[i], "--seconds") and i + 1 < args.len) {
            i += 1;
            seconds = try std.fmt.parseFloat(f32, args[i]);
        } else if (std.mem.eql(u8, args[i], "--loop-start") and i + 1 < args.len) {
            i += 1;
            loop_start = try std.fmt.parseInt(u32, args[i], 10);
        } else if (file == null and !std.mem.startsWith(u8, args[i], "--")) {
            file = args[i];
        } else {
            std.debug.print("usage: audio-demo [FILE.ogg] [--seconds N] [--loop-start FRAME] | --check | --bench [FILE.ogg]\n", .{});
            return error.BadArguments;
        }
    }
    const bytes: ?[]u8 = if (file) |path| try std.Io.Dir.cwd().readFileAlloc(init.io, path, init.gpa, .limited(256 << 20)) else null;
    defer if (bytes) |b| init.gpa.free(b);

    sdl.SDL_SetMainReady();
    // The check and the benchmark never need a sound card.
    if (mode != .play and !sdl.SDL_SetHintWithPriority(sdl.SDL_HINT_AUDIO_DRIVER, "dummy", sdl.SDL_HINT_OVERRIDE)) return error.SdlHint;
    run(init.gpa, mode, bytes, seconds, loop_start) catch |failure| {
        std.debug.print("audio-demo: {s}: {s}\n", .{ @errorName(failure), sdl.SDL_GetError() });
        return failure;
    };
}

fn run(gpa: std.mem.Allocator, mode: Mode, bytes: ?[]const u8, seconds: f32, loop_start: u32) !void {
    const mixer = try audio.Mixer.init(gpa, .{ .clips = 1, .voices = 2, .streams = 2 });
    defer mixer.deinit();
    switch (mode) {
        .check => try check(mixer),
        .bench => try bench(mixer, bytes, loop_start),
        .play => try play(mixer, bytes, seconds, loop_start),
    }
}

fn waitFor(mixer: *audio.Mixer, id: audio.StreamId, frames: u64) !void {
    const deadline = sdl.SDL_GetTicks() + 5000;
    while ((mixer.streamStatus(id) orelse return error.StreamGone).played_frames < frames) {
        if (sdl.SDL_GetTicks() >= deadline) return error.StreamStalled;
        sdl.SDL_Delay(5);
    }
}

fn check(mixer: *audio.Mixer) !void {
    // A looping 44.1 kHz stereo stream (0.5 s long, so one second proves two passes), then a crossfade to a mono one.
    const first = try mixer.openStream(fixtures.stereo44, .{ .loop = true, .loop_start = 4000 });
    const second = try mixer.openStream(fixtures.mono48, .{ .loop = true });
    if (!try mixer.playStream(first, 0)) return error.QueueFull;
    try mixer.@"resume"();
    try waitFor(mixer, first, audio.sample_rate);
    if (!try mixer.crossfade(first, second, 0.05)) return error.QueueFull;
    try waitFor(mixer, second, audio.sample_rate / 2);
    const gone = mixer.streamStatus(first).?;
    if (gone.state != .finished) return error.CrossfadeDidNotFinish;
    if (!try mixer.stopStream(second, 0.01)) return error.QueueFull;
    const deadline = sdl.SDL_GetTicks() + 2000;
    while (mixer.streamStatus(second).?.state != .finished) {
        if (sdl.SDL_GetTicks() >= deadline) return error.StopStalled;
        sdl.SDL_Delay(5);
    }
    if (mixer.failedWrites() != 0 or mixer.droppedCommands() != 0) return error.AudioFailed;
    if (mixer.reclaimStreams() != 2) return error.ReclaimFailed;
    std.debug.print("audio-demo check: ok, looped stream played {d} frames, crossfaded to a second stream\n", .{gone.played_frames});
}

fn bench(mixer: *audio.Mixer, bytes: ?[]const u8, loop_start: u32) !void {
    const chunks = 4000;
    const cases = [_]struct { name: []const u8, data: []const u8, loop_start: u32 }{
        .{ .name = "fixture 48 kHz mono, loops from start", .data = fixtures.mono48, .loop_start = 0 },
        .{ .name = "fixture 44.1 kHz stereo, loops from 4000", .data = fixtures.stereo44, .loop_start = 4000 },
    };
    for (cases) |case| try benchCase(mixer, case.name, case.data, case.loop_start, chunks);
    if (bytes) |data| try benchCase(mixer, "FILE", data, loop_start, chunks);
}

fn benchCase(mixer: *audio.Mixer, name: []const u8, data: []const u8, loop_start: u32, chunks: usize) !void {
    const opened_at = sdl.SDL_GetTicksNS();
    const id = try mixer.openStream(data, .{ .loop = true, .loop_start = loop_start });
    const open_ms = @as(f64, @floatFromInt(sdl.SDL_GetTicksNS() - opened_at)) / 1e6;
    _ = try mixer.playStream(id, 0);
    var block: [1024]audio.Frame = undefined;
    for (0..8) |_| mixer.renderOffline(&block); // warm caches and take the first commands
    var total: u64 = 0;
    var worst: u64 = 0;
    for (0..chunks) |_| {
        const start = sdl.SDL_GetTicksNS();
        mixer.renderOffline(&block);
        const elapsed = sdl.SDL_GetTicksNS() - start;
        total += elapsed;
        worst = @max(worst, elapsed);
    }
    const average = @as(f64, @floatFromInt(total)) / @as(f64, @floatFromInt(chunks)) / 1000;
    std.debug.print("{s}: open {d:.2} ms; {d:.1} us average, {d:.1} us worst per 1,024-frame chunk ({d:.1}% of the 21.3 ms budget on average)\n", .{
        name,
        open_ms,
        average,
        @as(f64, @floatFromInt(worst)) / 1000,
        average / 213,
    });
    _ = try mixer.stopStream(id, 0);
    mixer.renderOffline(&block);
    _ = mixer.reclaimStreams();
}

fn play(mixer: *audio.Mixer, bytes: ?[]const u8, seconds: f32, loop_start: u32) !void {
    const music = try mixer.openStream(bytes orelse fixtures.stereo44, .{ .loop = true, .loop_start = loop_start });
    _ = try mixer.playStream(music, 0.5);
    try mixer.@"resume"();
    std.debug.print("playing {s} for {d} s\n", .{ if (bytes == null) "the test tones" else "FILE", seconds });
    sdl.SDL_Delay(@intFromFloat(seconds * 1000));
    _ = try mixer.stopStream(music, 0.5);
    sdl.SDL_Delay(600);
}
