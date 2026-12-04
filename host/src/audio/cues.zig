//! Sound cues: one named sound with several clips (variations), played with a random pick, pitch and volume.
//! A `Bank` owns its own random stream, so audio choices never touch the game's simulation `Rng`.
const std = @import("std");
const Rng = @import("gk_rng").Rng;
const audio = @import("../audio.zig");

const Allocator = std.mem.Allocator;

/// The most clips (variations) one cue holds.
pub const max_variants = 16;

/// A closed range of values. A play picks one uniformly, so `min == max` always gives that value.
pub const Range = struct {
    min: f32,
    max: f32,

    /// Always `value`.
    pub fn fixed(value: f32) Range {
        return .{ .min = value, .max = value };
    }

    /// Always 1: no change.
    pub const one: Range = .fixed(1);

    fn valid(self: Range, lowest: f32) bool {
        return std.math.isFinite(self.min) and std.math.isFinite(self.max) and self.min >= lowest and self.min <= self.max;
    }

    fn pick(self: Range, rng: *Rng) f32 {
        if (self.min == self.max) return self.min;
        return self.min + (self.max - self.min) * rng.float01();
    }
};

pub const CueId = enum(u32) { _ };

pub const CueOptions = struct {
    /// Playback rate ratio per play: 1 is the clip's own pitch, 2 is one octave up. A range such as 0.95 to 1.05 keeps
    /// repeats from sounding identical. Must be above 0.
    pitch: Range = .one,
    /// Volume multiplier per play, from 0 up. The result is clamped to 1 like any volume.
    volume: Range = .one,
    /// The most copies of this cue that sound at once, counted across all its clips. 0 means no limit on the cue
    /// (each clip still has its own `ClipOptions.max_voices`).
    max_voices: u16 = 0,
    /// What a play past `max_voices` does: fade out the oldest copy, or skip the new play.
    at_limit: audio.LimitMode = .steal_oldest,
};

/// What one play changes about the cue's own choices.
pub const PlayOptions = struct {
    /// Multiplies the cue's picked volume.
    volume: f32 = 1,
    /// Multiplies the cue's picked pitch. A rising pitch per hit goes here.
    pitch: f32 = 1,
    /// Stereo position, -1 (left) to 1 (right).
    pan: f32 = 0,
    loop: bool = false,
};

const Cue = struct {
    clips: [max_variants]audio.ClipId,
    len: u8,
    /// The variation the last play used, for the no-repeat rule.
    last: u8 = no_last,
    pitch: Range,
    volume: Range,
    group: audio.VoiceGroup,

    const no_last = std.math.maxInt(u8);
};

/// A set of cues on one mixer. Call it from the game thread, like the mixer. Playing allocates nothing.
pub const Bank = struct {
    mixer: *audio.Mixer,
    rng: Rng,
    cues: []Cue,
    count: usize = 0,

    /// Room for `capacity` cues. `seed` starts the bank's own random stream: the same seed and the same plays give the
    /// same picks. Free with `deinit`.
    pub fn init(allocator: Allocator, mixer: *audio.Mixer, capacity: usize, seed: u64) Allocator.Error!Bank {
        return .{ .mixer = mixer, .rng = .init(seed), .cues = try allocator.alloc(Cue, capacity) };
    }

    pub fn deinit(self: *Bank, allocator: Allocator) void {
        allocator.free(self.cues);
    }

    /// Adds a cue made of `clips` (loaded on this bank's mixer). With more than one clip, a play never picks the clip
    /// the previous play of the cue used. Errors: `NoClips`, `TooManyClips` (more than `max_variants`), `UnknownClip`,
    /// `InvalidCue` (a bad pitch or volume range, or a limit the mixer refuses), `CueCapacity`.
    pub fn add(
        self: *Bank,
        clips: []const audio.ClipId,
        options: CueOptions,
    ) error{ NoClips, TooManyClips, UnknownClip, InvalidCue, CueCapacity }!CueId {
        if (clips.len == 0) return error.NoClips;
        if (clips.len > max_variants) return error.TooManyClips;
        if (self.count == self.cues.len) return error.CueCapacity;
        for (clips) |clip| if (@backingInt(clip) >= self.mixer.clipCount()) return error.UnknownClip;
        if (!options.pitch.valid(std.math.floatMin(f32)) or !options.volume.valid(0)) return error.InvalidCue;
        const group: audio.VoiceGroup = if (options.max_voices == 0) .{} else self.mixer.voiceGroup(options.max_voices, options.at_limit) catch
            return error.InvalidCue;
        var cue: Cue = .{
            .clips = undefined,
            .len = @intCast(clips.len),
            .pitch = options.pitch,
            .volume = options.volume,
            .group = group,
        };
        @memcpy(cue.clips[0..clips.len], clips);
        self.cues[self.count] = cue;
        self.count += 1;
        return @fromBackingInt(@as(u32, @intCast(self.count - 1)));
    }

    /// Plays one clip of the cue and returns its voice, or null when the mixer's command queue is full. Past the cue's
    /// copy limit the play may still be skipped on the audio thread (`Mixer.droppedCommands` counts those).
    pub fn play(self: *Bank, id: CueId, options: PlayOptions) error{ UnknownCue, UnknownClip, InvalidVoice }!?audio.VoiceHandle {
        if (@backingInt(id) >= self.count) return error.UnknownCue;
        const cue = &self.cues[@backingInt(id)];
        const variant = self.pickVariant(cue);
        const pitch = cue.pitch.pick(&self.rng) * options.pitch;
        const volume = cue.volume.pick(&self.rng) * options.volume;
        return self.mixer.play(cue.clips[variant], .{
            .volume = volume,
            .pitch = pitch,
            .pan = options.pan,
            .loop = options.loop,
            .group = cue.group,
        });
    }

    fn pickVariant(self: *Bank, cue: *Cue) u8 {
        const picked: u8 = if (cue.len == 1) 0 else blk: {
            // Draw from the other clips only: skip over the last one.
            const draw: u8 = @intCast(self.rng.below(if (cue.last == Cue.no_last) cue.len else cue.len - 1));
            break :blk if (cue.last != Cue.no_last and draw >= cue.last) draw + 1 else draw;
        };
        cue.last = picked;
        return picked;
    }
};

const testing = std.testing;
const sdl = @import("sdl");

fn loadClip(mixer: *audio.Mixer, level: f32, options: audio.ClipOptions) !audio.ClipId {
    const frames: [4800]audio.Frame = @splat(.{ level, level });
    return mixer.loadPcm(.{ .format = sdl.SDL_AUDIO_F32, .channels = 2, .freq = audio.sample_rate }, std.mem.sliceAsBytes(&frames), options);
}

fn liveCount(mixer: *audio.Mixer) usize {
    return mixer.core.voices.items.len;
}

/// How many live voices play `clip`.
fn liveOf(mixer: *audio.Mixer, clip: audio.ClipId) usize {
    var n: usize = 0;
    for (mixer.core.voices.items) |voice| n += @intFromBool(voice.clip == clip);
    return n;
}

test "a cue never plays the same clip twice in a row and uses them all" {
    var mixer = try audio.Mixer.initHeadless(testing.allocator, .{ .clips = 3, .voices = 4 });
    defer mixer.deinitHeadless();
    var ids: [3]audio.ClipId = undefined;
    for (&ids, 0..) |*id, i| id.* = try loadClip(&mixer, 0.1 * @as(f32, @floatFromInt(i + 1)), .{ .max_voices = 1000 });
    var bank = try Bank.init(testing.allocator, &mixer, 1, 7);
    defer bank.deinit(testing.allocator);
    const cue = try bank.add(&ids, .{});

    var seen: [3]bool = @splat(false);
    var previous: ?audio.ClipId = null;
    for (0..300) |_| {
        _ = try bank.play(cue, .{});
        mixer.drainForTests();
        const clip = mixer.core.voices.items[mixer.core.voices.items.len - 1].clip;
        if (previous) |p| try testing.expect(p != clip);
        previous = clip;
        seen[@backingInt(clip)] = true;
        _ = mixer.stopAll();
        mixer.drainForTests();
    }
    try testing.expectEqualSlices(bool, &.{ true, true, true }, &seen);
}

test "a single clip cue plays that clip every time" {
    var mixer = try audio.Mixer.initHeadless(testing.allocator, .{ .clips = 1, .voices = 4 });
    defer mixer.deinitHeadless();
    const clip = try loadClip(&mixer, 0.5, .{ .max_voices = 100 });
    var bank = try Bank.init(testing.allocator, &mixer, 1, 1);
    defer bank.deinit(testing.allocator);
    const cue = try bank.add(&.{clip}, .{});
    for (0..5) |_| _ = try bank.play(cue, .{});
    mixer.drainForTests();
    try testing.expectEqual(@as(usize, 4), liveOf(&mixer, clip));
}

test "pitch and volume stay in their ranges and the play options multiply them" {
    var mixer = try audio.Mixer.initHeadless(testing.allocator, .{ .clips = 2, .voices = 4 });
    defer mixer.deinitHeadless();
    const a = try loadClip(&mixer, 0.5, .{ .max_voices = 100 });
    const b = try loadClip(&mixer, 0.5, .{ .max_voices = 100 });
    var bank = try Bank.init(testing.allocator, &mixer, 1, 3);
    defer bank.deinit(testing.allocator);
    const cue = try bank.add(&.{ a, b }, .{ .pitch = .{ .min = 0.9, .max = 1.1 }, .volume = .{ .min = 0.5, .max = 0.75 } });

    var lowest: f32 = 10;
    var highest: f32 = 0;
    for (0..200) |_| {
        _ = try bank.play(cue, .{ .pitch = 2, .volume = 0.5 });
        mixer.drainForTests();
        const voice = mixer.core.voices.items[mixer.core.voices.items.len - 1];
        lowest = @min(lowest, voice.pitch);
        highest = @max(highest, voice.pitch);
        try testing.expect(voice.pitch >= 1.8 and voice.pitch < 2.2);
        try testing.expect(voice.gain.target >= 0.25 and voice.gain.target < 0.375);
        _ = mixer.stopAll();
        mixer.drainForTests();
    }
    // The picks actually spread over the range.
    try testing.expect(lowest < 1.85 and highest > 2.15);
}

test "the same seed gives the same picks and another seed does not" {
    const Run = struct {
        fn picks(seed: u64) ![80]f32 {
            var mixer = try audio.Mixer.initHeadless(testing.allocator, .{ .clips = 4, .voices = 2 });
            defer mixer.deinitHeadless();
            var ids: [4]audio.ClipId = undefined;
            for (&ids) |*id| id.* = try loadClip(&mixer, 0.1, .{ .max_voices = 1000 });
            var bank = try Bank.init(testing.allocator, &mixer, 1, seed);
            defer bank.deinit(testing.allocator);
            const cue = try bank.add(&ids, .{ .pitch = .{ .min = 0.8, .max = 1.2 } });
            var out: [80]f32 = undefined;
            for (0..40) |i| {
                _ = try bank.play(cue, .{});
                mixer.drainForTests();
                const voice = mixer.core.voices.items[mixer.core.voices.items.len - 1];
                out[2 * i] = @floatFromInt(@backingInt(voice.clip));
                out[2 * i + 1] = voice.pitch;
                _ = mixer.stopAll();
                mixer.drainForTests();
            }
            return out;
        }
    };
    const first = try Run.picks(42);
    try testing.expectEqualSlices(f32, &first, &(try Run.picks(42)));
    try testing.expect(!std.mem.eql(f32, &first, &(try Run.picks(43))));
}

test "a bank's picks leave a game's own Rng untouched" {
    var mixer = try audio.Mixer.initHeadless(testing.allocator, .{ .clips = 2, .voices = 2 });
    defer mixer.deinitHeadless();
    const a = try loadClip(&mixer, 0.1, .{});
    const b = try loadClip(&mixer, 0.1, .{});
    var game: Rng = .init(5);
    var untouched: Rng = .init(5);
    var bank = try Bank.init(testing.allocator, &mixer, 1, 5);
    defer bank.deinit(testing.allocator);
    const cue = try bank.add(&.{ a, b }, .{ .pitch = .{ .min = 0.9, .max = 1.1 } });
    for (0..10) |_| _ = try bank.play(cue, .{});
    try testing.expectEqual(untouched.next(), game.next());
}

test "the cue limit counts across variations and steals the oldest" {
    var mixer = try audio.Mixer.initHeadless(testing.allocator, .{ .clips = 2, .voices = 8 });
    defer mixer.deinitHeadless();
    const a = try loadClip(&mixer, 0.1, .{ .max_voices = 8 });
    const b = try loadClip(&mixer, 0.1, .{ .max_voices = 8 });
    var bank = try Bank.init(testing.allocator, &mixer, 1, 9);
    defer bank.deinit(testing.allocator);
    const cue = try bank.add(&.{ a, b }, .{ .max_voices = 3 });

    var handles: [10]audio.VoiceHandle = undefined;
    for (&handles) |*handle| {
        handle.* = (try bank.play(cue, .{})).?;
        mixer.drainForTests();
        try testing.expect(liveCount(&mixer) <= 3);
    }
    try testing.expectEqual(@as(usize, 3), liveCount(&mixer));
    // The three newest remain.
    for (mixer.core.voices.items, handles[7..]) |voice, handle| try testing.expectEqual(handle, voice.handle);
    try testing.expectEqual(@as(usize, 0), mixer.droppedCommands());
}

test "the cue limit in drop_new mode keeps the playing copies and skips the new one" {
    var mixer = try audio.Mixer.initHeadless(testing.allocator, .{ .clips = 2, .voices = 8 });
    defer mixer.deinitHeadless();
    const a = try loadClip(&mixer, 0.1, .{ .max_voices = 8 });
    const b = try loadClip(&mixer, 0.1, .{ .max_voices = 8 });
    var bank = try Bank.init(testing.allocator, &mixer, 1, 9);
    defer bank.deinit(testing.allocator);
    const cue = try bank.add(&.{ a, b }, .{ .max_voices = 2, .at_limit = .drop_new });

    const first = (try bank.play(cue, .{})).?;
    const second = (try bank.play(cue, .{})).?;
    for (0..4) |_| _ = try bank.play(cue, .{});
    mixer.drainForTests();
    try testing.expectEqual(@as(usize, 4), mixer.droppedCommands());
    try testing.expectEqual(@as(usize, 2), liveCount(&mixer));
    try testing.expectEqual(first, mixer.core.voices.items[0].handle);
    try testing.expectEqual(second, mixer.core.voices.items[1].handle);

    // Once the copies have finished, the cue sounds again.
    var out: [6000]audio.Frame = undefined;
    mixer.renderOffline(&out);
    try testing.expectEqual(@as(usize, 0), liveCount(&mixer));
    _ = try bank.play(cue, .{});
    mixer.drainForTests();
    try testing.expectEqual(@as(usize, 1), liveCount(&mixer));
}

test "a clip's own limit still applies under a cue limit, and drop_new on a clip skips" {
    var mixer = try audio.Mixer.initHeadless(testing.allocator, .{ .clips = 2, .voices = 8 });
    defer mixer.deinitHeadless();
    const a = try loadClip(&mixer, 0.1, .{ .max_voices = 1, .at_limit = .drop_new });
    var bank = try Bank.init(testing.allocator, &mixer, 1, 1);
    defer bank.deinit(testing.allocator);
    const cue = try bank.add(&.{a}, .{ .max_voices = 4 });
    for (0..3) |_| _ = try bank.play(cue, .{});
    mixer.drainForTests();
    try testing.expectEqual(@as(usize, 2), mixer.droppedCommands());
    try testing.expectEqual(@as(usize, 1), liveCount(&mixer));
}

test "a shared voice group limits plays of different clips without a cue" {
    var mixer = try audio.Mixer.initHeadless(testing.allocator, .{ .clips = 2, .voices = 8 });
    defer mixer.deinitHeadless();
    const a = try loadClip(&mixer, 0.1, .{ .max_voices = 8 });
    const b = try loadClip(&mixer, 0.1, .{ .max_voices = 8 });
    const group = try mixer.voiceGroup(2, .steal_oldest);
    for ([_]audio.ClipId{ a, b, a, b, b }) |clip| _ = try mixer.play(clip, .{ .group = group });
    _ = try mixer.play(a, .{});
    mixer.drainForTests();
    // Two in the group plus the one outside it.
    try testing.expectEqual(@as(usize, 3), liveCount(&mixer));
    try testing.expectError(error.InvalidVoice, mixer.voiceGroup(0, .drop_new));
}

test "a clip limit and a group limit that hit different voices each remove one" {
    var mixer = try audio.Mixer.initHeadless(testing.allocator, .{ .clips = 2, .voices = 8 });
    defer mixer.deinitHeadless();
    const a = try loadClip(&mixer, 0.1, .{ .max_voices = 1 });
    const b = try loadClip(&mixer, 0.1, .{ .max_voices = 8 });
    const group = try mixer.voiceGroup(2, .steal_oldest);
    _ = try mixer.play(b, .{ .group = group });
    _ = try mixer.play(a, .{});
    _ = try mixer.play(b, .{ .group = group });
    const last = (try mixer.play(a, .{ .group = group })).?;
    mixer.drainForTests();
    try testing.expectEqual(@as(usize, 2), liveCount(&mixer));
    try testing.expectEqual(last, mixer.core.voices.items[1].handle);
    try testing.expectEqual(b, mixer.core.voices.items[0].clip);
}

test "a cue refuses bad input" {
    var mixer = try audio.Mixer.initHeadless(testing.allocator, .{ .clips = 1, .voices = 2 });
    defer mixer.deinitHeadless();
    const a = try loadClip(&mixer, 0.1, .{});
    var bank = try Bank.init(testing.allocator, &mixer, 1, 1);
    defer bank.deinit(testing.allocator);
    try testing.expectError(error.NoClips, bank.add(&.{}, .{}));
    try testing.expectError(error.UnknownClip, bank.add(&.{@fromBackingInt(5)}, .{}));
    try testing.expectError(error.InvalidCue, bank.add(&.{a}, .{ .pitch = .{ .min = 1.2, .max = 0.8 } }));
    try testing.expectError(error.InvalidCue, bank.add(&.{a}, .{ .pitch = .fixed(0) }));
    try testing.expectError(error.UnknownCue, bank.play(@fromBackingInt(0), .{}));
    _ = try bank.add(&.{a}, .{});
    try testing.expectError(error.CueCapacity, bank.add(&.{a}, .{}));
}
