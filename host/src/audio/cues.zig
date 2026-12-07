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
    /// The lowest value a play can pick.
    min: f32,
    /// The highest value a play can pick.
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

/// Names one cue of a `Bank`, as returned by `add`.
pub const CueId = enum(u32) { _ };

/// How a cue plays: the range of pitch and volume picked for each play, and a limit on how many copies sound at once.
pub const CueOptions = struct {
    /// Playback rate ratio per play: 1 is the clip's own pitch, 2 is one octave up. A range such as 0.95 to 1.05 keeps
    /// repeats from sounding identical. Must be above 0.
    pitch: Range = .one,
    /// Volume multiplier per play, from 0 up. The result is clamped to 1 like any volume.
    volume: Range = .one,
    /// The most copies of this cue that sound at once, counted across all its clips. It replaces the clips' own
    /// `ClipOptions.max_voices` and `at_limit` for plays of this cue (other plays of those clips keep theirs). 0 means no
    /// limit on the cue: each clip's own limit applies.
    max_voices: u16 = 0,
    /// What a play past `max_voices` does: fade out the least important copy (the oldest of equals), or skip the new play (not counted in
    /// `Mixer.droppedCommands`). A play less important than every copy is skipped too. Ignored when `max_voices` is 0.
    at_limit: audio.LimitMode = .steal_oldest,
    /// How much the cue matters when voices run out: 0 is the most important, 255 the least (`audio.ClipOptions.priority`).
    /// Null keeps each clip's own priority. When a limit or a full voice pool needs room, the least important voice
    /// fades out first, and a new play less important than every voice that could give way is skipped.
    priority: ?u8 = null,
};

/// What one play changes about the cue's own choices.
pub const PlayOptions = struct {
    /// Multiplies the cue's picked volume.
    volume: f32 = 1,
    /// Multiplies the cue's picked pitch. A rising pitch per hit goes here.
    pitch: f32 = 1,
    /// Stereo position, -1 (left) to 1 (right).
    pan: f32 = 0,
    /// Repeat the sound until it is stopped.
    loop: bool = false,
};

const Cue = struct {
    clips: [max_variants]audio.ClipId,
    len: u8,
    /// The variation of the last play the mixer took, and its handle (low 32 bits), until the audio thread reports on it.
    last: u8 = no_last,
    last_handle: ?u32 = null,
    pitch: Range,
    volume: Range,
    group: audio.VoiceGroup,
    priority: ?u8,

    const no_last = std.math.maxInt(u8);
};

/// A set of cues on one mixer. Call it from the game thread, like the mixer. Playing allocates nothing.
///
/// The no-repeat rule goes by what the audio thread started, not by what the bank picked, so a play skipped by a
/// `drop_new` limit does not count as heard. While plays of a cue are still waiting for the audio thread (several in
/// one audio chunk, about 21 ms), the bank goes by its own last pick, and a skip among those can still be followed by a
/// repeat of the clip heard before it.
pub const Bank = struct {
    mixer: *audio.Mixer,
    rng: Rng,
    cues: []Cue,
    count: usize = 0,

    /// Room for `capacity` cues. `seed` starts the bank's own random stream: the same seed and the same plays give the
    /// same picks, unless a copy limit skips a play (then the pick can depend on audio timing). Free with `deinit`.
    pub fn init(allocator: Allocator, mixer: *audio.Mixer, capacity: usize, seed: u64) Allocator.Error!Bank {
        return .{ .mixer = mixer, .rng = .init(seed), .cues = try allocator.alloc(Cue, capacity) };
    }

    /// Frees the cue table. Stop the cues first: the mixer keeps playing what it already started.
    pub fn deinit(self: *Bank, allocator: Allocator) void {
        allocator.free(self.cues);
    }

    /// Adds a cue made of `clips` (loaded on this bank's mixer). With more than one clip, a play never picks the clip
    /// the previous play of the cue used. Errors: `NoClips`, `TooManyClips` (more than `max_variants`), `UnknownClip`,
    /// `DuplicateClip`, `InvalidCue` (a bad pitch or volume range), `CueCapacity`, `GroupCapacity` (the mixer's
    /// `Options.groups` are used up).
    pub fn add(
        self: *Bank,
        clips: []const audio.ClipId,
        options: CueOptions,
    ) error{ NoClips, TooManyClips, UnknownClip, DuplicateClip, InvalidCue, CueCapacity, GroupCapacity }!CueId {
        if (clips.len == 0) return error.NoClips;
        if (clips.len > max_variants) return error.TooManyClips;
        if (self.count == self.cues.len) return error.CueCapacity;
        for (clips, 0..) |clip, i| {
            if (@backingInt(clip) >= self.mixer.clipCount()) return error.UnknownClip;
            if (std.mem.indexOfScalar(audio.ClipId, clips[0..i], clip) != null) return error.DuplicateClip;
        }
        if (!options.pitch.valid(std.math.floatMin(f32)) or !options.volume.valid(0)) return error.InvalidCue;
        // A cue with one clip and no limit needs no group: nothing can be skipped or repeated.
        const group: audio.VoiceGroup = if (clips.len == 1 and options.max_voices == 0)
            .{}
        else
            try self.mixer.voiceGroup(options.max_voices, options.at_limit);
        var cue: Cue = .{
            .clips = undefined,
            .len = @intCast(clips.len),
            .pitch = options.pitch,
            .volume = options.volume,
            .group = group,
            .priority = options.priority,
        };
        @memcpy(cue.clips[0..clips.len], clips);
        self.cues[self.count] = cue;
        self.count += 1;
        return @fromBackingInt(@as(u32, @intCast(self.count - 1)));
    }

    /// Plays one clip of the cue and returns its voice, or null when the mixer's command queue is full. Past the cue's
    /// copy limit the play may still be skipped on the audio thread (not counted as dropped).
    pub fn play(self: *Bank, id: CueId, options: PlayOptions) error{ UnknownCue, UnknownClip, InvalidVoice }!?audio.VoiceHandle {
        if (@backingInt(id) >= self.count) return error.UnknownCue;
        const cue = &self.cues[@backingInt(id)];
        const variant = self.pickVariant(cue);
        const pitch = cue.pitch.pick(&self.rng) * options.pitch;
        const volume = cue.volume.pick(&self.rng) * options.volume;
        const handle = try self.mixer.play(cue.clips[variant], .{
            .volume = volume,
            .pitch = pitch,
            .pan = options.pan,
            .loop = options.loop,
            .group = cue.group,
            .priority = cue.priority,
        });
        if (handle) |h| {
            cue.last = variant;
            cue.last_handle = @truncate(@backingInt(h));
        }
        return handle;
    }

    /// The variation to avoid: the clip the audio thread last started, or, while it has plays of this cue to catch up on,
    /// the one picked last.
    fn lastHeard(self: *const Bank, cue: *const Cue) u8 {
        const handle = cue.last_handle orelse return Cue.no_last;
        const progress = self.mixer.groupProgress(cue.group);
        if (progress.handle != handle) return cue.last;
        const clip = progress.clip orelse return Cue.no_last;
        const index = std.mem.indexOfScalar(audio.ClipId, cue.clips[0..cue.len], clip) orelse return Cue.no_last;
        return @intCast(index);
    }

    fn pickVariant(self: *Bank, cue: *const Cue) u8 {
        if (cue.len == 1) return 0;
        const last = self.lastHeard(cue);
        // Draw from the other clips only: skip over the last one.
        const draw: u8 = @intCast(self.rng.below(if (last == Cue.no_last) cue.len else cue.len - 1));
        return if (last != Cue.no_last and draw >= last) draw + 1 else draw;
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
    // A skip is not a lost command.
    try testing.expectEqual(@as(usize, 0), mixer.droppedCommands());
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
}

test "a cue refuses bad input" {
    var mixer = try audio.Mixer.initHeadless(testing.allocator, .{ .clips = 1, .voices = 2 });
    defer mixer.deinitHeadless();
    const a = try loadClip(&mixer, 0.1, .{});
    var bank = try Bank.init(testing.allocator, &mixer, 1, 1);
    defer bank.deinit(testing.allocator);
    try testing.expectError(error.NoClips, bank.add(&.{}, .{}));
    try testing.expectError(error.DuplicateClip, bank.add(&.{ a, a }, .{}));
    try testing.expectError(error.UnknownClip, bank.add(&.{@fromBackingInt(5)}, .{}));
    try testing.expectError(error.InvalidCue, bank.add(&.{a}, .{ .pitch = .{ .min = 1.2, .max = 0.8 } }));
    try testing.expectError(error.InvalidCue, bank.add(&.{a}, .{ .pitch = .fixed(0) }));
    try testing.expectError(error.UnknownCue, bank.play(@fromBackingInt(0), .{}));
    _ = try bank.add(&.{a}, .{});
    try testing.expectError(error.CueCapacity, bank.add(&.{a}, .{}));
}

test "a cue limit replaces the clips' own caps, and plays outside the cue keep them" {
    var mixer = try audio.Mixer.initHeadless(testing.allocator, .{ .clips = 3, .voices = 16 });
    defer mixer.deinitHeadless();
    const a = try loadClip(&mixer, 0.1, .{ .max_voices = 2 });
    const b = try loadClip(&mixer, 0.1, .{ .max_voices = 2 });
    const c = try loadClip(&mixer, 0.1, .{ .max_voices = 2 });
    var bank = try Bank.init(testing.allocator, &mixer, 1, 4);
    defer bank.deinit(testing.allocator);
    const cue = try bank.add(&.{ a, b, c }, .{ .max_voices = 6 });
    for (0..12) |_| _ = try bank.play(cue, .{});
    mixer.drainForTests();
    // Six copies sound although each clip's own cap is 2.
    try testing.expectEqual(@as(usize, 6), liveCount(&mixer));
    _ = mixer.stopAll();
    mixer.drainForTests();
    for (0..5) |_| _ = try mixer.play(a, .{});
    mixer.drainForTests();
    try testing.expectEqual(@as(usize, 2), liveCount(&mixer));
}

test "a skipped play is not heard: the next pick avoids the clip that did sound" {
    for (0..20) |seed| {
        var mixer = try audio.Mixer.initHeadless(testing.allocator, .{ .clips = 2, .voices = 4 });
        defer mixer.deinitHeadless();
        const a = try loadClip(&mixer, 0.1, .{});
        const b = try loadClip(&mixer, 0.1, .{});
        var bank = try Bank.init(testing.allocator, &mixer, 1, seed);
        defer bank.deinit(testing.allocator);
        const cue = try bank.add(&.{ a, b }, .{ .max_voices = 1, .at_limit = .drop_new });
        _ = try bank.play(cue, .{});
        mixer.drainForTests();
        const heard = mixer.core.voices.items[0].clip;
        _ = try bank.play(cue, .{}); // the other clip, skipped
        mixer.drainForTests();
        try testing.expectEqual(@as(usize, 1), liveCount(&mixer));
        var out: [6000]audio.Frame = undefined;
        mixer.renderOffline(&out);
        try testing.expectEqual(@as(usize, 0), liveCount(&mixer));
        _ = try bank.play(cue, .{});
        mixer.drainForTests();
        try testing.expect(mixer.core.voices.items[0].clip != heard);
    }
}

test "plays waiting for the audio thread do not repeat a clip either" {
    var mixer = try audio.Mixer.initHeadless(testing.allocator, .{ .clips = 2, .voices = 16 });
    defer mixer.deinitHeadless();
    const a = try loadClip(&mixer, 0.1, .{ .max_voices = 16 });
    const b = try loadClip(&mixer, 0.1, .{ .max_voices = 16 });
    var bank = try Bank.init(testing.allocator, &mixer, 1, 2);
    defer bank.deinit(testing.allocator);
    const cue = try bank.add(&.{ a, b }, .{});
    for (0..8) |_| _ = try bank.play(cue, .{});
    mixer.drainForTests();
    const voices = mixer.core.voices.items;
    for (voices[1..], voices[0 .. voices.len - 1]) |next, previous| try testing.expect(next.clip != previous.clip);
}

test "a cue's priority decides what a full pool gives up" {
    var mixer = try audio.Mixer.initHeadless(testing.allocator, .{ .clips = 2, .voices = 2 });
    defer mixer.deinitHeadless();
    const a = try loadClip(&mixer, 0.1, .{ .max_voices = 8 });
    const b = try loadClip(&mixer, 0.1, .{ .max_voices = 8 });
    var bank = try Bank.init(testing.allocator, &mixer, 3, 5);
    defer bank.deinit(testing.allocator);
    const texture = try bank.add(&.{a}, .{ .priority = 200 });
    const strike = try bank.add(&.{b}, .{ .priority = 10 });
    const tick = try bank.add(&.{a}, .{ .priority = 250 });

    const first = (try bank.play(texture, .{})).?;
    const second = (try bank.play(strike, .{})).?;
    // Both voices busy: a less important cue is skipped, a more important one replaces the texture.
    _ = try bank.play(tick, .{});
    mixer.drainForTests();
    try testing.expectEqual(@as(usize, 2), liveCount(&mixer));
    try testing.expectEqual(first, mixer.core.voices.items[0].handle);
    const third = (try bank.play(strike, .{})).?;
    mixer.drainForTests();
    try testing.expectEqual(second, mixer.core.voices.items[0].handle);
    try testing.expectEqual(third, mixer.core.voices.items[1].handle);
    try testing.expectEqual(@as(usize, 0), mixer.droppedCommands());
}
