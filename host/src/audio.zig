//! Preloaded effects mixed on the game thread into one SDL playback stream.
const std = @import("std");
const sdl = @import("sdl");
const dbToGain = @import("gk_ui_policy").audio.dbToVolume01;
const Allocator = std.mem.Allocator;

pub const sample_rate = 48_000;
const Frame = [2]f32;
const spec: sdl.SDL_AudioSpec = .{ .format = sdl.SDL_AUDIO_F32, .channels = 2, .freq = sample_rate };
const queue_frames = 3072;
const warm_frames = 4096;

pub const ClipId = enum(usize) { _ };
pub const Options = struct {
    clips: usize,
    voices: usize,
    buses: usize = 1,
};
pub const ClipOptions = struct {
    bus: usize = 0,
    max_voices: usize = 4,
};
pub const PlayOptions = struct {
    volume: f32 = 1,
    /// Playback rate ratio. 1 is original pitch and 2 is one octave higher.
    pitch: f32 = 1,
};

const Clip = struct {
    frames: []const Frame,
    options: ClipOptions,
};

const Voice = struct {
    clip: ClipId,
    position: f64 = 0,
    volume: f32,
    pitch: f32,
};

const Core = struct {
    voices: std.ArrayList(Voice),
    clips: []Clip,
    clip_count: usize = 0,
    buses: []f32,
    master: f32 = 1,
    paused: bool = true,

    fn init(allocator: Allocator, options: Options) !Core {
        if (options.voices == 0 or options.clips == 0 or options.buses == 0) return error.InvalidCapacity;
        var voices = try std.ArrayList(Voice).initCapacity(allocator, options.voices);
        errdefer voices.deinit(allocator);
        const clips = try allocator.alloc(Clip, options.clips);
        errdefer allocator.free(clips);
        const buses = try allocator.alloc(f32, options.buses);
        @memset(buses, 1);
        return .{ .voices = voices, .clips = clips, .buses = buses };
    }

    fn deinit(self: *Core, allocator: Allocator) void {
        for (self.clips[0..self.clip_count]) |clip| allocator.free(clip.frames);
        allocator.free(self.clips);
        allocator.free(self.buses);
        self.voices.deinit(allocator);
    }

    fn play(self: *Core, id: ClipId, options: PlayOptions) !void {
        if (@backingInt(id) >= self.clip_count) return error.UnknownClip;
        if (!std.math.isFinite(options.pitch) or options.pitch <= 0 or
            !std.math.isFinite(options.volume)) return error.InvalidVoice;
        if (self.paused) return error.Paused;

        var matches: usize = 0;
        var oldest: usize = 0;
        for (self.voices.items, 0..) |voice, i| {
            if (voice.clip != id) continue;
            if (matches == 0) oldest = i;
            matches += 1;
        }
        if (matches == self.clips[@backingInt(id)].options.max_voices) {
            _ = self.voices.orderedRemove(oldest);
        } else if (self.voices.items.len == self.voices.capacity) {
            _ = self.voices.orderedRemove(0);
        }
        self.voices.appendAssumeCapacity(.{
            .clip = id,
            .volume = std.math.clamp(options.volume, 0, 1),
            .pitch = options.pitch,
        });
    }

    fn mix(self: *Core, output: []Frame) void {
        @memset(output, .{ 0, 0 });
        if (self.paused) return;

        var live: usize = 0;
        for (self.voices.items) |original| {
            var voice = original;
            const clip = self.clips[@backingInt(voice.clip)];
            const end: f64 = @floatFromInt(clip.frames.len);
            const gain = voice.volume * self.buses[clip.options.bus] * self.master;
            for (output) |*frame| {
                if (voice.position >= end) break;
                const index: usize = @intFromFloat(voice.position);
                const from = clip.frames[index];
                const to = clip.frames[@min(index + 1, clip.frames.len - 1)];
                const frac: f32 = @floatCast(voice.position - @as(f64, @floatFromInt(index)));
                inline for (0..2) |ch| frame[ch] += (from[ch] + (to[ch] - from[ch]) * frac) * gain;
                voice.position += voice.pitch;
            }
            if (voice.position < end) {
                self.voices.items[live] = voice;
                live += 1;
            }
        }
        self.voices.items.len = live;
        for (output) |*frame| {
            inline for (0..2) |ch| frame[ch] = std.math.clamp(frame[ch], -1, 1);
        }
    }
};

/// All methods run on the game thread. Initialize and load clips before calling resume.
pub const Mixer = struct {
    allocator: Allocator,
    stream: *sdl.SDL_AudioStream,
    core: Core,
    scratch: [queue_frames]Frame = undefined,

    pub fn init(allocator: Allocator, options: Options) !Mixer {
        var core = try Core.init(allocator, options);
        errdefer core.deinit(allocator);
        if (!sdl.SDL_InitSubSystem(sdl.SDL_INIT_AUDIO)) return error.AudioInit;
        errdefer sdl.SDL_QuitSubSystem(sdl.SDL_INIT_AUDIO);
        const stream = sdl.SDL_OpenAudioDeviceStream(sdl.SDL_AUDIO_DEVICE_DEFAULT_PLAYBACK, &spec, null, null) orelse
            return error.AudioOpen;
        errdefer sdl.SDL_DestroyAudioStream(stream);
        try checkDevicePeriod(stream);

        // SDL 3.4 retains four 8 KiB copy-queue chunks. A 24 KiB queue can span four
        // chunks when the read position is inside the head chunk.
        const silence: [warm_frames]Frame = @splat(.{ 0, 0 });
        if (!sdl.SDL_PutAudioStreamData(stream, &silence, @sizeOf(@TypeOf(silence))) or
            !sdl.SDL_ClearAudioStream(stream)) return error.AudioQueue;
        return .{ .allocator = allocator, .stream = stream, .core = core };
    }

    pub fn deinit(self: *Mixer) void {
        sdl.SDL_DestroyAudioStream(self.stream);
        sdl.SDL_QuitSubSystem(sdl.SDL_INIT_AUDIO);
        self.core.deinit(self.allocator);
        self.* = undefined;
    }

    /// Copies and converts interleaved PCM into mixer frames at load time.
    pub fn loadPcm(self: *Mixer, source: sdl.SDL_AudioSpec, bytes: []const u8, options: ClipOptions) !ClipId {
        if (self.core.clip_count == self.core.clips.len) return error.ClipCapacity;
        if (options.bus >= self.core.buses.len or options.max_voices == 0) return error.InvalidClip;
        if (source.freq <= 0 or (source.channels != 1 and source.channels != 2)) return error.InvalidPcm;
        const sample_bits: usize = switch (source.format) {
            sdl.SDL_AUDIO_U8, sdl.SDL_AUDIO_S8 => 8,
            sdl.SDL_AUDIO_S16LE, sdl.SDL_AUDIO_S16BE => 16,
            sdl.SDL_AUDIO_S32LE, sdl.SDL_AUDIO_S32BE, sdl.SDL_AUDIO_F32LE, sdl.SDL_AUDIO_F32BE => 32,
            else => return error.InvalidPcm,
        };
        const frame_bytes = @as(usize, @intCast(source.channels)) * (sample_bits / 8);
        if (bytes.len == 0 or bytes.len > std.math.maxInt(c_int) or bytes.len % frame_bytes != 0)
            return error.InvalidPcm;

        // SDL's converter reads typed samples from its input instead of copying it.
        const alignment = std.mem.Alignment.of(f32);
        const aligned = if (alignment.check(@intFromPtr(bytes.ptr))) null else try self.allocator.alignedAlloc(u8, alignment, bytes.len);
        defer if (aligned) |copy| self.allocator.free(copy);
        if (aligned) |copy| @memcpy(copy, bytes);

        var converted: [*c]u8 = null;
        var length: c_int = 0;
        if (!sdl.SDL_ConvertAudioSamples(&source, if (aligned) |copy| copy.ptr else bytes.ptr, @intCast(bytes.len), &spec, &converted, &length))
            return error.AudioConvert;
        defer sdl.SDL_free(converted);
        if (length <= 0 or @mod(length, @sizeOf(Frame)) != 0) return error.InvalidPcm;
        const frames = try self.allocator.alloc(Frame, @as(usize, @intCast(length)) / @sizeOf(Frame));
        @memcpy(std.mem.sliceAsBytes(frames), converted[0..@intCast(length)]);
        for (frames) |*frame| {
            for (frame) |*sample| sample.* = if (std.math.isFinite(sample.*)) std.math.clamp(sample.*, -1, 1) else 0;
        }

        const id: ClipId = @fromBackingInt(@intCast(self.core.clip_count));
        self.core.clips[self.core.clip_count] = .{ .frames = frames, .options = options };
        self.core.clip_count += 1;
        return id;
    }

    pub fn loadWav(self: *Mixer, bytes: []const u8, options: ClipOptions) !ClipId {
        const io = sdl.SDL_IOFromConstMem(bytes.ptr, bytes.len) orelse return error.AudioWav;
        var source: sdl.SDL_AudioSpec = undefined;
        var pcm: [*c]u8 = null;
        var length: u32 = 0;
        if (!sdl.SDL_LoadWAV_IO(io, true, &source, &pcm, &length)) return error.AudioWav;
        defer sdl.SDL_free(pcm);
        return self.loadPcm(source, pcm[0..length], options);
    }

    pub fn play(self: *Mixer, clip: ClipId, options: PlayOptions) !void {
        try self.core.play(clip, options);
    }

    pub fn setMasterDb(self: *Mixer, db: f32) void {
        self.core.master = dbToGain(if (db > 0) 0 else db);
    }

    pub fn setBusDb(self: *Mixer, bus: usize, db: f32) error{UnknownBus}!void {
        if (bus >= self.core.buses.len) return error.UnknownBus;
        self.core.buses[bus] = dbToGain(if (db > 0) 0 else db);
    }

    /// Top up the bounded queue once per frame, after issuing play/volume changes.
    pub fn pump(self: *Mixer) !void {
        if (self.core.paused) return;
        try checkDevicePeriod(self.stream);
        const queued = sdl.SDL_GetAudioStreamQueued(self.stream);
        if (queued < 0) return error.AudioQueue;
        const frames = self.scratch[0..queue_frames -| (@as(usize, @intCast(queued)) / @sizeOf(Frame))];
        if (frames.len == 0) return;
        self.core.mix(frames);
        const bytes = std.mem.sliceAsBytes(frames);
        if (!sdl.SDL_PutAudioStreamData(self.stream, bytes.ptr, @intCast(bytes.len))) return error.AudioQueue;
    }

    pub fn pause(self: *Mixer) !void {
        if (!sdl.SDL_PauseAudioStreamDevice(self.stream)) return error.AudioPause;
        self.core.paused = true;
        if (!sdl.SDL_ClearAudioStream(self.stream)) return error.AudioQueue;
    }

    pub fn @"resume"(self: *Mixer) !void {
        if (!sdl.SDL_ResumeAudioStreamDevice(self.stream)) return error.AudioResume;
        self.core.paused = false;
    }
};

fn checkDevicePeriod(stream: *sdl.SDL_AudioStream) !void {
    var device: sdl.SDL_AudioSpec = undefined;
    var period: c_int = undefined;
    if (!sdl.SDL_GetAudioDeviceFormat(sdl.SDL_GetAudioStreamDevice(stream), &device, &period))
        return error.AudioDeviceFormat;
    // Leave a few source frames for SDL's resampler lookahead and fractional frame rounding.
    const usable_frames = queue_frames - @as(i64, if (device.freq == sample_rate) 0 else 16);
    if (@as(i64, period) * sample_rate > usable_frames * device.freq) {
        _ = sdl.SDL_SetError("Device period (%d frames at %d Hz) exceeds the mixer queue", period, device.freq);
        return error.AudioPeriodTooLarge;
    }
}

fn testClip(core: *Core, allocator: Allocator, frames: []const Frame, options: ClipOptions) !ClipId {
    const id: ClipId = @fromBackingInt(@intCast(core.clip_count));
    core.clips[core.clip_count] = .{ .frames = try allocator.dupe(Frame, frames), .options = options };
    core.clip_count += 1;
    return id;
}

test "mixer copies at unity, interpolates at half rate, and freezes while paused" {
    const allocator = std.testing.allocator;
    var core = try Core.init(allocator, .{ .voices = 1, .clips = 1 });
    defer core.deinit(allocator);
    const input = [_]Frame{ .{ 0.25, -0.5 }, .{ 0.75, 0.5 } };
    const clip = try testClip(&core, allocator, &input, .{});
    var output: [3]Frame = undefined;

    core.paused = false;
    try core.play(clip, .{});
    core.mix(&output);
    try std.testing.expectEqualSlices(Frame, &.{ input[0], input[1], .{ 0, 0 } }, &output);
    try std.testing.expectEqual(@as(usize, 0), core.voices.items.len);

    try core.play(clip, .{ .pitch = 0.5 });
    core.mix(output[0..1]);
    core.paused = true;
    core.mix(&output);
    try std.testing.expectEqualSlices(Frame, &@as([3]Frame, @splat(.{ 0, 0 })), &output);
    core.paused = false;
    core.mix(&output);
    try std.testing.expectEqualSlices(Frame, &.{ .{ 0.5, 0 }, input[1], input[1] }, &output);
}

test "mixer sums before clamping and applies voice, bus and master gains" {
    const allocator = std.testing.allocator;
    var core = try Core.init(allocator, .{ .voices = 2, .clips = 1, .buses = 2 });
    defer core.deinit(allocator);
    core.paused = false;
    const clip = try testClip(&core, allocator, &.{.{ 0.75, -0.75 }}, .{ .bus = 1 });
    var output: [1]Frame = undefined;
    try core.play(clip, .{});
    try core.play(clip, .{});
    core.mix(&output);
    try std.testing.expectEqual(Frame{ 1, -1 }, output[0]);
    core.master = 0.5;
    core.buses[1] = 0.5;
    try core.play(clip, .{ .volume = 0.5 });
    core.mix(&output);
    try std.testing.expectEqual(Frame{ 0.09375, -0.09375 }, output[0]);
}

test "mixer steals the oldest matching voice at the clip cap and oldest overall at pool capacity" {
    const allocator = std.testing.allocator;
    var core = try Core.init(allocator, .{ .voices = 3, .clips = 3 });
    defer core.deinit(allocator);
    core.paused = false;
    const first = try testClip(&core, allocator, &.{.{ 0.125, 0 }}, .{});
    const repeated = try testClip(&core, allocator, &.{.{ 0.5, 0 }}, .{ .max_voices = 2 });
    const last = try testClip(&core, allocator, &.{.{ 0, 0.5 }}, .{});
    try core.play(first, .{});
    try core.play(repeated, .{ .volume = 0.25 });
    try core.play(repeated, .{ .volume = 0.5 });
    try core.play(repeated, .{ .volume = 0.75 });
    try std.testing.expectEqual(first, core.voices.items[0].clip);
    try std.testing.expectEqual(@as(f32, 0.5), core.voices.items[1].volume);
    try core.play(last, .{});
    var output: [1]Frame = undefined;
    core.mix(&output);
    try std.testing.expectEqual(Frame{ 0.625, 0.5 }, output[0]);
}

const AudioProbe = struct {
    callbacks: std.atomic.Value(u32) = .init(0),
    audible: std.atomic.Value(bool) = .init(false),

    fn postmix(user: ?*anyopaque, _: [*c]const sdl.SDL_AudioSpec, samples: [*c]f32, bytes: c_int) callconv(.c) void {
        const self: *AudioProbe = @ptrCast(@alignCast(user.?));
        for (samples[0..@intCast(@divExact(bytes, @sizeOf(f32)))]) |sample| {
            if (sample != 0) {
                self.audible.store(true, .release);
                break;
            }
        }
        _ = self.callbacks.fetchAdd(1, .release);
    }

    fn wait(self: *AudioProbe, mixer: *Mixer, callbacks: u32) !void {
        const target = self.callbacks.load(.acquire) + callbacks;
        const deadline = sdl.SDL_GetTicks() + 2000;
        while (self.callbacks.load(.acquire) < target) {
            if (sdl.SDL_GetTicks() >= deadline) return error.AudioCallbackTimeout;
            try mixer.pump();
            sdl.SDL_Delay(2);
        }
    }
};

const SdlAllocations = struct {
    var count: std.atomic.Value(usize) = .init(0);
    var original_malloc: sdl.SDL_malloc_func = null;
    var original_calloc: sdl.SDL_calloc_func = null;
    var original_realloc: sdl.SDL_realloc_func = null;
    var original_free: sdl.SDL_free_func = null;

    fn malloc(size: usize) callconv(.c) ?*anyopaque {
        _ = count.fetchAdd(1, .monotonic);
        return original_malloc.?(size);
    }

    fn calloc(n: usize, size: usize) callconv(.c) ?*anyopaque {
        _ = count.fetchAdd(1, .monotonic);
        return original_calloc.?(n, size);
    }

    fn realloc(ptr: ?*anyopaque, size: usize) callconv(.c) ?*anyopaque {
        _ = count.fetchAdd(1, .monotonic);
        return original_realloc.?(ptr, size);
    }
};

test "dummy SDL driver plays resampled PCM and allocates no memory during warm playback" {
    const testing = std.testing;
    const mem = SdlAllocations;
    sdl.SDL_GetMemoryFunctions(&mem.original_malloc, &mem.original_calloc, &mem.original_realloc, &mem.original_free);
    try testing.expect(sdl.SDL_SetMemoryFunctions(mem.malloc, mem.calloc, mem.realloc, mem.original_free));
    defer _ = sdl.SDL_SetMemoryFunctions(mem.original_malloc, mem.original_calloc, mem.original_realloc, mem.original_free);
    sdl.SDL_SetMainReady();
    try testing.expect(sdl.SDL_SetHintWithPriority(sdl.SDL_HINT_AUDIO_DRIVER, "dummy", sdl.SDL_HINT_OVERRIDE));
    defer sdl.SDL_Quit();

    try testing.expect(sdl.SDL_SetHintWithPriority(sdl.SDL_HINT_AUDIO_DEVICE_SAMPLE_FRAMES, "4096", sdl.SDL_HINT_OVERRIDE));
    try testing.expectError(error.AudioPeriodTooLarge, Mixer.init(testing.allocator, .{ .voices = 1, .clips = 1 }));
    try testing.expect(sdl.SDL_SetHintWithPriority(sdl.SDL_HINT_AUDIO_DEVICE_SAMPLE_FRAMES, "1024", sdl.SDL_HINT_OVERRIDE));

    var counting = testing.FailingAllocator.init(testing.allocator, .{});
    var probe: AudioProbe = .{};
    var mixer = try Mixer.init(counting.allocator(), .{ .voices = 4, .clips = 2, .buses = 2 });
    defer mixer.deinit();
    try testing.expectEqualStrings("dummy", std.mem.span(sdl.SDL_GetCurrentAudioDriver()));
    try testing.expect(sdl.SDL_SetAudioPostmixCallback(sdl.SDL_GetAudioStreamDevice(mixer.stream), AudioProbe.postmix, &probe));

    const wave = "RIFF\x28\x00\x00\x00WAVEfmt \x10\x00\x00\x00\x01\x00\x01\x00\x80\xbb\x00\x00\x00\x77\x01\x00\x02\x00\x10\x00data\x04\x00\x00\x00\x00\x40\x00\xc0";
    const wav_clip = try mixer.loadWav(wave, .{});
    try testing.expectEqualSlices(Frame, &.{ .{ 0.5, 0.5 }, .{ -0.5, -0.5 } }, mixer.core.clips[@backingInt(wav_clip)].frames);

    const pcm: [2205]f32 = @splat(0.25);
    var unaligned: [@sizeOf(@TypeOf(pcm)) + 1]u8 align(@alignOf(f32)) = undefined;
    @memcpy(unaligned[1..], std.mem.asBytes(&pcm));
    const clip = try mixer.loadPcm(.{ .format = sdl.SDL_AUDIO_F32, .channels = 1, .freq = 22_050 }, unaligned[1..], .{ .bus = 1 });
    try testing.expectEqual(@as(usize, 4800), mixer.core.clips[@backingInt(clip)].frames.len);
    try mixer.setBusDb(1, -6);
    mixer.setMasterDb(-3);
    try mixer.@"resume"();
    try probe.wait(&mixer, 4);

    const zig_allocs = counting.allocations;
    const sdl_allocs = mem.count.load(.monotonic);
    try mixer.play(clip, .{});
    try probe.wait(&mixer, 8);
    try testing.expect(probe.audible.load(.acquire));
    try testing.expectEqual(zig_allocs, counting.allocations);
    try testing.expectEqual(sdl_allocs, mem.count.load(.monotonic));

    try mixer.pause();
    try mixer.pump();
    try testing.expectEqual(@as(c_int, 0), sdl.SDL_GetAudioStreamQueued(mixer.stream));
    try testing.expectError(error.Paused, mixer.play(clip, .{}));
    try mixer.@"resume"();
    try probe.wait(&mixer, 2);
}
