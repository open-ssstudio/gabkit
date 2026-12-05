//! Streamed Ogg music through the host mixer.
//!
//!   zig build audio-demo -- [FILE.ogg] [--seconds N] [--loop-start FRAME]   play FILE (default: the test tones) on the default device
//!   zig build audio-demo -- --check                    headless: SDL's dummy driver, asserts the streams advanced
//!   zig build audio-demo -- --bench [FILE.ogg] [--loop-start FRAME]   mixer cost per 1,024-frame chunk with a stream playing
//!   zig build audio-demo -- --inserts [--seconds N]    play bus inserts: music under a low-pass sweep, then ducked by a voice
//!   (--check also runs the layer check headless: two linked streams fade, pause and resume together and mix equal frames,
//!   the inserts check headless: it measures the low-pass cut and the duck depth and asserts both,
//!   and the pan check: a tone panned hard left, hard right and centre, with the L and R peaks asserted)
const std = @import("std");
const host = @import("gk_host");
const fixtures = @import("audio_fixtures");
const audio = host.audio;
const sdl = host.sdl;

const Mode = enum { play, check, bench, inserts };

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
        } else if (std.mem.eql(u8, args[i], "--inserts")) {
            mode = .inserts;
        } else if (std.mem.eql(u8, args[i], "--seconds") and i + 1 < args.len) {
            i += 1;
            seconds = try std.fmt.parseFloat(f32, args[i]);
        } else if (std.mem.eql(u8, args[i], "--loop-start") and i + 1 < args.len) {
            i += 1;
            loop_start = try std.fmt.parseInt(u32, args[i], 10);
        } else if (file == null and !std.mem.startsWith(u8, args[i], "--")) {
            file = args[i];
        } else {
            std.debug.print("usage: audio-demo [FILE.ogg] [--seconds N] [--loop-start FRAME] | --check | --bench [FILE.ogg] | --inserts [--seconds N]\n", .{});
            return error.BadArguments;
        }
    }
    const bytes: ?[]u8 = if (file) |path| try std.Io.Dir.cwd().readFileAlloc(init.io, path, init.gpa, .limited(256 << 20)) else null;
    defer if (bytes) |b| init.gpa.free(b);

    sdl.SDL_SetMainReady();
    // The check and the benchmark never need a sound card.
    if ((mode == .check or mode == .bench) and !sdl.SDL_SetHintWithPriority(sdl.SDL_HINT_AUDIO_DRIVER, "dummy", sdl.SDL_HINT_OVERRIDE)) return error.SdlHint;
    run(init.gpa, mode, bytes, seconds, loop_start) catch |failure| {
        std.debug.print("audio-demo: {s}: {s}\n", .{ @errorName(failure), sdl.SDL_GetError() });
        return failure;
    };
}

fn run(gpa: std.mem.Allocator, mode: Mode, bytes: ?[]const u8, seconds: f32, loop_start: u32) !void {
    if (mode == .inserts) return playInserts(gpa, seconds);
    const mixer = try audio.Mixer.init(gpa, .{ .clips = 1, .voices = 2, .streams = 2 });
    defer mixer.deinit();
    switch (mode) {
        .check => {
            try check(mixer);
            try layerCheck(gpa);
            try insertsCheck(gpa);
            try panCheck(gpa);
        },
        .bench => try bench(mixer, bytes, loop_start),
        .play => try play(mixer, bytes, seconds, loop_start),
        .inserts => unreachable,
    }
}

const Waves = struct { music: audio.ClipId, voice: audio.ClipId };

/// Music (1 kHz at 0.4 and 8 kHz at 0.3) on bus 0 and a 500 Hz voice at 0.5 on bus 1, as 0.1 s loops (whole periods).
fn loadWaves(mixer: *audio.Mixer) !Waves {
    var music: [4800]audio.Frame = undefined;
    var voice: [4800]audio.Frame = undefined;
    for (&music, &voice, 0..) |*m, *v, i| {
        const t: f32 = @floatFromInt(i);
        const low = 0.4 * @sin(2 * std.math.pi * 100 * t / 4800);
        const high = 0.3 * @sin(2 * std.math.pi * 800 * t / 4800);
        m.* = .{ low + high, low + high };
        const speech = 0.5 * @sin(2 * std.math.pi * 50 * t / 4800);
        v.* = .{ speech, speech };
    }
    const source: sdl.SDL_AudioSpec = .{ .format = sdl.SDL_AUDIO_F32, .channels = 2, .freq = audio.sample_rate };
    return .{
        .music = try mixer.loadPcm(source, std.mem.sliceAsBytes(&music), .{ .bus = 0 }),
        .voice = try mixer.loadPcm(source, std.mem.sliceAsBytes(&voice), .{ .bus = 1 }),
    };
}

/// The amplitude of the component at `hz` in a window of whole periods.
fn amplitudeAt(frames: []const audio.Frame, hz: f64) f64 {
    var re: f64 = 0;
    var im: f64 = 0;
    for (frames, 0..) |f, i| {
        const phase = 2 * std.math.pi * hz * @as(f64, @floatFromInt(i)) / audio.sample_rate;
        re += f[0] * @cos(phase);
        im += f[0] * @sin(phase);
    }
    return 2 * @sqrt(re * re + im * im) / @as(f64, @floatFromInt(frames.len));
}

fn dbOf(ratio: f64) f64 {
    return 20 * std.math.log10(ratio);
}

/// Headless: renders the mixer on this thread (the device is paused) and asserts what the two built-in inserts do.
fn insertsCheck(gpa: std.mem.Allocator) !void {
    const mixer = try audio.Mixer.init(gpa, .{ .clips = 2, .voices = 4, .buses = 2, .insert_buses = 2 });
    defer mixer.deinit();
    const waves = try loadWaves(mixer);
    var filter = audio.defaults.lowpass.Instance.init(.{ .cutoff_hz = 20_000 });
    var ducker = audio.defaults.duck.Instance.init(.{ .threshold_db = -30, .depth_db = 12, .attack_ms = 20, .release_ms = 200 });
    _ = try mixer.addInsert(0, filter.insert(), .{ .order = 0 });
    _ = try mixer.addInsert(0, ducker.insert(), .{ .order = 1, .key_bus = 1 });
    _ = try mixer.play(waves.music, .{ .loop = true });
    var window: [4800]audio.Frame = undefined;
    var settle: [48_000]audio.Frame = undefined;

    // Wide open: both partials of the music pass.
    mixer.renderOffline(&settle);
    mixer.renderOffline(&window);
    const open_high = amplitudeAt(&window, 8000);
    const open_low = amplitudeAt(&window, 1000);
    if (@abs(dbOf(open_low / 0.4)) > 0.3 or @abs(dbOf(open_high / 0.3)) > 0.3) return error.InsertsNotTransparent;

    // The low-pass: sweep the cutoff down to 1 kHz; the 8 kHz partial must drop by more than 30 dB, the 1 kHz one stay within 4 dB.
    for ([_]f32{ 8000, 4000, 2000, 1000 }) |hz| {
        filter.set(.cutoff_hz, hz);
        mixer.renderOffline(&window);
    }
    mixer.renderOffline(&settle);
    mixer.renderOffline(&window);
    const cut = -dbOf(amplitudeAt(&window, 8000) / 0.3);
    const kept = dbOf(amplitudeAt(&window, 1000) / 0.4);
    if (cut < 30 or kept < -4) return error.LowPassTooWeakOrTooStrong;

    // The duck: a voice on the key bus turns the music down by the depth within the attack, and it comes back after the release.
    filter.set(.cutoff_hz, 20_000);
    mixer.renderOffline(&settle);
    const voice = (try mixer.play(waves.voice, .{ .loop = true })).?;
    mixer.renderOffline(settle[0..2400]); // 50 ms: past the 20 ms attack
    mixer.renderOffline(&window);
    const ducked = -dbOf(amplitudeAt(&window, 1000) / 0.4);
    if (@abs(ducked - 12) > 0.5) return error.DuckDepthWrong;
    _ = mixer.stop(voice);
    mixer.renderOffline(settle[0..14_400]); // 300 ms: past hold (10 ms) and the 200 ms release
    mixer.renderOffline(&window);
    const recovered = -dbOf(amplitudeAt(&window, 1000) / 0.4);
    if (@abs(recovered) > 0.5) return error.DuckDidNotRecover;
    if (mixer.insertFaults() != 0 or mixer.droppedCommands() != 0) return error.AudioFailed;
    std.debug.print("audio-demo inserts check: ok, low-pass at 1 kHz cut 8 kHz by {d:.1} dB and kept 1 kHz within {d:.1} dB; duck depth {d:.2} dB, recovered to {d:.2} dB\n", .{ cut, -kept, ducked, recovered });
}

/// Headless: a 0.5-peak tone (mono source, upmixed) panned hard left, then hard right through `setVoice`, then centred.
fn panCheck(gpa: std.mem.Allocator) !void {
    const mixer = try audio.Mixer.init(gpa, .{ .clips = 1, .voices = 2 });
    defer mixer.deinit();
    var tone: [4800]f32 = undefined;
    for (&tone, 0..) |*v, i| v.* = 0.5 * @sin(2 * std.math.pi * 100 * @as(f32, @floatFromInt(i)) / 4800);
    const clip = try mixer.loadPcm(.{ .format = sdl.SDL_AUDIO_F32, .channels = 1, .freq = audio.sample_rate }, std.mem.sliceAsBytes(&tone), .{});
    const voice = (try mixer.play(clip, .{ .loop = true, .pan = -1 })).?;
    var window: [4800]audio.Frame = undefined;
    var settle: [4800]audio.Frame = undefined;
    var peaks: [3][2]f32 = undefined;
    for (&peaks, [_]f32{ -1, 1, 0 }) |*peak, pan| {
        _ = try mixer.setVoice(voice, .{ .pan = pan });
        mixer.renderOffline(&settle); // past the 3 ms ramp
        mixer.renderOffline(&window);
        peak.* = .{ 0, 0 };
        for (window) |f| {
            peak[0] = @max(peak[0], @abs(f[0]));
            peak[1] = @max(peak[1], @abs(f[1]));
        }
    }
    const near = 0.5 * std.math.sqrt2;
    if (peaks[0][1] != 0 or @abs(peaks[0][0] - near) > 0.005) return error.PanHardLeftWrong;
    if (peaks[1][0] != 0 or @abs(peaks[1][1] - near) > 0.005) return error.PanHardRightWrong;
    if (@abs(peaks[2][0] - 0.5) > 0.005 or @abs(peaks[2][1] - 0.5) > 0.005) return error.PanCentreNotUnity;
    if (mixer.droppedCommands() != 0) return error.AudioFailed;
    std.debug.print("audio-demo pan check: ok, hard left L {d:.3} R {d:.3}, hard right L {d:.3} R {d:.3}, centre L {d:.3} R {d:.3} (tone peak 0.5)\n", .{ peaks[0][0], peaks[0][1], peaks[1][0], peaks[1][1], peaks[2][0], peaks[2][1] });
}

/// Audible: the music under a low-pass sweep (20 kHz down to 300 Hz and back), then ducked by a voice tone.
fn playInserts(gpa: std.mem.Allocator, seconds: f32) !void {
    const mixer = try audio.Mixer.init(gpa, .{ .clips = 2, .voices = 4, .buses = 2, .insert_buses = 2 });
    defer mixer.deinit();
    const waves = try loadWaves(mixer);
    var filter = audio.defaults.lowpass.Instance.init(.{});
    var ducker = audio.defaults.duck.Instance.init(.{ .depth_db = 12, .attack_ms = 30, .release_ms = 400 });
    _ = try mixer.addInsert(0, filter.insert(), .{});
    _ = try mixer.addInsert(0, ducker.insert(), .{ .key_bus = 1 });
    _ = try mixer.play(waves.music, .{ .loop = true, .volume = 0.5 });
    try mixer.@"resume"();
    std.debug.print("inserts demo, {d} s: low-pass sweep, then the voice ducks the music\n", .{seconds});
    const start = sdl.SDL_GetTicks();
    var voice: ?audio.VoiceHandle = null;
    while (true) {
        const t = @as(f32, @floatFromInt(sdl.SDL_GetTicks() - start)) / 1000;
        if (t >= seconds) break;
        const phase = t / seconds;
        // The sweep fills the first half; a voice pulse (0.7 s on, 1.3 s off) runs in the second.
        const sweep = 0.5 - 0.5 * @cos(std.math.pi * 2 * @min(phase * 2, 1));
        filter.set(.cutoff_hz, 20_000 * std.math.pow(f32, 300.0 / 20_000.0, sweep));
        if (phase > 0.5) {
            const on = @mod(t, 2.0) < 0.7;
            if (on and voice == null) voice = try mixer.play(waves.voice, .{ .loop = true, .volume = 0.6 });
            if (!on) if (voice) |v| {
                _ = mixer.stop(v);
                voice = null;
            };
        }
        sdl.SDL_Delay(10);
    }
    if (voice) |v| _ = mixer.stop(v);
    sdl.SDL_Delay(400);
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

/// Two linked layers of one loop: the second fades in, the pair pauses and resumes together, and both have mixed the same
/// number of frames at the end, across several passes of the loop.
fn layerCheck(gpa: std.mem.Allocator) !void {
    const mixer = try audio.Mixer.init(gpa, .{ .clips = 1, .voices = 1, .streams = 2 });
    defer mixer.deinit();
    const base = try mixer.openStream(fixtures.stereo44, .{ .loop = true, .loop_start = 4000 });
    const layer = try mixer.openStream(fixtures.stereo44, .{ .loop = true, .loop_start = 4000, .volume = 0 });
    try mixer.linkStreams(base, &.{layer});
    if (!try mixer.playStream(base, 0)) return error.QueueFull;
    try mixer.@"resume"();
    try waitFor(mixer, base, audio.sample_rate / 4);
    if (!try mixer.fadeStreamVolume(layer, 1, 0.1)) return error.QueueFull;
    try waitFor(mixer, base, audio.sample_rate);
    if (!try mixer.pauseStream(base)) return error.QueueFull;
    try waitState(mixer, layer, .paused);
    try waitState(mixer, base, .paused);
    if (!try mixer.resumeStream(base)) return error.QueueFull;
    try waitFor(mixer, base, audio.sample_rate * 3 / 2);
    if (!try mixer.stopStream(base, 0.01)) return error.QueueFull;
    try waitState(mixer, layer, .finished);
    try waitState(mixer, base, .finished);
    const frames = mixer.streamStatus(base).?.played_frames;
    if (frames != mixer.streamStatus(layer).?.played_frames) return error.LayersDrifted;
    if (mixer.failedWrites() != 0 or mixer.droppedCommands() != 0) return error.AudioFailed;
    if (mixer.reclaimStreams() != 2) return error.ReclaimFailed;
    std.debug.print("audio-demo layer check: ok, two linked layers mixed {d} frames each, paused and resumed together\n", .{frames});
}

fn waitState(mixer: *audio.Mixer, id: audio.StreamId, state: audio.StreamState) !void {
    const deadline = sdl.SDL_GetTicks() + 2000;
    while (mixer.streamStatus(id).?.state != state) {
        if (sdl.SDL_GetTicks() >= deadline) return error.StateStalled;
        sdl.SDL_Delay(2);
    }
}

fn bench(mixer: *audio.Mixer, bytes: ?[]const u8, loop_start: u32) !void {
    const chunks = 4000;
    const cases = [_]struct { name: []const u8, data: []const u8, loop_start: u32 }{
        .{ .name = "fixture 48 kHz mono, loops from start", .data = fixtures.mono48, .loop_start = 0 },
        .{ .name = "fixture 44.1 kHz stereo, loops from 4000", .data = fixtures.stereo44, .loop_start = 4000 },
    };
    for (cases) |case| try benchCase(mixer, case.name, case.data, case.loop_start, chunks);
    if (bytes) |data| try benchCase(mixer, "FILE", data, loop_start, chunks);
    try benchInserts(mixer.allocator);
}

/// Four voices on bus 0 per 1,024-frame chunk: direct, through the submix with no insert but a key listener, and with
/// the low-pass and the ducker on the bus.
fn benchInserts(gpa: std.mem.Allocator) !void {
    const chunks = 4000;
    const names = [_][]const u8{ "4 voices, bus direct", "4 voices, bus 0 submixed as a key (an inert duck on bus 1)", "4 voices, low-pass 1 stage", "4 voices, low-pass 2 stages + duck keyed on bus 1" };
    for (names, 0..) |name, variant| {
        const mixer = try audio.Mixer.init(gpa, .{ .clips = 2, .voices = 8, .buses = 2, .insert_buses = if (variant == 0) 0 else 2 });
        defer mixer.deinit();
        const waves = try loadWaves(mixer);
        var filter = audio.defaults.lowpass.Instance.init(.{ .cutoff_hz = 2000, .stages = if (variant == 3) 2 else 1 });
        var ducker = audio.defaults.duck.Instance.init(.{});
        var listener = audio.defaults.duck.Instance.init(.{ .depth_db = 0 });
        if (variant == 1) _ = try mixer.addInsert(1, listener.insert(), .{ .key_bus = 0 });
        if (variant >= 2) _ = try mixer.addInsert(0, filter.insert(), .{});
        if (variant == 3) _ = try mixer.addInsert(0, ducker.insert(), .{ .key_bus = 1 });
        for (0..4) |k| _ = try mixer.play(waves.music, .{ .loop = true, .pitch = 1 + 0.01 * @as(f32, @floatFromInt(k)) });
        _ = try mixer.play(waves.voice, .{ .loop = true });
        var block: [1024]audio.Frame = undefined;
        for (0..8) |_| mixer.renderOffline(&block);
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
        std.debug.print("{s}: {d:.1} us average, {d:.1} us worst per 1,024-frame chunk\n", .{ name, average, @as(f64, @floatFromInt(worst)) / 1000 });
    }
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
