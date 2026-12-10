//! Preloaded and streamed audio mixed on SDL’s playback thread.
const std = @import("std");
const sdl = @import("sdl");
const ogg = @import("audio/ogg.zig");
const profiler = @import("profile_timeline.zig");
const dev_enabled = @import("host_options").agent_control;
const no_dev_gain: u32 = 0xffffffff;
/// The bus-insert hook: `Insert`, `VTable`, `Info`, `Key`, `Shared`, `Bound`, `vtableOf` (docs/host.md "Bus inserts").
pub const insert = @import("audio/insert.zig");
/// Sound cues with variations, pitch and volume ranges and copy limits: `cues.Bank` (docs/host.md "Sound cues").
pub const cues = @import("audio/cues.zig");
/// The built-in inserts, written against `insert` only.
pub const defaults = struct {
    pub const lowpass = @import("audio/defaults/lowpass.zig");
    pub const duck = @import("audio/defaults/duck.zig");
};
const audio_policy = @import("gk_ui_policy").audio;
const dbToGain = audio_policy.dbToVolume01;
const Allocator = std.mem.Allocator;

pub const sample_rate = 48_000;
/// The most streams `Mixer.linkStreams` locks together: the leader and up to seven followers.
pub const max_stream_layers = 8;
/// The most `Options.max_inserts` accepts.
pub const max_inserts_limit = 32;
pub const Frame = [2]f32;
const spec: sdl.SDL_AudioSpec = .{ .format = sdl.SDL_AUDIO_F32, .channels = 2, .freq = sample_rate };
const chunk_frames = 1024;
const warm_chunks = 4;
const resampler_lookahead = 7;
const fade_frames = sample_rate * 3 / 1000;
const command_capacity = 256;
/// Switches `crossfadeAt` can have waiting for their beat at once. A new one for the same `from` replaces the old one.
const max_pending_switches = 8;
const control_reserve = 16;

/// The longest Ogg clip `loadOgg` decodes, in seconds at the file's own rate. Longer music belongs in a stream.
pub const max_clip_seconds = 30;
/// The most memory one Ogg decoder may use (a stream's arena or the transient one of `loadOgg`).
pub const max_ogg_decoder_bytes = ogg.max_decoder_bytes;

pub const ClipId = enum(usize) { _ };
pub const VoiceHandle = enum(u64) { _ };
/// Names a stream slot and the open that filled it. Once the stream has finished or stopped, its id goes stale and
/// control calls on it return `error.UnknownStream` after the slot is reused, or have no effect before.
pub const StreamId = enum(u64) { _ };
pub const Options = struct {
    clips: usize,
    voices: usize,
    buses: usize = 1,
    /// Stream slots; each holds one open Ogg stream (playing, paused or waiting to play).
    streams: usize = 0,
    /// Buses 0 to `insert_buses - 1` may carry inserts (`Mixer.addInsert`) and be a sidechain key. Each costs two chunk-sized
    /// submix buffers and a tail buffer (about 17 KiB), allocated here; the other buses are mixed straight into the output.
    insert_buses: usize = 0,
    /// Insert slots per insert bus (the longest chain). At most `max_inserts_limit` (the audio thread scans and sorts the
    /// slots of every insert bus at the start of each render); more is `error.InvalidCapacity`.
    max_inserts: usize = 4,
    /// Voice groups `Mixer.voiceGroup` can hand out (8 bytes each). Every cue with several clips or a copy limit uses one.
    groups: usize = 128,
};
/// Names an insert slot and the add that filled it; stale once the insert has been removed and its slot reclaimed.
pub const InsertId = enum(u64) { _ };
pub const InsertOptions = struct {
    /// Chain order on the bus: lower runs first; equal orders run in the order they were added.
    order: i16 = 0,
    /// A bus (below `Options.insert_buses`) whose pre-insert signal the insert receives as `Info.key`.
    key_bus: ?usize = null,
};
/// What a play does when a copy limit is reached (`ClipOptions.max_voices`, `VoiceGroup.max_voices`).
pub const LimitMode = enum {
    /// The least important copy fades out over 3 ms (the oldest of equals) and the new one starts. A new play less important
    /// than that copy is skipped instead (`ClipOptions.priority`); with equal priorities the newest sound always plays.
    steal_oldest,
    /// The new play is skipped and the copies already playing run on. A skip is a normal outcome, not a lost command, so
    /// `Mixer.droppedCommands` does not count it.
    drop_new,
};
/// The priority a clip or play has when none is set: in the middle of the `u8` range, so there is room on both sides.
pub const default_priority: u8 = 128;
pub const ClipOptions = struct {
    bus: usize = 0,
    /// The most copies of this clip that play at once.
    max_voices: usize = 4,
    /// What a play does when `max_voices` copies are already playing.
    at_limit: LimitMode = .steal_oldest,
    /// How much the sound matters when voices run out, as in Unity and FMOD: 0 is the most important and 255 the least.
    /// When a limit makes room by fading out a voice, the voice with the largest number goes first, and the oldest of
    /// those if several tie. A new play that is less important than that voice is skipped instead. Equal priorities
    /// favour the new play, so with the default on every clip the mixer steals the oldest voice, as it always did.
    /// `PlayOptions.priority` overrides it per play.
    priority: u8 = default_priority,
};
/// A copy limit shared by every play that names it, whatever clip it plays: all the variations of a sound cue, or a
/// class of sounds such as "boss sounds". Make one with `Mixer.voiceGroup`.
pub const VoiceGroup = struct {
    /// Zero means no group.
    id: u32 = 0,
    /// The most plays of the group that sound at once. For a play in the group this replaces its clip's own
    /// `ClipOptions.max_voices` and `at_limit`; plays outside the group keep theirs. 0 sets no limit: the clip's own
    /// limit applies and the group only records what started (`Mixer.groupProgress`).
    max_voices: u16 = 0,
    /// What a play past `max_voices` does: fade out the group's least important voice (the oldest of equals), skip a new play that is less important
    /// than it, or, with `drop_new`, skip the new play.
    at_limit: LimitMode = .steal_oldest,
};
/// See `Mixer.groupProgress`.
pub const GroupProgress = struct { clip: ?ClipId, handle: u32 };
/// What `setVoice` changes. A null field keeps the voice's current value (for volume and pan, its target and any ramp
/// in flight), so changing one setting leaves the others alone.
pub const VoiceParams = struct {
    /// Linear gain, clamped to [0, 1].
    volume: ?f32 = null,
    /// Playback rate ratio. 1 is original pitch and 2 is one octave higher.
    pitch: ?f32 = null,
    /// Stereo position, -1 (left) to 1 (right); see `PlayOptions.pan`.
    pan: ?f32 = null,

    /// A present field must be finite (and the pitch above 0), else `error.InvalidVoice`; volume and pan are then clamped.
    fn validate(self: VoiceParams) error{InvalidVoice}!VoiceParams {
        if (self.pitch) |pitch| if (!std.math.isFinite(pitch) or pitch <= 0) return error.InvalidVoice;
        if (self.volume) |volume| if (!std.math.isFinite(volume)) return error.InvalidVoice;
        if (self.pan) |pan| if (!std.math.isFinite(pan)) return error.InvalidVoice;
        return .{
            .volume = if (self.volume) |volume| std.math.clamp(volume, 0, 1) else null,
            .pitch = self.pitch,
            .pan = if (self.pan) |pan| std.math.clamp(pan, -1, 1) else null,
        };
    }
};

pub const PlayOptions = struct {
    volume: f32 = 1,
    pitch: f32 = 1,
    loop: bool = false,
    /// Stereo position, -1 (left) to 1 (right), 0 centre. Constant power with the centre at unity (see `panGains`); a
    /// finite value outside the range is clamped, NaN or infinity is `error.InvalidVoice`, as for volume and pitch.
    /// `setVoice` changes it while the voice plays.
    pan: f32 = 0,
    /// Counts this play against a shared copy limit, which replaces its clip's own (`Mixer.voiceGroup`).
    group: VoiceGroup = .{},
    /// Overrides the clip's `ClipOptions.priority` for this play (0 is the most important, 255 the least).
    priority: ?u8 = null,
};

/// Left and right gains for a pan in [-1, 1]: with theta = (pan + 1) pi / 4, L = sqrt(2) cos(theta) and R = sqrt(2)
/// sin(theta). The centre is 1 and 1 (unity, so a centred voice is untouched), the hard sides are sqrt(2) and 0 (+3 dB
/// on the near side), and L^2 + R^2 is constant. Clips are stereo, so these scale the two channels of the source (a
/// balance); for an upmixed mono source that is the usual constant-power pan.
fn panGains(pan: f32) [2]f32 {
    if (pan == 0) return .{ 1, 1 };
    if (pan <= -1) return .{ std.math.sqrt2, 0 };
    if (pan >= 1) return .{ 0, std.math.sqrt2 };
    const theta = (pan + 1) * (std.math.pi / 4.0);
    return .{ std.math.sqrt2 * @cos(theta), std.math.sqrt2 * @sin(theta) };
}

/// Where the beats of a piece of music fall, so `Mixer.crossfadeAt` can switch on a beat or a bar. A looping piece must be a
/// whole number of beats long for `.beat`, and a whole number of bars for `.bar`, or the grid slips after the loop wraps.
/// The first beat must lie inside the piece.
pub const BeatGrid = struct {
    /// Beats per minute, from 1 to 1000.
    bpm: f32,
    /// Beats in a bar, from 1 to 64.
    beats_per_bar: u8 = 4,
    /// Seconds from the start of the file to the first beat, for a piece with a lead-in. Zero or more.
    offset: f32 = 0,

    fn check(self: BeatGrid) error{InvalidStream}!void {
        if (!(self.bpm >= 1 and self.bpm <= 1000) or self.beats_per_bar == 0 or self.beats_per_bar > 64 or
            !std.math.isFinite(self.offset) or self.offset < 0) return error.InvalidStream;
    }

    /// Output frames in one beat. Fractional for a tempo that does not divide 48,000 evenly.
    pub fn beatFrames(self: BeatGrid) f64 {
        return 60.0 * sample_rate / @as(f64, self.bpm);
    }

    /// The first output frame at or after `position` that starts a beat (or a bar, when `bar` is true), counted in output
    /// frames from the start of the file. Each boundary is computed from its index, so the error never builds up over a
    /// long piece. A position before the first beat gives the first beat.
    pub fn nextFrame(self: BeatGrid, bar: bool, position: u64) u64 {
        const period = self.beatFrames() * if (bar) @as(f64, @floatFromInt(self.beats_per_bar)) else 1;
        const first = @as(f64, self.offset) * sample_rate;
        const pos: f64 = @floatFromInt(position);
        // The first index whose rounded boundary is at or after `position`: the frame a boundary rounds to counts as on it.
        const index = @max(0, @ceil((pos - 0.5 - first) / period));
        return @intFromFloat(@round(first + index * period));
    }
};

/// When `Mixer.crossfadeAt` starts the change.
pub const SwitchWhen = enum {
    /// At the next audio block, like `crossfade`.
    now,
    /// On the next beat of the playing piece (needs `StreamOptions.beat`). A beat that is right now counts.
    beat,
    /// On the next bar of the playing piece (needs `StreamOptions.beat`). A bar that is right now counts.
    bar,
    /// When the playing piece reaches the end of its file, or its next end when it loops. An end that is right now counts.
    end,
};

pub const StreamOptions = struct {
    /// The tempo of this piece. Set it on every piece a `crossfadeAt` leaves on a beat or a bar.
    beat: ?BeatGrid = null,
    bus: usize = 0,
    volume: f32 = 1,
    /// Repeat from `loop_start` when the file ends.
    loop: bool = false,
    /// Source frame, at the file's own rate, where a loop resumes.
    loop_start: u32 = 0,
    /// Copy the Ogg bytes into mixer memory. Otherwise the caller keeps them alive and unchanged until the stream has
    /// finished and been reclaimed (`reclaimStreams`, the next `openStream`, or `deinit`).
    copy: bool = false,
    /// Source frame, at the file's own rate, where playback begins (hot reload resumes a track mid-way). Must be below
    /// the file's length. The seek happens here, on the game thread.
    start_frame: u32 = 0,
};

/// A clip replacement in flight (`Mixer.reloadClip`). The game thread allocates it and the frames; the audio thread swaps
/// the clip's buffer and hands the old one back through `old`, so nothing is allocated or freed on the audio thread.
const ClipSwap = struct {
    id: ClipId,
    new: []const Frame,
    old: []const Frame = &.{},
    applied: std.atomic.Value(bool) = .init(false),
};

pub const StreamState = enum(u8) { ready, playing, paused, finished };
pub const StreamStatus = struct {
    state: StreamState,
    /// Output frames (48 kHz) mixed from the stream so far, loops included.
    played_frames: u64,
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
        self.retargetOver(target, fade_frames);
    }

    /// Always starts a new ramp from the current level, even to the target it already has.
    fn retargetOver(self: *Gain, target: f32, frames: u32) void {
        self.target = target;
        self.slope = (target - self.current) / @as(f32, @floatFromInt(frames));
        self.remaining = frames;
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
    dev_gain: if (dev_enabled) std.atomic.Value(u32) else void = if (dev_enabled) .init(no_dev_gain) else {},

    fn request(self: *SharedGain, db: f32) void {
        self.requested.store(@bitCast(dbToGain(if (db > 0) 0 else db)), .monotonic);
    }

    fn sync(self: *SharedGain, started: bool) void {
        const override = if (dev_enabled) self.dev_gain.load(.monotonic) else no_dev_gain;
        const target: f32 = @bitCast(if (override != no_dev_gain) override else self.requested.load(.monotonic));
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
    /// Pan position ramped like the gain. A voice whose pan is 0 and settled takes the unpanned mix path.
    pan: Gain = .{ .current = 0, .target = 0 },
    group: VoiceGroup = .{},
    priority: u8 = default_priority,

    /// Whether the voice needs the panned mix path: a non-zero pan, or a ramp still running.
    fn panned(self: Voice) bool {
        return self.pan.target != 0 or self.pan.remaining != 0;
    }

    /// The pan gains `offset` frames into the chunk. `settled` is `panGains(self.pan.target)`, which a ramp past its end
    /// yields (`Gain.at` returns the target there), so the trig runs only while the ramp does.
    fn panAt(self: Voice, settled: [2]f32, offset: usize) [2]f32 {
        return if (offset >= self.pan.remaining) settled else panGains(self.pan.at(offset));
    }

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

fn streamVolume(volume: f32) error{InvalidStream}!f32 {
    if (!std.math.isFinite(volume)) return error.InvalidStream;
    return std.math.clamp(volume, 0, 1);
}

const StreamRef = struct { slot: u32, generation: u32 };

/// A crossfade waiting for the playing piece `from` to reach a musical boundary.
/// `target` is the number of frames `from` has played when the switch starts, so a paused `from` holds it.
const NextSwitch = struct { index: usize, lead: usize };
const PendingSwitch = struct { target: u64, from: StreamRef, to: StreamRef, frames: u32 };
const StreamSet = [max_stream_layers]*Stream;

/// `StreamRef` as one non-zero word, for `Stream.leader`.
fn refWord(ref: StreamRef) u64 {
    return @as(u64, ref.generation) << 32 | (@as(u64, ref.slot) + 1);
}

fn volumeWord(target: f32, frames: u32) u64 {
    return @as(u64, frames) << 32 | @as(u32, @bitCast(target));
}

const Command = union(enum) {
    play: Voice,
    stop: VoiceHandle,
    stop_all,
    /// Every voice whose handle is this one or later (a handle is a play counter).
    stop_from: VoiceHandle,
    set_voice: struct { handle: VoiceHandle, params: VoiceParams },
    stream_start: struct { ref: StreamRef, frames: u32 },
    stream_stop: struct { ref: StreamRef, frames: u32 },
    stream_pause: StreamRef,
    stream_resume: StreamRef,
    /// `Mixer.linkStreams`: the followers join the leader's set. Applied in order with the other stream commands.
    stream_link: struct { leader: StreamRef, followers: [max_stream_layers - 1]StreamRef, count: u8 },
    stream_crossfade: struct { from: StreamRef, to: StreamRef, frames: u32 },
    /// Hot reload: `to` replaces `from`. What happens is decided here, from where `from` is when the command arrives
    /// (earlier commands, a pending start for one, have been applied by then): playing crossfades, fading out to stop
    /// retires both, pausing or paused leaves `to` paused and retires `from`, not yet started leaves `to` unplayed and
    /// retires `from`, finished or gone retires `to`.
    stream_reload: struct { from: StreamRef, to: StreamRef, frames: u32, played: u64 },
    /// `Mixer.crossfadeAt`: a crossfade that starts at a beat, a bar or the end of `from`. The audio thread turns it into a
    /// sample position in `Core.switches` when it arrives.
    stream_switch: struct { from: StreamRef, to: StreamRef, frames: u32, when: SwitchWhen },
    replace_clip: *ClipSwap,
};

// A command is copied into a 256-entry ring (one cache-friendly array); pan rides in `play` and `set_voice`, never alone.
comptime {
    if (@sizeOf(Command) > 128) @compileError("audio.Command grew past 128 bytes: the 256-entry command ring would no longer be small");
}

const Commands = struct {
    entries: [command_capacity]Command = undefined,
    read: std.atomic.Value(usize) = .init(0),
    write: std.atomic.Value(usize) = .init(0),
    dropped: std.atomic.Value(usize) = .init(0),

    /// Free slots a producer may use for control commands.
    fn space(self: *const Commands) usize {
        return command_capacity - (self.write.load(.monotonic) -% self.read.load(.acquire));
    }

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

const FadeCurve = enum {
    linear,
    /// Rises as the square root of progress; with `fall` it keeps the summed power of a crossfade constant.
    rise,
    fall,
};

/// A gain ramp of any length from the gain it is in now.
const Fade = struct {
    from: f32 = 1,
    to: f32 = 1,
    frames: u32 = 0,
    done: u32 = 0,
    curve: FadeCurve = .linear,

    fn start(self: *Fade, to: f32, frames: u32, curve: FadeCurve) void {
        self.* = .{ .from = self.at(0), .to = to, .frames = frames, .done = 0, .curve = curve };
    }

    fn active(self: Fade) bool {
        return self.done < self.frames;
    }

    fn at(self: Fade, offset: usize) f32 {
        const k = self.done + offset;
        if (k >= self.frames) return self.to;
        const t = @as(f32, @floatFromInt(k)) / @as(f32, @floatFromInt(self.frames));
        return switch (self.curve) {
            .linear => self.from + (self.to - self.from) * t,
            .rise => self.from + (self.to - self.from) * @sqrt(t),
            .fall => self.to + (self.from - self.to) * @sqrt(1 - t),
        };
    }

    fn advance(self: *Fade, frames: usize) void {
        self.done = @intCast(@min(@as(usize, self.done) + frames, self.frames));
    }
};

const StreamPhase = enum(u8) {
    free,
    /// Filled by the game thread. The audio thread owns the playback fields until it retires the slot.
    open,
    /// Finished or stopped. The game thread may release the slot's memory.
    retired,
};

const FadeEnd = enum { none, pause, retire };

/// One stream slot. The game thread fills it while `free` and publishes it by storing `open` (the command that follows
/// carries the release); the audio thread retires it with a release store and never touches it afterwards.
const Stream = struct {
    phase: std.atomic.Value(StreamPhase) = .init(.free),
    generation: std.atomic.Value(u32) = .init(0),
    state: std.atomic.Value(StreamState) = .init(.ready),
    played: std.atomic.Value(u64) = .init(0),
    /// The requested volume and its ramp, written by the game thread at any time and ramped to by the audio thread; it
    /// takes no command slot, so volume changes every frame cannot crowd out stop commands. The low 32 bits are the
    /// target (an `f32` bit pattern), the high 32 the ramp length in output frames (0 means the 3 ms default), so a
    /// target and its length always arrive together.
    volume_request: std.atomic.Value(u64) = .init(volumeWord(1, 0)),
    /// The leader this stream follows, as `refWord` (0 for none). The audio thread sets it when a `stream_link` applies and
    /// the game thread clears it at open; it is atomic because a stale command may still read it across a reopen. A
    /// command on the leader runs on every open stream that names it, even once the leader itself has retired.
    leader: std.atomic.Value(u64) = .init(0),
    /// Game thread only: the link as `linkStreams` made it, which applies before the audio thread's `leader` does.
    linked_to: u64 = 0,
    linked_followers: u8 = 0,
    /// Game thread only: a start, stop, crossfade or reload has been queued for this stream, so the audio thread may still
    /// move it out of `ready`. `linkStreams` refuses such a stream.
    requested: bool = false,

    // Written by the game thread at open, then read only.
    opened: ogg.Opened = undefined,
    owned_bytes: ?[]u8 = null,
    buffer: []Frame = &.{},
    bus: usize = 0,
    loop: bool = false,
    loop_start: u32 = 0,
    beat: ?BeatGrid = null,
    /// Source frame where playback began, and the file's length (hot reload turns `played` back into a source frame).
    start_frame: u32 = 0,
    total_frames: u32 = 0,
    /// Source frames per output frame.
    ratio: f64 = 1,

    // Audio thread.
    mode: StreamState = .ready,
    volume: Gain = .{},
    /// The last `volume_request` word `syncVolume` acted on.
    volume_seen: u64 = volumeWord(1, 0),
    fade: Fade = .{},
    fade_end: FadeEnd = .none,
    /// Decoded source frames in `buffer`; frame 0 is one frame of history for the interpolator.
    have: usize = 0,
    /// Read position in `buffer`, in source frames.
    position: f64 = 1,
    eof: bool = false,
    after_seek: bool = false,

    // A volume requested before the stream plays takes effect at once; later requests ramp over 3 ms.
    // Acts on each new request word, so a new ramp length for the same target restarts the ramp from where the volume is.
    fn syncVolume(self: *Stream) void {
        const word = self.volume_request.load(.monotonic);
        if (word == self.volume_seen) return;
        self.volume_seen = word;
        const target: f32 = @bitCast(@as(u32, @truncate(word)));
        const frames: u32 = @intCast(word >> 32);
        if (self.mode == .ready) {
            self.volume = Gain.init(target);
        } else {
            self.volume.retargetOver(target, if (frames == 0) fade_frames else frames);
        }
    }

    fn isUnplayed(self: *const Stream) bool {
        return !self.requested and self.state.load(.monotonic) == .ready and self.phase.load(.acquire) == .open;
    }

    /// Whether both streams read the same source frames at the same output rate, the condition for staying in step.
    fn sameTimeline(self: *const Stream, other: *const Stream) bool {
        return self.total_frames == other.total_frames and self.ratio == other.ratio and self.loop == other.loop and
            self.loop_start == other.loop_start and self.start_frame == other.start_frame;
    }

    /// Output frame, counted in frames this stream has played, where lap `lap` of the file ends (lap 0 is the first pass
    /// from `start_frame`, later laps run from the loop point). Each end comes from its own index, so it never drifts.
    fn endFrame(self: *const Stream, lap: u64) u64 {
        const total: f64 = @floatFromInt(self.total_frames);
        const first = total - @as(f64, @floatFromInt(self.start_frame));
        const lap_frames = total - @as(f64, @floatFromInt(self.loop_start));
        return @intFromFloat(@ceil((first + @as(f64, @floatFromInt(lap)) * lap_frames) / self.ratio));
    }

    /// Frames from `played` to the next end of the file, 0 when it is this very frame; null for a piece that is not
    /// looping and has played past its end.
    fn framesToEnd(self: *const Stream, played: u64) ?u64 {
        var lap: u64 = 0;
        if (self.loop and played > self.endFrame(0)) {
            const total: f64 = @floatFromInt(self.total_frames);
            const first = total - @as(f64, @floatFromInt(self.start_frame));
            const lap_frames = total - @as(f64, @floatFromInt(self.loop_start));
            const done: f64 = @floatFromInt(played);
            lap = @intFromFloat(@max(0, @floor((done * self.ratio - first) / lap_frames)));
        }
        while (self.endFrame(lap) < played) {
            if (!self.loop) return null;
            lap += 1;
        }
        return self.endFrame(lap) - played;
    }

    /// Audio thread: output frames this stream has still to play before `when` falls. Null when that is this very frame or
    /// cannot be known (no beat grid, a piece that has played to its end). A piece that does not loop never waits past its
    /// end, so a beat or bar beyond it counts as the end.
    fn framesUntil(self: *const Stream, when: SwitchWhen) ?u64 {
        const played = self.played.load(.monotonic);
        var frames: u64 = switch (when) {
            .now => 0,
            .beat, .bar => blk: {
                const start: u64 = @intFromFloat(@round(@as(f64, @floatFromInt(self.start_frame)) / self.ratio));
                const grid = self.beat orelse return null;
                const at = start + played;
                break :blk grid.nextFrame(when == .bar, at) - at;
            },
            .end => self.framesToEnd(played) orelse return null,
        };
        if (!self.loop and when != .end) frames = @min(frames, self.framesToEnd(played) orelse return null);
        return if (frames == 0) null else frames;
    }

    fn requestedVolume(self: *const Stream) f32 {
        return @bitCast(@as(u32, @truncate(self.volume_request.load(.monotonic))));
    }

    fn live(self: *const Stream, generation: u32) bool {
        return self.phase.load(.acquire) == .open and self.generation.load(.monotonic) == generation;
    }

    // Decodes into `buffer` until it holds the frames the next `out.len` outputs interpolate between, looping at the
    // end of the file, then resamples with a Catmull-Rom spline. Returns how many output frames are valid; fewer than
    // `out.len` means the stream has ended.
    fn pull(self: *Stream, out: []Frame) usize {
        const buffer = self.buffer;
        const passed = @min(@as(usize, @intFromFloat(self.position)) -| 1, self.have);
        if (passed != 0) {
            std.mem.copyForwards(Frame, buffer[0 .. self.have - passed], buffer[passed..self.have]);
            self.have -= passed;
            self.position -= @floatFromInt(passed);
        }
        const last: usize = @intFromFloat(self.position + @as(f64, @floatFromInt(out.len - 1)) * self.ratio);
        const need = last + 3;
        std.debug.assert(need <= buffer.len);
        const decoder = &self.opened.decoder;
        while (self.have < need and !self.eof) {
            const got = decoder.read(buffer[self.have..need]);
            if (got != 0) {
                self.have += got;
                self.after_seek = false;
            } else if (!self.loop or self.after_seek or !decoder.rewind(self.loop_start)) {
                // No loop, an empty loop, or a loop point that no longer reads: the stream ends and retires.
                self.eof = true;
            } else {
                self.after_seek = true;
            }
        }

        const have = self.have;
        var position = self.position;
        var produced: usize = 0;
        while (produced < out.len) : (produced += 1) {
            const i: usize = @intFromFloat(position);
            if (i >= have) break;
            const t: f32 = @floatCast(position - @as(f64, @floatFromInt(i)));
            const b = buffer[i];
            if (t == 0) {
                out[produced] = b;
            } else {
                const a = buffer[i - 1];
                const c: Frame = if (i + 1 < have) buffer[i + 1] else .{ 0, 0 };
                const d: Frame = if (i + 2 < have) buffer[i + 2] else .{ 0, 0 };
                inline for (0..2) |ch| {
                    out[produced][ch] = b[ch] + 0.5 * t * (c[ch] - a[ch] +
                        t * (2 * a[ch] - 5 * b[ch] + 4 * c[ch] - d[ch] + t * (3 * (b[ch] - c[ch]) + d[ch] - a[ch])));
                }
            }
            position += self.ratio;
        }
        self.position = position;
        return produced;
    }

    fn release(self: *Stream, allocator: Allocator) void {
        allocator.free(self.buffer);
        self.opened.close(allocator);
        if (self.owned_bytes) |bytes| allocator.free(bytes);
        self.buffer = &.{};
        self.owned_bytes = null;
    }

    fn retire(self: *Stream) void {
        self.mode = .finished;
        self.state.store(.finished, .monotonic);
        self.phase.store(.retired, .release);
    }

    fn startFade(self: *Stream, to: f32, frames: u32, curve: FadeCurve, end: FadeEnd) void {
        self.fade.start(to, frames, curve);
        self.fade_end = end;
    }

    fn begin(self: *Stream, frames: u32, curve: FadeCurve) void {
        // Take the latest volume request while the stream is still `ready`, so a volume set just before the start
        // is the level of the first frame, not a ramp from the open's volume.
        self.syncVolume();
        self.mode = .playing;
        self.state.store(.playing, .monotonic);
        self.fade = .{};
        self.fade_end = .none;
        if (frames != 0) {
            self.fade = .{ .from = 0, .to = 0 };
            self.startFade(1, frames, curve, .none);
        }
    }
};

const InsertPhase = enum(u8) {
    free,
    /// Filled by the game thread and published; the audio thread runs it.
    live,
    /// The game thread asked for removal. The audio thread has not acknowledged yet, so it may still be inside `process`.
    removing,
    /// The audio thread has acknowledged the removal and never touches the slot or the insert's `ctx` again.
    retired,
};

const no_key = std.math.maxInt(u16);

/// One insert of a bus. The game thread fills it while `free` and publishes it with a release store of `live`; the audio
/// thread acknowledges a removal with a release store of `retired` (only at the start of a render, never inside
/// `process`) and never touches the slot afterwards; the game thread frees the slot (`reclaimInserts`) from there.
const InsertSlot = struct {
    phase: std.atomic.Value(InsertPhase) = .init(.free),
    generation: std.atomic.Value(u32) = .init(0),
    /// Bumped by the game thread (`resetInsert`); the audio thread resets the insert when it differs from `reset_applied`.
    reset_request: std.atomic.Value(u32) = .init(0),

    // Written by the game thread while `free`, then read only.
    insert: insert.Insert = undefined,
    order: i16 = 0,
    key: u16 = no_key,
    seq: u32 = 0,

    // Audio thread (the game thread initialises it while `free`).
    reset_applied: u32 = 0,
};

/// Audio-thread state of one insert-capable bus.
const RoutedBus = struct {
    /// Mixed through its submix this render: it has inserts, a sidechain listener or a fade tail in flight.
    routed: bool = false,
    /// Another insert listens to this bus's pre-insert signal.
    keyed: bool = false,
    chain_len: usize = 0,
    /// Frames of fade tails not yet consumed (`bus_tails`).
    tail_left: usize = 0,
    key_gain: f32 = 1,
    key_peak: f32 = 0,
};

const no_clip: u32 = std.math.maxInt(u32);
const no_handle: u32 = std.math.maxInt(u32);

fn packProgress(clip: ?ClipId, handle: u32) u64 {
    const high: u32 = if (clip) |c| @intCast(@backingInt(c)) else no_clip;
    return @as(u64, high) << 32 | handle;
}

const Core = struct {
    voices: std.ArrayList(Voice),
    clips: []Clip,
    clip_count: std.atomic.Value(usize) = .init(0),
    /// Reload swaps applied per clip (audio thread writes, any thread reads).
    clip_generations: []std.atomic.Value(u32),
    /// Per voice group (id - 1), written by the audio thread: the clip of the last play that started in the group (high
    /// 32 bits, `no_clip` for none) and the handle (low 32 bits) of the last play of the group the thread has decided.
    group_progress: []std.atomic.Value(u64),
    streams: []Stream,
    stream_scratch: [chunk_frames]Frame = undefined,
    profile: profiler.AudioRecorder = .{},
    buses: []SharedGain,
    master: SharedGain = .{},
    started: bool = false,
    // Accumulate fades into these future frames so repeated steals can
    // preserve every audible tail with fixed memory.
    tails: [fade_frames]Frame = @splat(.{ 0, 0 }),
    tail_cursor: usize = 0,
    switches: [max_pending_switches]PendingSwitch = undefined,
    switch_count: usize = 0,

    // Bus inserts. All empty slices when `Options.insert_buses` is 0, so a mixer without them has no extra allocation and
    // `mix` takes the direct path for every bus.
    insert_buses: usize = 0,
    max_inserts: usize = 0,
    /// `insert_buses * max_inserts` slots, bus by bus.
    slots: []InsertSlot = &.{},
    /// The audio thread's chain per bus (slot indices within the bus, sorted), `max_inserts` entries each.
    chains: []u16 = &.{},
    routing: []RoutedBus = &.{},
    /// Per insert bus: the submix, a copy of it before the chain for sidechain listeners, and fade tails.
    submix: []Frame = &.{},
    key_copy: []Frame = &.{},
    bus_tails: []Frame = &.{},
    /// Insert outputs that held a NaN or infinity, zeroed (chunk by chunk, per insert).
    insert_faults: std.atomic.Value(usize) = .init(0),
    /// Game thread: orders inserts added to a bus.
    next_insert_seq: u32 = 0,

    fn init(allocator: Allocator, options: Options) !Core {
        if (options.voices == 0 or options.clips == 0 or options.buses == 0) return error.InvalidCapacity;
        var voices = try std.ArrayList(Voice).initCapacity(allocator, options.voices);
        errdefer voices.deinit(allocator);
        const clips = try allocator.alloc(Clip, options.clips);
        errdefer allocator.free(clips);
        const generations = try allocator.alloc(std.atomic.Value(u32), options.clips);
        errdefer allocator.free(generations);
        @memset(generations, .init(0));
        const group_progress = try allocator.alloc(std.atomic.Value(u64), options.groups);
        errdefer allocator.free(group_progress);
        @memset(group_progress, .init(packProgress(null, no_handle)));
        const streams = try allocator.alloc(Stream, options.streams);
        errdefer allocator.free(streams);
        @memset(streams, .{});
        const buses = try allocator.alloc(SharedGain, options.buses);
        errdefer allocator.free(buses);
        @memset(buses, .{});
        var core: Core = .{ .voices = voices, .clips = clips, .clip_generations = generations, .group_progress = group_progress, .streams = streams, .buses = buses };
        if (options.insert_buses != 0) {
            const max_index = std.math.maxInt(u16) - 1;
            if (options.insert_buses > options.buses or options.max_inserts == 0 or options.max_inserts > max_inserts_limit or options.insert_buses > max_index)
                return error.InvalidCapacity;
            const slots = try allocator.alloc(InsertSlot, options.insert_buses * options.max_inserts);
            errdefer allocator.free(slots);
            @memset(slots, .{});
            const chains = try allocator.alloc(u16, slots.len);
            errdefer allocator.free(chains);
            const routing = try allocator.alloc(RoutedBus, options.insert_buses);
            errdefer allocator.free(routing);
            @memset(routing, .{});
            const submix = try allocator.alloc(Frame, options.insert_buses * chunk_frames);
            errdefer allocator.free(submix);
            const key_copy = try allocator.alloc(Frame, options.insert_buses * chunk_frames);
            errdefer allocator.free(key_copy);
            const bus_tails = try allocator.alloc(Frame, options.insert_buses * fade_frames);
            @memset(bus_tails, .{ 0, 0 });
            core.insert_buses = options.insert_buses;
            core.max_inserts = options.max_inserts;
            core.slots = slots;
            core.chains = chains;
            core.routing = routing;
            core.submix = submix;
            core.key_copy = key_copy;
            core.bus_tails = bus_tails;
        }
        return core;
    }

    fn deinit(self: *Core, allocator: Allocator) void {
        self.profile.deinit();
        for (self.clips[0..self.clip_count.load(.monotonic)]) |clip| allocator.free(clip.frames);
        for (self.streams) |*slot| {
            if (slot.phase.load(.monotonic) != .free) slot.release(allocator);
        }
        allocator.free(self.streams);
        allocator.free(self.clips);
        allocator.free(self.clip_generations);
        allocator.free(self.group_progress);
        allocator.free(self.buses);
        allocator.free(self.slots);
        allocator.free(self.chains);
        allocator.free(self.routing);
        allocator.free(self.submix);
        allocator.free(self.key_copy);
        allocator.free(self.bus_tails);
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
            .stop_from => |first| {
                var i: usize = 0;
                while (i < self.voices.items.len) {
                    if (@backingInt(self.voices.items[i].handle) >= @backingInt(first))
                        self.fade(self.voices.orderedRemove(i))
                    else
                        i += 1;
                }
            },
            .set_voice => |update| {
                for (self.voices.items) |*voice| {
                    if (voice.handle != update.handle) continue;
                    if (update.params.pitch) |pitch| voice.pitch = pitch;
                    if (update.params.volume) |volume| {
                        if (voice.started) voice.gain.retarget(volume) else voice.gain = Gain.init(volume);
                    }
                    if (update.params.pan) |pan| {
                        if (voice.started) voice.pan.retarget(pan) else voice.pan = Gain.init(pan);
                    }
                    break;
                }
            },
            .stream_start => |start| {
                var buffer: StreamSet = undefined;
                for (self.setOf(start.ref, &buffer)) |s| {
                    if (s.mode == .ready) s.begin(start.frames, .linear);
                }
            },
            .stream_stop => |stop| {
                self.removeSwitches(stop.ref);
                var buffer: StreamSet = undefined;
                for (self.setOf(stop.ref, &buffer)) |s| {
                    if (s.mode != .playing) {
                        s.retire();
                    } else if (s.fade_end != .retire) {
                        s.startFade(0, stop.frames, .linear, .retire);
                    }
                }
            },
            .stream_pause => |ref| {
                var buffer: StreamSet = undefined;
                for (self.setOf(ref, &buffer)) |s| {
                    if (s.mode == .playing and s.fade_end == .none) s.startFade(0, fade_frames, .linear, .pause);
                }
            },
            .stream_resume => |ref| {
                var buffer: StreamSet = undefined;
                for (self.setOf(ref, &buffer)) |s| {
                    if (s.mode == .paused) {
                        s.mode = .playing;
                        s.state.store(.playing, .monotonic);
                        s.startFade(1, fade_frames, .linear, .none);
                    } else if (s.mode == .playing and s.fade_end == .pause) {
                        s.startFade(1, fade_frames, .linear, .none);
                    }
                }
            },
            .stream_link => |link| if (self.streamAt(link.leader) != null) {
                for (link.followers[0..link.count]) |ref| {
                    if (self.streamAt(ref)) |s| s.leader.store(refWord(link.leader), .monotonic);
                }
            },
            .replace_clip => |swap| self.replaceClip(swap),
            .stream_crossfade => |cross| {
                self.removeSwitchesFrom(cross.from);
                self.crossfade(cross.from, cross.to, cross.frames);
            },
            .stream_switch => |sw| return self.scheduleSwitch(sw.from, sw.to, sw.frames, sw.when),
            .stream_reload => |re| {
                self.moveSwitches(re.from, re.to, re.played);
                self.reloadStreams(re.from, re.to, re.frames);
            },
        }
        return true;
    }

    /// The stream `ref` names, if it is still open, then every open stream linked to it, in slot order. A leader that has
    /// retired (it ended or its decoder failed) leaves its followers in the set, so they stay under its commands.
    fn setOf(self: *Core, ref: StreamRef, buffer: *StreamSet) []*Stream {
        var count: usize = 0;
        if (self.streamAt(ref)) |s| {
            buffer[0] = s;
            count = 1;
        }
        const word = refWord(ref);
        for (self.streams) |*s| {
            // Phase first: a slot the game thread reopens stores `leader = 0` before it publishes `open`, so a slot seen open
            // here has its current leader, never the one of the stream that used to live in it.
            if (s.phase.load(.acquire) != .open or s.leader.load(.monotonic) != word) continue;
            std.debug.assert(count < max_stream_layers);
            buffer[count] = s;
            count += 1;
        }
        return buffer[0..count];
    }

    fn crossfade(self: *Core, from: StreamRef, to: StreamRef, frames: u32) void {
        var buffer: StreamSet = undefined;
        for (self.setOf(from, &buffer)) |s| {
            if (s.mode != .playing) {
                s.retire();
            } else if (s.fade_end != .retire) {
                s.startFade(0, frames, .fall, .retire);
            }
        }
        for (self.setOf(to, &buffer)) |s| switch (s.mode) {
            .ready => s.begin(frames, .rise),
            .paused => {
                s.mode = .playing;
                s.state.store(.playing, .monotonic);
                s.startFade(1, frames, .rise, .none);
            },
            .playing => if (s.fade_end != .retire) s.startFade(1, frames, .rise, .none),
            .finished => {},
        };
    }

    /// Audio thread. A switch whose boundary is right now (or cannot be known) is a plain crossfade. Otherwise it waits in
    /// `switches` until `from` has played up to it, and `mix` splits the block there. A new switch for the same `from`
    /// replaces the waiting one. A `from` that is itself the next piece of a waiting switch has not started: the new
    /// piece takes its place there and starts at that boundary. False when the table is full.
    fn scheduleSwitch(self: *Core, from: StreamRef, to: StreamRef, frames: u32, when: SwitchWhen) bool {
        if (self.streamAt(to) == null) return true;
        for (self.switches[0..self.switch_count], 0..) |*waiting, index| {
            if (!std.meta.eql(waiting.to, from)) continue;
            var buffer: StreamSet = undefined;
            const set = self.setOf(from, &buffer);
            var unplayed = true;
            for (set) |s| unplayed = unplayed and s.mode == .ready;
            if (!unplayed) continue;
            // Nothing of `from` has sounded: the new piece takes its place, or, when that is the playing piece, the
            // switch is called off.
            for (set) |s| s.retire();
            if (std.meta.eql(waiting.from, to)) {
                self.switch_count -= 1;
                std.mem.copyForwards(PendingSwitch, self.switches[index..self.switch_count], self.switches[index + 1 ..][0 .. self.switch_count - index]);
            } else {
                waiting.to = to;
            }
            return true;
        }
        self.removeSwitchesFrom(from);
        const playing = self.streamAt(from) orelse return self.crossfadeNow(from, to, frames);
        const wait = (if (playing.mode == .playing) playing.framesUntil(when) else null) orelse return self.crossfadeNow(from, to, frames);
        if (self.switch_count == max_pending_switches) return false;
        self.switches[self.switch_count] = .{ .target = playing.played.load(.monotonic) + wait, .from = from, .to = to, .frames = frames };
        self.switch_count += 1;
        return true;
    }

    fn crossfadeNow(self: *Core, from: StreamRef, to: StreamRef, frames: u32) bool {
        self.crossfade(from, to, frames);
        return true;
    }

    /// Audio thread, once `from` has played up to a switch's boundary. It lapses when the next piece has ended since or
    /// the playing one is already fading out to finish.
    fn fireSwitch(self: *Core, sw: PendingSwitch) void {
        if (self.streamAt(sw.to) == null) return;
        if (self.streamAt(sw.from)) |s| if (s.mode == .playing and s.fade_end == .retire) return;
        self.crossfade(sw.from, sw.to, sw.frames);
    }

    /// Audio thread. Drops the waiting switches that name `ref`, as the game stopped that stream.
    fn removeSwitches(self: *Core, ref: StreamRef) void {
        var kept: usize = 0;
        for (self.switches[0..self.switch_count]) |sw| {
            if (std.meta.eql(sw.from, ref) or std.meta.eql(sw.to, ref)) continue;
            self.switches[kept] = sw;
            kept += 1;
        }
        self.switch_count = kept;
    }

    /// Audio thread. Drops the waiting switch of the playing piece `ref`.
    fn removeSwitchesFrom(self: *Core, ref: StreamRef) void {
        var kept: usize = 0;
        for (self.switches[0..self.switch_count]) |sw| {
            if (std.meta.eql(sw.from, ref)) continue;
            self.switches[kept] = sw;
            kept += 1;
        }
        self.switch_count = kept;
    }

    /// Audio thread. A reload of `old` into `new` moves the waiting switches that name it. The new stream counts its frames
    /// from zero and starts where `old` had played `played` frames when the game thread read it (not where `old` is by the
    /// time the command arrives), so a switch of the playing piece keeps what is left to play after that. A stream that is
    /// gone takes its switches with it.
    fn moveSwitches(self: *Core, old: StreamRef, new: StreamRef, played: u64) void {
        const gone = self.streamAt(old) == null;
        var kept: usize = 0;
        for (self.switches[0..self.switch_count]) |sw| {
            var moved = sw;
            if (std.meta.eql(sw.from, old)) {
                if (gone) continue;
                moved.from = new;
                moved.target -|= played;
            } else if (std.meta.eql(sw.to, old)) {
                if (gone) continue;
                moved.to = new;
            }
            self.switches[kept] = moved;
            kept += 1;
        }
        self.switch_count = kept;
    }

    fn reloadStreams(self: *Core, from: StreamRef, to: StreamRef, frames: u32) void {
        const new = self.streamAt(to) orelse return;
        const old = self.streamAt(from) orelse return new.retire();
        switch (old.mode) {
            .finished => new.retire(),
            .ready => old.retire(),
            .paused => {
                new.mode = .paused;
                new.state.store(.paused, .monotonic);
                old.retire();
            },
            .playing => switch (old.fade_end) {
                .none => self.crossfade(from, to, frames),
                // The game stopped it: the music stays stopped, the replacement is not heard.
                .retire => new.retire(),
                // It is fading out to a pause: the replacement waits paused and the old one goes when it is silent.
                .pause => {
                    new.mode = .paused;
                    new.state.store(.paused, .monotonic);
                    old.fade_end = .retire;
                },
            },
        }
    }

    /// Audio thread. Voices on the clip keep their position and go on in the new frames; the old frames' next 3 ms fade
    /// out into the tail buffer and the new ones fade in, as when a voice is stolen, so the swap does not click. A voice
    /// past the end of a shorter non-looping clip finishes at the next block; a looping voice wraps into it.
    fn replaceClip(self: *Core, swap: *ClipSwap) void {
        const index = @backingInt(swap.id);
        for (self.voices.items) |*voice| {
            if (voice.clip != swap.id or !voice.started) continue;
            self.fade(voice.*);
            voice.fade_in = fade_frames - 1;
            // A loop has no end to run past: a shorter clip wraps the position instead of dropping the voice.
            if (voice.loop and swap.new.len != 0) voice.position = @mod(voice.position, @as(f64, @floatFromInt(swap.new.len)));
        }
        swap.old = self.clips[index].frames;
        self.clips[index].frames = swap.new;
        _ = self.clip_generations[index].fetchAdd(1, .monotonic);
        swap.applied.store(true, .release);
    }

    fn insertSlot(self: *const Core, id: InsertId) ?*InsertSlot {
        const raw = @backingInt(id);
        const bus: usize = @intCast((raw >> 16) & 0xffff);
        const index: usize = @intCast(raw & 0xffff);
        if (bus >= self.insert_buses or index >= self.max_inserts) return null;
        const slot = &self.slots[bus * self.max_inserts + index];
        if (slot.generation.load(.monotonic) != @as(u32, @intCast(raw >> 32))) return null;
        return slot;
    }

    /// Frees acknowledged removals. Game thread only.
    fn reclaimInserts(self: *Core) usize {
        var count: usize = 0;
        for (self.slots) |*slot| {
            if (slot.phase.load(.acquire) != .retired) continue;
            slot.phase.store(.free, .monotonic);
            count += 1;
        }
        return count;
    }

    fn streamAt(self: *Core, ref: StreamRef) ?*Stream {
        if (ref.slot >= self.streams.len) return null;
        const s = &self.streams[ref.slot];
        return if (s.live(ref.generation)) s else null;
    }

    /// Releases the memory of finished streams. A retired leader stays until its followers have retired too, so a command
    /// on its id still reaches them. Game thread only.
    fn reclaimStreams(self: *Core, allocator: Allocator) usize {
        var count: usize = 0;
        for (self.streams) |*s| {
            if (s.phase.load(.acquire) != .retired) continue;
            if (s.linked_followers != 0 and self.hasOpenFollower(s)) continue;
            s.release(allocator);
            s.phase.store(.free, .monotonic);
            count += 1;
        }
        return count;
    }

    fn hasOpenFollower(self: *const Core, leader: *const Stream) bool {
        const word = refWord(.{ .slot = @intCast(leader - self.streams.ptr), .generation = leader.generation.load(.monotonic) });
        for (self.streams) |*s| {
            if (s.linked_to == word and s.phase.load(.acquire) == .open) return true;
        }
        return false;
    }

    /// Opens an Ogg stream into a free slot, ready to play. Game thread only.
    fn openStream(self: *Core, allocator: Allocator, bytes: []const u8, options: StreamOptions) !StreamId {
        return self.openStreamChecked(allocator, bytes, options, true);
    }

    /// `check_beat` is false for a reload, which keeps the old stream's grid whatever the new file's length.
    fn openStreamChecked(self: *Core, allocator: Allocator, bytes: []const u8, options: StreamOptions, check_beat: bool) !StreamId {
        if (options.bus >= self.buses.len) return error.InvalidStream;
        if (options.beat) |grid| try grid.check();
        const volume = try streamVolume(options.volume);
        _ = self.reclaimStreams(allocator);
        const slot: u32 = for (self.streams, 0..) |*s, i| {
            if (s.phase.load(.monotonic) == .free) break @intCast(i);
        } else return error.StreamCapacity;
        const s = &self.streams[slot];

        const owned = if (options.copy) try allocator.dupe(u8, bytes) else null;
        errdefer if (owned) |copy| allocator.free(copy);
        var opened = try ogg.openSized(allocator, owned orelse bytes);
        errdefer opened.close(allocator);
        const decoder = &opened.decoder;
        if (options.loop_start >= decoder.frames) return error.InvalidStream;
        if (options.loop and options.loop_start != 0) {
            // Prove the loop point reads before the audio thread has to rely on it.
            var probe: [1]Frame = undefined;
            if (!decoder.rewind(options.loop_start) or decoder.read(&probe) != 1 or !decoder.seek(0)) return error.AudioOgg;
        }
        if (options.start_frame != 0) {
            if (options.start_frame >= decoder.frames) return error.InvalidStream;
            if (!decoder.rewind(options.start_frame)) return error.AudioOgg;
        }
        const ratio = @as(f64, @floatFromInt(decoder.rate)) / sample_rate;
        if (check_beat and options.beat != null) {
            // A first beat past the end of the piece is a grid that cannot belong to this file.
            if (@as(f64, options.beat.?.offset) * sample_rate >= @as(f64, @floatFromInt(decoder.frames)) / ratio) return error.InvalidStream;
        }
        const capacity: usize = @intFromFloat(@ceil(chunk_frames * ratio) + 8);
        const buffer = try allocator.alloc(Frame, capacity);
        buffer[0] = .{ 0, 0 };

        s.opened = opened;
        s.owned_bytes = owned;
        s.buffer = buffer;
        s.bus = options.bus;
        s.loop = options.loop;
        s.loop_start = options.loop_start;
        s.beat = options.beat;
        s.start_frame = options.start_frame;
        s.total_frames = decoder.frames;
        s.ratio = ratio;
        s.mode = .ready;
        s.volume = Gain.init(volume);
        s.volume_request.store(volumeWord(volume, 0), .monotonic);
        s.leader.store(0, .monotonic);
        s.linked_to = 0;
        s.linked_followers = 0;
        s.requested = false;
        s.volume_seen = volumeWord(volume, 0);
        s.fade = .{};
        s.fade_end = .none;
        s.have = 1;
        s.position = 1;
        s.eof = false;
        s.after_seek = false;
        s.state.store(.ready, .monotonic);
        s.played.store(0, .monotonic);
        const generation = s.generation.load(.monotonic) +% 1;
        s.generation.store(generation, .monotonic);
        s.phase.store(.open, .release);
        return @fromBackingInt(@as(u64, generation) << 32 | slot);
    }

    fn streamRef(self: *const Core, id: StreamId) error{UnknownStream}!StreamRef {
        const slot: u32 = @truncate(@backingInt(id));
        const generation: u32 = @intCast(@backingInt(id) >> 32);
        if (slot >= self.streams.len or self.streams[slot].generation.load(.monotonic) != generation or
            self.streams[slot].phase.load(.acquire) == .free) return error.UnknownStream;
        return .{ .slot = slot, .generation = generation };
    }

    fn mixStream(self: *Core, s: *Stream, output: []Frame) void {
        const n = output.len;
        std.debug.assert(n <= chunk_frames);
        const scratch = self.stream_scratch[0..n];
        const produced = blk: {
            const zone = self.profile.zone(.stream_decode);
            defer zone.end();
            break :blk s.pull(scratch);
        };
        const bus = self.buses[s.bus].ramp;
        if (self.submixOf(s.bus, n)) |submix| {
            // The bus's gain and the master's apply after its inserts, in `finishRouted`.
            for (scratch[0..produced], 0..) |sample, i| {
                const gain = s.volume.at(i) * s.fade.at(i);
                inline for (0..2) |ch| submix[i][ch] += sample[ch] * gain;
            }
        } else {
            for (scratch[0..produced], 0..) |sample, i| {
                const gain = s.volume.at(i) * s.fade.at(i) * bus.at(i) * self.master.ramp.at(i);
                inline for (0..2) |ch| output[i][ch] += sample[ch] * gain;
            }
        }
        s.volume.advance(n);
        s.fade.advance(n);
        s.played.store(s.played.load(.monotonic) + produced, .monotonic);
        if (produced < n) return s.retire();
        if (s.fade.active()) return;
        switch (s.fade_end) {
            .none => {},
            .pause => {
                s.fade_end = .none;
                s.mode = .paused;
                s.state.store(.paused, .monotonic);
            },
            .retire => s.retire(),
        }
    }

    const Placed = enum { started, skipped, lost };

    /// Audio thread. Whether the play started, was skipped by a `drop_new` limit (a normal outcome), or was lost because
    /// no voice could give way. Records the outcome for a grouped play. The caller counts only `false` as dropped.
    fn play(self: *Core, voice: Voice) bool {
        const placed = self.place(voice);
        const id = voice.group.id;
        if (id != 0 and id <= self.group_progress.len) {
            const slot = &self.group_progress[id - 1];
            const clip: ?ClipId = if (placed == .started) voice.clip else blk: {
                const old: u32 = @intCast(slot.load(.monotonic) >> 32);
                break :blk if (old == no_clip) null else @fromBackingInt(@as(usize, old));
            };
            slot.store(packProgress(clip, @truncate(@backingInt(voice.handle))), .release);
        }
        return placed != .lost;
    }

    /// Applies the play's copy limit, then the pool limit. A grouped play with a group limit is counted against the group
    /// only; any other play against its clip. At most one voice fades out. The voice to give way is the least important
    /// one (largest `priority`), the oldest of equal ones; the new play is skipped when it is less important than that
    /// voice. `drop_new` skips at the copy limit whatever the priorities.
    fn place(self: *Core, voice: Voice) Placed {
        const clip_options = self.clips[@backingInt(voice.clip)].options;
        const limited = voice.group.id != 0 and voice.group.max_voices != 0;
        const max_voices: usize = if (limited) voice.group.max_voices else clip_options.max_voices;
        const at_limit = if (limited) voice.group.at_limit else clip_options.at_limit;
        const pool_full = self.voices.items.len == self.voices.capacity;
        var matches: usize = 0;
        var weakest_match: ?usize = null;
        var weakest_one_shot: ?usize = null;
        for (self.voices.items, 0..) |live, i| {
            // Strictly greater, so among equals the first (oldest) stays.
            if (!live.loop and (weakest_one_shot == null or live.priority > self.voices.items[weakest_one_shot.?].priority))
                weakest_one_shot = i;
            if (if (limited) live.group.id != voice.group.id else live.clip != voice.clip) continue;
            matches += 1;
            // A full pool never gives up a loop (music, beds) to a copy limit.
            if ((!pool_full or !live.loop) and (weakest_match == null or live.priority > self.voices.items[weakest_match.?].priority))
                weakest_match = i;
        }
        const steal: ?usize = if (matches >= max_voices) blk: {
            if (at_limit == .drop_new) return .skipped;
            break :blk weakest_match orelse return .lost;
        } else if (pool_full)
            weakest_one_shot orelse return .lost
        else
            null;
        if (steal) |index| if (self.voices.items[index].priority < voice.priority) return .skipped;

        var incoming = voice;
        if (steal) |index| {
            const outgoing = self.voices.orderedRemove(index);
            incoming.fade_in = if (outgoing.started) fade_frames - 1 else outgoing.fade_in;
            self.fade(outgoing);
        }
        self.voices.appendAssumeCapacity(incoming);
        return .started;
    }

    fn fade(self: *Core, original: Voice) void {
        if (!original.started) return;
        var voice = original;
        const clip = self.clips[@backingInt(voice.clip)];
        const routed = self.isRouted(clip.options.bus);
        // A voice on a routed bus fades into the bus's own tail ring, so its tail runs through the inserts too.
        const gain = if (routed)
            voice.gain.current * voice.fadeInGain()
        else
            voice.gain.current * self.buses[clip.options.bus].ramp.current * self.master.ramp.current * voice.fadeInGain();
        const tails = if (routed) self.busTails(clip.options.bus) else self.tails[0..];
        if (routed) self.routing[clip.options.bus].tail_left = fade_frames;
        // The tail keeps the voice's pan, a ramp in flight included.
        switch (voice.panned()) {
            inline else => |panned| {
                const settled = if (panned) panGains(voice.pan.target) else undefined;
                for (0..fade_frames) |i| {
                    const frame = &tails[(self.tail_cursor + i) % fade_frames];
                    const weight = gain * @as(f32, @floatFromInt(fade_frames - 1 - i)) / (fade_frames - 1);
                    const sample = voice.sample(clip.frames);
                    const pan = if (panned) voice.panAt(settled, i) else undefined;
                    inline for (0..2) |ch| {
                        const out = sample[ch] * weight;
                        frame[ch] += if (panned) out * pan[ch] else out;
                    }
                }
            },
        }
    }

    fn isRouted(self: *const Core, bus: usize) bool {
        return bus < self.insert_buses and self.routing[bus].routed;
    }

    /// The first `n` frames of a routed bus's submix, null for a bus mixed straight into the output.
    fn submixOf(self: *Core, bus: usize, n: usize) ?[]Frame {
        if (!self.isRouted(bus)) return null;
        return self.submix[bus * chunk_frames ..][0..n];
    }

    fn busTails(self: *Core, bus: usize) []Frame {
        return self.bus_tails[bus * fade_frames ..][0..fade_frames];
    }

    fn chainOf(self: *Core, bus: usize) []u16 {
        return self.chains[bus * self.max_inserts ..][0..self.routing[bus].chain_len];
    }

    fn slotOf(self: *Core, bus: usize, index: u16) *InsertSlot {
        return &self.slots[bus * self.max_inserts + index];
    }

    /// Audio thread, once at the start of a render before its commands: takes the live inserts of every insert bus (in
    /// chain order), runs the resets the game asked for, acknowledges removals and decides which buses go through their
    /// submix. Nothing about a chain changes until the next call, so a removed insert is not called after its
    /// acknowledgement and an added one is not called before its publication.
    fn syncInserts(self: *Core) void {
        if (self.insert_buses == 0) return;
        for (self.routing) |*r| r.keyed = false;
        for (0..self.insert_buses) |b| {
            const chain = self.chains[b * self.max_inserts ..][0..self.max_inserts];
            var len: usize = 0;
            for (0..self.max_inserts) |i| {
                const slot = self.slotOf(b, @intCast(i));
                switch (slot.phase.load(.acquire)) {
                    .live => {
                        const requested = slot.reset_request.load(.monotonic);
                        if (requested != slot.reset_applied) {
                            slot.reset_applied = requested;
                            if (slot.insert.vtable.reset) |reset| reset(slot.insert.ctx);
                        }
                        chain[len] = @intCast(i);
                        len += 1;
                        if (slot.key != no_key) self.routing[slot.key].keyed = true;
                    },
                    .removing => slot.phase.store(.retired, .release),
                    .free, .retired => {},
                }
            }
            // Insertion sort by order, then by add sequence.
            for (@min(1, len)..len) |i| {
                const moving = chain[i];
                var j = i;
                while (j > 0 and self.insertBefore(b, moving, chain[j - 1])) : (j -= 1) chain[j] = chain[j - 1];
                chain[j] = moving;
            }
            self.routing[b].chain_len = len;
        }
        for (self.routing) |*r| r.routed = r.chain_len != 0 or r.keyed or r.tail_left != 0;
    }

    fn insertBefore(self: *Core, bus: usize, a: u16, b: u16) bool {
        const x = self.slotOf(bus, a);
        const y = self.slotOf(bus, b);
        return if (x.order != y.order) x.order < y.order else x.seq -% y.seq > std.math.maxInt(u32) / 2;
    }

    /// Runs the inserts of every routed bus over its submix and sums the result into `output` with the bus and master gains.
    fn finishRouted(self: *Core, output: []Frame) void {
        const zone = self.profile.zone(.inserts);
        defer zone.end();
        const n = output.len;
        // Sidechain sources: the pre-insert signal (copied when the bus's own chain is about to change the submix).
        for (0..self.insert_buses) |b| {
            const r = &self.routing[b];
            if (!r.routed or !r.keyed) continue;
            const submix = self.submix[b * chunk_frames ..][0..n];
            var peak: f32 = 0;
            for (submix) |f| peak = @max(peak, @max(@abs(f[0]), @abs(f[1])));
            r.key_gain = self.buses[b].ramp.at(n);
            r.key_peak = peak * r.key_gain;
            if (r.chain_len != 0) @memcpy(self.key_copy[b * chunk_frames ..][0..n], submix);
        }
        for (0..self.insert_buses) |b| {
            if (!self.routing[b].routed) continue;
            const submix = self.submix[b * chunk_frames ..][0..n];
            for (self.chainOf(b)) |index| {
                const slot = self.slotOf(b, index);
                var info: insert.Info = .{ .sample_rate = sample_rate, .bus = b };
                if (slot.key != no_key) {
                    const k = &self.routing[slot.key];
                    info.key = .{
                        .frames = (if (k.chain_len != 0) self.key_copy else self.submix)[@as(usize, slot.key) * chunk_frames ..][0..n],
                        .gain = k.key_gain,
                        .peak = k.key_peak,
                    };
                }
                slot.insert.vtable.process(slot.insert.ctx, submix, &info);
                if (insert.sanitize(submix)) _ = self.insert_faults.fetchAdd(1, .monotonic);
            }
            const bus = self.buses[b].ramp;
            for (submix, output, 0..) |frame, *out, i| {
                const gain = bus.at(i) * self.master.ramp.at(i);
                inline for (0..2) |ch| out[ch] += frame[ch] * gain;
            }
            self.routing[b].tail_left -|= n;
        }
    }

    /// Mixes `output`. A pending switch whose boundary `from` reaches inside it splits the block there, so the switch
    /// starts on that exact sample whatever the block sizes. A `from` that is paused or not playing does not advance, so
    /// it holds its switch; one that has ended releases it at once.
    fn mix(self: *Core, output: []Frame) void {
        var rest = output;
        while (self.nextSwitch(rest.len)) |next| {
            const sw = self.switches[next.index];
            if (next.lead != 0) {
                self.mixBlock(rest[0..next.lead]);
                rest = rest[next.lead..];
            }
            self.switch_count -= 1;
            std.mem.copyForwards(PendingSwitch, self.switches[next.index..self.switch_count], self.switches[next.index + 1 ..][0 .. self.switch_count - next.index]);
            self.fireSwitch(sw);
        }
        self.mixBlock(rest);
    }

    /// The pending switch that falls first within the next `len` frames, and how many frames away that is.
    fn nextSwitch(self: *Core, len: usize) ?NextSwitch {
        var best: ?NextSwitch = null;
        for (self.switches[0..self.switch_count], 0..) |sw, i| {
            const lead: u64 = if (self.streamAt(sw.from)) |s| blk: {
                // A piece fading out to a pause is as good as paused: it holds the switch.
                if (s.mode != .playing or s.fade_end == .pause) continue;
                break :blk sw.target -| s.played.load(.monotonic);
            } else 0;
            if (lead >= len) continue;
            if (best == null or lead < best.?.lead) best = .{ .index = i, .lead = @intCast(lead) };
        }
        return best;
    }

    fn mixBlock(self: *Core, output: []Frame) void {
        self.started = self.started or output.len != 0;
        const first_tail = self.tail_cursor;
        for (output) |*frame| {
            frame.* = self.tails[self.tail_cursor];
            self.tails[self.tail_cursor] = .{ 0, 0 };
            self.tail_cursor = (self.tail_cursor + 1) % fade_frames;
        }
        // A routed bus starts its submix from its own fade tails.
        for (0..self.insert_buses) |b| {
            if (!self.routing[b].routed) continue;
            const tails = self.busTails(b);
            var cursor = first_tail;
            for (self.submixOf(b, output.len).?) |*frame| {
                frame.* = tails[cursor];
                tails[cursor] = .{ 0, 0 };
                cursor = (cursor + 1) % fade_frames;
            }
        }

        var live: usize = 0;
        for (self.voices.items) |original| {
            var voice = original;
            const clip = self.clips[@backingInt(voice.clip)];
            const end: f64 = @floatFromInt(clip.frames.len);
            const bus = self.buses[clip.options.bus].ramp;
            // One branch per voice per chunk: only a voice with a pan (or a pan ramp in flight) pays for the pan.
            switch (voice.panned()) {
                inline else => |panned| if (self.submixOf(clip.options.bus, output.len)) |submix| {
                    const settled = if (panned) panGains(voice.pan.target) else undefined;
                    // The bus's gain and the master's apply after its inserts, in `finishRouted`.
                    for (submix, 0..) |*frame, i| {
                        if (voice.position >= end) break;
                        const sample = voice.sample(clip.frames);
                        const gain = voice.gain.at(i);
                        const effective_gain = if (voice.fade_in == 0) gain else gain * voice.fadeInGain();
                        voice.fade_in -|= 1;
                        const pan = if (panned) voice.panAt(settled, i) else undefined;
                        inline for (0..2) |ch| {
                            const out = sample[ch] * effective_gain;
                            frame[ch] += if (panned) out * pan[ch] else out;
                        }
                    }
                } else {
                    const settled = if (panned) panGains(voice.pan.target) else undefined;
                    for (output, 0..) |*frame, i| {
                        if (voice.position >= end) break;
                        const sample = voice.sample(clip.frames);
                        const gain = voice.gain.at(i) * bus.at(i) * self.master.ramp.at(i);
                        const effective_gain = if (voice.fade_in == 0) gain else gain * voice.fadeInGain();
                        voice.fade_in -|= 1;
                        const pan = if (panned) voice.panAt(settled, i) else undefined;
                        inline for (0..2) |ch| {
                            const out = sample[ch] * effective_gain;
                            frame[ch] += if (panned) out * pan[ch] else out;
                        }
                    }
                },
            }
            if (voice.position < end) {
                voice.gain.advance(output.len);
                voice.pan.advance(output.len);
                voice.started = voice.started or output.len != 0;
                self.voices.items[live] = voice;
                live += 1;
            }
        }
        self.voices.items.len = live;
        if (output.len != 0) {
            for (self.streams) |*s| {
                if (s.phase.load(.acquire) != .open) continue;
                s.syncVolume();
                if (s.mode == .playing) self.mixStream(s, output);
            }
        }
        if (self.insert_buses != 0) self.finishRouted(output);
        self.master.ramp.advance(output.len);
        for (self.buses) |*bus| bus.ramp.advance(output.len);
        for (output) |*frame| {
            inline for (0..2) |ch| frame[ch] = std.math.clamp(frame[ch], -1, 1);
        }
    }
};

/// List of mixers created on one app's host thread. The audio callback never accesses it.
pub const DevMixers = if (dev_enabled) struct {
    first: ?*Mixer = null,
    generation: u64 = 0,

    pub fn detachAll(mixers: *DevMixers) void {
        while (mixers.first) |mixer| {
            mixer.devOverrideGains(null, &.{});
            mixer.untrack();
        }
    }
} else struct {};

threadlocal var dev_scope: if (dev_enabled) ?*DevMixers else void = if (dev_enabled) null else {};

/// The mixer host capture (`agent/media.zig`) taps: the one opened while no other was open on this thread. Game thread only.
threadlocal var primary_mixer: ?*Mixer = null;
/// Host capture wants the primary mixer mixed offline, including one opened later.
threadlocal var offline_wanted: bool = false;

/// The mixer host capture taps: the first one opened on this thread, until it is closed. Closing it does not promote an
/// older or later open mixer: the next one opened takes its place.
pub fn primaryMixer() ?*Mixer {
    return primary_mixer;
}

/// Puts the primary mixer, or the one that becomes primary while it is on, in or out of offline mode (`Mixer.enterOffline`).
/// Other mixers stay live and are not captured. On error the request is dropped and nothing is offline.
pub fn requestOffline(on: bool) !void {
    if (!on) {
        offline_wanted = false;
        if (primary_mixer) |mixer| mixer.leaveOffline();
        return;
    }
    if (primary_mixer) |mixer| try mixer.enterOffline();
    offline_wanted = true;
}

pub inline fn setDevMixerScope(mixers: ?*DevMixers) void {
    if (dev_enabled) dev_scope = mixers;
}

/// The mixer has a stable address until deinit. Call its methods on one game thread.
pub const Mixer = struct {
    allocator: Allocator,
    stream: *sdl.SDL_AudioStream,
    core: Core,
    commands: Commands = .{},
    /// Clip replacements the audio thread has not handed back yet (game thread only).
    swaps: std.ArrayList(*ClipSwap) = .empty,
    next_handle: u64 = 0,
    next_group: u32 = 1,
    scratch: [chunk_frames]Frame = undefined,
    failed_writes: std.atomic.Value(usize) = .init(0),
    /// Offline mode (`enterOffline`): the device stays paused and the caller mixes with `renderOffline`. Game thread only.
    offline: bool = false,
    /// The game asked the device to run (`resume`), which offline mode defers until `leaveOffline`.
    running: bool = false,
    dev_next: if (dev_enabled) ?*Mixer else void = if (dev_enabled) null else {},
    dev_previous: if (dev_enabled) ?*?*Mixer else void = if (dev_enabled) null else {},
    dev_owner: if (dev_enabled) ?*DevMixers else void = if (dev_enabled) null else {},

    pub fn init(allocator: Allocator, options: Options) !*Mixer {
        const self = try allocator.create(Mixer);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .core = try Core.init(allocator, options), .stream = undefined };
        errdefer self.core.deinit(allocator);
        if (!sdl.SDL_InitSubSystem(sdl.SDL_INIT_AUDIO)) return error.AudioInit;
        errdefer sdl.SDL_QuitSubSystem(sdl.SDL_INIT_AUDIO);
        self.core.profile = .init();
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
        if (primary_mixer == null) {
            if (offline_wanted) try self.enterOffline();
            primary_mixer = self;
        }
        if (dev_enabled) if (dev_scope) |mixers| {
            self.dev_next = mixers.first;
            self.dev_previous = &mixers.first;
            self.dev_owner = mixers;
            if (self.dev_next) |next| next.dev_previous = &self.dev_next;
            mixers.first = self;
            mixers.generation +%= 1;
        };
        return self;
    }

    fn untrack(self: *Mixer) void {
        const previous = self.dev_previous orelse return;
        previous.* = self.dev_next;
        if (self.dev_next) |next| next.dev_previous = previous;
        self.dev_owner.?.generation +%= 1;
        self.dev_owner = null;
        self.dev_previous = null;
        self.dev_next = null;
    }

    pub fn deinit(self: *Mixer) void {
        if (primary_mixer == self) primary_mixer = null;
        if (dev_enabled) self.untrack();
        sdl.SDL_DestroyAudioStream(self.stream);
        sdl.SDL_QuitSubSystem(sdl.SDL_INIT_AUDIO);
        // The callback has returned: an applied swap's old frames are ours to free, an unapplied one's new frames too
        // (the clip still holds its old ones, which `Core.deinit` frees).
        self.freeSwaps();
        self.core.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    /// A mixer without an audio device, for tests of code built on it: the test plays the audio thread with
    /// `drainForTests`. Free it with `deinitHeadless`.
    pub fn initHeadless(allocator: Allocator, options: Options) !Mixer {
        comptime std.debug.assert(@import("builtin").is_test);
        return .{ .allocator = allocator, .core = try Core.init(allocator, options), .stream = undefined };
    }

    pub fn deinitHeadless(self: *Mixer) void {
        comptime std.debug.assert(@import("builtin").is_test);
        self.freeSwaps();
        self.core.deinit(self.allocator);
    }

    /// Applies the queued commands as the audio thread would.
    pub fn drainForTests(self: *Mixer) void {
        comptime std.debug.assert(@import("builtin").is_test);
        const limit = self.commands.write.load(.acquire);
        const clip_count = self.clipCount();
        while (self.commands.pop(limit)) |command| {
            if (!self.core.apply(command, clip_count)) _ = self.commands.dropped.fetchAdd(1, .monotonic);
        }
    }

    fn freeSwaps(self: *Mixer) void {
        for (self.swaps.items) |swap| {
            self.allocator.free(if (swap.applied.load(.acquire)) swap.old else swap.new);
            self.allocator.destroy(swap);
        }
        self.swaps.deinit(self.allocator);
    }

    /// Copies and converts interleaved PCM into mixer frames at load time.
    pub fn loadPcm(self: *Mixer, source: sdl.SDL_AudioSpec, bytes: []const u8, options: ClipOptions) !ClipId {
        if (self.clipCount() == self.core.clips.len) return error.ClipCapacity;
        if (options.bus >= self.core.buses.len or options.max_voices == 0) return error.InvalidClip;
        const frames = try self.convertPcm(source, bytes);
        return self.core.publishClip(.{ .frames = frames, .options = options });
    }

    /// Converts PCM to newly allocated mixer frames (caller owns them).
    fn convertPcm(self: *Mixer, source: sdl.SDL_AudioSpec, bytes: []const u8) ![]Frame {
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
        return frames;
    }

    pub fn loadWav(self: *Mixer, bytes: []const u8, options: ClipOptions) !ClipId {
        if (self.clipCount() == self.core.clips.len) return error.ClipCapacity;
        if (options.bus >= self.core.buses.len or options.max_voices == 0) return error.InvalidClip;
        return self.core.publishClip(.{ .frames = try self.decodeWav(bytes), .options = options });
    }

    fn decodeWav(self: *Mixer, bytes: []const u8) ![]Frame {
        const io = sdl.SDL_IOFromConstMem(bytes.ptr, bytes.len) orelse return error.AudioWav;
        var source: sdl.SDL_AudioSpec = undefined;
        var pcm: [*c]u8 = null;
        var length: u32 = 0;
        if (!sdl.SDL_LoadWAV_IO(io, true, &source, &pcm, &length)) return error.AudioWav;
        defer sdl.SDL_free(pcm);
        return self.convertPcm(source, pcm[0..length]);
    }

    /// Decodes a whole Ogg Vorbis file at load time into the same clip format as `loadWav`, for sound effects.
    /// Mono and stereo files from 8 to 192 kHz are accepted and converted to 48 kHz stereo. Input that is not a complete,
    /// valid Ogg Vorbis stream (truncated, corrupt, unsupported) returns `error.AudioOgg`; a decoder that needs more
    /// than `ogg.max_decoder_bytes` returns `error.OggTooComplex` and a file longer than `max_clip_seconds`
    /// returns `error.OggTooLong`, before any large buffer is allocated.
    pub fn loadOgg(self: *Mixer, bytes: []const u8, options: ClipOptions) !ClipId {
        if (self.clipCount() == self.core.clips.len) return error.ClipCapacity;
        if (options.bus >= self.core.buses.len or options.max_voices == 0) return error.InvalidClip;
        return self.core.publishClip(.{ .frames = try self.decodeOgg(bytes), .options = options });
    }

    fn decodeOgg(self: *Mixer, bytes: []const u8) ![]Frame {
        var opened = try ogg.openCapped(self.allocator, bytes);
        defer opened.close(self.allocator);
        const decoder = &opened.decoder;
        if (decoder.frames > @as(u64, max_clip_seconds) * decoder.rate) return error.OggTooLong;
        const channels: usize = decoder.channels;
        const samples = try self.allocator.alloc(f32, decoder.frames * channels);
        defer self.allocator.free(samples);
        var decoded: usize = 0;
        while (decoded < decoder.frames) {
            const end = @min(samples.len, (decoded + 8192) * channels);
            const got = decoder.readRaw(samples[decoded * channels .. end]);
            if (got == 0) return error.AudioOgg;
            decoded += got;
        }
        return self.convertPcm(
            .{ .format = sdl.SDL_AUDIO_F32, .channels = decoder.channels, .freq = @intCast(decoder.rate) },
            std.mem.sliceAsBytes(samples),
        );
    }

    // --- Clip hot reload (A3) ------------------------------------------------------------------------------------------

    /// Replaces the PCM of clip `id` with the decoded Ogg Vorbis `bytes` (same limits as `loadOgg`); its bus and voice
    /// limit stay. Returns false, changing nothing, when the command ring is full: try again later. See `replaceClip`.
    pub fn reloadOgg(self: *Mixer, id: ClipId, bytes: []const u8) !bool {
        try self.checkClip(id);
        return self.replaceClip(id, try self.decodeOgg(bytes));
    }

    pub fn reloadWav(self: *Mixer, id: ClipId, bytes: []const u8) !bool {
        try self.checkClip(id);
        return self.replaceClip(id, try self.decodeWav(bytes));
    }

    pub fn reloadPcm(self: *Mixer, id: ClipId, source: sdl.SDL_AudioSpec, bytes: []const u8) !bool {
        try self.checkClip(id);
        return self.replaceClip(id, try self.convertPcm(source, bytes));
    }

    fn checkClip(self: *Mixer, id: ClipId) error{UnknownClip}!void {
        if (@backingInt(id) >= self.clipCount()) return error.UnknownClip;
    }

    /// Whether a control command would fit in the ring (the producer's view; only the audio thread frees slots).
    pub fn commandsHaveRoom(self: *const Mixer) bool {
        return self.commands.space() > 0;
    }

    /// Takes ownership of `frames`. The audio thread swaps the buffer at its next block: voices already playing the clip
    /// continue at the same position in the new frames (with a 3 ms crossfade from the old ones, so no click), a voice
    /// past the end of a shorter clip finishes, and every later `play` uses the new PCM. The old frames come back to the
    /// game thread and are freed by `reclaimClips` (called here and by `deinit`); the audio thread allocates and frees
    /// nothing. On false the frames are freed.
    fn replaceClip(self: *Mixer, id: ClipId, frames: []Frame) !bool {
        errdefer self.allocator.free(frames);
        _ = self.reclaimClips();
        const swap = try self.allocator.create(ClipSwap);
        errdefer self.allocator.destroy(swap);
        swap.* = .{ .id = id, .new = frames };
        try self.swaps.append(self.allocator, swap);
        if (!self.commands.push(.{ .replace_clip = swap })) {
            _ = self.swaps.pop();
            self.allocator.destroy(swap);
            self.allocator.free(frames);
            return false;
        }
        return true;
    }

    /// Frees the frames the audio thread has handed back after a clip replacement and returns how many replacements
    /// that completed. Game thread only.
    pub fn reclaimClips(self: *Mixer) usize {
        var count: usize = 0;
        var i: usize = 0;
        while (i < self.swaps.items.len) {
            const swap = self.swaps.items[i];
            if (!swap.applied.load(.acquire)) {
                i += 1;
                continue;
            }
            self.allocator.free(swap.old);
            self.allocator.destroy(swap);
            _ = self.swaps.swapRemove(i);
            count += 1;
        }
        return count;
    }

    /// How many replacements of clip `id` the audio thread has applied (0 for a clip never reloaded).
    pub fn clipGeneration(self: *const Mixer, id: ClipId) u32 {
        if (@backingInt(id) >= self.clipCount()) return 0;
        return self.core.clip_generations[@backingInt(id)].load(.acquire);
    }

    // --- Stream hot reload ---------------------------------------------------------------------------------------------

    /// The playback position of stream `id` as a source frame of its file (loops included), or null once the id is stale.
    pub fn streamSourceFrame(self: *const Mixer, id: StreamId) ?u32 {
        const ref = self.core.streamRef(id) catch return null;
        const s = &self.core.streams[ref.slot];
        return sourceFrameAt(s, s.played.load(.monotonic));
    }

    /// The source frame of `s` after it has played `played` output frames, loops included.
    fn sourceFrameAt(s: *const Stream, played: u64) u32 {
        var frame: f64 = @as(f64, @floatFromInt(s.start_frame)) + @as(f64, @floatFromInt(played)) * s.ratio;
        const total: f64 = @floatFromInt(s.total_frames);
        if (frame >= total) {
            const loop_start: f64 = @floatFromInt(s.loop_start);
            if (!s.loop or total <= loop_start) return s.total_frames -| 1;
            frame = loop_start + @mod(frame - loop_start, total - loop_start);
        }
        return @intFromFloat(frame);
    }

    /// Replaces the stream `old` with a stream of the Ogg `bytes` (copied) that carries on from the same source frame
    /// (0 when the new file is shorter), with the old one's bus, volume and loop settings (`loop_start` overridden by
    /// the argument when given). A playing stream crossfades into the new one over `fade` seconds; a paused or unplayed
    /// one stays paused or unplayed in the new one; one that is fading out to stop stays stopped (the new one is retired
    /// at once); one that is fading out to pause leaves the new one paused. A start queued before this call counts as
    /// started: the audio thread decides in command order. Returns the new id, which the caller must use from now on, or null
    /// when the old stream has already finished (nothing to reload). Needs one free stream slot beyond the live ones
    /// (`error.StreamCapacity` otherwise) and room for one command (`error.CommandsFull`); on any error the old stream
    /// keeps playing untouched. The old slot is reclaimed after it retires.
    pub fn reloadStream(self: *Mixer, old: StreamId, bytes: []const u8, loop_start: ?u32, fade: f32) !?StreamId {
        const ref = try self.core.streamRef(old);
        const prior = &self.core.streams[ref.slot];
        const state = prior.state.load(.monotonic);
        if (state == .finished or prior.phase.load(.acquire) != .open) return null;
        if (self.commands.space() < 1) return error.CommandsFull;
        const frames = try fadeFrames(fade);
        if (prior.linked_to != 0 or prior.linked_followers != 0) return error.InvalidStream;
        prior.requested = true;
        const volume = prior.requestedVolume();
        const played = prior.played.load(.monotonic);
        const position = sourceFrameAt(prior, played);
        var options: StreamOptions = .{
            .bus = prior.bus,
            .volume = volume,
            .loop = prior.loop,
            .loop_start = loop_start orelse prior.loop_start,
            .beat = prior.beat,
            .copy = true,
            .start_frame = position,
        };
        const id = self.core.openStreamChecked(self.allocator, bytes, options, false) catch |err| switch (err) {
            // A shorter file (the position or the loop point lies beyond its end): start it over instead of failing.
            error.InvalidStream => blk: {
                options.start_frame = 0;
                options.loop_start = loop_start orelse 0;
                break :blk try self.core.openStreamChecked(self.allocator, bytes, options, false);
            },
            else => |e| return e,
        };
        const new_ref = self.core.streamRef(id) catch unreachable;
        // Space was checked, and only this thread pushes: this cannot fail. The audio thread decides what the swap does.
        _ = self.commands.push(.{ .stream_reload = .{ .from = ref, .to = new_ref, .frames = frames, .played = played } });
        return id;
    }

    /// Opens an Ogg Vorbis file as a stream for long tracks such as music and returns its id. The stream waits, silent,
    /// until `playStream` or `crossfade` starts it. The file is decoded incrementally on the audio thread into fixed
    /// buffers made here, so playback allocates nothing; opening decodes the headers (a few milliseconds) and
    /// allocates the decoder arena, sized to the file, and a resampling buffer. See `StreamOptions` for who owns `bytes`.
    ///
    /// Errors: `error.StreamCapacity` when every slot is open, `error.InvalidStream` for a bad bus or loop point,
    /// `error.AudioOgg`, `error.OggTooComplex` as for `loadOgg`.
    pub fn openStream(self: *Mixer, bytes: []const u8, options: StreamOptions) !StreamId {
        return self.core.openStream(self.allocator, bytes, options);
    }

    /// Starts a stream that has not played yet, fading in over `fade_in` seconds (zero starts at full gain).
    /// Returns whether the command was queued.
    pub fn playStream(self: *Mixer, id: StreamId, fade_in: f32) error{ UnknownStream, InvalidStream }!bool {
        const ref = try self.leaderRef(id);
        self.core.streams[ref.slot].requested = true;
        const frames: u32 = if (fade_in == 0) 0 else try fadeFrames(fade_in);
        return self.commands.push(.{ .stream_start = .{ .ref = ref, .frames = frames } });
    }

    /// Fades the stream out over `fade_out` seconds (at least 3 ms) and finishes it. A stream that is not audible
    /// finishes at once. Its slot is reclaimed by `reclaimStreams` or the next `openStream`.
    pub fn stopStream(self: *Mixer, id: StreamId, fade_out: f32) error{ UnknownStream, InvalidStream }!bool {
        const ref = try self.core.streamRef(id);
        self.core.streams[ref.slot].requested = true;
        return self.commands.push(.{ .stream_stop = .{ .ref = ref, .frames = try fadeFrames(fade_out) } });
    }

    /// Fades a playing stream out over 3 ms and holds it. Its decoder stands still; `resumeStream` fades it back in.
    pub fn pauseStream(self: *Mixer, id: StreamId) error{ UnknownStream, InvalidStream }!bool {
        return self.commands.push(.{ .stream_pause = try self.leaderRef(id) });
    }

    /// Fades a paused stream back in. A layer linked to a leader cannot be resumed on its own: use the leader, or get `error.InvalidStream`.
    pub fn resumeStream(self: *Mixer, id: StreamId) error{ UnknownStream, InvalidStream }!bool {
        return self.commands.push(.{ .stream_resume = try self.leaderRef(id) });
    }

    /// The ref of a stream that is not a follower: only a leader or a stream on its own takes calls that move playback.
    fn leaderRef(self: *const Mixer, id: StreamId) error{ UnknownStream, InvalidStream }!StreamRef {
        const ref = try self.core.streamRef(id);
        if (self.core.streams[ref.slot].linked_to != 0) return error.InvalidStream;
        return ref;
    }

    /// Ramps the stream's volume (clamped to [0, 1]) over 3 ms, or sets it at once before the stream plays. The request
    /// is an atomic target rather than a command, so it never competes with other commands for ring space and
    /// always returns true; only the latest value before a block counts.
    pub fn setStreamVolume(self: *Mixer, id: StreamId, volume: f32) error{ UnknownStream, InvalidStream }!bool {
        const target = try streamVolume(volume);
        const ref = try self.core.streamRef(id);
        self.core.streams[ref.slot].volume_request.store(volumeWord(target, 0), .monotonic);
        return true;
    }

    /// Ramps the stream's volume (clamped to [0, 1]) to `target` over `seconds` (at least 3 ms), for a layer that fades in
    /// or out of a piece. The target and the length are stored together in one atomic, so like `setStreamVolume` it takes no
    /// command slot, always returns true, and only the latest request before a block counts. Each new request restarts the
    /// ramp from the current level, so a shorter fade cuts a longer one short (repeating the identical request changes
    /// nothing). Before the stream plays, the target applies at once. Works on any
    /// stream, linked or not, and on a layer alone.
    pub fn fadeStreamVolume(self: *Mixer, id: StreamId, target: f32, seconds: f32) error{ UnknownStream, InvalidStream }!bool {
        const level = try streamVolume(target);
        const frames = try fadeFrames(seconds);
        const ref = try self.core.streamRef(id);
        self.core.streams[ref.slot].volume_request.store(volumeWord(level, frames), .monotonic);
        return true;
    }

    /// Locks `followers` to `leader`, so every stream call on `leader` acts on all of them in the same audio block. Start,
    /// pause, resume, stop and crossfade (as `from` or `to`) therefore stay locked to the sample. Each layer keeps its own
    /// volume and bus; use `fadeStreamVolume` to bring layers in and out.
    ///
    /// Call it after opening the layers and before the first `playStream`. All layers must be unplayed and have the same
    /// length, sample rate, `loop`, `loop_start` and `start_frame`, or this returns `error.InvalidStream` (so do a stream
    /// linked already, a follower that is the leader, a duplicate, and more than `max_stream_layers - 1` followers in
    /// all). `error.CommandsFull` means the command ring has no room: call again.
    ///
    /// On a follower, `playStream`, `pauseStream`, `resumeStream` and `crossfade` return `error.InvalidStream`, because they
    /// would pull it out of step. `stopStream` ends that one layer. A layer whose decoder fails goes silent while the
    /// others play on. A leader that has ended is kept until its followers end, so its id still controls them.
    /// `reloadStream` on a linked stream returns `error.InvalidStream`.
    pub fn linkStreams(self: *Mixer, leader: StreamId, followers: []const StreamId) error{ UnknownStream, InvalidStream, CommandsFull }!void {
        const core = &self.core;
        const leader_ref = try core.streamRef(leader);
        const lead = &core.streams[leader_ref.slot];
        if (followers.len == 0 or lead.linked_followers + followers.len > max_stream_layers - 1) return error.InvalidStream;
        if (lead.linked_to != 0 or !lead.isUnplayed()) return error.InvalidStream;
        var refs: [max_stream_layers - 1]StreamRef = undefined;
        for (followers, 0..) |id, i| {
            const ref = try core.streamRef(id);
            const s = &core.streams[ref.slot];
            if (ref.slot == leader_ref.slot or s.linked_to != 0 or s.linked_followers != 0 or !s.isUnplayed() or !lead.sameTimeline(s))
                return error.InvalidStream;
            for (refs[0..i]) |other| if (other.slot == ref.slot) return error.InvalidStream;
            refs[i] = ref;
        }
        if (self.commands.space() < 1) return error.CommandsFull;
        // Space was checked, and only this thread pushes: this cannot fail.
        _ = self.commands.push(.{ .stream_link = .{ .leader = leader_ref, .followers = refs, .count = @intCast(followers.len) } });
        lead.linked_followers += @intCast(followers.len);
        for (refs[0..followers.len]) |ref| core.streams[ref.slot].linked_to = refWord(leader_ref);
    }

    /// Fades `from` out and `to` in over `seconds` with a constant-power curve (the gains' squares sum to one), then
    /// finishes `from`. `to` starts if it has not played; a paused `to` resumes. One command, so both change on the
    /// same audio block. `from` and `to` must differ (`error.InvalidStream`).
    pub fn crossfade(self: *Mixer, from: StreamId, to: StreamId, seconds: f32) error{ UnknownStream, InvalidStream }!bool {
        if (from == to) return error.InvalidStream;
        const from_ref = try self.leaderRef(from);
        const to_ref = try self.leaderRef(to);
        self.core.streams[from_ref.slot].requested = true;
        self.core.streams[to_ref.slot].requested = true;
        return self.commands.push(.{ .stream_crossfade = .{
            .from = from_ref,
            .to = to_ref,
            .frames = try fadeFrames(seconds),
        } });
    }

    /// A `crossfade` that waits for a musical boundary of the playing piece `from`: the next beat, the next bar or the end
    /// of its file (`SwitchWhen`). The audio thread works the boundary out when the command arrives and starts the
    /// crossfade on that exact sample, whatever the size of the audio blocks and whatever the game's frame rate does. At
    /// the boundary `from` fades out and finishes and `to` starts from its first frame and fades in, both over `seconds`
    /// (at least 3 ms), so `to` should begin on a downbeat. Linked layers (`linkStreams`) change together, as with
    /// `crossfade`.
    ///
    /// `.beat` and `.bar` need `StreamOptions.beat` on `from`, or this returns `error.NoBeatGrid`. `.now` is `crossfade`.
    /// A piece that does not loop never waits past its end: a beat or bar beyond it counts as the end.
    ///
    /// The boundary is counted in frames `from` plays, so pausing `from` holds the switch until it plays on (then it
    /// starts at once if the boundary has passed in the 3 ms the pause took to fade). When `from`
    /// is not playing (not started, paused or ended), or the boundary is right now, the crossfade starts at once.
    /// Only a `to` that has not played starts from its first frame: a paused one resumes and a playing one carries on.
    ///
    /// Waiting switches and other calls:
    /// - A second `crossfadeAt` for the same `from`, immediate or not, replaces the waiting one. The replaced `to` stays
    ///   unplayed (stop it with `stopStream`).
    /// - A `crossfadeAt` whose `from` is the waiting `to` of another switch (a to b at the bar, then b to c) makes `c` take
    ///   b's place: a to c at the same boundary, and b is finished. This only holds while b has not played; otherwise b
    ///   crossfades to c as usual. When `c` is `a` (a to b, then b back to a), the waiting switch is called off.
    /// - `stopStream` on `from` or `to`, and a plain `crossfade` of `from`, cancel the waiting switch.
    /// - `reloadStream` of `from` or `to` moves the switch to the new stream.
    ///
    /// Up to eight switches can wait at once; one past that is dropped and counted by `droppedCommands`.
    pub fn crossfadeAt(self: *Mixer, from: StreamId, to: StreamId, when: SwitchWhen, seconds: f32) error{ UnknownStream, InvalidStream, NoBeatGrid }!bool {
        if (from == to) return error.InvalidStream;
        const from_ref = try self.leaderRef(from);
        const to_ref = try self.leaderRef(to);
        if ((when == .beat or when == .bar) and self.core.streams[from_ref.slot].beat == null) return error.NoBeatGrid;
        const frames = try fadeFrames(seconds);
        self.core.streams[from_ref.slot].requested = true;
        self.core.streams[to_ref.slot].requested = true;
        return self.commands.push(.{ .stream_switch = .{ .from = from_ref, .to = to_ref, .frames = frames, .when = when } });
    }

    /// Null once the id has been reclaimed.
    pub fn streamStatus(self: *const Mixer, id: StreamId) ?StreamStatus {
        const ref = self.core.streamRef(id) catch return null;
        const s = &self.core.streams[ref.slot];
        return .{ .state = s.state.load(.monotonic), .played_frames = s.played.load(.monotonic) };
    }

    /// Releases the memory of finished and stopped streams and returns how many; `openStream` does the same first.
    pub fn reclaimStreams(self: *Mixer) usize {
        return self.core.reclaimStreams(self.allocator);
    }

    fn fadeFrames(seconds: f32) error{InvalidStream}!u32 {
        if (!std.math.isFinite(seconds) or seconds < 0) return error.InvalidStream;
        const frames = @min(seconds, 3600) * sample_rate;
        return @max(fade_frames, @as(u32, @intFromFloat(frames)));
    }

    pub fn clipCount(self: *const Mixer) usize {
        return self.core.clip_count.load(.acquire);
    }

    /// Makes a voice group: pass it as `PlayOptions.group`. At most `max_voices` plays that name it sound at once,
    /// whatever clips they play, and `at_limit` says what a play past that does. The limit replaces the clip's own for
    /// those plays. 0 means no group limit (see `VoiceGroup.max_voices`). `error.GroupCapacity` when `Options.groups`
    /// are all in use.
    pub fn voiceGroup(self: *Mixer, max_voices: u16, at_limit: LimitMode) error{GroupCapacity}!VoiceGroup {
        if (self.next_group > self.core.group_progress.len) return error.GroupCapacity;
        const id = self.next_group;
        self.next_group += 1;
        return .{ .id = id, .max_voices = max_voices, .at_limit = at_limit };
    }

    /// What the audio thread has done with the plays of a group, for choosing the next one: `clip` is the clip of the
    /// last play that started (null if none has), and `handle` is the low 32 bits of the handle of the last play of the
    /// group it has decided, started or skipped. Compare it with a `play` handle to learn whether the thread has caught
    /// up. A group of this mixer only.
    pub fn groupProgress(self: *const Mixer, group: VoiceGroup) GroupProgress {
        if (group.id == 0 or group.id > self.core.group_progress.len) return .{ .clip = null, .handle = no_handle };
        const packed_value = self.core.group_progress[group.id - 1].load(.acquire);
        const clip: u32 = @intCast(packed_value >> 32);
        return .{ .clip = if (clip == no_clip) null else @fromBackingInt(@as(usize, clip)), .handle = @truncate(packed_value) };
    }

    /// Returns null if enqueueing would use a slot reserved for control commands.
    /// The callback can also drop an enqueued play if no voice is eligible for replacement (`droppedCommands` counts
    /// those). A play skipped by a `drop_new` limit, or because every voice that could give way is more important
    /// (`ClipOptions.priority`), is not counted.
    pub fn play(self: *Mixer, clip: ClipId, options: PlayOptions) error{ UnknownClip, InvalidVoice }!?VoiceHandle {
        if (@backingInt(clip) >= self.clipCount()) return error.UnknownClip;
        const params = try (VoiceParams{ .volume = options.volume, .pitch = options.pitch, .pan = options.pan }).validate();
        const handle: VoiceHandle = @fromBackingInt(self.next_handle);
        if (!self.commands.push(.{ .play = .{
            .handle = handle,
            .clip = clip,
            .pitch = params.pitch.?,
            .gain = Gain.init(params.volume.?),
            .loop = options.loop,
            .pan = Gain.init(params.pan.?),
            .group = options.group,
            .priority = options.priority orelse self.core.clips[@backingInt(clip)].options.priority,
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

    /// Stops every voice started at or after `first` (a handle `play` returned): what began since a point in time, the
    /// voices from before it playing on. Returns whether the command was queued.
    pub fn stopFrom(self: *Mixer, first: VoiceHandle) bool {
        return self.commands.push(.{ .stop_from = first });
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

    pub fn busCount(self: *const Mixer) usize {
        return self.core.buses.len;
    }

    pub fn devRequestedDb(self: *const Mixer, bus: ?usize) f32 {
        const gain = if (bus) |index| &self.core.buses[index] else &self.core.master;
        return audio_policy.volumeToDb01(@bitCast(gain.requested.load(.monotonic)));
    }

    /// Only the main thread publishes this value. The audio callback reads it via SharedGain.
    pub fn devOverrideGains(self: *Mixer, master_db: ?f32, buses_db: []const ?f32) void {
        if (!dev_enabled) return;
        self.core.master.dev_gain.store(gainBits(master_db), .monotonic);
        const count = @min(self.core.buses.len, buses_db.len);
        for (self.core.buses[0..count], buses_db[0..count]) |*bus, db| bus.dev_gain.store(gainBits(db), .monotonic);
        for (self.core.buses[count..]) |*bus| bus.dev_gain.store(no_dev_gain, .monotonic);
    }

    fn gainBits(db: ?f32) u32 {
        return if (db) |value| @bitCast(dbToGain(value)) else no_dev_gain;
    }

    /// Adds an insert to the end of a bus's chain (`options.order` moves it) and returns its id. The insert's `ctx` and
    /// everything it points to, `vtable` included (use static storage, as `insert.vtableOf` does), must stay valid, and in
    /// place, until `insertRemoved` says the audio thread has let go of it.
    /// The audio thread picks the insert up at the start of its next render; while the device is paused that is after
    /// `resume`. Errors: `UnknownBus`, `InsertUnavailable` (the bus is not below `Options.insert_buses`, or the key bus
    /// is not), `InsertCapacity` (all `Options.max_inserts` slots of the bus are in use, removed ones included until the
    /// audio thread acknowledges them).
    pub fn addInsert(self: *Mixer, bus: usize, ins: insert.Insert, options: InsertOptions) error{ UnknownBus, InsertUnavailable, InsertCapacity }!InsertId {
        const core = &self.core;
        if (bus >= core.buses.len) return error.UnknownBus;
        if (bus >= core.insert_buses) return error.InsertUnavailable;
        const key: u16 = if (options.key_bus) |k| blk: {
            if (k >= core.insert_buses) return error.InsertUnavailable;
            break :blk @intCast(k);
        } else no_key;
        _ = core.reclaimInserts();
        const index: u16 = for (0..core.max_inserts) |i| {
            if (core.slotOf(bus, @intCast(i)).phase.load(.monotonic) == .free) break @intCast(i);
        } else return error.InsertCapacity;
        const slot = core.slotOf(bus, index);
        slot.insert = ins;
        slot.order = options.order;
        slot.key = key;
        slot.seq = core.next_insert_seq;
        core.next_insert_seq +%= 1;
        slot.reset_applied = slot.reset_request.load(.monotonic);
        const generation = slot.generation.load(.monotonic) +% 1;
        slot.generation.store(generation, .monotonic);
        slot.phase.store(.live, .release);
        return @fromBackingInt(@as(u64, generation) << 32 | @as(u64, @intCast(bus)) << 16 | index);
    }

    /// Asks the audio thread to stop calling an insert. It may still be inside `process` until it acknowledges at the start
    /// of its next render: free or reuse the insert's memory only after `insertRemoved` returns true. A stale id is
    /// `error.UnknownInsert`.
    pub fn removeInsert(self: *Mixer, id: InsertId) error{UnknownInsert}!void {
        const slot = self.core.insertSlot(id) orelse return error.UnknownInsert;
        switch (slot.phase.load(.monotonic)) {
            .live => slot.phase.store(.removing, .release),
            .removing, .retired => {},
            .free => return error.UnknownInsert,
        }
    }

    /// Whether the audio thread has let go of the insert, so its memory is the game's again. True for a stale id (that
    /// insert was acknowledged and its slot reclaimed), false for a live or not yet acknowledged one.
    pub fn insertRemoved(self: *const Mixer, id: InsertId) bool {
        const slot = self.core.insertSlot(id) orelse return true;
        return switch (slot.phase.load(.acquire)) {
            .free, .retired => true,
            .live, .removing => false,
        };
    }

    /// Frees the slots of acknowledged removals (`addInsert` does it too) and returns how many. Game thread only.
    pub fn reclaimInserts(self: *Mixer) usize {
        return self.core.reclaimInserts();
    }

    /// Asks the insert to clear its audio state (its `vtable.reset`), run on the audio thread at the start of the next
    /// render. Several requests before that render make one reset.
    pub fn resetInsert(self: *Mixer, id: InsertId) error{UnknownInsert}!void {
        const slot = self.core.insertSlot(id) orelse return error.UnknownInsert;
        if (slot.phase.load(.monotonic) != .live) return error.UnknownInsert;
        _ = slot.reset_request.fetchAdd(1, .monotonic);
    }

    /// How many times an insert left a NaN or infinity in its bus (the mixer zeroed it), counted once per insert and chunk.
    pub fn insertFaults(self: *const Mixer) usize {
        return self.core.insert_faults.load(.monotonic);
    }

    /// Counts rejected commands and plays dropped by the callback at voice capacity.
    pub fn droppedCommands(self: *const Mixer) usize {
        return self.commands.dropped.load(.monotonic);
    }

    pub fn failedWrites(self: *const Mixer) usize {
        return self.failed_writes.load(.monotonic);
    }

    /// Whether the game wants the device running: `resume` ran and `pause` has not since (an offline mixer included).
    pub fn isRunning(self: *const Mixer) bool {
        return self.running;
    }

    pub fn pause(self: *Mixer) !void {
        self.running = false;
        if (self.offline) return;
        if (!sdl.SDL_PauseAudioStreamDevice(self.stream)) return error.AudioPause;
    }

    /// Starts the device. Offline mode defers it to `leaveOffline`.
    pub fn @"resume"(self: *Mixer) !void {
        self.running = true;
        if (self.offline) return;
        if (!sdl.SDL_ResumeAudioStreamDevice(self.stream)) return error.AudioResume;
    }

    /// Takes the mixer off the device for a deterministic offline run (host capture): pauses it, and from here on only
    /// `renderOffline` mixes, so the output depends on the commands and the frame counts alone, not on the audio clock.
    /// `pause` and `resume` still record what the game wants. A mixer from `initHeadless` has no device and never enters
    /// this mode. On error the mixer stays live.
    pub fn enterOffline(self: *Mixer) !void {
        if (self.offline) return;
        // SDL mixes a device's streams under the device lock, which pausing takes too: once the pause returns, no
        // callback is in flight and none starts while the device is paused.
        if (!sdl.SDL_PauseAudioStreamDevice(self.stream)) return error.AudioPause;
        self.offline = true;
    }

    /// Back to the device: it runs again when the game had resumed it.
    pub fn leaveOffline(self: *Mixer) void {
        if (!self.offline) return;
        self.offline = false;
        if (self.running) _ = sdl.SDL_ResumeAudioStreamDevice(self.stream);
    }

    fn getCallback(userdata: ?*anyopaque, audio_stream: ?*sdl.SDL_AudioStream, additional_amount: c_int, _: c_int) callconv(.c) void {
        const self: *Mixer = @ptrCast(@alignCast(userdata.?));
        const stream = audio_stream.?;
        const zone = self.core.profile.zone(.callback);
        defer zone.end();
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

    /// Mixes `output.len` frames on the calling thread, as the callback would. For tools and benchmarks: call it only
    /// while the device is paused (the state after `init`, or after `pause`), because the callback is the mixer's
    /// only other consumer.
    pub fn renderOffline(self: *Mixer, output: []Frame) void {
        const Sink = struct {
            fn write(dest: *[]Frame, frames: []const Frame) bool {
                @memcpy(dest.*[0..frames.len], frames);
                dest.* = dest.*[frames.len..];
                return true;
            }
        };
        var rest = output;
        self.render(output.len, &rest, Sink.write);
    }

    fn render(self: *Mixer, frames: usize, sink: anytype, comptime put: fn (@TypeOf(sink), []const Frame) bool) void {
        const zone = self.core.profile.zone(.render);
        defer zone.end();
        self.core.syncInserts();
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
            {
                const mix_zone = self.core.profile.zone(.mix);
                defer mix_zone.end();
                self.core.mix(chunk);
            }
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

fn constFrames(comptime n: usize, frame: Frame) [n]Frame {
    return @splat(frame);
}

fn testPlay(core: *Core, handle: u64, clip: ClipId, options: PlayOptions) void {
    std.debug.assert(core.play(.{
        .handle = @fromBackingInt(handle),
        .clip = clip,
        .pitch = options.pitch,
        .gain = Gain.init(options.volume),
        .loop = options.loop,
        .pan = Gain.init(std.math.clamp(options.pan, -1, 1)),
        .priority = options.priority orelse core.clips[@backingInt(clip)].options.priority,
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

fn voiceHandles(core: *const Core, out: []u64) []u64 {
    for (core.voices.items, 0..) |voice, i| out[i] = @backingInt(voice.handle);
    return out[0..core.voices.items.len];
}

test "a full pool fades out the least important voice, the oldest of equals, and skips a less important play" {
    const allocator = std.testing.allocator;
    var core = try Core.init(allocator, .{ .voices = 3, .clips = 1 });
    defer core.deinit(allocator);
    const clip = try testClip(&core, allocator, &.{.{ 0.1, 0.1 }}, .{ .max_voices = 100 });
    var buffer: [3]u64 = undefined;
    testPlay(&core, 0, clip, .{ .priority = 10 });
    testPlay(&core, 1, clip, .{ .priority = 200 });
    testPlay(&core, 2, clip, .{ .priority = 50 });
    // 100 is less important than 50 and 10 but more than 200: the 200 voice goes.
    testPlay(&core, 3, clip, .{ .priority = 100 });
    try std.testing.expectEqualSlices(u64, &.{ 0, 2, 3 }, voiceHandles(&core, &buffer));
    // 100 is the least important now and 255 is less important still: skipped, nothing changes.
    testPlay(&core, 4, clip, .{ .priority = 255 });
    try std.testing.expectEqualSlices(u64, &.{ 0, 2, 3 }, voiceHandles(&core, &buffer));
    // A tie with the weakest voice favours the new play.
    testPlay(&core, 5, clip, .{ .priority = 100 });
    try std.testing.expectEqualSlices(u64, &.{ 0, 2, 5 }, voiceHandles(&core, &buffer));
    // The most important play always finds room.
    testPlay(&core, 6, clip, .{ .priority = 0 });
    try std.testing.expectEqualSlices(u64, &.{ 0, 2, 6 }, voiceHandles(&core, &buffer));
}

test "equal weakest voices give way oldest first" {
    const allocator = std.testing.allocator;
    var core = try Core.init(allocator, .{ .voices = 3, .clips = 1 });
    defer core.deinit(allocator);
    const clip = try testClip(&core, allocator, &.{.{ 0.1, 0.1 }}, .{ .max_voices = 100 });
    var buffer: [3]u64 = undefined;
    testPlay(&core, 0, clip, .{ .priority = 5 });
    testPlay(&core, 1, clip, .{ .priority = 100 });
    testPlay(&core, 2, clip, .{ .priority = 100 });
    testPlay(&core, 3, clip, .{ .priority = 100 });
    try std.testing.expectEqualSlices(u64, &.{ 0, 2, 3 }, voiceHandles(&core, &buffer));
    testPlay(&core, 4, clip, .{ .priority = 100 });
    try std.testing.expectEqualSlices(u64, &.{ 0, 3, 4 }, voiceHandles(&core, &buffer));
}

test "without priorities a full pool and a copy limit steal the oldest, as before" {
    const allocator = std.testing.allocator;
    var core = try Core.init(allocator, .{ .voices = 3, .clips = 2 });
    defer core.deinit(allocator);
    const a = try testClip(&core, allocator, &.{.{ 0.1, 0.1 }}, .{ .max_voices = 2 });
    const b = try testClip(&core, allocator, &.{.{ 0.1, 0.1 }}, .{ .max_voices = 100 });
    var buffer: [3]u64 = undefined;
    testPlay(&core, 0, a, .{});
    testPlay(&core, 1, b, .{ .loop = true });
    testPlay(&core, 2, a, .{});
    // Copy limit of `a`: its oldest copy goes.
    testPlay(&core, 3, a, .{});
    try std.testing.expectEqualSlices(u64, &.{ 1, 2, 3 }, voiceHandles(&core, &buffer));
    // Pool limit: the oldest voice that is not a loop goes, and a loop is never taken.
    testPlay(&core, 4, b, .{});
    try std.testing.expectEqualSlices(u64, &.{ 1, 3, 4 }, voiceHandles(&core, &buffer));
}

test "a full pool of loops and urgent one-shots skips a less important play and leaves the loop alone" {
    const allocator = std.testing.allocator;
    var core = try Core.init(allocator, .{ .voices = 3, .clips = 2 });
    defer core.deinit(allocator);
    const bed = try testClip(&core, allocator, &.{.{ 0.1, 0.1 }}, .{});
    const clip = try testClip(&core, allocator, &.{.{ 0.1, 0.1 }}, .{ .max_voices = 100 });
    var buffer: [3]u64 = undefined;
    testPlay(&core, 0, bed, .{ .loop = true, .priority = 255 });
    testPlay(&core, 1, clip, .{ .priority = 0 });
    testPlay(&core, 2, clip, .{ .priority = 0 });
    // Only the two one-shots can give way and both are more important than 128.
    try std.testing.expect(core.play(.{
        .handle = @fromBackingInt(3),
        .clip = clip,
        .pitch = 1,
        .gain = Gain.init(1),
        .loop = false,
        .priority = 128,
    }));
    try std.testing.expectEqualSlices(u64, &.{ 0, 1, 2 }, voiceHandles(&core, &buffer));
}

test "a full pool never takes a matched loop for a copy limit, whatever its priority" {
    const allocator = std.testing.allocator;
    var core = try Core.init(allocator, .{ .voices = 3, .clips = 2 });
    defer core.deinit(allocator);
    const clip = try testClip(&core, allocator, &.{.{ 0.1, 0.1 }}, .{ .max_voices = 2 });
    const other = try testClip(&core, allocator, &.{.{ 0.1, 0.1 }}, .{ .max_voices = 8 });
    var buffer: [3]u64 = undefined;
    testPlay(&core, 0, clip, .{ .loop = true, .priority = 255 });
    testPlay(&core, 1, clip, .{ .priority = 50 });
    testPlay(&core, 2, other, .{ .priority = 10 });
    testPlay(&core, 3, clip, .{ .priority = 40 });
    try std.testing.expectEqualSlices(u64, &.{ 0, 2, 3 }, voiceHandles(&core, &buffer));
}

test "a copy limit gives up the least important copy and skips a less important play" {
    const allocator = std.testing.allocator;
    var core = try Core.init(allocator, .{ .voices = 8, .clips = 2 });
    defer core.deinit(allocator);
    const clip = try testClip(&core, allocator, &.{.{ 0.1, 0.1 }}, .{ .max_voices = 2 });
    const other = try testClip(&core, allocator, &.{.{ 0.1, 0.1 }}, .{ .max_voices = 2 });
    var buffer: [8]u64 = undefined;
    testPlay(&core, 0, clip, .{ .priority = 50 });
    testPlay(&core, 1, clip, .{ .priority = 20 });
    testPlay(&core, 2, other, .{ .priority = 250 });
    testPlay(&core, 3, clip, .{ .priority = 30 });
    try std.testing.expectEqualSlices(u64, &.{ 1, 2, 3 }, voiceHandles(&core, &buffer));
    // Less important than both copies of `clip`: skipped, although `other`'s voice is weaker.
    testPlay(&core, 4, clip, .{ .priority = 60 });
    try std.testing.expectEqualSlices(u64, &.{ 1, 2, 3 }, voiceHandles(&core, &buffer));
}

test "drop_new skips whatever the priorities, and a group limit counts its own plays" {
    const allocator = std.testing.allocator;
    var core = try Core.init(allocator, .{ .voices = 8, .clips = 2, .groups = 2 });
    defer core.deinit(allocator);
    const keep = try testClip(&core, allocator, &.{.{ 0.1, 0.1 }}, .{ .max_voices = 1, .at_limit = .drop_new });
    const clip = try testClip(&core, allocator, &.{.{ 0.1, 0.1 }}, .{ .max_voices = 8 });
    var buffer: [8]u64 = undefined;
    testPlay(&core, 0, keep, .{ .priority = 200 });
    testPlay(&core, 1, keep, .{ .priority = 0 });
    try std.testing.expectEqualSlices(u64, &.{0}, voiceHandles(&core, &buffer));

    const group: VoiceGroup = .{ .id = 1, .max_voices = 2, .at_limit = .steal_oldest };
    for ([_]struct { u64, u8 }{ .{ 10, 40 }, .{ 11, 90 }, .{ 12, 90 }, .{ 13, 200 } }) |play| {
        std.debug.assert(core.play(.{
            .handle = @fromBackingInt(play[0]),
            .clip = clip,
            .pitch = 1,
            .gain = Gain.init(1),
            .loop = false,
            .group = group,
            .priority = play[1],
        }));
    }
    // 12 replaced 11 (equal priority, older goes); 13 is less important than both and is skipped.
    try std.testing.expectEqualSlices(u64, &.{ 0, 10, 12 }, voiceHandles(&core, &buffer));
}

test "a stolen voice fades out over 3 ms while the new one fades in" {
    const allocator = std.testing.allocator;
    var core = try Core.init(allocator, .{ .voices = 1, .clips = 2 });
    defer core.deinit(allocator);
    const input: [fade_frames * 3]Frame = @splat(.{ 0.5, 0.5 });
    const quiet = try testClip(&core, allocator, &input, .{ .priority = 200 });
    const loud = try testClip(&core, allocator, &(constFrames(fade_frames * 3, .{ 0.25, 0.25 })), .{ .priority = 10 });
    testPlay(&core, 0, quiet, .{});
    var warm: [4]Frame = undefined;
    core.mix(&warm);
    testPlay(&core, 1, loud, .{});
    var output: [fade_frames + 1]Frame = undefined;
    core.mix(&output);
    // The old voice's gain carries on into the tail, so the sum starts near 0.5 and has no step.
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), output[0][0], 1e-3);
    for (output[0 .. output.len - 1], output[1..]) |a, b| try std.testing.expect(@abs(a[0] - b[0]) < 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), output[fade_frames][0], 1e-3);
}

test "play takes the clip's priority unless the play sets one" {
    var mixer = try Mixer.initHeadless(std.testing.allocator, .{ .clips = 2, .voices = 4 });
    defer mixer.deinitHeadless();
    const frames: [64]Frame = @splat(.{ 0.1, 0.1 });
    const bytes = std.mem.sliceAsBytes(&frames);
    const spec_: sdl.SDL_AudioSpec = .{ .format = sdl.SDL_AUDIO_F32, .channels = 2, .freq = sample_rate };
    const plain = try mixer.loadPcm(spec_, bytes, .{});
    const urgent = try mixer.loadPcm(spec_, bytes, .{ .priority = 3 });
    _ = try mixer.play(plain, .{});
    _ = try mixer.play(urgent, .{});
    _ = try mixer.play(urgent, .{ .priority = 77 });
    mixer.drainForTests();
    const live = mixer.core.voices.items;
    try std.testing.expectEqual(default_priority, live[0].priority);
    try std.testing.expectEqual(@as(u8, 3), live[1].priority);
    try std.testing.expectEqual(@as(u8, 77), live[2].priority);
}

test "stealing and skipping by priority allocate nothing" {
    var counting = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var mixer = try Mixer.initHeadless(counting.allocator(), .{ .clips = 1, .voices = 4 });
    defer mixer.deinitHeadless();
    const frames: [4800]Frame = @splat(.{ 0.1, 0.1 });
    const spec_: sdl.SDL_AudioSpec = .{ .format = sdl.SDL_AUDIO_F32, .channels = 2, .freq = sample_rate };
    const clip = try mixer.loadPcm(spec_, std.mem.sliceAsBytes(&frames), .{ .max_voices = 100 });
    const before = counting.allocations;
    var out: [512]Frame = undefined;
    var stole = false;
    var skipped = false;
    for (0..64) |i| {
        _ = try mixer.play(clip, .{ .priority = @intCast((i * 37) % 256) });
        const live = mixer.core.voices.items.len;
        const newest = if (live > 0) @backingInt(mixer.core.voices.items[live - 1].handle) else 0;
        mixer.drainForTests();
        const items = mixer.core.voices.items;
        const started = items.len > 0 and @backingInt(items[items.len - 1].handle) != newest;
        // A full pool that did not start the play skipped it; one that started it while full gave a voice up.
        if (live == 4) {
            if (started) stole = true else skipped = true;
        }
        if (i % 8 == 0) mixer.renderOffline(&out);
    }
    try std.testing.expect(stole and skipped);
    mixer.drainForTests();
    mixer.renderOffline(&out);
    try std.testing.expectEqual(before, counting.allocations);
    try std.testing.expectEqual(@as(usize, 0), mixer.droppedCommands());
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

test "stop_from stops the voices started at or after a handle and leaves the older ones" {
    const allocator = std.testing.allocator;
    var core = try Core.init(allocator, .{ .voices = 4, .clips = 1 });
    defer core.deinit(allocator);
    const input: [64]Frame = @splat(.{ 0.25, -0.25 });
    const clip = try testClip(&core, allocator, &input, .{ .max_voices = 4 });
    for (0..4) |h| testPlay(&core, h, clip, .{ .loop = true });
    _ = core.apply(.{ .stop_from = @fromBackingInt(2) }, 1);
    try std.testing.expectEqual(@as(usize, 2), core.voices.items.len);
    try std.testing.expectEqual(@as(u64, 0), @backingInt(core.voices.items[0].handle));
    try std.testing.expectEqual(@as(u64, 1), @backingInt(core.voices.items[1].handle));
}

test "pan: hard left and hard right put sqrt(2) times the centre level on the near side and silence on the far side" {
    const allocator = std.testing.allocator;
    var core = try Core.init(allocator, .{ .voices = 1, .clips = 1 });
    defer core.deinit(allocator);
    const clip = try testClip(&core, allocator, &constFrames(4, .{ 0.25, 0.25 }), .{});
    var out: [8]Frame = undefined;
    const level: f32 = 0.25 * std.math.sqrt2;

    testPlay(&core, 0, clip, .{ .pan = -1 });
    core.mix(&out);
    for (out[0..4]) |f| {
        try std.testing.expectEqual(@as(f32, 0), f[1]);
        try std.testing.expectApproxEqAbs(level, f[0], 1e-6);
    }
    testPlay(&core, 1, clip, .{ .pan = 1 });
    core.mix(&out);
    for (out[0..4]) |f| {
        try std.testing.expectEqual(@as(f32, 0), f[0]);
        try std.testing.expectApproxEqAbs(level, f[1], 1e-6);
    }
    testPlay(&core, 2, clip, .{ .pan = 0 });
    core.mix(&out);
    for (out[0..4]) |f| try std.testing.expectEqual(Frame{ 0.25, 0.25 }, f);
}

test "pan: constant power across a sweep for a mono-source clip, and a stereo clip pans as a balance" {
    const allocator = std.testing.allocator;
    var core = try Core.init(allocator, .{ .voices = 1, .clips = 2 });
    defer core.deinit(allocator);
    const mono = try testClip(&core, allocator, &constFrames(4, .{ 0.3, 0.3 }), .{});
    const stereo = try testClip(&core, allocator, &constFrames(4, .{ 0.5, -0.25 }), .{});
    var out: [8]Frame = undefined;
    var k: i32 = -40;
    while (k <= 40) : (k += 1) {
        const pan = @as(f32, @floatFromInt(k)) / 40;
        testPlay(&core, 0, mono, .{ .pan = pan });
        core.mix(&out);
        for (out[0..4]) |f| try std.testing.expectApproxEqAbs(@as(f32, 2 * 0.3 * 0.3), f[0] * f[0] + f[1] * f[1], 1e-5);
        const g = panGains(pan);
        testPlay(&core, 1, stereo, .{ .pan = pan });
        core.mix(&out);
        for (out[0..4]) |f| {
            try std.testing.expectApproxEqAbs(0.5 * g[0], f[0], 1e-6);
            try std.testing.expectApproxEqAbs(-0.25 * g[1], f[1], 1e-6);
        }
    }
}

test "pan: a non-finite pan is InvalidVoice in play and setVoice, a finite out-of-range one is clamped" {
    const allocator = std.testing.allocator;
    var mixer = try Mixer.initHeadless(allocator, .{ .voices = 2, .clips = 1 });
    defer mixer.deinitHeadless();
    const clip = try testClip(&mixer.core, allocator, &constFrames(4096, .{ 0.25, 0.25 }), .{});
    const bad = [_]f32{ std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32) };
    for (bad) |pan| try std.testing.expectError(error.InvalidVoice, mixer.play(clip, .{ .pan = pan }));
    try std.testing.expectEqual(@as(usize, 0), mixer.commands.write.load(.monotonic));

    const handle = (try mixer.play(clip, .{ .pan = -7, .loop = true })).?;
    var out: [600]Frame = undefined;
    mixer.renderOffline(out[0..4]);
    for (out[0..4]) |f| {
        try std.testing.expectEqual(@as(f32, 0), f[1]);
        try std.testing.expectApproxEqAbs(0.25 * std.math.sqrt2, f[0], 1e-6);
    }
    const queued = mixer.commands.write.load(.monotonic);
    for (bad) |pan| try std.testing.expectError(error.InvalidVoice, mixer.setVoice(handle, .{ .pan = pan }));
    try std.testing.expectEqual(queued, mixer.commands.write.load(.monotonic));
    // The refused calls changed nothing: still hard left. And +7 clamps to hard right.
    mixer.renderOffline(out[0..4]);
    try std.testing.expectEqual(@as(f32, 0), out[3][1]);
    _ = try mixer.setVoice(handle, .{ .pan = 7 });
    mixer.renderOffline(&out);
    try std.testing.expectEqual(@as(f32, 0), out[599][0]);
    try std.testing.expectApproxEqAbs(0.25 * std.math.sqrt2, out[599][1], 1e-6);
}

test "pan: a setVoice that leaves a field out keeps it (volume, pitch and pan are independent)" {
    const allocator = std.testing.allocator;
    var mixer = try Mixer.initHeadless(allocator, .{ .voices = 1, .clips = 1 });
    defer mixer.deinitHeadless();
    const clip = try testClip(&mixer.core, allocator, &constFrames(4096, .{ 0.5, 0.5 }), .{});
    const handle = (try mixer.play(clip, .{ .volume = 0.3, .pitch = 1.2, .loop = true })).?;
    var out: [600]Frame = undefined;
    mixer.renderOffline(out[0..8]);
    _ = try mixer.setVoice(handle, .{ .pan = -1 });
    mixer.renderOffline(&out);
    const voice = mixer.core.voices.items[0];
    try std.testing.expectEqual(@as(f32, 1.2), voice.pitch);
    try std.testing.expectEqual(@as(f32, 0.3), voice.gain.target);
    try std.testing.expectEqual(@as(f32, 0), out[599][1]);
    try std.testing.expectApproxEqAbs(0.5 * 0.3 * std.math.sqrt2, out[599][0], 1e-6);

    _ = try mixer.setVoice(handle, .{ .volume = 0.6 });
    mixer.renderOffline(&out);
    const next = mixer.core.voices.items[0];
    try std.testing.expectEqual(@as(f32, 1.2), next.pitch);
    try std.testing.expectEqual(@as(f32, -1), next.pan.target);
    try std.testing.expectApproxEqAbs(0.5 * 0.6 * std.math.sqrt2, out[599][0], 1e-6);

    _ = try mixer.setVoice(handle, .{ .pitch = 0.9 });
    mixer.renderOffline(&out);
    try std.testing.expectEqual(@as(f32, 0.9), mixer.core.voices.items[0].pitch);
    try std.testing.expectEqual(@as(f32, 0.6), mixer.core.voices.items[0].gain.target);
    try std.testing.expectEqual(@as(f32, -1), mixer.core.voices.items[0].pan.target);
    // Present values are still validated; a refused call leaves the voice alone.
    try std.testing.expectError(error.InvalidVoice, mixer.setVoice(handle, .{ .pitch = 0 }));
    try std.testing.expectError(error.InvalidVoice, mixer.setVoice(handle, .{ .volume = std.math.nan(f32) }));
}

test "pan: a voice panned to 0.5 and recentred is bit-identical to an unpanned twin after the ramp, across a clip reload" {
    const allocator = std.testing.allocator;
    var frames: [3000]Frame = undefined;
    for (&frames, 0..) |*f, i| {
        const t: f32 = @floatFromInt(i);
        f.* = .{ 0.3 * @sin(t * 0.05), 0.2 * @sin(t * 0.031) };
    }
    var replacement: [2500]Frame = undefined;
    for (&replacement, 0..) |*f, i| {
        const t: f32 = @floatFromInt(i);
        f.* = .{ 0.25 * @sin(t * 0.07), 0.25 * @cos(t * 0.02) };
    }
    var twins: [2]Mixer = undefined;
    var handles: [2]VoiceHandle = undefined;
    for (&twins, &handles) |*mixer, *handle| {
        mixer.* = try Mixer.initHeadless(allocator, .{ .voices = 2, .clips = 1 });
        const clip = try testClip(&mixer.core, allocator, &frames, .{});
        handle.* = (try mixer.play(clip, .{ .volume = 0.8, .pitch = 1.1, .loop = true })).?;
    }
    defer for (&twins) |*mixer| mixer.deinitHeadless();
    var out: [2][700]Frame = undefined;
    for (&twins, &out) |*mixer, *o| mixer.renderOffline(o[0..100]);
    _ = try twins[0].setVoice(handles[0], .{ .pan = 0.5 });
    for (&twins, &out) |*mixer, *o| mixer.renderOffline(o[0..60]);
    try std.testing.expect(!std.mem.eql(u8, std.mem.sliceAsBytes(out[0][0..60]), std.mem.sliceAsBytes(out[1][0..60])));
    _ = try twins[0].setVoice(handles[0], .{ .pan = 0 });
    for (&twins, &out) |*mixer, *o| mixer.renderOffline(o[0..400]);
    try std.testing.expect(!twins[0].core.voices.items[0].panned());
    for (&twins) |*mixer| try std.testing.expect(try mixer.reloadPcm(@fromBackingInt(0), spec, std.mem.sliceAsBytes(&replacement)));
    for (&twins, &out) |*mixer, *o| mixer.renderOffline(o[0..700]);
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(&out[1]), std.mem.sliceAsBytes(&out[0]));
}

test "pan: a setVoice pan change ramps over 3 ms with a bounded step, and a settled centre leaves the panned path" {
    const allocator = std.testing.allocator;
    var mixer = try Mixer.initHeadless(allocator, .{ .voices = 1, .clips = 1 });
    defer mixer.deinitHeadless();
    const clip = try testClip(&mixer.core, allocator, &constFrames(4096, .{ 0.25, 0.25 }), .{});
    const handle = (try mixer.play(clip, .{ .pan = -1, .loop = true })).?;
    var out: [600]Frame = undefined;
    mixer.renderOffline(out[0..100]);
    try std.testing.expectEqual(@as(f32, 0), out[99][1]);
    _ = try mixer.setVoice(handle, .{ .pan = 1 });
    mixer.renderOffline(&out);
    var worst: f32 = 0;
    var steps: usize = 0;
    var prev: Frame = .{ 0.25 * std.math.sqrt2, 0 };
    for (out) |f| {
        const step = @max(@abs(f[0] - prev[0]), @abs(f[1] - prev[1]));
        worst = @max(worst, step);
        if (step > 1e-6) steps += 1;
        prev = f;
    }
    // A jump would be 0.35; the ramp moves at most about 0.25 * sqrt(2) * (pi / 2) / 144 per sample.
    try std.testing.expect(worst < 0.005);
    try std.testing.expect(steps >= fade_frames - 2 and steps <= fade_frames + 2);
    try std.testing.expectApproxEqAbs(@as(f32, 0), out[599][0], 1e-6);
    try std.testing.expectApproxEqAbs(0.25 * std.math.sqrt2, out[599][1], 1e-6);

    _ = try mixer.setVoice(handle, .{ .pan = 0 });
    mixer.renderOffline(&out);
    try std.testing.expectEqual(Frame{ 0.25, 0.25 }, out[599]);
    try std.testing.expect(!mixer.core.voices.items[0].panned());
}

test "pan: setVoice without a pan keeps the voice's pan, and a pan ramp in flight carries on" {
    const allocator = std.testing.allocator;
    var mixer = try Mixer.initHeadless(allocator, .{ .voices = 2, .clips = 1 });
    defer mixer.deinitHeadless();
    const clip = try testClip(&mixer.core, allocator, &constFrames(4096, .{ 0.25, 0.25 }), .{});
    const near = 0.25 * std.math.sqrt2;
    var out: [600]Frame = undefined;

    const left = (try mixer.play(clip, .{ .pan = -1, .loop = true })).?;
    mixer.renderOffline(out[0..100]);
    _ = try mixer.setVoice(left, .{ .volume = 0.5 });
    mixer.renderOffline(&out);
    try std.testing.expectEqual(@as(f32, 0), out[599][1]);
    try std.testing.expectApproxEqAbs(near * 0.5, out[599][0], 1e-6);
    _ = try mixer.setVoice(left, .{ .volume = 0.5, .pitch = 1.5 });
    mixer.renderOffline(&out);
    try std.testing.expectEqual(@as(f32, 0), out[599][1]);

    // A volume change in the middle of a pan ramp does not stop or restart it.
    _ = try mixer.setVoice(left, .{ .pan = 1 });
    mixer.renderOffline(out[0..40]);
    try std.testing.expect(out[39][1] > 0 and out[39][0] > 0);
    _ = try mixer.setVoice(left, .{ .volume = 1 });
    mixer.renderOffline(&out);
    try std.testing.expectEqual(@as(f32, 0), out[599][0]);
    try std.testing.expectApproxEqAbs(near, out[599][1], 1e-6);

    // Before its first mix a voice takes the pan at once; a later null leaves it.
    var fresh = try Mixer.initHeadless(allocator, .{ .voices = 1, .clips = 1 });
    defer fresh.deinitHeadless();
    const other = try testClip(&fresh.core, allocator, &constFrames(64, .{ 0.25, 0.25 }), .{});
    const handle = (try fresh.play(other, .{ .pan = 0 })).?;
    _ = try fresh.setVoice(handle, .{ .pan = -1 });
    _ = try fresh.setVoice(handle, .{ .volume = 0.5 });
    fresh.renderOffline(out[0..8]);
    for (out[0..8]) |f| {
        try std.testing.expectEqual(@as(f32, 0), f[1]);
        try std.testing.expectApproxEqAbs(near * 0.5, f[0], 1e-6);
    }
}

test "pan: a stolen or stopped panned voice's tail keeps its pan" {
    const allocator = std.testing.allocator;
    var core = try Core.init(allocator, .{ .voices = 2, .clips = 1 });
    defer core.deinit(allocator);
    const clip = try testClip(&core, allocator, &constFrames(4096, .{ 0.25, 0.25 }), .{ .max_voices = 1 });
    var out: [fade_frames + 8]Frame = undefined;

    testPlay(&core, 0, clip, .{ .pan = -1, .loop = true });
    core.mix(out[0..16]);
    // The hard-right replacement has no left channel, so the left is the stolen voice's tail alone, and it is all left.
    testPlay(&core, 1, clip, .{ .pan = 1, .loop = true });
    core.mix(&out);
    try std.testing.expectApproxEqAbs(0.25 * std.math.sqrt2, out[0][0], 1e-6);
    try std.testing.expectEqual(@as(f32, 0), out[0][1]);
    for (out[1 .. fade_frames - 1]) |f| try std.testing.expect(f[0] > 0 and f[1] > 0);
    for (out[1 .. fade_frames - 1], out[2..fade_frames]) |a, b| try std.testing.expect(b[0] < a[0] and b[1] > a[1]);
    try std.testing.expectEqual(@as(f32, 0), out[fade_frames][0]);

    // `stop` fades a panned voice into the tail too.
    var stopper = try Core.init(allocator, .{ .voices = 1, .clips = 1 });
    defer stopper.deinit(allocator);
    const loud = try testClip(&stopper, allocator, &constFrames(4096, .{ 0.25, 0.25 }), .{});
    testPlay(&stopper, 0, loud, .{ .pan = 1, .loop = true });
    stopper.mix(out[0..16]);
    _ = stopper.apply(.{ .stop = @fromBackingInt(0) }, 1);
    stopper.mix(&out);
    for (out[0 .. fade_frames - 1]) |f| try std.testing.expectEqual(@as(f32, 0), f[0]);
    try std.testing.expect(out[1][1] > 0);
}

test "pan: a panned voice on a routed bus keeps its pan through the submix" {
    const allocator = std.testing.allocator;
    var core = try Core.init(allocator, .{ .voices = 1, .clips = 1, .insert_buses = 1 });
    defer core.deinit(allocator);
    const clip = try testClip(&core, allocator, &constFrames(64, .{ 0.25, 0.25 }), .{});
    core.routing[0].routed = true;
    var out: [8]Frame = undefined;
    testPlay(&core, 0, clip, .{ .pan = -1 });
    core.mix(&out);
    core.finishRouted(&out);
    for (out[0..4]) |f| {
        try std.testing.expectEqual(@as(f32, 0), f[1]);
        try std.testing.expect(f[0] > 0.35);
    }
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

        fn drainAudioZones() usize {
            const frame = profiler.collect(0, profiler.nowNs());
            var zones: usize = 0;
            for (frame.slice()) |record| {
                if (std.mem.eql(u8, profiler.threadName(record.thread), "audio")) zones += 1;
            }
            return zones;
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
    defer if (@import("host_options").profiler) profiler.deinitMain();
    defer mixer.core.deinit(allocator);
    mixer.core.profile = .init();
    if (@import("host_options").profiler) profiler.prepareMain();
    var drained_audio_zones: usize = 0;
    var stress: Stress = .{ .mixer = &mixer };
    const consumer = try std.Thread.spawn(.{}, Stress.consume, .{&stress});
    {
        defer consumer.join();
        defer stress.done.store(true, .release);
        for (0..clip_capacity - 1) |i| {
            if (@import("host_options").profiler) drained_audio_zones += Stress.drainAudioZones();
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
        if (@import("host_options").profiler) {
            for (0..10_000) |_| {
                if (drained_audio_zones != 0) break;
                std.Thread.yield() catch {};
                drained_audio_zones += Stress.drainAudioZones();
            }
            try std.testing.expect(drained_audio_zones > 0);
        }
    }
    try std.testing.expect(stress.saw_final);
    try std.testing.expect(stress.chunks >= 2);
    try std.testing.expectEqual(@as(usize, clip_capacity), mixer.clipCount());
    // The producer allocates one buffer per published clip after the five pool allocations (clips, their reload
    // generations, voice groups, streams, buses).
    try std.testing.expectEqual(@as(usize, clip_capacity + 5), counting.allocations);
}

test "threaded callback pans voices while the producer changes pan through setVoice" {
    const Stress = struct {
        mixer: *Mixer,
        done: std.atomic.Value(bool) = .init(false),
        saw_final: std.atomic.Value(bool) = .init(false),

        fn write(self: *@This(), frames: []const Frame) bool {
            for (frames) |frame| {
                std.debug.assert(std.math.isFinite(frame[0]) and std.math.isFinite(frame[1]));
                std.debug.assert(@abs(frame[0]) <= 1 and @abs(frame[1]) <= 1);
                if (frame[0] == 0 and @abs(frame[1] - 0.25 * std.math.sqrt2) < 1e-4) self.saw_final.store(true, .release);
            }
            return true;
        }

        fn consume(self: *@This()) void {
            while (!self.done.load(.acquire)) self.mixer.render(32, self, write);
            self.mixer.render(fade_frames + chunk_frames + 1, self, write);
        }
    };

    var mixer: Mixer = .{
        .allocator = std.testing.allocator,
        .core = try Core.init(std.testing.allocator, .{ .voices = 8, .clips = 2 }),
        .stream = undefined,
    };
    defer mixer.core.deinit(std.testing.allocator);
    var stress: Stress = .{ .mixer = &mixer };
    const clip = try testClip(&mixer.core, std.testing.allocator, &.{.{ 0.0625, 0.0625 }}, .{});
    const consumer = try std.Thread.spawn(.{}, Stress.consume, .{&stress});
    {
        defer consumer.join();
        defer stress.done.store(true, .release);
        for (0..20_000) |i| {
            const handle = (try mixer.play(clip, .{ .loop = true, .pan = -1 })) orelse continue;
            for (0..8) |k| {
                const pan = @as(f32, @floatFromInt((i + k * 5) % 21)) / 10 - 1;
                _ = try mixer.setVoice(handle, .{ .pan = pan });
                // A non-finite pan is refused before it is queued.
                if (k == 7) try std.testing.expectError(error.InvalidVoice, mixer.setVoice(handle, .{ .pan = std.math.nan(f32) }));
            }
            _ = mixer.stop(handle);
        }
        const final = try testClip(&mixer.core, std.testing.allocator, &.{.{ 0.25, 0.25 }}, .{});
        while (!mixer.stopAll()) std.atomic.spinLoopHint();
        const handle = while (true) {
            if (try mixer.play(final, .{ .loop = true, .pan = -1 })) |h| break h;
            std.atomic.spinLoopHint();
        };
        while (!(try mixer.setVoice(handle, .{ .pan = 1 }))) std.atomic.spinLoopHint();
        // The panned final voice is audible once the callback has applied its commands. A deadline, not a spin count:
        // under load the consumer thread can wait a long time for a core.
        const deadline = sdl.SDL_GetTicks() + 20_000;
        while (!stress.saw_final.load(.acquire) and sdl.SDL_GetTicks() < deadline) std.Thread.yield() catch {};
    }
    try std.testing.expect(stress.saw_final.load(.acquire));
}

test "threaded callback swaps clips while the producer reloads and reclaims them" {
    const Stress = struct {
        mixer: *Mixer,
        done: std.atomic.Value(bool) = .init(false),
        bad: bool = false,

        fn write(self: *@This(), frames: []const Frame) bool {
            // Every frame is a constant level from one of the clips (or a fade between two): never garbage.
            for (frames) |frame| if (!(frame[0] >= 0 and frame[0] <= 1)) {
                self.bad = true;
            };
            return true;
        }

        fn consume(self: *@This()) void {
            while (!self.done.load(.acquire)) self.mixer.render(64, self, write);
            self.mixer.render(fade_frames + chunk_frames + 1, self, write);
        }
    };
    const allocator = std.testing.allocator;
    var mixer = try headlessMixer(allocator, .{ .voices = 4, .clips = 1 });
    defer headlessDeinit(&mixer);
    const first = try allocator.alloc(Frame, 4000);
    @memset(first, .{ 0.1, 0.1 });
    const clip = mixer.core.publishClip(.{ .frames = first, .options = .{ .max_voices = 4 } });
    var stress: Stress = .{ .mixer = &mixer };
    const consumer = try std.Thread.spawn(.{}, Stress.consume, .{&stress});
    {
        defer consumer.join();
        defer stress.done.store(true, .release);
        _ = (try mixer.play(clip, .{ .loop = true })).?;
        var queued: u32 = 0;
        for (0..300) |i| {
            const len: usize = if (i % 3 == 0) 10 else 100 + (i * 37) % 6000;
            const frames = try allocator.alloc(Frame, len);
            @memset(frames, .{ @as(f32, @floatFromInt(i % 10)) / 10, 0 });
            // A full ring makes `replaceClip` free the frames and return false, so wait for room first instead of
            // retrying with freed frames: under load the consumer can fall behind until the ring fills. Only this
            // thread pushes, so the room stays.
            while (!mixer.commandsHaveRoom()) std.atomic.spinLoopHint();
            try std.testing.expect(try mixer.replaceClip(clip, frames));
            queued += 1;
            _ = mixer.reclaimClips();
            if (i % 50 == 0) _ = try mixer.play(clip, .{});
        }
        while (mixer.swaps.items.len != 0) {
            _ = mixer.reclaimClips();
            std.atomic.spinLoopHint();
        }
        try std.testing.expectEqual(queued, mixer.clipGeneration(clip));
    }
    try std.testing.expect(!stress.bad);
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

fn offlineRun(allocator: Allocator, resumed: bool) !u64 {
    const mixer = try Mixer.init(allocator, .{ .voices = 2, .clips = 1 });
    defer mixer.deinit();
    try std.testing.expect(mixer.offline);
    try std.testing.expectEqual(mixer, primaryMixer().?);
    const pcm: [441]f32 = @splat(0.25);
    const clip = try mixer.loadPcm(.{ .format = sdl.SDL_AUDIO_F32, .channels = 1, .freq = 44_100 }, std.mem.asBytes(&pcm), .{});
    _ = try mixer.play(clip, .{ .loop = true });
    if (resumed) try mixer.@"resume"();
    var probe: AudioProbe = .{};
    try std.testing.expect(sdl.SDL_SetAudioPostmixCallback(sdl.SDL_GetAudioStreamDevice(mixer.stream), AudioProbe.postmix, &probe));
    var hasher: std.hash.Wyhash = .init(0);
    var output: [800]Frame = undefined;
    for (0..4) |_| {
        mixer.renderOffline(&output);
        hasher.update(std.mem.sliceAsBytes(&output));
    }
    // The wall clock plays no part: even a resumed mixer is not on the device while offline.
    sdl.SDL_Delay(30);
    try std.testing.expectEqual(@as(u32, 0), probe.callbacks.load(.acquire));
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), output[output.len - 1][0], 0.001);
    return hasher.final();
}

test "offline mode keeps the device paused and mixes the same samples on every run" {
    const testing = std.testing;
    sdl.SDL_SetMainReady();
    try testing.expect(sdl.SDL_SetHintWithPriority(sdl.SDL_HINT_AUDIO_DRIVER, "dummy", sdl.SDL_HINT_OVERRIDE));
    defer sdl.SDL_Quit();
    try requestOffline(true);
    defer requestOffline(false) catch {};
    const first = try offlineRun(testing.allocator, true);
    try testing.expectEqual(first, try offlineRun(testing.allocator, false));
    try testing.expect(primaryMixer() == null);

    // Leaving offline mode starts a device the game had resumed.
    const mixer = try Mixer.init(testing.allocator, .{ .voices = 1, .clips = 1 });
    defer mixer.deinit();
    var probe: AudioProbe = .{};
    try testing.expect(sdl.SDL_SetAudioPostmixCallback(sdl.SDL_GetAudioStreamDevice(mixer.stream), AudioProbe.postmix, &probe));
    try mixer.@"resume"();
    try requestOffline(false);
    try probe.wait(2);
}

test "a mixer opened during a capture stays live, and the primary mixer leaves offline mode on stop" {
    const testing = std.testing;
    sdl.SDL_SetMainReady();
    try testing.expect(sdl.SDL_SetHintWithPriority(sdl.SDL_HINT_AUDIO_DRIVER, "dummy", sdl.SDL_HINT_OVERRIDE));
    defer sdl.SDL_Quit();
    const first = try Mixer.init(testing.allocator, .{ .voices = 1, .clips = 1 });
    defer first.deinit();
    try first.@"resume"();
    try requestOffline(true);
    defer requestOffline(false) catch {};
    try testing.expect(first.offline);
    const second = try Mixer.init(testing.allocator, .{ .voices = 1, .clips = 1 });
    defer second.deinit();
    try testing.expect(!second.offline and primaryMixer().? == first);
    var probe: AudioProbe = .{};
    try testing.expect(sdl.SDL_SetAudioPostmixCallback(sdl.SDL_GetAudioStreamDevice(second.stream), AudioProbe.postmix, &probe));
    try second.@"resume"();
    try probe.wait(2);
    try requestOffline(false);
    try testing.expect(!first.offline and !second.offline);
    try testing.expect(sdl.SDL_AudioStreamDevicePaused(second.stream) == false);
    // A mixer opened after the stop is not offline either.
    const third = try Mixer.init(testing.allocator, .{ .voices = 1, .clips = 1 });
    defer third.deinit();
    try testing.expect(!third.offline);
}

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

// Ogg decoding and streams ----------------------------------------------------------------------------------------

const fixtures = @import("audio_fixtures");

fn decodeAll(allocator: Allocator, bytes: []const u8) ![]Frame {
    var opened = try ogg.openCapped(allocator, bytes);
    defer opened.close(allocator);
    const frames = try allocator.alloc(Frame, opened.decoder.frames);
    errdefer allocator.free(frames);
    var done: usize = 0;
    while (done < frames.len) {
        const got = opened.decoder.read(frames[done..@min(frames.len, done + 1000)]);
        if (got == 0) return error.AudioOgg;
        done += got;
    }
    return frames;
}

// Rewrites every page checksum after a test edited the bytes, so the edit reaches the decoder instead of the page check.
fn fixChecksums(bytes: []u8) void {
    var pos: usize = 0;
    while (pos + 27 <= bytes.len and std.mem.eql(u8, bytes[pos..][0..4], "OggS")) {
        const segments: usize = bytes[pos + 26];
        if (pos + 27 + segments > bytes.len) return;
        var page: usize = 27 + segments;
        for (bytes[pos + 27 ..][0..segments]) |size| page += size;
        if (pos + page > bytes.len) return;
        std.mem.writeInt(u32, bytes[pos + 22 ..][0..4], ogg.pageCrc(bytes[pos..][0..page]), .little);
        pos += page;
    }
}

const ToneFit = struct { amplitude: f64, residual: f64 };

// Least-squares fit of one sinusoid of known frequency to a channel over [from, to). The encoder delays the signal by
// an unspecified amount, so the phase is fitted rather than assumed; the residual is the codec and resampler error.
fn fitTone(frames: []const Frame, channel: usize, frequency: f64, rate: f64, from: usize, to: usize) ToneFit {
    var ss: f64 = 0;
    var cc: f64 = 0;
    var sc: f64 = 0;
    var ys: f64 = 0;
    var yc: f64 = 0;
    for (frames[from..to], from..) |frame, i| {
        const angle = 2 * std.math.pi * frequency * @as(f64, @floatFromInt(i)) / rate;
        const sin = @sin(angle);
        const cos = @cos(angle);
        ss += sin * sin;
        cc += cos * cos;
        sc += sin * cos;
        ys += frame[channel] * sin;
        yc += frame[channel] * cos;
    }
    const det = ss * cc - sc * sc;
    const a = (ys * cc - yc * sc) / det;
    const b = (yc * ss - ys * sc) / det;
    var worst: f64 = 0;
    for (frames[from..to], from..) |frame, i| {
        const angle = 2 * std.math.pi * frequency * @as(f64, @floatFromInt(i)) / rate;
        worst = @max(worst, @abs(frame[channel] - (a * @sin(angle) + b * @cos(angle))));
    }
    return .{ .amplitude = @sqrt(a * a + b * b), .residual = worst };
}

fn expectTone(frames: []const Frame, channel: usize, frequency: f64, rate: f64, tolerance: f64) !void {
    const fit = fitTone(frames, channel, frequency, rate, 1000, frames.len - 1000);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), fit.amplitude, 0.01);
    try std.testing.expect(fit.residual < tolerance);
}

fn testCore(streams: usize) !Core {
    return Core.init(std.testing.allocator, .{ .voices = 2, .clips = 1, .buses = 2, .streams = streams });
}

fn mixAll(core: *Core, output: []Frame) void {
    var done: usize = 0;
    var step: usize = 1000;
    while (done < output.len) : (step = if (step == 1000) 777 else 1000) {
        const n = @min(step, output.len - done);
        core.mix(output[done..][0..n]);
        done += n;
    }
}

fn maxDiff(a: []const Frame, b: []const Frame) f32 {
    var worst: f32 = 0;
    for (a, b) |x, y| worst = @max(worst, @abs(x[0] - y[0]), @abs(x[1] - y[1]));
    return worst;
}

fn startStream(core: *Core, id: StreamId) void {
    const ref = core.streamRef(id) catch unreachable;
    std.debug.assert(core.apply(.{ .stream_start = .{ .ref = ref, .frames = 0 } }, 0));
}

test "ogg decodes the fixtures to their tones" {
    const allocator = std.testing.allocator;
    const mono = try decodeAll(allocator, fixtures.mono48);
    defer allocator.free(mono);
    try std.testing.expectEqual(@as(usize, 24_000), mono.len);
    for (mono) |frame| try std.testing.expectEqual(frame[0], frame[1]);
    try expectTone(mono, 0, 440, 48_000, 0.02);

    var opened = try ogg.openCapped(allocator, fixtures.stereo44);
    defer opened.close(allocator);
    try std.testing.expectEqual(@as(u32, 44_100), opened.decoder.rate);
    try std.testing.expectEqual(@as(u8, 2), opened.decoder.channels);
    try std.testing.expectEqual(@as(u32, 22_050), opened.decoder.frames);
    var stereo: [22_050]Frame = undefined;
    try std.testing.expectEqual(@as(usize, 22_050), opened.decoder.read(&stereo));
    try std.testing.expectEqual(@as(usize, 0), opened.decoder.read(&stereo));
    try expectTone(&stereo, 0, 440, 44_100, 0.02);
    try expectTone(&stereo, 1, 660, 44_100, 0.02);
}

test "ogg arena sizing is exact enough to open and decode, and smaller arenas fail cleanly" {
    const allocator = std.testing.allocator;
    for ([_][]const u8{ fixtures.mono48, fixtures.stereo44 }) |bytes| {
        var opened = try ogg.openSized(allocator, bytes);
        defer opened.close(allocator);
        try std.testing.expect(opened.arena.len < ogg.max_decoder_bytes / 2);
        var buffer: [4096]Frame = undefined;
        var total: usize = 0;
        while (true) {
            const got = opened.decoder.read(&buffer);
            if (got == 0) break;
            total += got;
        }
        try std.testing.expectEqual(@as(usize, opened.decoder.frames), total);

        const small = try allocator.alignedAlloc(u8, .@"16", 1024);
        defer allocator.free(small);
        try std.testing.expectError(error.OggTooComplex, ogg.Decoder.open(small, bytes));
    }
}

test "corrupt ogg input is an error or decodes, never undefined behaviour" {
    const allocator = std.testing.allocator;
    const good = fixtures.stereo44;
    try std.testing.expectError(error.AudioOgg, ogg.openCapped(allocator, ""));
    try std.testing.expectError(error.AudioOgg, ogg.openCapped(allocator, "OggS not really a stream at all......"));
    try std.testing.expectError(error.AudioOgg, ogg.openCapped(allocator, &@as([100]u8, @splat(0xff))));
    // Every proper prefix is a truncated file: the last page is missing or cut short.
    var cut: usize = 0;
    while (cut < good.len) : (cut += if (cut < 300) 1 else 37) {
        try std.testing.expectError(error.AudioOgg, ogg.openCapped(allocator, good[0..cut]));
    }
    // Trailing bytes break the page tiling.
    const padded = try allocator.alloc(u8, good.len + 1);
    defer allocator.free(padded);
    @memcpy(padded[0..good.len], good);
    padded[good.len] = 0;
    try std.testing.expectError(error.AudioOgg, ogg.openCapped(allocator, padded));

    // Random single-byte corruption anywhere: each file either fails to open or decodes to finite, bounded samples.
    const copy = try allocator.dupe(u8, good);
    defer allocator.free(copy);
    var state: u64 = 0x9e3779b97f4a7c15;
    var rejected: usize = 0;
    var decoded: usize = 0;
    for (0..600) |_| {
        @memcpy(copy, good);
        for (0..1 + state % 3) |_| {
            state = state *% 6364136223846793005 +% 1442695040888963407;
            const at = (state >> 33) % copy.len;
            state = state *% 6364136223846793005 +% 1442695040888963407;
            copy[at] ^= @intCast(1 + (state >> 40) % 255);
        }
        // Half of the files keep stale checksums (rejected up front); the rest are repaired so the damage reaches stb_vorbis.
        if (state & 1 != 0) fixChecksums(copy);
        var opened = ogg.openSized(allocator, copy) catch {
            rejected += 1;
            continue;
        };
        defer opened.close(allocator);
        var buffer: [2048]Frame = undefined;
        while (true) {
            const got = opened.decoder.read(&buffer);
            if (got == 0) break;
            for (buffer[0..got]) |frame| {
                for (frame) |sample| try std.testing.expect(std.math.isFinite(sample) and @abs(sample) <= 1);
            }
        }
        decoded += 1;
    }
    try std.testing.expect(rejected > 0 and decoded > 0);
}

// Offset of the first byte after the first `n` Ogg pages.
fn afterPages(bytes: []const u8, n: usize) usize {
    var pos: usize = 0;
    for (0..n) |_| {
        const segments: usize = bytes[pos + 26];
        var page: usize = 27 + segments;
        for (bytes[pos + 27 ..][0..segments]) |size| page += size;
        pos += page;
    }
    return pos;
}

const Damaged = enum { rejected, probe_failed, played };

// Damages the audio pages of `good` from `seed` (one to eight byte changes after the two header pages, with the
// checksums repaired so the damage reaches the decoder), then does what a looping stream does with the file: opens it,
// proves a random loop point, decodes through up to four loop wraps (each seeks from the end of the file) and finally
// seeks from arbitrary states. Any outcome except a crash is acceptable, but samples must stay finite and bounded.
fn exerciseDamaged(allocator: std.mem.Allocator, good: []const u8, seed: u64) !Damaged {
    var prng = std.Random.DefaultPrng.init(seed);
    const r = prng.random();
    const bytes = try allocator.dupe(u8, good);
    defer allocator.free(bytes);
    const audio_from = afterPages(bytes, 2);
    for (0..1 + r.uintLessThan(usize, 8)) |_| {
        const at = audio_from + r.uintLessThan(usize, bytes.len - audio_from);
        switch (r.uintLessThan(u8, 3)) {
            0 => bytes[at] ^= @as(u8, 1) << r.int(u3),
            1 => bytes[at] = r.int(u8),
            else => bytes[at] = if (r.boolean()) 0 else 0xff,
        }
    }
    fixChecksums(bytes);
    var opened = ogg.openSized(allocator, bytes) catch return .rejected;
    defer opened.close(allocator);
    const d = &opened.decoder;
    var buf: [4096]Frame = undefined;
    const loop_start = if (r.boolean()) 0 else r.uintLessThan(u32, d.frames);
    if (loop_start != 0) {
        var probe: [1]Frame = undefined;
        if (!d.rewind(loop_start) or d.read(&probe) != 1 or !d.seek(0)) return .probe_failed;
    }
    var wraps: usize = 0;
    var after_seek = false;
    while (wraps < 4) {
        const got = d.read(buf[0 .. 1 + r.uintLessThan(usize, buf.len)]);
        for (buf[0..got]) |frame| {
            for (frame) |sample| try std.testing.expect(std.math.isFinite(sample) and @abs(sample) <= 1);
        }
        if (got != 0) {
            after_seek = false;
            continue;
        }
        if (after_seek or !d.rewind(loop_start)) break;
        after_seek = true;
        wraps += 1;
    }
    for (0..4) |_| {
        if (r.boolean()) while (d.read(&buf) != 0) {};
        if (!d.seek(r.uintLessThan(u32, d.frames))) continue;
        _ = d.read(buf[0 .. 1 + r.uintLessThan(usize, buf.len)]);
    }
    return .played;
}

test "seeks in damaged multi-page files fail instead of aborting, as loop probes and wraps do" {
    const allocator = std.testing.allocator;
    // Seeds that aborted the process on the unpatched stb_vorbis, at the asserts in stb_vorbis_seek_frame64
    // (current_loc_valid) and stb_vorbis_seek64 (channel_buffer_end, the last pinned seed); each damaged file passes the Ogg checks.
    const pinned = [_]struct { file: []const u8, seed: u64 }{
        .{ .file = fixtures.multipage44, .seed = 269 },
        .{ .file = fixtures.multipage44, .seed = 846 },
        .{ .file = fixtures.multipage44, .seed = 896 },
        .{ .file = fixtures.multipage44, .seed = 2052 },
        .{ .file = fixtures.multipage44, .seed = 3227 },
        .{ .file = fixtures.multipage44, .seed = 4884 },
        .{ .file = fixtures.stereo44, .seed = 102392 },
    };
    for (pinned) |case| _ = try exerciseDamaged(allocator, case.file, case.seed);

    var counts = [_]usize{ 0, 0, 0 };
    for (0..300) |seed| counts[@backingInt(try exerciseDamaged(allocator, fixtures.multipage44, seed))] += 1;
    for (0..60) |seed| counts[@backingInt(try exerciseDamaged(allocator, fixtures.stereo44, seed))] += 1;
    for (0..60) |seed| counts[@backingInt(try exerciseDamaged(allocator, fixtures.mono48, seed))] += 1;
    for (counts) |count| try std.testing.expect(count > 0);
}

test "a loop wrap from the end of the file repeats the sequence the open probed" {
    const allocator = std.testing.allocator;
    const reference = try decodeAll(allocator, fixtures.multipage44);
    defer allocator.free(reference);
    var fresh = try ogg.openSized(allocator, fixtures.multipage44);
    defer fresh.close(allocator);
    var wrapped = try ogg.openSized(allocator, fixtures.multipage44);
    defer wrapped.close(allocator);
    var buf: [1500]Frame = undefined;
    var probed: [1500]Frame = undefined;
    for ([_]u32{ 0, 1, 700, 5000, 11_025, 22_049, 30_000, 44_099 }) |loop_start| {
        // The open probe: seek on a fresh decoder, read, return to the start.
        try std.testing.expect(fresh.decoder.rewind(loop_start));
        const want = fresh.decoder.read(&probed);
        try std.testing.expect(fresh.decoder.seek(0));
        // The wrap: the decoder is at the end of the file, as when the callback loops.
        while (wrapped.decoder.read(&buf) != 0) {}
        try std.testing.expect(wrapped.decoder.rewind(loop_start));
        const got = wrapped.decoder.read(&buf);
        try std.testing.expectEqual(want, got);
        try std.testing.expectEqualSlices(Frame, probed[0..want], buf[0..got]);
        // And both agree with a plain decode, up to the rounding of the restored overlap.
        try std.testing.expect(maxDiff(buf[0..got], reference[loop_start..][0..got]) < 1e-6);
    }
}

test "a loop seek that fails on the audio thread ends the stream cleanly" {
    const allocator = std.testing.allocator;
    var core = try testCore(1);
    defer core.deinit(allocator);
    const bytes = try allocator.dupe(u8, fixtures.multipage44);
    defer allocator.free(bytes);
    const id = try core.openStream(allocator, bytes, .{ .loop = true, .loop_start = 20_000 });
    // The bytes belong to the caller. After the open proved the loop point, give every audio page but the last a
    // granule position of 1: decoding ignores it, but a seek trusts it to find the loop point, so the seek now fails.
    var pos = afterPages(bytes, 2);
    while (true) {
        const segments: usize = bytes[pos + 26];
        var page: usize = 27 + segments;
        for (bytes[pos + 27 ..][0..segments]) |size| page += size;
        if (pos + page >= bytes.len) break;
        std.mem.writeInt(u64, bytes[pos + 6 ..][0..8], 1, .little);
        pos += page;
    }
    startStream(&core, id);
    const output = try allocator.alloc(Frame, 60_000);
    defer allocator.free(output);
    mixAll(&core, output);
    // The file plays once (44,100 frames at 44.1 kHz, which is 48,000 output frames), the wrap fails, and the stream retires.
    try std.testing.expectEqual(StreamPhase.retired, core.streams[0].phase.load(.monotonic));
    try std.testing.expectEqual(StreamState.finished, core.streams[0].state.load(.monotonic));
    const played = core.streams[0].played.load(.monotonic);
    try std.testing.expect(played >= 47_900 and played <= 48_100);
    for (output[played..]) |frame| try std.testing.expectEqual(Frame{ 0, 0 }, frame);
}

test "loadOgg decodes a clip and rejects an over-long, truncated or bad file" {
    const allocator = std.testing.allocator;
    var mixer: Mixer = .{
        .allocator = allocator,
        .core = try Core.init(allocator, .{ .voices = 1, .clips = 3 }),
        .stream = undefined,
    };
    defer mixer.core.deinit(allocator);

    const clip = try mixer.loadOgg(fixtures.stereo44, .{});
    const frames = mixer.core.clips[@backingInt(clip)].frames;
    try std.testing.expectEqual(@as(usize, 24_000), frames.len);
    // SDL's band-limited resampler keeps both tones intact.
    try expectTone(frames, 0, 440, 48_000, 0.02);
    try expectTone(frames, 1, 660, 48_000, 0.02);
    const mono = try mixer.loadOgg(fixtures.mono48, .{});
    try std.testing.expect(maxDiff(mixer.core.clips[@backingInt(mono)].frames, try decodeAllLeak(fixtures.mono48)) < 1e-6);

    try std.testing.expectError(error.AudioOgg, mixer.loadOgg(fixtures.mono48[0 .. fixtures.mono48.len - 1], .{}));
    try std.testing.expectError(error.AudioOgg, mixer.loadOgg("RIFF....WAVE", .{}));
    try std.testing.expectError(error.InvalidClip, mixer.loadOgg(fixtures.mono48, .{ .bus = 1 }));

    // A last page that claims two minutes of audio is refused before any clip buffer is allocated.
    const claim = try allocator.dupe(u8, fixtures.mono48);
    defer allocator.free(claim);
    const last = std.mem.lastIndexOf(u8, claim, "OggS").?;
    std.mem.writeInt(i64, claim[last + 6 ..][0..8], 48_000 * 120, .little);
    try std.testing.expectError(error.AudioOgg, mixer.loadOgg(claim, .{})); // the page checksum no longer matches
    fixChecksums(claim);
    var counting = std.testing.FailingAllocator.init(allocator, .{});
    mixer.allocator = counting.allocator();
    try std.testing.expectError(error.OggTooLong, mixer.loadOgg(claim, .{}));
    try std.testing.expectEqual(@as(usize, 1), counting.allocations); // the capped decoder arena only
    mixer.allocator = allocator;
    _ = try mixer.loadOgg(fixtures.mono48, .{});
    try std.testing.expectError(error.ClipCapacity, mixer.loadOgg(fixtures.mono48, .{}));
}

var leaked_reference: ?[]Frame = null;

// The mono reference stays allocated to the end of the test run, which the leak checker would flag, so it lives in
// a page allocator the checker does not watch.
fn decodeAllLeak(bytes: []const u8) ![]Frame {
    if (leaked_reference) |reference| return reference;
    leaked_reference = try decodeAll(std.heap.page_allocator, bytes);
    return leaked_reference.?;
}

test "stream at 48 kHz reproduces the decoder exactly across odd chunk sizes and ends cleanly" {
    const allocator = std.testing.allocator;
    const reference = try decodeAll(allocator, fixtures.mono48);
    defer allocator.free(reference);
    var core = try testCore(1);
    defer core.deinit(allocator);
    const id = try core.openStream(allocator, fixtures.mono48, .{});
    try std.testing.expectEqual(StreamState.ready, core.streams[0].state.load(.monotonic));

    var output: [24_000 + 3000]Frame = undefined;
    mixAll(&core, output[0..3000]); // a stream that has not started is silent
    for (output[0..3000]) |frame| try std.testing.expectEqual(Frame{ 0, 0 }, frame);
    startStream(&core, id);
    mixAll(&core, &output);
    try std.testing.expectEqualSlices(Frame, reference, output[0..24_000]);
    for (output[24_000..]) |frame| try std.testing.expectEqual(Frame{ 0, 0 }, frame);
    try std.testing.expectEqual(StreamPhase.retired, core.streams[0].phase.load(.monotonic));
    try std.testing.expectEqual(StreamState.finished, core.streams[0].state.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 24_000), core.streams[0].played.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 1), core.reclaimStreams(allocator));
    try std.testing.expectError(error.UnknownStream, core.streamRef(id));
}

test "stream resamples 44.1 kHz to 48 kHz within the codec's tolerance" {
    const allocator = std.testing.allocator;
    var core = try testCore(1);
    defer core.deinit(allocator);
    const id = try core.openStream(allocator, fixtures.stereo44, .{});
    startStream(&core, id);
    var output: [24_500]Frame = undefined;
    mixAll(&core, &output);
    const played = core.streams[0].played.load(.monotonic);
    try std.testing.expect(played >= 23_999 and played <= 24_001);
    try expectTone(output[0..24_000], 0, 440, 48_000, 0.02);
    try expectTone(output[0..24_000], 1, 660, 48_000, 0.02);
}

test "stream loops seamlessly from its start and from a loop point" {
    const allocator = std.testing.allocator;
    const reference = try decodeAll(allocator, fixtures.mono48);
    defer allocator.free(reference);
    const total = reference.len;
    for ([_]u32{ 0, 5000, 23_999 }) |loop_start| {
        var core = try testCore(1);
        defer core.deinit(allocator);
        const id = try core.openStream(allocator, fixtures.mono48, .{ .loop = true, .loop_start = loop_start });
        startStream(&core, id);
        const output = try allocator.alloc(Frame, total * 3 + 100);
        defer allocator.free(output);
        mixAll(&core, output);
        try std.testing.expectEqual(StreamPhase.open, core.streams[0].phase.load(.monotonic));
        const span = total - loop_start;
        for (output, 0..) |frame, k| {
            const source = if (k < total) k else loop_start + (k - total) % span;
            // A seek restores the overlap by decoding earlier packets again, so the result may differ by rounding only.
            try std.testing.expect(@abs(frame[0] - reference[source][0]) < 1e-6);
        }
    }

    // At 44.1 kHz the seam is interpolated; no step across it exceeds the largest step elsewhere.
    var core = try testCore(1);
    defer core.deinit(allocator);
    const id = try core.openStream(allocator, fixtures.stereo44, .{ .loop = true });
    startStream(&core, id);
    const output = try allocator.alloc(Frame, 24_000 * 3);
    defer allocator.free(output);
    mixAll(&core, output);
    var inside: f32 = 0;
    var seam: f32 = 0;
    for (output[1..], 1..) |frame, k| {
        const step = @max(@abs(frame[0] - output[k - 1][0]), @abs(frame[1] - output[k - 1][1]));
        if (@abs(@as(i64, @intCast(k)) - 24_000) <= 2 or @abs(@as(i64, @intCast(k)) - 48_000) <= 2) {
            seam = @max(seam, step);
        } else if (k > 200) {
            inside = @max(inside, step);
        }
    }
    try std.testing.expect(seam <= inside * 1.05);
}

test "stream loop points are validated at open and slots are bounded" {
    const allocator = std.testing.allocator;
    var core = try testCore(2);
    defer core.deinit(allocator);
    try std.testing.expectError(error.InvalidStream, core.openStream(allocator, fixtures.mono48, .{ .loop_start = 24_000 }));
    try std.testing.expectError(error.InvalidStream, core.openStream(allocator, fixtures.mono48, .{ .bus = 2 }));
    try std.testing.expectError(error.AudioOgg, core.openStream(allocator, fixtures.mono48[0..2000], .{}));
    const first = try core.openStream(allocator, fixtures.mono48, .{ .copy = true });
    const second = try core.openStream(allocator, fixtures.stereo44, .{});
    try std.testing.expectError(error.StreamCapacity, core.openStream(allocator, fixtures.mono48, .{}));
    try std.testing.expect(first != second);

    // Stopping an idle stream finishes it at once; its id then goes stale and the slot is reused.
    const ref = try core.streamRef(first);
    _ = core.apply(.{ .stream_stop = .{ .ref = ref, .frames = fade_frames } }, 0);
    try std.testing.expectEqual(StreamPhase.retired, core.streams[0].phase.load(.monotonic));
    const third = try core.openStream(allocator, fixtures.mono48, .{});
    try std.testing.expectEqual(@as(u32, 0), (try core.streamRef(third)).slot);
    try std.testing.expectError(error.UnknownStream, core.streamRef(first));
    // `ref` still carries the first open's generation, so a command with it does not touch the reused slot.
    _ = core.apply(.{ .stream_start = .{ .ref = ref, .frames = 0 } }, 0);
    try std.testing.expectEqual(StreamState.ready, core.streams[0].state.load(.monotonic));
}

test "stream calls reject bad numbers and a self crossfade with InvalidStream" {
    const allocator = std.testing.allocator;
    var mixer: Mixer = .{
        .allocator = allocator,
        .core = try Core.init(allocator, .{ .voices = 1, .clips = 1, .streams = 2 }),
        .stream = undefined,
    };
    defer mixer.core.deinit(allocator);
    const nan = std.math.nan(f32);
    const a = try mixer.openStream(fixtures.mono48, .{});
    const b = try mixer.openStream(fixtures.mono48, .{});
    try std.testing.expectError(error.InvalidStream, mixer.openStream(fixtures.mono48, .{ .volume = nan }));
    try std.testing.expectError(error.InvalidStream, mixer.setStreamVolume(a, nan));
    try std.testing.expectError(error.InvalidStream, mixer.playStream(a, nan));
    try std.testing.expectError(error.InvalidStream, mixer.stopStream(a, -1));
    try std.testing.expectError(error.InvalidStream, mixer.crossfade(a, b, std.math.inf(f32)));
    try std.testing.expectError(error.InvalidStream, mixer.crossfade(a, a, 1));
    try std.testing.expect(try mixer.crossfade(a, b, 1));
}

test "stream volume changes take no command slots, so they cannot crowd out a stop" {
    const allocator = std.testing.allocator;
    var mixer: Mixer = .{
        .allocator = allocator,
        .core = try Core.init(allocator, .{ .voices = 1, .clips = 1, .streams = 1 }),
        .stream = undefined,
    };
    defer mixer.core.deinit(allocator);
    const id = try mixer.openStream(fixtures.mono48, .{});
    // One request per frame for far more frames than the ring holds, with no callback draining it.
    for (0..4 * command_capacity) |i| try std.testing.expect(try mixer.setStreamVolume(id, @floatFromInt(i % 2)));
    try std.testing.expectEqual(@as(usize, 0), mixer.droppedCommands());
    try std.testing.expect(try mixer.stopStream(id, 0.1));
    // The latest request wins and ramps in on the next block, as a command would.
    try std.testing.expect(try mixer.setStreamVolume(id, 0.25));
    startStream(&mixer.core, id);
    var block: [fade_frames * 2]Frame = undefined;
    mixAll(&mixer.core, &block);
    try std.testing.expectEqual(@as(f32, 0.25), mixer.core.streams[0].volume.target);
}

/// A mixer with no audio device: the test plays the audio thread by calling `drain` and `mix`.
fn headlessMixer(allocator: Allocator, options: Options) !Mixer {
    return .{ .allocator = allocator, .core = try Core.init(allocator, options), .stream = undefined };
}

fn headlessDeinit(mixer: *Mixer) void {
    mixer.freeSwaps();
    mixer.core.deinit(mixer.allocator);
}

fn drain(mixer: *Mixer) void {
    const limit = mixer.commands.write.load(.acquire);
    const clip_count = mixer.clipCount();
    while (mixer.commands.pop(limit)) |command| _ = mixer.core.apply(command, clip_count);
}

test "a replaced clip plays its new frames from the same position without a click, and the old frames come back" {
    const allocator = std.testing.allocator;
    var mixer = try headlessMixer(allocator, .{ .voices = 2, .clips = 2 });
    defer headlessDeinit(&mixer);
    const quiet = try allocator.alloc(Frame, 600);
    defer allocator.free(quiet);
    @memset(quiet, .{ 0.25, 0.25 });
    const clip = try testClip(&mixer.core, allocator, quiet, .{ .max_voices = 1 });
    const other = try testClip(&mixer.core, allocator, &.{.{ 0.75, 0.75 }}, .{});
    _ = other;
    try std.testing.expectEqual(@as(u32, 0), mixer.clipGeneration(clip));
    _ = (try mixer.play(clip, .{ .loop = true })).?;
    drain(&mixer);
    var out: [300]Frame = undefined;
    mixAll(&mixer.core, &out);
    try std.testing.expectEqual(Frame{ 0.25, 0.25 }, out[299]);

    const bigger = try allocator.alloc(Frame, 1200);
    @memset(bigger, .{ 0.5, 0.5 });
    try std.testing.expect(try mixer.replaceClip(clip, bigger));
    // Nothing happens until the audio thread takes the command; the old frames are not freed by the game thread.
    try std.testing.expectEqual(@as(usize, 0), mixer.reclaimClips());
    try std.testing.expectEqual(@as(u32, 0), mixer.clipGeneration(clip));
    drain(&mixer);
    try std.testing.expectEqual(@as(u32, 1), mixer.clipGeneration(clip));
    var after: [600]Frame = undefined;
    mixAll(&mixer.core, &after);
    // The old frames fade out over the first 3 ms while the new ones fade in: the sum never leaves [0.25, 0.5].
    for (after[0..fade_frames]) |f| try std.testing.expect(f[0] >= 0.2499 and f[0] <= 0.5001);
    for (after[fade_frames..]) |f| try std.testing.expectEqual(Frame{ 0.5, 0.5 }, f);
    try std.testing.expectEqual(@as(usize, 1), mixer.reclaimClips());
    try std.testing.expectEqual(@as(usize, 0), mixer.swaps.items.len);
    try std.testing.expectEqual(@as(usize, 1200), mixer.core.clips[@backingInt(clip)].frames.len);

    // A shorter clip: the voice is past its end and finishes at the next block; no out-of-range read.
    mixAll(&mixer.core, out[0..100]);
    const short = try allocator.alloc(Frame, 10);
    @memset(short, .{ 0.125, 0.125 });
    try std.testing.expect(try mixer.replaceClip(clip, short));
    drain(&mixer);
    var tail: [50]Frame = undefined;
    mixAll(&mixer.core, &tail);
    try std.testing.expectEqual(@as(usize, 1), mixer.reclaimClips());
    try std.testing.expectEqual(@as(u32, 2), mixer.clipGeneration(clip));

    // Unknown clips are refused.
    try std.testing.expectError(error.UnknownClip, mixer.reloadWav(@fromBackingInt(7), "RIFF"));
}

test "a clip replacement that finds the command ring full frees its frames and says so, and deinit frees unapplied ones" {
    const allocator = std.testing.allocator;
    var mixer = try headlessMixer(allocator, .{ .voices = 2, .clips = 1 });
    defer headlessDeinit(&mixer);
    const clip = try testClip(&mixer.core, allocator, &.{.{ 0.25, 0.25 }}, .{});
    while (mixer.commands.push(.stop_all)) {}
    const frames = try allocator.alloc(Frame, 4);
    @memset(frames, .{ 0, 0 });
    try std.testing.expect(!(try mixer.replaceClip(clip, frames)));
    try std.testing.expectEqual(@as(usize, 0), mixer.swaps.items.len);
    drain(&mixer);
    // Queued but never applied before deinit: the new frames are freed there (the leak check proves it).
    const queued = try allocator.alloc(Frame, 4);
    @memset(queued, .{ 0, 0 });
    try std.testing.expect(try mixer.replaceClip(clip, queued));
    try std.testing.expectEqual(@as(usize, 1), mixer.swaps.items.len);
}

test "a reloaded stream continues from the same source frame and crossfades from the old one" {
    const allocator = std.testing.allocator;
    const reference = try decodeAll(allocator, fixtures.mono48);
    defer allocator.free(reference);
    var mixer = try headlessMixer(allocator, .{ .voices = 1, .clips = 1, .streams = 2 });
    defer headlessDeinit(&mixer);
    const old = try mixer.openStream(fixtures.mono48, .{ .volume = 1 });
    try std.testing.expect(try mixer.playStream(old, 0));
    drain(&mixer);
    var head: [1000]Frame = undefined;
    mixAll(&mixer.core, &head);
    try std.testing.expectEqual(@as(?u32, 1000), mixer.streamSourceFrame(old));

    const new = (try mixer.reloadStream(old, fixtures.mono48, null, 0.01)).?;
    try std.testing.expect(new != old);
    // Both slots are in use: a second reload before the old one retires has no slot.
    try std.testing.expectError(error.StreamCapacity, mixer.reloadStream(new, fixtures.mono48, null, 0.01));
    drain(&mixer);
    var out: [2000]Frame = undefined;
    mixAll(&mixer.core, &out);
    // Same file, same position: past the 480-frame fade the output is exactly the continuation.
    for (out[500..1500], 0..) |f, i| try std.testing.expectApproxEqAbs(reference[1500 + i][0], f[0], 1e-6);
    try std.testing.expectEqual(StreamPhase.retired, mixer.core.streams[@intCast(@backingInt(old) & 0xffff_ffff)].phase.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 1), mixer.core.reclaimStreams(allocator));
    try std.testing.expect(mixer.streamStatus(old) == null);
    try std.testing.expectEqual(StreamState.playing, mixer.streamStatus(new).?.state);
    try std.testing.expect(mixer.streamSourceFrame(new).? >= 2900);
}

test "a paused stream reloads paused and resumes where it was" {
    const allocator = std.testing.allocator;
    const reference = try decodeAll(allocator, fixtures.mono48);
    defer allocator.free(reference);
    var mixer = try headlessMixer(allocator, .{ .voices = 1, .clips = 1, .streams = 2 });
    defer headlessDeinit(&mixer);
    const old = try mixer.openStream(fixtures.mono48, .{});
    _ = try mixer.playStream(old, 0);
    drain(&mixer);
    var head: [800]Frame = undefined;
    mixAll(&mixer.core, &head);
    _ = try mixer.pauseStream(old);
    drain(&mixer);
    mixAll(&mixer.core, head[0..400]);
    try std.testing.expectEqual(StreamState.paused, mixer.streamStatus(old).?.state);
    const frozen = mixer.streamSourceFrame(old).?;

    const new = (try mixer.reloadStream(old, fixtures.mono48, null, 0.01)).?;
    drain(&mixer);
    var silent: [500]Frame = undefined;
    mixAll(&mixer.core, &silent);
    for (silent) |f| try std.testing.expectEqual(Frame{ 0, 0 }, f);
    try std.testing.expectEqual(StreamState.paused, mixer.streamStatus(new).?.state);
    _ = try mixer.resumeStream(new);
    drain(&mixer);
    var resumed: [1000]Frame = undefined;
    mixAll(&mixer.core, &resumed);
    for (resumed[fade_frames..], fade_frames..) |f, i| try std.testing.expectApproxEqAbs(reference[frozen + i][0], f[0], 1e-6);
}

test "a stream reload into a shorter file starts it over, a finished stream has nothing to reload" {
    const allocator = std.testing.allocator;
    var mixer = try headlessMixer(allocator, .{ .voices = 1, .clips = 1, .streams = 2 });
    defer headlessDeinit(&mixer);
    const old = try mixer.openStream(fixtures.stereo44, .{ .loop = true, .loop_start = 100 });
    _ = try mixer.playStream(old, 0);
    drain(&mixer);
    var block: [3000]Frame = undefined;
    mixAll(&mixer.core, &block);
    const at = mixer.streamSourceFrame(old).?;
    try std.testing.expect(at > 2000);
    // mono48 has 24000 frames, stereo44 (22050 Hz worth) fewer or more; either way the reload must succeed and play.
    const new = (try mixer.reloadStream(old, fixtures.mono48, 0, 0.01)).?;
    drain(&mixer);
    mixAll(&mixer.core, &block);
    try std.testing.expectEqual(StreamState.playing, mixer.streamStatus(new).?.state);

    _ = try mixer.stopStream(new, 0.005);
    drain(&mixer);
    mixAll(&mixer.core, &block);
    try std.testing.expectEqual(StreamState.finished, mixer.streamStatus(new).?.state);
    try std.testing.expect((try mixer.reloadStream(new, fixtures.mono48, null, 0.01)) == null);
}

test "a looping voice survives its clip getting shorter by wrapping, a one-shot past the end finishes" {
    const allocator = std.testing.allocator;
    var mixer = try headlessMixer(allocator, .{ .voices = 3, .clips = 1 });
    defer headlessDeinit(&mixer);
    const long = try allocator.alloc(Frame, 600);
    defer allocator.free(long);
    @memset(long, .{ 0.25, 0.25 });
    const clip = try testClip(&mixer.core, allocator, long, .{ .max_voices = 2 });
    _ = (try mixer.play(clip, .{ .loop = true })).?;
    _ = (try mixer.play(clip, .{})).?;
    drain(&mixer);
    var out: [500]Frame = undefined;
    mixAll(&mixer.core, &out);
    const short = try allocator.alloc(Frame, 100);
    @memset(short, .{ 0.5, 0.5 });
    try std.testing.expect(try mixer.replaceClip(clip, short));
    drain(&mixer);
    mixAll(&mixer.core, &out);
    // After the 3 ms fade only the looping voice (0.5 x gain) is left; before the fix it was dropped and the tail is silent.
    for (out[fade_frames..]) |f| try std.testing.expect(f[0] > 0.1);
    mixAll(&mixer.core, &out);
    for (out) |f| try std.testing.expect(f[0] > 0.1);
    try std.testing.expectEqual(@as(usize, 1), mixer.core.voices.items.len);
}

fn reloadFixture(allocator: Allocator, mixer: *Mixer) !StreamId {
    _ = allocator;
    return mixer.openStream(fixtures.mono48, .{ .volume = 1 });
}

test "a reload of a stream that is fading out to stop leaves it stopped" {
    const allocator = std.testing.allocator;
    var mixer = try headlessMixer(allocator, .{ .voices = 1, .clips = 1, .streams = 2 });
    defer headlessDeinit(&mixer);
    const old = try reloadFixture(allocator, &mixer);
    _ = try mixer.playStream(old, 0);
    drain(&mixer);
    var block: [500]Frame = undefined;
    mixAll(&mixer.core, &block);
    _ = try mixer.stopStream(old, 0.5);
    drain(&mixer);
    mixAll(&mixer.core, &block);
    const new = (try mixer.reloadStream(old, fixtures.mono48, null, 0.01)).?;
    drain(&mixer);
    var tail: [1000]Frame = undefined;
    mixAll(&mixer.core, &tail);
    // Without the fix the crossfade turned the new stream on and the music came back.
    try std.testing.expectEqual(StreamState.finished, mixer.streamStatus(new).?.state);
    try std.testing.expectEqual(StreamState.playing, mixer.streamStatus(old).?.state);
}

test "a reload while the old stream is pausing leaves the new one paused" {
    const allocator = std.testing.allocator;
    var mixer = try headlessMixer(allocator, .{ .voices = 1, .clips = 1, .streams = 2 });
    defer headlessDeinit(&mixer);
    const old = try reloadFixture(allocator, &mixer);
    _ = try mixer.playStream(old, 0);
    drain(&mixer);
    var block: [500]Frame = undefined;
    mixAll(&mixer.core, &block);
    _ = try mixer.pauseStream(old);
    drain(&mixer);
    const new = (try mixer.reloadStream(old, fixtures.mono48, null, 0.01)).?;
    drain(&mixer);
    mixAll(&mixer.core, &block);
    mixAll(&mixer.core, &block);
    try std.testing.expectEqual(StreamState.paused, mixer.streamStatus(new).?.state);
    try std.testing.expectEqual(StreamState.finished, mixer.streamStatus(old).?.state);
    for (block) |f| try std.testing.expectEqual(Frame{ 0, 0 }, f);
}

test "a reload right after playStream, before the start was applied, still plays the new stream" {
    const allocator = std.testing.allocator;
    var mixer = try headlessMixer(allocator, .{ .voices = 1, .clips = 1, .streams = 2 });
    defer headlessDeinit(&mixer);
    const old = try reloadFixture(allocator, &mixer);
    _ = try mixer.playStream(old, 0);
    // The start is still in the ring: the old stream reads as ready on the game thread.
    const new = (try mixer.reloadStream(old, fixtures.mono48, null, 0.01)).?;
    drain(&mixer);
    var block: [2000]Frame = undefined;
    mixAll(&mixer.core, &block);
    try std.testing.expectEqual(StreamState.playing, mixer.streamStatus(new).?.state);
    try std.testing.expectEqual(StreamState.finished, mixer.streamStatus(old).?.state);
    var loud = false;
    for (block[1000..]) |f| loud = loud or @abs(f[0]) > 0.01;
    try std.testing.expect(loud);
}

test "a reload of a stream that has not been started leaves the new one unplayed" {
    const allocator = std.testing.allocator;
    var mixer = try headlessMixer(allocator, .{ .voices = 1, .clips = 1, .streams = 2 });
    defer headlessDeinit(&mixer);
    const old = try reloadFixture(allocator, &mixer);
    const new = (try mixer.reloadStream(old, fixtures.mono48, null, 0.01)).?;
    drain(&mixer);
    var block: [200]Frame = undefined;
    mixAll(&mixer.core, &block);
    try std.testing.expectEqual(StreamState.ready, mixer.streamStatus(new).?.state);
    try std.testing.expectEqual(StreamState.finished, mixer.streamStatus(old).?.state);
}

test "the page checksum matches the generic CRC with the Ogg parameters" {
    const Generic = std.hash.crc.Generic(u32, .{
        .polynomial = 0x04c11db7,
        .initial = 0,
        .reflect_input = false,
        .reflect_output = false,
        .xor_output = 0,
    });
    for ([_][]const u8{ fixtures.mono48, fixtures.stereo44, fixtures.multipage44 }) |bytes| {
        var pos: usize = 0;
        while (pos < bytes.len) {
            const segments: usize = bytes[pos + 26];
            var page: usize = 27 + segments;
            for (bytes[pos + 27 ..][0..segments]) |size| page += size;
            var copy: [65_307]u8 = undefined;
            @memcpy(copy[0..page], bytes[pos..][0..page]);
            @memset(copy[22..26], 0);
            try std.testing.expectEqual(Generic.hash(copy[0..page]), ogg.pageCrc(bytes[pos..][0..page]));
            try std.testing.expectEqual(std.mem.readInt(u32, bytes[pos + 22 ..][0..4], .little), ogg.pageCrc(bytes[pos..][0..page]));
            pos += page;
        }
    }
}

test "stream volume, bus and master gains scale the output" {
    const allocator = std.testing.allocator;
    const reference = try decodeAll(allocator, fixtures.mono48);
    defer allocator.free(reference);
    var core = try testCore(1);
    defer core.deinit(allocator);
    const id = try core.openStream(allocator, fixtures.mono48, .{ .volume = 0.5, .bus = 1 });
    core.buses[1].ramp = Gain.init(0.5);
    core.master.ramp = Gain.init(0.5);
    startStream(&core, id);
    var output: [2000]Frame = undefined;
    mixAll(&core, &output);
    for (output, reference[0..2000]) |frame, expected| {
        try std.testing.expectApproxEqAbs(expected[0] * 0.125, frame[0], 1e-6);
    }
    // A later volume change ramps linearly over 3 ms.
    core.streams[(try core.streamRef(id)).slot].volume_request.store(volumeWord(1, 0), .monotonic);
    var next: [fade_frames * 2]Frame = undefined;
    mixAll(&core, &next);
    for (next, reference[2000..][0..next.len], 0..) |frame, expected, i| {
        const volume = 0.5 + 0.5 * @min(@as(f32, @floatFromInt(i)) / fade_frames, 1);
        try std.testing.expectApproxEqAbs(expected[0] * volume * 0.25, frame[0], 1e-6);
    }
}

test "a volume set just before the start is the level of the first frame" {
    const allocator = std.testing.allocator;
    const reference = try decodeAll(allocator, fixtures.mono48);
    defer allocator.free(reference);
    var core = try testCore(1);
    defer core.deinit(allocator);
    const id = try core.openStream(allocator, fixtures.mono48, .{});
    // As when the game opens, sets the volume and starts within one frame, before the callback runs.
    core.streams[(try core.streamRef(id)).slot].volume_request.store(volumeWord(0.2, 0), .monotonic);
    startStream(&core, id);
    var output: [fade_frames * 2]Frame = undefined;
    mixAll(&core, &output);
    for (output, reference[0..output.len]) |frame, expected| {
        try std.testing.expectApproxEqAbs(expected[0] * 0.2, frame[0], 1e-6);
    }
}

test "pause freezes the decoder, resume continues and stop fades out then finishes" {
    const allocator = std.testing.allocator;
    const reference = try decodeAll(allocator, fixtures.mono48);
    defer allocator.free(reference);
    var core = try testCore(1);
    defer core.deinit(allocator);
    const id = try core.openStream(allocator, fixtures.mono48, .{});
    const ref = try core.streamRef(id);
    startStream(&core, id);
    var head: [500]Frame = undefined;
    mixAll(&core, &head);
    try std.testing.expectEqualSlices(Frame, reference[0..500], &head);

    _ = core.apply(.{ .stream_pause = ref }, 0);
    var paused: [fade_frames + 300]Frame = undefined;
    mixAll(&core, &paused);
    // A 3 ms linear fade, then silence and no decoding.
    for (paused[0..fade_frames], 0..) |frame, i| {
        const gain = 1 - @as(f32, @floatFromInt(i)) / fade_frames;
        try std.testing.expectApproxEqAbs(reference[500 + i][0] * gain, frame[0], 1e-6);
    }
    for (paused[fade_frames..]) |frame| try std.testing.expectEqual(Frame{ 0, 0 }, frame);
    try std.testing.expectEqual(StreamState.paused, core.streams[0].state.load(.monotonic));
    const frozen = core.streams[0].played.load(.monotonic);
    var idle: [1000]Frame = undefined;
    mixAll(&core, &idle);
    try std.testing.expectEqual(frozen, core.streams[0].played.load(.monotonic));

    _ = core.apply(.{ .stream_resume = ref }, 0);
    var resumed: [fade_frames + 100]Frame = undefined;
    mixAll(&core, &resumed);
    const resume_at: usize = @intCast(frozen);
    for (resumed, 0..) |frame, i| {
        const gain = @min(@as(f32, @floatFromInt(i)) / fade_frames, 1);
        try std.testing.expectApproxEqAbs(reference[resume_at + i][0] * gain, frame[0], 1e-6);
    }

    _ = core.apply(.{ .stream_stop = .{ .ref = ref, .frames = 2400 } }, 0);
    var tail: [2500]Frame = undefined;
    mixAll(&core, &tail);
    const stop_at = resume_at + resumed.len;
    for (tail[0..2400], 0..) |frame, i| {
        const gain = 1 - @as(f32, @floatFromInt(i)) / 2400;
        try std.testing.expectApproxEqAbs(reference[stop_at + i][0] * gain, frame[0], 1e-6);
    }
    for (tail[2400..]) |frame| try std.testing.expectEqual(Frame{ 0, 0 }, frame);
    try std.testing.expectEqual(StreamPhase.retired, core.streams[0].phase.load(.monotonic));
}

test "crossfade gain curve keeps constant power and hands over to the new stream" {
    // The curve itself: gains from the same fade start sum to unit power at every frame.
    var out: Fade = .{};
    var in: Fade = .{ .from = 0, .to = 0 };
    out.start(0, 4800, .fall);
    in.start(1, 4800, .rise);
    for (0..4801) |i| {
        const power = out.at(i) * out.at(i) + in.at(i) * in.at(i);
        try std.testing.expectApproxEqAbs(@as(f32, 1), power, 1e-5);
    }
    try std.testing.expectEqual(@as(f32, 1), out.at(0));
    try std.testing.expectEqual(@as(f32, 0), in.at(0));
    try std.testing.expectEqual(@as(f32, 0), out.at(4800));
    try std.testing.expectEqual(@as(f32, 1), in.at(4800));

    // Two streams of the same file, the second starting at the crossfade, sum as reference[k] and reference[k - k0].
    const allocator = std.testing.allocator;
    const reference = try decodeAll(allocator, fixtures.mono48);
    defer allocator.free(reference);
    var core = try testCore(2);
    defer core.deinit(allocator);
    const a = try core.openStream(allocator, fixtures.mono48, .{});
    const b = try core.openStream(allocator, fixtures.mono48, .{});
    startStream(&core, a);
    var lead: [3000]Frame = undefined;
    mixAll(&core, &lead);
    const length = 4800;
    _ = core.apply(.{ .stream_crossfade = .{ .from = try core.streamRef(a), .to = try core.streamRef(b), .frames = length } }, 0);
    var mixed: [length + 1000]Frame = undefined;
    mixAll(&core, &mixed);
    for (mixed[0..length], 0..) |frame, i| {
        const t = @as(f32, @floatFromInt(i)) / length;
        const expected = reference[3000 + i][0] * @sqrt(1 - t) + reference[i][0] * @sqrt(t);
        try std.testing.expectApproxEqAbs(expected, frame[0], 2e-6);
    }
    for (mixed[length..], 0..) |frame, i| try std.testing.expectEqual(reference[length + i][0], frame[0]);
    try std.testing.expectEqual(StreamPhase.retired, core.streams[0].phase.load(.monotonic));
    try std.testing.expectEqual(StreamPhase.open, core.streams[1].phase.load(.monotonic));
    try std.testing.expectEqual(StreamState.playing, core.streams[1].state.load(.monotonic));
}

test "dummy SDL driver plays looping, resampled, crossfading streams and allocates nothing on the callback path" {
    const testing = std.testing;
    const mem = SdlAllocations;
    sdl.SDL_GetMemoryFunctions(&mem.original_malloc, &mem.original_calloc, &mem.original_realloc, &mem.original_free);
    try testing.expect(sdl.SDL_SetMemoryFunctions(mem.malloc, mem.calloc, mem.realloc, mem.original_free));
    defer _ = sdl.SDL_SetMemoryFunctions(mem.original_malloc, mem.original_calloc, mem.original_realloc, mem.original_free);
    sdl.SDL_SetMainReady();
    try testing.expect(sdl.SDL_SetHintWithPriority(sdl.SDL_HINT_AUDIO_DRIVER, "dummy", sdl.SDL_HINT_OVERRIDE));
    defer sdl.SDL_Quit();
    try testing.expect(sdl.SDL_SetHintWithPriority(sdl.SDL_HINT_AUDIO_DEVICE_SAMPLE_FRAMES, "1024", sdl.SDL_HINT_OVERRIDE));

    var counting = testing.FailingAllocator.init(testing.allocator, .{});
    var probe: AudioProbe = .{};
    const mixer = try Mixer.init(counting.allocator(), .{ .voices = 2, .clips = 1, .buses = 2, .streams = 3 });
    defer mixer.deinit();
    try testing.expect(sdl.SDL_SetAudioPostmixCallback(sdl.SDL_GetAudioStreamDevice(mixer.stream), AudioProbe.postmix, &probe));

    const music = try mixer.openStream(fixtures.stereo44, .{ .loop = true, .loop_start = 4000 });
    const next = try mixer.openStream(fixtures.mono48, .{ .loop = true, .bus = 1 });
    const spare = try mixer.openStream(fixtures.stereo44, .{ .copy = true });
    try testing.expectEqual(StreamState.ready, mixer.streamStatus(music).?.state);
    try testing.expect(try mixer.playStream(music, 0));
    try mixer.@"resume"();
    try probe.wait(6);
    try testing.expect(probe.audible.load(.acquire));
    try testing.expectEqual(StreamState.playing, mixer.streamStatus(music).?.state);

    // From here on the audio thread runs loop seeks, a crossfade, pause, resume, volume changes and a stop.
    const zig_allocs = counting.allocations;
    const sdl_allocs = mem.count.load(.monotonic);
    const before = mixer.streamStatus(music).?.played_frames;
    try probe.wait(2);
    try testing.expect(try mixer.crossfade(music, next, 0.03));
    try probe.wait(8);
    try testing.expect(try mixer.pauseStream(next));
    try probe.wait(2);
    try testing.expect(try mixer.resumeStream(next));
    try testing.expect(try mixer.setStreamVolume(next, 0.5));
    try testing.expect(try mixer.stopStream(spare, 0));
    try probe.wait(3);
    try testing.expectEqual(zig_allocs, counting.allocations);
    try testing.expectEqual(sdl_allocs, mem.count.load(.monotonic));
    try testing.expectEqual(@as(usize, 0), mixer.failedWrites());
    try testing.expect(mixer.streamStatus(next).?.played_frames > 4096);
    try testing.expect(mixer.streamStatus(music).?.played_frames > before);
    try testing.expectEqual(StreamState.finished, mixer.streamStatus(music).?.state);
    try testing.expectEqual(StreamState.finished, mixer.streamStatus(spare).?.state);
    try testing.expectEqual(StreamState.playing, mixer.streamStatus(next).?.state);

    try testing.expectEqual(@as(usize, 2), mixer.reclaimStreams());
    try testing.expectEqual(@as(?StreamStatus, null), mixer.streamStatus(music));
    try testing.expectEqual(@as(usize, 0), mixer.droppedCommands());
}

/// Opens a stream, waiting (up to 20 s) for the consumer thread to retire one when every slot is taken.
fn openWhenFree(mixer: *Mixer, bytes: []const u8, options: StreamOptions) !StreamId {
    const deadline = sdl.SDL_GetTicks() + 20_000;
    while (true) {
        return mixer.openStream(bytes, options) catch |err| switch (err) {
            error.StreamCapacity => {
                if (sdl.SDL_GetTicks() >= deadline) return error.StreamReclaimTimeout;
                sdl.SDL_Delay(1);
                continue;
            },
            else => err,
        };
    }
}

test "threaded callback runs streams while the producer opens, crossfades, stops and reclaims them" {
    const Consumer = struct {
        mixer: *Mixer,
        done: std.atomic.Value(bool) = .init(false),
        peak: f32 = 0,
        bad: bool = false,

        fn write(self: *@This(), frames: []const Frame) bool {
            for (frames) |frame| {
                for (frame) |sample| {
                    if (!std.math.isFinite(sample) or @abs(sample) > 1) self.bad = true;
                    self.peak = @max(self.peak, @abs(sample));
                }
            }
            return true;
        }

        fn consume(self: *@This()) void {
            while (!self.done.load(.acquire)) self.mixer.render(300, self, write);
            self.mixer.render(chunk_frames * 3, self, write);
        }
    };

    var counting = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const allocator = counting.allocator();
    var mixer: Mixer = .{
        .allocator = allocator,
        .core = try Core.init(allocator, .{ .voices = 2, .clips = 1, .buses = 2, .streams = 3 }),
        .stream = undefined,
    };
    defer mixer.core.deinit(allocator);
    var consumer: Consumer = .{ .mixer = &mixer };
    const thread = try std.Thread.spawn(.{}, Consumer.consume, .{&consumer});
    var opened: usize = 0;
    const rounds = 120;
    {
        defer thread.join();
        defer consumer.done.store(true, .release);
        for (0..rounds) |round| {
            // A slot frees only when the consumer thread retires a stream, so a full table means "wait for the consumer",
            // never "skip the round": under load the consumer can be starved for a long time, and the count of opens
            // must not depend on scheduling.
            const a = try openWhenFree(&mixer, fixtures.mono48, .{ .loop = true, .volume = 0.8 });
            const b = try openWhenFree(&mixer, fixtures.stereo44, .{ .loop = true, .loop_start = 3000, .bus = 1, .copy = round % 2 == 0 });
            opened += 2;
            _ = try mixer.playStream(a, 0.002);
            _ = try mixer.setStreamVolume(a, 0.5);
            _ = try mixer.setBusDb(1, if (round % 2 == 0) -6 else 0);
            std.Thread.yield() catch {};
            _ = try mixer.crossfade(a, b, 0.004);
            _ = try mixer.pauseStream(b);
            _ = try mixer.resumeStream(b);
            std.Thread.yield() catch {};
            _ = try mixer.stopStream(b, 0.002);
            _ = try mixer.stopStream(a, 0); // finished by the crossfade or by this stop; the id may be stale
        }
    }
    try std.testing.expect(!consumer.bad);
    try std.testing.expectEqual(@as(usize, rounds * 2), opened);
    try std.testing.expect(consumer.peak > 0);
}

fn linkedMixer(streams: usize) !Mixer {
    return Mixer.initHeadless(std.testing.allocator, .{ .voices = 1, .clips = 1, .streams = streams });
}

/// Renders `out` in steps, as the audio callback would, and keeps the position.
const Renderer = struct {
    mixer: *Mixer,
    out: []Frame,
    pos: usize = 0,

    fn run(self: *Renderer, frames: usize) void {
        self.mixer.renderOffline(self.out[self.pos..][0..frames]);
        self.pos += frames;
    }

    /// Start with a fade, pause, resume and stop across several loops of the 24,000-frame fixture.
    fn script(self: *Renderer, id: StreamId) !void {
        _ = try self.mixer.playStream(id, 0.01);
        self.run(5001);
        self.run(30_000);
        _ = try self.mixer.pauseStream(id);
        self.run(3001);
        _ = try self.mixer.resumeStream(id);
        self.run(40_000);
        _ = try self.mixer.stopStream(id, 0.01);
        self.run(2000);
    }
};

test "linked layers start, pause, resume and loop on the same samples" {
    const allocator = std.testing.allocator;
    const total = 5001 + 30_000 + 3001 + 40_000 + 2000;
    const options: StreamOptions = .{ .loop = true, .loop_start = 4000 };
    var half = options;
    half.volume = 0.5;
    const solo = try allocator.alloc(Frame, total);
    defer allocator.free(solo);
    const pair = try allocator.alloc(Frame, total);
    defer allocator.free(pair);

    {
        var mixer = try linkedMixer(1);
        defer mixer.deinitHeadless();
        const id = try mixer.openStream(fixtures.stereo44, options);
        var renderer: Renderer = .{ .mixer = &mixer, .out = solo };
        try renderer.script(id);
    }
    var mixer = try linkedMixer(2);
    defer mixer.deinitHeadless();
    const leader = try mixer.openStream(fixtures.stereo44, half);
    const follower = try mixer.openStream(fixtures.stereo44, half);
    try mixer.linkStreams(leader, &.{follower});
    var renderer: Renderer = .{ .mixer = &mixer, .out = pair };
    try renderer.script(leader);

    // Two identical layers at half volume sum to exactly one stream at full volume (halving is exact): a layer that started
    // or resumed a block late, or that lost its place at a loop, would differ.
    for (solo, pair) |one, two| try std.testing.expectEqual(one, two);
    var audible = false;
    for (pair) |frame| audible = audible or frame[0] != 0;
    try std.testing.expect(audible);
    try std.testing.expectEqual(mixer.streamStatus(leader).?.played_frames, mixer.streamStatus(follower).?.played_frames);
    try std.testing.expectEqual(StreamState.finished, mixer.streamStatus(follower).?.state);
    try std.testing.expectEqual(@as(usize, 2), mixer.reclaimStreams());
    try std.testing.expectEqual(@as(usize, 0), mixer.droppedCommands());
}

test "a crossfade moves a linked set and starts every layer of the next one together" {
    const allocator = std.testing.allocator;
    var mixer = try linkedMixer(4);
    defer mixer.deinitHeadless();
    const options: StreamOptions = .{ .loop = true };
    const a = try mixer.openStream(fixtures.mono48, options);
    const a2 = try mixer.openStream(fixtures.mono48, options);
    const b = try mixer.openStream(fixtures.mono48, options);
    const b2 = try mixer.openStream(fixtures.mono48, options);
    try mixer.linkStreams(a, &.{a2});
    try mixer.linkStreams(b, &.{b2});
    const out = try allocator.alloc(Frame, 20_000);
    defer allocator.free(out);
    var renderer: Renderer = .{ .mixer = &mixer, .out = out };
    _ = try mixer.playStream(a, 0);
    renderer.run(3000);
    try std.testing.expect(try mixer.crossfade(a, b, 0.05));
    renderer.run(5000);
    try std.testing.expectEqual(StreamState.finished, mixer.streamStatus(a).?.state);
    try std.testing.expectEqual(StreamState.finished, mixer.streamStatus(a2).?.state);
    try std.testing.expectEqual(StreamState.playing, mixer.streamStatus(b).?.state);
    try std.testing.expectEqual(StreamState.playing, mixer.streamStatus(b2).?.state);
    try std.testing.expectEqual(mixer.streamStatus(b).?.played_frames, mixer.streamStatus(b2).?.played_frames);
    try std.testing.expectEqual(@as(usize, 2), mixer.reclaimStreams());
}

test "fadeStreamVolume ramps linearly over its length and brings a muted layer in" {
    const allocator = std.testing.allocator;
    const reference = try decodeAll(allocator, fixtures.mono48);
    defer allocator.free(reference);
    var mixer = try linkedMixer(2);
    defer mixer.deinitHeadless();
    const base = try mixer.openStream(fixtures.mono48, .{ .volume = 0.5 });
    const layer = try mixer.openStream(fixtures.mono48, .{ .volume = 0 });
    try mixer.linkStreams(base, &.{layer});
    try std.testing.expectError(error.InvalidStream, mixer.fadeStreamVolume(layer, 1, -1));
    try std.testing.expectError(error.InvalidStream, mixer.fadeStreamVolume(layer, std.math.nan(f32), 1));

    const out = try allocator.alloc(Frame, 8000);
    defer allocator.free(out);
    var renderer: Renderer = .{ .mixer = &mixer, .out = out };
    _ = try mixer.playStream(base, 0);
    renderer.run(1000);
    for (out[0..1000], reference[0..1000]) |got, want| try std.testing.expectEqual(want[0] * 0.5, got[0]); // the muted layer adds nothing
    const fade_frames_total = 4800; // 0.1 s
    try std.testing.expect(try mixer.fadeStreamVolume(layer, 0.5, 0.1));
    renderer.run(7000);
    for (0..7000) |i| {
        const gain: f32 = 0.5 + 0.5 * @min(@as(f32, @floatFromInt(i)) / fade_frames_total, 1);
        try std.testing.expectApproxEqAbs(reference[1000 + i][0] * gain, out[1000 + i][0], 2e-6);
    }
    try std.testing.expectEqual(@as(usize, 0), mixer.droppedCommands());
}

test "fadeStreamVolume takes no command slot" {
    var mixer = try linkedMixer(1);
    defer mixer.deinitHeadless();
    const id = try mixer.openStream(fixtures.mono48, .{});
    const space = mixer.commands.space();
    const write = mixer.commands.write.load(.monotonic);
    try std.testing.expect(try mixer.fadeStreamVolume(id, 0.5, 2));
    try std.testing.expectEqual(space, mixer.commands.space());
    try std.testing.expectEqual(write, mixer.commands.write.load(.monotonic));
}

test "every new volume request restarts the ramp, whatever its length or target" {
    var mixer = try linkedMixer(1);
    defer mixer.deinitHeadless();
    const id = try mixer.openStream(fixtures.mono48, .{ .loop = true, .volume = 0.5 });
    var out: [4000]Frame = undefined;
    _ = try mixer.playStream(id, 0);
    mixer.renderOffline(out[0..1000]);
    const volume = &mixer.core.streams[0].volume;

    // A shorter fade to the same target cuts a longer one short.
    _ = try mixer.fadeStreamVolume(id, 0, 4);
    mixer.renderOffline(out[0..1000]);
    try std.testing.expectEqual(@as(usize, 4 * sample_rate - 1000), volume.remaining);
    _ = try mixer.fadeStreamVolume(id, 0, 0.1);
    mixer.renderOffline(out[0..100]);
    try std.testing.expectEqual(@as(usize, sample_rate / 10 - 100), volume.remaining);

    // A plain set to the level a long fade is heading to ramps over 3 ms.
    _ = try mixer.fadeStreamVolume(id, 1, 4);
    mixer.renderOffline(out[0..1000]);
    try std.testing.expect(volume.remaining > fade_frames);
    _ = try mixer.setStreamVolume(id, 1);
    mixer.renderOffline(out[0..100]);
    try std.testing.expectEqual(@as(usize, fade_frames - 100), volume.remaining);
    mixer.renderOffline(out[0..100]);
    try std.testing.expectEqual(@as(f32, 1), volume.at(0));
}

test "a stream with a start, stop, crossfade or reload queued cannot be linked" {
    var mixer = try linkedMixer(7);
    defer mixer.deinitHeadless();
    const options: StreamOptions = .{ .loop = true, .loop_start = 4000 };
    const leader = try mixer.openStream(fixtures.stereo44, options);
    const started = try mixer.openStream(fixtures.stereo44, options);
    const stopped = try mixer.openStream(fixtures.stereo44, options);
    const faded = try mixer.openStream(fixtures.stereo44, options);
    const fade_to = try mixer.openStream(fixtures.stereo44, options);
    const fresh = try mixer.openStream(fixtures.stereo44, options);
    // Queued, not yet applied: the audio thread has not left `ready` for any of them.
    _ = try mixer.playStream(started, 0);
    _ = try mixer.stopStream(stopped, 0);
    _ = try mixer.crossfade(faded, fade_to, 0.1);
    try std.testing.expectEqual(StreamState.ready, mixer.streamStatus(started).?.state);
    try std.testing.expectError(error.InvalidStream, mixer.linkStreams(leader, &.{started}));
    try std.testing.expectError(error.InvalidStream, mixer.linkStreams(leader, &.{stopped}));
    try std.testing.expectError(error.InvalidStream, mixer.linkStreams(leader, &.{faded}));
    try std.testing.expectError(error.InvalidStream, mixer.linkStreams(leader, &.{fade_to}));
    // As leader: play(L) then link, and stop(L) then link.
    try std.testing.expectError(error.InvalidStream, mixer.linkStreams(started, &.{leader}));
    try std.testing.expectError(error.InvalidStream, mixer.linkStreams(stopped, &.{leader}));
    try mixer.linkStreams(leader, &.{fresh});
}

test "linkStreams checks the layers and followers refuse calls that would move them" {
    var mixer = try linkedMixer(14);
    defer mixer.deinitHeadless();
    const options: StreamOptions = .{ .loop = true, .loop_start = 4000 };
    const leader = try mixer.openStream(fixtures.stereo44, options);
    const same = try mixer.openStream(fixtures.stereo44, options);
    const other_length = try mixer.openStream(fixtures.mono48, .{ .loop = true, .loop_start = 4000 });
    const other_loop = try mixer.openStream(fixtures.stereo44, .{ .loop = true, .loop_start = 5000 });
    const one_shot = try mixer.openStream(fixtures.stereo44, .{});
    const spare = try mixer.openStream(fixtures.stereo44, options); // matches the leader, so only its own guard can refuse it
    try std.testing.expectError(error.InvalidStream, mixer.linkStreams(leader, &.{other_length}));
    try std.testing.expectError(error.InvalidStream, mixer.linkStreams(leader, &.{other_loop}));
    try std.testing.expectError(error.InvalidStream, mixer.linkStreams(leader, &.{one_shot}));
    try std.testing.expectError(error.InvalidStream, mixer.linkStreams(leader, &.{}));
    try std.testing.expectError(error.InvalidStream, mixer.linkStreams(leader, &.{leader}));
    try std.testing.expectError(error.InvalidStream, mixer.linkStreams(leader, &.{ same, same }));
    try mixer.linkStreams(leader, &.{same});
    try std.testing.expectError(error.InvalidStream, mixer.linkStreams(spare, &.{same})); // already a follower
    try std.testing.expectError(error.InvalidStream, mixer.linkStreams(same, &.{spare})); // a follower cannot lead
    try std.testing.expectError(error.InvalidStream, mixer.reloadStream(same, fixtures.stereo44, null, 0.01));
    try std.testing.expectError(error.InvalidStream, mixer.playStream(same, 0));
    try std.testing.expectError(error.InvalidStream, mixer.pauseStream(same));
    try std.testing.expectError(error.InvalidStream, mixer.resumeStream(same));
    try std.testing.expectError(error.InvalidStream, mixer.crossfade(leader, same, 0.1));
    try std.testing.expect(try mixer.setStreamVolume(same, 0.5));

    // A leader takes seven followers in all.
    var rest: [6]StreamId = undefined;
    for (&rest) |*id| id.* = try mixer.openStream(fixtures.stereo44, options);
    const extra = try mixer.openStream(fixtures.stereo44, options);
    try mixer.linkStreams(leader, rest[0..6]);
    try std.testing.expectError(error.InvalidStream, mixer.linkStreams(leader, &.{extra}));

    // A started stream cannot join.
    _ = try mixer.playStream(extra, 0);
    mixer.drainForTests();
    try std.testing.expectError(error.InvalidStream, mixer.linkStreams(spare, &.{extra}));
    try std.testing.expectEqual(@as(usize, 0), mixer.droppedCommands());
}

test "a follower whose decoder fails goes silent and the layers around it play on" {
    const allocator = std.testing.allocator;
    const bytes = try allocator.dupe(u8, fixtures.multipage44);
    defer allocator.free(bytes);
    const damaged = try allocator.dupe(u8, fixtures.multipage44);
    defer allocator.free(damaged);
    var mixer = try linkedMixer(3);
    defer mixer.deinitHeadless();
    const options: StreamOptions = .{ .loop = true, .loop_start = 20_000 };
    const leader = try mixer.openStream(bytes, options);
    const bad = try mixer.openStream(damaged, options);
    const good = try mixer.openStream(bytes, options);
    try mixer.linkStreams(leader, &.{ bad, good });
    // As in "a loop seek that fails": the open proved the loop point, then the seek is made to fail.
    var pos = afterPages(damaged, 2);
    while (true) {
        const segments: usize = damaged[pos + 26];
        var page: usize = 27 + segments;
        for (damaged[pos + 27 ..][0..segments]) |size| page += size;
        if (pos + page >= damaged.len) break;
        std.mem.writeInt(u64, damaged[pos + 6 ..][0..8], 1, .little);
        pos += page;
    }
    const out = try allocator.alloc(Frame, 100_000);
    defer allocator.free(out);
    var renderer: Renderer = .{ .mixer = &mixer, .out = out };
    _ = try mixer.playStream(leader, 0);
    renderer.run(100_000);
    try std.testing.expectEqual(StreamState.finished, mixer.streamStatus(bad).?.state);
    try std.testing.expectEqual(StreamState.playing, mixer.streamStatus(leader).?.state);
    try std.testing.expectEqual(StreamState.playing, mixer.streamStatus(good).?.state);
    try std.testing.expect(mixer.streamStatus(good).?.played_frames == 100_000);
    try std.testing.expectEqual(@as(usize, 1), mixer.reclaimStreams());
    // The set still answers to the leader.
    _ = try mixer.stopStream(leader, 0.01);
    renderer.pos = 0;
    renderer.run(1000);
    try std.testing.expectEqual(StreamState.finished, mixer.streamStatus(good).?.state);
}

test "a retired leader is kept until its followers end, and its id still controls them" {
    const allocator = std.testing.allocator;
    const damaged = try allocator.dupe(u8, fixtures.multipage44);
    defer allocator.free(damaged);
    var mixer = try linkedMixer(2);
    defer mixer.deinitHeadless();
    const options: StreamOptions = .{ .loop = true, .loop_start = 20_000 };
    const leader = try mixer.openStream(damaged, options);
    const follower = try mixer.openStream(fixtures.multipage44, options);
    try mixer.linkStreams(leader, &.{follower});
    var pos = afterPages(damaged, 2);
    while (true) {
        const segments: usize = damaged[pos + 26];
        var page: usize = 27 + segments;
        for (damaged[pos + 27 ..][0..segments]) |size| page += size;
        if (pos + page >= damaged.len) break;
        std.mem.writeInt(u64, damaged[pos + 6 ..][0..8], 1, .little);
        pos += page;
    }
    const out = try allocator.alloc(Frame, 60_000);
    defer allocator.free(out);
    var renderer: Renderer = .{ .mixer = &mixer, .out = out };
    _ = try mixer.playStream(leader, 0);
    renderer.run(60_000);
    try std.testing.expectEqual(StreamState.finished, mixer.streamStatus(leader).?.state);
    try std.testing.expectEqual(StreamState.playing, mixer.streamStatus(follower).?.state);
    try std.testing.expectEqual(@as(usize, 0), mixer.reclaimStreams()); // the leader waits for its follower
    try std.testing.expect(mixer.streamStatus(leader) != null);
    _ = try mixer.pauseStream(leader);
    renderer.pos = 0;
    renderer.run(1000);
    try std.testing.expectEqual(StreamState.paused, mixer.streamStatus(follower).?.state);
    _ = try mixer.stopStream(leader, 0.01);
    renderer.pos = 0;
    renderer.run(1000);
    try std.testing.expectEqual(StreamState.finished, mixer.streamStatus(follower).?.state);
    try std.testing.expectEqual(@as(usize, 2), mixer.reclaimStreams());
}

test "dummy SDL driver plays two linked layers with a fade and allocates nothing on the callback path" {
    const testing = std.testing;
    const mem = SdlAllocations;
    sdl.SDL_GetMemoryFunctions(&mem.original_malloc, &mem.original_calloc, &mem.original_realloc, &mem.original_free);
    try testing.expect(sdl.SDL_SetMemoryFunctions(mem.malloc, mem.calloc, mem.realloc, mem.original_free));
    defer _ = sdl.SDL_SetMemoryFunctions(mem.original_malloc, mem.original_calloc, mem.original_realloc, mem.original_free);
    sdl.SDL_SetMainReady();
    try testing.expect(sdl.SDL_SetHintWithPriority(sdl.SDL_HINT_AUDIO_DRIVER, "dummy", sdl.SDL_HINT_OVERRIDE));
    defer sdl.SDL_Quit();
    try testing.expect(sdl.SDL_SetHintWithPriority(sdl.SDL_HINT_AUDIO_DEVICE_SAMPLE_FRAMES, "1024", sdl.SDL_HINT_OVERRIDE));

    var counting = testing.FailingAllocator.init(testing.allocator, .{});
    var probe: AudioProbe = .{};
    const mixer = try Mixer.init(counting.allocator(), .{ .voices = 1, .clips = 1, .streams = 2 });
    defer mixer.deinit();
    try testing.expect(sdl.SDL_SetAudioPostmixCallback(sdl.SDL_GetAudioStreamDevice(mixer.stream), AudioProbe.postmix, &probe));

    const options: StreamOptions = .{ .loop = true, .loop_start = 4000 };
    const base = try mixer.openStream(fixtures.stereo44, options);
    const layer = try mixer.openStream(fixtures.stereo44, .{ .loop = true, .loop_start = 4000, .volume = 0 });
    try mixer.linkStreams(base, &.{layer});
    try testing.expect(try mixer.playStream(base, 0));
    try mixer.@"resume"();
    try probe.wait(4);

    const zig_allocs = counting.allocations;
    const sdl_allocs = mem.count.load(.monotonic);
    try testing.expect(try mixer.fadeStreamVolume(layer, 1, 0.02));
    try probe.wait(4);
    try testing.expect(try mixer.pauseStream(base));
    try probe.wait(2);
    try testing.expect(try mixer.resumeStream(base));
    try probe.wait(2);
    try testing.expect(try mixer.fadeStreamVolume(layer, 0, 0.02));
    try probe.wait(3);
    try testing.expectEqual(zig_allocs, counting.allocations);
    try testing.expectEqual(sdl_allocs, mem.count.load(.monotonic));
    try testing.expectEqual(@as(usize, 0), mixer.failedWrites());
    try testing.expectEqual(mixer.streamStatus(base).?.played_frames, mixer.streamStatus(layer).?.played_frames);
    try testing.expectEqual(@as(usize, 0), mixer.droppedCommands());
}

test "threaded callback runs linked layers while the producer links, fades, pauses and stops them" {
    const Consumer = struct {
        mixer: *Mixer,
        done: std.atomic.Value(bool) = .init(false),
        bad: bool = false,

        fn write(self: *@This(), frames: []const Frame) bool {
            for (frames) |frame| {
                for (frame) |sample| if (!std.math.isFinite(sample) or @abs(sample) > 2) {
                    self.bad = true;
                };
            }
            return true;
        }

        fn consume(self: *@This()) void {
            while (!self.done.load(.acquire)) self.mixer.render(300, self, write);
            self.mixer.render(chunk_frames * 3, self, write);
        }
    };

    var counting = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const allocator = counting.allocator();
    var mixer: Mixer = .{
        .allocator = allocator,
        .core = try Core.init(allocator, .{ .voices = 1, .clips = 1, .buses = 1, .streams = 4 }),
        .stream = undefined,
    };
    defer mixer.core.deinit(allocator);
    var consumer: Consumer = .{ .mixer = &mixer };
    const thread = try std.Thread.spawn(.{}, Consumer.consume, .{&consumer});
    const rounds = 80;
    {
        defer thread.join();
        defer consumer.done.store(true, .release);
        for (0..rounds) |round| {
            const lead = try openWhenFree(&mixer, fixtures.mono48, .{ .loop = true });
            const layer = try openWhenFree(&mixer, fixtures.mono48, .{ .loop = true, .volume = 0, .copy = round % 2 == 0 });
            try mixer.linkStreams(lead, &.{layer});
            _ = try mixer.playStream(lead, 0.002);
            _ = try mixer.fadeStreamVolume(layer, 1, 0.004);
            std.Thread.yield() catch {};
            _ = try mixer.fadeStreamVolume(layer, 0.25, 0.002);
            _ = try mixer.pauseStream(lead);
            _ = try mixer.resumeStream(lead);
            std.Thread.yield() catch {};
            _ = try mixer.stopStream(lead, 0.002);
        }
    }
    try std.testing.expect(!consumer.bad);
}

// Music on the beat -----------------------------------------------------------------------------------------------------

/// 240 bpm on the 24,000-frame 48 kHz fixture: a beat is 12,000 frames, a bar 48,000, and the first beat is at 4,800.
const music_grid: BeatGrid = .{ .bpm = 240, .beats_per_bar = 4, .offset = 0.1 };

test "beat grid: next beat and bar, lead-in offset, odd tempos and invalid grids" {
    const expectEqual = std.testing.expectEqual;
    const g: BeatGrid = .{ .bpm = 120 };
    try std.testing.expectEqual(@as(f64, 24_000), g.beatFrames());
    // A beat that is now counts; the frame after it waits for the next one.
    try expectEqual(@as(u64, 0), g.nextFrame(false, 0));
    try expectEqual(@as(u64, 24_000), g.nextFrame(false, 1));
    try expectEqual(@as(u64, 24_000), g.nextFrame(false, 24_000));
    try expectEqual(@as(u64, 48_000), g.nextFrame(false, 24_001));
    try expectEqual(@as(u64, 0), g.nextFrame(true, 0));
    try expectEqual(@as(u64, 96_000), g.nextFrame(true, 1));
    try expectEqual(@as(u64, 96_000), g.nextFrame(true, 96_000));
    try expectEqual(@as(u64, 192_000), g.nextFrame(true, 96_001));
    // A lead-in: nothing before the first beat, then the grid runs from it.
    const lead: BeatGrid = .{ .bpm = 120, .beats_per_bar = 3, .offset = 0.5 };
    try expectEqual(@as(u64, 24_000), lead.nextFrame(false, 0));
    try expectEqual(@as(u64, 24_000), lead.nextFrame(true, 23_999));
    try expectEqual(@as(u64, 24_000 + 72_000), lead.nextFrame(true, 24_001));
    try expectEqual(@as(u64, 48_000), lead.nextFrame(false, 24_001));
    // One beat per bar: a bar is a beat. The extremes of the tempo range.
    try expectEqual(@as(u64, 24_000), (BeatGrid{ .bpm = 120, .beats_per_bar = 1 }).nextFrame(true, 1));
    try expectEqual(@as(u64, 2_880), (BeatGrid{ .bpm = 1000 }).nextFrame(false, 1));
    try expectEqual(@as(u64, 2_880_000), (BeatGrid{ .bpm = 1 }).nextFrame(false, 1));
    // A tempo that does not divide the rate: every boundary is rounded from its own index, so there is no drift. After
    // ten minutes (1,270 beats at 127 bpm) the beat is where the arithmetic puts it, and the frames around it find it.
    const odd: BeatGrid = .{ .bpm = 127, .beats_per_bar = 4, .offset = 0.013 };
    const period = odd.beatFrames();
    for ([_]f64{ 1, 2, 3, 100, 1270, 5000 }) |k| {
        const at: u64 = @intFromFloat(@round(0.013 * sample_rate + k * period));
        try expectEqual(at, odd.nextFrame(false, at));
        try expectEqual(at, odd.nextFrame(false, at - 1));
        const next: u64 = @intFromFloat(@round(0.013 * sample_rate + (k + 1) * period));
        try expectEqual(next, odd.nextFrame(false, at + 1));
    }
    const ten_minutes: u64 = 10 * 60 * sample_rate;
    const near = odd.nextFrame(false, ten_minutes);
    try std.testing.expect(near >= ten_minutes and near - ten_minutes < 22_678);
    // Grids the game cannot mean.
    for ([_]BeatGrid{
        .{ .bpm = 0 },
        .{ .bpm = -90 },
        .{ .bpm = std.math.nan(f32) },
        .{ .bpm = std.math.inf(f32) },
        .{ .bpm = 1001 },
        .{ .bpm = 120, .beats_per_bar = 0 },
        .{ .bpm = 120, .beats_per_bar = 65 },
        .{ .bpm = 120, .offset = -0.1 },
        .{ .bpm = 120, .offset = std.math.nan(f32) },
    }) |bad| try std.testing.expectError(error.InvalidStream, bad.check());
    try (BeatGrid{ .bpm = 120, .beats_per_bar = 64, .offset = 3 }).check();
}

test "a stream works out when its beat, bar or end comes, laps of a loop included" {
    const allocator = std.testing.allocator;
    var core = try testCore(2);
    defer core.deinit(allocator);
    const looped = try core.openStream(allocator, fixtures.mono48, .{ .loop = true, .loop_start = 4000, .beat = music_grid });
    const once = try core.openStream(allocator, fixtures.mono48, .{ .beat = music_grid });
    const lead = &core.streams[0];
    const plain = &core.streams[1];
    _ = looped;
    _ = once;
    const expectEqual = std.testing.expectEqual;
    lead.played.store(5001, .monotonic);
    plain.played.store(5001, .monotonic);
    try expectEqual(@as(?u64, 11_799), lead.framesUntil(.beat));
    try expectEqual(@as(?u64, 47_799), lead.framesUntil(.bar));
    try expectEqual(@as(?u64, null), lead.framesUntil(.now));
    try expectEqual(@as(?u64, 18_999), plain.framesUntil(.end));
    // On the beat itself there is nothing to wait for.
    lead.played.store(16_800, .monotonic);
    try expectEqual(@as(?u64, null), lead.framesUntil(.beat));
    // The first lap ends with the file, later laps at the end of the loop (4,000 to 24,000 is 20,000 frames).
    lead.played.store(5001, .monotonic);
    try expectEqual(@as(?u64, 18_999), lead.framesUntil(.end));
    // An end that is right now counts, on every lap.
    lead.played.store(24_000, .monotonic);
    try expectEqual(@as(?u64, null), lead.framesUntil(.end));
    lead.played.store(24_001, .monotonic);
    try expectEqual(@as(?u64, 19_999), lead.framesUntil(.end));
    lead.played.store(25_000, .monotonic);
    try expectEqual(@as(?u64, 19_000), lead.framesUntil(.end));
    lead.played.store(44_000, .monotonic);
    try expectEqual(@as(?u64, null), lead.framesUntil(.end));
    // A piece that does not loop stops at its end: a bar beyond it is the end.
    plain.played.store(5001, .monotonic);
    try expectEqual(@as(?u64, 18_999), plain.framesUntil(.bar));
    try expectEqual(@as(?u64, 11_799), plain.framesUntil(.beat));
    // A piece that has played to its end has nothing left to wait for.
    plain.played.store(24_000, .monotonic);
    try expectEqual(@as(?u64, null), plain.framesUntil(.end));
}

const SwitchRun = struct { next_played: u64, previous: StreamState };

/// Plays `a` (looped unless `loop` is false), asks for a switch to `b` after 5,001 frames and renders `out` in steps of
/// `step`. With `manual_at` the switch is a plain `crossfade` queued at that frame instead, the reference to compare with.
fn runSwitch(out: []Frame, when: SwitchWhen, loop: bool, step: usize, manual_at: ?usize) !SwitchRun {
    var mixer = try linkedMixer(2);
    defer mixer.deinitHeadless();
    const a = try mixer.openStream(fixtures.mono48, .{ .loop = loop, .beat = music_grid });
    const b = try mixer.openStream(fixtures.mono48, .{ .loop = true });
    var renderer: Renderer = .{ .mixer = &mixer, .out = out };
    _ = try mixer.playStream(a, 0);
    renderer.run(5001);
    if (manual_at) |at| {
        renderer.run(at - 5001);
        _ = try mixer.crossfade(a, b, 0.02);
    } else {
        _ = try mixer.crossfadeAt(a, b, when, 0.02);
    }
    while (renderer.pos < out.len) renderer.run(@min(step, out.len - renderer.pos));
    return .{ .next_played = mixer.streamStatus(b).?.played_frames, .previous = mixer.streamStatus(a).?.state };
}

fn soloRun(out: []Frame, loop: bool) !void {
    var mixer = try linkedMixer(1);
    defer mixer.deinitHeadless();
    const a = try mixer.openStream(fixtures.mono48, .{ .loop = loop });
    var renderer: Renderer = .{ .mixer = &mixer, .out = out };
    _ = try mixer.playStream(a, 0);
    renderer.run(out.len);
}

fn firstDifference(a: []const Frame, b: []const Frame) usize {
    for (a, b, 0..) |x, y, i| if (x[0] != y[0] or x[1] != y[1]) return i;
    return a.len;
}

test "a switch on a beat, a bar or the end starts on that exact sample, whatever the block size" {
    const allocator = std.testing.allocator;
    const total = 70_000;
    const Case = struct { when: SwitchWhen, loop: bool, at: usize };
    for ([_]Case{
        .{ .when = .beat, .loop = true, .at = 16_800 },
        .{ .when = .bar, .loop = true, .at = 52_800 },
        .{ .when = .end, .loop = false, .at = 24_000 },
        .{ .when = .end, .loop = true, .at = 24_000 },
        .{ .when = .now, .loop = true, .at = 5_001 },
    }) |case| {
        const solo = try allocator.alloc(Frame, total);
        defer allocator.free(solo);
        const reference = try allocator.alloc(Frame, total);
        defer allocator.free(reference);
        const scheduled = try allocator.alloc(Frame, total);
        defer allocator.free(scheduled);
        try soloRun(solo, case.loop);
        // The reference queues a plain crossfade at the boundary frame.
        _ = try runSwitch(reference, case.when, case.loop, 1024, case.at);
        for ([_]usize{ 1024, 777, 4999, total }) |step| {
            const run = try runSwitch(scheduled, case.when, case.loop, step, null);
            // The next piece has played exactly the frames after the boundary, and the old piece was heard up to it.
            try std.testing.expectEqual(@as(u64, total - case.at), run.next_played);
            try std.testing.expectEqual(StreamState.finished, run.previous);
            try std.testing.expect(case.at == 5001 or firstDifference(solo, scheduled) > case.at);
            try std.testing.expectEqualSlices(Frame, reference, scheduled);
        }
    }
}

test "a switch with nothing playing to wait for starts at once" {
    const allocator = std.testing.allocator;
    var mixer = try linkedMixer(3);
    defer mixer.deinitHeadless();
    const out = try allocator.alloc(Frame, 20_000);
    defer allocator.free(out);
    const a = try mixer.openStream(fixtures.mono48, .{ .loop = true, .beat = music_grid });
    const b = try mixer.openStream(fixtures.mono48, .{ .loop = true, .beat = music_grid });
    const c = try mixer.openStream(fixtures.mono48, .{ .loop = true });
    var renderer: Renderer = .{ .mixer = &mixer, .out = out };
    // `a` has not started: the switch is a crossfade, and `b` starts with the next block.
    try std.testing.expect(try mixer.crossfadeAt(a, b, .bar, 0.02));
    renderer.run(1000);
    try std.testing.expectEqual(StreamState.playing, mixer.streamStatus(b).?.state);
    try std.testing.expectEqual(@as(u64, 1000), mixer.streamStatus(b).?.played_frames);
    // A paused `from` has no beat to wait for either.
    _ = try mixer.pauseStream(b);
    renderer.run(1000);
    try std.testing.expect(try mixer.crossfadeAt(b, c, .beat, 0.02));
    renderer.run(1000);
    try std.testing.expectEqual(StreamState.playing, mixer.streamStatus(c).?.state);
    try std.testing.expectEqual(@as(usize, 0), mixer.droppedCommands());
}

test "a switch needs a beat grid for a beat or a bar, and the grid is checked at open" {
    var mixer = try linkedMixer(3);
    defer mixer.deinitHeadless();
    const bare = try mixer.openStream(fixtures.mono48, .{});
    const next = try mixer.openStream(fixtures.mono48, .{});
    try std.testing.expectError(error.NoBeatGrid, mixer.crossfadeAt(bare, next, .beat, 1));
    try std.testing.expectError(error.NoBeatGrid, mixer.crossfadeAt(bare, next, .bar, 1));
    try std.testing.expectError(error.InvalidStream, mixer.crossfadeAt(bare, bare, .now, 1));
    try std.testing.expectError(error.InvalidStream, mixer.crossfadeAt(bare, next, .end, -1));
    try std.testing.expectError(error.InvalidStream, mixer.crossfadeAt(bare, next, .end, std.math.nan(f32)));
    try std.testing.expect(try mixer.crossfadeAt(bare, next, .end, 1));
    try std.testing.expectError(error.InvalidStream, mixer.openStream(fixtures.mono48, .{ .beat = .{ .bpm = 0 } }));
    try std.testing.expectError(error.InvalidStream, mixer.openStream(fixtures.mono48, .{ .beat = .{ .bpm = 120, .beats_per_bar = 0 } }));
}

test "a later switch replaces the waiting one, a stop cancels it, and the table holds eight" {
    const allocator = std.testing.allocator;
    var mixer = try linkedMixer(5);
    defer mixer.deinitHeadless();
    const out = try allocator.alloc(Frame, 40_000);
    defer allocator.free(out);
    const a = try mixer.openStream(fixtures.mono48, .{ .loop = true, .beat = music_grid });
    const first = try mixer.openStream(fixtures.mono48, .{ .loop = true });
    const second = try mixer.openStream(fixtures.mono48, .{ .loop = true });
    var renderer: Renderer = .{ .mixer = &mixer, .out = out };
    _ = try mixer.playStream(a, 0);
    renderer.run(5001);
    _ = try mixer.crossfadeAt(a, first, .bar, 0.02);
    _ = try mixer.crossfadeAt(a, second, .beat, 0.02);
    renderer.run(20_000);
    try std.testing.expectEqual(StreamState.ready, mixer.streamStatus(first).?.state);
    try std.testing.expectEqual(StreamState.playing, mixer.streamStatus(second).?.state);
    try std.testing.expectEqual(@as(u64, 25_001 - 16_800), mixer.streamStatus(second).?.played_frames);

    // The game stops the playing piece before the boundary: the switch lapses and the next piece stays unplayed.
    const keep = try mixer.openStream(fixtures.mono48, .{ .loop = true, .beat = music_grid });
    const stay = try mixer.openStream(fixtures.mono48, .{ .loop = true });
    _ = try mixer.playStream(keep, 0);
    renderer.pos = 0;
    renderer.run(5001);
    _ = try mixer.crossfadeAt(keep, stay, .bar, 0.02);
    renderer.run(100);
    _ = try mixer.stopStream(keep, 0.01);
    renderer.run(30_000);
    try std.testing.expectEqual(StreamState.ready, mixer.streamStatus(stay).?.state);
    try std.testing.expectEqual(StreamState.finished, mixer.streamStatus(keep).?.state);

    // Eight pieces each with a switch waiting; a ninth is dropped and counted, and the eight still fire.
    var froms: [9]StreamId = undefined;
    var tos: [9]StreamId = undefined;
    var big = try linkedMixer(18);
    defer big.deinitHeadless();
    for (&froms, &tos) |*from, *to| {
        from.* = try big.openStream(fixtures.mono48, .{ .loop = true, .beat = music_grid });
        to.* = try big.openStream(fixtures.mono48, .{ .loop = true });
        _ = try big.playStream(from.*, 0);
    }
    var big_renderer: Renderer = .{ .mixer = &big, .out = out };
    big_renderer.run(5001);
    for (froms, tos) |from, to| _ = try big.crossfadeAt(from, to, .beat, 0.02);
    big_renderer.run(20_000);
    try std.testing.expectEqual(@as(usize, 1), big.droppedCommands());
    var playing: usize = 0;
    for (tos) |to| playing += @intFromBool(big.streamStatus(to).?.state == .playing);
    try std.testing.expectEqual(@as(usize, 8), playing);
}

test "the crossfade of a switch keeps constant power and starts the next piece from its first frame" {
    const allocator = std.testing.allocator;
    const reference = try decodeAll(allocator, fixtures.mono48);
    defer allocator.free(reference);
    var core = try testCore(2);
    defer core.deinit(allocator);
    // 720 bpm is a beat every 4,000 frames: the switch asked for at frame 3,000 lands on frame 4,000.
    const a = try core.openStream(allocator, fixtures.mono48, .{ .beat = .{ .bpm = 720 } });
    const b = try core.openStream(allocator, fixtures.mono48, .{});
    startStream(&core, a);
    var lead: [3000]Frame = undefined;
    mixAll(&core, &lead);
    const length = 4800;
    try std.testing.expect(core.apply(.{ .stream_switch = .{ .from = try core.streamRef(a), .to = try core.streamRef(b), .frames = length, .when = .beat } }, 0));
    try std.testing.expectEqual(@as(usize, 1), core.switch_count);
    var mixed: [1000 + length + 1000]Frame = undefined;
    mixAll(&core, &mixed);
    try std.testing.expectEqual(@as(usize, 0), core.switch_count);
    // Up to the boundary only the old piece is heard, bit for bit.
    for (mixed[0..1000], 0..) |frame, i| try std.testing.expectEqual(reference[3000 + i][0], frame[0]);
    for (mixed[1000..][0..length], 0..) |frame, i| {
        const t = @as(f32, @floatFromInt(i)) / length;
        const expected = reference[4000 + i][0] * @sqrt(1 - t) + reference[i][0] * @sqrt(t);
        try std.testing.expectApproxEqAbs(expected, frame[0], 2e-6);
    }
    for (mixed[1000 + length ..], 0..) |frame, i| try std.testing.expectEqual(reference[length + i][0], frame[0]);
    try std.testing.expectEqual(StreamPhase.retired, core.streams[0].phase.load(.monotonic));
    try std.testing.expectEqual(StreamState.playing, core.streams[1].state.load(.monotonic));
}

test "linked stems of both pieces change together on the bar, and match a single stream" {
    const allocator = std.testing.allocator;
    const total = 3000 + 60_000;
    const solo = try allocator.alloc(Frame, total);
    defer allocator.free(solo);
    const pair = try allocator.alloc(Frame, total);
    defer allocator.free(pair);
    const grid: BeatGrid = .{ .bpm = 240 };
    {
        var mixer = try linkedMixer(2);
        defer mixer.deinitHeadless();
        const a = try mixer.openStream(fixtures.stereo44, .{ .loop = true, .beat = grid });
        const b = try mixer.openStream(fixtures.mono48, .{ .loop = true });
        var renderer: Renderer = .{ .mixer = &mixer, .out = solo };
        _ = try mixer.playStream(a, 0);
        renderer.run(3000);
        _ = try mixer.crossfadeAt(a, b, .bar, 0.05);
        while (renderer.pos < total) renderer.run(@min(777, total - renderer.pos));
    }
    var mixer = try linkedMixer(4);
    defer mixer.deinitHeadless();
    const a = try mixer.openStream(fixtures.stereo44, .{ .loop = true, .beat = grid, .volume = 0.5 });
    const a2 = try mixer.openStream(fixtures.stereo44, .{ .loop = true, .volume = 0.5 });
    const b = try mixer.openStream(fixtures.mono48, .{ .loop = true, .volume = 0.5 });
    const b2 = try mixer.openStream(fixtures.mono48, .{ .loop = true, .volume = 0.5 });
    try mixer.linkStreams(a, &.{a2});
    try mixer.linkStreams(b, &.{b2});
    var renderer: Renderer = .{ .mixer = &mixer, .out = pair };
    _ = try mixer.playStream(a, 0);
    renderer.run(3000);
    _ = try mixer.crossfadeAt(a, b, .bar, 0.05);
    while (renderer.pos < total) renderer.run(@min(777, total - renderer.pos));
    // The bar is at 48,000. Every layer of the next piece starts there and every layer of the old one leaves there.
    try std.testing.expectEqual(@as(u64, total - 48_000), mixer.streamStatus(b).?.played_frames);
    try std.testing.expectEqual(mixer.streamStatus(b).?.played_frames, mixer.streamStatus(b2).?.played_frames);
    try std.testing.expectEqual(mixer.streamStatus(a).?.played_frames, mixer.streamStatus(a2).?.played_frames);
    try std.testing.expectEqual(StreamState.finished, mixer.streamStatus(a2).?.state);
    // Two stems at half volume sum to the one stream (to rounding): a stem a block late would be far off.
    try std.testing.expect(maxDiff(solo, pair) < 1e-6);
    try std.testing.expectEqual(@as(usize, 0), mixer.droppedCommands());
}

test "switching on a beat allocates nothing" {
    var counting = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var mixer = try Mixer.initHeadless(counting.allocator(), .{ .voices = 1, .clips = 1, .streams = 4 });
    defer mixer.deinitHeadless();
    const a = try mixer.openStream(fixtures.mono48, .{ .loop = true, .beat = music_grid });
    const b = try mixer.openStream(fixtures.mono48, .{ .loop = true, .beat = music_grid });
    const c = try mixer.openStream(fixtures.mono48, .{ .loop = true });
    _ = try mixer.playStream(a, 0);
    var out: [1024]Frame = undefined;
    mixer.renderOffline(&out);
    const before = counting.allocations;
    _ = try mixer.crossfadeAt(a, b, .beat, 0.02);
    _ = try mixer.crossfadeAt(a, c, .bar, 0.02);
    _ = try mixer.crossfadeAt(a, b, .end, 0.02);
    for (0..40) |_| mixer.renderOffline(&out);
    try std.testing.expectEqual(StreamState.playing, mixer.streamStatus(b).?.state);
    try std.testing.expectEqual(before, counting.allocations);
}

test "a switch whose boundary is the first frame of a block fires there" {
    const allocator = std.testing.allocator;
    var mixer = try linkedMixer(2);
    defer mixer.deinitHeadless();
    const out = try allocator.alloc(Frame, 30_000);
    defer allocator.free(out);
    const a = try mixer.openStream(fixtures.mono48, .{ .loop = true, .beat = music_grid });
    const b = try mixer.openStream(fixtures.mono48, .{ .loop = true });
    var renderer: Renderer = .{ .mixer = &mixer, .out = out };
    _ = try mixer.playStream(a, 0);
    renderer.run(5001);
    _ = try mixer.crossfadeAt(a, b, .beat, 0.02);
    // The block ends on the last frame before the beat at 16,800: the next block starts with the switch.
    renderer.run(16_800 - 5001);
    try std.testing.expectEqual(StreamState.ready, mixer.streamStatus(b).?.state);
    renderer.run(10_000);
    try std.testing.expectEqual(@as(u64, 10_000), mixer.streamStatus(b).?.played_frames);
}

test "two switches in one block each start on their own sample" {
    const allocator = std.testing.allocator;
    var mixer = try linkedMixer(4);
    defer mixer.deinitHeadless();
    const out = try allocator.alloc(Frame, 30_000);
    defer allocator.free(out);
    // The second piece has its first beat at frame 5,000, so its beats are at 17,000 and 29,000.
    const a1 = try mixer.openStream(fixtures.mono48, .{ .loop = true, .beat = music_grid });
    const a2 = try mixer.openStream(fixtures.stereo44, .{ .loop = true, .beat = .{ .bpm = 240, .offset = 5000.0 / 48000.0 } });
    const b1 = try mixer.openStream(fixtures.mono48, .{ .loop = true });
    const b2 = try mixer.openStream(fixtures.mono48, .{ .loop = true });
    var renderer: Renderer = .{ .mixer = &mixer, .out = out };
    _ = try mixer.playStream(a1, 0);
    _ = try mixer.playStream(a2, 0);
    renderer.run(5001);
    _ = try mixer.crossfadeAt(a2, b2, .beat, 0.02);
    _ = try mixer.crossfadeAt(a1, b1, .beat, 0.02);
    renderer.run(20_000);
    try std.testing.expectEqual(@as(u64, 25_001 - 16_800), mixer.streamStatus(b1).?.played_frames);
    try std.testing.expectEqual(@as(u64, 25_001 - 17_000), mixer.streamStatus(b2).?.played_frames);
}

test "an end of a resampled loop lands on its own frame on every lap, without drift" {
    const allocator = std.testing.allocator;
    const loop_start = 4000;
    for (0..6) |lap| {
        var mixer = try linkedMixer(2);
        defer mixer.deinitHeadless();
        const a = try mixer.openStream(fixtures.stereo44, .{ .loop = true, .loop_start = loop_start });
        const b = try mixer.openStream(fixtures.mono48, .{ .loop = true });
        const total: u64 = mixer.core.streams[0].total_frames;
        // The end of lap n in 48 kHz frames, with integers: ceil((total + n * (total - loop_start)) * 48000 / 44100).
        const end = ((total + lap * (total - loop_start)) * 48_000 + 44_099) / 44_100;
        const out = try allocator.alloc(Frame, end + 2000);
        defer allocator.free(out);
        var renderer: Renderer = .{ .mixer = &mixer, .out = out };
        _ = try mixer.playStream(a, 0);
        renderer.run(end - 3000);
        _ = try mixer.crossfadeAt(a, b, .end, 0.02);
        renderer.run(5000);
        try std.testing.expectEqual(@as(u64, 2000), mixer.streamStatus(b).?.played_frames);
    }
}

test "a switch that resolves at once replaces the waiting one" {
    const allocator = std.testing.allocator;
    var mixer = try linkedMixer(3);
    defer mixer.deinitHeadless();
    const out = try allocator.alloc(Frame, 70_000);
    defer allocator.free(out);
    const a = try mixer.openStream(fixtures.mono48, .{ .loop = true, .beat = music_grid });
    const b = try mixer.openStream(fixtures.mono48, .{ .loop = true });
    const c = try mixer.openStream(fixtures.mono48, .{ .loop = true });
    var renderer: Renderer = .{ .mixer = &mixer, .out = out };
    _ = try mixer.playStream(a, 0);
    renderer.run(5001);
    _ = try mixer.crossfadeAt(a, b, .bar, 0.02);
    _ = try mixer.crossfadeAt(a, c, .now, 0.02);
    renderer.run(60_000);
    try std.testing.expectEqual(StreamState.ready, mixer.streamStatus(b).?.state);
    try std.testing.expectEqual(@as(u64, 60_000), mixer.streamStatus(c).?.played_frames);
    try std.testing.expectEqual(StreamState.finished, mixer.streamStatus(a).?.state);
}

test "a plain crossfade of the playing piece cancels its waiting switch" {
    const allocator = std.testing.allocator;
    var mixer = try linkedMixer(3);
    defer mixer.deinitHeadless();
    const out = try allocator.alloc(Frame, 70_000);
    defer allocator.free(out);
    const a = try mixer.openStream(fixtures.mono48, .{ .loop = true, .beat = music_grid });
    const b = try mixer.openStream(fixtures.mono48, .{ .loop = true });
    const c = try mixer.openStream(fixtures.mono48, .{ .loop = true });
    var renderer: Renderer = .{ .mixer = &mixer, .out = out };
    _ = try mixer.playStream(a, 0);
    renderer.run(5001);
    _ = try mixer.crossfadeAt(a, b, .bar, 0.02);
    renderer.run(100);
    _ = try mixer.crossfade(a, c, 0.02);
    renderer.run(60_000 - 100);
    try std.testing.expectEqual(StreamState.ready, mixer.streamStatus(b).?.state);
    try std.testing.expectEqual(StreamState.playing, mixer.streamStatus(c).?.state);
    try std.testing.expectEqual(@as(u64, 59_900), mixer.streamStatus(c).?.played_frames);
}

test "pausing the playing piece holds its switch until it plays on" {
    const allocator = std.testing.allocator;
    var mixer = try linkedMixer(2);
    defer mixer.deinitHeadless();
    const out = try allocator.alloc(Frame, 80_000);
    defer allocator.free(out);
    const a = try mixer.openStream(fixtures.mono48, .{ .loop = true, .beat = music_grid });
    const b = try mixer.openStream(fixtures.mono48, .{ .loop = true });
    var renderer: Renderer = .{ .mixer = &mixer, .out = out };
    _ = try mixer.playStream(a, 0);
    renderer.run(5001);
    _ = try mixer.crossfadeAt(a, b, .beat, 0.02);
    renderer.run(100);
    _ = try mixer.pauseStream(a);
    // The beat at 16,800 is passed on the clock many times over, and nothing happens.
    renderer.run(30_000);
    try std.testing.expectEqual(StreamState.ready, mixer.streamStatus(b).?.state);
    const held = mixer.streamStatus(a).?.played_frames;
    _ = try mixer.resumeStream(a);
    const resumed = renderer.pos;
    renderer.run(20_000);
    try std.testing.expectEqual(@as(u64, 20_000 - (16_800 - held)), mixer.streamStatus(b).?.played_frames);
    try std.testing.expectEqual(resumed + 20_000, renderer.pos);
}

test "a reload of the playing piece or of the next one keeps the waiting switch" {
    const allocator = std.testing.allocator;
    const out = try allocator.alloc(Frame, 40_000);
    defer allocator.free(out);
    for ([_]bool{ true, false }) |reload_from| {
        var mixer = try linkedMixer(3);
        defer mixer.deinitHeadless();
        const a = try mixer.openStream(fixtures.mono48, .{ .loop = true, .beat = music_grid });
        const b = try mixer.openStream(fixtures.mono48, .{ .loop = true });
        var renderer: Renderer = .{ .mixer = &mixer, .out = out };
        _ = try mixer.playStream(a, 0);
        renderer.run(5001);
        _ = try mixer.crossfadeAt(a, b, .beat, 0.02);
        renderer.run(3000);
        const old = if (reload_from) a else b;
        const new = (try mixer.reloadStream(old, fixtures.mono48, null, 0.02)).?;
        renderer.run(20_000);
        // The beat at 16,800 still starts the next piece, whichever side was replaced.
        const next = if (reload_from) b else new;
        try std.testing.expectEqual(@as(u64, 28_001 - 16_800), mixer.streamStatus(next).?.played_frames);
        try std.testing.expectEqual(StreamState.finished, mixer.streamStatus(if (reload_from) a else b).?.state);
        if (reload_from) try std.testing.expectEqual(StreamState.finished, mixer.streamStatus(new).?.state);
    }
}

test "a switch from a piece that is waiting to start hands its place to the new piece" {
    const allocator = std.testing.allocator;
    var mixer = try linkedMixer(3);
    defer mixer.deinitHeadless();
    const out = try allocator.alloc(Frame, 70_000);
    defer allocator.free(out);
    const a = try mixer.openStream(fixtures.mono48, .{ .loop = true, .beat = music_grid });
    const b = try mixer.openStream(fixtures.mono48, .{ .loop = true });
    const c = try mixer.openStream(fixtures.mono48, .{ .loop = true });
    var renderer: Renderer = .{ .mixer = &mixer, .out = out };
    _ = try mixer.playStream(a, 0);
    renderer.run(5001);
    _ = try mixer.crossfadeAt(a, b, .bar, 0.02);
    renderer.run(100);
    _ = try mixer.crossfadeAt(b, c, .now, 0.02);
    renderer.run(60_000 - 100);
    // a to c at the bar (52,800), b never sounds.
    try std.testing.expectEqual(@as(u64, 65_001 - 52_800), mixer.streamStatus(c).?.played_frames);
    try std.testing.expectEqual(StreamState.finished, mixer.streamStatus(b).?.state);
    try std.testing.expectEqual(@as(u64, 0), mixer.streamStatus(b).?.played_frames);
    try std.testing.expectEqual(StreamState.finished, mixer.streamStatus(a).?.state);
}

test "a piece that does not loop switches at its end when the beat or bar is past it" {
    const allocator = std.testing.allocator;
    var mixer = try linkedMixer(3);
    defer mixer.deinitHeadless();
    const out = try allocator.alloc(Frame, 30_001);
    defer allocator.free(out);
    const a = try mixer.openStream(fixtures.mono48, .{ .beat = music_grid });
    const b = try mixer.openStream(fixtures.mono48, .{ .loop = true });
    var renderer: Renderer = .{ .mixer = &mixer, .out = out };
    _ = try mixer.playStream(a, 0);
    renderer.run(5001);
    // The next bar is at 52,800 but the file ends at 24,000.
    _ = try mixer.crossfadeAt(a, b, .bar, 0.02);
    renderer.run(25_000);
    try std.testing.expectEqual(@as(u64, 30_001 - 24_000), mixer.streamStatus(b).?.played_frames);
    // A first beat past the end of the file cannot belong to it.
    try std.testing.expectError(error.InvalidStream, mixer.openStream(fixtures.mono48, .{ .beat = .{ .bpm = 120, .offset = 0.5 } }));
    const inside = try mixer.openStream(fixtures.mono48, .{ .beat = .{ .bpm = 120, .offset = 0.49 } });
    _ = inside;
}

test "a pause just before the bar holds the switch, and a resume past it starts it at once" {
    const allocator = std.testing.allocator;
    var mixer = try linkedMixer(2);
    defer mixer.deinitHeadless();
    const out = try allocator.alloc(Frame, 70_000);
    defer allocator.free(out);
    const a = try mixer.openStream(fixtures.mono48, .{ .loop = true, .beat = music_grid });
    const b = try mixer.openStream(fixtures.mono48, .{ .loop = true });
    var renderer: Renderer = .{ .mixer = &mixer, .out = out };
    _ = try mixer.playStream(a, 0);
    renderer.run(5001);
    _ = try mixer.crossfadeAt(a, b, .bar, 0.02);
    // 1 ms before the bar at 52,800: the pause takes 3 ms to fade, so it runs past the boundary.
    renderer.run(52_800 - 48 - 5001);
    _ = try mixer.pauseStream(a);
    renderer.run(5000);
    try std.testing.expectEqual(StreamState.ready, mixer.streamStatus(b).?.state);
    try std.testing.expectEqual(StreamState.paused, mixer.streamStatus(a).?.state);
    _ = try mixer.resumeStream(a);
    renderer.run(1000);
    try std.testing.expectEqual(@as(u64, 1000), mixer.streamStatus(b).?.played_frames);
}

test "a switch from a piece that has played is not handed over, and one back to the playing piece is called off" {
    const allocator = std.testing.allocator;
    const out = try allocator.alloc(Frame, 70_000);
    defer allocator.free(out);
    // b has been started by the game: it is a piece of its own, and b to c is a switch like any other.
    {
        var mixer = try linkedMixer(3);
        defer mixer.deinitHeadless();
        const a = try mixer.openStream(fixtures.mono48, .{ .loop = true, .beat = music_grid });
        const b = try mixer.openStream(fixtures.mono48, .{ .loop = true });
        const c = try mixer.openStream(fixtures.mono48, .{ .loop = true });
        var renderer: Renderer = .{ .mixer = &mixer, .out = out };
        _ = try mixer.playStream(a, 0);
        renderer.run(5001);
        _ = try mixer.crossfadeAt(a, b, .bar, 0.02);
        _ = try mixer.playStream(b, 0);
        renderer.run(100);
        _ = try mixer.crossfadeAt(b, c, .now, 0.02);
        renderer.run(60_000);
        try std.testing.expectEqual(StreamState.playing, mixer.streamStatus(c).?.state);
        try std.testing.expectEqual(StreamState.finished, mixer.streamStatus(b).?.state);
        // The switch to b lapsed with b, so a plays on.
        try std.testing.expectEqual(StreamState.playing, mixer.streamStatus(a).?.state);
    }
    // a to b at the bar, then b back to a: nothing changes and b never sounds.
    var mixer = try linkedMixer(2);
    defer mixer.deinitHeadless();
    const a = try mixer.openStream(fixtures.mono48, .{ .loop = true, .beat = music_grid });
    const b = try mixer.openStream(fixtures.mono48, .{ .loop = true });
    var renderer: Renderer = .{ .mixer = &mixer, .out = out };
    _ = try mixer.playStream(a, 0);
    renderer.run(5001);
    _ = try mixer.crossfadeAt(a, b, .bar, 0.02);
    renderer.run(100);
    _ = try mixer.crossfadeAt(b, a, .now, 0.02);
    renderer.run(60_000);
    try std.testing.expectEqual(StreamState.playing, mixer.streamStatus(a).?.state);
    try std.testing.expectEqual(@as(u64, 65_101), mixer.streamStatus(a).?.played_frames);
    try std.testing.expectEqual(StreamState.finished, mixer.streamStatus(b).?.state);
    try std.testing.expectEqual(@as(u64, 0), mixer.streamStatus(b).?.played_frames);
    try std.testing.expectEqual(@as(usize, 0), mixer.core.switch_count);
}

test "a reload of the playing piece moves its switch by where the reload started, not when it arrived" {
    const allocator = std.testing.allocator;
    var core = try testCore(3);
    defer core.deinit(allocator);
    const a = try core.openStream(allocator, fixtures.mono48, .{ .loop = true, .beat = music_grid });
    const b = try core.openStream(allocator, fixtures.mono48, .{ .loop = true });
    startStream(&core, a);
    const out = try allocator.alloc(Frame, 20_000);
    defer allocator.free(out);
    mixAll(&core, out[0..5001]);
    try std.testing.expect(core.apply(.{ .stream_switch = .{ .from = try core.streamRef(a), .to = try core.streamRef(b), .frames = 960, .when = .beat } }, 0));
    mixAll(&core, out[0..3000]);
    // The game thread read 7,000 played frames and opened the new stream from there; the command arrives 1,001 frames
    // later, with the old one at 8,001. The new stream plays its frame 9,800 (the beat at 16,800 of the file) 9,800 frames
    // after it started, which is 17,801 on the mixer's clock, not 16,800.
    const c = try core.openStream(allocator, fixtures.mono48, .{ .loop = true, .beat = music_grid, .start_frame = 7000 });
    try std.testing.expect(core.apply(.{ .stream_reload = .{ .from = try core.streamRef(a), .to = try core.streamRef(c), .frames = 960, .played = 7000 } }, 0));
    mixAll(&core, out[0..20_000]);
    try std.testing.expectEqual(@as(u64, 28_001 - 17_801), core.streams[1].played.load(.monotonic));
}

test "a reload into a file shorter than the grid's first beat keeps the grid" {
    var mixer = try linkedMixer(2);
    defer mixer.deinitHeadless();
    // A 1 s piece with its first beat at 0.7 s, reloaded as a 0.5 s file: a reload does not recheck the grid.
    const a = try mixer.openStream(fixtures.multipage44, .{ .loop = true, .beat = .{ .bpm = 120, .offset = 0.7 } });
    _ = try mixer.playStream(a, 0);
    var out: [1000]Frame = undefined;
    mixer.renderOffline(&out);
    try std.testing.expect(try mixer.reloadStream(a, fixtures.mono48, null, 0.02) != null);
}

test {
    _ = insert;
    _ = defaults.lowpass;
    _ = defaults.duck;
    _ = @import("audio/insert_tests.zig");
    _ = cues;
}

test "devtools builtins audio override preserves the mixer's requested gain" {
    if (!dev_enabled) return error.SkipZigTest;
    var gain: SharedGain = .{};
    gain.request(-12);
    gain.dev_gain.store(@bitCast(dbToGain(-6)), .monotonic);
    gain.sync(false);
    try std.testing.expectEqual(dbToGain(-6), gain.ramp.current);
    gain.request(-3);
    gain.dev_gain.store(no_dev_gain, .monotonic);
    gain.sync(false);
    try std.testing.expectEqual(dbToGain(-3), gain.ramp.current);
}
