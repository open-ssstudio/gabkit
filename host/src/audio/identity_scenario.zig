//! A deterministic mixer scenario for the bus-insert identity test: voices on three buses, loops, steals, stops,
//! bus and master ramps, and a stream, rendered in odd-sized pieces. It only uses the mixer API that existed before
//! bus inserts, so the same text produced the golden hash on the pre-insert mixer.
const std = @import("std");
const audio = @import("../audio.zig");
const sdl = @import("sdl");
const fixtures = @import("audio_fixtures");
const Frame = audio.Frame;

fn lcg(state: *u32) f32 {
    state.* = state.* *% 1664525 +% 1013904223;
    return @as(f32, @floatFromInt(state.* >> 8)) / @as(f32, 1 << 24) * 2 - 1;
}

/// Renders the scenario and returns a hash of every output sample's bits.
pub fn render(allocator: std.mem.Allocator, options: audio.Options) !u64 {
    return renderWith(allocator, options, null, null, false);
}

pub const total_frames = 1000 + 3000 + 77 + 2048 + 1024 + 513 + 4096 + 1 + 2999 + 1500;

/// `render`, with `setup` called on the new mixer before anything plays (to add inserts) and every output sample copied
/// into `samples` (`total_frames` of them) when it is given. `fixed_gains` leaves out the bus and master gain changes
/// (a fade tail keeps the gains of the moment it started on a direct bus, and follows a ramp on a routed one).
pub fn renderWith(allocator: std.mem.Allocator, options: audio.Options, setup: ?*const fn (*audio.Mixer) anyerror!void, samples: ?[]Frame, fixed_gains: bool) !u64 {
    var mixer = try audio.Mixer.initHeadless(allocator, options);
    defer mixer.deinitHeadless();
    if (setup) |f| try f(&mixer);
    var written: usize = 0;
    var seed: u32 = 12345;
    var ids: [3]audio.ClipId = undefined;
    for (&ids, 0..) |*id, k| {
        const frames = try allocator.alloc(Frame, 5000 + 1300 * k);
        defer allocator.free(frames);
        for (frames, 0..) |*f, i| {
            const t: f32 = @floatFromInt(i);
            const tone = 0.35 * @sin(t * (0.02 + 0.013 * @as(f32, @floatFromInt(k))));
            f.* = .{ tone + 0.15 * lcg(&seed), 0.8 * tone - 0.1 * lcg(&seed) };
        }
        id.* = try mixer.loadPcm(.{ .format = sdl.SDL_AUDIO_F32, .channels = 2, .freq = audio.sample_rate }, std.mem.sliceAsBytes(frames), .{ .bus = k, .max_voices = 3 });
    }
    const stream = try mixer.openStream(fixtures.stereo44, .{ .bus = 2, .loop = true, .loop_start = 4000, .volume = 0.7 });
    const second = try mixer.openStream(fixtures.mono48, .{ .bus = 1, .loop = true, .volume = 0.6 });
    var hash: std.hash.Wyhash = .init(0);
    const sizes = [_]usize{ 1000, 3000, 77, 2048, 1024, 513, 4096, 1, 2999, 1500 };
    var handles: [8]?audio.VoiceHandle = @splat(null);
    for (sizes, 0..) |size, step| {
        switch (step) {
            0 => {
                handles[0] = try mixer.play(ids[0], .{ .volume = 0.9, .loop = true });
                handles[1] = try mixer.play(ids[1], .{ .volume = 0.6, .pitch = 1.25 });
                handles[2] = try mixer.play(ids[2], .{ .volume = 1, .pitch = 0.75, .loop = true });
            },
            1 => {
                _ = try mixer.playStream(stream, 0.05);
                if (!fixed_gains) _ = try mixer.setBusDb(1, -6);
                handles[3] = try mixer.play(ids[1], .{ .volume = 0.8 });
                handles[4] = try mixer.play(ids[1], .{ .volume = 0.8, .pitch = 1.1 });
            },
            2 => {
                if (!fixed_gains) _ = mixer.setMasterDb(-3);
                handles[5] = try mixer.play(ids[1], .{ .volume = 0.5, .pitch = 0.9 });
                _ = try mixer.setVoice(handles[0].?, .{ .volume = 0.4, .pitch = 1.5 });
            },
            3 => {
                if (!fixed_gains) _ = try mixer.setBusDb(2, -12);
                if (!fixed_gains) _ = try mixer.setBusDb(0, -2.5);
                _ = mixer.stop(handles[2].?);
                _ = try mixer.pauseStream(stream);
            },
            4 => {
                if (!fixed_gains) _ = try mixer.setBusDb(1, 0);
                handles[6] = try mixer.play(ids[0], .{ .volume = 1, .pitch = 2 });
                handles[7] = try mixer.play(ids[2], .{ .volume = 0.3 });
                _ = try mixer.setStreamVolume(stream, 0.4);
            },
            5 => {
                _ = try mixer.resumeStream(stream);
                // The global pool (6 voices) is full by now: these steal the oldest one-shot voices.
                for (0..6) |k| _ = try mixer.play(ids[(k * 2) % 3], .{ .volume = 0.4, .pitch = 0.8 + 0.1 * @as(f32, @floatFromInt(k)) });
            },
            6 => _ = mixer.stopAll(),
            7 => {
                _ = try mixer.play(ids[0], .{ .volume = 1, .loop = true });
                _ = try mixer.crossfade(stream, second, 0.02);
            },
            9 => _ = try mixer.stopStream(second, 0.02),
            else => {},
        }
        const out = try allocator.alloc(Frame, size);
        defer allocator.free(out);
        mixer.renderOffline(out);
        hash.update(std.mem.sliceAsBytes(out));
        if (samples) |dest| @memcpy(dest[written..][0..size], out);
        written += size;
    }
    return hash.final();
}
