//! Preloaded audio mixed on SDL’s playback thread.
const std = @import("std");
const sdl = @import("sdl");
const dbToGain = @import("gk_ui_policy").audio.dbToVolume01;
const Allocator = std.mem.Allocator;

pub const sample_rate = 48_000;
const Frame = [2]f32;
const spec: sdl.SDL_AudioSpec = .{ .format = sdl.SDL_AUDIO_F32, .channels = 2, .freq = sample_rate };
const chunk_frames = 1024;
const warm_chunks = 4;
const resampler_lookahead = 7;
const fade_frames = sample_rate * 3 / 1000;
const command_capacity = 256;
const control_reserve = 16;

pub const ClipId = enum(usize) { _ };
pub const VoiceHandle = enum(u64) { _ };
pub const Options = struct {
    clips: usize,
    voices: usize,
    buses: usize = 1,
};
pub const ClipOptions = struct {
    bus: usize = 0,
    max_voices: usize = 4,
};
pub const VoiceParams = struct {
    volume: f32 = 1,
    /// Playback rate ratio. 1 is original pitch and 2 is one octave higher.
    pitch: f32 = 1,

    fn validate(self: VoiceParams) error{InvalidVoice}!VoiceParams {
        if (!std.math.isFinite(self.pitch) or self.pitch <= 0 or !std.math.isFinite(self.volume))
            return error.InvalidVoice;
        return .{ .volume = std.math.clamp(self.volume, 0, 1), .pitch = self.pitch };
    }
};

pub const PlayOptions = struct {
    volume: f32 = 1,
    pitch: f32 = 1,
    loop: bool = false,
};

const Clip = struct {
    frames: []const Frame,
    options: ClipOptions,
};

const Gain = struct {
    current: f32 = 1,
    target: f32 = 1,
    slope: f32 = 0,
    remaining: usize = 0,

    fn init(value: f32) Gain {
        return .{ .current = value, .target = value };
    }

    fn retarget(self: *Gain, target: f32) void {
        if (self.target == target) return;
        self.target = target;
        self.slope = (target - self.current) / fade_frames;
        self.remaining = fade_frames;
    }

    fn at(self: Gain, offset: usize) f32 {
        if (offset >= self.remaining) return self.target;
        return self.current + self.slope * @as(f32, @floatFromInt(offset));
    }

    fn advance(self: *Gain, frames: usize) void {
        self.current = self.at(frames);
        self.remaining -|= frames;
    }
};

const SharedGain = struct {
    requested: std.atomic.Value(u32) = .init(@bitCast(@as(f32, 1))),
    ramp: Gain = .{},

    fn request(self: *SharedGain, db: f32) void {
        self.requested.store(@bitCast(dbToGain(if (db > 0) 0 else db)), .monotonic);
    }

    fn sync(self: *SharedGain, started: bool) void {
        const target: f32 = @bitCast(self.requested.load(.monotonic));
        if (started) {
            self.ramp.retarget(target);
        } else {
            self.ramp = Gain.init(target);
        }
    }
};

const Voice = struct {
    handle: VoiceHandle,
    clip: ClipId,
    pitch: f32,
    gain: Gain,
    loop: bool,
    position: f64 = 0,
    started: bool = false,
    fade_in: usize = 0,

    fn fadeInGain(self: Voice) f32 {
        return @as(f32, @floatFromInt(fade_frames - 1 - self.fade_in)) / (fade_frames - 1);
    }

    fn sample(self: *Voice, frames: []const Frame) Frame {
        const end: f64 = @floatFromInt(frames.len);
        const index: usize = @intFromFloat(@min(self.position, end - 1));
        const next = if (self.loop and index + 1 == frames.len) 0 else @min(index + 1, frames.len - 1);
        const frac: f32 = @floatCast(@min(self.position - @as(f64, @floatFromInt(index)), 1));
        self.position += self.pitch;
        if (self.loop and self.position >= end) self.position = @mod(self.position, end);
        return .{
            frames[index][0] + (frames[next][0] - frames[index][0]) * frac,
            frames[index][1] + (frames[next][1] - frames[index][1]) * frac,
        };
    }
};

const Command = union(enum) {
    play: Voice,
    stop: VoiceHandle,
    stop_all,
    set_voice: struct { handle: VoiceHandle, params: VoiceParams },
};

const Commands = struct {
    entries: [command_capacity]Command = undefined,
    read: std.atomic.Value(usize) = .init(0),
    write: std.atomic.Value(usize) = .init(0),
    dropped: std.atomic.Value(usize) = .init(0),

    fn push(self: *Commands, command: Command) bool {
        const write = self.write.load(.monotonic);
        const available = command_capacity - (write -% self.read.load(.acquire));
        const reserve: usize = if (command == .play) control_reserve else 0;
        if (available <= reserve) {
            _ = self.dropped.fetchAdd(1, .monotonic);
            return false;
        }
        self.entries[write % command_capacity] = command;
        self.write.store(write +% 1, .release);
        return true;
    }

    // The consumer takes one write snapshot per callback, bounding the work
    // even if the producer refills slots while commands are being handled.
    fn pop(self: *Commands, limit: usize) ?Command {
        const read = self.read.load(.monotonic);
        if (read == limit) return null;
        const command = self.entries[read % command_capacity];
        self.read.store(read +% 1, .release);
        return command;
    }
};

const Core = struct {
    voices: std.ArrayList(Voice),
    clips: []Clip,
    clip_count: std.atomic.Value(usize) = .init(0),
    buses: []SharedGain,
    master: SharedGain = .{},
    started: bool = false,
    // Accumulate fades into these future frames so repeated steals can
    // preserve every audible tail with fixed memory.
    tails: [fade_frames]Frame = @splat(.{ 0, 0 }),
    tail_cursor: usize = 0,

    fn init(allocator: Allocator, options: Options) !Core {
        if (options.voices == 0 or options.clips == 0 or options.buses == 0) return error.InvalidCapacity;
        var voices = try std.ArrayList(Voice).initCapacity(allocator, options.voices);
        errdefer voices.deinit(allocator);
        const clips = try allocator.alloc(Clip, options.clips);
        errdefer allocator.free(clips);
        const buses = try allocator.alloc(SharedGain, options.buses);
        @memset(buses, .{});
        return .{ .voices = voices, .clips = clips, .buses = buses };
    }

    fn deinit(self: *Core, allocator: Allocator) void {
        for (self.clips[0..self.clip_count.load(.monotonic)]) |clip| allocator.free(clip.frames);
        allocator.free(self.clips);
        allocator.free(self.buses);
        self.voices.deinit(allocator);
    }

    // Single producer. Published clips stay immutable until the audio
    // device has closed and its callback has returned.
    fn publishClip(self: *Core, clip: Clip) ClipId {
        const index = self.clip_count.load(.monotonic);
        self.clips[index] = clip;
        self.clip_count.store(index + 1, .release);
        return @fromBackingInt(index);
    }

    fn apply(self: *Core, command: Command, clip_count: usize) bool {
        switch (command) {
            .play => |voice| {
                std.debug.assert(@backingInt(voice.clip) < clip_count);
                return self.play(voice);
            },
            .stop => |handle| {
                for (self.voices.items, 0..) |voice, i| {
                    if (voice.handle != handle) continue;
                    self.fade(self.voices.orderedRemove(i));
                    break;
                }
            },
            .stop_all => {
                for (self.voices.items) |voice| self.fade(voice);
                self.voices.clearRetainingCapacity();
            },
            .set_voice => |update| {
                for (self.voices.items) |*voice| {
                    if (voice.handle != update.handle) continue;
                    voice.pitch = update.params.pitch;
                    if (voice.started) {
                        voice.gain.retarget(update.params.volume);
                    } else {
                        voice.gain = Gain.init(update.params.volume);
                    }
                    break;
                }
            },
        }
        return true;
    }

    fn play(self: *Core, voice: Voice) bool {
        const pool_full = self.voices.items.len == self.voices.capacity;
        var matches: usize = 0;
        var oldest_match: ?usize = null;
        var oldest_one_shot: ?usize = null;
        for (self.voices.items, 0..) |live, i| {
            if (!live.loop and oldest_one_shot == null) oldest_one_shot = i;
            if (live.clip != voice.clip) continue;
            matches += 1;
            if (oldest_match == null and (!pool_full or !live.loop)) oldest_match = i;
        }
        const steal: ?usize = if (matches == self.clips[@backingInt(voice.clip)].options.max_voices)
            oldest_match orelse return false
        else if (pool_full)
            oldest_one_shot orelse return false
        else
            null;

        var incoming = voice;
        if (steal) |index| {
            const outgoing = self.voices.orderedRemove(index);
            incoming.fade_in = if (outgoing.started) fade_frames - 1 else outgoing.fade_in;
            self.fade(outgoing);
        }
        self.voices.appendAssumeCapacity(incoming);
        return true;
    }

    fn fade(self: *Core, original: Voice) void {
        if (!original.started) return;
        var voice = original;
        const clip = self.clips[@backingInt(voice.clip)];
        const gain = voice.gain.current * self.buses[clip.options.bus].ramp.current * self.master.ramp.current * voice.fadeInGain();
        for (0..fade_frames) |i| {
            const frame = &self.tails[(self.tail_cursor + i) % fade_frames];
            const weight = gain * @as(f32, @floatFromInt(fade_frames - 1 - i)) / (fade_frames - 1);
            const sample = voice.sample(clip.frames);
            inline for (0..2) |ch| frame[ch] += sample[ch] * weight;
        }
    }

    fn mix(self: *Core, output: []Frame) void {
        self.started = self.started or output.len != 0;
        for (output) |*frame| {
            frame.* = self.tails[self.tail_cursor];
            self.tails[self.tail_cursor] = .{ 0, 0 };
            self.tail_cursor = (self.tail_cursor + 1) % fade_frames;
        }

        var live: usize = 0;
        for (self.voices.items) |original| {
            var voice = original;
            const clip = self.clips[@backingInt(voice.clip)];
            const end: f64 = @floatFromInt(clip.frames.len);
            const bus = self.buses[clip.options.bus].ramp;
            for (output, 0..) |*frame, i| {
                if (voice.position >= end) break;
                const sample = voice.sample(clip.frames);
                const gain = voice.gain.at(i) * bus.at(i) * self.master.ramp.at(i);
                const effective_gain = if (voice.fade_in == 0) gain else gain * voice.fadeInGain();
                voice.fade_in -|= 1;
                inline for (0..2) |ch| frame[ch] += sample[ch] * effective_gain;
            }
            if (voice.position < end) {
                voice.gain.advance(output.len);
                voice.started = voice.started or output.len != 0;
                self.voices.items[live] = voice;
                live += 1;
            }
        }
        self.voices.items.len = live;
        self.master.ramp.advance(output.len);
        for (self.buses) |*bus| bus.ramp.advance(output.len);
        for (output) |*frame| {
            inline for (0..2) |ch| frame[ch] = std.math.clamp(frame[ch], -1, 1);
        }
    }
};

/// The mixer has a stable address until deinit. Call its methods on one game thread.
pub const Mixer = struct {
    allocator: Allocator,
    stream: *sdl.SDL_AudioStream,
    core: Core,
    commands: Commands = .{},
    next_handle: u64 = 0,
    scratch: [chunk_frames]Frame = undefined,
    failed_writes: std.atomic.Value(usize) = .init(0),

    pub fn init(allocator: Allocator, options: Options) !*Mixer {
        const self = try allocator.create(Mixer);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .core = try Core.init(allocator, options), .stream = undefined };
        errdefer self.core.deinit(allocator);
        if (!sdl.SDL_InitSubSystem(sdl.SDL_INIT_AUDIO)) return error.AudioInit;
        errdefer sdl.SDL_QuitSubSystem(sdl.SDL_INIT_AUDIO);
        const stream = sdl.SDL_OpenAudioDeviceStream(sdl.SDL_AUDIO_DEVICE_DEFAULT_PLAYBACK, &spec, getCallback, self) orelse
            return error.AudioOpen;
        errdefer sdl.SDL_DestroyAudioStream(stream);

        // SDL 3.4 retains four 8 KiB chunks in its copy-queue pool.
        @memset(&self.scratch, .{ 0, 0 });
        for (0..warm_chunks) |_| {
            if (!putFrames(stream, &self.scratch)) return error.AudioQueue;
        }
        if (!sdl.SDL_ClearAudioStream(stream)) return error.AudioQueue;
        self.stream = stream;
        return self;
    }

    pub fn deinit(self: *Mixer) void {
        sdl.SDL_DestroyAudioStream(self.stream);
        sdl.SDL_QuitSubSystem(sdl.SDL_INIT_AUDIO);
        self.core.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    /// Copies and converts interleaved PCM into mixer frames at load time.
    pub fn loadPcm(self: *Mixer, source: sdl.SDL_AudioSpec, bytes: []const u8, options: ClipOptions) !ClipId {
        if (self.clipCount() == self.core.clips.len) return error.ClipCapacity;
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

        return self.core.publishClip(.{ .frames = frames, .options = options });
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

    pub fn clipCount(self: *const Mixer) usize {
        return self.core.clip_count.load(.acquire);
    }

    /// Returns null if enqueueing would use a slot reserved for control commands.
    /// The callback can also drop an enqueued play if no voice is eligible for replacement.
    pub fn play(self: *Mixer, clip: ClipId, options: PlayOptions) error{ UnknownClip, InvalidVoice }!?VoiceHandle {
        if (@backingInt(clip) >= self.clipCount()) return error.UnknownClip;
        const params = try (VoiceParams{ .volume = options.volume, .pitch = options.pitch }).validate();
        const handle: VoiceHandle = @fromBackingInt(self.next_handle);
        if (!self.commands.push(.{ .play = .{
            .handle = handle,
            .clip = clip,
            .pitch = params.pitch,
            .gain = Gain.init(params.volume),
            .loop = options.loop,
        } }))
            return null;
        self.next_handle +%= 1;
        return handle;
    }

    /// Returns whether the command was queued. Finished or stolen handles are ignored.
    pub fn stop(self: *Mixer, handle: VoiceHandle) bool {
        return self.commands.push(.{ .stop = handle });
    }

    pub fn stopAll(self: *Mixer) bool {
        return self.commands.push(.stop_all);
    }

    pub fn setVoice(self: *Mixer, handle: VoiceHandle, params: VoiceParams) error{InvalidVoice}!bool {
        return self.commands.push(.{ .set_voice = .{ .handle = handle, .params = try params.validate() } });
    }

    pub fn setMasterDb(self: *Mixer, db: f32) bool {
        self.core.master.request(db);
        return true;
    }

    pub fn setBusDb(self: *Mixer, bus: usize, db: f32) error{UnknownBus}!bool {
        if (bus >= self.core.buses.len) return error.UnknownBus;
        self.core.buses[bus].request(db);
        return true;
    }

    /// Counts rejected commands and plays dropped by the callback at voice capacity.
    pub fn droppedCommands(self: *const Mixer) usize {
        return self.commands.dropped.load(.monotonic);
    }

    pub fn failedWrites(self: *const Mixer) usize {
        return self.failed_writes.load(.monotonic);
    }

    pub fn pause(self: *Mixer) !void {
        if (!sdl.SDL_PauseAudioStreamDevice(self.stream)) return error.AudioPause;
    }

    pub fn @"resume"(self: *Mixer) !void {
        if (!sdl.SDL_ResumeAudioStreamDevice(self.stream)) return error.AudioResume;
    }

    fn getCallback(userdata: ?*anyopaque, audio_stream: ?*sdl.SDL_AudioStream, additional_amount: c_int, _: c_int) callconv(.c) void {
        const self: *Mixer = @ptrCast(@alignCast(userdata.?));
        const stream = audio_stream.?;
        var frames: usize = @intCast(@divTrunc(additional_amount, @sizeOf(Frame)));

        // SDL 3.4's request from an empty queue omits the resampler's right
        // lookahead. Once frames are queued, SDL accounts for it on later reads.
        var destination: sdl.SDL_AudioSpec = undefined;
        if (frames != 0 and sdl.SDL_GetAudioStreamFormat(stream, null, &destination) and
            destination.freq != sample_rate and sdl.SDL_GetAudioStreamQueued(stream) == 0)
        {
            frames += resampler_lookahead;
        }

        self.render(frames, stream, putFrames);
    }

    fn render(self: *Mixer, frames: usize, sink: anytype, comptime put: fn (@TypeOf(sink), []const Frame) bool) void {
        const limit = self.commands.write.load(.acquire);
        const clip_count = self.clipCount();
        while (self.commands.pop(limit)) |command| {
            if (!self.core.apply(command, clip_count)) _ = self.commands.dropped.fetchAdd(1, .monotonic);
        }

        self.core.master.sync(self.core.started);
        for (self.core.buses) |*bus| bus.sync(self.core.started);
        var remaining = frames;
        while (remaining > 0) {
            const chunk = self.scratch[0..@min(remaining, chunk_frames)];
            self.core.mix(chunk);
            if (!put(sink, chunk)) {
                _ = self.failed_writes.fetchAdd(1, .monotonic);
                break;
            }
            remaining -= chunk.len;
        }
    }

    fn putFrames(stream: *sdl.SDL_AudioStream, frames: []const Frame) bool {
        return sdl.SDL_PutAudioStreamData(stream, frames.ptr, @intCast(frames.len * @sizeOf(Frame)));
    }
};

fn testClip(core: *Core, allocator: Allocator, frames: []const Frame, options: ClipOptions) !ClipId {
    return core.publishClip(.{ .frames = try allocator.dupe(Frame, frames), .options = options });
}

fn testPlay(core: *Core, handle: u64, clip: ClipId, options: PlayOptions) void {
    std.debug.assert(core.play(.{
        .handle = @fromBackingInt(handle),
        .clip = clip,
        .pitch = options.pitch,
        .gain = Gain.init(options.volume),
        .loop = options.loop,
    }));
}

test "mixer copies at unity and interpolates at half rate" {
    const allocator = std.testing.allocator;
    var core = try Core.init(allocator, .{ .voices = 1, .clips = 1 });
    defer core.deinit(allocator);
    const input = [_]Frame{ .{ 0.25, -0.5 }, .{ 0.75, 0.5 } };
    const clip = try testClip(&core, allocator, &input, .{});
    var output: [4]Frame = undefined;

    testPlay(&core, 0, clip, .{});
    core.mix(output[0..3]);
    try std.testing.expectEqualSlices(Frame, &.{ input[0], input[1], .{ 0, 0 } }, output[0..3]);
    try std.testing.expectEqual(@as(usize, 0), core.voices.items.len);

    testPlay(&core, 1, clip, .{ .pitch = 0.5 });
    core.mix(&output);
    try std.testing.expectEqualSlices(Frame, &.{ input[0], .{ 0.5, 0 }, input[1], input[1] }, &output);
}

test "mixer sums before clamping and applies voice, bus and master gains" {
    const allocator = std.testing.allocator;
    var core = try Core.init(allocator, .{ .voices = 2, .clips = 1, .buses = 2 });
    defer core.deinit(allocator);
    const clip = try testClip(&core, allocator, &.{.{ 0.75, -0.75 }}, .{ .bus = 1 });
    var output: [1]Frame = undefined;
    testPlay(&core, 0, clip, .{});
    testPlay(&core, 1, clip, .{});
    core.mix(&output);
    try std.testing.expectEqual(Frame{ 1, -1 }, output[0]);
    core.master.ramp = Gain.init(0.5);
    core.buses[1].ramp = Gain.init(0.5);
    testPlay(&core, 2, clip, .{ .volume = 0.5 });
    core.mix(&output);
    try std.testing.expectEqual(Frame{ 0.09375, -0.09375 }, output[0]);
}

test "mixer steals the oldest eligible voice at the clip and pool caps" {
    const allocator = std.testing.allocator;
    var core = try Core.init(allocator, .{ .voices = 3, .clips = 3 });
    defer core.deinit(allocator);
    const first = try testClip(&core, allocator, &.{.{ 0.125, 0 }}, .{});
    const repeated = try testClip(&core, allocator, &.{.{ 0.5, 0 }}, .{ .max_voices = 2 });
    const last = try testClip(&core, allocator, &.{.{ 0, 0.5 }}, .{});
    testPlay(&core, 0, first, .{ .loop = true });
    testPlay(&core, 1, repeated, .{ .volume = 0.25 });
    testPlay(&core, 2, repeated, .{ .volume = 0.5 });
    testPlay(&core, 3, repeated, .{ .volume = 0.75 });
    try std.testing.expectEqual(first, core.voices.items[0].clip);
    try std.testing.expectEqual(@as(f32, 0.5), core.voices.items[1].gain.current);
    testPlay(&core, 4, last, .{});
    var output: [1]Frame = undefined;
    core.mix(&output);
    try std.testing.expectEqual(Frame{ 0.5, 0.5 }, output[0]);
}

test "callback counts and drops plays when the full pool contains only looping voices" {
    const allocator = std.testing.allocator;
    var mixer: Mixer = .{
        .allocator = allocator,
        .core = try Core.init(allocator, .{ .voices = 1, .clips = 2 }),
        .stream = undefined,
    };
    defer mixer.core.deinit(allocator);
    const music = try testClip(&mixer.core, allocator, &.{.{ 0.25, 0 }}, .{ .max_voices = 1 });
    const effect = try testClip(&mixer.core, allocator, &.{.{ 0, 0.5 }}, .{});
    const handle = (try mixer.play(music, .{ .loop = true })).?;
    _ = (try mixer.play(effect, .{})).?;
    _ = (try mixer.play(music, .{})).?;

    const Output = struct {
        fn write(_: void, frames: []const Frame) bool {
            return frames.len == 1 and frames[0][0] == 0.25 and frames[0][1] == 0;
        }
    };
    mixer.render(1, {}, Output.write);
    try std.testing.expectEqual(@as(usize, 0), mixer.failedWrites());
    try std.testing.expectEqual(@as(usize, 2), mixer.droppedCommands());
    try std.testing.expectEqual(handle, mixer.core.voices.items[0].handle);
}

test "loop interpolates across its seam and a handle updates the live voice" {
    const allocator = std.testing.allocator;
    var core = try Core.init(allocator, .{ .voices = 1, .clips = 1 });
    defer core.deinit(allocator);
    const clip = try testClip(&core, allocator, &.{ .{ 0.25, 0 }, .{ 0.75, 0 } }, .{});
    testPlay(&core, 0, clip, .{ .pitch = 0.5, .loop = true });
    var output: [5]Frame = undefined;
    core.mix(&output);
    try std.testing.expectEqualSlices(Frame, &.{ .{ 0.25, 0 }, .{ 0.5, 0 }, .{ 0.75, 0 }, .{ 0.5, 0 }, .{ 0.25, 0 } }, &output);
    _ = core.apply(.{ .set_voice = .{ .handle = @fromBackingInt(0), .params = .{ .pitch = 3, .volume = 0.5 } } }, 1);
    core.mix(output[0..3]);
    for (output[0..3], 0..) |frame, i| {
        const volume = 1 - 0.5 * @as(f32, @floatFromInt(i)) / fade_frames;
        try std.testing.expectApproxEqAbs(0.5 * volume, frame[0], 0.000001);
        try std.testing.expectEqual(@as(f32, 0), frame[1]);
    }
    try std.testing.expectEqual(@as(f64, 1.5), core.voices.items[0].position);
}

const GainKind = enum { voice, bus, master };

fn muteTestGain(mixer: *Mixer, kind: GainKind, handle: VoiceHandle) !void {
    switch (kind) {
        .voice => try std.testing.expect(try mixer.setVoice(handle, .{ .volume = 0 })),
        .bus => try std.testing.expect(try mixer.setBusDb(0, -80)),
        .master => try std.testing.expect(mixer.setMasterDb(-80)),
    }
}

test "gain settings before the first mix start at the requested level" {
    const allocator = std.testing.allocator;
    const Sink = struct {
        fn write(dest: *Frame, frames: []const Frame) bool {
            dest.* = frames[0];
            return true;
        }
    };
    for (std.enums.values(GainKind)) |kind| {
        var mixer: Mixer = .{
            .allocator = allocator,
            .core = try Core.init(allocator, .{ .voices = 1, .clips = 1 }),
            .stream = undefined,
        };
        defer mixer.core.deinit(allocator);
        const clip = try testClip(&mixer.core, allocator, &.{.{ 1, -1 }}, .{});
        const handle = (try mixer.play(clip, .{ .loop = true })).?;
        try muteTestGain(&mixer, kind, handle);

        var output: Frame = undefined;
        mixer.render(1, &output, Sink.write);
        try std.testing.expectEqual(Frame{ 0, 0 }, output);
    }
}

test "voice, bus and master gain changes ramp linearly across mix blocks" {
    const allocator = std.testing.allocator;
    const handle: VoiceHandle = @fromBackingInt(0);
    for (std.enums.values(GainKind)) |kind| {
        var mixer: Mixer = .{
            .allocator = allocator,
            .core = try Core.init(allocator, .{ .voices = 1, .clips = 1 }),
            .stream = undefined,
        };
        const core = &mixer.core;
        defer core.deinit(allocator);
        const clip = try testClip(core, allocator, &.{.{ 1, -1 }}, .{});
        testPlay(core, 0, clip, .{ .loop = true });
        var output: [fade_frames + 2]Frame = undefined;
        core.mix(output[0..1]);
        try muteTestGain(&mixer, kind, handle);
        const Sink = struct {
            fn write(dest: []Frame, frames: []const Frame) bool {
                @memcpy(dest, frames);
                return true;
            }
        };
        const split = fade_frames / 2;
        mixer.render(split - 1, @as([]Frame, output[1..split]), Sink.write);
        mixer.render(output.len - split, @as([]Frame, output[split..]), Sink.write);

        try std.testing.expectEqual(Frame{ 1, -1 }, output[0]);
        for (output[1..], 0..) |frame, i| {
            const expected = 1 - @as(f32, @floatFromInt(i)) / fade_frames;
            try std.testing.expectApproxEqAbs(expected, frame[0], 0.000001);
            try std.testing.expectApproxEqAbs(-expected, frame[1], 0.000001);
        }
    }
}

test "stolen and stopped voices fade over 3 ms and stale handles leave replacements alone" {
    const allocator = std.testing.allocator;
    var core = try Core.init(allocator, .{ .voices = 1, .clips = 1 });
    defer core.deinit(allocator);
    const input: [fade_frames * 3]Frame = @splat(.{ 0.25, -0.25 });
    const clip = try testClip(&core, allocator, &input, .{});
    testPlay(&core, 0, clip, .{});
    var output: [fade_frames + 1]Frame = undefined;
    core.mix(output[0..1]);

    testPlay(&core, 1, clip, .{});
    testPlay(&core, 2, clip, .{ .volume = 0.5 });
    _ = core.apply(.{ .stop = @fromBackingInt(0) }, 1);
    core.mix(&output);
    try std.testing.expectEqual(Frame{ 0.25, -0.25 }, output[0]);
    try std.testing.expect(output[1][0] < output[0][0]);
    try std.testing.expect(output[1][0] > output[fade_frames - 1][0]);
    try std.testing.expectEqual(Frame{ 0.125, -0.125 }, output[fade_frames - 1]);
    try std.testing.expectEqual(Frame{ 0.125, -0.125 }, output[fade_frames]);

    _ = core.apply(.{ .stop = @fromBackingInt(2) }, 1);
    testPlay(&core, 3, clip, .{});
    _ = core.apply(.stop_all, 1);
    core.mix(&output);
    try std.testing.expectEqual(Frame{ 0.125, -0.125 }, output[0]);
    try std.testing.expect(output[1][0] < output[0][0]);
    try std.testing.expectEqual(Frame{ 0, 0 }, output[fade_frames - 1]);
    try std.testing.expectEqual(Frame{ 0, 0 }, output[fade_frames]);
}

test "command ring wraps in FIFO order and counts drops" {
    var commands: Commands = .{
        .read = .init(std.math.maxInt(usize) - 2),
        .write = .init(std.math.maxInt(usize) - 2),
    };
    for (0..command_capacity) |i| {
        try std.testing.expect(commands.push(.{ .stop = @fromBackingInt(i) }));
    }
    try std.testing.expect(!commands.push(.stop_all));
    const limit = commands.write.load(.acquire);
    try std.testing.expectEqual(@as(u64, 0), @backingInt(commands.pop(limit).?.stop));
    try std.testing.expect(commands.push(.stop_all));
    for (1..command_capacity) |i| {
        try std.testing.expectEqual(@as(u64, i), @backingInt(commands.pop(limit).?.stop));
    }
    try std.testing.expectEqual(@as(?Command, null), commands.pop(limit));
    try std.testing.expectEqual(Command.stop_all, commands.pop(commands.write.load(.acquire)).?);
    try std.testing.expectEqual(@as(usize, 1), commands.dropped.load(.monotonic));
}

test "threaded callback drains commands while the producer publishes clips" {
    const Stress = struct {
        mixer: *Mixer,
        done: std.atomic.Value(bool) = .init(false),
        saw_final: bool = false,
        chunks: usize = 0,

        fn write(self: *@This(), frames: []const Frame) bool {
            self.chunks += 1;
            for (frames) |frame| {
                std.debug.assert(frame[0] >= 0 and frame[0] <= 1 and frame[0] == -frame[1]);
                if (frame[0] == 0.875) self.saw_final = true;
            }
            return true;
        }

        fn consume(self: *@This()) void {
            while (!self.done.load(.acquire)) self.mixer.render(32, self, write);
            self.mixer.render(fade_frames + chunk_frames + 1, self, write);
        }
    };

    const clip_capacity = 1024;
    var counting = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const allocator = counting.allocator();
    var mixer: Mixer = .{
        .allocator = allocator,
        .core = try Core.init(allocator, .{ .voices = 8, .clips = clip_capacity, .buses = 2 }),
        .stream = undefined,
    };
    defer mixer.core.deinit(allocator);
    var stress: Stress = .{ .mixer = &mixer };
    const consumer = try std.Thread.spawn(.{}, Stress.consume, .{&stress});
    {
        defer consumer.join();
        defer stress.done.store(true, .release);
        for (0..clip_capacity - 1) |i| {
            const bus = i % 2;
            const clip = try testClip(&mixer.core, allocator, &.{.{ 0.125, -0.125 }}, .{ .bus = bus });
            _ = mixer.setMasterDb(if (bus == 0) -6 else 0);
            _ = try mixer.setBusDb(bus, if (bus == 0) 0 else -6);
            for (0..32) |_| {
                const handle = (try mixer.play(clip, .{ .loop = true })) orelse continue;
                _ = try mixer.setVoice(handle, .{ .volume = 0.5, .pitch = 1.25 });
                _ = mixer.stop(handle);
            }
        }

        const final = try testClip(&mixer.core, allocator, &.{.{ 0.875, -0.875 }}, .{});
        _ = mixer.setMasterDb(0);
        while (!mixer.stopAll()) std.atomic.spinLoopHint();
        while ((try mixer.play(final, .{ .loop = true })) == null) std.atomic.spinLoopHint();
    }
    try std.testing.expect(stress.saw_final);
    try std.testing.expect(stress.chunks >= 2);
    try std.testing.expectEqual(@as(usize, clip_capacity), mixer.clipCount());
    // The producer allocates one buffer per published clip after the three pool allocations.
    try std.testing.expectEqual(@as(usize, clip_capacity + 3), counting.allocations);
}

test "callback supplies complete first and subsequent device buffers when resampling" {
    const allocator = std.testing.allocator;
    var mixer: Mixer = .{
        .allocator = allocator,
        .core = try Core.init(allocator, .{ .voices = 1, .clips = 1 }),
        .stream = undefined,
    };
    defer mixer.core.deinit(allocator);
    const clip = try testClip(&mixer.core, allocator, &.{.{ 0.25, -0.25 }}, .{});
    _ = (try mixer.play(clip, .{ .loop = true })).?;

    for ([_]c_int{ 44_100, 96_000 }) |frequency| {
        const destination: sdl.SDL_AudioSpec = .{ .format = spec.format, .channels = spec.channels, .freq = frequency };
        const stream = sdl.SDL_CreateAudioStream(&spec, &destination) orelse return error.AudioOpen;
        defer sdl.SDL_DestroyAudioStream(stream);
        try std.testing.expect(sdl.SDL_SetAudioStreamGetCallback(stream, Mixer.getCallback, &mixer));
        var output: [1024]Frame = undefined;
        const bytes = std.mem.asBytes(&output);
        for (0..8) |_| {
            try std.testing.expectEqual(@as(c_int, bytes.len), sdl.SDL_GetAudioStreamData(stream, bytes.ptr, bytes.len));
            try std.testing.expectApproxEqAbs(@as(f32, 0.25), output[output.len - 1][0], 0.001);
        }
    }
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

    fn wait(self: *AudioProbe, callbacks: u32) !void {
        const target = self.callbacks.load(.acquire) + callbacks;
        const deadline = sdl.SDL_GetTicks() + 2000;
        while (self.callbacks.load(.acquire) < target) {
            if (sdl.SDL_GetTicks() >= deadline) return error.AudioCallbackTimeout;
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

    var counting = testing.FailingAllocator.init(testing.allocator, .{});
    var probe: AudioProbe = .{};
    const mixer = try Mixer.init(counting.allocator(), .{ .voices = 4, .clips = 2, .buses = 2 });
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
    try testing.expect(try mixer.setBusDb(1, -6));
    try testing.expect(mixer.setMasterDb(-3));
    const handle = (try mixer.play(clip, .{ .loop = true })).?;
    try testing.expect(!probe.audible.load(.acquire));
    try mixer.@"resume"();
    try probe.wait(4);
    try testing.expect(probe.audible.load(.acquire));

    const zig_allocs = counting.allocations;
    const sdl_allocs = mem.count.load(.monotonic);
    try testing.expect(try mixer.setVoice(handle, .{ .pitch = 1.25, .volume = 0.75 }));
    try probe.wait(4);
    try testing.expectEqual(zig_allocs, counting.allocations);
    try testing.expectEqual(sdl_allocs, mem.count.load(.monotonic));
    try testing.expectEqual(@as(usize, 0), mixer.failedWrites());

    try mixer.pause();
    const callbacks = probe.callbacks.load(.acquire);
    // Taking SDL's stream lock synchronizes the cursor reads with its callback.
    try testing.expect(sdl.SDL_LockAudioStream(mixer.stream));
    const cursor = mixer.core.voices.items[0].position;
    try testing.expect(sdl.SDL_UnlockAudioStream(mixer.stream));
    try testing.expect(mixer.stop(handle));
    const replacement = (try mixer.play(clip, .{ .loop = true })).?;
    try testing.expect(replacement != handle);
    sdl.SDL_Delay(120);
    try testing.expectEqual(callbacks, probe.callbacks.load(.acquire));
    try testing.expect(sdl.SDL_LockAudioStream(mixer.stream));
    const paused_cursor = mixer.core.voices.items[0].position;
    try testing.expect(sdl.SDL_UnlockAudioStream(mixer.stream));
    try testing.expectEqual(cursor, paused_cursor);

    for (2..command_capacity - control_reserve) |_| {
        try testing.expect((try mixer.play(clip, .{})) != null);
    }
    try testing.expectEqual(@as(?VoiceHandle, null), try mixer.play(clip, .{}));
    for (0..control_reserve - 2) |_| try testing.expect(mixer.stop(handle));
    try testing.expect(try mixer.setVoice(replacement, .{ .volume = 0.5 }));
    try testing.expect(mixer.stopAll());
    try testing.expect(mixer.setMasterDb(-80));
    try testing.expect(try mixer.setBusDb(1, -80));
    try testing.expectEqual(@as(usize, 1), mixer.droppedCommands());

    probe.audible.store(false, .release);
    try mixer.@"resume"();
    try probe.wait(2);
    try testing.expect(sdl.SDL_LockAudioStream(mixer.stream));
    const active_count = mixer.core.voices.items.len;
    const master = mixer.core.master.ramp.current;
    const bus = mixer.core.buses[1].ramp.current;
    try testing.expect(sdl.SDL_UnlockAudioStream(mixer.stream));
    try testing.expectEqual(@as(usize, 0), active_count);
    try testing.expectEqual(@as(f32, 0), master);
    try testing.expectEqual(@as(f32, 0), bus);
    // The first callback still plays the previously mixed voice's stop fade.
    try testing.expect(probe.audible.load(.acquire));
}
